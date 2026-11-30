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
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"
)

// Every test gets a throwaway config dir: nothing here may read or write the user's real one.
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "claudeline-test-*")
	if err != nil {
		panic(err)
	}
	os.Setenv("CLAUDELINE_CONFIG_DIR", dir)
	code := m.Run()
	os.RemoveAll(dir)
	os.Exit(code)
}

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

// MARK: batch: denial loop, cost, memory, prompt line, system prompt

func sseSend(w io.Writer, v any) { b, _ := json.Marshal(v); fmt.Fprintf(w, "data: %s\n\n", b) }

func toolCallChunk(index int, id, name string, args any) map[string]any {
	a, _ := json.Marshal(args)
	return map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"tool_calls": []any{
		map[string]any{"index": index, "id": id, "function": map[string]any{"name": name, "arguments": string(a)}}}}}}}
}

// A refused call: the rest of the reply isn't run, the model gets exactly one more request with
// tool_choice none, and whatever tool calls come back from it are dropped.
func TestDenialStopsTheLoop(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	dir := t.TempDir()
	first, second := filepath.Join(dir, "a.txt"), filepath.Join(dir, "b.txt")
	var requests []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		data, _ := io.ReadAll(r.Body)
		json.Unmarshal(data, &body)
		requests = append(requests, body)
		if len(requests) == 1 {
			sseSend(w, toolCallChunk(0, "c1", "write_file", map[string]string{"path": first, "content": "x"}))
			sseSend(w, toolCallChunk(1, "c2", "write_file", map[string]string{"path": second, "content": "y"}))
		} else {
			sseSend(w, map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": "What did you mean?"}}}})
			sseSend(w, toolCallChunk(0, "c3", "write_file", map[string]string{"path": second, "content": "z"}))
		}
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", srv.URL)
	t.Setenv("OPENAI_API_KEY", "test")
	asked := 0
	a := newChatAgent(pOpenAI, "gpt-test", newToolRunner(false, func(string) (string, bool) { asked++; return "n", false }))
	a.send(context.Background(), "write two files")

	for _, f := range []string{first, second} {
		if _, err := os.Stat(f); err == nil {
			t.Fatalf("%s was written", f)
		}
	}
	if asked != 1 {
		t.Fatalf("asked %d times, want 1 (second call must not even prompt)", asked)
	}
	if len(requests) != 2 {
		t.Fatalf("want 2 requests, got %d", len(requests))
	}
	if _, has := requests[0]["tool_choice"]; has {
		t.Fatal("first request must not set tool_choice")
	}
	if requests[1]["tool_choice"] != "none" {
		t.Fatalf("tool_choice = %v, want none", requests[1]["tool_choice"])
	}
	var tools []string
	for _, m := range a.messages {
		switch m["role"] {
		case "tool":
			tools = append(tools, m["content"].(string))
		}
	}
	want := []string{deniedMessage, deniedSkipMessage}
	if strings.Join(tools, "|") != strings.Join(want, "|") {
		t.Fatalf("tool messages %q, want %q", tools, want)
	}
	if deniedMessage != "User denied this command. Do not try again. Stop and ask the user what they meant." || deniedSkipMessage != "Not run: the user denied an earlier call." {
		t.Fatal("denial strings changed")
	}
	last := a.messages[len(a.messages)-1]
	if last["role"] != "assistant" || last["content"] != "What did you mean?" || last["tool_calls"] != nil {
		t.Fatalf("final message %v: tool calls from the forced answer must not be stored", last)
	}
}

func TestPriceLookupAndCost(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	if p, ok := lookupPrice("openai", "gpt-4o"); !ok || p.In != 2.50 || p.Out != 10.00 || p.CacheRead != 1.25 {
		t.Fatalf("exact: %+v %v", p, ok)
	}
	// Another provider serving the same model, and a vendor-prefixed id.
	if p, ok := lookupPrice("mygateway", "gpt-4o-mini"); !ok || p.In != 0.15 {
		t.Fatalf("by model part: %+v %v", p, ok)
	}
	if p, ok := lookupPrice("openrouter", "openai/gpt-4o"); !ok || p.In != 2.50 {
		t.Fatalf("vendor prefix: %+v %v", p, ok)
	}
	if _, ok := lookupPrice("openai", "mystery-1"); ok {
		t.Fatal("unknown model must be unpriced")
	}
	// 800 fresh + 200 cached input, 100 out: (800*2.5 + 200*1.25 + 100*10) / 1e6
	got := costUSD(Price{2.50, 10.00, 1.25, 0}, TurnUsage{In: 1000, Out: 100, CacheRead: 200})
	if want := (800*2.5 + 200*1.25 + 100*10.0) / 1e6; got < want-1e-12 || got > want+1e-12 {
		t.Fatalf("cost = %v, want %v", got, want)
	}
	// No cache price: cached tokens cost the input price; cache writes likewise.
	got = costUSD(Price{In: 1, Out: 2}, TurnUsage{In: 100, Out: 10, CacheRead: 40, CacheWrite: 5})
	if want := (60*1.0 + 40*1.0 + 5*1.0 + 10*2.0) / 1e6; got < want-1e-12 || got > want+1e-12 {
		t.Fatalf("fallback cost = %v, want %v", got, want)
	}
	// pricing.json overrides the seed and adds models; entries without in/out are ignored.
	os.WriteFile(pricingPath(), []byte(`{"openai:gpt-4o":{"in":1,"out":2},"x:mine":{"in":3,"out":4,"cacheRead":0.5,"cacheWrite":6},"x:broken":{"in":3}}`), 0o600)
	if p, _ := lookupPrice("openai", "gpt-4o"); p.In != 1 || p.Out != 2 {
		t.Fatalf("override: %+v", p)
	}
	if p, ok := lookupPrice("x", "mine"); !ok || p.CacheWrite != 6 {
		t.Fatalf("user entry: %+v %v", p, ok)
	}
	if _, ok := lookupPrice("x", "broken"); ok {
		t.Fatal("entry without out must be ignored")
	}
	if cost, priced := turnCost(pOpenAI, "mystery-1", TurnUsage{In: 5}); priced || cost != 0 {
		t.Fatalf("unpriced turn: %v %v", cost, priced)
	}
}

func TestFormatTokens(t *testing.T) {
	cases := map[int]string{0: "0", 842: "842", 999: "999", 1000: "1k", 12400: "12.4k", 12449: "12.4k", 999999: "1M", 1_200_000: "1.2M", 1_000_000: "1M"}
	for n, want := range cases {
		if got := formatTokens(n); got != want {
			t.Errorf("formatTokens(%d) = %q, want %q", n, got, want)
		}
	}
}

func TestStatsRecordAndLines(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	now := time.Date(2026, 11, 30, 12, 0, 0, 0, time.Local)
	recordStats(now, TurnUsage{In: 1000, Out: 200, CacheRead: 300}, 0.0142, true)
	recordStats(now, TurnUsage{In: 500, Out: 50}, 0, false)
	recordStats(now.AddDate(0, 0, -3), TurnUsage{In: 2000, Out: 100}, 0.5, true)
	recordStats(now.AddDate(0, 0, -30), TurnUsage{In: 10, Out: 10}, 1, true)
	lines := statsLines(now)
	want := []string{
		"  today      1.5k in · 250 out · 300 cached · $0.0142 (+1 unpriced)",
		"  7 days     3.5k in · 350 out · 300 cached · $0.5142 (+1 unpriced)",
		"  all time   3.5k in · 360 out · 300 cached · $1.5142 (+1 unpriced)",
	}
	if strings.Join(lines, "\n") != strings.Join(want, "\n") {
		t.Fatalf("got\n%s\nwant\n%s", strings.Join(lines, "\n"), strings.Join(want, "\n"))
	}
	st, err := os.Stat(statsPath())
	if err != nil {
		t.Fatalf("stats.json: %v", err)
	}
	// Windows has no POSIX permission bits (Go reports 0666 for any writable file); the file's
	// privacy there comes from the per-user %APPDATA% ACL instead.
	if runtime.GOOS != "windows" && st.Mode().Perm() != 0o600 {
		t.Fatalf("stats.json mode %v, want 0600", st.Mode().Perm())
	}
}

func TestMemorySecretFilterAndCap(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	redacted, ok := appendMemory("uses key sk-abcdefghijklmnopqrstuvwxyz0123 and\nBearer abc.def-ghi here")
	if !ok || !redacted {
		t.Fatalf("redacted=%v ok=%v", redacted, ok)
	}
	if got := loadMemory(); got != "- uses key [redacted] and Bearer [redacted] here" {
		t.Fatalf("memory = %q", got)
	}
	if r, _ := appendMemory("plain fact"); r {
		t.Fatal("nothing to redact")
	}
	if _, ok := appendMemory("   "); ok {
		t.Fatal("blank fact saved")
	}
	// Over the cap: oldest facts go first, whole lines only.
	os.Remove(memoryPath())
	for i := 0; i < 200; i++ {
		appendMemory(fmt.Sprintf("fact number %03d padded to a realistic length for a note", i))
	}
	text := loadMemory()
	data, _ := os.ReadFile(memoryPath())
	if len(data) > memoryMaxBytes {
		t.Fatalf("memory is %d bytes", len(data))
	}
	lines := strings.Split(text, "\n")
	if lines[len(lines)-1] != "- fact number 199 padded to a realistic length for a note" || !strings.HasPrefix(lines[0], "- fact number ") {
		t.Fatalf("newest must stay, lines whole: first %q last %q", lines[0], lines[len(lines)-1])
	}
	if strings.Contains(text, "fact number 000 ") {
		t.Fatal("oldest fact should have been dropped")
	}
}

func TestMemoryKeepsLastFiveSessions(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	appendMemory("likes tabs")
	for i := 1; i <= 7; i++ {
		appendSessionSummary(fmt.Sprintf("2026-11-%02d", i), fmt.Sprintf("worked on thing %d with Bearer secrettoken", i))
	}
	appendMemory("late fact")
	text := loadMemory()
	if n := strings.Count(text, "## Session "); n != 5 {
		t.Fatalf("%d sessions kept:\n%s", n, text)
	}
	if strings.Contains(text, "2026-11-02") || !strings.Contains(text, "## Session 2026-11-03") || !strings.Contains(text, "## Session 2026-11-07") {
		t.Fatalf("wrong sessions kept:\n%s", text)
	}
	if strings.Contains(text, "secrettoken") {
		t.Fatal("session summary not filtered")
	}
	if !strings.HasPrefix(text, "- likes tabs\n- late fact\n\n## Session 2026-11-03") {
		t.Fatalf("facts must stay above the sessions:\n%s", text)
	}
}

func TestMemoryFactFromMessage(t *testing.T) {
	cases := map[string]string{"remember I use zsh": "I use zsh", "Remember: tabs": "tabs", "REMEMBER THAT x is y": "x is y", "remember:no space": "no space"}
	for in, want := range cases {
		if got, ok := memoryFactFromMessage(in); !ok || got != want {
			t.Errorf("%q → %q %v", in, got, ok)
		}
	}
	for _, in := range []string{"remembering things", "please remember this", "remember"} {
		if _, ok := memoryFactFromMessage(in); ok {
			t.Errorf("%q must not match", in)
		}
	}
}

func TestRememberToolNeedsNoApproval(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	tr := newToolRunner(false, func(string) (string, bool) { t.Fatal("remember must not ask"); return "", false })
	if res := tr.run(context.Background(), "remember", `{"fact":"prefers go"}`); res != "remembered" {
		t.Fatalf("got %q", res)
	}
	if loadMemory() != "- prefers go" {
		t.Fatalf("memory = %q", loadMemory())
	}
	if res := tr.run(context.Background(), "remember", `{}`); !strings.HasPrefix(res, "error:") {
		t.Fatalf("missing fact: %q", res)
	}
}

func TestPromptConfig(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	if cfg := loadPromptConfig(); cfg.Minimal || strings.Join(cfg.Segments, ",") != "provider,model,git,cwd,tokens,cost,credit,latency" {
		t.Fatalf("defaults: %+v", cfg)
	}
	os.WriteFile(promptConfigPath(), []byte(`{"segments":["model","bogus","cwd"],"minimal":true}`), 0o600)
	if cfg := loadPromptConfig(); !cfg.Minimal || strings.Join(cfg.Segments, ",") != "model,cwd" {
		t.Fatalf("parsed: %+v", cfg)
	}
	os.WriteFile(promptConfigPath(), []byte(`{"minimal":true}`), 0o600)
	if cfg := loadPromptConfig(); !cfg.Minimal || strings.Join(cfg.Segments, ",") != strings.Join(defaultPromptSegments, ",") {
		t.Fatalf("missing segments field must default: %+v", cfg)
	}
	os.WriteFile(promptConfigPath(), []byte(`{not json`), 0o600)
	if cfg := loadPromptConfig(); cfg.Minimal || strings.Join(cfg.Segments, ",") != strings.Join(defaultPromptSegments, ",") {
		t.Fatalf("malformed: %+v", cfg)
	}
}

func TestPromptSegmentsAndRendering(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	r := &Repl{provider: pOpenAI, model: "gpt-4o", promptCfg: PromptConfig{Segments: defaultPromptSegments}, costKnown: true,
		git: gitInfo{branch: "main", dirty: true}, inGit: true, yolo: true}
	r.chat = newChatAgent(pOpenAI, "gpt-4o", newToolRunner(false, nil))
	text := func(segs []segment) string {
		var parts []string
		for _, s := range segs {
			parts = append(parts, s.text)
		}
		return strings.Join(parts, "|")
	}
	// Before the first reply: no tokens, cost or latency.
	if got := text(r.promptSegments()); !strings.HasPrefix(got, "✻ openai|gpt-4o|main*|") || !strings.HasSuffix(got, "|yolo") || strings.Contains(got, "tk") || strings.Contains(got, "$") {
		t.Fatalf("before reply: %s", got)
	}
	r.chat.ContextTokens = 12400
	r.replied, r.lastLatency, r.sessionCostUSD = true, 1234*time.Millisecond, 0.01424
	segs := r.promptSegments()
	got := text(segs)
	if !strings.Contains(got, "|12.4k tk|$0.0142|1.2s|yolo") {
		t.Fatalf("after reply: %s", got)
	}
	for _, s := range segs {
		if s.text == "12.4k tk" && s.bg != 240 {
			t.Fatalf("unknown window must use bg 240, got %d", s.bg)
		}
		if s.text == "main*" && s.bg != 214 {
			t.Fatalf("dirty git bg %d", s.bg)
		}
	}
	r.costKnown = false
	if got := text(r.promptSegments()); !strings.Contains(got, "|$?|") {
		t.Fatalf("unpriced: %s", got)
	}
	r.minimal = true
	if got := text(r.promptSegments()); got != "gpt-4o" {
		t.Fatalf("minimal: %q", got)
	}
	// Rendering (stdout is not a terminal under go test, so no escape codes).
	if got := renderReplPrompt([]segment{{173, 16, "a"}, {238, 252, "b"}}, false); got != " a \ue0b0 b \ue0b0 ❯ " {
		t.Fatalf("powerline: %q", got)
	}
	if got := renderReplPrompt([]segment{{173, 16, "a"}, {238, 252, "b"}}, true); got != " a  b  > " {
		t.Fatalf("ascii: %q", got)
	}
}

func TestCwdLabel(t *testing.T) {
	home, _ := os.UserHomeDir()
	sep := string(filepath.Separator)
	cases := map[string]string{
		home:                                     "~",
		home + sep + "claudeline":                "~/claudeline",
		home + sep + "a" + sep + "b" + sep + "c": "b/c",
		sep + "usr" + sep + "local" + sep + "bin": "local/bin",
	}
	for in, want := range cases {
		if got := cwdLabel(in); got != want {
			t.Errorf("cwdLabel(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestSystemPromptSections(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	proj := t.TempDir()
	wd, _ := os.Getwd()
	os.Chdir(proj)
	defer os.Chdir(wd)
	os.WriteFile(filepath.Join(proj, "AGENTS.md"), []byte("agents text"), 0o644)
	os.WriteFile(userSystemPromptPath(), []byte("user text"), 0o600)
	appendMemory("memory text")

	got := systemPrompt(pOpenAI, "o3-mini")
	marks := []string{"You are a coding agent in the user's terminal on ", "If the user's input is ambiguous, gibberish, or unclear, ask ONE clarifying question.",
		"If a tool call is denied by the user, halt the turn immediately and ask for guidance.",
		"When a choice is obvious, pick the obvious option and say which.\nYour reasoning streams to the user first, dimmed; keep it brief and put the answer after it.",
		"# Memory (keep across sessions)\n\n- memory text", "# Project instructions (AGENTS.md / CLAUDE.md)\n\n# AGENTS.md\n\nagents text", "user text"}
	prev := -1
	for _, m := range marks {
		i := strings.Index(got, m)
		if i < 0 || i <= prev {
			t.Fatalf("%q missing or out of order in:\n%s", m, got)
		}
		prev = i
	}
	if !strings.Contains(got, "Working directory: "+cwd()+"\nDo what the user asks") {
		t.Fatalf("base layout:\n%s", got)
	}
	// Registers by provider/model.
	if g := systemPrompt(pGemini, "gemini-2.5-pro"); strings.Contains(g, "obvious") || strings.Contains(g, "reasoning streams") {
		t.Fatal("gemini gets no register line")
	}
	if g := systemPrompt(pOpenAI, "gpt-4o"); !strings.Contains(g, "obvious") || strings.Contains(g, "reasoning streams") {
		t.Fatal("gpt-4o: openai line only (\"4o\" is not o4)")
	}
	if !isReasoningModel("deepseek-r1") || !isReasoningModel("kimi-k2-thinking") || !isReasoningModel("GLM-5.3") || isReasoningModel("gpt-4o") {
		t.Fatal("reasoning model detection")
	}
	// Claude variant: no base, terse line, no CLAUDE.md (Claude Code loads it).
	claude := claudeAppendPrompt()
	if strings.Contains(claude, "You are a coding agent") || !strings.Contains(claude, "Be a terse pair programmer.") || !strings.Contains(claude, "ask ONE clarifying question") {
		t.Fatalf("claude variant:\n%s", claude)
	}
	os.WriteFile(filepath.Join(proj, "CLAUDE.md"), []byte("claude md"), 0o644)
	if strings.Contains(claudeAppendPrompt(), "claude md") || !strings.Contains(systemPrompt(pOpenAI, "gpt-4o"), "claude md") {
		t.Fatal("CLAUDE.md goes to API providers only")
	}
}

// The system message is rebuilt each turn, so a memory change reaches the model without losing history.
func TestChatAgentRefreshesSystemMessage(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sseSend(w, map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": "ok"}}},
			"usage": map[string]any{"prompt_tokens": 1000, "completion_tokens": 50, "prompt_tokens_details": map[string]any{"cached_tokens": 400}}})
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", srv.URL)
	t.Setenv("OPENAI_API_KEY", "test")
	a := newChatAgent(pOpenAI, "gpt-test", newToolRunner(true, nil))
	a.send(context.Background(), "one")
	appendMemory("new fact")
	a.send(context.Background(), "two")
	if sys := a.messages[0]["content"].(string); !strings.Contains(sys, "- new fact") {
		t.Fatalf("system message not refreshed: %s", sys)
	}
	if len(a.messages) != 5 {
		t.Fatalf("history lost: %d messages", len(a.messages))
	}
	if a.Turn != (TurnUsage{In: 1000, Out: 50, CacheRead: 400}) || !a.Replied {
		t.Fatalf("turn usage %+v replied %v", a.Turn, a.Replied)
	}
}

// Claude Code's result event carries the turn's tokens and its own cost.
func TestClaudeResultUsage(t *testing.T) {
	s := &ClaudeSession{Model: "sonnet"}
	mid := false
	s.handleEvent([]byte(`{"type":"result","result":"done","total_cost_usd":0.0421,"usage":{"input_tokens":12,"output_tokens":34,"cache_read_input_tokens":560,"cache_creation_input_tokens":78}}`), &mid)
	if s.Turn != (TurnUsage{In: 12, Out: 34, CacheRead: 560, CacheWrite: 78}) || !s.TurnCostOK || s.TurnCost != 0.0421 || !s.Replied {
		t.Fatalf("%+v cost %v ok %v", s.Turn, s.TurnCost, s.TurnCostOK)
	}
}

// A custom endpoint that answers /chat/completions gets api "chat" saved once.
func TestCustomProviderRemembersChatAPI(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sseSend(w, map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": "hi"}}}})
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()
	t.Setenv("CLAUDELINE_MYAPI_BASE_URL", srv.URL)
	saveCustomProviders([]CustomProviderConfig{{ID: "myapi", Title: "My API", BaseURL: "https://example.invalid/v1", Models: []string{"m"}}})
	secretSave("myapi", "k")
	p, _ := findProvider("myapi")
	a := newChatAgent(p, "m", newToolRunner(true, nil))
	a.send(context.Background(), "hello")
	if got := loadCustomProviders()[0].API; got != "chat" {
		t.Fatalf("api = %q, want chat", got)
	}
}

// MARK: toggles, subagents, parallel calls

// replyServer answers the main (streamed) requests with script(n) and the subagent's (gpt-4o-mini,
// not streamed) with sub; it records every request body.
type replyServer struct {
	mu       sync.Mutex
	requests []map[string]any
	running  int
	overlap  int
}

func (s *replyServer) bodies() []map[string]any {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]map[string]any(nil), s.requests...)
}

func newReplyServer(t *testing.T, main func(n int, w http.ResponseWriter), sub func(w http.ResponseWriter)) (*replyServer, *httptest.Server) {
	rs := &replyServer{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		data, _ := io.ReadAll(r.Body)
		json.Unmarshal(data, &body)
		rs.mu.Lock()
		rs.requests = append(rs.requests, body)
		n := len(rs.requests)
		isSub := body["model"] == "gpt-4o-mini"
		if isSub {
			rs.running++
			rs.overlap = max(rs.overlap, rs.running)
		}
		rs.mu.Unlock()
		if isSub {
			time.Sleep(150 * time.Millisecond)
			sub(w)
			rs.mu.Lock()
			rs.running--
			rs.mu.Unlock()
			return
		}
		main(n, w)
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	t.Cleanup(srv.Close)
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", srv.URL)
	t.Setenv("OPENAI_API_KEY", "test")
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	return rs, srv
}

func textChunk(s string) map[string]any {
	return map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": s}}}}
}

func toolMessages(a *ChatAgent) []map[string]any {
	var out []map[string]any
	for _, m := range a.messages {
		if m["role"] == "tool" {
			out = append(out, m)
		}
	}
	return out
}

func TestParallelReadsKeepCallOrder(t *testing.T) {
	dir := t.TempDir()
	one, two := filepath.Join(dir, "one.txt"), filepath.Join(dir, "two.txt")
	os.WriteFile(one, []byte("first file"), 0o600)
	os.WriteFile(two, []byte("second file"), 0o600)
	rs, _ := newReplyServer(t, func(n int, w http.ResponseWriter) {
		if n == 1 {
			sseSend(w, toolCallChunk(0, "c1", "read_file", map[string]string{"path": one}))
			sseSend(w, toolCallChunk(1, "c2", "read_file", map[string]string{"path": two}))
		} else {
			sseSend(w, textChunk("ok"))
		}
	}, nil)
	// Not yolo: read_file needs no approval, so the batch still runs together.
	a := newChatAgent(pOpenAI, "gpt-test", newToolRunner(false, func(string) (string, bool) { t.Fatal("asked"); return "", false }))
	a.send(context.Background(), "read both")
	tools := toolMessages(a)
	if len(tools) != 2 || tools[0]["tool_call_id"] != "c1" || tools[1]["tool_call_id"] != "c2" ||
		!strings.Contains(tools[0]["content"].(string), "first file") || !strings.Contains(tools[1]["content"].(string), "second file") {
		t.Fatalf("tool messages out of order: %v", tools)
	}
	if len(rs.bodies()) != 2 {
		t.Fatalf("want 2 requests, got %d", len(rs.bodies()))
	}
}

func TestParallelSubagentsOverlapAndApprovalBatchStaysSequential(t *testing.T) {
	rs, _ := newReplyServer(t, func(n int, w http.ResponseWriter) {
		if n == 1 {
			sseSend(w, toolCallChunk(0, "c1", subagentToolName, map[string]string{"role": "a", "task": "one"}))
			sseSend(w, toolCallChunk(1, "c2", subagentToolName, map[string]string{"role": "b", "task": "two"}))
		} else {
			sseSend(w, textChunk("ok"))
		}
	}, func(w http.ResponseWriter) {
		json.NewEncoder(w).Encode(map[string]any{"choices": []any{map[string]any{"message": map[string]any{"content": "answer"}}}})
	})
	a := newChatAgent(pOpenAI, "gpt-test", newToolRunner(false, nil))
	a.send(context.Background(), "go")
	if rs.overlap < 2 {
		t.Fatalf("subagent calls did not overlap (max %d at once)", rs.overlap)
	}
	if tools := toolMessages(a); len(tools) != 2 || tools[0]["tool_call_id"] != "c1" || tools[1]["tool_call_id"] != "c2" {
		t.Fatalf("order: %v", tools)
	}
	// A batch with a call that needs approval is not parallel unless yolo is on.
	writing := []toolCall{{Name: "read_file"}, {Name: "write_file"}}
	if a.canRunParallel(writing) {
		t.Fatal("write_file without yolo must run the batch sequentially")
	}
	a.tools.AutoApprove = true
	if !a.canRunParallel(writing) {
		t.Fatal("yolo batches run in parallel")
	}
}

func TestLimitToolOutput(t *testing.T) {
	if s := strings.Repeat("a", 2048); limitToolOutput(s) != s {
		t.Fatal("2048 bytes must pass untouched")
	}
	got := limitToolOutput(strings.Repeat("a", 3000))
	if got != strings.Repeat("a", 2048)+"\n…[truncated 952 bytes]" {
		t.Fatalf("ascii cut: %q", got[len(got)-40:])
	}
	// "a" + 1500 × "é": byte 2048 is the second byte of an é, so the cut backs up to 2047.
	s := "a" + strings.Repeat("é", 1500)
	got = limitToolOutput(s)
	head, tail, _ := strings.Cut(got, "\n…")
	if !utf8.ValidString(got) || len(head) != 2047 || tail != fmt.Sprintf("[truncated %d bytes]", len(s)-2047) {
		t.Fatalf("utf-8 cut: head %d bytes, tail %q", len(head), tail)
	}
}

func TestLimitToolsAppliesToWhatTheModelGets(t *testing.T) {
	file := filepath.Join(t.TempDir(), "big.txt")
	os.WriteFile(file, []byte(strings.Repeat("x", 5000)), 0o600)
	rs, _ := newReplyServer(t, func(n int, w http.ResponseWriter) {
		if n == 1 {
			sseSend(w, toolCallChunk(0, "c1", "read_file", map[string]string{"path": file}))
		} else {
			sseSend(w, textChunk("ok"))
		}
	}, nil)
	tr := newToolRunner(true, nil)
	tr.Opts.LimitTools = true
	a := newChatAgent(pOpenAI, "gpt-test", tr)
	a.send(context.Background(), "read it")
	msgs := rs.bodies()[1]["messages"].([]any)
	content := msgs[len(msgs)-1].(map[string]any)["content"].(string)
	if !strings.Contains(content, "…[truncated ") || len(content) > 2048+40 {
		t.Fatalf("tool result not capped: %d bytes", len(content))
	}
}

func TestThrottleRetriesOnce(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			w.Header().Set("Retry-After", "0")
			w.WriteHeader(429)
			fmt.Fprint(w, `{"error":{"message":"slow down"}}`)
			return
		}
		sseSend(w, textChunk("hello"))
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()
	t.Setenv("CLAUDELINE_OPENAI_BASE_URL", srv.URL)
	t.Setenv("OPENAI_API_KEY", "test")
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	tr := newToolRunner(true, nil)
	tr.Opts.Throttle = true
	a := newChatAgent(pOpenAI, "gpt-test", tr)
	a.send(context.Background(), "hi")
	if calls.Load() != 2 || !a.Replied {
		t.Fatalf("throttle on: %d requests, replied %v", calls.Load(), a.Replied)
	}
	// Off: the 429 is an error and nothing is retried.
	calls.Store(0)
	a = newChatAgent(pOpenAI, "gpt-test", newToolRunner(true, nil))
	a.send(context.Background(), "hi")
	if calls.Load() != 1 || a.Replied {
		t.Fatalf("throttle off: %d requests, replied %v", calls.Load(), a.Replied)
	}
	// Retry-After is capped at 30s; without it the wait doubles from 1s.
	if throttleDelay("120", 0) != 30 || throttleDelay("", 0) != 1 || throttleDelay("", 3) != 8 || throttleDelay("Wed, 21 Oct 2026 07:28:00 GMT", 2) != 4 {
		t.Fatal("throttleDelay")
	}
}

func TestThrottleWaitStopsOnCancel(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Retry-After", "30")
		w.WriteHeader(503)
	}))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	p := Provider{ID: "x", Title: "X", BaseURL: srv.URL}
	began := time.Now()
	resp, err := doProviderRequest(ctx, p, "chat/completions", "k", map[string]any{}, true, func(string) {})
	if resp != nil || err == nil || time.Since(began) > 5*time.Second {
		t.Fatalf("cancel must abort the wait: resp %v err %v after %v", resp, err, time.Since(began))
	}
}

