package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"
)

// Agent loop for OpenAI-compatible providers: stream a reply, run its tool calls, send results
// back, repeat until the model answers without calling tools.

type ChatAgent struct {
	Provider Provider
	Model    string
	tools    *ToolRunner
	messages []map[string]any
}

const maxSteps = 40

func newChatAgent(p Provider, model string, tools *ToolRunner) *ChatAgent {
	a := &ChatAgent{Provider: p, Model: model, tools: tools}
	a.reset()
	return a
}

func (a *ChatAgent) reset() {
	system := fmt.Sprintf(`You are a coding agent in the user's terminal on %s. Working directory: %s
Do what the user asks, directly. Use the tools to inspect and change files and run commands; don't guess file contents. Prefer edit_file for small changes. Keep answers short and concrete.`, platformName, cwd())
	if extra := extraSystemPrompt(true); extra != "" {
		system += "\n\n" + extra
	}
	a.messages = []map[string]any{{"role": "system", "content": system}}
}

type toolCall struct{ ID, Name, Arguments string }

func (a *ChatAgent) send(ctx context.Context, prompt string) {
	key, ok := apiKey(a.Provider)
	if !ok {
		println2(c("  ✗ "+a.Provider.Title+" not connected — /login "+a.Provider.ID, "31"))
		return
	}
	start := len(a.messages)
	a.messages = append(a.messages, map[string]any{"role": "user", "content": prompt})

	for step := range maxSteps {
		if ctx.Err() != nil {
			println2(c("\n  ⏹ interrupted", "33"))
			return
		}
		text, calls, err := a.stream(ctx, key)
		if err != nil {
			if ctx.Err() != nil {
				println2(c("\n  ⏹ interrupted", "33"))
			} else {
				println2(c("\n  ✗ "+a.Provider.Title+": "+friendlyErr(err), "31"))
			}
			// Nothing came back for this prompt: drop it so a resend doesn't duplicate it.
			if step == 0 {
				a.messages = a.messages[:start]
			}
			return
		}
		assistant := map[string]any{"role": "assistant", "content": nil}
		if text != "" {
			assistant["content"] = text
		}
		if len(calls) > 0 {
			var tc []map[string]any
			for _, call := range calls {
				tc = append(tc, map[string]any{"id": call.ID, "type": "function",
					"function": map[string]any{"name": call.Name, "arguments": call.Arguments}})
			}
			assistant["tool_calls"] = tc
		}
		a.messages = append(a.messages, assistant)
		if len(calls) == 0 {
			return
		}
		for _, call := range calls {
			// ctrl-c at an approval prompt cancels the whole reply; the remaining calls still need an answer.
			if a.tools.aborted {
				a.messages = append(a.messages, map[string]any{"role": "tool", "tool_call_id": call.ID, "content": "cancelled by user"})
				continue
			}
			println2(c("  ⏺ "+call.Name+" ", "38;5;173") + c(previewArgs(call.Arguments), "90"))
			result := a.tools.run(ctx, call.Name, call.Arguments)
			first := strings.SplitN(result, "\n", 2)[0]
			println2(c("    ⎿ "+truncate(first, 120), "90"))
			a.messages = append(a.messages, map[string]any{"role": "tool", "tool_call_id": call.ID, "content": result})
		}
		if a.tools.aborted {
			a.tools.aborted = false
			println2(c("\n  ⏹ interrupted", "33"))
			return
		}
	}
	println2(c(fmt.Sprintf("  ✗ stopped after %d tool steps", maxSteps), "33"))
}

