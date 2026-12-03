-- Structured WeCom plugin errors and ChannelErrorDetail reporting.
local errors = {}

local Error = {}
Error.__index = Error
Error.__tostring = function(e)
	return e.message
end

function errors.new(class, message, fields)
	local e = fields or {}
	e.class = class
	e.message = message
	return setmetatable(e, Error)
end

function errors.raise(class, message, fields)
	error(errors.new(class, message, fields), 0)
end

function errors.is(e, class)
	return getmetatable(e) == Error and (class == nil or e.class == class)
end

function errors.io_code(e)
	if type(e) == "table" and type(e.code) == "string" and e.code ~= "" then
		return e.code
	end
	return nil
end

function errors.class(e)
	if getmetatable(e) == Error then
		return e.class
	end
	return "RuntimeError"
end

function errors.message(e)
	if type(e) == "table" and type(e.message) == "string" then
		return e.message
	end
	return (tostring(e):gsub("^[^:\n]+:%d+: ", ""))
end

local CHANNEL = {
	ChannelError = { kind = "channel_error", transient = false, rejected = false },
	ChannelUnavailableError = { kind = "channel_unavailable", transient = true, rejected = false },
	ChannelConnectionError = { kind = "channel_connection", transient = true, rejected = false },
	ChannelTimeoutError = { kind = "channel_timeout", transient = true, rejected = false },
	ChannelRateLimitError = { kind = "channel_rate_limit", transient = true, rejected = true },
	ChannelRejectedError = { kind = "channel_rejected", transient = false, rejected = true },
	ChannelAuthenticationError = { kind = "channel_authentication", transient = false, rejected = true },
}

function errors.channel(class, message, opts)
	local spec = CHANNEL[class]
	local phase = opts.phase
	local delivery = opts.delivery
	if delivery == nil then
		delivery = (spec.rejected or phase == "prepare" or phase == "connect" or phase == "upload") and "not_sent"
			or "unknown"
	end
	local retryable = opts.retryable
	if retryable == nil then
		retryable = spec.transient
	end
	return errors.new(class, message, {
		detail = {
			kind = spec.kind,
			message = message,
			phase = phase,
			delivery = delivery,
			retryable = retryable,
			code = opts.code,
			retry_after = opts.retry_after,
		},
	})
end

function errors.raise_channel(class, message, opts)
	error(errors.channel(class, message, opts), 0)
end

function errors.detail(cause, phase, delivery)
	if getmetatable(cause) == Error and cause.detail then
		return cause.detail
	end
	local message = errors.message(cause)
	if errors.class(cause) == "TimeoutError" then
		return errors.channel("ChannelTimeoutError", message ~= "" and message or "channel operation timed out",
			{ phase = phase, delivery = delivery }).detail
	end
	if errors.class(cause) == "ConnectionError" then
		return errors.channel("ChannelConnectionError", message, { phase = phase, delivery = delivery }).detail
	end
	return errors.channel("ChannelError", message ~= "" and message or errors.class(cause),
		{ phase = phase, delivery = delivery }).detail
end

return errors
