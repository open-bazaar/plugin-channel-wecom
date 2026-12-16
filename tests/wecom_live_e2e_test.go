package wecom_test

import (
	"bytes"
	"context"
	"crypto/md5"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/open-bazaar/test-bazaar-plugin/pkg/bcnacceptance"
	"github.com/open-bazaar/test-bazaar-plugin/pkg/channeltest"
)

const (
	wecomTopicAPI   = "https://qyapi.weixin.qq.com/cgi-bin/aibot/"
	wecomWSURL      = "wss://openws.work.weixin.qq.com"
	liveWaitTimeout = 180 * time.Second
)

// wsHeaderCaseTransport preserves RFC 6455 Sec-WebSocket-* header casing for
// WeCom's openws server, which rejects Go's canonicalized Sec-Websocket-*.
type wsHeaderCaseTransport struct {
	base http.RoundTripper
}

func (t wsHeaderCaseTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	clone := req.Clone(req.Context())
	for _, pair := range [][2]string{
		{"Sec-Websocket-Key", "Sec-WebSocket-Key"},
		{"Sec-Websocket-Version", "Sec-WebSocket-Version"},
		{"Sec-Websocket-Protocol", "Sec-WebSocket-Protocol"},
		{"Sec-Websocket-Extensions", "Sec-WebSocket-Extensions"},
	} {
		if vals, ok := clone.Header[pair[0]]; ok {
			delete(clone.Header, pair[0])
			clone.Header[pair[1]] = vals
		}
	}
	return t.base.RoundTrip(clone)
}

type wecomBot struct {
	client *http.Client
	botID  string
	secret string
	token  string
}

func newWeComBot(botID, secret string) *wecomBot {
	return &wecomBot{
		client: &http.Client{
			Timeout: 45 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
		botID:  botID,
		secret: secret,
	}
}

func (b *wecomBot) post(ctx context.Context, op string, body map[string]any, token string) (map[string]any, error) {
	raw, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	target := wecomTopicAPI + op
	if token != "" {
		target += "?access_token=" + url.QueryEscape(token)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, target, bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var decoded map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&decoded); err != nil {
		return nil, err
	}
	code, _ := decoded["errcode"].(float64)
	if int(code) != 0 {
		return nil, fmt.Errorf("%s failed (%v): %v", op, decoded["errcode"], decoded["errmsg"])
	}
	return decoded, nil
}

func (b *wecomBot) call(ctx context.Context, op string, body map[string]any) (map[string]any, error) {
	if b.token == "" {
		ts := time.Now().Unix()
		nonce := strings.ReplaceAll(bcnacceptance.RandomUUID(), "-", "")
		sum := sha256.Sum256([]byte(fmt.Sprintf("%s%s%d%s", b.secret, b.botID, ts, nonce)))
		res, err := b.post(ctx, "get_token", map[string]any{
			"bot_id":    b.botID,
			"time":      ts,
			"nonce":     nonce,
			"signature": hex.EncodeToString(sum[:]),
		}, "")
		if err != nil {
			return nil, err
		}
		tok, _ := res["access_token"].(string)
		if tok == "" {
			return nil, fmt.Errorf("get_token missing access_token")
		}
		b.token = tok
	}
	return b.post(ctx, op, body, b.token)
}

func (b *wecomBot) uploadFile(ctx context.Context, name string, data []byte) (string, error) {
	sum := md5.Sum(data)
	initRes, err := b.call(ctx, "upload_media_init", map[string]any{
		"type":         "file",
		"filename":     name,
		"total_size":   len(data),
		"total_chunks": 1,
		"md5":          hex.EncodeToString(sum[:]),
	})
	if err != nil {
		return "", err
	}
	uploadID, _ := initRes["upload_id"].(string)
	if _, err := b.call(ctx, "upload_media_chunk", map[string]any{
		"upload_id":   uploadID,
		"chunk_index": 0,
		"base64_data": base64.StdEncoding.EncodeToString(data),
	}); err != nil {
		return "", err
	}
	fin, err := b.call(ctx, "upload_media_finish", map[string]any{"upload_id": uploadID})
	if err != nil {
		return "", err
	}
	mediaID, _ := fin["media_id"].(string)
	return mediaID, nil
}

func (b *wecomBot) download(ctx context.Context, item map[string]any) ([]byte, error) {
	dlURL, _ := item["download_url"].(string)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, dlURL, nil)
	if err != nil {
		return nil, err
	}
	if cname, _ := item["cookie_name"].(string); cname != "" {
		cval, _ := item["cookie_value"].(string)
		req.Header.Set("Cookie", cname+"="+cval)
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("download status %d", resp.StatusCode)
	}
	return io.ReadAll(resp.Body)
}

func quoteSegment(s string) string {
	return strings.ReplaceAll(url.QueryEscape(s), "+", "%20")
}

