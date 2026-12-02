-- Outbound WeCom request encoding and attachment preflight/chunked reading.
-- Matches 0.3 bazaar_contrib_wecom.outbound using bcn.attachments.
local bcn = require "bcn"
local files = require "bcn.attachments"
local errors = require "errors"

local outbound = {}

outbound.CHUNK_SIZE = 512 * 1024
outbound.MIN_MEDIA_BYTES = 5
outbound.MAX_FILENAME_BYTES = 256

local FILE_LIMIT = 20 * 1024 * 1024
local MEDIA_RULES = {
	[".amr"] = { "voice", 2 * 1024 * 1024 },
	[".gif"] = { "image", 10 * 1024 * 1024 },
	[".jpeg"] = { "image", 10 * 1024 * 1024 },
	[".jpg"] = { "image", 10 * 1024 * 1024 },
	[".mp4"] = { "video", 10 * 1024 * 1024 },
	[".png"] = { "image", 10 * 1024 * 1024 },
}

local function path_ext_lower(name)
	local dot = name:match(".*()%.")
	if dot and dot > 1 then
		return name:sub(dot):lower()
	end
	return ""
end

function outbound.media_type_for_filename(filename)
	local rule = MEDIA_RULES[path_ext_lower(filename)]
	if rule ~= nil then
		return rule[1], rule[2]
	end
	return "file", FILE_LIMIT
end

function outbound.encode_request(command, request_id, body)
	return bcn.json.encode({
		cmd = command,
		headers = { req_id = request_id },
		body = body,
	})
end

function outbound.visible_message_body(target_id, target_kind, message_type, content)
	return {
		chatid = target_id,
		chat_type = target_kind == "dm" and 1 or 2,
		msgtype = message_type,
		[message_type] = content,
	}
end

function outbound.release_stamps(prepared)
	if prepared == nil then
		return
	end
	for _, item in ipairs(prepared) do
		if item.stamp ~= nil then
			local stamp = item.stamp
			item.stamp = nil
			pcall(files.release, stamp)
		end
	end
end

function outbound.prepare_attachments(list)
	local prepared = {}
	local ok, err = pcall(function()
		for _, att in ipairs(list) do
			if #att.name > outbound.MAX_FILENAME_BYTES then
				errors.raise("ValueError", "WeCom attachment filename exceeds 256 bytes: " .. att.name)
			end
			if att.name:find("[\r\n]") then
				errors.raise("ValueError", "WeCom attachment filename contains a line break: " .. att.name)
			end
			local media_type, max_size = outbound.media_type_for_filename(att.name)
			local inspected_ok, file = pcall(files.inspect, { path = att.path, max_bytes = max_size })
			if not inspected_ok then
				errors.raise("OSError", errors.message(file))
			end
			if not file.inside then
				errors.raise("ValueError", "WeCom attachment path leaves the workspace: " .. att.name)
			end
			if file.symlink then
				errors.raise("ValueError", "WeCom attachment path must not contain symlinks: " .. att.name)
			end
			if not file.regular then
				errors.raise("ValueError", "WeCom attachment must be a regular file: " .. att.name)
			end
			if file.too_large then
				errors.raise("ValueError", "WeCom " .. media_type .. " attachment exceeds its size limit: " .. att.name)
			end
			local entry = {
				descriptor = att,
				media_type = media_type,
				size_bytes = file.size_bytes,
				total_chunks = (file.size_bytes + outbound.CHUNK_SIZE - 1) // outbound.CHUNK_SIZE,
				md5 = file.md5,
				stamp = file.stamp,
			}
			prepared[#prepared + 1] = entry
			if file.size_bytes < outbound.MIN_MEDIA_BYTES then
				errors.raise("ValueError", "WeCom attachment must contain at least 5 bytes: " .. att.name)
			end
			if att.size_bytes ~= nil and file.size_bytes ~= att.size_bytes then
				errors.raise("ValueError", "WeCom attachment size changed: " .. att.name)
			end
			if att.sha256 ~= nil and file.sha256 ~= att.sha256 then
				errors.raise("ValueError", "WeCom attachment digest mismatch: " .. att.name)
			end
		end
	end)
	if not ok then
		outbound.release_stamps(prepared)
		error(err, 0)
	end
	return prepared
end

function outbound.read_chunk_base64(att, chunk_index)
	local ok, chunk = pcall(files.read_chunk, {
		stamp = att.stamp,
		offset = chunk_index * outbound.CHUNK_SIZE,
		size = outbound.CHUNK_SIZE,
		encoding = "base64",
	})
	if not ok then
		local code = errors.io_code(chunk)
		if code == "changed" then
			errors.raise("ValueError", "WeCom attachment changed after preflight: " .. att.descriptor.name)
		end
		errors.raise("OSError", errors.message(chunk))
	end
	if not chunk or chunk.size_bytes == 0 then
		errors.raise("ValueError", "WeCom attachment ended before all chunks were read")
	end
	return chunk.data
end

function outbound.relative_workspace_path(path, workspace)
	local norm_path = path:gsub("\\", "/")
	if workspace ~= nil and workspace ~= "" then
		local norm_ws = workspace:gsub("\\", "/"):gsub("/+$", "")
		local prefix = norm_ws .. "/"
		if norm_path:sub(1, #prefix) == prefix then
			return norm_path:sub(#prefix + 1)
		end
	end
	return norm_path:gsub("^%./", "")
end

return outbound
