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
	"sync"
)

// Agent loop for OpenAI-compatible providers: stream a reply, run its tool calls, send results
// back, repeat until the model answers without calling tools.

type ChatAgent struct {
	Provider     Provider
	Model        string
	tools        *ToolRunner
	messages     []map[string]any
	useResponses bool
	// ContextTokens is what the last reply's usage block reported: what the next request starts from.
	ContextTokens int
	// Turn sums the usage of every API call of the last send; Replied says a reply came back.
	Turn    TurnUsage
	Replied bool
	// pending is the usage block of the call in flight (some servers repeat it per chunk, so it overwrites).
	pending TurnUsage
	// Subs is the usage of the subagents the last send started.
	Subs subUsages
}

const maxSteps = 40

func newChatAgent(p Provider, model string, tools *ToolRunner) *ChatAgent {
	a := &ChatAgent{Provider: p, Model: model, tools: tools, useResponses: p.API == "responses"}
	a.reset()
	return a
}

func (a *ChatAgent) reset() {
	a.messages = []map[string]any{{"role": "system", "content": systemPrompt(a.Provider, a.Model)}}
	a.ContextTokens = 0
}

// refreshSystem rebuilds the system message in place (memory, AGENTS.md, SYSTEM.md or the model may
// have changed) without touching the conversation.
func (a *ChatAgent) refreshSystem() {
	a.messages[0]["content"] = systemPrompt(a.Provider, a.Model)
}

// Tool results the model sees after the user refused a call.
const (
	deniedResult      = "denied by user"
	deniedMessage     = "User denied this command. Do not try again. Stop and ask the user what they meant."
	deniedSkipMessage = "Not run: the user denied an earlier call."
)

// commitUsage adds the finished call's usage to the turn.
func (a *ChatAgent) commitUsage() {
	a.Turn.add(a.pending)
	a.pending = TurnUsage{}
}

func (a *ChatAgent) streamFailed(ctx context.Context, err error) {
	if ctx.Err() != nil {
		println2(c("\n  ⏹ stopped", "33"))
	} else {
		println2(c("\n  ✗ "+a.Provider.Title+": "+friendlyErr(err), "31"))
	}
}

type toolCall struct{ ID, Name, Arguments string }