func TestSubagentToolRequest(t *testing.T) {
	rs, _ := newReplyServer(t, func(n int, w http.ResponseWriter) {
		if n == 1 {
			sseSend(w, toolCallChunk(0, "c1", subagentToolName, map[string]string{"role": "reviewer", "task": "check this"}))
		} else {
			sseSend(w, textChunk("done"))
		}
	}, func(w http.ResponseWriter) {
		json.NewEncoder(w).Encode(map[string]any{
			"choices": []any{map[string]any{"message": map[string]any{"content": "looks fine"}}},
			"usage":   map[string]any{"prompt_tokens": 100, "completion_tokens": 20},
		})
	})
	a := newChatAgent(pOpenAI, "gpt-4o", newToolRunner(false, nil))
	a.send(context.Background(), "review")
	var sub map[string]any
	for _, b := range rs.bodies() {
		if b["model"] == "gpt-4o-mini" {
			sub = b
		}
	}
	if sub == nil {
		t.Fatal("no subagent request on gpt-4o-mini")
	}
	want := `[{"content":"You are a reviewer subagent. Do the task and reply with the result only.","role":"system"},{"content":"check this","role":"user"}]`
	if got, _ := json.Marshal(sub["messages"]); string(got) != want {
		t.Fatalf("subagent messages %s", got)
	}
	if _, has := sub["tools"]; has || sub["stream"] != nil {
		t.Fatalf("subagent gets no tools and no streaming: %v", sub)
	}
	if tools := toolMessages(a); len(tools) != 1 || tools[0]["content"] != "looks fine" {
		t.Fatalf("tool result: %v", tools)
	}
	if len(a.Subs.list) != 1 || a.Subs.list[0].Model != "gpt-4o-mini" || a.Subs.list[0].Usage.In != 100 || !a.Subs.list[0].Priced {
		t.Fatalf("subagent usage: %+v", a.Subs.list)
	}
	for p, want := range map[string]string{"openai": "gpt-4o-mini", "gemini": "gemini-2.5-flash", "openrouter": "openai/gpt-4o-mini", "claude": "haiku", "mine": "cur"} {
		if got := subagentModel(Provider{ID: p}, "cur"); got != want {
			t.Fatalf("subagentModel(%s) = %s", p, got)
		}
	}
}

