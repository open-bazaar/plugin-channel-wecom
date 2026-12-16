-- Project WeCom native topics, posts and replies onto the Channel contract.
local bcn = require "bcn"
local errors = require "errors"
local identity = require "identity"
local markdown = require "markdown"
local outbound = require "outbound"
local topic_api = require "topic_api"
local values = require "values"

local topic = {}

local CONTENT_BYTES <const> = 20480
local SPLIT_BYTES <const> = CONTENT_BYTES - 1024
local ROOT_MESSAGE_ID <const> = "channel"
local READ_MARKER <const> = 69
local REACTION_ACTION_ADD <const> = 1
local REACTION_TIMEOUT_MS <const> = 10000
local MAX_CHAT_RECORD_DEPTH <const> = 3
local CHAT_RECORD_PREFIX <const> = "${inline_chat_record:"
local RETRY_DELAYS_MS = { 1000, 2000, 4000 }
local CHAT_RECORD_RETRY_DELAYS_MS = { 3000, 3000, 4000, 5000 }
local TERMINAL_TURN_TYPES = { completed = true, failed = true, cancelled = true, interrupted = true }
local EMPTY_BATCH = { "" }

local function copy(t)
	local out = {}
	for k, v in pairs(t) do
		out[k] = v
	end
	return out
end

local function is_mention_prefix_blocked(b)
	if b == nil then
		return false
	end
	return (b >= 48 and b <= 57) -- 0-9
		or (b >= 65 and b <= 90) -- A-Z
		or (b >= 97 and b <= 122) -- a-z
		or b == 95 -- _
		or b == 64 -- @
		or b == 92 -- \
end

local function is_mention_suffix_blocked(b)
	if b == nil then
		return false
	end
	return (b >= 48 and b <= 57) -- 0-9
		or (b >= 65 and b <= 90) -- A-Z
		or (b >= 97 and b <= 122) -- a-z
		or b == 95 -- _
		or b == 46 -- .
		or b == 45 -- -
end

-- next_markdown_literal finds the byte span [s, e] of the next Markdown literal
-- starting at or after from_pos.
local function match_fenced_at(text, pos)
	local n = #text
	local spaces = 0
	while pos + spaces <= n and spaces < 3 and text:byte(pos + spaces) == 32 do
		spaces = spaces + 1
	end
	local m_start = pos + spaces
	if m_start > n then
		return nil
	end
	local ch = text:byte(m_start)
	if ch ~= 96 and ch ~= 126 then
		return nil
	end
	local m_end = m_start
	while m_end <= n and text:byte(m_end) == ch do
		m_end = m_end + 1
	end
	local m_len = m_end - m_start
	if m_len < 3 then
		return nil
	end
	local nl = text:find("\n", m_end, true)
	if not nl then
		return nil
	end
	local fence = string.rep(string.char(ch), m_len)
	local line_pos = nl + 1
	while line_pos <= n do
		local line_end = text:find("\n", line_pos, true)
		local stop = line_end and (line_end - 1) or n
		local sp = 0
		while line_pos + sp <= stop and sp < 3 and text:byte(line_pos + sp) == 32 do
			sp = sp + 1
		end
		local c_start = line_pos + sp
		if text:sub(c_start, c_start + m_len - 1) == fence then
			local k = c_start + m_len
			while k <= stop and (text:byte(k) == 96 or text:byte(k) == 126) do
				k = k + 1
			end
			while k <= stop and (text:byte(k) == 32 or text:byte(k) == 9) do
				k = k + 1
			end
			if k > stop then
				return line_end or n
			end
		end
		if not line_end then
			break
		end
		line_pos = line_end + 1
	end
	return nil
end

local function match_literal_at(text, pos)
	local n = #text
	local at_line_start = (pos == 1 or text:byte(pos - 1) == 10)
	if at_line_start then
		local fend = match_fenced_at(text, pos)
		if fend ~= nil then
			return fend
		end
		if text:sub(pos, pos + 3) == "    " then
			local nl = text:find("\n", pos + 4, true)
			return nl or n
		end
	end
	local b = text:byte(pos)
	if b == 96 then -- inline code `...`
		local run_end = pos
		while run_end <= n and text:byte(run_end) == 96 do
			run_end = run_end + 1
		end
		local run_len = run_end - pos
		local ticks = string.rep("`", run_len)
		local search = run_end
		while search <= n do
			local f, l = text:find(ticks, search, true)
			if not f then
				break
			end
			if text:byte(f - 1) ~= 96 and text:byte(l + 1) ~= 96 then
				return l
			end
			search = l + 1
		end
	elseif b == 33 and text:byte(pos + 1) == 91 or b == 91 then -- ![...](...) or [...] (...)
		local open_b = b == 33 and (pos + 1) or pos
		local close_b = text:find("]", open_b + 1, true)
		if close_b and not text:sub(open_b + 1, close_b - 1):find("\n", 1, true)
			and text:byte(close_b + 1) == 40 then
			local close_p = text:find(")", close_b + 2, true)
			if close_p and not text:sub(close_b + 2, close_p - 1):find("\n", 1, true) then
				return close_p
			end
		end
	elseif b == 60 then -- <...>
		local close_a = text:find(">", pos + 1, true)
		if close_a and close_a > pos + 1 and not text:sub(pos + 1, close_a - 1):find("\n", 1, true) then
			return close_a
		end
	end
	return nil
end

local function by_longer_id(a, b)
	if #a ~= #b then
		return #a > #b
	end
	return a < b
end

