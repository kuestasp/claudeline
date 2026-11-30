package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Claude provider: drives the real Claude Code CLI headless (`claude -p`), so requests go through
// Anthropic's own client with the user's claude.ai login. claudeline gives Claude Code its own
// config dir, so every person signs in with their own account and the machine's normal `claude`
// login and settings (proxies, model remaps, hooks) aren't used.

func claudeConfigDir() string { return filepath.Join(configDir(), "claude") }

func findClaude() (string, bool) {
	if p, err := exec.LookPath("claude"); err == nil {
		return p, true
	}
	home, _ := os.UserHomeDir()
	candidates := []string{filepath.Join(home, ".local", "bin", "claude")}
	if runtime.GOOS == "windows" {
		candidates = []string{
			filepath.Join(home, ".local", "bin", "claude.exe"),
			filepath.Join(os.Getenv("APPDATA"), "npm", "claude.cmd"),
		}
	}
	for _, c := range candidates {
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, true
		}
	}
	return "", false
}

const claudeInstallHint = "install Claude Code first — Windows PowerShell: irm https://claude.ai/install.ps1 | iex"

// claudeEnv: API-key/proxy variables would bypass the subscription login, so they're removed.
func claudeEnv() []string {
	var env []string
	for _, kv := range os.Environ() {
		k := strings.ToUpper(strings.SplitN(kv, "=", 2)[0])
		if strings.HasPrefix(k, "ANTHROPIC_") || k == "CLAUDECODE" || k == "CLAUDE_CONFIG_DIR" {
			continue
		}
		env = append(env, kv)
	}
	return append(env, "CLAUDE_CONFIG_DIR="+claudeConfigDir())
}

// claudeEnvFor adds the /fast thinking budget to claudeEnv.
func claudeEnvFor(fast bool) []string {
	env := claudeEnv()
	if fast {
		env = append(env, "MAX_THINKING_TOKENS=31999")
	}
	return env
}

var (
	loginMu     sync.Mutex
	loginCached *bool
)

// claudeLoggedIn asks `claude auth status` (cached until refresh).
func claudeLoggedIn(refresh bool) bool {
	loginMu.Lock()
	defer loginMu.Unlock()
	if loginCached != nil && !refresh {
		return *loginCached
	}
	ok := false
	if exe, found := findClaude(); found {
		cmd := exec.Command(exe, "auth", "status")
		cmd.Env = claudeEnv()
		if out, err := cmd.Output(); err == nil || len(out) > 0 {
			var st struct {
				LoggedIn bool `json:"loggedIn"`
			}
			if json.Unmarshal(out, &st) == nil {
				ok = st.LoggedIn
			}
		}
	}
	loginCached = &ok
	return ok
}

// runClaudeAttached runs claude with this console (login prompts, browser sign-in).
func runClaudeAttached(args ...string) int {
	exe, ok := findClaude()
	if !ok {
		println2(c("  ✗ "+claudeInstallHint, "31"))
		return 127
	}
	os.MkdirAll(claudeConfigDir(), 0o700)
	cmd := exec.Command(exe, args...)
	cmd.Env = claudeEnv()
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	err := runIgnoringInterrupt(cmd)
	if cmd.ProcessState != nil {
		return cmd.ProcessState.ExitCode()
	}
	if err != nil {
		return 1
	}
	return 0
}

const loginTimeout = 5 * time.Minute