func (a *ChatAgent) send(ctx context.Context, prompt string) {
	key, ok := apiKey(a.Provider)
	if !ok {
		println2(c("  ✗ "+a.Provider.Title+" not connected — /login "+a.Provider.ID, "31"))
		return
	}
	a.refreshSystem()
	a.Turn, a.Replied, a.Subs.list = TurnUsage{}, false, nil
	start := len(a.messages)
	a.messages = append(a.messages, map[string]any{"role": "user", "content": prompt})

	for step := range maxSteps {
		if ctx.Err() != nil {
			println2(c("\n  ⏹ stopped", "33"))
			return
		}
		text, calls, err := a.stream(ctx, key, false)
		a.commitUsage()
		if err != nil {
			a.streamFailed(ctx, err)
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
		a.Replied = true
		if len(calls) == 0 {
			return
		}
		if a.canRunParallel(calls) {
			a.runParallel(ctx, calls)
			continue
		}
		denied := false
		for _, call := range calls {
			// ctrl-c at an approval prompt cancels the whole reply; the remaining calls still need an answer.
			if a.tools.aborted {
				a.messages = append(a.messages, map[string]any{"role": "tool", "tool_call_id": call.ID, "content": "cancelled by user"})
				continue
			}
			// After a refusal nothing else of this reply runs: a model that retries a denied command is the loop to stop.
			if denied {
				a.messages = append(a.messages, map[string]any{"role": "tool", "tool_call_id": call.ID, "content": deniedSkipMessage})
				continue
			}
			println2(a.callHeader(call))
			result := a.execute(ctx, call)
			if result == deniedResult && !a.tools.aborted {
				result, denied = deniedMessage, true
			}
			a.finishCall(call, result)
		}
		if a.tools.aborted {
			a.tools.aborted = false
			println2(c("\n  ⏹ stopped", "33"))
			return
		}
		if denied {
			a.answerAfterDenial(ctx, key)
			return
		}
	}
	println2(c(fmt.Sprintf("  ✗ stopped after %d tool steps", maxSteps), "33"))
}

// answerAfterDenial makes the one request that follows a refusal: tool_choice none forces a text
// answer (the model asks what the user meant). Tool calls in that reply are ignored.
func (a *ChatAgent) answerAfterDenial(ctx context.Context, key string) {
	println2(c("  ✋ denied — asking the model to check with you", "33"))
	text, _, err := a.stream(ctx, key, true)
	a.commitUsage()
	if err != nil {
		a.streamFailed(ctx, err)
		return
	}
	if text != "" {
		a.messages = append(a.messages, map[string]any{"role": "assistant", "content": text})
	}
}

// retryNotice prints a throttle retry line over the waiting line, then waits again.
func (o *streamOutput) retryNotice(title string) func(string) {
	return func(s string) {
		o.clearWaiting()
		println2(s)
		o.wait(title)
	}
}

// MARK: running tool calls

// callHeader is the "⏺ …" line shown before a call starts.
func (a *ChatAgent) callHeader(call toolCall) string {
	if call.Name == subagentToolName {
		if role, _, ok := subagentArgs(call.Arguments); ok {
			return c("  ⏺ subagent "+role+" · "+subagentModel(a.Provider, a.Model), "38;5;173")
		}
	}
	return c("  ⏺ "+call.Name+" ", "38;5;173") + c(previewArgs(call.Arguments), "90")
}

// finishCall prints the "⎿ …" line and stores the result; /limit-tools caps what the model gets.
func (a *ChatAgent) finishCall(call toolCall, result string) {
	if a.tools.Opts.LimitTools {
		result = limitToolOutput(result)
	}
	first := strings.SplitN(result, "\n", 2)[0]
	println2(c("    ⎿ "+truncate(first, 120), "90"))
	a.messages = append(a.messages, map[string]any{"role": "tool", "tool_call_id": call.ID, "content": result})
}

func (a *ChatAgent) execute(ctx context.Context, call toolCall) string {
	if call.Name == subagentToolName {
		return a.spawnSubagent(ctx, call.Arguments)
	}
	return a.tools.run(ctx, call.Name, call.Arguments)
}

func subagentArgs(argsJSON string) (role, task string, ok bool) {
	var d struct{ Role, Task string }
	if json.Unmarshal([]byte(argsJSON), &d) != nil || strings.TrimSpace(d.Role) == "" || strings.TrimSpace(d.Task) == "" {
		return "", "", false
	}
	return d.Role, d.Task, true
}

// spawnSubagent runs the spawn_subagent tool: no approval, no history, cheaper model.
func (a *ChatAgent) spawnSubagent(ctx context.Context, argsJSON string) string {
	role, task, ok := subagentArgs(argsJSON)
	if !ok {
		return "error: role and task are required"
	}
	res := runSubagent(ctx, a.Provider, a.Model, a.useResponses, a.tools.Opts, role, task)
	a.Subs.add(res.SubUsage)
	return res.Text
}

// canRunParallel: several calls in one reply run at once only when none of them needs approval.
func (a *ChatAgent) canRunParallel(calls []toolCall) bool {
	if len(calls) < 2 {
		return false
	}
	if a.tools.AutoApprove {
		return true
	}
	for _, call := range calls {
		if !noApprovalTools[call.Name] {
			return false
		}
	}
	return true
}

// runParallel prints every call line, runs the calls concurrently, then prints and stores the results in call order.
func (a *ChatAgent) runParallel(ctx context.Context, calls []toolCall) {
	for _, call := range calls {
		println2(a.callHeader(call))
	}
	results := make([]string, len(calls))
	var wg sync.WaitGroup
	for i, call := range calls {
		wg.Add(1)
		go func() {
			defer wg.Done()
			results[i] = a.execute(ctx, call)
		}()
	}
	wg.Wait()
	for i, call := range calls {
		a.finishCall(call, results[i])
	}
}

// streamOutput is the terminal side of a streamed reply: the waiting line, dimmed reasoning, then the answer.
type streamOutput struct{ waiting, thinking, midLine bool }

// wait: some models answer only after a long silent think; say so instead of looking frozen.
func (o *streamOutput) wait(title string) {
	out(c("  ⋯ waiting for "+title+" · ctrl-c stops", "90"))
	o.waiting = true
}

func (o *streamOutput) clearWaiting() {
	if o.waiting {
		out("\r\x1b[2K")
		o.waiting = false
	}
}

func (o *streamOutput) think(s string) {
	o.clearWaiting()
	if !o.thinking {
		out(c("  ✻ thinking ", "2;3"))
		o.thinking = true
	}
	out("\x1b[2;3m" + strings.ReplaceAll(s, "\n", " ") + "\x1b[0m")
	o.midLine = true
}

func (o *streamOutput) text(s string) {
	o.clearWaiting()
	if o.thinking {
		out("\n\n")
		o.thinking = false
	}
	out(s)
	o.midLine = !strings.HasSuffix(s, "\n")
}

func (o *streamOutput) finish() {
	if o.midLine {
		out("\n")
	}
}

// providerRequest is a POST to a provider endpoint with its key and the headers it asks clients to send.
func providerRequest(ctx context.Context, p Provider, path, key string, body map[string]any) *http.Request {
	data, _ := json.Marshal(body)
	req, _ := http.NewRequestWithContext(ctx, "POST", p.apiBase()+"/"+path, bytes.NewReader(data))
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	if p.ID == "openrouter" {
		req.Header.Set("HTTP-Referer", "https://github.com/kuestasp/claudeline")
		req.Header.Set("X-Title", "claudeline")
	}
	return req
}

// stream sends the conversation; noTools sets tool_choice "none" so the model must answer in text.
func (a *ChatAgent) stream(ctx context.Context, key string, noTools bool) (string, []toolCall, error) {
	if a.useResponses {
		return a.streamResponses(ctx, key, noTools)
	}
	body := map[string]any{"model": a.Model, "messages": a.messages, "tools": toolSchemas(), "stream": true}
	if noTools {
		body["tool_choice"] = "none"
	}
	// Without this OpenAI and OpenRouter leave usage out of streamed replies; other servers may reject the field.
	if a.Provider.ID == "openai" || a.Provider.ID == "openrouter" {
		body["stream_options"] = map[string]any{"include_usage": true}
	}
	if a.tools.Opts.Fast {
		applyFast(body, a.Provider, a.Model, false)
	}
	var o streamOutput
	o.wait(a.Provider.Title)
	defer o.clearWaiting()
	resp, err := doProviderRequest(ctx, a.Provider, "chat/completions", key, body, a.tools.Opts.Throttle, o.retryNotice(a.Provider.Title))
	if err != nil {
		return "", nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		if wantsResponsesAPI(resp.StatusCode, raw) {
			o.clearWaiting()
			a.switchToResponses()
			return a.streamResponses(ctx, key, noTools)
		}
		return "", nil, fmt.Errorf("%s returned HTTP %d: %s", a.Provider.Title, resp.StatusCode, apiErrorMessage(raw))
	}
	a.rememberAPI("chat")

	var text strings.Builder
	calls := map[int]*toolCall{}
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
			Usage   *usageBlock               `json:"usage"`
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
		// The usage chunk arrives last, with no choices.
		if ev.Usage != nil {
			a.recordUsage(*ev.Usage)
		}
		if len(ev.Choices) == 0 {
			continue
		}
		d := ev.Choices[0].Delta
		// Reasoning models (GLM, Kimi, DeepSeek) stream their thinking first, sometimes for a minute;
		// show it dimmed so a long think doesn't look like a hang. It isn't sent back as context.
		if think := d.ReasoningContent + d.Reasoning; think != "" {
			o.think(think)
		}
		if d.Content != "" {
			o.text(d.Content)
			text.WriteString(d.Content)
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
	o.finish()
	idx := make([]int, 0, len(calls))
	for i := range calls {
		idx = append(idx, i)
	}
	sort.Ints(idx)
	var list []toolCall
	for _, i := range idx {
		list = append(list, *calls[i])
	}
	return text.String(), a.completeCalls(list), nil
}

// streamResponses sends the same conversation to /responses: input items, system prompt as instructions.
func (a *ChatAgent) streamResponses(ctx context.Context, key string, noTools bool) (string, []toolCall, error) {
	instructions, input := responsesInput(a.messages)
	body := map[string]any{"model": a.Model, "input": input, "tools": responsesToolSchemas(toolSchemas()), "stream": true}
	if noTools {
		body["tool_choice"] = "none"
	}
	if instructions != "" {
		body["instructions"] = instructions
	}
	if a.tools.Opts.Fast {
		applyFast(body, a.Provider, a.Model, true)
	}
	var o streamOutput
	o.wait(a.Provider.Title)
	defer o.clearWaiting()
	resp, err := doProviderRequest(ctx, a.Provider, "responses", key, body, a.tools.Opts.Throttle, o.retryNotice(a.Provider.Title))
	if err != nil {
		return "", nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return "", nil, fmt.Errorf("%s /responses returned HTTP %d: %s", a.Provider.Title, resp.StatusCode, apiErrorMessage(raw))
	}

	var text strings.Builder
	var calls []toolCall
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
			Type    string `json:"type"`
			Delta   string `json:"delta"`
			Message string `json:"message"`
			Item    struct {
				Type      string `json:"type"`
				CallID    string `json:"call_id"`
				Name      string `json:"name"`
				Arguments string `json:"arguments"`
			} `json:"item"`
			Response struct {
				Usage *usageBlock               `json:"usage"`
				Error *struct{ Message string } `json:"error"`
			} `json:"response"`
			Error *struct{ Message string } `json:"error"`
		}
		if json.Unmarshal([]byte(payload), &ev) != nil {
			continue
		}
		switch ev.Type {
		case "response.output_text.delta":
			if ev.Delta != "" {
				o.text(ev.Delta)
				text.WriteString(ev.Delta)
			}
		case "response.reasoning_text.delta", "response.reasoning_summary_text.delta":
			if ev.Delta != "" {
				o.think(ev.Delta)
			}
		case "response.output_item.done":
			// Arguments stream in pieces too, but the finished item carries them whole.
			if ev.Item.Type == "function_call" {
				calls = append(calls, toolCall{ID: ev.Item.CallID, Name: ev.Item.Name, Arguments: ev.Item.Arguments})
			}
		case "response.completed", "response.incomplete":
			if ev.Response.Usage != nil {
				a.recordUsage(*ev.Response.Usage)
			}
		case "response.failed":
			msg := "response failed"
			if ev.Response.Error != nil {
				msg = ev.Response.Error.Message
			}
			return "", nil, fmt.Errorf("%s", msg)
		case "error":
			msg := ev.Message
			if msg == "" && ev.Error != nil {
				msg = ev.Error.Message
			}
			if msg == "" {
				msg = "stream error"
			}
			return "", nil, fmt.Errorf("%s", msg)
		}
	}
	if err := sc.Err(); err != nil && ctx.Err() == nil {
		return "", nil, err
	}
	if ctx.Err() != nil {
		return "", nil, ctx.Err()
	}
	o.finish()
	return text.String(), a.completeCalls(calls), nil
}

