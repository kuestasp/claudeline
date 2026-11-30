package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os/exec"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Session toggles (/fast, /throttle, /limit-tools) and subagents. Toggles are session-only.

// SessionOpts: /fast adds high reasoning effort, /throttle retries 429/503 with backoff,
// /limit-tools caps what a tool result sends to the model.
type SessionOpts struct{ Fast, Throttle, LimitTools bool }

const subagentToolName = "spawn_subagent"

const toolOutputLimit = 2048

// limitToolOutput cuts a tool result to its first 2048 bytes (never inside a UTF-8 sequence).
func limitToolOutput(s string) string {
	if len(s) <= toolOutputLimit {
		return s
	}
	cut := toolOutputLimit
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return fmt.Sprintf("%s\n…[truncated %d bytes]", s[:cut], len(s)-cut)
}

// applyFast adds the provider's "think harder" request field. Claude gets an env var instead.
func applyFast(body map[string]any, p Provider, model string, responses bool) {
	switch {
	case p.ID == "claude":
	case responses:
		body["reasoning"] = map[string]any{"effort": "high"}
	case p.ID == "openai":
		body["reasoning_effort"] = "high"
	case strings.Contains(strings.ToLower(model), "deepseek"):
		body["thinking"] = map[string]any{"type": "enabled"}
	case p.ID == "openrouter":
		body["reasoning_effort"] = "high"
	}
}

// throttleDelay: seconds to wait before retry number attempt (0-based): Retry-After (capped at 30) or 1,2,4,8.
func throttleDelay(retryAfter string, attempt int) int {
	var n int
	if _, err := fmt.Sscanf(strings.TrimSpace(retryAfter), "%d", &n); err == nil && n >= 0 {
		return min(n, 30)
	}
	return 1 << attempt
}

// doProviderRequest sends the request; with throttle on, a 429 or 503 is retried up to 4 times after a
// wait, which ctrl-c (ctx) cuts short. notify prints the "retrying" line.
func doProviderRequest(ctx context.Context, p Provider, path, key string, body map[string]any, throttle bool, notify func(string)) (*http.Response, error) {
	for attempt := 0; ; attempt++ {
		resp, err := http.DefaultClient.Do(providerRequest(ctx, p, path, key, body))
		if err != nil || !throttle || attempt == 4 || (resp.StatusCode != 429 && resp.StatusCode != 503) {
			return resp, err
		}
		wait := throttleDelay(resp.Header.Get("Retry-After"), attempt)
		io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		resp.Body.Close()
		notify(c(fmt.Sprintf("  ↻ %s HTTP %d — retrying in %ds", p.Title, resp.StatusCode, wait), "33"))
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Duration(wait) * time.Second):
		}
	}
}

// MARK: subagents

func subagentSystemLine(role string) string {
	return "You are a " + role + " subagent. Do the task and reply with the result only."
}

// subagentModel: the cheaper model a subagent runs on.
func subagentModel(p Provider, current string) string {
	switch p.ID {
	case "openai":
		return "gpt-4o-mini"
	case "gemini":
		return "gemini-2.5-flash"
	case "openrouter":
		return "openai/gpt-4o-mini"
	case "claude":
		return "haiku"
	}
	return current
}

// SubUsage is what one subagent run used, priced with its own model.
type SubUsage struct {
	Model  string
	Usage  TurnUsage
	Cost   float64
	Priced bool
}

type subagentOut struct {
	Text string
	SubUsage
}

// subagentFailure: the text a failed subagent returns; detail follows the provider title (" HTTP 500: …" or ": …").
func subagentFailure(p Provider, detail string) string {
	return "subagent error: " + p.Title + detail
}

