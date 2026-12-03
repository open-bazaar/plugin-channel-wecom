-- Fence-aware Markdown splitter measuring UTF-8 bytes.
-- Matches 0.3 bazaar_contrib_wecom.markdown without intermediate offset/line tables.
local errors = require "errors"
local values = require "values"

local markdown = {}

-- Exact UTF-8 widths of Python 3 str.isspace() (29 Unicode codepoints) for fence and boundary scans.
local function space_width_at(s, pos, limit)
	local b1 = s:byte(pos)
	if b1 == 32 or (b1 >= 9 and b1 <= 13) or (b1 >= 28 and b1 <= 31) then
		return 1
	end
	if b1 == 0xC2 and pos < limit then
		local b2 = s:byte(pos + 1)
		if b2 == 0x85 or b2 == 0xA0 then
			return 2
		end
	elseif pos + 2 <= limit then
		if b1 == 0xE3 then
			if s:byte(pos + 1) == 0x80 and s:byte(pos + 2) == 0x80 then
				return 3
			end
		elseif b1 == 0xE2 then
			local b2 = s:byte(pos + 1)
			local b3 = s:byte(pos + 2)
			if b2 == 0x80 and ((b3 >= 0x80 and b3 <= 0x8A) or b3 == 0xA8 or b3 == 0xA9 or b3 == 0xAF) then
				return 3
			elseif b2 == 0x81 and b3 == 0x9F then
				return 3
			end
		elseif b1 == 0xE1 then
			if s:byte(pos + 1) == 0x9A and s:byte(pos + 2) == 0x80 then
				return 3
			end
		end
	end
	return 0
end

local function space_width_before(s, pos, min_pos)
	local b = s:byte(pos)
	if b == 32 or (b >= 9 and b <= 13) or (b >= 28 and b <= 31) then
		return 1
	end
	if b >= 0x80 and b <= 0xAF then
		if pos - 1 >= min_pos and (b == 0x85 or b == 0xA0) and s:byte(pos - 1) == 0xC2 then
			return 2
		end
		if pos - 2 >= min_pos then
			local b2 = s:byte(pos - 1)
			local b1 = s:byte(pos - 2)
			if b1 == 0xE3 and b2 == 0x80 and b == 0x80 then
				return 3
			elseif b1 == 0xE2 then
				if b2 == 0x80 and ((b >= 0x80 and b <= 0x8A) or b == 0xA8 or b == 0xA9 or b == 0xAF) then
					return 3
				elseif b2 == 0x81 and b == 0x9F then
					return 3
				end
			elseif b1 == 0xE1 and b2 == 0x9A and b == 0x80 then
				return 3
			end
		end
	end
	return 0
end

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

local function advance_fence_slice(fence, text, from_byte, to_byte, initial_line_boundary, terminal_line_complete)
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
		local last_line = line_end == to_byte
		local ends_crlf = is_crlf(text:byte(line_end))
		local complete = (not first_line or initial_line_boundary)
			and (ends_crlf or (last_line and terminal_line_complete))
		if complete then
			local s_start = line_start
			while s_start <= line_end do
				local sw = space_width_at(text, s_start, line_end)
				if sw == 0 then
					break
				end
				s_start = s_start + sw
			end
			if s_start <= line_end then
				local first_byte = text:byte(s_start)
				if fence == nil then
					if first_byte == 96 or first_byte == 126 then -- '`' or '~'
						local s_end = line_end
						while s_end > s_start do
							local sw = space_width_before(text, s_end, s_start)
							if sw == 0 then
								break
							end
							s_end = s_end - sw
						end
						local marker_end = s_start
						while marker_end <= s_end and text:byte(marker_end) == first_byte do
							marker_end = marker_end + 1
						end
						local marker_len = marker_end - s_start
						if marker_len >= 3 then
							local has_backtick = first_byte == 96 and text:find("`", marker_end, true)
							if not has_backtick or has_backtick > s_end then
								fence = {
									marker = text:sub(s_start, marker_end - 1),
									opening = text:sub(s_start, s_end),
								}
							end
						end
					end
				elseif first_byte == fence.marker:byte(1) then
					local marker_end = s_start
					while marker_end <= line_end and text:byte(marker_end) == first_byte do
						marker_end = marker_end + 1
					end
					if marker_end - s_start >= #fence.marker then
						local rest = marker_end
						while rest <= line_end do
							local sw = space_width_at(text, rest, line_end)
							if sw == 0 then
								break
							end
							rest = rest + sw
						end
						if rest > line_end then
							fence = nil
						end
					end
				end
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
	for pos = last_byte, min_byte, -1 do
		if space_width_before(text, pos, min_byte) > 0 then
			return pos + 1
		end
	end
	return nil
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