// rememberAPI saves which API a custom endpoint answered on, once, so the next session starts there.
func (a *ChatAgent) rememberAPI(api string) {
	if a.Provider.Custom && a.Provider.API == "" {
		a.Provider.API = api
		setCustomProviderAPI(a.Provider.ID, api)
	}
}

func (a *ChatAgent) switchToResponses() {
	a.useResponses = true
	if a.Provider.Custom {
		a.Provider.API = "responses"
		setCustomProviderAPI(a.Provider.ID, "responses")
	}
	println2(c("  ↻ "+a.Provider.Title+" wants the Responses API — using /responses", "90"))
}

// usageBlock: chat completions name the fields prompt/completion, the Responses API input/output.
type usageBlock struct {
	PromptTokens        int `json:"prompt_tokens"`
	CompletionTokens    int `json:"completion_tokens"`
	InputTokens         int `json:"input_tokens"`
	OutputTokens        int `json:"output_tokens"`
	TotalTokens         int `json:"total_tokens"`
	PromptTokensDetails struct {
		CachedTokens int `json:"cached_tokens"`
	} `json:"prompt_tokens_details"`
	InputTokensDetails struct {
		CachedTokens int `json:"cached_tokens"`
	} `json:"input_tokens_details"`
}

func (a *ChatAgent) recordUsage(u usageBlock) {
	a.pending = TurnUsage{
		In:        u.PromptTokens + u.InputTokens,
		Out:       u.CompletionTokens + u.OutputTokens,
		CacheRead: u.PromptTokensDetails.CachedTokens + u.InputTokensDetails.CachedTokens,
	}
	n := u.TotalTokens
	if n == 0 {
		n = u.PromptTokens + u.CompletionTokens + u.InputTokens + u.OutputTokens
	}
	if n > 0 {
		a.ContextTokens = n
	}
}

