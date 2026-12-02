-- JSON type checks and small string helpers.
local bcn = require "bcn"

local values = {}

values.EMPTY = {}

local ARRAY = getmetatable(bcn.json.array())

function values.null(v)
	return v == nil or v == bcn.json.null
end

function values.int(v)
	return math.type(v) == "integer"
end

function values.number(v)
	return type(v) == "number"
end

function values.str(v)
	return type(v) == "string"
end

function values.bool(v)
	return type(v) == "boolean"
end

function values.list(v)
	return type(v) == "table" and getmetatable(v) == ARRAY
end

function values.map(v)
	return type(v) == "table" and getmetatable(v) ~= ARRAY
end

function values.truthy(v)
	if values.null(v) or v == false or v == "" or v == 0 then
		return false
	end
	if type(v) == "table" then
		return next(v) ~= nil
	end
	return true
end

-- Exact UTF-8 widths of Python 3 str.isspace() (29 Unicode codepoints).
function values.space_width_at(s, pos, limit)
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

function values.space_width_before(s, pos, min_pos)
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

local space_width_at = values.space_width_at
local space_width_before = values.space_width_before

function values.is_blank(s)
	local n = #s
	local i = 1
	while i <= n do
		local sw = space_width_at(s, i, n)
		if sw == 0 then
			return false
		end
		i = i + sw
	end
	return true
end

function values.strip(s)
	local n = #s
	if n == 0 then
		return ""
	end
	local i = 1
	while i <= n do
		local sw = space_width_at(s, i, n)
		if sw == 0 then
			break
		end
		i = i + sw
	end
	if i > n then
		return ""
	end
	local j = n
	while j > i do
		local sw = space_width_before(s, j, i)
		if sw == 0 then
			break
		end
		j = j - sw
	end
	if i == 1 and j == n then
		return s
	end
	return s:sub(i, j)
end

function values.starts(s, prefix)
	return s:find(prefix, 1, true) == 1
end

function values.replace(s, old, new)
	if old == "" then
		return s
	end
	local first, last = s:find(old, 1, true)
	if not first then
		return s
	end
	local next_first, next_last = s:find(old, last + 1, true)
	if not next_first then
		return s:sub(1, first - 1) .. new .. s:sub(last + 1)
	end
	local out = { s:sub(1, first - 1), new }
	local at = last + 1
	first, last = next_first, next_last
	while first do
		out[#out + 1] = s:sub(at, first - 1)
		out[#out + 1] = new
		at = last + 1
		first, last = s:find(old, at, true)
	end
	out[#out + 1] = s:sub(at)
	return table.concat(out)
end

function values.length(s)
	return utf8.len(s) or #s
end

function values.prefix(s, n)
	if not utf8.len(s) then
		return s:sub(1, n)
	end
	local stop = utf8.offset(s, n + 1)
	return stop and s:sub(1, stop - 1) or s
end

function values.str_of(v)
	if type(v) == "string" then
		return v
	end
	if values.null(v) then
		return "None"
	end
	if type(v) == "table" then
		return bcn.json.encode(v)
	end
	return tostring(v)
end

return values
