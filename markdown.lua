-- Fence-aware Markdown splitter measuring UTF-8 bytes without intermediate offset/line tables.
local bcn = require "bcn"
local errors = require "errors"
local values = require "values"

local text_last_space_end = bcn.text.last_space_end
local text_trim = bcn.text.trim

local markdown = {}

local function is_crlf(b)
	return b == 10 or b == 13
end

local function line_break_width(text, i, limit)
	local c = text:byte(i)
	if c == 10 or c == 11 or c == 12 or c == 28 or c == 29 or c == 30 then
		return 1
	end
	if c == 13 then
		return (i < limit and text:byte(i + 1) == 10) and 2 or 1
	end
	if c == 0xC2 and i < limit and text:byte(i + 1) == 0x85 then
		return 2
	end
	if c == 0xE2 and i + 2 <= limit and text:byte(i + 1) == 0x80 then
		local third = text:byte(i + 2)
		if third == 0xA8 or third == 0xA9 then
			return 3
		end
	end
	return 0
end

local function find_in_range(text, needle, from_byte, to_byte)
	local p = text:find(needle, from_byte, true)
	if p ~= nil and p + #needle - 1 <= to_byte then
		return p
	end
	return nil
end

local function advance_fence_slice(fence, text, from_byte, to_byte, initial_line_boundary, terminal_line_complete)
	local next_tick, next_tilde, next_close
	local tick_checked, tilde_checked = false, false

	local next_marker
	if fence ~= nil then
		next_close = find_in_range(text, fence.marker, from_byte, to_byte)
		next_marker = next_close
	else
		tick_checked = true
		next_tick = find_in_range(text, "```", from_byte, to_byte)
		tilde_checked = true
		next_tilde = find_in_range(text, "~~~", from_byte, to_byte)
		if next_tick ~= nil and next_tilde ~= nil then
			next_marker = next_tick < next_tilde and next_tick or next_tilde
		else
			next_marker = next_tick or next_tilde
		end
	end
	if next_marker == nil then
		return fence
	end

	local line_start = from_byte
	local first_line = true
	while line_start <= to_byte do
		local i = line_start
		local width = 0
		while i <= to_byte do
			width = line_break_width(text, i, to_byte)
			if width > 0 then
				break
			end
			i = i + 1
		end
		local line_end = width > 0 and (i + width - 1) or to_byte
		if line_end >= next_marker then
			local last_line = line_end == to_byte
			local ends_crlf = is_crlf(text:byte(line_end))
			local complete = (not first_line or initial_line_boundary)
				and (ends_crlf or (last_line and terminal_line_complete))
			if complete then
				local trimmed = text_trim(text:sub(line_start, line_end))
				if #trimmed >= 3 then
					local first_byte = trimmed:byte(1)
					if fence == nil then
						if first_byte == 96 or first_byte == 126 then -- '`' or '~'
							local _, marker_len = trimmed:find(first_byte == 96 and "^`+" or "^~+")
							if marker_len >= 3 and (first_byte ~= 96 or not trimmed:find("`", marker_len + 1, true)) then
								fence = {
									marker = trimmed:sub(1, marker_len),
									opening = trimmed,
								}
								next_close = nil
							end
						end
					elseif first_byte == fence.marker:byte(1) and #trimmed >= #fence.marker then
						if trimmed:find(first_byte == 96 and "^`+$" or "^~+$") ~= nil then
							fence = nil
							next_close = nil
						end
					end
				end
			end

			local pos = line_end + 1
			if pos > to_byte then
				return fence
			end
			if fence ~= nil then
				if next_close == nil or next_close < pos then
					next_close = find_in_range(text, fence.marker, pos, to_byte)
				end
				next_marker = next_close
			else
				if not tick_checked or (next_tick ~= nil and next_tick < pos) then
					tick_checked = true
					next_tick = find_in_range(text, "```", pos, to_byte)
				end
				if not tilde_checked or (next_tilde ~= nil and next_tilde < pos) then
					tilde_checked = true
					next_tilde = find_in_range(text, "~~~", pos, to_byte)
				end
				if next_tick ~= nil and next_tilde ~= nil then
					next_marker = next_tick < next_tilde and next_tick or next_tilde
				else
					next_marker = next_tick or next_tilde
				end
			end
			if next_marker == nil then
				return fence
			end
		end
		line_start = line_end + 1
		first_line = false
	end
	return fence
end

