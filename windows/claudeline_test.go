package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSlashSuggestions(t *testing.T) {
	got := slashSuggestions("/mo", slashCommands)
	if len(got) != 2 || got[0].Name != "/model" || got[1].Name != "/models" {
		t.Fatalf("/mo → %v", got)
	}
	if got := slashSuggestions("/project ", slashCommands); len(got) != 2 {
		t.Fatalf("/project<space> should offer add and remove, got %v", got)
	}
	if got := slashSuggestions("hello", slashCommands); got != nil {
		t.Fatalf("plain text must not suggest commands, got %v", got)
	}
}

func TestKeyParsing(t *testing.T) {
	in := &rawInput{buf: []byte("a\x1b[A\x1b[200~line1\r\nline2\x1b[201~\x1b\r")}
	want := []keyKind{kChar, kUp, kPaste, kEsc, kEnter}
	for i, w := range want {
		k := in.next()
		if k.kind != w {
			t.Fatalf("key %d: got %v want %v", i, k.kind, w)
		}
		if k.kind == kPaste && k.text != "line1\nline2" {
			t.Fatalf("paste text %q", k.text)
		}
	}
}

func TestNormalizeBaseURL(t *testing.T) {
	cases := map[string]string{
		"https://api.example.com/v1/chat/completions": "https://api.example.com/v1",
		"https://api.example.com/v1/chat/completion":  "https://api.example.com/v1",
		"https://api.example.com/v1/":                 "https://api.example.com/v1",
	}
	for in, want := range cases {
		if got, ok := normalizeBaseURL(in); !ok || got != want {
			t.Errorf("%s → %q", in, got)
		}
	}
	if _, ok := normalizeBaseURL("not a url"); ok {
		t.Error("invalid URL accepted")
	}
}

func TestDisplayModelName(t *testing.T) {
	cases := map[string]string{"glm-5.3-flash": "GLM 5.3 Flash", "kimi-k2-pro": "Kimi K2 Pro", "openai/gpt-4o": "GPT 4o"}
	for in, want := range cases {
		if got := displayModelName(in); got != want {
			t.Errorf("%s → %q, want %q", in, got, want)
		}
	}
}

func TestEditFileKeepsWindowsLineEndings(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "a.txt")
	os.WriteFile(path, []byte("one\r\ntwo\r\nthree\r\n"), 0o644)
	tr := newToolRunner(true, nil)
	args, _ := json.Marshal(map[string]string{"path": path, "old_text": "one\ntwo", "new_text": "1\n2"})
	if res := tr.run(context.Background(), "edit_file", string(args)); !strings.HasPrefix(res, "edited") {
		t.Fatalf("edit failed: %s", res)
	}
	data, _ := os.ReadFile(path)
	if string(data) != "1\r\n2\r\nthree\r\n" {
		t.Fatalf("got %q", data)
	}
}

// A streamed reply with a tool call split across chunks, then a final answer.
func TestChatAgentToolLoop(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "hello.txt")
	var requests []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		data, _ := io.ReadAll(r.Body)
		json.Unmarshal(data, &body)
		requests = append(requests, body)
		w.Header().Set("Content-Type", "text/event-stream")
		msgs := body["messages"].([]any)
		last := msgs[len(msgs)-1].(map[string]any)
		send := func(v any) { b, _ := json.Marshal(v); fmt.Fprintf(w, "data: %s\n\n", b) }
		if last["role"] == "user" {
			args, _ := json.Marshal(map[string]string{"path": target, "content": "hi\n"})
			half := len(args) / 2
			send(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"tool_calls": []any{map[string]any{"index": 0, "id": "c1", "function": map[string]any{"name": "write_file", "arguments": string(args[:half])}}}}}}})
			send(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"tool_calls": []any{map[string]any{"index": 0, "function": map[string]any{"arguments": string(args[half:])}}}}}}})
		} else {
			send(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": "done"}}}})
		}
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", srv.URL)
	t.Setenv("OPENAI_API_KEY", "test")
	a := newChatAgent(pOpenAI, "gpt-test", newToolRunner(true, nil))
	a.send(context.Background(), "make the file")
	if data, err := os.ReadFile(target); err != nil || string(data) != "hi\n" {
		t.Fatalf("tool didn't write the file: %q %v", data, err)
	}
	if len(requests) != 2 {
		t.Fatalf("expected 2 requests, got %d", len(requests))
	}
	msgs := requests[1]["messages"].([]any)
	if tool := msgs[len(msgs)-1].(map[string]any); tool["role"] != "tool" || tool["tool_call_id"] != "c1" {
		t.Fatalf("tool result not sent back correctly: %v", tool)
	}
}

