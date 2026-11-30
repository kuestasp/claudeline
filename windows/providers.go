package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

// Providers:
//   claude: Claude Code headless with the user's own claude.ai login (no API key)
//   openai / gemini / openrouter: OpenAI-compatible APIs with the user's key
//   custom: any OpenAI-compatible endpoint added on this machine (providers.json + secret store)

type Provider struct {
	ID           string
	Title        string
	BaseURL      string
	KeyURL       string
	DefaultModel string
	Pinned       []string
	Custom       bool
	// API is "responses" when the endpoint only speaks the Responses API, else chat completions.
	API string
}

var (
	pClaude     = Provider{ID: "claude", Title: "Claude (subscription via Claude Code)", DefaultModel: "sonnet"}
	pOpenAI     = Provider{ID: "openai", Title: "OpenAI", BaseURL: "https://api.openai.com/v1", KeyURL: "https://platform.openai.com/api-keys", DefaultModel: "gpt-4o"}
	pGemini     = Provider{ID: "gemini", Title: "Google Gemini", BaseURL: "https://generativelanguage.googleapis.com/v1beta/openai", KeyURL: "https://aistudio.google.com/apikey", DefaultModel: "gemini-2.5-flash"}
	pOpenRouter = Provider{ID: "openrouter", Title: "OpenRouter", BaseURL: "https://openrouter.ai/api/v1", KeyURL: "https://openrouter.ai/keys", DefaultModel: "openrouter/auto"}
	builtins    = []Provider{pClaude, pOpenAI, pGemini, pOpenRouter}
)

func allProviders() []Provider {
	list := append([]Provider{}, builtins...)
	for _, c := range loadCustomProviders() {
		list = append(list, c.provider())
	}
	return list
}

func findProvider(id string) (Provider, bool) {
	id = strings.ToLower(strings.TrimSpace(id))
	switch id {
	case "google":
		id = "gemini"
	case "anthropic":
		id = "claude"
	}
	for _, p := range allProviders() {
		if p.ID == id {
			return p, true
		}
	}
	return Provider{}, false
}

// apiBase honours CLAUDELINE_<ID>_BASE_URL (proxies, local servers, tests).
func (p Provider) apiBase() string {
	env := "CLAUDELINE_" + strings.ToUpper(strings.ReplaceAll(p.ID, "-", "_")) + "_BASE_URL"
	if v := os.Getenv(env); v != "" {
		return strings.TrimRight(v, "/")
	}
	return p.BaseURL
}

func apiKey(p Provider) (string, bool) {
	envs := map[string]string{"openai": "OPENAI_API_KEY", "gemini": "GEMINI_API_KEY", "openrouter": "OPENROUTER_API_KEY"}
	if e, ok := envs[p.ID]; ok {
		if v := os.Getenv(e); v != "" {
			return v, true
		}
	}
	return secretLoad(p.ID)
}

func isConnected(p Provider) bool {
	if p.ID == "claude" {
		return claudeLoggedIn(false)
	}
	_, ok := apiKey(p)
	return ok
}

// MARK: custom providers

type CustomProviderConfig struct {
	ID      string   `json:"id"`
	Title   string   `json:"title"`
	BaseURL string   `json:"baseURL"`
	Models  []string `json:"models"`
	// Last model list read from the endpoint's /models, still offered when it can't be reached.
	Detected []string `json:"detected,omitempty"`
	// API is "responses" when the endpoint only speaks the Responses API; empty means chat completions.
	API string `json:"api,omitempty"`
}

func (c CustomProviderConfig) provider() Provider {
	pinned := append([]string{}, c.Models...)
	for _, m := range c.Detected {
		if !contains(pinned, m) {
			pinned = append(pinned, m)
		}
	}
	def := ""
	if len(pinned) > 0 {
		def = pinned[0]
	}
	return Provider{ID: c.ID, Title: c.Title, BaseURL: c.BaseURL, DefaultModel: def, Pinned: pinned, Custom: true, API: c.API}
}

// setCustomProviderAPI remembers that an endpoint wants the Responses API, so the next session goes there first.
func setCustomProviderAPI(id, api string) {
	list := loadCustomProviders()
	for i := range list {
		if list[i].ID == id && list[i].API != api {
			list[i].API = api
			saveCustomProviders(list)
		}
	}
}

// rememberDetected stores the model list an endpoint returned so it's offered when the endpoint is down.
func rememberDetected(id string, ids []string) {
	list := loadCustomProviders()
	sorted := append([]string{}, ids...)
	sort.Strings(sorted)
	for i := range list {
		if list[i].ID == id && strings.Join(list[i].Detected, "\n") != strings.Join(sorted, "\n") {
			list[i].Detected = sorted
			saveCustomProviders(list)
		}
	}
}