// claudeLogin runs Claude Code's browser sign-in. Claude Code gets a pipe as stdin, so claudeline
// keeps the keyboard: Esc or ctrl-c cancels, 5 minutes without finishing times out, and a code
// typed or pasted + Enter (the browser's fallback flow) is handed to Claude Code.
func claudeLogin() bool {
	exe, ok := findClaude()
	if !ok {
		println2(c("  ✗ "+claudeInstallHint, "31"))
		return false
	}
	os.MkdirAll(claudeConfigDir(), 0o700)
	println2(c("  Opening Claude sign-in in your browser — log in with your own Claude account.", "90"))
	println2(c("  If no browser opens, ctrl-click the link below. Esc or ctrl-c cancels and takes you back.", "90"))
	cmd := exec.Command(exe, "auth", "login", "--claudeai")
	cmd.Env = claudeEnv()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		println2(c("  ✗ "+err.Error(), "31"))
		return false
	}
	stdout, _ := cmd.StdoutPipe()
	cmd.Stderr = cmd.Stdout
	if err := cmd.Start(); err != nil {
		println2(c("  ✗ could not start claude: "+err.Error(), "31"))
		return false
	}
	codePrompt := c("  code (only if the browser shows one) › ", "90")
	printed := make(chan struct{})
	go func() {
		sc := bufio.NewScanner(stdout)
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if line == "" || strings.Contains(line, "Opening browser") {
				continue
			}
			line = strings.TrimSpace(strings.TrimPrefix(line, "Paste code here if prompted >"))
			if line != "" {
				out("\r\x1b[K  " + line + "\r\n" + codePrompt)
			}
		}
		close(printed)
	}()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	in, rawErr := openRaw()
	keys := make(chan key, 16)
	var stopReading atomic.Bool
	if rawErr == nil {
		// Reads keys until told to stop; the read in flight at that moment is the last one.
		go func() {
			defer close(keys)
			for {
				k := in.next()
				keys <- k
				if k.kind == kEOF || stopReading.Load() {
					return
				}
			}
		}()
	}
	out(codePrompt)
	var typed []rune
	cancelled, timedOut := false, false
	timeout := time.After(loginTimeout)
wait:
	for {
		select {
		case <-done:
			break wait
		case <-timeout:
			timedOut = true
			cmd.Process.Kill()
		case k := <-keys:
			switch k.kind {
			case kEsc, kCtrlC, kCtrlD:
				if !cancelled {
					cancelled = true
					cmd.Process.Kill()
				}
			case kEnter:
				if len(typed) > 0 {
					stdin.Write([]byte(string(typed) + "\n"))
					typed = nil
					out("\r\n" + codePrompt)
				}
			case kBackspace:
				if len(typed) > 0 {
					typed = typed[:len(typed)-1]
					out("\b \b")
				}
			case kPaste:
				typed = append(typed, []rune(strings.TrimSpace(k.text))...)
				out(strings.TrimSpace(k.text))
			case kChar:
				typed = append(typed, k.r)
				out(string(k.r))
			}
		}
	}
	stdin.Close()
	<-printed
	signedIn := !cancelled && !timedOut && cmd.ProcessState != nil && cmd.ProcessState.ExitCode() == 0 && claudeLoggedIn(true)
	switch {
	case timedOut:
		out(c("\r\n  sign-in timed out after 5 minutes", "33") + "\r\n")
	case cancelled:
		out(c("\r\n  sign-in cancelled", "33") + "\r\n")
	default:
		out("\r\n")
	}
	if rawErr == nil {
		// The key reader is blocked on one more read; this Enter is it, so no later input is lost.
		stopReading.Store(true)
		out(c("  press Enter to continue", "90"))
		for range keys {
		}
		out("\r\n")
		in.close()
	}
	return signedIn
}

func claudeLogout() {
	runClaudeAttached("auth", "logout")
	claudeLoggedIn(true)
	os.Remove(statusCachePath())
}

// MARK: session

type ClaudeSession struct {
	Model          string
	PermissionMode string // "acceptEdits" or "bypassPermissions"
	Fast           bool   // /fast: Claude Code thinks with a large budget
	SessionID      string
	LastRefused    bool
	// ContextTokens is what the main conversation held after the last API call; ContextWindow comes from Claude Code's result.
	ContextTokens int
	ContextWindow int
	activeModel   string
	// The last send's usage from Claude Code's result event, and its own cost figure (TurnCostOK: it gave one).
	Turn       TurnUsage
	TurnCost   float64
	TurnCostOK bool
	Replied    bool
}