// runSubagent hands the task to the cheaper model: one non-streaming request, no history, no tools.
// current is the conversation's model; responses says the provider speaks the Responses API.
func runSubagent(ctx context.Context, p Provider, current string, responses bool, opts SessionOpts, role, task string) subagentOut {
	model := subagentModel(p, current)
	res := subagentOut{SubUsage: SubUsage{Model: model}}
	if p.ID == "claude" {
		return runClaudeSubagent(ctx, res, opts, role, task)
	}
	key, ok := apiKey(p)
	if !ok {
		res.Text = subagentFailure(p, ": not connected")
		return res
	}
	system := subagentSystemLine(role)
	var body map[string]any
	path := "chat/completions"
	if responses {
		path = "responses"
		body = map[string]any{"model": model, "instructions": system, "input": []map[string]any{{"role": "user", "content": task}}}
	} else {
		body = map[string]any{"model": model, "messages": []map[string]any{{"role": "system", "content": system}, {"role": "user", "content": task}}}
	}
	if opts.Fast {
		applyFast(body, p, model, responses)
	}
	resp, err := doProviderRequest(ctx, p, path, key, body, opts.Throttle, func(s string) { println2(s) })
	if err != nil {
		res.Text = subagentFailure(p, ": "+friendlyErr(err))
		return res
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if resp.StatusCode != 200 {
		res.Text = subagentFailure(p, fmt.Sprintf(" HTTP %d: %s", resp.StatusCode, apiErrorMessage(raw)))
		return res
	}
	var reply struct {
		Usage   *usageBlock `json:"usage"`
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
		Output []struct {
			Content []struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"content"`
		} `json:"output"`
	}
	if json.Unmarshal(raw, &reply) != nil {
		res.Text = subagentFailure(p, ": unexpected response")
		return res
	}
	var text strings.Builder
	if len(reply.Choices) > 0 {
		text.WriteString(reply.Choices[0].Message.Content)
	}
	for _, item := range reply.Output {
		for _, part := range item.Content {
			if part.Type == "output_text" {
				text.WriteString(part.Text)
			}
		}
	}
	if u := reply.Usage; u != nil {
		res.Usage = TurnUsage{In: u.PromptTokens + u.InputTokens, Out: u.CompletionTokens + u.OutputTokens,
			CacheRead: u.PromptTokensDetails.CachedTokens + u.InputTokensDetails.CachedTokens}
		res.Cost, res.Priced = turnCost(p, model, res.Usage)
	}
	res.Text = strings.TrimSpace(text.String())
	if res.Text == "" {
		res.Text = subagentFailure(p, ": empty reply")
	}
	return res
}

// runClaudeSubagent: `claude -p` on haiku with every tool disallowed; cost is Claude Code's own figure.
func runClaudeSubagent(ctx context.Context, res subagentOut, opts SessionOpts, role, task string) subagentOut {
	exe, ok := findClaude()
	if !ok {
		res.Text = subagentFailure(pClaude, ": "+claudeInstallHint)
		return res
	}
	cmd := exec.CommandContext(ctx, exe, "-p", task, "--model", "haiku", "--output-format", "json",
		"--append-system-prompt", subagentSystemLine(role),
		"--disallowedTools", "Bash,Edit,Write,Read,Glob,Grep,WebFetch,WebSearch,Task")
	cmd.Env = claudeEnvFor(opts.Fast)
	cmd.Dir = cwd()
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil && stdout.Len() == 0 {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		res.Text = subagentFailure(pClaude, ": "+truncate(msg, 300))
		return res
	}
	type result struct {
		Type    string         `json:"type"`
		Result  string         `json:"result"`
		IsError bool           `json:"is_error"`
		Cost    *float64       `json:"total_cost_usd"`
		Usage   map[string]any `json:"usage"`
	}
	var r result
	data := bytes.TrimSpace(stdout.Bytes())
	if len(data) > 0 && data[0] == '[' {
		var all []result
		if json.Unmarshal(data, &all) == nil {
			for _, e := range all {
				if e.Type == "result" {
					r = e
				}
			}
		}
	} else if json.Unmarshal(data, &r) != nil {
		res.Text = subagentFailure(pClaude, ": unexpected response")
		return res
	}
	n := func(k string) int { v, _ := r.Usage[k].(float64); return int(v) }
	res.Usage = TurnUsage{In: n("input_tokens"), Out: n("output_tokens"), CacheRead: n("cache_read_input_tokens"), CacheWrite: n("cache_creation_input_tokens")}
	if r.Cost != nil {
		res.Cost, res.Priced = *r.Cost, true
	}
	res.Text = strings.TrimSpace(r.Result)
	if r.IsError || res.Text == "" {
		res.Text = subagentFailure(pClaude, ": "+truncate(strings.TrimSpace(res.Text+" (no result)"), 300))
	}
	return res
}

// MARK: parallel tool calls

// noApprovalTools never prompt, so several of them in one reply may run at once.
var noApprovalTools = map[string]bool{"read_file": true, "list_dir": true, "remember": true, subagentToolName: true}

// subUsages collects subagent usage from concurrently running calls.
type subUsages struct {
	mu   sync.Mutex
	list []SubUsage
}

func (s *subUsages) add(u SubUsage) {
	s.mu.Lock()
	s.list = append(s.list, u)
	s.mu.Unlock()
}
