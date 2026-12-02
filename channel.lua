-- Connect a WeCom intelligent robot over its single long connection.
-- Matches 0.3 bazaar_contrib_wecom.channel with host-managed decryption and localization.
local bcn = require "bcn"
local attachments = require "bcn.attachments"
local websocket = require "bcn.websocket"
local errors = require "errors"
local identity = require "identity"
local markdown = require "markdown"
local outbound = require "outbound"
local topic = require "topic"
local values = require "values"

local channel = {}

local MAX_MARKDOWN_BYTES = 20480
local MAX_ERROR_DETAIL = 256
local CONNECT_TIMEOUT_MS = 10000
local AUTH_TIMEOUT_MS = 10000
local HEARTBEAT_INTERVAL_MS = 30000
local MEDIA_TIMEOUT_MS = 60000
local CARD_UPDATE_TIMEOUT_MS = 5000

local APPROVE_KEY = "bcn_approve"
local REJECT_KEY = "bcn_reject"
local RESOLVED_KEY = "bcn_resolved"

local KNOWN_ACTIONS = {
	command_execution = true,
	file_change = true,
	permissions = true,
}

local DETAIL_KEYS = {
	"reason",
	"command",
	"grant_root",
	"cwd",
	"tool_name",
	"tool_input",
	"permissions",
}

local CALLBACK_COMMANDS = {
	aibot_msg_callback = true,
	aibot_event_callback = true,
	aibot_topic_event_callback = true,
}

local function copy(t)
	local out = {}
	for k, v in pairs(t) do
		out[k] = v
	end
	return out
end

local function non_empty_str(v)
	return values.str(v) and v ~= ""
end

local function frame_request_id(frame)
	local headers = frame.headers
	if values.map(headers) and values.str(headers.req_id) then
		return headers.req_id
	end
	return ""
end

local function is_disconnected_event(frame)
	if frame.cmd ~= "aibot_event_callback" then
		return false
	end
	local body = frame.body
	local ev = values.map(body) and body.event or nil
	return values.map(ev) and ev.eventtype == "disconnected_event"
end