// completeCalls: some providers (Gemini) omit ids; results still need one to pair with the call.
func (a *ChatAgent) completeCalls(calls []toolCall) []toolCall {
	for n := range calls {
		if calls[n].ID == "" {
			calls[n].ID = fmt.Sprintf("call_%d_%d", n, len(a.messages))
		}
		if calls[n].Arguments == "" {
			calls[n].Arguments = "{}"
		}
	}
	return calls
}

// MARK: Responses API

// wantsResponsesAPI: a 400/403/404 whose body points at the Responses API — /chat/completions won't work here.
func wantsResponsesAPI(code int, body []byte) bool {
	return (code == 400 || code == 403 || code == 404) && bytes.Contains(bytes.ToLower(body), []byte("responses"))
}

// responsesInput turns chat messages into Responses input items; system messages become instructions.
func responsesInput(messages []map[string]any) (string, []map[string]any) {
	var instructions []string
	var input []map[string]any
	for _, m := range messages {
		content, _ := m["content"].(string)
		switch m["role"] {
		case "system":
			instructions = append(instructions, content)
		case "tool":
			id, _ := m["tool_call_id"].(string)
			input = append(input, map[string]any{"type": "function_call_output", "call_id": id, "output": content})
		case "assistant":
			if content != "" {
				input = append(input, map[string]any{"role": "assistant", "content": content})
			}
			calls, _ := m["tool_calls"].([]map[string]any)
			for _, tc := range calls {
				fn, _ := tc["function"].(map[string]any)
				args, _ := fn["arguments"].(string)
				if args == "" {
					args = "{}"
				}
				input = append(input, map[string]any{"type": "function_call", "call_id": tc["id"], "name": fn["name"], "arguments": args})
			}
		default:
			input = append(input, map[string]any{"role": "user", "content": content})
		}
	}
	return strings.Join(instructions, "\n\n"), input
}

// responsesToolSchemas: the Responses API takes function tools flat, without the nested "function" object.
func responsesToolSchemas(chat []map[string]any) []map[string]any {
	var flat []map[string]any
	for _, t := range chat {
		fn, ok := t["function"].(map[string]any)
		if !ok {
			continue
		}
		f := map[string]any{"type": "function"}
		for k, v := range fn {
			f[k] = v
		}
		flat = append(flat, f)
	}
	return flat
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