func TestFastAddsReasoningEffort(t *testing.T) {
	run := func(fast bool) map[string]any {
		rs, _ := newReplyServer(t, func(n int, w http.ResponseWriter) { sseSend(w, textChunk("ok")) }, nil)
		tr := newToolRunner(true, nil)
		tr.Opts.Fast = fast
		newChatAgent(pOpenAI, "gpt-4o", tr).send(context.Background(), "hi")
		return rs.bodies()[0]
	}
	if got := run(true); got["reasoning_effort"] != "high" {
		t.Fatalf("fast on: %v", got)
	}
	if got := run(false); got["reasoning_effort"] != nil {
		t.Fatalf("fast off must not add the field: %v", got)
	}
	body := map[string]any{}
	applyFast(body, Provider{ID: "mine"}, "DeepSeek-V3", false)
	if b, _ := json.Marshal(body); string(b) != `{"thinking":{"type":"enabled"}}` {
		t.Fatalf("deepseek: %s", b)
	}
	body = map[string]any{}
	applyFast(body, pOpenAI, "gpt-5", true)
	if b, _ := json.Marshal(body); string(b) != `{"reasoning":{"effort":"high"}}` {
		t.Fatalf("responses: %s", b)
	}
	body = map[string]any{}
	applyFast(body, pOpenRouter, "x/y", false)
	applyFast(body, Provider{ID: "mine"}, "llama", false)
	if b, _ := json.Marshal(body); string(b) != `{"reasoning_effort":"high"}` {
		t.Fatalf("openrouter: %s", b)
	}
	body = map[string]any{}
	applyFast(body, Provider{ID: "mine"}, "llama", false)
	if len(body) != 0 {
		t.Fatalf("other providers get nothing: %v", body)
	}
}