func customProvidersPath() string { return filepath.Join(configDir(), "providers.json") }

func loadCustomProviders() []CustomProviderConfig {
	var list []CustomProviderConfig
	if data, err := os.ReadFile(customProvidersPath()); err == nil {
		json.Unmarshal(data, &list)
	}
	return list
}

func saveCustomProviders(list []CustomProviderConfig) error {
	os.MkdirAll(configDir(), 0o700)
	data, _ := json.MarshalIndent(list, "", "  ")
	return writeFileAtomic(customProvidersPath(), data, 0o600)
}

// normalizeBaseURL accepts …/v1 or a full …/chat/completions URL and returns the base.
func normalizeBaseURL(raw string) (string, bool) {
	s := strings.TrimSpace(raw)
	for _, suf := range []string{"/chat/completions", "/chat/completion", "/completions", "/models"} {
		s = strings.TrimSuffix(s, suf)
	}
	s = strings.TrimRight(s, "/")
	u, err := url.Parse(s)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" {
		return "", false
	}
	return s, true
}

var idCleanRE = regexp.MustCompile(`[^a-z0-9-]`)

func addCustomProvider(name, baseURL, key string, models []string) (CustomProviderConfig, error) {
	id := idCleanRE.ReplaceAllString(strings.ToLower(name), "-")
	for _, b := range builtins {
		if b.ID == id {
			return CustomProviderConfig{}, fmt.Errorf("pick a name other than claude, openai, gemini, openrouter")
		}
	}
	if id == "" {
		return CustomProviderConfig{}, fmt.Errorf("name is empty")
	}
	base, ok := normalizeBaseURL(baseURL)
	if !ok {
		return CustomProviderConfig{}, fmt.Errorf("not a valid URL: %s", baseURL)
	}
	if err := secretSave(id, key); err != nil {
		return CustomProviderConfig{}, fmt.Errorf("could not save the key to %s: %v", secretStoreName, err)
	}
	var list []CustomProviderConfig
	for _, c := range loadCustomProviders() {
		if c.ID != id {
			list = append(list, c)
		}
	}
	var unique []string
	for _, m := range models {
		if !contains(unique, m) {
			unique = append(unique, m)
		}
	}
	entry := CustomProviderConfig{ID: id, Title: name, BaseURL: base, Models: unique}
	list = append(list, entry)
	return entry, saveCustomProviders(list)
}

func removeCustomProvider(id string) (bool, error) {
	list := loadCustomProviders()
	var kept []CustomProviderConfig
	for _, c := range list {
		if c.ID != id {
			kept = append(kept, c)
		}
	}
	if len(kept) == len(list) {
		return false, nil
	}
	secretDelete(id)
	return true, saveCustomProviders(kept)
}

// MARK: models

var claudeModels = []string{"opus", "sonnet", "haiku", "opusplan"}

// seenClaudeModels: full Claude model ids actually used on this PC (Claude Code transcripts,
// last 60 days), newest first. Real ids only.
func seenClaudeModels() []string {
	home, _ := os.UserHomeDir()
	roots := []string{filepath.Join(home, ".claude", "projects"), filepath.Join(claudeConfigDir(), "projects")}
	cutoff := time.Now().AddDate(0, 0, -60)
	marker := []byte(`"model":"claude-`)
	found := map[string]time.Time{}
	for _, root := range roots {
		filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
			if err != nil || d.IsDir() || !strings.HasSuffix(path, ".jsonl") {
				return nil
			}
			info, e := d.Info()
			if e != nil || info.ModTime().Before(cutoff) {
				return nil
			}
			data, e := os.ReadFile(path)
			if e != nil {
				return nil
			}
			for {
				i := bytes.Index(data, marker)
				if i < 0 {
					break
				}
				rest := data[i+len(marker)-len("claude-"):]
				j := bytes.IndexByte(rest, '"')
				if j < 0 {
					break
				}
				if id := string(rest[:j]); len(id) < 60 && info.ModTime().After(found[id]) {
					found[id] = info.ModTime()
				}
				data = rest[j:]
			}
			return nil
		})
	}
	ids := make([]string, 0, len(found))
	for id := range found {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(a, b int) bool { return found[ids[a]].After(found[ids[b]]) })
	return ids
}