func (a *ChatAgent) stream(ctx context.Context, key string) (string, []toolCall, error) {
	body, _ := json.Marshal(map[string]any{"model": a.Model, "messages": a.messages, "tools": toolSchemas(), "stream": true})
	req, _ := http.NewRequestWithContext(ctx, "POST", a.Provider.apiBase()+"/chat/completions", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	if a.Provider.ID == "openrouter" {
		req.Header.Set("HTTP-Referer", "https://github.com/kuestasp/claudeline")
		req.Header.Set("X-Title", "claudeline")
	}
	// Some models answer only after a long silent think; say so instead of looking frozen.
	out(c("  ⋯ waiting for "+a.Provider.Title+" · ctrl-c stops", "90"))
	waiting := true
	clearWaiting := func() {
		if waiting {
			out("\r\x1b[2K")
			waiting = false
		}
	}
	defer clearWaiting()
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return "", nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return "", nil, fmt.Errorf("%s returned HTTP %d: %s", a.Provider.Title, resp.StatusCode, apiErrorMessage(raw))
	}

	var text strings.Builder
	calls := map[int]*toolCall{}
	midLine := false
	thinking := false // currently printing dimmed reasoning
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 1<<20), 16<<20)
	for sc.Scan() {
		line := sc.Text()
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		payload := strings.TrimSpace(line[5:])
		if payload == "[DONE]" {
			break
		}
		var ev struct {
			Error   *struct{ Message string } `json:"error"`
			Choices []struct {
				Delta struct {
					Content          string `json:"content"`
					ReasoningContent string `json:"reasoning_content"`
					Reasoning        string `json:"reasoning"`
					ToolCalls        []struct {
						Index    *int   `json:"index"`
						ID       string `json:"id"`
						Function struct {
							Name      string `json:"name"`
							Arguments string `json:"arguments"`
						} `json:"function"`
					} `json:"tool_calls"`
				} `json:"delta"`
			} `json:"choices"`
		}
		if json.Unmarshal([]byte(payload), &ev) != nil {
			continue
		}
		if ev.Error != nil {
			return "", nil, fmt.Errorf("%s", ev.Error.Message)
		}
		if len(ev.Choices) == 0 {
			continue
		}
		d := ev.Choices[0].Delta
		// Reasoning models (GLM, Kimi, DeepSeek) stream their thinking first, sometimes for a minute;
		// show it dimmed so a long think doesn't look like a hang. It isn't sent back as context.
		if think := d.ReasoningContent + d.Reasoning; think != "" {
			clearWaiting()
			if !thinking {
				out(c("  ✻ thinking ", "2;3"))
				thinking = true
			}
			out("\x1b[2;3m" + strings.ReplaceAll(think, "\n", " ") + "\x1b[0m")
			midLine = true
		}
		if d.Content != "" {
			clearWaiting()
			if thinking {
				out("\n\n")
				thinking = false
			}
			out(d.Content)
			text.WriteString(d.Content)
			midLine = !strings.HasSuffix(d.Content, "\n")
		}
		for _, tc := range d.ToolCalls {
			i := len(calls)
			if tc.Index != nil {
				i = *tc.Index
			}
			call := calls[i]
			if call == nil {
				call = &toolCall{}
				calls[i] = call
			}
			if tc.ID != "" {
				call.ID = tc.ID
			}
			call.Name += tc.Function.Name
			call.Arguments += tc.Function.Arguments
		}
	}
	if err := sc.Err(); err != nil && ctx.Err() == nil {
		return "", nil, err
	}
	if ctx.Err() != nil {
		return "", nil, ctx.Err()
	}
	if midLine {
		out("\n")
	}
	idx := make([]int, 0, len(calls))
	for i := range calls {
		idx = append(idx, i)
	}
	sort.Ints(idx)
	var list []toolCall
	for n, i := range idx {
		call := *calls[i]
		// Some providers (Gemini) omit ids; results still need one to pair with the call.
		if call.ID == "" {
			call.ID = fmt.Sprintf("call_%d_%d", n, len(a.messages))
		}
		if call.Arguments == "" {
			call.Arguments = "{}"
		}
		list = append(list, call)
	}
	return text.String(), list, nil
}

func apiErrorMessage(raw []byte) string {
	var obj struct {
		Error struct{ Message string } `json:"error"`
	}
	if json.Unmarshal(raw, &obj) == nil && obj.Error.Message != "" {
		return obj.Error.Message
	}
	var arr []struct {
		Error struct{ Message string } `json:"error"`
	}
	if json.Unmarshal(raw, &arr) == nil && len(arr) > 0 && arr[0].Error.Message != "" {
		return arr[0].Error.Message
	}
	return truncate(string(raw), 300)
}

func previewArgs(argsJSON string) string {
	var d map[string]any
	json.Unmarshal([]byte(argsJSON), &d)
	for _, k := range []string{"command", "path"} {
		if v, ok := d[k].(string); ok {
			return truncate(v, 100)
		}
	}
	return ""
}