local function closing_suffix_len(last_byte, fence)
	if fence == nil then
		return 0
	end
	return #fence.marker + ((last_byte ~= nil and is_crlf(last_byte)) and 0 or 1)
end

local function closing_suffix_for(last_byte, fence)
	if fence == nil then
		return ""
	end
	local sep = (last_byte ~= nil and is_crlf(last_byte)) and "" or "\n"
	return sep .. fence.marker
end

local function preferred_boundary_byte(text, min_byte, end_byte)
	local last_byte = end_byte - 1
	for i = 1, 2 do
		local sep = i == 1 and "\n\n" or "\n"
		local last_at
		local from = min_byte
		while true do
			local first, last = text:find(sep, from, true)
			if not first or last > last_byte then
				break
			end
			last_at = last + 1
			from = first + 1
		end
		if last_at ~= nil then
			return last_at
		end
	end
	return text_last_space_end(text, min_byte, last_byte)
end

local function utf8_floor(text, valid_utf8, pos)
	if valid_utf8 then
		return utf8.offset(text, 0, pos)
	end
	return pos
end

local function prev_char(text, valid_utf8, pos)
	if valid_utf8 then
		return utf8.offset(text, -1, pos)
	end
	return pos - 1
end

local function midpoint_byte(text, valid_utf8, cursor, end_byte)
	if valid_utf8 then
		local seg_cp = utf8.len(text, cursor, end_byte - 1)
		return utf8.offset(text, math.max(1, seg_cp // 2) + 1, cursor) or end_byte
	end
	return cursor + math.max(1, (end_byte - cursor) // 2)
end

function markdown.split(text, limit)
	if not values.int(limit) or limit <= 0 then
		errors.raise("ValueError", "limit must be positive")
	end
	local text_len = #text
	if text_len == 0 then
		return { text }
	end
	local valid_utf8 = utf8.len(text) ~= nil

	local chunks = {}
	local cursor = 1
	local fence = nil

	while cursor <= text_len do
		local prefix = fence ~= nil and (fence.opening .. "\n") or ""
		local prefix_bytes = #prefix
		local budget = limit - prefix_bytes
		if budget <= 0 then
			errors.raise("ValueError", "markdown fence overhead exceeds the provider limit")
		end
		local end_byte = math.min(text_len + 1, cursor + budget)
		if end_byte <= text_len then
			end_byte = utf8_floor(text, valid_utf8, end_byte)
		end
		if end_byte <= cursor then
			errors.raise("ValueError", "markdown fence overhead exceeds the provider limit")
		end

		local prev_byte = cursor > 1 and text:byte(cursor - 1) or nil
		local line_start = fence ~= nil or cursor == 1 or is_crlf(prev_byte)

		local next_fence, last_byte
		while true do
			local term_byte = end_byte <= text_len and text:byte(end_byte) or nil
			next_fence = advance_fence_slice(fence, text, cursor, end_byte - 1, line_start,
				end_byte > text_len or is_crlf(term_byte))
			last_byte = end_byte > cursor and text:byte(end_byte - 1) or (prefix_bytes > 0 and prefix:byte(prefix_bytes) or nil)
			if prefix_bytes + (end_byte - cursor) + closing_suffix_len(last_byte, next_fence) <= limit then
				break
			end
			end_byte = prev_char(text, valid_utf8, end_byte)
			if end_byte <= cursor then
				errors.raise("ValueError", "markdown fence closure exceeds the provider limit")
			end
		end

		if end_byte <= text_len then
			local min_byte = midpoint_byte(text, valid_utf8, cursor, end_byte)
			local pref = preferred_boundary_byte(text, min_byte, end_byte)
			if pref ~= nil and pref > cursor then
				local pref_term = pref <= text_len and text:byte(pref) or nil
				local pref_fence = advance_fence_slice(fence, text, cursor, pref - 1, line_start,
					pref > text_len or is_crlf(pref_term))
				local pref_last = text:byte(pref - 1)
				if prefix_bytes + (pref - cursor) + closing_suffix_len(pref_last, pref_fence) <= limit then
					end_byte = pref
					next_fence = pref_fence
					last_byte = pref_last
				end
			end
		end

		local suffix = closing_suffix_for(last_byte, next_fence)
		if prefix_bytes == 0 and #suffix == 0 and cursor == 1 and end_byte > text_len then
			chunks[#chunks + 1] = text
		else
			chunks[#chunks + 1] = prefix .. text:sub(cursor, end_byte - 1) .. suffix
		end
		cursor = end_byte
		fence = next_fence
	end
	return chunks
end

return markdown
