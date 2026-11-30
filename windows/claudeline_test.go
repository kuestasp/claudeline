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

// A gateway that blocks the client: /doctor must show its status and message, not a generic failure.
func TestDoctorReportsProviderBlock(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(403)
		fmt.Fprint(w, `{"error":{"message":"client not allowed: only Codex, Cursor, OpenCode"}}`)
	}))
	defer srv.Close()
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", srv.URL)
	t.Setenv("OPENAI_API_KEY", "test")
	line := doctorCheck(context.Background(), pOpenAI, "gpt-test")
	if line.ok || !strings.Contains(line.detail, "HTTP 403") || !strings.Contains(line.detail, "only Codex, Cursor, OpenCode") {
		t.Fatalf("got %+v", line)
	}
}

func TestDoctorReportsUnresolvableHost(t *testing.T) {
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", "https://doctor-test.invalid/v1")
	t.Setenv("OPENAI_API_KEY", "test")
	line := doctorCheck(context.Background(), pOpenAI, "gpt-test")
	if line.ok || !strings.HasPrefix(line.detail, "dns doctor-test.invalid") {
		t.Fatalf("got %+v", line)
	}
}

// /chat/completions refused with a pointer to the Responses API: the agent retries there, with the
// system prompt as instructions and tool results as function_call_output items, and reads usage.
func TestChatAgentFallsBackToResponsesAPI(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "r.txt")
	var bodies []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/chat/completions") {
			w.WriteHeader(400)
			fmt.Fprint(w, `{"error":{"message":"This model is only supported in v1/responses"}}`)
			return
		}
		var body map[string]any
		data, _ := io.ReadAll(r.Body)
		json.Unmarshal(data, &body)
		bodies = append(bodies, body)
		send := func(v any) { b, _ := json.Marshal(v); fmt.Fprintf(w, "data: %s\n\n", b) }
		if len(bodies) == 1 {
			args, _ := json.Marshal(map[string]string{"path": target, "content": "ok\n"})
			send(map[string]any{"type": "response.output_item.done", "item": map[string]any{"type": "function_call", "call_id": "fc1", "name": "write_file", "arguments": string(args)}})
		} else {
			send(map[string]any{"type": "response.output_text.delta", "delta": "done"})
			send(map[string]any{"type": "response.completed", "response": map[string]any{"usage": map[string]any{"input_tokens": 1200, "output_tokens": 34, "total_tokens": 1234}}})
		}
	}))
	defer srv.Close()
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", srv.URL)
	t.Setenv("OPENAI_API_KEY", "test")
	a := newChatAgent(pOpenAI, "codex-test", newToolRunner(true, nil))
	a.send(context.Background(), "make it")
	if data, _ := os.ReadFile(target); string(data) != "ok\n" {
		t.Fatalf("tool call from /responses didn't run: %q", data)
	}
	if len(bodies) != 2 {
		t.Fatalf("expected 2 /responses requests, got %d", len(bodies))
	}
	if ins, _ := bodies[0]["instructions"].(string); !strings.Contains(ins, "coding agent") {
		t.Fatalf("system prompt not sent as instructions: %v", bodies[0]["instructions"])
	}
	for _, item := range bodies[0]["input"].([]any) {
		if item.(map[string]any)["role"] == "system" {
			t.Fatal("system message sent as an input item")
		}
	}
	input := bodies[1]["input"].([]any)
	if last := input[len(input)-1].(map[string]any); last["type"] != "function_call_output" || last["call_id"] != "fc1" {
		t.Fatalf("tool result not sent back as function_call_output: %v", last)
	}
	if a.ContextTokens != 1234 {
		t.Fatalf("ContextTokens = %d, want 1234 from the usage block", a.ContextTokens)
	}
}

func TestAgentsScaffold(t *testing.T) {
	dir := t.TempDir()
	write := func(name, text string) {
		os.MkdirAll(filepath.Dir(filepath.Join(dir, name)), 0o755)
		os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644)
	}
	write("Package.swift", "")
	write("Sources/a/main.swift", "")
	write("windows/go.mod", "module x\n")
	write("web/package.json", `{"scripts":{"build":"tsc","test":"vitest"}}`)
	write("web/pnpm-lock.yaml", "")
	write("Makefile", "VERSION := 1\n.PHONY: test\nbuild: deps\n\tgo build\ntest:\n\tgo test\n")
	write("node_modules/x/package.json", "{}")
	want := "# AGENTS.md\n\n## Build and test\n\n" +
		"- `Package.swift`\n  - `swift build`\n" +
		"- `Makefile`\n  - `make build`\n  - `make test`\n" +
		"- `web/package.json`\n  - `cd web && pnpm install`\n  - `cd web && pnpm run build`\n  - `cd web && pnpm test`\n" +
		"- `windows/go.mod`\n  - `cd windows && go build ./...`\n  - `cd windows && go vet ./...`\n  - `cd windows && go test ./...`\n" +
		"\n## Layout\n\n- `Sources/`\n- `web/`\n- `windows/`\n\n## Notes\n\n"
	if got := agentsScaffold(dir); got != want {
		t.Fatalf("got:\n%s\nwant:\n%s", got, want)
	}
}


// CLAUDELINE_CONFIG_DIR must win over the home directory, or a test run rewrites the user's real config.
func TestConfigDirOverride(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("CLAUDELINE_CONFIG_DIR", dir)
	if got := configDir(); got != dir {
		t.Fatalf("configDir() = %q, want %q", got, dir)
	}
	cfg := loadConfig()
	cfg.Provider = "openai"
	cfg.save()
	if err := saveCustomProviders([]CustomProviderConfig{{ID: "t", Title: "t", BaseURL: "https://example.invalid/v1"}}); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"config.json", "providers.json"} {
		if _, err := os.Stat(filepath.Join(dir, name)); err != nil {
			t.Fatalf("%s not written to the override dir: %v", name, err)
		}
	}
	if loadConfig().Provider != "openai" {
		t.Fatal("config not read back from the override dir")
	}
}