func (s *ClaudeSession) reset() { s.SessionID = ""; s.ContextTokens = 0 }

// send streams one reply. Cancelling ctx (ctrl-c) stops Claude Code.
func (s *ClaudeSession) send(ctx context.Context, prompt string) {
	s.LastRefused = false
	s.Turn, s.TurnCost, s.TurnCostOK, s.Replied = TurnUsage{}, 0, false, false
	exe, ok := findClaude()
	if !ok {
		println2(c("  ✗ "+claudeInstallHint, "31"))
		return
	}
	args := []string{"-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--model", s.Model}
	if s.PermissionMode == "bypassPermissions" {
		args = append(args, "--dangerously-skip-permissions")
	} else {
		args = append(args, "--permission-mode", s.PermissionMode)
	}
	if s.SessionID != "" {
		args = append(args, "--resume", s.SessionID)
	}
	// Multi-line text goes through a file and stdin, never the command line (safe quoting on Windows).
	if extra := claudeAppendPrompt(); extra != "" {
		f, err := os.CreateTemp("", "claudeline-system-*.md")
		if err == nil {
			f.WriteString(extra)
			f.Close()
			defer os.Remove(f.Name())
			args = append(args, "--append-system-prompt-file", f.Name())
		}
	}
	cmd := exec.CommandContext(ctx, exe, args...)
	cmd.Env = claudeEnvFor(s.Fast)
	cmd.Dir = cwd()
	cmd.Stdin = strings.NewReader(prompt)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		println2(c("  ✗ "+err.Error(), "31"))
		return
	}
	if err := cmd.Start(); err != nil {
		println2(c("  ✗ could not start claude: "+err.Error(), "31"))
		return
	}
	midLine := false
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 1<<20), 64<<20)
	for sc.Scan() {
		s.handleEvent(sc.Bytes(), &midLine)
	}
	err = cmd.Wait()
	if midLine {
		out("\n")
	}
	if ctx.Err() != nil {
		println2(c("  ⏹ stopped", "33"))
	} else if err != nil {
		var lines []string
		for _, l := range strings.Split(stderr.String(), "\n") {
			if l = strings.TrimSpace(l); l != "" && !strings.HasPrefix(l, "⚠") {
				lines = append(lines, l)
			}
		}
		if len(lines) > 3 {
			lines = lines[len(lines)-3:]
		}
		println2(c("  ✗ claude exited: "+strings.Join(lines, " · "), "31"))
	}
}

