-- Name WeCom conversations, native topics, posts and replies.
-- Matches 0.3 bazaar_contrib_wecom.identity exactly.
local bcn = require "bcn"
local errors = require "errors"
local values = require "values"

local identity = {}

local PROVIDER_PREFIX <const> = "wecom"

function identity.conversation_thread_id(bot_id, conversation)
	return PROVIDER_PREFIX .. ":" .. bot_id .. ":" .. conversation
end

function identity.parse_provider_thread_id(value)
	if not values.str(value) or value == "" then
		errors.raise("ValueError", "WeCom provider_thread_id must be non-empty")
	end
	local c1 = value:find(":", 1, true)
	if not c1 or value:sub(1, c1 - 1) ~= PROVIDER_PREFIX then
		errors.raise("ValueError", "WeCom provider_thread_id has invalid format")
	end
	local c2 = value:find(":", c1 + 1, true)
	if not c2 then
		errors.raise("ValueError", "WeCom provider_thread_id has invalid format")
	end
	local bot_id = value:sub(c1 + 1, c2 - 1)
	local conversation = value:sub(c2 + 1)
	if bot_id == "" or conversation == "" then
		errors.raise("ValueError", "WeCom provider_thread_id has invalid format")
	end
	return bot_id, conversation
end

local TopicAddress = {}
TopicAddress.__index = TopicAddress

local function new_topic(bot_id, topic_id, post_id, cached_pid)
	return setmetatable({
		bot_id = bot_id,
		topic_id = topic_id,
		post_id = post_id,
		_provider_id = cached_pid,
	}, TopicAddress)
end

function identity.topic(bot_id, topic_id, post_id)
	return new_topic(bot_id, topic_id, post_id, nil)
end

function TopicAddress:provider_thread_id()
	local pid = self._provider_id
	if pid == nil then
		pid = "wecom:" .. bcn.url.quote(self.bot_id) .. ":topic:" .. bcn.url.quote(self.topic_id)
		if self.post_id ~= nil then
			pid = pid .. ":post:" .. bcn.url.quote(self.post_id)
		end
		self._provider_id = pid
	end
	return pid
end

local function safe_unquote(segment)
	local ok, decoded = pcall(bcn.url.unquote, segment)
	if not ok then
		errors.raise("ValueError", "WeCom topic address contains invalid percent-encoding")
	end
	return decoded
end

function identity.parse_topic(value)
	if not values.str(value) then
		return nil
	end
	local raw_bot, raw_topic = value:match("^wecom:([^:]*):topic:([^:]*)$")
	if raw_bot ~= nil then
		if raw_bot == "" or raw_topic == "" then
			errors.raise("ValueError", "WeCom topic address requires a bot and channel")
		end
		return new_topic(safe_unquote(raw_bot), safe_unquote(raw_topic), nil, nil)
	end
	local p_bot, p_topic, p_tag, p_post = value:match("^wecom:([^:]*):topic:([^:]*):([^:]*):([^:]*)$")
	if p_bot ~= nil then
		if p_bot == "" or p_topic == "" then
			errors.raise("ValueError", "WeCom topic address requires a bot and channel")
		end
		if p_tag ~= "post" or p_post == "" then
			errors.raise("ValueError", "WeCom topic address requires a post id")
		end
		return new_topic(safe_unquote(p_bot), safe_unquote(p_topic), safe_unquote(p_post), nil)
	end
	return nil
end

function identity.post_message_id(post_id)
	return "post:" .. bcn.url.quote(post_id)
end

function identity.reply_message_id(post_id, reply_id)
	return "reply:" .. bcn.url.quote(post_id) .. ":" .. bcn.url.quote(reply_id)
end

return identity