local function replace_mention_segment(body, ids, mentions, placeholders, placeholder_count, seg, seg_start)
	if not seg:find("@", 1, true) then
		return seg, placeholder_count
	end
	local out = {}
	local pos = 1
	local len = #seg
	local body_len = #body
	while pos <= len do
		local at = seg:find("@", pos, true)
		if not at then
			out[#out + 1] = seg:sub(pos)
			break
		end
		local prev_byte = at > 1 and seg:byte(at - 1) or (seg_start > 1 and body:byte(seg_start - 1) or nil)
		local matched_id
		if not is_mention_prefix_blocked(prev_byte) then
			for i = 1, #ids do
				local uid = ids[i]
				local uend = at + #uid
				if uend <= len and seg:sub(at + 1, uend) == uid then
					local next_byte = uend < len and seg:byte(uend + 1)
						or (seg_start + len - 1 < body_len and body:byte(seg_start + len) or nil)
					if not is_mention_suffix_blocked(next_byte) then
						matched_id = uid
						break
					end
				end
			end
		end
		if matched_id ~= nil then
			if at > pos then
				out[#out + 1] = seg:sub(pos, at - 1)
			end
			local ph = placeholders[matched_id]
			if ph == nil then
				if placeholder_count == 8 then
					errors.raise("ValueError", "WeCom supports at most eight distinct mentions per message")
				end
				ph = "mention_" .. tostring(placeholder_count)
				placeholder_count = placeholder_count + 1
				placeholders[matched_id] = ph
				mentions[#mentions + 1] = {
					placeholder = ph,
					member = { type = 0, userid = matched_id },
				}
			end
			out[#out + 1] = "${inline_mention:" .. ph .. "}"
			pos = at + #matched_id + 1
		else
			out[#out + 1] = seg:sub(pos, at)
			pos = at + 1
		end
	end
	return table.concat(out), placeholder_count
end

-- mention_content turns explicit human @userid handles outside Markdown literals into native mentions.
function topic.mention_content(body, members)
	if not body:find("@", 1, true) or members == nil or #members == 0 then
		return body, values.EMPTY
	end
	local id_set = {}
	local ids = {}
	for i = 1, #members do
		local m = members[i]
		if m.type == 0 and values.str(m.id) and m.id ~= "" and not id_set[m.id] then
			id_set[m.id] = true
			ids[#ids + 1] = m.id
		end
	end
	if #ids == 0 then
		return body, values.EMPTY
	end
	if #ids > 1 then
		table.sort(ids, by_longer_id)
	end

	local mentions = {}
	local placeholders = {}
	local placeholder_count = 0
	local out = {}
	local n = #body
	local seg_start = 1
	local pos = 1
	while pos <= n do
		local lit_end = match_literal_at(body, pos)
		if lit_end ~= nil then
			if pos > seg_start then
				local rep
				rep, placeholder_count = replace_mention_segment(body, ids, mentions, placeholders, placeholder_count,
					body:sub(seg_start, pos - 1), seg_start)
				out[#out + 1] = rep
			end
			out[#out + 1] = body:sub(pos, lit_end)
			pos = lit_end + 1
			seg_start = pos
		else
			pos = pos + 1
		end
	end
	if seg_start <= n then
		local rep
		rep, placeholder_count = replace_mention_segment(body, ids, mentions, placeholders, placeholder_count,
			body:sub(seg_start), seg_start)
		out[#out + 1] = rep
	end
	return #out == 1 and out[1] or table.concat(out), #mentions > 0 and mentions or values.EMPTY
end

function topic.topic_message(address, opts)
	local pid = address:provider_thread_id()
	local sender_kind = opts.creator.type == 0 and "human" or "agent"
	local metadata = {
		sender_kind = sender_kind,
		threaded = address.post_id ~= nil,
	}
	if opts.approved then
		metadata.review = "approved"
	end
	if opts.parent_id ~= nil then
		metadata.provider_reply_to_message_id = opts.parent_id
	end
	return {
		id = bcn.uuid.v5(bcn.uuid.url, "bcn:" .. pid .. ":message:" .. opts.provider_id),
		thread_id = bcn.uuid.v5(bcn.uuid.url, "bcn:" .. pid),
		channel_session_id = bcn.uuid.v5(bcn.uuid.url, pid),
		target = {
			kind = "group",
			thread_id = pid,
			reply_to_message_id = opts.parent_id,
		},
		sender = { id = opts.creator.id, kind = sender_kind },
		body = opts.body,
		target_presentation = { display_name = opts.name },
		provider_chat_id = address.topic_id,
		provider_message_id = opts.provider_id,
		edit_version = opts.edit_version,
		occurred_at_ms = opts.occurred_at_s * 1000,
		received_at_ms = bcn.now(),
		attachments = opts.attachments or values.EMPTY,
		mentions_agent = opts.mentions_agent == true,
		notifies_runtime = opts.notifies_runtime ~= false,
		metadata = metadata,
	}
end

local function non_empty_str(v)
	return values.str(v) and v ~= ""
end

local function parse_topic_event(body)
	if not values.map(body) then
		return nil
	end
	if not non_empty_str(body.msgid) or not values.int(body.create_time)
		or not non_empty_str(body.aibotid) or not non_empty_str(body.topic_id)
		or body.msgtype ~= "event" then
		return nil
	end
	local actor = body["from"]
	if not values.map(actor) then
		return nil
	end
	local has_user = non_empty_str(actor.userid)
	local has_bot = non_empty_str(actor.aibotid)
	if has_user == has_bot then
		return nil
	end
	local ev = body.event
	if not values.map(ev) or not values.str(ev.eventtype) then
		return nil
	end
	local etype = ev.eventtype
	if etype == "topic_at_bot" then
		local sub = ev.topic_at_bot
		if not values.map(sub) or not non_empty_str(sub.post_id) then
			return nil
		end
		if not values.null(sub.reply_id) and not non_empty_str(sub.reply_id) then
			return nil
		end
	elseif etype == "topic_event" then
		local sub = ev.topic_event
		if not values.map(sub) or not non_empty_str(sub.post_id)
			or not (sub.type == 1 or sub.type == 2 or sub.type == 3) then
			return nil
		end
		if not values.null(sub.reply_id) and not non_empty_str(sub.reply_id) then
			return nil
		end
	elseif etype == "topic_reply_event" then
		local sub = ev.topic_reply_event
		if not values.map(sub) or not non_empty_str(sub.post_id) or not non_empty_str(sub.reply_id)
			or not (sub.type == 1 or sub.type == 2 or sub.type == 3) then
			return nil
		end
	elseif etype == "topic_bot_join_leave" then
		local sub = ev.topic_bot_join_leave
		if not values.map(sub) or not (sub.change_type == 1 or sub.change_type == 2) then
			return nil
		end
	end
	return {
		msgid = body.msgid,
		create_time = body.create_time,
		aibotid = body.aibotid,
		topic_id = body.topic_id,
		actor = {
			userid = has_user and actor.userid or nil,
			aibotid = has_bot and actor.aibotid or nil,
		},
		event = ev,
	}
end

local function creator_of(ev)
	if ev.actor.userid ~= nil then
		return { type = 0, id = ev.actor.userid, userid = ev.actor.userid }
	end
	return { type = 1, id = ev.actor.aibotid, aibotid = ev.actor.aibotid }
end

local function sanitize_inline(s)
	if not s:find("[\r\n]") then
		return s
	end
	return bcn.text.trim((s:gsub("[\r\n]+", " ")))
end

local function format_utc_time(ts)
	if not values.int(ts) or ts < 0 or ts > 253402300799 then
		return nil
	end
	local sec <const> = ts % 60
	local rem = ts // 60
	local min <const> = rem % 60
	rem = rem // 60
	local hour <const> = rem % 24
	local z <const> = (rem // 24) + 719468
	local era <const> = z // 146097
	local doe <const> = z - era * 146097
	local yoe <const> = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
	local y = yoe + era * 400
	local doy <const> = doe - (365 * yoe + yoe // 4 - yoe // 100)
	local mp <const> = (5 * doy + 2) // 153
	local d <const> = doy - (153 * mp + 2) // 5 + 1
	local m <const> = mp < 10 and (mp + 3) or (mp - 9)
	if m <= 2 then
		y = y + 1
	end
	return string.format("%04d-%02d-%02d %02d:%02d:%02dZ", y, m, d, hour, min, sec)
end

local function format_chat_record_sender(from)
	if not values.map(from) then
		return "unknown"
	end
	if from.type == 2 then
		return non_empty_str(from.name) and sanitize_inline(from.name) or "unknown"
	end
	if non_empty_str(from.id) then
		return sanitize_inline(from.id)
	end
	if non_empty_str(from.name) then
		return sanitize_inline(from.name)
	end
	return "unknown"
end

local function indent_multiline(text, prefix)
	if text:find("\r", 1, true) then
		text = bcn.text.replace(bcn.text.replace(text, "\r\n", "\n"), "\r", "\n")
	end
	if not text:find("\n", 1, true) then
		return text
	end
	return bcn.text.replace(text, "\n", "\n" .. prefix)
end

local function add_chat_record_media(media, kind, label_prefix, state)
	local raw_name = (values.map(media) and non_empty_str(media.file_name)) and sanitize_inline(media.file_name) or nil
	local url = (values.map(media) and non_empty_str(media.url)) and media.url or nil
	if url ~= nil then
		state[kind] = state[kind] + 1
		local name = raw_name or ("chat-record-" .. kind .. "-" .. tostring(state[kind]))
		local entry = {
			name = name,
			kind = kind,
			state = "ready",
			ref = {
				kind = "topic",
				item = {
					download_url = url,
					cookie_name = "",
					cookie_value = "",
				},
				name = name,
				media_kind = kind,
			},
		}
		if state.atts == values.EMPTY then
			state.atts = { entry }
		else
			state.atts[#state.atts + 1] = entry
		end
		return "[" .. label_prefix .. ": " .. name .. "]"
	end
	if raw_name ~= nil then
		return "[" .. label_prefix .. ": " .. raw_name .. "]"
	end
	return "[" .. label_prefix .. "]"
end

local format_chat_record_items

local function format_chat_record_entry(entry, depth, state)
	local sender = format_chat_record_sender(entry["from"])
	local ts = format_utc_time(entry.send_time)
	local header = ts ~= nil and ("- " .. sender .. " (" .. ts .. "):") or ("- " .. sender .. ":")
	local mtype = entry.msgtype
	if mtype == "text" then
		local content = (values.map(entry.text) and values.str(entry.text.content)) and entry.text.content or ""
		if content == "" then
			return header
		end
		return header .. " " .. indent_multiline(content, "  ")
	end
	if mtype == "image" then
		return header .. " " .. add_chat_record_media(entry.image, "image", "Image", state)
	end
	if mtype == "file" then
		return header .. " " .. add_chat_record_media(entry.file, "file", "File", state)
	end
	if mtype == "video" then
		return header .. " " .. add_chat_record_media(entry.video, "video", "Video", state)
	end
	if mtype == "mixed" then
		local sub_items = (values.map(entry.mixed) and values.list(entry.mixed.msg_item))
			and entry.mixed.msg_item or values.EMPTY
		local n_sub = #sub_items
		if n_sub == 0 then
			return header .. " [Empty mixed message]"
		end
		local parts = table.create(n_sub, 0)
		local pcount = 0
		for i = 1, n_sub do
			local sub = sub_items[i]
			if values.map(sub) then
				local stype = sub.msgtype
				if stype == "text" then
					local content = (values.map(sub.text) and values.str(sub.text.content)) and sub.text.content or ""
					if content ~= "" then
						pcount = pcount + 1
						parts[pcount] = content
					end
				elseif stype == "image" then
					pcount = pcount + 1
					parts[pcount] = add_chat_record_media(sub.image, "image", "Image", state)
				elseif non_empty_str(stype) then
					pcount = pcount + 1
					parts[pcount] = "[Unsupported message type: " .. sanitize_inline(stype) .. "]"
				end
			end
		end
		if pcount == 0 then
			return header .. " [Empty mixed message]"
		end
		local joined = pcount == 1 and parts[1] or table.concat(parts, "\n", 1, pcount)
		return header .. " " .. indent_multiline(joined, "  ")
	end
	if mtype == "merged_msg" then
		if depth >= MAX_CHAT_RECORD_DEPTH then
			return header .. " [Nested chat record omitted]"
		end
		local nested_items = (values.map(entry.merged_msg) and values.list(entry.merged_msg.msg_item))
			and entry.merged_msg.msg_item or values.EMPTY
		local nested = format_chat_record_items(nested_items, depth + 1, false, state)
		if nested:find("\n", 1, true) ~= nil then
			return header .. "\n  " .. indent_multiline(nested, "  ")
		end
		return header .. " " .. nested
	end
	local label = non_empty_str(mtype) and sanitize_inline(mtype) or "unknown"
	return header .. " [Unsupported message type: " .. label .. "]"
end

format_chat_record_items = function(items, depth, partial, state)
	if depth > MAX_CHAT_RECORD_DEPTH then
		return "[Nested chat record omitted]"
	end
	local n = values.list(items) and #items or 0
	if n == 0 then
		return partial and "[Chat record: media is still processing]" or "[Chat record (empty)]"
	end
	local lines = table.create(n + (partial and 3 or 2), 0)
	local count = 1
	lines[1] = "[Chat record]"
	for i = 1, n do
		local entry = items[i]
		if values.map(entry) then
			count = count + 1
			lines[count] = format_chat_record_entry(entry, depth, state)
		end
	end
	if count == 1 then
		return partial and "[Chat record: media is still processing]" or "[Chat record (empty)]"
	end
	if partial then
		count = count + 1
		lines[count] = "- [Some media in chat record is still processing]"
	end
	count = count + 1
	lines[count] = "[/Chat record]"
	return table.concat(lines, "\n", 1, count)
end

local function replace_chat_record_tokens(body, records, replacements)
	local n_records <const> = #records
	if n_records == 1 then
		local rec <const> = records[1]
		local expanded <const> = replacements[rec.placeholder]
		local token <const> = CHAT_RECORD_PREFIX .. rec.placeholder .. "}"
		if body:find(token, 1, true) ~= nil then
			return bcn.text.replace(body, token, expanded)
		end
		if expanded ~= "" then
			return body ~= "" and (body .. "\n" .. expanded) or expanded
		end
		return body
	end
	local used = table.create(0, n_records)
	local out
	local copy_from = 1
	local scan_pos = 1
	local len <const> = #body
	local prefix_len <const> = #CHAT_RECORD_PREFIX
	while scan_pos <= len do
		local start_at = body:find(CHAT_RECORD_PREFIX, scan_pos, true)
		if start_at == nil then
			break
		end
		local close_at = body:find("}", start_at + prefix_len, true)
		if close_at == nil then
			break
		end
		local ph = body:sub(start_at + prefix_len, close_at - 1)
		local expanded = replacements[ph]
		if expanded ~= nil then
			if out == nil then
				out = {}
			end
			if start_at > copy_from then
				out[#out + 1] = body:sub(copy_from, start_at - 1)
			end
			out[#out + 1] = expanded
			used[ph] = true
			copy_from = close_at + 1
			scan_pos = copy_from
		else
			scan_pos = start_at + prefix_len
		end
	end
	if out ~= nil and copy_from <= len then
		out[#out + 1] = body:sub(copy_from)
	end
	local rendered = out ~= nil and table.concat(out) or body
	local extra
	for i = 1, n_records do
		local ph = records[i].placeholder
		if not used[ph] then
			used[ph] = true
			local expanded = replacements[ph]
			if expanded ~= nil and expanded ~= "" then
				if extra == nil then
					extra = {}
				end
				extra[#extra + 1] = expanded
			end
		end
	end
	if extra == nil then
		return rendered
	end
	local suffix = #extra == 1 and extra[1] or table.concat(extra, "\n")
	return rendered ~= "" and (rendered .. "\n" .. suffix) or suffix
end

local TopicConversations = {}
TopicConversations.__index = TopicConversations

function topic.new(agent_id, bot_id, secret, emit, publish)
	return setmetatable({
		agent_id = agent_id,
		agent_addr = ".agent." .. bcn.instance.agent,
		bot_id = bot_id,
		emit = emit,
		publish = publish,
		client = topic_api.new(bot_id, secret),
		events = { head = 1, tail = 0 },
		event_waiter = nil,
		sleep_waiter = nil,
		names = {},
		roots = {},
		reviews = {},
		root_threads = {},
		reading = {},
		send_locked = false,
		send_waiters = {},
		in_flight = 0,
		drain_waiter = nil,
		stopping = true,
	}, TopicConversations)
end

function TopicConversations:start()
	self.client:start()
	self.stopping = false
	self.events = { head = 1, tail = 0 }
	self.reading = {}
	bcn.fork(function()
		local ok, err = pcall(self.run_worker, self)
		if not ok and not self.stopping then
			bcn.log.error("WeCom topic worker failed: %s", errors.message(err))
		end
	end)
end

function TopicConversations:stop(timeout_ms)
	self.stopping = true
	self.reading = {}
	local waiter = self.event_waiter
	if waiter ~= nil then
		self.event_waiter = nil
		bcn.wakeup(waiter)
	end
	local sleep_waiter = self.sleep_waiter
	if sleep_waiter ~= nil then
		self.sleep_waiter = nil
		bcn.wakeup(sleep_waiter)
	end
	if self.in_flight > 0 and timeout_ms > 0 then
		local co = coroutine.running()
		self.drain_waiter = co
		bcn.sleep(math.min(math.ceil(timeout_ms), bcn.timer_max_delay_ms), co)
		if self.drain_waiter == co then
			self.drain_waiter = nil
		end
	end
	self.client:close()
end

function TopicConversations:sleep_stoppable(delay_ms)
	if self.stopping then
		return false
	end
	if delay_ms <= 0 then
		return true
	end
	local co = coroutine.running()
	self.sleep_waiter = co
	bcn.sleep(math.min(math.ceil(delay_ms), bcn.timer_max_delay_ms), co)
	if self.sleep_waiter == co then
		self.sleep_waiter = nil
	end
	return not self.stopping
end

function TopicConversations:mark_read(item, target)
	if not values.map(item) or not values.map(target) then
		return
	end
	local ptype = values.map(item.payload) and item.payload.type or nil
	if TERMINAL_TURN_TYPES[ptype] then
		if next(self.reading) ~= nil then
			local key = tostring(item.session_id) .. "\0" .. tostring(item.turn_id) .. "\0" .. tostring(target.thread_id)
			self.reading[key] = nil
		end
		return
	end
	if self.stopping then
		return
	end
	local ok_addr, address = pcall(identity.parse_topic, target.thread_id)
	if not ok_addr or address == nil or address.bot_id ~= self.bot_id then
		return
	end
	local post_id, reply_id = identity.parse_topic_message_id(target.reply_to_message_id)
	if post_id == nil then
		return
	end
	if address.post_id ~= nil and address.post_id ~= post_id then
		return
	end
	local key = tostring(item.session_id) .. "\0" .. tostring(item.turn_id) .. "\0" .. tostring(target.thread_id)
	if self.reading[key] then
		return
	end
	self.reading[key] = true
	local topic_id <const> = address.topic_id
	bcn.fork(function()
		if self.stopping then
			return
		end
		local ok, err = pcall(
			self.client.post_emoji,
			self.client,
			topic_id,
			post_id,
			reply_id,
			READ_MARKER,
			REACTION_ACTION_ADD,
			bcn.monotonic_ms() + REACTION_TIMEOUT_MS
		)
		if not ok and not self.stopping then
			local kind = errors.is(err, "TopicApiError")
				and ("wecom_topic_" .. tostring(err.code))
				or errors.class(err)
			local msg = errors.is(err, "TopicApiError") and err.message or self.client:describe(err)
			self.publish("channel.reaction.failed", { emoji_type = READ_MARKER },
				{ kind = kind, message = msg })
		end
	end)
end

function TopicConversations:forget_review(event)
	if event.agent_id ~= self.agent_id then
		return
	end
	local topic_id = self.root_threads[event.thread_id]
	self.root_threads[event.thread_id] = nil
	if topic_id ~= nil then
		self.reviews[topic_id] = nil
	end
end

function TopicConversations:receive(body)
	if body.topic_id == nil then
		return false
	end
	if self.stopping then
		return true
	end
	local parsed = parse_topic_event(body)
	if parsed == nil then
		self.publish("channel.topic.event_filtered", { reason = "invalid_event" })
		return true
	end
	if parsed.aibotid ~= self.bot_id then
		self.publish("channel.topic.event_filtered", { reason = "identity_mismatch", msgid = parsed.msgid })
		return true
	end
	local q = self.events
	local tail = q.tail + 1
	q.tail = tail
	q[tail] = parsed
	local waiter = self.event_waiter
	if waiter ~= nil then
		self.event_waiter = nil
		bcn.wakeup(waiter)
	end
	return true
end

function TopicConversations:run_worker()
	local co = coroutine.running()
	while not self.stopping do
		local q = self.events
		if q.head > q.tail then
			q.head, q.tail = 1, 0
			self.event_waiter = co
			bcn.wait(co)
			if self.event_waiter == co then
				self.event_waiter = nil
			end
		else
			local head = q.head
			local ev = q[head]
			q[head] = nil
			if head == q.tail then
				q.head, q.tail = 1, 0
			else
				q.head = head + 1
			end
			local ok, err
			for attempt = 1, #RETRY_DELAYS_MS + 1 do
				ok, err = pcall(self.handle_event, self, ev)
				if ok then
					break
				end
				if not errors.is(err, "TopicApiError") or not err.transient or attempt > #RETRY_DELAYS_MS or self.stopping then
					break
				end
				if not self:sleep_stoppable(RETRY_DELAYS_MS[attempt]) then
					break
				end
			end
			if not ok and not self.stopping then
				if errors.is(err, "TopicApiError") then
					self.publish("channel.topic.event_failed", { msgid = ev.msgid },
						{ kind = "wecom_topic_" .. tostring(err.code), message = err.message })
				else
					local cls = errors.class(err)
					self.publish("channel.topic.event_failed", { msgid = ev.msgid },
						{ kind = cls, message = cls })
				end
			end
		end
	end
end

function TopicConversations:approved(topic_id)
	local review = self.reviews[topic_id]
	if review == nil then
		local root = identity.topic(self.bot_id, topic_id):provider_thread_id()
		local cs_id = bcn.uuid.v5(bcn.uuid.url, root)
		local th_id = bcn.uuid.v5(bcn.uuid.url, "bcn:" .. root)
		local session = bcn.call(self.agent_addr, "channel_session", cs_id, th_id)
		if session == nil then
			return false
		end
		review = session.review
		self.reviews[topic_id] = review
		self.root_threads[session.thread_id] = topic_id
	end
	return review == "approved"
end

function TopicConversations:refresh_name(topic_id)
	local res = self.client:call("topic/get_topic_list", {
		type = 0,
		topic_id_list = { topic_id },
	})
	if values.list(res.topic_list) then
		for _, item in ipairs(res.topic_list) do
			if values.map(item) and non_empty_str(item.topic_id) and values.str(item.topic_name) then
				self.names[item.topic_id] = item.topic_name
			end
		end
	end
	return self.names[topic_id] or topic_id
end

function TopicConversations:ensure_root(ev)
	local topic_id = ev.topic_id
	if self.roots[topic_id] then
		return
	end
	local name = self:refresh_name(topic_id)
	local is_approved = self:approved(topic_id)
	self.emit(topic.topic_message(identity.topic(self.bot_id, topic_id), {
		provider_id = ROOT_MESSAGE_ID,
		body = name,
		creator = creator_of(ev),
		occurred_at_s = ev.create_time,
		name = name,
		notifies_runtime = not is_approved,
		mentions_agent = true,
	}))
	self.roots[topic_id] = true
end

function TopicConversations:handle_event(ev)
	local native = ev.event
	if native.eventtype == "topic_bot_join_leave"
		and values.map(native.topic_bot_join_leave)
		and native.topic_bot_join_leave.change_type == 2 then
		self.roots[ev.topic_id] = nil
		self.names[ev.topic_id] = nil
		self.reviews[ev.topic_id] = nil
		for th, tid in pairs(self.root_threads) do
			if tid == ev.topic_id then
				self.root_threads[th] = nil
			end
		end
		return
	end
	self:ensure_root(ev)
	if native.eventtype == "topic_info_change" then
		local name = self:refresh_name(ev.topic_id)
		self.emit(topic.topic_message(identity.topic(self.bot_id, ev.topic_id), {
			provider_id = "channel:" .. ev.msgid,
			body = name,
			creator = creator_of(ev),
			occurred_at_s = ev.create_time,
			name = name,
			notifies_runtime = false,
			mentions_agent = true,
		}))
		return
	end
	local detail = native.topic_at_bot or native.topic_reply_event or native.topic_event
	if not values.map(detail) or ev.actor.aibotid == self.bot_id then
		return
	end
	local post_id = detail.post_id
	local reply_id = non_empty_str(detail.reply_id) and detail.reply_id or nil
	local address = identity.topic(self.bot_id, ev.topic_id, post_id)
	local provider_id = reply_id ~= nil
		and identity.reply_message_id(post_id, reply_id)
		or identity.post_message_id(post_id)
	local change_type = values.int(detail.type) and detail.type or 1
	local name = (self.names[ev.topic_id] or ev.topic_id) .. " · " .. post_id
	if change_type == 3 then
		self.emit(topic.topic_message(address, {
			provider_id = provider_id .. ":event:" .. ev.msgid,
			body = reply_id ~= nil and "[Reply deleted]" or "[Post deleted]",
			creator = creator_of(ev),
			occurred_at_s = ev.create_time,
			name = name,
			notifies_runtime = false,
			approved = self:approved(ev.topic_id),
		}))
		return
	end
	local current
	local parent_id
	if reply_id == nil then
		current = self.client:post_item(ev.topic_id, post_id)
	else
		current = self.client:reply_item(ev.topic_id, post_id, reply_id)
		parent_id = current.parent_reply_id ~= nil
			and identity.reply_message_id(post_id, current.parent_reply_id)
			or identity.post_message_id(post_id)
		if current.parent_reply_id ~= nil then
			local ok, parent = pcall(self.client.reply_item, self.client, ev.topic_id, post_id, current.parent_reply_id)
			if not ok then
				if errors.is(parent, "TopicApiError") and parent.transient then
					error(parent, 0)
				end
				local code = errors.is(parent, "TopicApiError") and tostring(parent.code) or errors.class(parent)
				self.publish("channel.topic.reference_unavailable", { msgid = ev.msgid },
					{ kind = "wecom_topic_" .. code, message = errors.message(parent) })
			else
				self:emit_content(address, parent, parent_id, ev, { name = name, quiet = true })
			end
		end
	end
	self:emit_content(address, current, provider_id, ev, {
		name = name,
		parent_id = parent_id,
		mention = native.topic_at_bot ~= nil,
		modified = change_type == 2,
	})
end

function TopicConversations:fetch_chat_record(topic_id, post_id, chat_record_id, ev)
	local max_attempts <const> = #CHAT_RECORD_RETRY_DELAYS_MS + 1
	local last_res
	for attempt = 1, max_attempts do
		if self.stopping then
			return nil, nil, true
		end
		local ok, res = pcall(self.client.chat_record, self.client, topic_id, post_id, chat_record_id)
		if not ok then
			if self.stopping then
				return nil, nil, true
			end
			if errors.is(res, "TopicApiError") and res.transient and attempt < max_attempts then
				if not self:sleep_stoppable(CHAT_RECORD_RETRY_DELAYS_MS[attempt]) then
					return nil, nil, true
				end
			else
				if last_res ~= nil then
					break
				end
				local code = errors.is(res, "TopicApiError") and tostring(res.code) or errors.class(res)
				local msg = errors.is(res, "TopicApiError") and res.message or self.client:describe(res)
				self.publish("channel.topic.chat_record_unavailable",
					{ msgid = ev ~= nil and ev.msgid or nil, chat_record_id = chat_record_id },
					{ kind = "wecom_topic_" .. code, message = msg })
				return nil, "[Chat record unavailable]", false
			end
		else
			if self.stopping then
				return nil, nil, true
			end
			last_res = res
			if res.status == 0 then
				return res, nil, false
			end
			if attempt < max_attempts then
				if not self:sleep_stoppable(CHAT_RECORD_RETRY_DELAYS_MS[attempt]) then
					return nil, nil, true
				end
			end
		end
	end
	self.publish("channel.topic.chat_record_partial",
		{ msgid = ev ~= nil and ev.msgid or nil, chat_record_id = chat_record_id })
	return last_res, nil, false
end

function TopicConversations:expand_chat_records(address, item, ev, body, atts)
	local records = item.inline_chat_record_list
	if item.is_recalled or records == nil or #records == 0 then
		return body, atts, false
	end
	local post_id = address.post_id or item.post_id
	local n_records <const> = #records
	local state = { atts = atts, image = 0, file = 0, video = 0 }
	local replacements = table.create(0, n_records)
	local fetched = n_records > 1 and table.create(0, n_records) or nil
	for i = 1, n_records do
		local rec <const> = records[i]
		local cid <const> = rec.chat_record_id
		local expanded = fetched ~= nil and fetched[cid] or nil
		if expanded == nil then
			local res, fallback, stopped = self:fetch_chat_record(address.topic_id, post_id, cid, ev)
			if stopped then
				return body, state.atts, true
			end
			if res ~= nil then
				expanded = format_chat_record_items(res.msg_item, 1, res.status == 1, state)
			else
				expanded = fallback
			end
			if fetched ~= nil then
				fetched[cid] = expanded
			end
		end
		replacements[rec.placeholder] = expanded
	end
	return replace_chat_record_tokens(body, records, replacements), state.atts, false
end

function TopicConversations:emit_content(address, item, provider_id, ev, opts)
	local own = item.creator.type == 1 and item.creator.id == self.bot_id
	if not opts.quiet and own then
		return
	end
	local body = bcn.text.replace(item.content, "${inline_mention_all}", "@all")
	local mention = opts.mention == true
	for _, m in ipairs(item.inline_mention_list) do
		body = bcn.text.replace(body, "${inline_mention:" .. m.placeholder .. "}", "@" .. m.member.id .. " ")
		if m.member.type == 1 and m.member.id == self.bot_id then
			mention = true
		end
	end
	local n_files = #item.inline_file_list
	local n_images = #item.image_list
	local atts = (n_files > 0 or n_images > 0) and table.create(n_files + n_images, 0) or values.EMPTY
	for i = 1, n_files do
		local f = item.inline_file_list[i]
		body = bcn.text.replace(body, "${inline_file:" .. f.placeholder .. "}", "[File: " .. f.file_name .. "]")
		atts[#atts + 1] = {
			name = f.file_name,
			kind = "file",
			state = "ready",
			ref = {
				kind = "topic",
				item = f,
				name = f.file_name,
				media_kind = "file",
			},
		}
	end
	for idx = 1, n_images do
		local img = item.image_list[idx]
		local base = "image-" .. tostring(idx)
		atts[#atts + 1] = {
			name = base,
			kind = "image",
			state = "ready",
			ref = {
				kind = "topic",
				item = img,
				name = base,
				media_kind = "image",
			},
		}
	end
	local stopped
	body, atts, stopped = self:expand_chat_records(address, item, ev, body, atts)
	if stopped then
		return
	end
	local edit_version
	local occurred_at_s = item.create_time
	if item.is_recalled then
		body = "[Content recalled]"
		if opts.modified then
			provider_id = provider_id .. ":event:" .. ev.msgid
		end
	elseif opts.modified then
		occurred_at_s = item.modify_time > 0 and item.modify_time or ev.create_time
		edit_version = tostring(occurred_at_s)
	end
	self.emit(topic.topic_message(address, {
		provider_id = provider_id,
		body = body,
		creator = item.creator,
		occurred_at_s = occurred_at_s,
		name = opts.name,
		attachments = atts,
		parent_id = opts.parent_id,
		mentions_agent = mention and not opts.quiet,
		notifies_runtime = not opts.quiet and not item.is_recalled,
		approved = self:approved(address.topic_id),
		edit_version = edit_version,
	}))
end

local function attempt_deadline(attempt)
	if values.map(attempt) and values.number(attempt.timeout_ms) then
		return bcn.monotonic_ms() + attempt.timeout_ms
	end
	return bcn.monotonic_ms() + 30000
end

function TopicConversations:acquire_send_lock(deadline)
	if deadline ~= nil and deadline - bcn.monotonic_ms() <= 0 then
		return false
	end
	if not self.send_locked then
		self.send_locked = true
		return true
	end
	local co = coroutine.running()
	local waiter = { co = co, granted = false, cancelled = false }
	self.send_waiters[#self.send_waiters + 1] = waiter
	if deadline ~= nil then
		local remaining = deadline - bcn.monotonic_ms()
		if remaining <= 0 then
			waiter.cancelled = true
			return false
		end
		bcn.sleep(math.min(math.ceil(remaining), bcn.timer_max_delay_ms), co)
		if not waiter.granted then
			waiter.cancelled = true
		end
	else
		bcn.wait(co)
	end
	return waiter.granted
end

function TopicConversations:release_send_lock()
	while #self.send_waiters > 0 do
		local next_w = table.remove(self.send_waiters, 1)
		if not next_w.cancelled then
			next_w.granted = true
			bcn.wakeup(next_w.co)
			return
		end
	end
	self.send_locked = false
end

function TopicConversations:with_sending(deadline, phase, fn, ...)
	if self.stopping then
		errors.raise_channel("ChannelConnectionError", "WeCom channel is stopping",
			{ phase = "connect", delivery = "not_sent" })
	end
	if not self:acquire_send_lock(deadline) then
		errors.raise_channel("ChannelTimeoutError", "WeCom topic send lock timed out",
			{ phase = phase, delivery = "not_sent" })
	end
	if self.stopping then
		self:release_send_lock()
		errors.raise_channel("ChannelConnectionError", "WeCom channel is stopping",
			{ phase = "connect", delivery = "not_sent" })
	end
	self.in_flight = self.in_flight + 1
	local ok, res = pcall(fn, self, ...)
	self.in_flight = self.in_flight - 1
	if self.in_flight == 0 and self.drain_waiter ~= nil then
		local dw = self.drain_waiter
		self.drain_waiter = nil
		bcn.wakeup(dw)
	end
	self:release_send_lock()
	if not ok then
		error(res, 0)
	end
	return res
end

function TopicConversations:prepare(request, address)
	local parent_reply_id
	local reference = request.target.reply_to_message_id
	if values.str(reference) and reference ~= "" then
		local ref = values.starts(reference, "context:") and reference:sub(9) or reference
		local kind_tag, raw_post, raw_reply = ref:match("^([^:]+):([^:]+):?(.*)$")
		if kind_tag == "post" or kind_tag == "reply" then
			local ok_p, post_id = pcall(bcn.url.unquote, raw_post)
			if not ok_p or post_id == "" then
				errors.raise_channel("ChannelRejectedError", "WeCom reply reference is invalid",
					{ phase = "prepare" })
			end
			if address.post_id ~= nil and address.post_id ~= post_id then
				errors.raise_channel("ChannelRejectedError", "WeCom reply reference belongs to another post",
					{ phase = "prepare" })
			end
			address = identity.topic(address.bot_id, address.topic_id, post_id)
			if kind_tag == "reply" and raw_reply ~= "" then
				local ok_r, rid = pcall(bcn.url.unquote, raw_reply)
				if not ok_r then
					errors.raise_channel("ChannelRejectedError", "WeCom reply reference is invalid",
						{ phase = "prepare" })
				end
				parent_reply_id = rid
			end
		end
	end

	local body_text = values.str(request.body) and request.body or ""
	local has_body = not bcn.text.is_blank(body_text)
	local batches = EMPTY_BATCH
	if has_body then
		local ok_md, split = pcall(markdown.split, body_text, SPLIT_BYTES)
		if not ok_md then
			errors.raise_channel("ChannelRejectedError", errors.message(split),
				{ phase = "prepare", code = "invalid_message" })
		end
		batches = split
	end

	local prepared = values.EMPTY
	if request.attachments and #request.attachments > 0 then
		local ok_att, list = pcall(outbound.prepare_attachments, request.attachments)
		if not ok_att then
			errors.raise_channel("ChannelRejectedError", errors.message(list),
				{ phase = "prepare", code = "invalid_message" })
		end
		prepared = list
	end

	local image_count, file_count = 0, 0
	for i = 1, #prepared do
		if prepared[i].media_type == "image" then
			image_count = image_count + 1
		else
			file_count = file_count + 1
		end
	end
	if image_count > 8 or file_count > 8 then
		outbound.release_stamps(prepared)
		errors.raise_channel("ChannelRejectedError",
			"WeCom supports at most eight files and eight images per message",
			{ phase = "prepare" })
	end
	if not has_body and #prepared == 0 then
		outbound.release_stamps(prepared)
		errors.raise_channel("ChannelRejectedError", "WeCom outbound message must not be empty",
			{ phase = "prepare" })
	end

	local state = {
		address = address,
		parent_reply_id = parent_reply_id,
		attachments = prepared,
		members = nil,
		files = file_count > 0 and table.create(file_count, 0) or values.EMPTY,
		images = image_count > 0 and table.create(image_count, 0) or values.EMPTY,
	}
	local prep_n = #prepared
	local batch_n = #batches
	local total_ops = prep_n + batch_n
	local ops = table.create(total_ops, 0)
	local descriptors = table.create(total_ops, 0)
	local pos = 0
	for index = 1, prep_n do
		pos = pos + 1
		ops[pos] = { kind = "upload", index = index }
		descriptors[pos] = { kind = "upload", message = nil, idempotent = false }
	end
	for index = 1, batch_n do
		local batch = batches[index]
		local is_last = (index == batch_n)
		local msg = copy(request)
		msg.body = batch
		msg.attachments = is_last and (request.attachments or values.EMPTY) or values.EMPTY
		pos = pos + 1
		ops[pos] = { kind = "message", batch = batch, is_last = is_last }
		descriptors[pos] = { kind = "message", message = msg, idempotent = false }
	end
	return descriptors, {
		channel = "topic",
		request = request,
		state = state,
		ops = ops,
		prepared = prepared,
	}
end

function TopicConversations:send_prepared_part(entry, index, attempt)
	local op = entry.ops[index]
	if op.kind == "upload" then
		return self:upload_part(entry.state, op.index, attempt)
	end
	return self:send_part(entry.request, entry.state, op.batch, op.is_last, attempt)
end

local function upload_part_locked(self, state, index, deadline)
	local att = state.attachments[index]
	local ok, media_id = pcall(self.upload_media, self, att, deadline)
	if not ok then
		if errors.is(media_id, "TopicApiError") then
			error(topic_api.channel_error(media_id, "upload"), 0)
		end
		errors.raise_channel("ChannelRejectedError", errors.message(media_id),
			{ phase = "upload", code = "invalid_attachment" })
	end
	if att.media_type == "image" then
		state.images[#state.images + 1] = { media_id = media_id }
	else
		state.files[#state.files + 1] = {
			placeholder = "file_" .. tostring(index - 1),
			media_id = media_id,
		}
	end
	return nil
end

function TopicConversations:upload_part(state, index, attempt)
	local deadline = attempt_deadline(attempt)
	return self:with_sending(deadline, "upload", upload_part_locked, state, index, deadline)
end

function TopicConversations:upload_media(att, deadline)
	local media_type = att.media_type == "image" and "image" or "file"
	local init = self.client:call("upload_media_init", {
		type = media_type,
		filename = att.descriptor.name,
		total_size = att.size_bytes,
		total_chunks = att.total_chunks,
		md5 = att.md5,
	}, deadline)
	if not non_empty_str(init.upload_id) then
		error(topic_api.error("upload_media_init", "invalid_response"), 0)
	end
	local chunk_body = {
		upload_id = init.upload_id,
		chunk_index = 0,
		base64_data = "",
	}
	for chunk_index = 0, att.total_chunks - 1 do
		local b64 = outbound.read_chunk_base64(att, chunk_index)
		chunk_body.chunk_index = chunk_index
		chunk_body.base64_data = b64
		self.client:call("upload_media_chunk", chunk_body, deadline)
		chunk_body.base64_data = ""
	end
	local finished = self.client:call("upload_media_finish", { upload_id = init.upload_id }, deadline)
	if not non_empty_str(finished.media_id) then
		error(topic_api.error("upload_media_finish", "invalid_response"), 0)
	end
	return finished.media_id
end

local function dispatch_topic_send(self, request, state, batch, is_last, deadline)
	if state.members == nil then
		if values.str(request.body) and request.body:find("@", 1, true) then
			state.members = self.client:members(state.address.topic_id, deadline)
		else
			state.members = values.EMPTY
		end
	end
	local body, mentions = topic.mention_content(batch, state.members)
	if #body > CONTENT_BYTES then
		errors.raise("ValueError", "WeCom expanded Markdown exceeds 20480 bytes")
	end
	local payload = {
		topic_id = state.address.topic_id,
		content = body,
	}
	if #mentions > 0 then
		payload.inline_mention_list = mentions
	end
	if is_last then
		if #state.files > 0 then
			payload.inline_file_list = state.files
		end
		if #state.images > 0 then
			payload.image_list = state.images
		end
	end
	local provider_id
	local should_expose = false
	if state.address.post_id == nil then
		local res = self.client:call("topic/send_post", payload, deadline)
		if not non_empty_str(res.post_id) then
			error(topic_api.error("topic/send_post", "invalid_response"), 0)
		end
		state.address = identity.topic(state.address.bot_id, state.address.topic_id, res.post_id)
		provider_id = identity.post_message_id(res.post_id)
		should_expose = true
	else
		payload.post_id = state.address.post_id
		if state.parent_reply_id ~= nil then
			payload.parent_reply_id = state.parent_reply_id
		end
		local res = self.client:call("topic/send_reply", payload, deadline)
		if not non_empty_str(res.reply_id) then
			error(topic_api.error("topic/send_reply", "invalid_response"), 0)
		end
		provider_id = identity.reply_message_id(state.address.post_id, res.reply_id)
	end
	return {
		status = "confirmed",
		provider_message_id = provider_id,
		provider_thread_id = state.address:provider_thread_id(),
	}, should_expose
end

local function send_part_locked(self, request, state, batch, is_last, deadline)
	if is_last and #state.files > 0 then
		local parts = table.create(#state.files + 1, 0)
		parts[1] = batch
		for i = 1, #state.files do
			parts[i + 1] = "\n${inline_file:" .. state.files[i].placeholder .. "}"
		end
		batch = table.concat(parts)
	end
	if is_last and #state.images > 0 and bcn.text.is_blank(batch) then
		local names = {}
		for i = 1, #state.attachments do
			local att = state.attachments[i]
			if att.media_type == "image" then
				names[#names + 1] = att.descriptor.name
			end
		end
		batch = table.concat(names, "\n")
	end
	local ok, receipt, should_expose = pcall(dispatch_topic_send, self, request, state, batch, is_last, deadline)
	if not ok then
		if errors.is(receipt, "TopicApiError") then
			error(topic_api.channel_error(receipt, "send"), 0)
		end
		errors.raise_channel("ChannelRejectedError", errors.message(receipt),
			{ phase = "send", code = "invalid_message" })
	end
	if should_expose then
		local exp_ok, exp_err = pcall(self.expose_post, self, state, receipt.provider_message_id, batch, is_last)
		if not exp_ok then
			bcn.log.warning("WeCom topic local post exposure failed: %s", errors.message(exp_err))
		end
	end
	return receipt
end

function TopicConversations:send_part(request, state, batch, is_last, attempt)
	local deadline = attempt_deadline(attempt)
	return self:with_sending(deadline, "send", send_part_locked, request, state, batch, is_last, deadline)
end

function TopicConversations:expose_post(state, provider_id, batch, is_last)
	local address = state.address
	if address.post_id == nil or not self:approved(address.topic_id) then
		return
	end
	local body = batch
	for index, att in ipairs(state.attachments) do
		body = bcn.text.replace(body, "${inline_file:file_" .. tostring(index - 1) .. "}",
			"[File: " .. att.descriptor.name .. "]")
	end
	local atts = {}
	if is_last then
		for _, att in ipairs(state.attachments) do
			atts[#atts + 1] = {
				name = att.descriptor.name,
				kind = att.media_type == "image" and "image" or "file",
				state = "ready",
				media_type = att.descriptor.media_type,
				ref = {
					kind = "workspace",
					relative_path = att.relative_path,
					size_bytes = att.size_bytes,
					name = att.descriptor.name,
					media_type = att.descriptor.media_type,
				},
			}
		end
	end
	self.emit(topic.topic_message(address, {
		provider_id = provider_id,
		body = body,
		creator = { type = 1, id = self.bot_id, aibotid = self.bot_id },
		occurred_at_s = math.floor(bcn.now() / 1000),
		name = (self.names[address.topic_id] or address.topic_id) .. " · " .. address.post_id,
		notifies_runtime = false,
		mentions_agent = true,
		approved = true,
		attachments = atts,
	}))
end

function TopicConversations:materialize(ref, opts)
	if ref.kind == "workspace" then
		return {
			relative_path = ref.relative_path,
			size_bytes = ref.size_bytes,
			name = ref.name,
			media_type = ref.media_type,
		}
	end
	local ok, res = pcall(self.client.download, self.client, ref.item, {
		attachment_id = opts.attachment_id,
		name = ref.name,
		kind = ref.media_kind,
		media_type = opts.media_type,
	})
	if not ok then
		return nil, "wecom_topic_download_failed:" .. errors.message(res)
	end
	return res
end

return topic
