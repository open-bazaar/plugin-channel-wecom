-- Name WeCom conversations, native topics, posts and replies.
local bcn = require "bcn"
local errors = require "errors"
local values = require "values"

local identity = {}

local PROVIDER_PREFIX <const> = "wecom"
local DEFAULT_WEBSOCKET_URL <const> = "wss://openws.work.weixin.qq.com"
identity.DEFAULT_WEBSOCKET_URL = DEFAULT_WEBSOCKET_URL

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

function identity.parse_topic_message_id(value)
	if not values.str(value) or value == "" then
		return nil, nil
	end
	local raw_post = value:match("^post:([^:]+)$")
	if raw_post ~= nil then
		local ok_p, post_id = pcall(bcn.url.unquote, raw_post)
		if not ok_p or post_id == "" then
			return nil, nil
		end
		return post_id, nil
	end
	local r_post, r_reply = value:match("^reply:([^:]+):([^:]+)$")
	if r_post ~= nil then
		local ok_p, post_id = pcall(bcn.url.unquote, r_post)
		local ok_r, reply_id = pcall(bcn.url.unquote, r_reply)
		if not ok_p or not ok_r or post_id == "" or reply_id == "" then
			return nil, nil
		end
		return post_id, reply_id
	end
	return nil, nil
end

function identity.conversation_key(target, configs)
	if target.kind ~= "group" or configs == nil or #configs == 0 then
		return nil
	end
	local topic <const> = identity.parse_topic(target.thread_id)
	local bot_id, chat_id
	if topic == nil then
		bot_id, chat_id = identity.parse_provider_thread_id(target.thread_id)
	else
		bot_id = topic.bot_id
	end
	local endpoint
	for i = 1, #configs do
		local cfg <const> = configs[i]
		local cfg_bot <const> = cfg.bot_id
		if not values.str(cfg_bot) or cfg_bot == "" then
			return nil
		end
		local ws_url = cfg.websocket_url
		if values.null(ws_url) or ws_url == "" then
			ws_url = DEFAULT_WEBSOCKET_URL
		elseif not values.str(ws_url) or bcn.text.is_blank(ws_url) then
			return nil
		end
		if cfg_bot == bot_id then
			if endpoint == nil then
				endpoint = ws_url
			elseif endpoint ~= ws_url then
				return nil
			end
		end
	end
	if endpoint == nil then
		return nil
	end
	if topic == nil then
		return string.format('[%s, "chat", %s]', bcn.json.encode(endpoint), bcn.json.encode(chat_id))
	end
	if topic.post_id == nil then
		return string.format('[%s, "topic", %s, null]', bcn.json.encode(endpoint), bcn.json.encode(topic.topic_id))
	end
	return string.format('[%s, "topic", %s, %s]', bcn.json.encode(endpoint), bcn.json.encode(topic.topic_id), bcn.json.encode(topic.post_id))
end

return identity