func TestCostWindow(t *testing.T) {
	t.Setenv("APPDATA", t.TempDir())
	t.Setenv("HOME", t.TempDir())
	recordCost("m", 0.25)
	recordCost("m", 0.5)
	if got := costSince(timeNowMinusHour()); got < 0.749 || got > 0.751 {
		t.Fatalf("costSince = %v", got)
	}
}

func timeNowMinusHour() time.Time { return time.Now().Add(-time.Hour) }

func TestDetectProviderFromKeyAndURL(t *testing.T) {
	cases := []struct{ key, url, want string }{
		{"sk-or-v1-abc", "", "openrouter"},
		{"AIzaSyABC", "", "gemini"},
		{"sk-proj-abc", "", "openai"},
		{"anything", "https://api.openai.com/v1", "openai"},
		{"anything", "openrouter.ai/api/v1", "openrouter"},
	}
	for _, tc := range cases {
		p, ok := detectBuiltin(tc.key, tc.url)
		if !ok || p.ID != tc.want {
			t.Errorf("detectBuiltin(%q, %q) = %q", tc.key, tc.url, p.ID)
		}
	}
	if _, ok := detectBuiltin("sk-x", "https://api.example.cn/v1"); ok {
		t.Error("custom URL detected as built-in")
	}
	if got := providerName("api.example.cn"); got != "example" {
		t.Errorf("providerName = %q", got)
	}
}

// Paste key + URL for an unknown OpenAI-compatible API: models come from its /models list.
func TestConnectCustomEndpointDetectsModels(t *testing.T) {
	t.Setenv("APPDATA", t.TempDir())
	t.Setenv("HOME", t.TempDir())
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer good-key" {
			w.WriteHeader(401)
			fmt.Fprint(w, `{"error":{"message":"bad key"}}`)
			return
		}
		fmt.Fprint(w, `{"data":[{"id":"glm-5.3"},{"id":"kimi-test"}]}`)
	}))
	defer srv.Close()
	if _, err := connectAPI(context.Background(), "wrong", srv.URL+"/v1/chat/completions", nil); err == nil || !strings.Contains(err.Error(), "bad key") {
		t.Fatalf("bad key should fail with the API's message, got %v", err)
	}
	res, err := connectAPI(context.Background(), "good-key", srv.URL+"/v1/chat/completions", nil)
	if err != nil {
		t.Fatal(err)
	}
	if !res.provider.Custom || strings.Join(res.models, ",") != "glm-5.3,kimi-test" {
		t.Fatalf("got %+v", res)
	}
	if k, ok := secretLoad(res.provider.ID); !ok || k != "good-key" {
		t.Fatal("key not stored")
	}
}

func TestVersionNewer(t *testing.T) {
	cases := []struct {
		a, b string
		want bool
	}{{"v1.3.0", "1.2.0", true}, {"v1.2.0", "1.2.0", false}, {"v1.10.0", "1.9.9", true}, {"v1.2", "1.2.1", false}}
	for _, tc := range cases {
		if got := versionNewer(tc.a, tc.b); got != tc.want {
			t.Errorf("versionNewer(%s, %s) = %v", tc.a, tc.b, got)
		}
	}
}
