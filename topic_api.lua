-- Call the WeCom native Topics HTTP API with SHA-256 signed tokens.
local bcn = require "bcn"
local http = require "bcn.http"
local attachments = require "bcn.attachments"
local errors = require "errors"
local values = require "values"

local topic_api = {}

local BASE_URL <const> = "https://qyapi.weixin.qq.com/cgi-bin/aibot/"
local REQUEST_TIMEOUT_MS <const> = 30000
local CONNECT_TIMEOUT_MS <const> = 10000
local DOWNLOAD_READ_TIMEOUT_MS <const> = 60000
local TOKEN_LIFETIME_MS <const> = 86340 * 1000
local MAX_ERROR_DETAIL <const> = 256

local JSON_HEADERS = { ["Content-Type"] = "application/json" }

local TRANSIENT_CODES = {
	timeout = true,
	connection_failed = true,
	transport_failed = true,
	http_408 = true,
	http_429 = true,
}

function topic_api.error(operation, code, detail, not_sent)
	local reason = string.format("WeCom %s failed (%s)", operation, tostring(code))
	local msg = (values.str(detail) and detail ~= "") and (reason .. ": " .. detail) or reason
	local transient = TRANSIENT_CODES[code] == true or (values.str(code) and values.starts(code, "http_5"))
	return errors.new("TopicApiError", msg, {
		operation = operation,
		code = code,
		transient = transient,
		not_sent = not_sent == true,
	})
end

function topic_api.channel_error(err, phase)
	if errors.is(err) and err.detail ~= nil then
		return err
	end
	if errors.is(err, "TopicApiError") then
		local delivery = err.not_sent and "not_sent" or nil
		if err.code == "http_429" then
			return errors.channel("ChannelRateLimitError", err.message, { phase = phase, code = tostring(err.code) })
		end
		if err.code == "timeout" then
			return errors.channel("ChannelTimeoutError", err.message, { phase = phase, delivery = delivery })
		end
		if err.code == "client_closed" then
			return errors.channel("ChannelConnectionError", err.message, { phase = phase, delivery = "not_sent" })
		end
		if err.code == "invalid_response" then
			return errors.channel("ChannelError", err.message,
				{ phase = phase, code = "invalid_response", retryable = true, delivery = delivery })
		end
		if err.transient then
			return errors.channel("ChannelConnectionError", err.message, { phase = phase, delivery = delivery })
		end
		return errors.channel("ChannelRejectedError", err.message, { phase = phase, code = tostring(err.code) })
	end
	return errors.channel("ChannelError", errors.message(err), { phase = phase })
end

local function non_empty_str(v)
	return values.str(v) and v ~= ""
end

function topic_api.parse_member(raw)
	if not values.map(raw) or not values.int(raw.type) then
		return nil
	end
	if raw.type == 0 then
		if not non_empty_str(raw.userid) then
			return nil
		end
		return { type = 0, id = raw.userid, userid = raw.userid }
	end
	if raw.type == 1 then
		local bot_id = non_empty_str(raw.aibotid) and raw.aibotid or (non_empty_str(raw.botid) and raw.botid or nil)
		if bot_id == nil then
			return nil
		end
		return { type = 1, id = bot_id, aibotid = bot_id }
	end
	return nil
end

local function parse_downloads(raw)
	if not values.list(raw) or #raw == 0 then
		return values.EMPTY
	end
	local out
	for i = 1, #raw do
		local item = raw[i]
		if values.map(item) and non_empty_str(item.download_url) then
			if out == nil then
				out = {}
			end
			out[#out + 1] = {
				download_url = item.download_url,
				cookie_name = values.str(item.cookie_name) and item.cookie_name or "",
				cookie_value = values.str(item.cookie_value) and item.cookie_value or "",
			}
		end
	end
	return out or values.EMPTY
end

local function parse_inline_files(raw)
	if not values.list(raw) or #raw == 0 then
		return values.EMPTY
	end
	local out
	for i = 1, #raw do
		local item = raw[i]
		if values.map(item) and non_empty_str(item.download_url) and non_empty_str(item.placeholder) and non_empty_str(item.file_name) then
			if out == nil then
				out = {}
			end
			out[#out + 1] = {
				download_url = item.download_url,
				cookie_name = values.str(item.cookie_name) and item.cookie_name or "",
				cookie_value = values.str(item.cookie_value) and item.cookie_value or "",
				placeholder = item.placeholder,
				file_name = item.file_name,
			}
		end
	end
	return out or values.EMPTY