-- canonical_json produces sorted-key compact JSON matching Python json.dumps(..., sort_keys=True, separators=(",", ":")).
local function canonical_json(v)
	if v == nil or v == bcn.json.null then
		return "null"
	end
	local t = type(v)
	if t == "boolean" or t == "number" or t == "string" then
		return bcn.json.encode(v)
	end
	if values.list(v) then
		local parts = {}
		for i = 1, #v do
			parts[i] = canonical_json(v[i])
		end
		return "[" .. table.concat(parts, ",") .. "]"
	end
	local keys = {}
	for k in pairs(v) do
		keys[#keys + 1] = k
	end
	table.sort(keys)
	local parts = {}
	for i = 1, #keys do
		local k = keys[i]
		parts[i] = bcn.json.encode(k) .. ":" .. canonical_json(v[k])
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

local function content_fingerprint(v)
	return bcn.sha256(canonical_json(v))
end

local function decode_aes_key(raw)
	local unpadded = raw:gsub("=+$", "")
	local ok, key = pcall(bcn.base64.decode, unpadded, "raw")
	if not ok or #key ~= 32 then
		errors.raise("ValueError", "invalid encrypted media")
	end
	return key
end

local function build_approval_card(pending, decision)
	local appr = pending.request.approval
	local action = KNOWN_ACTIONS[appr.action]
		and bcn.locale.t("approval.action." .. appr.action)
		or appr.action:gsub("_", " ")
	local buttons
	if decision == nil then
		buttons = {
			{ text = "✅ " .. bcn.locale.t("approval.approve"), key = APPROVE_KEY },
			{ text = "❎ " .. bcn.locale.t("approval.deny"), key = REJECT_KEY },
		}
	else
		buttons = {
			{ text = bcn.locale.t("approval.card.status." .. decision), key = RESOLVED_KEY },
		}
	end
	local card = {
		card_type = "button_interaction",
		main_title = { title = bcn.locale.t("approval.title"), desc = action },
		button_list = buttons,
		task_id = pending.task_id,
	}
	local details = appr.details or values.EMPTY
	local lines = {}
	for i = 1, #DETAIL_KEYS do
		local key = DETAIL_KEYS[i]
		if values.truthy(details[key]) then
			local raw = values.str_of(details[key])
			lines[#lines + 1] = key == "reason"
				and raw
				or bcn.locale.t("approval.detail." .. key, { Value = raw })
		end
	end
	local description = values.strip(table.concat(lines, "\n"))
	if values.length(description) > 4000 then
		description = values.prefix(description, 3999) .. "…"
	end
	if description ~= "" then
		card.sub_title_text = description
	end
	return card
end

local Channel = {}
Channel.__index = Channel

function channel.new(input, bot_id, secret, websocket_url)
	local self = setmetatable({
		input = input,
		bot_id = bot_id,
		secret = secret,
		websocket_url = websocket_url,
		agent_addr = ".agent." .. bcn.instance.agent,
		running = false,
		stopping = false,
		ready = false,
		degraded = false,
		startup_finished = false,
		startup_error = nil,
		startup_waiter = nil,
		ws = nil,
		heartbeat_ack = "",
		hb_waiter = nil,
		hb_timer = nil,
		sleep_waiter = nil,
		sleep_timer = nil,
		network_attempt = 0,
		auth_attempt = 0,
		send_locked = false,
		send_waiters = {},
		pending_acks = {},
		pending_approvals = {},
		approval_by_request = {},
		frames = { head = 1, tail = 0 },
		frame_waiter = nil,
		topics = nil,
	}, Channel)
	self.topics = topic.new(
		input.workspace,
		input.agent_id,
		bot_id,
		secret,
		function(msg)
			self:deliver(msg)
		end,
		function(name, payload, err)
			self:publish(name, payload, err)
		end
	)
	return self
end

function Channel:publish(event_name, payload, err)
	bcn.audit.publish(event_name, {
		agent_id = bcn.instance.agent,
		channel = "wecom",
	}, payload, nil, err)
end

function Channel:deliver(message)
	bcn.send(self.agent_addr, "inbound", message)
end

function Channel:describe(err)
	local msg = errors.message(err)
	if self.secret and self.secret ~= "" then
		msg = values.replace(msg, self.secret, "<redacted>")
	end
	msg = values.prefix(msg, MAX_ERROR_DETAIL)
	local cls = errors.class(err)
	return msg ~= "" and (cls .. ": " .. msg) or cls
end

function Channel:get_identity()
	return { id = self.bot_id }
end

function Channel:backfill_provider_thread_id(provider_thread_id)
	return identity.conversation_thread_id(self.bot_id, provider_thread_id)
end

function Channel:dm_address(request)
	if not non_empty_str(request.sender_id) then
		return nil
	end
	local ident = "wecom:bot:" .. self.bot_id .. ":dm:" .. request.sender_id
	return {
		channel_session_id = bcn.uuid.v5(bcn.uuid.url, ident),
		thread_id = bcn.uuid.v5(bcn.uuid.url, "bcn:" .. ident),
		provider_thread_id = identity.conversation_thread_id(self.bot_id, request.sender_id),
		channel_identity = self.bot_id,
	}
end

function Channel:forget_review(event)
	self.topics:forget_review(event)
end

function Channel:acquire_send_lock(timeout_ms)
	if not self.send_locked then
		self.send_locked = true
		return true
	end
	if timeout_ms ~= nil and timeout_ms <= 0 then
		return false
	end
	local waiter = { granted = false, cancelled = false }
	self.send_waiters[#self.send_waiters + 1] = waiter
	local timer
	if timeout_ms ~= nil then
		timer = bcn.timeout(timeout_ms, function()
			if not waiter.granted and not waiter.cancelled then
				waiter.cancelled = true
				bcn.wakeup(waiter)
			end
		end)
	end
	bcn.wait(waiter)
	if timer ~= nil then
		timer.cancel()
	end
	return waiter.granted
end

function Channel:release_send_lock()
	while #self.send_waiters > 0 do
		local next_w = table.remove(self.send_waiters, 1)
		if not next_w.cancelled then
			next_w.granted = true
			bcn.wakeup(next_w)
			return
		end
	end
	self.send_locked = false
end

function Channel:with_sending(timeout_ms, fn)
	if not self:acquire_send_lock(timeout_ms) then
		errors.raise_channel("ChannelTimeoutError", "WeCom send lock timed out",
			{ phase = "connect", delivery = "not_sent" })
	end
	local ok, res = pcall(function()
		local ws = self.ws
		if self.stopping or ws == nil or not self.ready then
			errors.raise_channel("ChannelConnectionError", "WeCom connection is unavailable",
				{ phase = "connect", delivery = "not_sent" })
		end
		return fn(ws)
	end)
	self:release_send_lock()
	if not ok then
		error(res, 0)
	end
	return res
end

function Channel:signal_startup(err)
	if self.startup_finished then
		return
	end
	self.startup_finished = true
	if err ~= nil then
		self.startup_error = err
	end
	local w = self.startup_waiter
	if w ~= nil then
		self.startup_waiter = nil
		bcn.wakeup(w)
	end
end

function Channel:cancel_sleep()
	local timer = self.sleep_timer
	local waiter = self.sleep_waiter
	self.sleep_timer = nil
	self.sleep_waiter = nil
	if timer ~= nil then
		timer.cancel()
	end
	if waiter ~= nil then
		bcn.wakeup(waiter)
	end
end

function Channel:cancel_heartbeat()
	local timer = self.hb_timer
	local waiter = self.hb_waiter
	self.hb_timer = nil
	self.hb_waiter = nil
	if timer ~= nil then
		timer.cancel()
	end
	if waiter ~= nil then
		bcn.wakeup(waiter)
	end
end

function Channel:sleep_cancelable(ms)
	if ms <= 0 or self.stopping then
		return
	end
	local waiter = {}
	self.sleep_waiter = waiter
	local timer = bcn.timeout(ms, function()
		if self.sleep_waiter == waiter then
			self.sleep_waiter = nil
			self.sleep_timer = nil
			bcn.wakeup(waiter)
		end
	end)
	self.sleep_timer = timer
	bcn.wait(waiter)
	timer.cancel()
	if self.sleep_waiter == waiter then
		self.sleep_waiter = nil
		self.sleep_timer = nil
	end
end

function Channel:start(timeout_s)
	if self.running then
		return
	end
	local timeout_ms = math.ceil(math.max(0, timeout_s) * 1000)
	self.stopping = false
	self.degraded = false
	self.startup_finished = false
	self.startup_error = nil
	self.frames = { head = 1, tail = 0 }
	self.topics:start()

	local waiter = {}
	self.startup_waiter = waiter
	bcn.fork(function()
		local ok, err = pcall(self.process_frames, self)
		if not ok and not self.stopping then
			bcn.log.error("WeCom ingress failed: %s", errors.message(err))
		end
	end)
	bcn.fork(function()
		local ok, err = pcall(self.run, self)
		if not ok and not self.stopping then
			if not self.startup_finished then
				self:signal_startup(err)
			else
				bcn.log.error("WeCom runner failed: %s", errors.message(err))
			end
		end
	end)

	if not self.startup_finished then
		local timer = bcn.timeout(timeout_ms, function()
			if self.startup_waiter == waiter then
				self.startup_waiter = nil
				self.startup_error = errors.new("TimeoutError", "WeCom startup timed out")
				self.startup_finished = true
				bcn.wakeup(waiter)
			end
		end)
		if self.startup_waiter == waiter then
			bcn.wait(waiter)
		end
		timer.cancel()
	end
	if self.startup_error ~= nil then
		local err = self.startup_error
		self:stop(5)
		error(err, 0)
	end
	self.running = true
end

function Channel:stop(timeout_s)
	self.stopping = true
	self.running = false
	local timeout_ms = math.ceil(math.max(0, timeout_s or 0) * 1000)
	local now = bcn.now()
	for _, pending in pairs(self.pending_approvals) do
		if pending.result == nil then
			pending.result = {
				request_id = pending.request.approval.request_id,
				decision = "rejected",
				scope = "once",
				decided_at_ms = now,
				reason = "channel_stopped",
			}
			if pending.waiter ~= nil then
				local w = pending.waiter
				pending.waiter = nil
				bcn.wakeup(w)
			end
		end
	end
	self.pending_approvals = {}
	self.approval_by_request = {}

	self:cancel_sleep()
	self:cancel_heartbeat()
	local ws = self.ws
	self.ws = nil
	self.ready = false
	if ws ~= nil then
		pcall(ws.close, ws)
	end
	self:fail_pending_acks("WeCom connection closed before ack")
	if self.frame_waiter ~= nil then
		local fw = self.frame_waiter
		self.frame_waiter = nil
		bcn.wakeup(fw)
	end
	if self.startup_waiter ~= nil then
		local sw = self.startup_waiter
		self.startup_waiter = nil
		bcn.wakeup(sw)
	end
	self.topics:stop(timeout_ms)
end

function Channel:fail_pending_acks(message)
	local pending = self.pending_acks
	self.pending_acks = {}
	for _, p in pairs(pending) do
		if not p.done then
			p.done = true
			p.err = errors.new("ConnectionError", message)
			if p.waiter ~= nil then
				local w = p.waiter
				p.waiter = nil
				bcn.wakeup(w)
			end
		end
	end
end

function Channel:run()
	while not self.stopping and not self.degraded do
		local ok, err = pcall(self.connect_once, self)
		if self.stopping or self.degraded then
			return
		end
		if not ok then
			if errors.is(err, "AuthenticationError") then
				self.auth_attempt = self.auth_attempt + 1
				if not self.startup_finished or self.auth_attempt >= 3 then
					self:publish("channel.connection.failed", { retry_in_ms = bcn.json.null },
						{ kind = "wecom_authentication", message = errors.message(err) })
					self:signal_startup(err)
					return
				end
				self:backoff(self.auth_attempt, err)
			else
				self.network_attempt = self.network_attempt + 1
				if not self.startup_finished and self.network_attempt >= 6 then
					self:publish("channel.connection.failed", { retry_in_ms = bcn.json.null },
						{ kind = errors.class(err), message = self:describe(err) })
					self:signal_startup(errors.new("RuntimeError", "WeCom connection failed: " .. self:describe(err)))
					return
				end
				self:backoff(self.network_attempt, err)
			end
		end
	end
end

function Channel:backoff(attempt, err)
	local base_s = math.min(2 ^ math.max(attempt - 1, 0), 30)
	local jitter_max_ms = math.floor(math.min(base_s * 200, 1000))
	local jitter_ms = jitter_max_ms > 0 and bcn.random_int(jitter_max_ms + 1) or 0
	local retry_in_ms = base_s * 1000 + jitter_ms
	self:publish("channel.connection.failed", { retry_in_ms = retry_in_ms },
		{ kind = errors.class(err), message = self:describe(err) })
	self:sleep_cancelable(retry_in_ms)
end

function Channel:decode_frame(raw)
	if not values.str(raw) then
		errors.raise("TypeError", "WeCom frame payload is invalid")
	end
	local ok, decoded = pcall(bcn.json.decode, raw)
	if not ok or not values.map(decoded) then
		errors.raise("TypeError", "WeCom frame must be a JSON object")
	end
	return decoded
end

function Channel:authenticate(ws)
	local subscribe_id = "aibot_subscribe-" .. bcn.uuid.v7()
	ws:send(outbound.encode_request("aibot_subscribe", subscribe_id, {
		bot_id = self.bot_id,
		secret = self.secret,
	}), false)
	local timed_out = false
	local timer = bcn.timeout(AUTH_TIMEOUT_MS, function()
		timed_out = true
		pcall(ws.close, ws)
	end)
	local ok, data = pcall(ws.receive, ws)
	timer.cancel()
	if timed_out then
		errors.raise("TimeoutError", "WeCom authentication timed out")
	end
	if not ok or data == nil then
		errors.raise("ConnectionError", "WeCom connection closed during authentication")
	end
	local frame = self:decode_frame(data)
	if frame_request_id(frame) ~= subscribe_id or frame.errcode ~= 0 then
		errors.raise("AuthenticationError", "WeCom authentication failed (" .. tostring(frame.errcode) .. ")")
	end
end

function Channel:connect_once()
	local ok_ws, ws = pcall(websocket.connect, self.websocket_url, { timeout_ms = CONNECT_TIMEOUT_MS })
	if not ok_ws then
		local kind = errors.io_code(ws) == "timeout" and "TimeoutError" or "ConnectionError"
		errors.raise(kind, self:describe(ws))
	end
	self.ws = ws
	local alive = true
	local ran, err = pcall(function()
		self:authenticate(ws)
		self.network_attempt = 0
		self.auth_attempt = 0
		self.heartbeat_ack = ""
		self.ready = true
		self:publish("channel.connection.connected", { identity = self:get_identity() })
		self:signal_startup(nil)

		bcn.fork(function()
			self:heartbeat(ws, function()
				return alive and not self.stopping and self.ws == ws
			end)
		end)

		self:read_frames(ws)
		if not self.stopping and not self.degraded then
			errors.raise("ConnectionError", "WeCom WebSocket closed")
		end
	end)
	alive = false
	self:cancel_heartbeat()
	self.ready = false
	if self.ws == ws then
		self.ws = nil
	end
	pcall(ws.close, ws)
	self:fail_pending_acks("WeCom connection closed before ack")
	if not ran then
		error(err, 0)
	end
end

function Channel:heartbeat(ws, is_alive)
	local missed = 0
	local last_request = ""
	while is_alive() do
		local waiter = {}
		self.hb_waiter = waiter
		local timer = bcn.timeout(HEARTBEAT_INTERVAL_MS, function()
			if self.hb_waiter == waiter then
				self.hb_waiter = nil
				self.hb_timer = nil
				bcn.wakeup(waiter)
			end
		end)
		self.hb_timer = timer
		bcn.wait(waiter)
		timer.cancel()
		if self.hb_waiter == waiter then
			self.hb_waiter = nil
			self.hb_timer = nil
		end
		if not is_alive() then
			return
		end
		if last_request ~= "" and self.heartbeat_ack ~= last_request then
			missed = missed + 1
		else
			missed = 0
		end
		if missed >= 2 then
			pcall(ws.close, ws)
			return
		end
		last_request = "ping-" .. bcn.uuid.v7()
		local sent = pcall(ws.send, ws, bcn.json.encode({
			cmd = "ping",
			headers = { req_id = last_request },
		}), false)
		if not sent then
			return
		end
	end
end

function Channel:read_frames(ws)
	while not self.stopping do
		local ok, data = pcall(ws.receive, ws)
		if not ok then
			if self.stopping or self.degraded then
				return
			end
			errors.raise("ConnectionError", "WeCom WebSocket reader failed: " .. self:describe(data))
		end
		if data == nil then
			return
		end
		local frame = self:decode_frame(data)
		if is_disconnected_event(frame) then
			self.degraded = true
			self:publish("channel.connection.failed", { retry_in_ms = bcn.json.null }, {
				kind = "wecom_disconnected_event",
				message = "Another connection took over this WeCom bot",
			})
			pcall(ws.close, ws)
			return
		end
		local req_id = frame_request_id(frame)
		if values.starts(req_id, "ping-") and frame.errcode == 0 then
			self.heartbeat_ack = req_id
		else
			local pending = self.pending_acks[req_id]
			if pending ~= nil and not pending.done then
				pending.done = true
				pending.frame = frame
				if pending.waiter ~= nil then
					local w = pending.waiter
					pending.waiter = nil
					bcn.wakeup(w)
				end
			elseif CALLBACK_COMMANDS[frame.cmd] then
				local q = self.frames
				local tail = q.tail + 1
				q.tail = tail
				q[tail] = { ws = ws, frame = frame }
				if self.frame_waiter ~= nil then
					local fw = self.frame_waiter
					self.frame_waiter = nil
					bcn.wakeup(fw)
				end
			end
		end
	end
end

function Channel:process_frames()
	while not self.stopping do
		local q = self.frames
		if q.head > q.tail then
			q.head, q.tail = 1, 0
			local waiter = {}
			self.frame_waiter = waiter
			bcn.wait(waiter)
		else
			local head = q.head
			local entry = q[head]
			q[head] = nil
			q.head = head + 1
			local ok, err = pcall(self.receive_message, self, entry.ws, entry.frame)
			if not ok and not self.stopping then
				local cls = errors.class(err)
				self:publish("channel.message.filtered", { reason = "processing_failed" },
					{ kind = cls, message = cls })
			end
		end
	end
end

function Channel:request_ws(ws, command, body, timeout_ms, phase)
	local request_id = command .. "-" .. bcn.uuid.v7()
	if timeout_ms <= 0 then
		errors.raise_channel("ChannelTimeoutError", "WeCom " .. command .. " acknowledgement timed out",
			{ phase = phase, delivery = "not_sent" })
	end
	local waiter = {}
	local entry = { done = false, waiter = waiter }
	self.pending_acks[request_id] = entry
	local timer = bcn.timeout(math.ceil(timeout_ms), function()
		if not entry.done then
			entry.done = true
			entry.timed_out = true
			if entry.waiter ~= nil then
				local w = entry.waiter
				entry.waiter = nil
				bcn.wakeup(w)
			end
		end
	end)
	local send_ok, send_err = pcall(ws.send, ws, outbound.encode_request(command, request_id, body), false)
	if not send_ok then
		timer.cancel()
		self.pending_acks[request_id] = nil
		errors.raise_channel("ChannelConnectionError",
			"WeCom " .. command .. " transport failed: " .. self:describe(send_err),
			{ phase = phase, delivery = "not_sent" })
	end
	if not entry.done then
		bcn.wait(waiter)
	end
	timer.cancel()
	self.pending_acks[request_id] = nil
	if entry.timed_out then
		errors.raise_channel("ChannelTimeoutError", "WeCom " .. command .. " acknowledgement timed out",
			{ phase = phase, delivery = "not_sent" })
	end
	if entry.err ~= nil then
		errors.raise_channel("ChannelConnectionError",
			"WeCom " .. command .. " transport failed: " .. self:describe(entry.err),
			{ phase = phase, delivery = "not_sent" })
	end
	local frame = entry.frame
	local errcode = frame.errcode
	if not values.int(errcode) then
		errors.raise_channel("ChannelRejectedError", "WeCom " .. command .. " returned an invalid acknowledgement",
			{ phase = phase, code = "invalid_ack" })
	end
	if errcode ~= 0 then
		local errmsg = non_empty_str(frame.errmsg) and (": " .. values.prefix(frame.errmsg, MAX_ERROR_DETAIL)) or ""
		errors.raise_channel("ChannelRejectedError",
			string.format("WeCom %s rejected (%d)%s", command, errcode, errmsg),
			{ phase = phase, code = tostring(errcode) })
	end
	return request_id, values.map(frame.body) and frame.body or values.EMPTY
end

function Channel:prepare_send(request)
	local ok_topic, address = pcall(identity.parse_topic, request.target.thread_id)
	if not ok_topic then
		errors.raise_channel("ChannelRejectedError", errors.message(address),
			{ phase = "prepare", code = "invalid_topic_target" })
	end
	if address ~= nil then
		if address.bot_id ~= self.bot_id then
			errors.raise_channel("ChannelRejectedError", "WeCom topic belongs to another bot",
				{ phase = "prepare", code = "invalid_topic_target" })
		end
		return self.topics:prepare(request, address)
	end

	local ok_target, _, target_id = pcall(identity.parse_provider_thread_id, request.target.thread_id)
	if not ok_target then
		errors.raise_channel("ChannelRejectedError", errors.message(_),
			{ phase = "prepare", code = "invalid_target" })
	end

	local batches = values.EMPTY
	if values.str(request.body) and not values.is_blank(request.body) then
		local ok_md, split = pcall(markdown.split, request.body, MAX_MARKDOWN_BYTES)
		if not ok_md then
			errors.raise_channel("ChannelRejectedError", errors.message(split),
				{ phase = "prepare", code = "invalid_markdown" })
		end
		batches = split
	end

	local prepared = values.EMPTY
	if request.attachments and #request.attachments > 0 then
		local ok_att, list = pcall(outbound.prepare_attachments, request.attachments)
		if not ok_att then
			errors.raise_channel("ChannelRejectedError", errors.message(list),
				{ phase = "prepare", code = "invalid_attachment" })
		end
		prepared = list
	end
	if #batches == 0 and #prepared == 0 then
		errors.raise_channel("ChannelRejectedError", "WeCom outbound message must not be empty",
			{ phase = "prepare", code = "empty_message" })
	end

	local target_kind = request.target.kind
	local operations = {}
	for _, batch in ipairs(batches) do
		local msg = copy(request)
		msg.body = batch
		msg.attachments = {}
		operations[#operations + 1] = {
			send = function(attempt)
				return self:send_markdown(target_id, target_kind, batch, attempt)
			end,
			message = msg,
		}
	end
	local media_ids = {}
	for index, att in ipairs(prepared) do
		operations[#operations + 1] = {
			send = function(attempt)
				return self:upload_ws_attachment(media_ids, index, att, attempt)
			end,
			message = nil,
		}
		local msg = copy(request)
		msg.body = ""
		msg.attachments = { request.attachments[index] }
		operations[#operations + 1] = {
			send = function(attempt)
				return self:send_media(media_ids, index, att, target_id, target_kind, attempt)
			end,
			message = msg,
		}
	end
	return operations, prepared
end

function Channel:send_markdown(target_id, target_kind, content, attempt)
	local req_id = self:with_sending(attempt.timeout_ms, function(ws)
		local id = self:request_ws(ws, "aibot_send_msg",
			outbound.visible_message_body(target_id, target_kind, "markdown", { content = content }),
			attempt.timeout_ms, "send")
		return id
	end)
	return {
		status = "confirmed",
		provider_receipt_ref = req_id,
		receipt = { provider_request_id = req_id, part_type = "markdown" },
	}
end

function Channel:upload_ws_attachment(media_ids, index, att, attempt)
	local deadline = bcn.monotonic_ms() + attempt.timeout_ms
	local media_id = self:with_sending(attempt.timeout_ms, function(ws)
		local _, init = self:request_ws(ws, "aibot_upload_media_init", {
			type = att.media_type,
			filename = att.descriptor.name,
			total_size = att.size_bytes,
			total_chunks = att.total_chunks,
			md5 = att.md5,
		}, deadline - bcn.monotonic_ms(), "upload")
		local upload_id = init.upload_id
		if not non_empty_str(upload_id) then
			errors.raise_channel("ChannelRejectedError", "WeCom upload initialization omitted upload_id",
				{ phase = "upload", code = "invalid_upload_ack" })
		end
		for chunk_index = 0, att.total_chunks - 1 do
			local ok_chunk, b64 = pcall(outbound.read_chunk_base64, att, chunk_index)
			if not ok_chunk then
				errors.raise_channel("ChannelRejectedError", errors.message(b64),
					{ phase = "upload", code = "attachment_read_failed" })
			end
			self:request_ws(ws, "aibot_upload_media_chunk", {
				upload_id = upload_id,
				chunk_index = chunk_index,
				base64_data = b64,
			}, deadline - bcn.monotonic_ms(), "upload")
		end
		local _, finish = self:request_ws(ws, "aibot_upload_media_finish", {
			upload_id = upload_id,
		}, deadline - bcn.monotonic_ms(), "upload")
		if not non_empty_str(finish.media_id) then
			errors.raise_channel("ChannelRejectedError", "WeCom upload completion omitted media_id",
				{ phase = "upload", code = "invalid_upload_ack" })
		end
		return finish.media_id
	end)
	media_ids[index] = media_id
	return nil
end

function Channel:send_media(media_ids, index, att, target_id, target_kind, attempt)
	local req_id = self:with_sending(attempt.timeout_ms, function(ws)
		local id = self:request_ws(ws, "aibot_send_msg",
			outbound.visible_message_body(target_id, target_kind, att.media_type, { media_id = media_ids[index] }),
			attempt.timeout_ms, "send")
		return id
	end)
	return {
		status = "confirmed",
		provider_receipt_ref = req_id,
		receipt = {
			provider_request_id = req_id,
			part_type = att.media_type,
			attachment_name = att.descriptor.name,
		},
	}
end

function Channel:request_approval(request, timeout_ms)
	if identity.parse_topic(request.target.thread_id) ~= nil then
		return {
			request_id = request.approval.request_id,
			decision = "rejected",
			scope = "once",
			decided_at_ms = bcn.now(),
			reason = "WeCom native topics do not support approval cards",
		}
	end
	local request_id = request.approval.request_id
	if not values.number(timeout_ms) or timeout_ms <= 0 then
		errors.raise("TimeoutError", "WeCom approval card delivery timed out")
	end
	if self.approval_by_request[request_id] ~= nil then
		errors.raise("ValueError", "WeCom approval request is already pending")
	end
	local _, target_id = identity.parse_provider_thread_id(request.target.thread_id)
	local task_id = bcn.uuid.v7():gsub("-", "")
	local pending = {
		request = request,
		task_id = task_id,
		result = nil,
		waiter = nil,
	}
	self.pending_approvals[task_id] = pending
	self.approval_by_request[request_id] = task_id

	local deadline = bcn.monotonic_ms() + math.ceil(timeout_ms)
	local ok, result = pcall(function()
		local rem = deadline - bcn.monotonic_ms()
		if not self:acquire_send_lock(rem) then
			errors.raise("TimeoutError", "WeCom approval card delivery timed out waiting for the send lock")
		end
		local send_ok, send_err = pcall(function()
			local ws = self.ws
			if ws == nil or not self.ready then
				errors.raise("RuntimeError", "WeCom channel is not ready for approvals")
			end
			self:request_ws(ws, "aibot_send_msg",
				outbound.visible_message_body(target_id, request.target.kind, "template_card",
					build_approval_card(pending, nil)),
				deadline - bcn.monotonic_ms(), "send")
		end)
		self:release_send_lock()
		if not send_ok then
			error(send_err, 0)
		end
		if pending.result ~= nil then
			return pending.result
		end
		local wait_rem = deadline - bcn.monotonic_ms()
		if wait_rem <= 0 then
			return nil
		end
		local waiter = {}
		pending.waiter = waiter
		local timer = bcn.timeout(wait_rem, function()
			if pending.waiter == waiter then
				pending.waiter = nil
				bcn.wakeup(waiter)
			end
		end)
		bcn.wait(waiter)
		timer.cancel()
		return pending.result
	end)

	self.pending_approvals[task_id] = nil
	if self.approval_by_request[request_id] == task_id then
		self.approval_by_request[request_id] = nil
	end
	if not ok then
		error(result, 0)
	end
	if result == nil then
		return {
			request_id = request_id,
			decision = "rejected",
			scope = "once",
			decided_at_ms = bcn.now(),
			reason = "timeout",
		}
	end
	return result
end

function Channel:update_approval_card(ws, frame, pending, decision)
	local req_id = frame_request_id(frame)
	if ws == nil or self.ws ~= ws or req_id == "" then
		self:publish("channel.approval.edit_failed", { task_id = pending.task_id }, {
			kind = "ConnectionError",
			message = "WeCom connection is unavailable for the card update",
		})
		return
	end
	local payload = outbound.encode_request("aibot_respond_update_msg", req_id, {
		response_type = "update_template_card",
		template_card = build_approval_card(pending, decision),
	})
	bcn.fork(function()
		local ok, err = pcall(ws.send, ws, payload, false)
		if not ok and not self.stopping then
			self:publish("channel.approval.edit_failed", { task_id = pending.task_id }, {
				kind = errors.class(err),
				message = self:describe(err),
			})
		end
	end)
end

function Channel:decide_approval(ws, frame, ev)
	local card_event = ev.template_card_event
	local task_id = values.map(card_event) and card_event.task_id or nil
	local event_key = values.map(card_event) and card_event.event_key or nil
	local pending = non_empty_str(task_id) and self.pending_approvals[task_id] or nil
	if pending ~= nil and pending.result == nil and (event_key == APPROVE_KEY or event_key == REJECT_KEY) then
		local decision = event_key == APPROVE_KEY and "approved" or "rejected"
		pending.result = {
			request_id = pending.request.approval.request_id,
			decision = decision,
			scope = "once",
			decided_at_ms = bcn.now(),
		}
		if pending.waiter ~= nil then
			local w = pending.waiter
			pending.waiter = nil
			bcn.wakeup(w)
		end
		self:update_approval_card(ws, frame, pending, decision)
		return
	end
	local reason
	if not values.map(card_event) then
		reason = "invalid_template_card_event"
	elseif not non_empty_str(task_id) then
		reason = "missing_task_id"
	elseif pending == nil then
		reason = "unknown_task_id"
	elseif pending.result ~= nil then
		reason = "already_resolved"
	else
		reason = "invalid_event_key"
	end
	self:publish("channel.approval.event_ignored", { reason = reason })
end

function Channel:receive_event(ws, frame)
	local body = frame.body
	if values.map(body) and self.topics:receive(body) then
		return
	end
	local ev = values.map(body) and body.event or nil
	if values.map(ev) and ev.eventtype == "template_card_event" then
		self:decide_approval(ws, frame, ev)
	end
end

function Channel:route_message(body)
	local provider_message_id = body.msgid
	if not non_empty_str(provider_message_id) then
		return "missing_message_id"
	end
	local sender = body["from"]
	local sender_id = values.map(sender) and sender.userid or nil
	if not non_empty_str(sender_id) then
		return "missing_sender"
	end
	local message_type = body.msgtype
	if not non_empty_str(message_type) then
		return "missing_message_type"
	end
	local chat_type = body.chattype
	local conversation, target_kind, mentions_agent
	if chat_type == "group" then
		conversation = body.chatid
		target_kind = "group"
		mentions_agent = true
	elseif chat_type == "single" then
		conversation = sender_id
		target_kind = "dm"
		mentions_agent = false
	else
		return "unsupported_chat_type"
	end
	if not non_empty_str(conversation) then
		return "missing_conversation"
	end
	return {
		provider_message_id = provider_message_id,
		sender_id = sender_id,
		message_type = message_type,
		conversation = conversation,
		target_kind = target_kind,
		mentions_agent = mentions_agent,
	}
end

function Channel:map_media(media, kind)
	local url = media.url
	local aeskey = non_empty_str(media.aeskey) and media.aeskey or nil
	if not non_empty_str(url) then
		return {
			state = "failed",
			name = kind .. ".bin",
			kind = kind,
			error = "missing_media_url",
		}, { kind = kind, error = "missing_media_url" }
	end
	local ok_u, parsed = pcall(bcn.url.parse, url)
	local source = ok_u and (parsed.host .. parsed.path) or url
	return {
		name = kind,
		kind = kind,
		state = "ready",
		ref = {
			kind = "chat",
			url = url,
			aeskey = aeskey,
			media_kind = kind,
		},
	}, { kind = kind, source = source }
end

function Channel:map_mixed(body, message_type)
	local mixed = body.mixed
	local items = values.map(mixed) and values.list(mixed.msg_item) and mixed.msg_item or values.EMPTY
	local texts = {}
	local atts = {}
	local fp_items = bcn.json.array()
	local limit = math.min(#items, 20)
	for i = 1, limit do
		local item = items[i]
		if values.map(item) then
			if item.msgtype == "text" then
				local t = item.text
				if values.map(t) and values.str(t.content) then
					texts[#texts + 1] = t.content
					fp_items[#fp_items + 1] = { message_type = "text", body = t.content }
				end
			elseif item.msgtype == "image" then
				local img = item.image
				if values.map(img) then
					local att, fp = self:map_media(img, "image")
					atts[#atts + 1] = att
					fp_items[#fp_items + 1] = fp
				end
			end
		end
	end
	return {
		body = table.concat(texts, "\n"),
		attachments = atts,
		fingerprint = content_fingerprint({ message_type = message_type, items = fp_items }),
	}
end

function Channel:map_content(body, message_type)
	if message_type == "text" or message_type == "voice" then
		local part = body[message_type]
		local text = (values.map(part) and values.str(part.content)) and part.content or ""
		return {
			body = text,
			attachments = {},
			fingerprint = content_fingerprint({ message_type = message_type, body = text }),
		}
	end
	if message_type == "mixed" then
		return self:map_mixed(body, message_type)
	end
	if message_type == "image" or message_type == "file" or message_type == "video" then
		local media = body[message_type]
		if values.map(media) then
			local att, fp = self:map_media(media, message_type)
			return {
				body = "",
				attachments = { att },
				fingerprint = content_fingerprint({ message_type = message_type, media = fp }),
			}
		end
	end
	local unsupported = "[unsupported WeCom message type: " .. message_type .. "]"
	return {
		body = unsupported,
		attachments = {},
		fingerprint = content_fingerprint({ message_type = message_type, body = unsupported }),
	}
end

function Channel:queue_quoted(quote, provider_message_id, route, session_id, channel_session_id, received_at_ms)
	if not values.map(quote) then
		return nil
	end
	local qtype = quote.msgtype
	if not non_empty_str(qtype) then
		self:publish("channel.message.reference_unresolved", {
			provider_message_id = provider_message_id,
			reason = "missing_message_type",
		})
		return nil
	end
	local qcontent = self:map_content(quote, qtype)
	local conversation = route.conversation
	self:deliver({
		id = bcn.uuid.v5(bcn.uuid.url,
			"bcn:wecom:" .. self.bot_id .. ":quoted-message:" .. conversation .. ":" .. qcontent.fingerprint),
		thread_id = session_id,
		channel_session_id = channel_session_id,
		target = {
			kind = route.target_kind,
			thread_id = identity.conversation_thread_id(self.bot_id, conversation),
		},
		provider_chat_id = conversation,
		provider_message_id = qcontent.fingerprint,
		received_at_ms = received_at_ms,
		sender = { name = "unknown", kind = "unknown" },
		message_type = qtype,
		body = qcontent.body,
		mentions_agent = false,
		notifies_runtime = false,
		attachments = qcontent.attachments,
		metadata = { sender_kind = "unknown" },
	})
	return qcontent.fingerprint
end

function Channel:receive_message(ws, frame)
	local cmd = frame.cmd
	if cmd == "aibot_event_callback" or cmd == "aibot_topic_event_callback" then
		self:receive_event(ws, frame)
		return
	end
	local body = frame.body
	if not values.map(body) then
		self:publish("channel.message.filtered", { reason = "invalid_body", provider_message_id = bcn.json.null })
		return
	end
	local compat = body.compat_info
	if values.map(compat) and compat.source == "channel" then
		self:publish("channel.message.filtered", {
			reason = "native_topic_projection",
			provider_message_id = values.str(body.msgid) and body.msgid or bcn.json.null,
		})
		return
	end
	local route = self:route_message(body)
	if type(route) == "string" then
		self:publish("channel.message.filtered", {
			reason = route,
			provider_message_id = values.str(body.msgid) and body.msgid or bcn.json.null,
		})
		return
	end
	local prefix = route.target_kind == "dm" and "dm" or "group"
	local ident = "wecom:bot:" .. self.bot_id .. ":" .. prefix .. ":" .. route.conversation
	local channel_session_id = bcn.uuid.v5(bcn.uuid.url, ident)
	local session_id = bcn.uuid.v5(bcn.uuid.url, "bcn:" .. ident)
	local received_at_ms = bcn.now()
	local mapped = self:map_content(body, route.message_type)
	local metadata = { sender_kind = "human" }
	if values.int(body.create_time) then
		metadata.provider_create_time = body.create_time
	end
	local reference = self:queue_quoted(body.quote, route.provider_message_id, route,
		session_id, channel_session_id, received_at_ms)
	if reference ~= nil then
		metadata.provider_reply_to_message_id = reference
	end
	self:deliver({
		id = bcn.uuid.v5(bcn.uuid.url, "bcn:wecom:" .. self.bot_id .. ":message:" .. route.provider_message_id),
		thread_id = session_id,
		channel_session_id = channel_session_id,
		target = {
			kind = route.target_kind,
			thread_id = identity.conversation_thread_id(self.bot_id, route.conversation),
			reply_to_message_id = reference,
		},
		provider_chat_id = route.conversation,
		provider_message_id = route.provider_message_id,
		received_at_ms = received_at_ms,
		sender = { id = route.sender_id, kind = "human" },
		message_type = route.message_type,
		body = mapped.body,
		mentions_agent = route.mentions_agent,
		notifies_runtime = true,
		attachments = mapped.attachments,
		metadata = metadata,
	})
end

function Channel:materialize_attachment(ref, opts)
	if not values.map(ref) then
		return nil, "WeCom attachment reference is invalid"
	end
	if ref.kind == "topic" or ref.kind == "workspace" then
		return self.topics:materialize(ref, opts)
	end
	if ref.kind == "chat" then
		local ok, res = pcall(function()
			local download_opts = {
				url = ref.url,
				attachment_id = opts.attachment_id,
				name = "",
				kind = ref.media_kind,
				media_type = opts.media_type,
				timeout_ms = MEDIA_TIMEOUT_MS,
			}
			if non_empty_str(ref.aeskey) then
				local key = decode_aes_key(ref.aeskey)
				download_opts.decrypt = {
					algorithm = "aes-cbc",
					key = key,
					iv = key:sub(1, 16),
					padding_block_size = 32,
				}
			end
			return attachments.download(download_opts)
		end)
		if not ok then
			return nil, "wecom_media_download_failed:" .. self:describe(res)
		end
		return res
	end
	return nil, "WeCom attachment reference kind is unsupported"
end

return channel