func topicProviderThread(botID, topicID, postID string) string {
	v := "wecom:" + quoteSegment(botID) + ":topic:" + quoteSegment(topicID)
	if postID != "" {
		v += ":post:" + quoteSegment(postID)
	}
	return v
}

func nestedMap(m map[string]any, key string) map[string]any {
	if m == nil {
		return nil
	}
	sub, _ := m[key].(map[string]any)
	return sub
}

func creatorID(item map[string]any) string {
	member := nestedMap(item, "creator")
	if member == nil {
		member = nestedMap(item, "creator_info")
	}
	if member == nil {
		return ""
	}
	for _, k := range []string{"aibotid", "botid", "userid"} {
		if v, _ := member[k].(string); v != "" {
			return v
		}
	}
	return ""
}

func hasEmojiFrom(item map[string]any, emojiType int, botID string) bool {
	if item == nil {
		return false
	}
	list, _ := item["emoji_list"].([]any)
	for _, raw := range list {
		info, _ := raw.(map[string]any)
		if info == nil {
			continue
		}
		code, ok := info["emoji_type"].(float64)
		if !ok || int(code) != emojiType {
			continue
		}
		users, _ := info["user_list"].([]any)
		for _, u := range users {
			member, _ := u.(map[string]any)
			if member == nil {
				continue
			}
			for _, k := range []string{"aibotid", "botid"} {
				if v, _ := member[k].(string); v == botID {
					return true
				}
			}
		}
	}
	return false
}

func waitEmoji(ctx context.Context, a *wecomBot, topicID, postID, replyID, botID string, emojiType int) error {
	var lastErr error
	for {
		method, listKey := "topic/get_post_list", "post_list"
		body := map[string]any{"topic_id": topicID, "type": 0, "post_id_list": []string{postID}}
		if replyID != "" {
			method, listKey = "topic/get_reply_list", "reply_list"
			body = map[string]any{"topic_id": topicID, "post_id": postID, "type": 0, "reply_id_list": []string{replyID}}
		}
		res, err := a.call(ctx, method, body)
		if err != nil {
			lastErr = err
		} else {
			items, _ := res[listKey].([]any)
			found := false
			for _, raw := range items {
				item, _ := raw.(map[string]any)
				if item == nil {
					continue
				}
				if replyID == "" && fmt.Sprint(item["post_id"]) != postID {
					continue
				}
				if replyID != "" && fmt.Sprint(item["reply_id"]) != replyID {
					continue
				}
				if hasEmojiFrom(item, emojiType, botID) {
					return nil
				}
				found = true
			}
			if found {
				lastErr = fmt.Errorf("emoji_type=%d from %s not present in emoji_list yet", emojiType, botID)
			} else {
				lastErr = fmt.Errorf("target item not returned by %s", method)
			}
		}
		select {
		case <-ctx.Done():
			if lastErr != nil {
				return lastErr
			}
			return ctx.Err()
		case <-time.After(time.Second):
		}
	}
}