func listModels(ctx context.Context, p Provider) ([]string, error) {
	if p.ID == "claude" {
		list := append([]string{}, claudeModels...)
		for _, id := range seenClaudeModels() {
			if !contains(list, id) {
				list = append(list, id)
			}
		}
		return list, nil
	}
	key, ok := apiKey(p)
	if !ok {
		return nil, fmt.Errorf("%s not connected — /login %s", p.Title, p.ID)
	}
	ids, err := fetchModelIDs(ctx, p, key)
	if err == nil && p.Custom {
		rememberDetected(p.ID, ids)
	}
	if err != nil {
		// Endpoint unreachable or without /models: saved and previously detected models still work.
		if len(p.Pinned) == 0 {
			return nil, err
		}
		ids = nil
	}
	if p.ID == "gemini" {
		for i := range ids {
			ids[i] = strings.TrimPrefix(ids[i], "models/")
		}
	}
	if p.ID == "openai" {
		skip := []string{"embedding", "tts", "whisper", "dall-e", "image", "audio", "realtime", "transcribe", "moderation", "davinci", "babbage", "search", "sora"}
		var kept []string
	next:
		for _, id := range ids {
			for _, s := range skip {
				if strings.Contains(id, s) {
					continue next
				}
			}
			kept = append(kept, id)
		}
		ids = kept
	}
	sort.Strings(ids)
	result := append([]string{}, p.Pinned...)
	for _, id := range ids {
		if !contains(p.Pinned, id) {
			result = append(result, id)
		}
	}
	return result, nil
}

func fetchModelIDs(ctx context.Context, p Provider, key string) ([]string, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", p.apiBase()+"/models", nil)
	req.Header.Set("Authorization", "Bearer "+key)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("%s: %s", p.Title, friendlyErr(err))
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if resp.StatusCode != 200 {
		return nil, &modelsError{fmt.Sprintf("%s /models returned HTTP %d: %s", p.Title, resp.StatusCode, apiErrorMessage(body)),
			resp.StatusCode == 404 || resp.StatusCode == 405}
	}
	var obj struct {
		Data []map[string]any `json:"data"`
	}
	if json.Unmarshal(body, &obj) != nil {
		return nil, &modelsError{p.Title + " /models returned an unexpected response", true}
	}
	ids := make([]string, 0, len(obj.Data))
	for _, d := range obj.Data {
		if id, _ := d["id"].(string); id != "" {
			ids = append(ids, id)
		}
	}
	recordContextWindows(p.apiBase(), obj.Data)
	return ids, nil
}

// modelsError: missing is true when the endpoint has no usable /models (404, 405, not a model list).
type modelsError struct {
	msg     string
	missing bool
}

func (e *modelsError) Error() string { return e.msg }

// Context window sizes some /models lists include, keyed by endpoint and model id.
var (
	contextWindowsMu sync.Mutex
	contextWindows   = map[string]int{}
)

func recordContextWindows(base string, list []map[string]any) {
	contextWindowsMu.Lock()
	defer contextWindowsMu.Unlock()
	for _, m := range list {
		id, _ := m["id"].(string)
		// Field names differ by server: OpenRouter, vLLM, and assorted gateways.
		for _, k := range []string{"context_length", "context_window", "max_context_length", "max_model_len"} {
			if n, ok := m[k].(float64); ok && n > 0 && id != "" {
				contextWindows[base+" "+strings.TrimPrefix(id, "models/")] = int(n)
				break
			}
		}
	}
}

func contextWindow(p Provider, model string) int {
	contextWindowsMu.Lock()
	defer contextWindowsMu.Unlock()
	return contextWindows[p.apiBase()+" "+model]
}

// displayModelName: "glm-5.3-flash" → "GLM 5.3 Flash", "kimi-k2-pro" → "Kimi K2 Pro".
func displayModelName(id string) string {
	acronyms := map[string]bool{"glm": true, "gpt": true, "ai": true, "llm": true, "qwq": true, "r1": true, "v3": true, "o1": true, "o3": true, "o4": true}
	base := id
	if i := strings.LastIndex(base, "/"); i >= 0 {
		base = base[i+1:]
	}
	parts := strings.FieldsFunc(base, func(r rune) bool { return r == '-' || r == '_' })
	for i, s := range parts {
		switch {
		case acronyms[strings.ToLower(s)]:
			parts[i] = strings.ToUpper(s)
		case s != "" && s[0] >= '0' && s[0] <= '9':
		case len(s) <= 2 && strings.ContainsAny(s, "0123456789"):
			parts[i] = strings.ToUpper(s)
		case s != "":
			parts[i] = strings.ToUpper(s[:1]) + s[1:]
		}
	}
	return strings.Join(parts, " ")
}

var claudeNotes = map[string]string{
	"opus": "Claude Opus (latest) · most capable", "sonnet": "Claude Sonnet (latest) · fast + smart",
	"haiku": "Claude Haiku (latest) · fastest", "opusplan": "Opus plans, Sonnet codes",
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n]) + "…"
}

