-- WeCom smart bots as an agent's channel.
local bcn = require "bcn"
local channel_mod = require "channel"
local errors = require "errors"
local identity = require "identity"
local outbound = require "outbound"
local values = require "values"

local DEFAULT_WEBSOCKET_URL <const> = identity.DEFAULT_WEBSOCKET_URL

local instance
-- send_id -> { parts = ..., prepared = ... }
local sends = {}

local function current()
	if instance == nil then
		errors.raise("RuntimeError", "WeCom channel is not initialized")
	end
	return instance
end

local function unwrap_guard(ok, ...)
	if not ok then
		error(errors.message((...)), 0)
	end
	return ...
end

local function guard(fn)
	return function(...)
		return unwrap_guard(pcall(fn, ...))
	end
end

local function prepare_send_call(request)
	return current():prepare_send(request)
end

local function release_send(send_id)
	local entry = sends[send_id]
	if entry == nil then
		return
	end
	sends[send_id] = nil
	outbound.release_stamps(entry.prepared)
end

local quit = bcn.quit
bcn.quit = function()
	for send_id in pairs(sends) do
		release_send(send_id)
	end
	local inst = instance
	instance = nil
	if inst ~= nil then
		inst:stop(5)
	end
	quit()
end

bcn.start {
	connect = guard(function(input, options)
		options = options or values.EMPTY
		local bot_id = options.bot_id
		if not values.str(bot_id) or bcn.text.is_blank(bot_id) then
			errors.raise("ValueError", "wecom bot_id is required")
		end
		-- secret_env is resolved by the node, which hands the value over as secret
		local secret = options.secret
		if not values.str(secret) or bcn.text.is_blank(secret) then
			errors.raise("ValueError", "wecom credential is missing: configure secret or secret_env")
		end
		local ws_url = options.websocket_url
		if values.null(ws_url) or ws_url == "" then
			ws_url = DEFAULT_WEBSOCKET_URL
		elseif not values.str(ws_url) or bcn.text.is_blank(ws_url) then
			errors.raise("ValueError", "wecom websocket_url must be a non-empty URL")
		end
		if instance == nil or not instance.running then
			instance = channel_mod.new(input, bot_id, secret, ws_url)
			instance:start(60)
		end
		return instance:get_identity()
	end),
	identity = guard(function()
		return current():get_identity()
	end),
	conversation_key = identity.conversation_key,
	dm_address = guard(function(request)
		return current():dm_address(request)
	end),
	backfill_provider_thread_id = guard(function(provider_thread_id)
		return current():backfill_provider_thread_id(provider_thread_id)
	end),
	prepare_send = function(request)
		local ok, descriptors, state = pcall(prepare_send_call, request)
		if not ok then
			return nil, errors.detail(descriptors, "prepare", "not_sent")
		end
		local send_id = bcn.uuid.v7()
		sends[send_id] = state
		return send_id, descriptors
	end,
	send_part = function(send_id, index, attempt)
		local entry = sends[send_id]
		local op = entry and entry.ops[index]
		if op == nil then
			return nil, errors.channel("ChannelError", "WeCom send part is not prepared",
				{ phase = "send", delivery = "not_sent" }).detail
		end
		local upload = op.kind == "upload"
		local ch = instance
		if ch == nil then
			return nil, errors.channel("ChannelConnectionError", "WeCom connection is unavailable",
				{ phase = upload and "upload" or "send", delivery = "not_sent" }).detail
		end
		local ok, receipt = pcall(ch.send_prepared_part, ch, entry, index, attempt)
		if not ok then
			return nil, errors.detail(receipt, upload and "upload" or "send", upload and "not_sent" or "unknown")
		end
		return receipt
	end,
	release = function(send_id)
		release_send(send_id)
	end,
	request_approval = guard(function(request, timeout_ms)
		return current():request_approval(request, timeout_ms)
	end),
	turn = guard(function(target, event)
		current():mark_read(event, target)
	end),
	reviewed = guard(function(event)
		current():forget_review(event)
	end),
	attachment = function(ref, opts)
		if instance == nil then
			return nil, "WeCom channel is not initialized"
		end
		return instance:materialize_attachment(ref, opts)
	end,
}