func TestTokenColorThresholds(t *testing.T) {
	cases := []struct{ used, window, bg int }{
		{49, 100, 28}, {50, 100, 178}, {85, 100, 178}, {86, 100, 160}, {10, 0, 240},
	}
	for _, c := range cases {
		if bg, _ := tokenColors(c.used, c.window); bg != c.bg {
			t.Fatalf("%d/%d → bg %d, want %d", c.used, c.window, bg, c.bg)
		}
	}
}

// The real block message from a gateway that switched off chat completions: the custom provider
// must fall back to /responses and remember it, so the next session skips the failing probe.
func TestCustomProviderSwitchesToResponsesOnChineseBlockMessage(t *testing.T) {
	t.Setenv("CLAUDELINE_CONFIG_DIR", t.TempDir())
	var paths []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.URL.Path)
		if strings.HasSuffix(r.URL.Path, "/chat/completions") {
			w.WriteHeader(400)
			fmt.Fprint(w, `{"error":{"message":"本站已停用 /v1/chat/completions，请改用 /v1/responses","type":"invalid_request_error"}}`)
			return
		}
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}\n\n")
	}))
	defer srv.Close()
	if err := saveCustomProviders([]CustomProviderConfig{{ID: "gw", Title: "gw", BaseURL: srv.URL + "/v1", Models: []string{"m"}}}); err != nil {
		t.Fatal(err)
	}
	t.Setenv("CLAUDELINE_GW_BASE_URL", srv.URL+"/v1")
	if err := secretSave("gw", "test"); err != nil {
		t.Skipf("no secret store here: %v", err)
	}
	defer secretDelete("gw")
	p, _ := findProvider("gw")
	a := newChatAgent(p, "m", newToolRunner(true, nil))
	a.send(context.Background(), "hi")
	if len(paths) != 2 || !strings.HasSuffix(paths[1], "/responses") {
		t.Fatalf("requests: %v", paths)
	}
	if got := loadCustomProviders()[0].API; got != "responses" {
		t.Fatalf("api saved as %q, want responses", got)
	}
}