func (s *ClaudeSession) handleEvent(line []byte, midLine *bool) {
	var e map[string]any
	if json.Unmarshal(line, &e) != nil {
		return
	}
	if sid, ok := e["session_id"].(string); ok && sid != "" {
		s.SessionID = sid
	}
	newline := func() {
		if *midLine {
			out("\n")
			*midLine = false
		}
	}
	switch e["type"] {
	case "stream_event":
		ev, _ := e["event"].(map[string]any)
		delta, _ := ev["delta"].(map[string]any)
		if ev["type"] == "content_block_delta" && delta["type"] == "text_delta" {
			if text, ok := delta["text"].(string); ok {
				out(text)
				*midLine = !strings.HasSuffix(text, "\n")
			}
		}
	case "assistant":
		msg, _ := e["message"].(map[string]any)
		if msg["stop_reason"] == "refusal" {
			s.LastRefused = true
		}
		// Subagent calls have their own context; only the main conversation fills this one.
		if u, ok := msg["usage"].(map[string]any); ok && e["parent_tool_use_id"] == nil {
			sum := 0
			for _, k := range []string{"input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"} {
				n, _ := u[k].(float64)
				sum += int(n)
			}
			if sum > 0 {
				s.ContextTokens = sum
			}
		}
		content, _ := msg["content"].([]any)
		for _, b := range content {
			block, _ := b.(map[string]any)
			if block["type"] == "tool_use" {
				newline()
				name, _ := block["name"].(string)
				println2(c("  ⏺ "+name+" ", "38;5;173") + c(summarizeInput(block["input"]), "90"))
			}
		}
	case "system":
		switch e["subtype"] {
		case "init":
			m, _ := e["model"].(string)
			s.activeModel = m
			src, _ := e["apiKeySource"].(string)
			how := "Claude subscription"
			if src != "" && src != "none" {
				how = "auth: " + src
			}
			println2(c("  ↳ "+m+" · "+how, "90"))
		case "api_retry":
			newline()
			println2(c(fmt.Sprintf("  ↻ API retry %v/%v", e["attempt"], e["max_retries"]), "33"))
		}
	case "result":
		newline()
		result, _ := e["result"].(string)
		if strings.Contains(result, "Usage Policy") || e["stop_reason"] == "refusal" {
			s.LastRefused = true
		}
		// modelUsage also lists helper models (haiku for titles); the window that matters is the main model's.
		if usage, ok := e["modelUsage"].(map[string]any); ok {
			best := 0.0
			if main, ok := usage[s.activeModel].(map[string]any); ok {
				best, _ = main["contextWindow"].(float64)
			} else {
				for _, v := range usage {
					m, _ := v.(map[string]any)
					if w, _ := m["contextWindow"].(float64); w > best {
						best = w
					}
				}
			}
			if best > 0 {
				s.ContextWindow = int(best)
			}
		}
		if e["is_error"] == true {
			if result == "" {
				result, _ = e["subtype"].(string)
			}
			println2(c("  ✗ "+result, "31"))
		}
		var meta []string
		if ms, ok := e["duration_ms"].(float64); ok {
			meta = append(meta, fmt.Sprintf("%.1fs", ms/1000))
		}
		if t, ok := e["num_turns"].(float64); ok {
			suffix := "s"
			if t == 1 {
				suffix = ""
			}
			meta = append(meta, fmt.Sprintf("%d turn%s", int(t), suffix))
		}
		s.Replied = true
		// Claude Code's result counts the whole turn, all API calls and subagents included.
		if u, ok := e["usage"].(map[string]any); ok {
			n := func(k string) int { v, _ := u[k].(float64); return int(v) }
			s.Turn = TurnUsage{In: n("input_tokens"), Out: n("output_tokens"), CacheRead: n("cache_read_input_tokens"), CacheWrite: n("cache_creation_input_tokens")}
		}
		if usd, ok := e["total_cost_usd"].(float64); ok {
			s.TurnCost, s.TurnCostOK = usd, true
		}
		if usd, ok := e["total_cost_usd"].(float64); ok && usd > 0 {
			// Claude Code's estimate at API prices; a subscription isn't charged per reply.
			meta = append(meta, fmt.Sprintf("≈$%.4f API value", usd))
			recordCost(s.Model, usd)
		}
		if len(meta) > 0 {
			println2(c("  "+strings.Join(meta, " · "), "90"))
		}
	}
}

func summarizeInput(input any) string {
	d, _ := input.(map[string]any)
	for _, k := range []string{"command", "file_path", "path", "pattern", "url", "description"} {
		if v, ok := d[k].(string); ok {
			return truncate(v, 100)
		}
	}
	return ""
}

// MARK: account + plan limits

type Profile struct{ Name, Email, Org string }

