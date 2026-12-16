-- Offline unit tests for WeCom topic emoji reactions and merged chat record expansion.
local host = require "test_host"

local now_ms = 1700000000000
local mono_ms = 1000
local uuid_seq = 0
local http_handler = nil
local sleep_hook = nil
local deferred_forks = false
local queued_forks = {}
local started_handlers = nil
local audit_events = {}
local sleeper_wakeups = {}

local function make_bcn()
	local bcn = {
		timer_max_delay_ms = 60000,
		instance = { agent = "agent-test" },
		json = {
			null = host.json_null,
			encode = host.json_encode,
			decode = host.json_decode,
			is_array = host.json_is_array,
			array = host.json_array,
		},
		url = {
			quote = host.url_quote,
			unquote = host.url_unquote,
			query_encode = host.query_encode,
		},
		crypto = {
			sha256 = host.sha256,
		},
		hex = {
			encode = host.hex_encode,
		},
		text = {
			replace = host.text_replace,
			trim = host.text_trim,
			is_blank = host.text_is_blank,
		},
		uuid = {
			url = "6ba7b811-9dad-11d1-80b4-00c04fd430c8",
			v5 = function(ns, name)
				return "v5:" .. ns .. ":" .. name
			end,
			v7 = function()
				uuid_seq = uuid_seq + 1
				return string.format("00000000-0000-7000-8000-%012d", uuid_seq)
			end,
		},
		log = {
			info = function() end,
			warning = function() end,
			error = function() end,
		},
		audit = {
			publish = function(name, ctx, payload, _, err)
				audit_events[#audit_events + 1] = {
					name = name,
					ctx = ctx,
					payload = payload,
					err = err,
				}
			end,
		},
		now = function()
			return now_ms
		end,
		monotonic_ms = function()
			return mono_ms
		end,
		fork = function(fn)
			if deferred_forks then
				queued_forks[#queued_forks + 1] = fn
				return
			end
			local co = coroutine.create(fn)
			local ok, err = coroutine.resume(co)
			if not ok then
				error(err, 0)
			end
		end,
		sleep = function(ms, co)
			mono_ms = mono_ms + ms
			if sleep_hook ~= nil then
				sleep_hook(ms, co)
			end
		end,
		wait = function() end,
		wakeup = function(co)
			sleeper_wakeups[#sleeper_wakeups + 1] = co
		end,
		call = function(addr, cmd)
			if cmd == "channel_session" then
				return { review = "approved", thread_id = "th-root" }
			end
			return nil
		end,
		send = function() end,
		start = function(handlers)
			started_handlers = handlers
		end,
		quit = function() end,
	}
	return bcn
end

package.preload["bcn"] = function()
	return make_bcn()
end
package.preload["bcn.http"] = function()
	return {
		request = function(req)
			if http_handler == nil then
				error({ code = "transport", message = "unexpected http request: " .. tostring(req.url) }, 0)
			end
			return http_handler(req)
		end,
	}
end
package.preload["bcn.attachments"] = function()
	return {
		download = function(opts)
			return { relative_path = "attachments/" .. (opts.name or "file"), size_bytes = 12, name = opts.name, media_type = "application/octet-stream" }
		end,
	}
end
package.preload["bcn.websocket"] = function()
	return {}
end

local bcn = require "bcn"
local errors = require "errors"
local identity = require "identity"
local topic_api = require "topic_api"
local topic = require "topic"
local values = require "values"

local function assert_eq(got, want, label)
	if got ~= want then
		error(string.format("%s: got %q, want %q", label, tostring(got), tostring(want)), 2)
	end
end

local function assert_true(cond, label)
	if not cond then
		error("assertion failed: " .. label, 2)
	end
end

local function assert_empty_sentinel()
	assert_true(next(values.EMPTY) == nil, "values.EMPTY must never be mutated")
end

local function json_resp(tbl, status)
	return { status = status or 200, body = bcn.json.encode(tbl) }
end

local function make_topics(bot_id)
	local emitted = {}
	local published = {}
	local t = topic.new("agent-1", bot_id, "secret-xyz", function(msg)
		emitted[#emitted + 1] = msg
	end, function(name, payload, err)
		published[#published + 1] = { name = name, payload = payload, err = err }
	end)
	t.stopping = false
	t.client:start()
	t.client.token = "tok-test"
	t.client.token_query = "?access_token=tok-test"
	t.client.expires_at_ms = mono_ms + 3600000
	t.names["t1"] = "Dev Topic"
	t.reviews["t1"] = "approved"
	return t, emitted, published
end

-- 1. identity.parse_topic_message_id
do
	local p, r = identity.parse_topic_message_id("post:p123")
	assert_eq(p, "p123", "post id")
	assert_eq(r, nil, "post has nil reply id")

	p, r = identity.parse_topic_message_id(identity.post_message_id("p:1/2 a%b"))
	assert_eq(p, "p:1/2 a%b", "encoded post roundtrip")
	assert_eq(r, nil, "encoded post reply nil")

	p, r = identity.parse_topic_message_id(identity.reply_message_id("p:1/2", "r:3 4"))
	assert_eq(p, "p:1/2", "encoded reply post_id roundtrip")
	assert_eq(r, "r:3 4", "encoded reply reply_id roundtrip")

	local invalid = {
		nil, "", 123, "channel", "channel:m1",
		"post:", "reply:p1:", "reply::r1",
		"post:p1:event:m1", "reply:p1:r1:event:m1",
		"context:post:p1", "plain_msgid",
		"post:%ZZ", "reply:p1:%GG", "reply:%ZZ:r1",
	}
	for i = 1, #invalid do
		local ip, ir = identity.parse_topic_message_id(invalid[i])
		assert_eq(ip, nil, "invalid[" .. tostring(i) .. "] post")
		assert_eq(ir, nil, "invalid[" .. tostring(i) .. "] reply")
	end
	assert_empty_sentinel()
	print("PASS: identity.parse_topic_message_id")
end

-- 2. Topic emoji reaction (mark_read -> topic/post_emoji)
do
	local calls = {}
	http_handler = function(req)
		calls[#calls + 1] = {
			url = req.url,
			body = bcn.json.decode(req.body),
		}
		return json_resp({ errcode = 0, errmsg = "ok" })
	end

	local t, _, published = make_topics("bot:1")
	local post_thread = identity.topic("bot:1", "t/1", "p:1"):provider_thread_id()

	-- Post reaction (no reply_id)
	t:mark_read({ session_id = "s1", turn_id = "u1", payload = { type = "started" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.post_message_id("p:1"),
	})
	assert_eq(#calls, 1, "post emoji call count")
	assert_true(calls[1].url:find("topic/post_emoji?access_token=tok-test", 1, true) ~= nil, "post_emoji endpoint")
	assert_eq(calls[1].body.topic_id, "t/1", "post topic_id")
	assert_eq(calls[1].body.post_id, "p:1", "post post_id")
	assert_eq(calls[1].body.reply_id, nil, "post omits reply_id")
	assert_eq(calls[1].body.emoji_type, 69, "post emoji_type=69")
	assert_eq(calls[1].body.action, 1, "post action=1")

	-- Dedupe within same turn
	t:mark_read({ session_id = "s1", turn_id = "u1", payload = { type = "content.delta" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.post_message_id("p:1"),
	})
	t:mark_read({ session_id = "s1", turn_id = "u1", payload = { type = "tool.started" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.post_message_id("p:1"),
	})
	assert_eq(#calls, 1, "deduped within same turn")

	-- Terminal cleans up dedupe entry
	t:mark_read({ session_id = "s1", turn_id = "u1", payload = { type = "completed" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.post_message_id("p:1"),
	})
	assert_true(next(t.reading) == nil, "reading map cleared on completed")

	-- Terminal types: failed, cancelled, interrupted also clear and never trigger reaction on their own
	for _, term in ipairs({ "failed", "cancelled", "interrupted" }) do
		t:mark_read({ session_id = "s1", turn_id = "term-" .. term, payload = { type = term } }, {
			kind = "group",
			thread_id = post_thread,
			reply_to_message_id = identity.post_message_id("p:1"),
		})
	end
	assert_eq(#calls, 1, "terminal-first never triggers reaction")

	-- Reply reaction (includes reply_id) on new turn
	t:mark_read({ session_id = "s1", turn_id = "u2", payload = { type = "started" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.reply_message_id("p:1", "r/9"),
	})
	assert_eq(#calls, 2, "reply emoji call count")
	assert_eq(calls[2].body.topic_id, "t/1", "reply topic_id")
	assert_eq(calls[2].body.post_id, "p:1", "reply post_id")
	assert_eq(calls[2].body.reply_id, "r/9", "reply reply_id")
	assert_eq(calls[2].body.emoji_type, 69, "reply emoji_type=69")
	assert_eq(calls[2].body.action, 1, "reply action=1")

	-- Cleanup on failed
	t:mark_read({ session_id = "s1", turn_id = "u2", payload = { type = "failed" } }, {
		kind = "group",
		thread_id = post_thread,
	})
	assert_true(next(t.reading) == nil, "reading map cleared on failed")

	-- Non-topic, wrong bot, channel root, synthetic :event:, mismatched post_id, malformed thread_id -> ignored
	local ignored_targets = {
		{ kind = "group", thread_id = identity.conversation_thread_id("bot:1", "chat123"), reply_to_message_id = "msg1" },
		{ kind = "dm", thread_id = identity.conversation_thread_id("bot:1", "user1"), reply_to_message_id = "msg2" },
		{ kind = "group", thread_id = identity.topic("other-bot", "t/1", "p:1"):provider_thread_id(), reply_to_message_id = identity.post_message_id("p:1") },
		{ kind = "group", thread_id = identity.topic("bot:1", "t/1"):provider_thread_id(), reply_to_message_id = "channel" },
		{ kind = "group", thread_id = identity.topic("bot:1", "t/1"):provider_thread_id(), reply_to_message_id = "channel:m1" },
		{ kind = "group", thread_id = post_thread, reply_to_message_id = identity.post_message_id("p:1") .. ":event:m1" },
		{ kind = "group", thread_id = post_thread, reply_to_message_id = identity.reply_message_id("p:1", "r1") .. ":event:m2" },
		{ kind = "group", thread_id = post_thread, reply_to_message_id = identity.post_message_id("other-post") },
		{ kind = "group", thread_id = post_thread, reply_to_message_id = "" },
		{ kind = "group", thread_id = "wecom:bot:1:topic:%ZZ", reply_to_message_id = identity.post_message_id("p:1") },
	}
	for i = 1, #ignored_targets do
		t:mark_read({ session_id = "s2", turn_id = "ig-" .. tostring(i), payload = { type = "started" } }, ignored_targets[i])
	end
	assert_eq(#calls, 2, "all non-topic / invalid targets ignored")
	assert_eq(#published, 0, "no errors published for ignored targets")

	-- API failure publishes channel.reaction.failed without raising
	http_handler = function()
		return json_resp({ errcode = 60020, errmsg = "not allowed" })
	end
	t:mark_read({ session_id = "s3", turn_id = "u3", payload = { type = "started" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.post_message_id("p:1"),
	})
	assert_eq(#published, 1, "reaction failure audited")
	assert_eq(published[1].name, "channel.reaction.failed", "audit event name")
	assert_eq(published[1].payload.emoji_type, 69, "audit payload emoji_type")
	assert_eq(published[1].err.kind, "wecom_topic_60020", "audit error kind")

	-- Stopping suppresses reaction and clears reading map
	t:stop(0)
	assert_true(next(t.reading) == nil, "stop clears reading map")
	t:mark_read({ session_id = "s4", turn_id = "u4", payload = { type = "started" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.post_message_id("p:1"),
	})
	assert_eq(#published, 1, "no call or audit after stop")

	-- Stopping before deferred forked reaction runs suppresses API call
	t = make_topics("bot:1")
	local deferred_calls = 0
	http_handler = function()
		deferred_calls = deferred_calls + 1
		return json_resp({ errcode = 0, errmsg = "ok" })
	end
	deferred_forks = true
	queued_forks = {}
	t:mark_read({ session_id = "s5", turn_id = "u5", payload = { type = "started" } }, {
		kind = "group",
		thread_id = post_thread,
		reply_to_message_id = identity.post_message_id("p:1"),
	})
	assert_eq(#queued_forks, 1, "fork queued")
	t:stop(0)
	deferred_forks = false
	queued_forks[1]()
	assert_eq(deferred_calls, 0, "stopped before fork ran skips post_emoji")

	assert_empty_sentinel()
	print("PASS: topic emoji reaction (mark_read)")
end

-- 3. topic_api inline_chat_record_list parsing + Client:chat_record validation
do
	local client = topic_api.new("bot1", "sec1")
	client:start()
	client.token = "tok"
	client.token_query = "?access_token=tok"
	client.expires_at_ms = mono_ms + 3600000

	http_handler = function(req)
		local body = bcn.json.decode(req.body)
		if req.url:find("topic/get_post_list", 1, true) then
			return json_resp({
				errcode = 0,
				errmsg = "ok",
				post_list = {
					{
						post_id = body.post_id_list[1],
						creator = { type = 0, userid = "u_alice" },
						create_time = 1700000000,
						content = "看聊天记录 ${inline_chat_record:ph_1}",
						inline_chat_record_list = {
							{ placeholder = "ph_1", chat_record_id = "cr_1" },
							{ placeholder = "", chat_record_id = "cr_bad" },
							{ placeholder = "ph_missing_id" },
						},
					},
				},
			})
		end
		if req.url:find("topic/get_reply_list", 1, true) then
			return json_resp({
				errcode = 0,
				errmsg = "ok",
				reply_list = {
					{
						reply_id = body.reply_id_list[1],
						creator = { type = 0, userid = "u_bob" },
						create_time = 1700000010,
						content = "no records here",
					},
				},
			})
		end
		error("unexpected url " .. req.url)
	end

	local post = client:post_item("t1", "p1")
	assert_eq(#post.inline_chat_record_list, 1, "valid inline_chat_record_list count")
	assert_eq(post.inline_chat_record_list[1].placeholder, "ph_1", "parsed placeholder")
	assert_eq(post.inline_chat_record_list[1].chat_record_id, "cr_1", "parsed chat_record_id")

	local reply = client:reply_item("t1", "p1", "r1")
	assert_true(reply.inline_chat_record_list == values.EMPTY, "absent inline_chat_record_list uses values.EMPTY")

	-- Invalid status rejected
	http_handler = function()
		return json_resp({ errcode = 0, errmsg = "ok", status = 2, msgtype = "merged_msg", merged_msg = { msg_item = bcn.json.array() } })
	end
	local ok_bad, err_bad = pcall(client.chat_record, client, "t1", "p1", "cr_1")
	assert_true(not ok_bad and errors.is(err_bad, "TopicApiError") and err_bad.code == "invalid_response", "rejects status=2")

	-- Non-array msg_item rejected
	http_handler = function()
		return json_resp({ errcode = 0, errmsg = "ok", status = 0, msgtype = "merged_msg", merged_msg = { msg_item = {} } })
	end
	local ok_bad_arr, err_bad_arr = pcall(client.chat_record, client, "t1", "p1", "cr_1")
	assert_true(not ok_bad_arr and errors.is(err_bad_arr, "TopicApiError") and err_bad_arr.code == "invalid_response", "rejects non-array msg_item")

	-- Empty / missing merged_msg accepted cleanly
	http_handler = function()
		return json_resp({ errcode = 0, errmsg = "ok", status = 0, msgtype = "merged_msg" })
	end
	local empty_cr = client:chat_record("t1", "p1", "cr_empty")
	assert_eq(empty_cr.status, 0, "empty status=0")
	assert_true(empty_cr.msg_item == values.EMPTY, "empty msg_item uses values.EMPTY")

	assert_empty_sentinel()
	print("PASS: topic_api chat_record parsing and validation")
end

-- 4. Full chat record expansion: all 6 msgtypes, sender types, UTC timestamps, attachments, bounded nesting
do
	local t, emitted, published = make_topics("bot1")
	local last_cr_req
	http_handler = function(req)
		last_cr_req = bcn.json.decode(req.body)
		return json_resp({
			errcode = 0,
			errmsg = "ok",
			status = 0,
			msgtype = "merged_msg",
			merged_msg = {
				msg_item = {
					{
						["from"] = { type = 0, id = "u_alice" },
						send_time = 1700000000,
						msgtype = "text",
						text = { content = "第一行\n第二行 ${inline_file:f0}" },
					},
					{
						["from"] = { type = 1, id = "bot_helper" },
						send_time = 0,
						msgtype = "image",
						image = { url = "https://img.example/a.png", file_name = "shot.png" },
					},
					{
						["from"] = { type = 2, name = "微信\n好友" },
						send_time = 1709164800,
						msgtype = "file",
						file = { url = "https://file.example/doc.pdf", file_name = "spec.pdf", file_size = 2048 },
					},
					{
						["from"] = { type = 100, id = "tmp_ext_1" },
						send_time = 1700000060,
						msgtype = "video",
						video = { url = "https://vid.example/demo.mp4" },
					},
					{
						send_time = 1700000120,
						msgtype = "mixed",
						mixed = {
							msg_item = {
								{ msgtype = "text", text = { content = "截图如下" } },
								{ msgtype = "image", image = { url = "https://img.example/m1.jpg" } },
								{ msgtype = "text", text = { content = "请确认" } },
							},
						},
					},
					{
						["from"] = { type = 0, id = "u_nest" },
						msgtype = "merged_msg",
						merged_msg = {
							msg_item = {
								{
									["from"] = { type = 0, id = "u_lvl2" },
									msgtype = "merged_msg",
									merged_msg = {
										msg_item = {
											{
												["from"] = { type = 0, id = "u_lvl3" },
												msgtype = "text",
												text = { content = "level-3 ok" },
											},
											{
												["from"] = { type = 0, id = "u_lvl3_deep" },
												msgtype = "merged_msg",
												merged_msg = {
													msg_item = {
														{
															["from"] = { type = 0, id = "u_lvl4" },
															msgtype = "text",
															text = { content = "level-4 must not expand" },
														},
													},
												},
											},
										},
									},
								},
							},
						},
					},
					{
						["from"] = { type = 0, id = "u_other" },
						msgtype = "location",
					},
				},
			},
		})
	end

	local addr = identity.topic("bot1", "t1", "p1")
	t:emit_content(addr, {
		post_id = "p1",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "${inline_mention:m0} 文件 ${inline_file:f0}\n记录：${inline_chat_record:cr0}",
		is_recalled = false,
		is_modified = false,
		modify_time = 0,
		inline_mention_list = { { placeholder = "m0", member = { type = 1, id = "bot1" } } },
		inline_file_list = {
			{
				placeholder = "f0",
				file_name = "outer.txt",
				download_url = "https://outer.example/outer.txt",
				cookie_name = "ck",
				cookie_value = "cv",
			},
		},
		inline_chat_record_list = { { placeholder = "cr0", chat_record_id = "rec_all_types" } },
		image_list = values.EMPTY,
	}, identity.post_message_id("p1"), { msgid = "ev-1", create_time = 1700001000 }, { name = "Dev Topic · p1" })

	assert_eq(last_cr_req.topic_id, "t1", "chat_record topic_id")
	assert_eq(last_cr_req.post_id, "p1", "chat_record post_id")
	assert_eq(last_cr_req.chat_record_id, "rec_all_types", "chat_record id")
	assert_eq(#published, 0, "no audit errors on success")
	assert_eq(#emitted, 1, "emitted 1 message")

	local msg = emitted[1]
	assert_true(msg.mentions_agent, "mentions_agent preserved")
	assert_true(msg.body:find("@bot1  文件 [File: outer.txt]\n记录：[Chat record]", 1, true) ~= nil, "outer mentions/file replaced before chat record")
	assert_true(msg.body:find("- u_alice (2023-11-14 22:13:20Z): 第一行\n  第二行 ${inline_file:f0}", 1, true) ~= nil, "literal inline_file inside chat record NOT rewritten by outer post")
	assert_true(msg.body:find("- bot_helper (1970-01-01 00:00:00Z): [Image: shot.png]", 1, true) ~= nil, "image formatted with epoch UTC")
	assert_true(msg.body:find("- 微信 好友 (2024-02-29 00:00:00Z): [File: spec.pdf]", 1, true) ~= nil, "WeChat sender newline sanitized + leap day UTC")
	assert_true(msg.body:find("- tmp_ext_1 (2023-11-14 22:14:20Z): [Video: chat-record-video-1]", 1, true) ~= nil, "unnamed video formatted")
	assert_true(msg.body:find("- unknown (2023-11-14 22:15:20Z): 截图如下\n  [Image: chat-record-image-2]\n  请确认", 1, true) ~= nil, "mixed preserves order and unknown sender")
	assert_true(msg.body:find("level-3 ok", 1, true) ~= nil, "depth 3 expands")
	assert_true(msg.body:find("[Nested chat record omitted]", 1, true) ~= nil, "depth > 3 bounded")
	assert_true(msg.body:find("level-4 must not expand", 1, true) == nil, "depth 4 content omitted")
	assert_true(msg.body:find("- u_other: [Unsupported message type: location]", 1, true) ~= nil, "unknown msgtype fallback")
	assert_true(msg.body:find("[/Chat record]", 1, true) ~= nil, "closing tag")

	-- Attachments: 1 outer file + 4 chat-record media (image, file, video, mixed image)
	assert_eq(#msg.attachments, 5, "total attachments count")
	assert_eq(msg.attachments[1].name, "outer.txt", "att 1 outer file")
	assert_eq(msg.attachments[2].kind, "image", "att 2 image")
	assert_eq(msg.attachments[2].name, "shot.png", "att 2 name")
	assert_eq(msg.attachments[2].ref.item.download_url, "https://img.example/a.png", "att 2 url")
	assert_eq(msg.attachments[2].ref.item.cookie_name, "", "att 2 unencrypted empty cookie")
	assert_eq(msg.attachments[3].kind, "file", "att 3 file")
	assert_eq(msg.attachments[3].name, "spec.pdf", "att 3 name")
	assert_eq(msg.attachments[4].kind, "video", "att 4 video")
	assert_eq(msg.attachments[4].name, "chat-record-video-1", "att 4 fallback video name")
	assert_eq(msg.attachments[5].kind, "image", "att 5 mixed image")
	assert_eq(msg.attachments[5].name, "chat-record-image-2", "att 5 mixed image name")

	assert_empty_sentinel()
	print("PASS: full chat record expansion (all types, nesting, attachments)")
end

-- 5. Multi-record cross-injection safety, unknown placeholder preservation, duplicate chat_record_id dedupe, unplaced record append
do
	local t, emitted = make_topics("bot1")
	local fetched_ids = {}
	http_handler = function(req)
		local body = bcn.json.decode(req.body)
		fetched_ids[#fetched_ids + 1] = body.chat_record_id
		if body.chat_record_id == "cr_a" then
			return json_resp({
				errcode = 0,
				errmsg = "ok",
				status = 0,
				msgtype = "merged_msg",
				merged_msg = {
					msg_item = {
						{ ["from"] = { type = 0, id = "u1" }, msgtype = "text", text = { content = "contains ${inline_chat_record:b} literally" } },
					},
				},
			})
		end
		return json_resp({
			errcode = 0,
			errmsg = "ok",
			status = 0,
			msgtype = "merged_msg",
			merged_msg = {
				msg_item = {
					{ ["from"] = { type = 0, id = "u2" }, msgtype = "text", text = { content = "record B body" } },
				},
			},
		})
	end

	local addr = identity.topic("bot1", "t1", "p2")
	t:emit_content(addr, {
		post_id = "p2",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "PREFIX ${inline_chat_record:unknown} A=${inline_chat_record:a} A2=${inline_chat_record:a_dup}",
		is_recalled = false,
		is_modified = false,
		modify_time = 0,
		inline_mention_list = values.EMPTY,
		inline_file_list = values.EMPTY,
		inline_chat_record_list = {
			{ placeholder = "a", chat_record_id = "cr_a" },
			{ placeholder = "a_dup", chat_record_id = "cr_a" },
			{ placeholder = "b", chat_record_id = "cr_b" },
		},
		image_list = values.EMPTY,
	}, identity.post_message_id("p2"), { msgid = "ev-2", create_time = 1700001000 }, { name = "Dev Topic · p2" })

	assert_eq(#fetched_ids, 2, "dedupes identical chat_record_id within one post")
	local body = emitted[1].body
	assert_true(body:find("PREFIX ${inline_chat_record:unknown} A=[Chat record]", 1, true) == 1, "preserves prefix before unknown placeholder")
	assert_true(body:find("contains ${inline_chat_record:b} literally", 1, true) ~= nil, "no cross-placeholder injection from cr_a into b")
	assert_true(body:find("A2=[Chat record]", 1, true) ~= nil, "duplicate chat_record_id placeholder expanded")
	assert_true(body:find("\n[Chat record]\n- u2: record B body\n[/Chat record]", 1, true) ~= nil, "unplaced record appended")

	assert_empty_sentinel()
	print("PASS: multi-record cross-injection safety and dedupe")
end

-- 6. status == 1 bounded retry -> success, exhaustion -> partial fallback, stopping -> abort
do
	-- 6a. status=1 twice, then status=0
	local t, emitted, published = make_topics("bot1")
	t.chat_record_retry_delays_ms = { 10, 20, 30 }
	local attempts = 0
	local sleeps = {}
	sleep_hook = function(ms)
		sleeps[#sleeps + 1] = ms
	end
	http_handler = function()
		attempts = attempts + 1
		if attempts < 3 then
			return json_resp({
				errcode = 0,
				errmsg = "ok",
				status = 1,
				msgtype = "merged_msg",
				merged_msg = {
					msg_item = {
						{ ["from"] = { type = 0, id = "u1" }, msgtype = "text", text = { content = "only text so far" } },
					},
				},
			})
		end
		return json_resp({
			errcode = 0,
			errmsg = "ok",
			status = 0,
			msgtype = "merged_msg",
			merged_msg = {
				msg_item = {
					{ ["from"] = { type = 0, id = "u1" }, msgtype = "text", text = { content = "only text so far" } },
					{ ["from"] = { type = 0, id = "u1" }, msgtype = "image", image = { url = "https://img.example/ready.png", file_name = "ready.png" } },
				},
			},
		})
	end

	t:emit_content(identity.topic("bot1", "t1", "p3"), {
		post_id = "p3",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "${inline_chat_record:r1}",
		is_recalled = false,
		is_modified = false,
		modify_time = 0,
		inline_mention_list = values.EMPTY,
		inline_file_list = values.EMPTY,
		inline_chat_record_list = { { placeholder = "r1", chat_record_id = "cr_retry_ok" } },
		image_list = values.EMPTY,
	}, identity.post_message_id("p3"), { msgid = "ev-3", create_time = 1700001000 }, { name = "Dev Topic · p3" })

	assert_eq(attempts, 3, "retried until status=0")
	assert_eq(#sleeps, 2, "slept twice between 3 attempts")
	assert_eq(sleeps[1], 10, "first retry delay")
	assert_eq(sleeps[2], 20, "second retry delay")
	assert_eq(#published, 0, "no partial audit when eventually ready")
	assert_eq(#emitted[1].attachments, 1, "ready image attached without mutating values.EMPTY")
	assert_true(emitted[1].body:find("[Image: ready.png]", 1, true) ~= nil, "ready image rendered")

	-- 6b. status=1 exhausts bounded retries -> partial fallback + audit, never drops post
	t, emitted, published = make_topics("bot1")
	t.chat_record_retry_delays_ms = { 5, 5 }
	attempts = 0
	http_handler = function()
		attempts = attempts + 1
		return json_resp({
			errcode = 0,
			errmsg = "ok",
			status = 1,
			msgtype = "merged_msg",
			merged_msg = {
				msg_item = {
					{ ["from"] = { type = 0, id = "u1" }, msgtype = "text", text = { content = "partial text" } },
				},
			},
		})
	end
	t:emit_content(identity.topic("bot1", "t1", "p4"), {
		post_id = "p4",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "头 ${inline_chat_record:r1} 尾",
		is_recalled = false,
		is_modified = false,
		modify_time = 0,
		inline_mention_list = values.EMPTY,
		inline_file_list = values.EMPTY,
		inline_chat_record_list = { { placeholder = "r1", chat_record_id = "cr_partial" } },
		image_list = values.EMPTY,
	}, identity.post_message_id("p4"), { msgid = "ev-4", create_time = 1700001000 }, { name = "Dev Topic · p4" })

	assert_eq(attempts, 3, "bounded retry cap (1 + 2 delays)")
	assert_eq(#published, 1, "partial audit emitted")
	assert_eq(published[1].name, "channel.topic.chat_record_partial", "partial audit name")
	assert_eq(#emitted, 1, "post still emitted")
	assert_true(emitted[1].body:find("partial text", 1, true) ~= nil, "partial text kept")
	assert_true(emitted[1].body:find("[Some media in chat record is still processing]", 1, true) ~= nil, "partial note present")

	-- 6c. stopping during status=1 retry aborts immediately without emitting
	t, emitted, published = make_topics("bot1")
	t.chat_record_retry_delays_ms = { 10, 20, 30 }
	attempts = 0
	sleep_hook = function()
		t:stop(0)
	end
	http_handler = function()
		attempts = attempts + 1
		return json_resp({ errcode = 0, errmsg = "ok", status = 1, msgtype = "merged_msg", merged_msg = { msg_item = bcn.json.array() } })
	end
	t:emit_content(identity.topic("bot1", "t1", "p5"), {
		post_id = "p5",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "${inline_chat_record:r1}",
		is_recalled = false,
		is_modified = false,
		modify_time = 0,
		inline_mention_list = values.EMPTY,
		inline_file_list = values.EMPTY,
		inline_chat_record_list = { { placeholder = "r1", chat_record_id = "cr_stop" } },
		image_list = values.EMPTY,
	}, identity.post_message_id("p5"), { msgid = "ev-5", create_time = 1700001000 }, { name = "Dev Topic · p5" })

	assert_eq(attempts, 1, "stopped after first sleep, no extra calls")
	assert_eq(#emitted, 0, "aborted cleanly when stopping")
	assert_eq(#published, 0, "no audit noise on stop")
	sleep_hook = nil

	assert_empty_sentinel()
	print("PASS: status=1 bounded retry, partial fallback, and stopping")
end

-- 7. Error handling: non-transient degrades + audits; transient propagates; recalled skips fetch
do
	-- 7a. Non-transient failure
	local t, emitted, published = make_topics("bot1")
	http_handler = function()
		return json_resp({ errcode = 81001, errmsg = "chat record deleted" })
	end
	t:emit_content(identity.topic("bot1", "t1", "p6"), {
		post_id = "p6",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "用户正文 ${inline_chat_record:r1}",
		is_recalled = false,
		is_modified = false,
		modify_time = 0,
		inline_mention_list = values.EMPTY,
		inline_file_list = values.EMPTY,
		inline_chat_record_list = { { placeholder = "r1", chat_record_id = "cr_err" } },
		image_list = values.EMPTY,
	}, identity.post_message_id("p6"), { msgid = "ev-6", create_time = 1700001000 }, { name = "Dev Topic · p6" })

	assert_eq(#emitted, 1, "post not dropped on non-transient failure")
	assert_eq(emitted[1].body, "用户正文 [Chat record unavailable]", "fallback placeholder text")
	assert_eq(#published, 1, "unavailable audit published")
	assert_eq(published[1].name, "channel.topic.chat_record_unavailable", "unavailable audit name")
	assert_eq(published[1].payload.chat_record_id, "cr_err", "unavailable audit chat_record_id")
	assert_eq(published[1].err.kind, "wecom_topic_81001", "unavailable audit kind")

	-- 7b. Transient error propagates to worker retry
	t, emitted, published = make_topics("bot1")
	http_handler = function()
		return { status = 503, body = "unavailable" }
	end
	local ok_tr, err_tr = pcall(t.emit_content, t, identity.topic("bot1", "t1", "p7"), {
		post_id = "p7",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "${inline_chat_record:r1}",
		is_recalled = false,
		is_modified = false,
		modify_time = 0,
		inline_mention_list = values.EMPTY,
		inline_file_list = values.EMPTY,
		inline_chat_record_list = { { placeholder = "r1", chat_record_id = "cr_503" } },
		image_list = values.EMPTY,
	}, identity.post_message_id("p7"), { msgid = "ev-7", create_time = 1700001000 }, { name = "Dev Topic · p7" })
	assert_true(not ok_tr and errors.is(err_tr, "TopicApiError") and err_tr.transient == true, "transient error propagates")
	assert_eq(#emitted, 0, "not emitted before retry")

	-- 7c. Recalled post skips get_chat_record completely
	t, emitted, published = make_topics("bot1")
	local recall_calls = 0
	http_handler = function()
		recall_calls = recall_calls + 1
		return json_resp({ errcode = 81001, errmsg = "recalled" })
	end
	t:emit_content(identity.topic("bot1", "t1", "p8"), {
		post_id = "p8",
		creator = { type = 0, id = "u_poster" },
		create_time = 1700001000,
		content = "${inline_chat_record:r1}",
		is_recalled = true,
		is_modified = true,
		modify_time = 1700001100,
		inline_mention_list = values.EMPTY,
		inline_file_list = values.EMPTY,
		inline_chat_record_list = { { placeholder = "r1", chat_record_id = "cr_rec" } },
		image_list = values.EMPTY,
	}, identity.post_message_id("p8"), { msgid = "ev-8", create_time = 1700001100 }, { name = "Dev Topic · p8", modified = true })
	assert_eq(recall_calls, 0, "recalled post must not call get_chat_record")
	assert_eq(emitted[1].body, "[Content recalled]", "recalled body preserved")

	assert_empty_sentinel()
	print("PASS: chat record error handling and recalled skip")
end

-- 8. main.lua turn hook wiring check
do
	local channel_mod = require "channel"
	local mark_read_args = nil
	local orig_new = channel_mod.new
	channel_mod.new = function(input, bot_id, secret, ws_url)
		local ch = orig_new(input, bot_id, secret, ws_url)
		ch.start = function(self)
			self.running = true
		end
		ch.mark_read = function(self, event, target)
			mark_read_args = { event = event, target = target }
		end
		return ch
	end
	require "main"
	assert_true(started_handlers ~= nil and type(started_handlers.turn) == "function", "main registers turn handler")
	started_handlers.connect({ agent_id = "agent-test" }, { bot_id = "bot1", secret = "sec1" })
	local tgt = { kind = "group", thread_id = identity.topic("bot1", "t1", "p1"):provider_thread_id(), reply_to_message_id = "post:p1" }
	local ev = { session_id = "s1", turn_id = "u1", payload = { type = "started" } }
	started_handlers.turn(tgt, ev)
	assert_true(mark_read_args ~= nil, "turn called Channel:mark_read")
	assert_true(mark_read_args.target == tgt, "turn forwards target as 2nd arg to mark_read")
	assert_true(mark_read_args.event == ev, "turn forwards event as 1st arg to mark_read")
	assert_empty_sentinel()
	print("PASS: main.lua turn hook wiring")
end

print("ALL OFFLINE WECOM TESTS PASSED")
