package wecom_test

import (
	"bytes"
	"context"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/open-bazaar/test-bazaar-plugin/pkg/bcnacceptance"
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

func randomMarker() string {
	return "e2e-" + bcnacceptance.RandomHex(6)
}

func writeWeComConfig(homeDir, agentID string, channelOpts map[string]any, rootPostMarker string) error {
	var harnessOpts map[string]any
	if rootPostMarker != "" {
		harnessOpts = map[string]any{"root_post_marker": rootPostMarker}
	}
	return bcnacceptance.WriteNodeConfig(homeDir, bcnacceptance.NodeAgent{
		ID:      agentID,
		Name:    "WeCom Test",
		Mode:    "dangerous_individual",
		Sandbox: "danger-full-access",
		Channel: []map[string]any{bcnacceptance.Provider("wecom", channelOpts)},
		Harness: []map[string]any{bcnacceptance.Provider(bcnacceptance.FixtureHarness, harnessOpts)},
	})
}

func TestLiveWeComE2E(t *testing.T) {
	testedID := strings.TrimSpace(os.Getenv("WECOM_TEST_BOT_ID"))
	testedSecret := strings.TrimSpace(os.Getenv("WECOM_TEST_BOT_SECRET"))
	driverID := strings.TrimSpace(os.Getenv("WECOM_DRIVER_BOT_ID"))
	driverSecret := strings.TrimSpace(os.Getenv("WECOM_DRIVER_BOT_SECRET"))
	topicID := strings.TrimSpace(os.Getenv("WECOM_TEST_TOPIC_ID"))
	if testedID == "" || testedSecret == "" || driverID == "" || driverSecret == "" || topicID == "" {
		if os.Getenv("BCN_REQUIRE_LIVE_E2E") == "1" {
			t.Fatal("missing required WECOM_TEST_BOT_ID / WECOM_TEST_BOT_SECRET / WECOM_DRIVER_BOT_ID / WECOM_DRIVER_BOT_SECRET / WECOM_TEST_TOPIC_ID")
		}
		t.Skip("live WeCom E2E secrets/vars not configured")
	}

	bcnBin, err := bcnacceptance.ResolveBCNBin("")
	if err != nil {
		t.Fatalf("resolve bcn binary: %v", err)
	}
	pluginDir := strings.TrimSpace(os.Getenv("BCN_CHANNEL_PLUGIN_DIR"))
	if pluginDir == "" {
		pluginDir = ".."
	}
	fixtureHarnessDir := strings.TrimSpace(os.Getenv("BCN_FIXTURE_HARNESS_DIR"))
	if fixtureHarnessDir == "" {
		t.Fatal("BCN_FIXTURE_HARNESS_DIR is required (run via open-bazaar/test-bazaar-plugin/channel)")
	}

	artDir, err := bcnacceptance.ArtifactDir("", "wecom")
	if err != nil {
		t.Fatalf("artifact dir: %v", err)
	}
	tmp := t.TempDir()
	homeDir := filepath.Join(tmp, "home")
	const agentID = "wecom-test"

	wecomZip := filepath.Join(tmp, "wecom.zip")
	harnessZip := filepath.Join(tmp, "e2e-harness.zip")
	if _, err := bcnacceptance.PackagePluginDir(pluginDir, wecomZip); err != nil {
		t.Fatalf("package wecom plugin: %v", err)
	}
	if _, err := bcnacceptance.PackagePluginDir(fixtureHarnessDir, harnessZip); err != nil {
		t.Fatalf("package fixture harness: %v", err)
	}
	for _, z := range []string{wecomZip, harnessZip} {
		if _, err := bcnacceptance.InstallPluginZip(bcnBin, homeDir, z); err != nil {
			t.Fatalf("install %s: %v", filepath.Base(z), err)
		}
	}

	expectedAttachment, err := os.ReadFile(filepath.Join(fixtureHarnessDir, "attachment.txt"))
	if err != nil {
		t.Fatalf("read fixture attachment.txt: %v", err)
	}
	wsDir := filepath.Join(homeDir, "workspaces", agentID)
	if err := os.MkdirAll(wsDir, 0o700); err != nil {
		t.Fatalf("mkdir workspace: %v", err)
	}
	if err := os.WriteFile(filepath.Join(wsDir, "attachment.txt"), expectedAttachment, 0o600); err != nil {
		t.Fatalf("write workspace attachment.txt: %v", err)
	}

	driver := newWeComBot(driverID, driverSecret)
	opening := randomMarker()
	var activeNode *bcnacceptance.RunningBCN
	t.Cleanup(func() {
		if activeNode != nil {
			activeNode.DumpEventsToFile(filepath.Join(artDir, "audit-final.jsonl"))
			_ = activeNode.Stop()
		}
	})

	listReplies := func(postID string) ([]map[string]any, error) {
		var collected []map[string]any
		cursor := ""
		for {
			page, err := driver.call(context.Background(), "topic/get_reply_list", map[string]any{
				"topic_id": topicID,
				"post_id":  postID,
				"type":     1,
				"cursor":   cursor,
				"limit":    50,
			})
			if err != nil {
				return nil, err
			}
			rawList, _ := page["reply_list"].([]any)
			for _, item := range rawList {
				if m, ok := item.(map[string]any); ok {
					collected = append(collected, m)
				}
			}
			if hasMore, _ := page["has_more"].(bool); !hasMore {
				return collected, nil
			}
			cursor, _ = page["next_cursor"].(string)
		}
	}

	waitPosted := func(match func(map[string]any) bool) map[string]any {
		t.Helper()
		deadline := time.Now().Add(liveWaitTimeout)
		for time.Now().Before(deadline) {
			res, err := driver.call(context.Background(), "topic/get_post_list", map[string]any{
				"topic_id":  topicID,
				"type":      1,
				"sort_type": 1,
				"limit":     50,
			})
			if err == nil {
				if rawList, ok := res["post_list"].([]any); ok {
					for _, raw := range rawList {
						if item, ok := raw.(map[string]any); ok && match(item) {
							return item
						}
					}
				}
			}
			time.Sleep(2 * time.Second)
		}
		t.Fatalf("timed out waiting for WeCom post\n%s", activeNode.LogText())
		return nil
	}

	waitReplied := func(postID string, match func(map[string]any) bool) map[string]any {
		t.Helper()
		deadline := time.Now().Add(liveWaitTimeout)
		for time.Now().Before(deadline) {
			items, err := listReplies(postID)
			if err == nil {
				for _, item := range items {
					if creatorID(item) == testedID && match(item) {
						return item
					}
				}
			}
			time.Sleep(2 * time.Second)
		}
		t.Fatalf("timed out waiting for WeCom reply in post %s\n%s", postID, activeNode.LogText())
		return nil
	}

	// 1. Start node with secret_env and verify channel.connection.connected.
	if err := writeWeComConfig(homeDir, agentID, map[string]any{
		"bot_id":     testedID,
		"secret_env": "WECOM_TEST_BOT_SECRET",
	}, opening); err != nil {
		t.Fatalf("write env config: %v", err)
	}
	activeNode, err = bcnacceptance.StartBCNNode(bcnBin, homeDir, map[string]string{
		"WECOM_TEST_BOT_SECRET": testedSecret,
	}, filepath.Join(artDir, "node-env.log"))
	if err != nil {
		t.Fatalf("start node-env: %v", err)
	}

	connEv, err := activeNode.WaitEvent(liveWaitTimeout, 0, func(ev bcnacceptance.AuditEvent) bool {
		return ev.Name == "channel.connection.connected"
	})
	if err != nil {
		t.Fatalf("wait channel.connection.connected: %v\n%s", err, activeNode.LogText())
	}
	if ident := nestedMap(connEv.Payload, "identity"); fmt.Sprint(ident["id"]) != testedID {
		t.Fatalf("connected identity = %+v, want id=%s", ident, testedID)
	}

	// 2. Topic root pending review -> approve; subsequent post inherits approved review.
	if _, err := driver.call(context.Background(), "topic/send_post", map[string]any{
		"topic_id": topicID,
		"content":  opening + " open",
	}); err != nil {
		t.Fatalf("driver send open post: %v", err)
	}
	rootThread := topicProviderThread(testedID, topicID, "")
	rootEv, err := activeNode.WaitEvent(liveWaitTimeout, 0, func(ev bcnacceptance.AuditEvent) bool {
		if ev.Name != "channel.inbound.persisted" {
			return false
		}
		corr := nestedMap(ev.Payload, "correlation")
		return fmt.Sprint(corr["provider_thread_id"]) == rootThread
	})
	if err != nil {
		t.Fatalf("wait topic root persisted: %v\n%s", err, activeNode.LogText())
	}
	if meta := nestedMap(rootEv.Payload, "metadata"); fmt.Sprint(meta["review"]) != "pending" {
		t.Fatalf("topic root initial review = %v, want pending", meta["review"])
	}
	if _, err := bcnacceptance.RunBCN(bcnBin, homeDir, nil, "agent", "review", "approve", rootEv.Str("thread_id")); err != nil {
		t.Fatalf("approve topic root: %v", err)
	}

	second, err := driver.call(context.Background(), "topic/send_post", map[string]any{
		"topic_id": topicID,
		"content":  opening + " second",
	})
	if err != nil {
		t.Fatalf("driver send second post: %v", err)
	}
	secondThread := topicProviderThread(testedID, topicID, fmt.Sprint(second["post_id"]))
	secondEv, err := activeNode.WaitEvent(liveWaitTimeout, 0, func(ev bcnacceptance.AuditEvent) bool {
		if ev.Name != "channel.inbound.persisted" {
			return false
		}
		corr := nestedMap(ev.Payload, "correlation")
		return fmt.Sprint(corr["provider_thread_id"]) == secondThread
	})
	if err != nil {
		t.Fatalf("wait second post persisted: %v\n%s", err, activeNode.LogText())
	}
	if meta := nestedMap(secondEv.Payload, "metadata"); fmt.Sprint(meta["review"]) != "approved" {
		t.Fatalf("second post review = %v, want approved", meta["review"])
	}

	// 3. Proactive post opened by tested agent from the approved topic root.
	started := waitPosted(func(item map[string]any) bool {
		return creatorID(item) == testedID && fmt.Sprint(item["content"]) == opening+" post"
	})
	postID := fmt.Sprint(started["post_id"])

	// 4. Reply referencing asked reply via parent_reply_id.
	replyMarker := randomMarker()
	asked, err := driver.call(context.Background(), "topic/send_reply", map[string]any{
		"topic_id": topicID,
		"post_id":  postID,
		"content":  replyMarker + " reply",
	})
	if err != nil {
		t.Fatalf("driver send reply: %v", err)
	}
	answer := waitReplied(postID, func(item map[string]any) bool {
		return fmt.Sprint(item["content"]) == replyMarker+" reply"
	})
	if fmt.Sprint(answer["parent_reply_id"]) != fmt.Sprint(asked["reply_id"]) {
		t.Fatalf("reply parent_reply_id = %v, want %v", answer["parent_reply_id"], asked["reply_id"])
	}

	// 5. Long Markdown splitting (> 20,480 bytes).
	longMarker := randomMarker()
	if _, err := driver.call(context.Background(), "topic/send_reply", map[string]any{
		"topic_id": topicID,
		"post_id":  postID,
		"content":  longMarker + " long",
	}); err != nil {
		t.Fatalf("driver send long: %v", err)
	}
	endItem := waitReplied(postID, func(item map[string]any) bool {
		return strings.Contains(fmt.Sprint(item["content"]), "END "+longMarker)
	})
	allReplies, err := listReplies(postID)
	if err != nil {
		t.Fatalf("listReplies: %v", err)
	}
	secRe := regexp.MustCompile(regexp.QuoteMeta(longMarker) + `-(\d{4})`)
	endRe := regexp.MustCompile(`END ` + regexp.QuoteMeta(longMarker) + ` (\d+)`)
	endMatch := endRe.FindStringSubmatch(fmt.Sprint(endItem["content"]))
	if endMatch == nil {
		t.Fatalf("END marker missing total count in %q", endItem["content"])
	}
	wantTotal, _ := strconv.Atoi(endMatch[1])
	var parts []string
	var sections []int
	for _, item := range allReplies {
		content := fmt.Sprint(item["content"])
		if creatorID(item) == testedID && strings.Contains(content, longMarker) {
			parts = append(parts, content)
			for _, sub := range secRe.FindAllStringSubmatch(content, -1) {
				n, _ := strconv.Atoi(sub[1])
				sections = append(sections, n)
			}
		}
	}
	if len(parts) < 2 {
		t.Fatalf("expected >1 WeCom replies for long markdown, got %d", len(parts))
	}
	if len(sections) != wantTotal {
		t.Fatalf("expected %d sections across replies, got %d", wantTotal, len(sections))
	}
	for i, n := range sections {
		if n != i+1 {
			t.Fatalf("section %d out of order: got %d", i+1, n)
		}
	}

	// 6. Outbound attachment (attachment.txt).
	attachMarker := randomMarker()
	if _, err := driver.call(context.Background(), "topic/send_reply", map[string]any{
		"topic_id": topicID,
		"post_id":  postID,
		"content":  attachMarker + " attach",
	}); err != nil {
		t.Fatalf("driver send attach: %v", err)
	}
	attached := waitReplied(postID, func(item map[string]any) bool {
		list, _ := item["inline_file_list"].([]any)
		return len(list) > 0
	})
	attachFiles, _ := attached["inline_file_list"].([]any)
	firstFile, _ := attachFiles[0].(map[string]any)
	gotAttach, err := driver.download(context.Background(), firstFile)
	if err != nil {
		t.Fatalf("download outbound attachment: %v", err)
	}
	if !bytes.Equal(gotAttach, expectedAttachment) {
		t.Fatalf("outbound attachment content mismatch")
	}

	// 7. Inbound binary file upload + echo.
	echoMarker := randomMarker()
	payload := make([]byte, 4096)
	_, _ = rand.Read(payload)
	mediaID, err := driver.uploadFile(context.Background(), echoMarker+".bin", payload)
	if err != nil {
		t.Fatalf("driver uploadFile: %v", err)
	}
	if _, err := driver.call(context.Background(), "topic/send_reply", map[string]any{
		"topic_id": topicID,
		"post_id":  postID,
		"content":  echoMarker + " echo ${inline_file:echo}",
		"inline_file_list": []map[string]any{
			{"placeholder": "echo", "media_id": mediaID},
		},
	}); err != nil {
		t.Fatalf("driver send echo file: %v", err)
	}
	echoed := waitReplied(postID, func(item map[string]any) bool {
		list, _ := item["inline_file_list"].([]any)
		return len(list) > 0 && fmt.Sprint(item["reply_id"]) != fmt.Sprint(attached["reply_id"])
	})
	echoFiles, _ := echoed["inline_file_list"].([]any)
	if len(echoFiles) != 1 {
		t.Fatalf("expected 1 echoed file, got %d", len(echoFiles))
	}
	echoFile, _ := echoFiles[0].(map[string]any)
	gotEcho, err := driver.download(context.Background(), echoFile)
	if err != nil {
		t.Fatalf("download echoed file: %v", err)
	}
	if !bytes.Equal(gotEcho, payload) {
		t.Fatalf("echoed binary payload mismatch")
	}

	// 8. Takeover by another WebSocket subscribing as the same bot -> disconnected_event, retry_in_ms=null.
	beforeTakeover := activeNode.EventCount()
	dialCtx, dialCancel := context.WithTimeout(context.Background(), 30*time.Second)
	otherWS, _, err := websocket.Dial(dialCtx, wecomWSURL, &websocket.DialOptions{
		HTTPClient: &http.Client{Transport: wsHeaderCaseTransport{base: http.DefaultTransport}},
	})
	dialCancel()
	if err != nil {
		t.Fatalf("dial takeover websocket: %v", err)
	}
	subPayload, _ := json.Marshal(map[string]any{
		"cmd":     "aibot_subscribe",
		"headers": map[string]any{"req_id": "aibot_subscribe-" + bcnacceptance.RandomUUID()},
		"body":    map[string]any{"bot_id": testedID, "secret": testedSecret},
	})
	writeCtx, writeCancel := context.WithTimeout(context.Background(), 15*time.Second)
	err = otherWS.Write(writeCtx, websocket.MessageText, subPayload)
	writeCancel()
	if err != nil {
		_ = otherWS.CloseNow()
		t.Fatalf("write takeover subscribe: %v", err)
	}
	readCtx, readCancel := context.WithTimeout(context.Background(), 15*time.Second)
	_, _, err = otherWS.Read(readCtx)
	readCancel()
	if err != nil {
		_ = otherWS.CloseNow()
		t.Fatalf("read takeover subscribe ack: %v", err)
	}
	failEv, err := activeNode.WaitEvent(liveWaitTimeout, beforeTakeover, func(ev bcnacceptance.AuditEvent) bool {
		return ev.Name == "channel.connection.failed"
	})
	_ = otherWS.Close(websocket.StatusNormalClosure, "done")
	if err != nil {
		t.Fatalf("wait disconnected_event failure: %v\n%s", err, activeNode.LogText())
	}
	if failEv.Payload["retry_in_ms"] != nil {
		t.Fatalf("disconnected_event retry_in_ms = %v, want nil", failEv.Payload["retry_in_ms"])
	}
	if failEv.Error == nil || fmt.Sprint(failEv.Error["kind"]) != "wecom_disconnected_event" {
		t.Fatalf("disconnected_event error = %+v, want kind=wecom_disconnected_event", failEv.Error)
	}

	// 9. Stop node-env, verify zero secret leak, send an offline parent reply while stopped
	//    (so Step 10 genuinely proves missing-parent REST backfill), then restart with direct secret.
	activeNode.DumpEventsToFile(filepath.Join(artDir, "audit-env.jsonl"))
	if err := activeNode.Stop(); err != nil {
		t.Fatalf("stop node-env: %v", err)
	}
	if strings.Contains(activeNode.LogText(), testedSecret) {
		t.Fatalf("secret leaked into node-env.log")
	}
	activeNode = nil

	quoteMarker := randomMarker()
	offlineOrig, err := driver.call(context.Background(), "topic/send_reply", map[string]any{
		"topic_id": topicID,
		"post_id":  postID,
		"content":  quoteMarker + " offline original",
	})
	if err != nil {
		t.Fatalf("driver send offline original: %v", err)
	}

	if err := writeWeComConfig(homeDir, agentID, map[string]any{
		"bot_id": testedID,
		"secret": testedSecret,
	}, ""); err != nil {
		t.Fatalf("write direct-secret config: %v", err)
	}
	activeNode, err = bcnacceptance.StartBCNNode(bcnBin, homeDir, nil, filepath.Join(artDir, "node-direct.log"))
	if err != nil {
		t.Fatalf("start node-direct: %v", err)
	}
	if _, err := activeNode.WaitEvent(liveWaitTimeout, 0, func(ev bcnacceptance.AuditEvent) bool {
		return ev.Name == "channel.connection.connected"
	}); err != nil {
		t.Fatalf("wait direct channel.connection.connected: %v\n%s", err, activeNode.LogText())
	}

	// 10a. Verify reply works under direct secret.
	directMarker := randomMarker()
	directAsked, err := driver.call(context.Background(), "topic/send_reply", map[string]any{
		"topic_id": topicID,
		"post_id":  postID,
		"content":  directMarker + " reply",
	})
	if err != nil {
		t.Fatalf("driver send direct reply: %v", err)
	}
	directAns := waitReplied(postID, func(item map[string]any) bool {
		return fmt.Sprint(item["content"]) == directMarker+" reply"
	})
	if fmt.Sprint(directAns["parent_reply_id"]) != fmt.Sprint(directAsked["reply_id"]) {
		t.Fatalf("direct reply parent_reply_id = %v, want %v", directAns["parent_reply_id"], directAsked["reply_id"])
	}

	// 10b. Quoted reply referencing offlineOrig.
	// WeCom may replay the offline reply over WebSocket on reconnect (persisting it once with
	// notifies_runtime=true), in which case bcn deduplicates the subsequent quiet backfill.
	// Assert the quiet channel.received emitted by topic/get_reply_list backfill, confirm the
	// original reply is persisted on this node, and verify the quoted content is echoed back.
	beforeQuote := activeNode.EventCount()
	if _, err := driver.call(context.Background(), "topic/send_reply", map[string]any{
		"topic_id":        topicID,
		"post_id":         postID,
		"content":         quoteMarker + " quote",
		"parent_reply_id": fmt.Sprint(offlineOrig["reply_id"]),
	}); err != nil {
		t.Fatalf("driver send quote: %v", err)
	}
	if _, err := activeNode.WaitEvent(liveWaitTimeout, beforeQuote, func(ev bcnacceptance.AuditEvent) bool {
		if ev.Name != "channel.received" {
			return false
		}
		notifies, ok := ev.Payload["notifies_runtime"].(bool)
		return ok && !notifies && strings.Contains(fmt.Sprint(ev.Payload["body"]), quoteMarker+" offline original")
	}); err != nil {
		t.Fatalf("wait offline quoted backfill received: %v\n%s", err, activeNode.LogText())
	}
	if _, err := activeNode.WaitEvent(liveWaitTimeout, 0, func(ev bcnacceptance.AuditEvent) bool {
		if ev.Name != "channel.inbound.persisted" {
			return false
		}
		meta := nestedMap(ev.Payload, "metadata")
		return strings.Contains(fmt.Sprint(meta["text"]), quoteMarker+" offline original")
	}); err != nil {
		t.Fatalf("wait offline original persisted: %v\n%s", err, activeNode.LogText())
	}
	waitReplied(postID, func(item map[string]any) bool {
		return fmt.Sprint(item["content"]) == quoteMarker+" offline original"
	})

	if strings.Contains(activeNode.LogText(), testedSecret) {
		t.Fatalf("secret leaked into node-direct.log")
	}

	// Note: ordinary DM/group chat messages, encrypted chat media, template-card approval button presses,
	// and edited posts/replies cannot be triggered by a driver bot over WeCom OpenAPI and require manual verification.
}