end

local function parse_mentions(raw)
	if not values.list(raw) or #raw == 0 then
		return values.EMPTY
	end
	local out
	for i = 1, #raw do
		local item = raw[i]
		if values.map(item) and non_empty_str(item.placeholder) then
			local member = topic_api.parse_member(item.member)
			if member ~= nil then
				if out == nil then
					out = {}
				end
				out[#out + 1] = { placeholder = item.placeholder, member = member }
			end
		end
	end
	return out or values.EMPTY
end

local function parse_inline_chat_records(raw)
	if not values.list(raw) or #raw == 0 then
		return values.EMPTY
	end
	local out
	for i = 1, #raw do
		local item = raw[i]
		if values.map(item) and non_empty_str(item.placeholder) and non_empty_str(item.chat_record_id) then
			if out == nil then
				out = {}
			end
			out[#out + 1] = {
				placeholder = item.placeholder,
				chat_record_id = item.chat_record_id,
			}
		end
	end
	return out or values.EMPTY
end

local function parse_content(raw)
	if not values.map(raw) or not values.int(raw.create_time) then
		return nil
	end
	local creator = topic_api.parse_member(raw.creator ~= nil and raw.creator or raw.creator_info)
	if creator == nil then
		return nil
	end
	return {
		creator = creator,
		create_time = raw.create_time,
		content = values.str(raw.content) and raw.content or "",
		is_recalled = raw.is_recalled == true,
		is_modified = raw.is_modified == true,
		modify_time = values.int(raw.modify_time) and raw.modify_time or 0,
		inline_file_list = parse_inline_files(raw.inline_file_list),
		inline_mention_list = parse_mentions(raw.inline_mention_list),
		inline_chat_record_list = parse_inline_chat_records(raw.inline_chat_record_list),
		image_list = parse_downloads(raw.image_list),
	}
end

local Client = {}
Client.__index = Client

function topic_api.new(bot_id, secret)
	return setmetatable({
		bot_id = bot_id,
		secret = secret,
		token = nil,
		token_query = nil,
		expires_at_ms = 0,
		refreshing = false,
		refresh_waiters = {},
		closed = false,
	}, Client)
end

function Client:start()
	self.closed = false
end

function Client:close()
	self.closed = true
end

function Client:describe(err)
	local msg = errors.message(err)
	if self.token and self.token ~= "" then
		msg = bcn.text.replace(msg, self.token, "<redacted>")
	end
	if self.secret and self.secret ~= "" then
		msg = bcn.text.replace(msg, self.secret, "<redacted>")
	end
	msg = values.prefix(msg, MAX_ERROR_DETAIL)
	local cls = errors.class(err)
	return msg ~= "" and (cls .. ": " .. msg) or cls
end

function Client:remaining_timeout_ms(operation, deadline)
	if deadline == nil then
		return REQUEST_TIMEOUT_MS
	end
	local remaining = deadline - bcn.monotonic_ms()
	if remaining <= 0 then
		error(topic_api.error(operation, "timeout", "attempt deadline exceeded", true), 0)
	end
	return math.min(REQUEST_TIMEOUT_MS, math.ceil(remaining))
end

function Client:post(operation, body, token_query, deadline, pre_dispatch)
	if self.closed then
		error(topic_api.error("request", "client_closed", nil, true), 0)
	end
	local timeout_ms = self:remaining_timeout_ms(operation, deadline)
	local url = token_query ~= nil and (BASE_URL .. operation .. token_query) or (BASE_URL .. operation)
	local ok, resp = pcall(http.request, {
		method = "POST",
		url = url,
		headers = JSON_HEADERS,
		body = bcn.json.encode(body),
		timeout_ms = timeout_ms,
		connect_timeout_ms = math.min(timeout_ms, CONNECT_TIMEOUT_MS),
		follow_redirects = false,
	})
	if not ok then
		local code = errors.io_code(resp)
		local kind = code == "timeout" and "timeout"
			or (code == "transport" and "connection_failed" or "transport_failed")
		error(topic_api.error(operation, kind, self:describe(resp), pre_dispatch == true), 0)
	end
	if resp.status ~= 200 then
		error(topic_api.error(operation, "http_" .. tostring(resp.status), nil, pre_dispatch == true), 0)
	end
	local decoded_ok, decoded = pcall(bcn.json.decode, resp.body)
	if not decoded_ok or not values.map(decoded) or not values.int(decoded.errcode) then
		error(topic_api.error(operation, "invalid_response", nil, pre_dispatch == true), 0)
	end
	if decoded.errcode ~= 0 then
		error(topic_api.error(operation, decoded.errcode, nil, true), 0)
	end
	return decoded
end

function Client:refresh_token()
	local timestamp = math.floor(bcn.now() / 1000)
	local nonce = bcn.uuid.v7():gsub("-", "")
	local signature = bcn.hex.encode(bcn.crypto.sha256(self.secret .. self.bot_id .. tostring(timestamp) .. nonce))
	local res = self:post("get_token", {
		bot_id = self.bot_id,
		time = timestamp,
		nonce = nonce,
		signature = signature,
	}, nil, nil, true)
	if not non_empty_str(res.access_token) then
		error(topic_api.error("get_token", "invalid_response", nil, true), 0)
	end
	self.token = res.access_token
	self.token_query = "?" .. bcn.url.query_encode({ access_token = res.access_token })
	self.expires_at_ms = bcn.monotonic_ms() + TOKEN_LIFETIME_MS
	return self.token
end

function Client:access_token(deadline)
	if self.token ~= nil and bcn.monotonic_ms() < self.expires_at_ms then
		return self.token
	end
	if deadline ~= nil and deadline - bcn.monotonic_ms() <= 0 then
		error(topic_api.error("get_token", "timeout", "attempt deadline exceeded", true), 0)
	end
	if not self.refreshing then
		self.refreshing = true
		bcn.fork(function()
			local ok, res = pcall(self.refresh_token, self)
			self.refreshing = false
			local waiters = self.refresh_waiters
			self.refresh_waiters = {}
			for i = 1, #waiters do
				local w = waiters[i]
				if not w.done then
					w.done = true
					w.ok = ok
					w.res = res
					bcn.wakeup(w.co)
				end
			end
		end)
	end
	local co = coroutine.running()
	local waiter = { co = co, done = false }
	self.refresh_waiters[#self.refresh_waiters + 1] = waiter
	if not waiter.done then
		if deadline ~= nil then
			local remaining = deadline - bcn.monotonic_ms()
			if remaining <= 0 then
				waiter.done = true
				error(topic_api.error("get_token", "timeout", "attempt deadline exceeded", true), 0)
			end
			bcn.sleep(math.min(math.ceil(remaining), bcn.timer_max_delay_ms), co)
		else
			bcn.wait(co)
		end
	end
	if not waiter.done then
		waiter.done = true
		error(topic_api.error("get_token", "timeout", "attempt deadline exceeded", true), 0)
	end
	if not waiter.ok then
		error(waiter.res, 0)
	end
	return waiter.res
end

function Client:call(operation, body, deadline, pre_dispatch)
	self:access_token(deadline)
	return self:post(operation, body, self.token_query, deadline, pre_dispatch)
end

function Client:post_item(topic_id, post_id)
	local res = self:call("topic/get_post_list", {
		topic_id = topic_id,
		type = 0,
		post_id_list = { post_id },
	})
	if not values.list(res.post_list) then
		error(topic_api.error("topic/get_post_list", "invalid_response"), 0)
	end
	for _, raw in ipairs(res.post_list) do
		if values.map(raw) and raw.post_id == post_id then
			local parsed = parse_content(raw)
			if parsed == nil then
				error(topic_api.error("topic/get_post_list", "invalid_response"), 0)
			end
			parsed.post_id = post_id
			return parsed
		end
	end
	error(topic_api.error("topic/get_post_list", "post_unavailable"), 0)
end

function Client:reply_item(topic_id, post_id, reply_id)
	local res = self:call("topic/get_reply_list", {
		topic_id = topic_id,
		post_id = post_id,
		type = 0,
		reply_id_list = { reply_id },
	})
	if not values.list(res.reply_list) then
		error(topic_api.error("topic/get_reply_list", "invalid_response"), 0)
	end
	for _, raw in ipairs(res.reply_list) do
		if values.map(raw) and raw.reply_id == reply_id then
			local parsed = parse_content(raw)
			if parsed == nil then
				error(topic_api.error("topic/get_reply_list", "invalid_response"), 0)
			end
			parsed.reply_id = reply_id
			parsed.parent_reply_id = non_empty_str(raw.parent_reply_id) and raw.parent_reply_id or nil
			return parsed
		end
	end
	error(topic_api.error("topic/get_reply_list", "reply_unavailable"), 0)
end

function Client:post_emoji(topic_id, post_id, reply_id, emoji_type, action, deadline)
	local body = {
		topic_id = topic_id,
		post_id = post_id,
		emoji_type = emoji_type,
		action = action,
	}
	if non_empty_str(reply_id) then
		body.reply_id = reply_id
	end
	return self:call("topic/post_emoji", body, deadline)
end

function Client:chat_record(topic_id, post_id, chat_record_id, deadline)
	local res = self:call("topic/get_chat_record", {
		topic_id = topic_id,
		post_id = post_id,
		chat_record_id = chat_record_id,
	}, deadline)
	if not values.int(res.status) or (res.status ~= 0 and res.status ~= 1) then
		error(topic_api.error("topic/get_chat_record", "invalid_response"), 0)
	end
	if not values.null(res.msgtype) and res.msgtype ~= "merged_msg" then
		error(topic_api.error("topic/get_chat_record", "invalid_response"), 0)
	end
	local merged = res.merged_msg
	local items = values.EMPTY
	if not values.null(merged) then
		if not values.map(merged) then
			error(topic_api.error("topic/get_chat_record", "invalid_response"), 0)
		end
		if not values.null(merged.msg_item) then
			if not values.list(merged.msg_item) then
				error(topic_api.error("topic/get_chat_record", "invalid_response"), 0)
			end
			items = merged.msg_item
		end
	end
	return {
		status = res.status,
		msg_item = items,
	}
end

function Client:members(topic_id, deadline)
	local members = {}
	local cursor = ""
	local body = { topic_id = topic_id, cursor = "", limit = 200 }
	while true do
		body.cursor = cursor
		local page = self:call("topic/get_topic_member_list", body, deadline, true)
		if not values.list(page.member_list) then
			error(topic_api.error("topic/get_topic_member_list", "invalid_response", nil, true), 0)
		end
		for _, raw in ipairs(page.member_list) do
			local m = topic_api.parse_member(raw)
			if m == nil then
				error(topic_api.error("topic/get_topic_member_list", "invalid_response", nil, true), 0)
			end
			members[#members + 1] = m
		end
		if page.has_more ~= true then
			return members
		end
		if not non_empty_str(page.next_cursor) then
			error(topic_api.error("topic/get_topic_member_list", "invalid_response", nil, true), 0)
		end
		if page.next_cursor == cursor then
			error(topic_api.error("topic/get_topic_member_list", "repeated_cursor", nil, true), 0)
		end
		cursor = page.next_cursor
	end
end

function Client:download(item, opts)
	local headers
	if non_empty_str(item.cookie_name) then
		headers = { Cookie = item.cookie_name .. "=" .. (item.cookie_value or "") }
	end
	local ok, result = pcall(attachments.download, {
		url = item.download_url,
		headers = headers,
		attachment_id = opts.attachment_id,
		name = opts.name,
		kind = opts.kind,
		media_type = opts.media_type,
		connect_timeout_ms = CONNECT_TIMEOUT_MS,
		read_timeout_ms = DOWNLOAD_READ_TIMEOUT_MS,
		follow_redirects = false,
	})
	if not ok then
		local code = errors.io_code(result)
		if code == "http_status" and values.int(result.status) then
			error(topic_api.error("download", "http_" .. tostring(result.status)), 0)
		end
		local kind = code == "timeout" and "timeout" or "transport_failed"
		error(topic_api.error("download", kind, self:describe(result)), 0)
	end
	return result
end

return topic_api