// friendlyErr turns Go's network errors into one readable line.
func friendlyErr(err error) string {
	var dns *net.DNSError
	var opErr *net.OpError
	switch {
	case errors.As(err, &dns):
		return "can't reach " + dns.Name + ": the name doesn't resolve (service down, wrong URL, or blocked on this network)"
	case errors.Is(err, context.DeadlineExceeded):
		return "the server didn't answer in time"
	case errors.As(err, &opErr) && opErr.Op == "dial":
		return "couldn't connect: " + opErr.Err.Error()
	}
	return err.Error()
}

// MARK: connect — paste a key (and a URL if needed); provider and models are detected

// detectBuiltin: which built-in provider a key or URL belongs to, if any.
func detectBuiltin(key, rawURL string) (Provider, bool) {
	if rawURL != "" {
		if !strings.Contains(rawURL, "://") {
			rawURL = "https://" + rawURL
		}
		u, err := url.Parse(rawURL)
		if err != nil {
			return Provider{}, false
		}
		host := strings.ToLower(u.Hostname())
		switch {
		case strings.HasSuffix(host, "openai.com"):
			return pOpenAI, true
		case strings.HasSuffix(host, "openrouter.ai"):
			return pOpenRouter, true
		case strings.HasSuffix(host, "generativelanguage.googleapis.com"):
			return pGemini, true
		}
		return Provider{}, false
	}
	switch {
	case strings.HasPrefix(key, "sk-or-"):
		return pOpenRouter, true
	case strings.HasPrefix(key, "AIza"):
		return pGemini, true
	}
	return pOpenAI, true
}

// providerName: short name from an endpoint host, "api.example.cn" → "example".
func providerName(host string) string {
	skip := map[string]bool{"api": true, "www": true, "openai": true, "v1": true, "gateway": true, "llm": true}
	if host == "localhost" || net.ParseIP(host) != nil {
		return "local"
	}
	labels := strings.Split(strings.ToLower(host), ".")
	core := labels
	if len(labels) > 1 {
		core = labels[:len(labels)-1]
	}
	for _, l := range core {
		if !skip[l] && l != "" {
			return idCleanRE.ReplaceAllString(l, "-")
		}
	}
	if len(core) > 0 {
		return idCleanRE.ReplaceAllString(core[len(core)-1], "-")
	}
	return "custom"
}

type connectResult struct {
	provider Provider
	models   []string
}

// connectAPI tests the key, then saves it. Built-in providers are recognised from the key or URL;
// anything else becomes a custom provider named after its host. manualModels is used when the
// endpoint has no /models list.
func connectAPI(ctx context.Context, rawKey, rawURL string, manualModels []string) (connectResult, error) {
	key := strings.TrimSpace(rawKey)
	rawURL = strings.TrimSpace(rawURL)
	if key == "" {
		return connectResult{}, fmt.Errorf("no API key given")
	}
	if strings.HasPrefix(key, "sk-ant-") {
		return connectResult{}, fmt.Errorf("that's an Anthropic API key — for Claude use your subscription: /login claude")
	}
	if b, ok := detectBuiltin(key, rawURL); ok {
		if _, err := fetchModelIDs(ctx, b, key); err != nil {
			return connectResult{}, err
		}
		if err := secretSave(b.ID, key); err != nil {
			return connectResult{}, fmt.Errorf("could not save the key to %s: %v", secretStoreName, err)
		}
		models, err := listModels(ctx, b)
		return connectResult{b, models}, err
	}
	withScheme := rawURL
	if !strings.Contains(withScheme, "://") {
		withScheme = "https://" + withScheme
	}
	base, ok := normalizeBaseURL(withScheme)
	if !ok {
		return connectResult{}, fmt.Errorf("not a valid URL: %s", rawURL)
	}
	u, _ := url.Parse(base)
	name := providerName(u.Hostname())
	if name == "local" && u.Port() != "" {
		name += "-" + u.Port() // Ollama and LM Studio side by side
	}
	probe := Provider{ID: name, Title: name, BaseURL: base}
	ids, err := fetchModelIDs(ctx, probe, key)
	if err != nil && len(manualModels) == 0 {
		return connectResult{}, err
	}
	entry, err := addCustomProvider(name, base, key, manualModels)
	if err != nil {
		return connectResult{}, err
	}
	sort.Strings(ids)
	models := append([]string{}, manualModels...)
	for _, id := range ids {
		if !contains(models, id) {
			models = append(models, id)
		}
	}
	return connectResult{entry.provider(), models}, nil
}