func TestLiveWeComE2E(t *testing.T) {
	var (
		driverBot      *wecomBot
		testedBotID    string
		testTopicID    string
		reactedPostID  string
		reactedReply   [2]string
	)
	channeltest.Run(t, "acceptance.json", func(t *testing.T) channeltest.Driver {
		v := channeltest.RequireEnv(t, "WECOM_TEST_BOT_ID", "WECOM_TEST_BOT_SECRET", "WECOM_DRIVER_BOT_ID", "WECOM_DRIVER_BOT_SECRET", "WECOM_TEST_TOPIC_ID")
		a := newWeComBot(v[2], v[3])
		testedID, topicID := v[0], v[4]
		driverBot, testedBotID, testTopicID = a, testedID, topicID
		scope := func(postID string) channeltest.Target {
			key := fmt.Sprintf(`[%q, "topic", %q, null]`, wecomWSURL, topicID)
			if postID != "" {
				key = fmt.Sprintf(`[%q, "topic", %q, %q]`, wecomWSURL, topicID, postID)
			}
			return channeltest.Target{
				ID:              postID,
				ProviderThread:  topicProviderThread(testedID, topicID, postID),
				ConversationKey: key,
			}
		}
		root := scope("")
		root.ID = "root"
		normalize := func(item map[string]any, target channeltest.Target) channeltest.Message {
			id := fmt.Sprint(item["reply_id"])
			if target.ID == "root" {
				id = fmt.Sprint(item["post_id"])
				target = scope(id)
			}
			m := channeltest.Message{ID: id, Text: fmt.Sprint(item["content"]), ReplyTo: fmt.Sprint(item["parent_reply_id"]), FromTested: creatorID(item) == testedID, Target: target, Receipt: item}
			for _, field := range []string{"inline_file_list", "inline_image_list"} {
				list, _ := item[field].([]any)
				kind := "file"
				if field == "inline_image_list" {
					kind = "image"
				}
				for _, raw := range list {
					m.Attachments = append(m.Attachments, channeltest.Attachment{Kind: kind, Receipt: raw})
				}
			}
			return m
		}
		d := channeltest.Driver{Name: "wecom", Identity: testedID, Secret: v[1], SecretOption: "secret", SecretEnv: "WECOM_TEST_BOT_SECRET", Options: map[string]any{"bot_id": testedID}, Root: root, ProactiveTopic: true, DisconnectKind: "wecom_disconnected_event"}
		d.Send = func(ctx context.Context, target channeltest.Target, out channeltest.Outgoing) (channeltest.Message, error) {
			method := "topic/send_reply"
			body := map[string]any{"topic_id": topicID, "post_id": target.ID, "content": out.Text}
			if target.ID == "root" {
				method = "topic/send_post"
				delete(body, "post_id")
			}
			if out.ReplyTo != "" {
				body["parent_reply_id"] = out.ReplyTo
			}
			if out.File != nil {
				id, err := a.uploadFile(ctx, out.File.Name, out.File.Data)
				if err != nil {
					return channeltest.Message{}, err
				}
				body["content"] = out.Text + " ${inline_file:echo}"
				body["inline_file_list"] = []map[string]any{{"placeholder": "echo", "media_id": id}}
			}
			item, err := a.call(ctx, method, body)
			if err != nil {
				return channeltest.Message{}, err
			}
			// Topics send receipts contain IDs; the accepted content is in the request.
			item["content"] = body["content"]
			msg := normalize(item, target)
			if target.ID == "root" && strings.HasPrefix(out.Text, "Open acceptance conversation ") && reactedPostID == "" {
				reactedPostID = msg.ID
			} else if target.ID != "root" && strings.HasSuffix(out.Text, " reply") && reactedReply[1] == "" {
				reactedReply = [2]string{target.ID, msg.ID}
			}
			return msg, nil
		}
		d.Messages = func(ctx context.Context, target channeltest.Target) ([]channeltest.Message, error) {
			var out []channeltest.Message
			cursor := ""
			for {
				method, list := "topic/get_reply_list", "reply_list"
				body := map[string]any{"topic_id": topicID, "post_id": target.ID, "type": 1, "cursor": cursor, "limit": 50}
				if target.ID == "root" {
					method, list = "topic/get_post_list", "post_list"
					delete(body, "post_id")
					body["sort_type"] = 1
				}
				page, err := a.call(ctx, method, body)
				if err != nil {
					return nil, err
				}
				items, _ := page[list].([]any)
				for _, raw := range items {
					item, _ := raw.(map[string]any)
					out = append(out, normalize(item, target))
				}
				more, _ := page["has_more"].(bool)
				if !more {
					return out, nil
				}
				cursor, _ = page["next_cursor"].(string)
			}
		}
		d.Download = func(ctx context.Context, att channeltest.Attachment) ([]byte, error) {
			return a.download(ctx, att.Receipt.(map[string]any))
		}
		d.CreateTopic = func(ctx context.Context, text string) (channeltest.Target, error) {
			m, err := d.Send(ctx, root, channeltest.Outgoing{Text: text})
			return m.Target, err
		}
		d.Interrupt = func(ctx context.Context, _ *bcnacceptance.RunningBCN) (func(), error) {
			conn, _, err := websocket.Dial(ctx, wecomWSURL, &websocket.DialOptions{HTTPClient: &http.Client{Transport: wsHeaderCaseTransport{base: http.DefaultTransport}}})
			if err != nil {
				return nil, err
			}
			cleanup := func() { _ = conn.Close(websocket.StatusNormalClosure, "done") }
			raw, _ := json.Marshal(map[string]any{"cmd": "aibot_subscribe", "headers": map[string]any{"req_id": "aibot_subscribe-" + bcnacceptance.RandomUUID()}, "body": map[string]any{"bot_id": testedID, "secret": v[1]}})
			if err := conn.Write(ctx, websocket.MessageText, raw); err != nil {
				cleanup()
				return nil, err
			}
			_, _, err = conn.Read(ctx)
			if err != nil {
				cleanup()
				return nil, err
			}
			return cleanup, nil
		}
		return d
	})
	if driverBot == nil || t.Failed() {
		return
	}
	t.Run("topic-emoji-reaction", func(t *testing.T) {
		if reactedPostID == "" && reactedReply[1] == "" {
			t.Skip("no topic post or reply turns recorded")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		if reactedPostID != "" {
			if err := waitEmoji(ctx, driverBot, testTopicID, reactedPostID, "", testedBotID, 69); err != nil {
				t.Fatalf("post %s missing emoji_type=69 from %s: %v", reactedPostID, testedBotID, err)
			}
		}
		if reactedReply[1] != "" {
			if err := waitEmoji(ctx, driverBot, testTopicID, reactedReply[0], reactedReply[1], testedBotID, 69); err != nil {
				t.Fatalf("reply %s/%s missing emoji_type=69 from %s: %v", reactedReply[0], reactedReply[1], testedBotID, err)
			}
		}
	})
}