func readProfile() (Profile, bool) {
	data, err := os.ReadFile(filepath.Join(claudeConfigDir(), ".claude.json"))
	if err != nil {
		return Profile{}, false
	}
	var obj struct {
		OAuthAccount struct {
			DisplayName  string `json:"displayName"`
			FullName     string `json:"fullName"`
			EmailAddress string `json:"emailAddress"`
			Organization string `json:"organizationName"`
		} `json:"oauthAccount"`
	}
	if json.Unmarshal(data, &obj) != nil || obj.OAuthAccount.EmailAddress == "" {
		return Profile{}, false
	}
	name := obj.OAuthAccount.DisplayName
	if name == "" {
		name = obj.OAuthAccount.FullName
	}
	return Profile{name, obj.OAuthAccount.EmailAddress, obj.OAuthAccount.Organization}, true
}

type oauthCreds struct {
	Token     string
	ExpiresAt time.Time
	Plan      string
}

// readCreds: on Windows and Linux Claude Code keeps its login in <config dir>/.credentials.json.
func readCreds() (oauthCreds, error) {
	data, err := os.ReadFile(filepath.Join(claudeConfigDir(), ".credentials.json"))
	if err != nil {
		return oauthCreds{}, fmt.Errorf("not signed in — /login claude")
	}
	var obj struct {
		O struct {
			AccessToken      string  `json:"accessToken"`
			ExpiresAt        float64 `json:"expiresAt"`
			SubscriptionType string  `json:"subscriptionType"`
		} `json:"claudeAiOauth"`
	}
	if json.Unmarshal(data, &obj) != nil || obj.O.AccessToken == "" {
		return oauthCreds{}, fmt.Errorf("not signed in — /login claude")
	}
	return oauthCreds{obj.O.AccessToken, time.UnixMilli(int64(obj.O.ExpiresAt)), obj.O.SubscriptionType}, nil
}

type Window struct {
	Utilization *float64 `json:"utilization"`
	ResetsAt    string   `json:"resets_at"`
}

type Limits struct {
	FiveHour      *Window `json:"five_hour"`
	SevenDay      *Window `json:"seven_day"`
	SevenDayOpus  *Window `json:"seven_day_opus"`
	SevenDaySonet *Window `json:"seven_day_sonnet"`
}

type StatusCache struct {
	Plan      string    `json:"plan,omitempty"`
	Limits    *Limits   `json:"limits,omitempty"`
	Error     string    `json:"error,omitempty"`
	FetchedAt time.Time `json:"fetchedAt"`
}

func statusCachePath() string { return filepath.Join(configDir(), "status.json") }

func loadStatus() (StatusCache, bool) {
	var s StatusCache
	data, err := os.ReadFile(statusCachePath())
	if err != nil || json.Unmarshal(data, &s) != nil {
		return s, false
	}
	return s, true
}

// refreshStatus fetches plan + limits (Claude Code's usage endpoint) and caches them for the prompt.
func refreshStatus() (StatusCache, error) {
	st := StatusCache{FetchedAt: time.Now()}
	var failure error
	creds, err := readCreds()
	if err != nil {
		failure = err
	} else {
		st.Plan = creds.Plan
		if !creds.ExpiresAt.IsZero() && creds.ExpiresAt.Before(time.Now()) {
			// Any Claude Code call refreshes the token; check again after one.
			claudeLoggedIn(true)
			if c2, e2 := readCreds(); e2 == nil {
				creds = c2
			}
		}
		st.Limits, failure = fetchLimits(creds.Token)
	}
	if failure != nil {
		st.Error = failure.Error()
	}
	os.MkdirAll(configDir(), 0o700)
	data, _ := json.Marshal(st)
	writeFileAtomic(statusCachePath(), data, 0o600)
	return st, failure
}

func fetchLimits(token string) (*Limits, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", "https://api.anthropic.com/api/oauth/usage", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("anthropic-beta", "oauth-2025-04-20")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode == 401 {
		return nil, fmt.Errorf("session expired — /login claude")
	}
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("usage endpoint returned HTTP %d", resp.StatusCode)
	}
	var l Limits
	if json.Unmarshal(body, &l) != nil {
		return nil, fmt.Errorf("usage endpoint returned an unexpected response")
	}
	return &l, nil
}