// Oh My Posh–style header line with the input on the line below (stdout isn't a terminal under go test,
// so c() adds no escape codes).
func TestPromptHeaderAndInputMarker(t *testing.T) {
	segs := []segment{{173, 16, "a"}, {238, 252, "b"}}
	if got := renderPromptHeader(segs, false); got != "╭─\ue0b6 a \ue0b0 b \ue0b0" {
		t.Fatalf("header %q", got)
	}
	if got := renderPromptHeader(segs, true); got != "+- a  b " {
		t.Fatalf("ascii header %q", got)
	}
	if got := promptInputMarker(false); got != "╰─❯ " {
		t.Fatalf("marker %q", got)
	}
}

func TestCreditSegment(t *testing.T) {
	if s := creditSegment(12.345, ""); s.bg != 22 || s.fg != 255 || s.text != "$12.35 left" {
		t.Fatalf("%+v", s)
	}
	if s := creditSegment(0.4, ""); s.bg != 160 {
		t.Fatalf("low credit bg %d", s.bg)
	}
	if s := creditSegment(100_000_000, ""); s.text != "∞ left" {
		t.Fatalf("unlimited %q", s.text)
	}
}

// new-api style billing endpoints: quota minus usage (in cents).
func TestFetchRemainingCredit(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/dashboard/billing/subscription":
			fmt.Fprint(w, `{"hard_limit_usd": 20}`)
		case "/v1/dashboard/billing/usage":
			fmt.Fprint(w, `{"total_usage": 750}`)
		default:
			w.WriteHeader(404)
		}
	}))
	defer srv.Close()
	if left, ok := fetchRemainingCredit(context.Background(), srv.URL+"/v1", "k"); !ok || left != 12.5 {
		t.Fatalf("left=%v ok=%v", left, ok)
	}
	if _, ok := fetchRemainingCredit(context.Background(), srv.URL+"/nope", "k"); ok {
		t.Fatal("missing billing endpoint must hide the block")
	}
}
