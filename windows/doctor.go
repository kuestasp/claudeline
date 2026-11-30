package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// /doctor: one line per connected provider. A DNS failure, a missing key or a gateway that
// rejects claudeline shows up in seconds, with the server's own error text.

type doctorLine struct {
	ok     bool
	detail string
}

func runDoctor(ctx context.Context, modelFor func(Provider) string) {
	var providers []Provider
	for _, p := range allProviders() {
		if isConnected(p) {
			providers = append(providers, p)
		}
	}
	if len(providers) == 0 {
		println2(c("  nothing connected — /connect", "33"))
		return
	}
	lines := make([]doctorLine, len(providers))
	var wg sync.WaitGroup
	for i, p := range providers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			lines[i] = doctorCheck(ctx, p, modelFor(p))
		}()
	}
	wg.Wait()
	if ctx.Err() != nil {
		println2(c("  cancelled", "90"))
		return
	}
	problems := 0
	for i, p := range providers {
		mark, color := c("✓", "32"), "90"
		if !lines[i].ok {
			mark, color = c("✗", "31"), "31"
			problems++
		}
		println2("  " + mark + " " + padRight(p.ID, 11) + " " + c(lines[i].detail, color))
	}
	switch problems {
	case 0:
		println2(c("  all good", "32"))
	case 1:
		println2(c("  1 problem", "31"))
	default:
		println2(c(fmt.Sprintf("  %d problems", problems), "31"))
	}
}

// doctorCheck checks in order and stops at the first failure; later steps can't pass without the earlier ones.
func doctorCheck(ctx context.Context, p Provider, model string) doctorLine {
	if p.ID == "claude" {
		if _, ok := findClaude(); !ok {
			return doctorLine{false, "Claude Code not installed"}
		}
		if e := dnsError(ctx, "api.anthropic.com"); e != "" {
			return doctorLine{false, "dns api.anthropic.com: " + e}
		}
		if !claudeLoggedIn(true) {
			return doctorLine{false, "dns ✓ · not signed in — /login claude"}
		}
		return doctorLine{true, "dns · login"}
	}
	u, err := url.Parse(p.apiBase())
	if err != nil || u.Hostname() == "" {
		return doctorLine{false, "no API URL"}
	}
	if e := dnsError(ctx, u.Hostname()); e != "" {
		return doctorLine{false, "dns " + u.Hostname() + ": " + e}
	}
	key, ok := apiKey(p)
	if !ok {
		return doctorLine{false, "dns ✓ · no key — /connect"}
	}
	steps := []string{"dns", "key"}
	if _, err := fetchModelIDs(ctx, p, key); err != nil {
		// Endpoints added with a hand-typed model list never had /models; that's not a fault.
		var me *modelsError
		if !errors.As(err, &me) || !me.missing || len(p.Pinned) == 0 {
			return doctorLine{false, strings.Join(steps, " · ") + " ✓ · " + err.Error()}
		}
		steps = append(steps, "hand-typed, skipped")
	} else {
		steps = append(steps, "/models")
	}
	if model == "" {
		return doctorLine{false, strings.Join(steps, " · ") + " ✓ · no model set — /model"}
	}
	api, err := probeCompletion(ctx, p, key, model)
	if err != nil {
		return doctorLine{false, strings.Join(steps, " · ") + " ✓ · " + friendlyErr(err)}
	}
	return doctorLine{true, strings.Join(append(steps, model+" via "+api), " · ")}
}

// dnsError is "" when the host resolves, else the resolver's message (SERVFAIL shows up here, not as an HTTP error).
func dnsError(ctx context.Context, host string) string {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if _, err := net.DefaultResolver.LookupHost(ctx, host); err != nil {
		var dns *net.DNSError
		if errors.As(err, &dns) {
			return dns.Err
		}
		return err.Error()
	}
	return ""
}

// probeCompletion sends the smallest real completion; returns which API answered ("chat" or "responses").
func probeCompletion(ctx context.Context, p Provider, key, model string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	post := func(path string, body map[string]any) (int, []byte, error) {
		resp, err := http.DefaultClient.Do(providerRequest(ctx, p, path, key, body))
		if err != nil {
			return 0, nil, err
		}
		defer resp.Body.Close()
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 2000))
		return resp.StatusCode, raw, nil
	}
	if p.API != "responses" {
		messages := []map[string]any{{"role": "user", "content": "ping"}}
		code, raw, err := post("chat/completions", map[string]any{"model": model, "messages": messages, "max_tokens": 4})
		// OpenAI's reasoning models refuse max_tokens and name the replacement in the error.
		if err == nil && code == 400 && strings.Contains(string(raw), "max_completion_tokens") {
			code, raw, err = post("chat/completions", map[string]any{"model": model, "messages": messages, "max_completion_tokens": 4})
		}
		if err != nil {
			return "", err
		}
		if code == 200 {
			if p.Custom && p.API == "" {
				setCustomProviderAPI(p.ID, "chat")
			}
			return "chat", nil
		}
		if !wantsResponsesAPI(code, raw) {
			return "", fmt.Errorf("%s chat/completions HTTP %d: %s", p.Title, code, apiErrorMessage(raw))
		}
	}
	// 16 is the Responses API's minimum for max_output_tokens.
	code, raw, err := post("responses", map[string]any{"model": model, "input": "ping", "max_output_tokens": 16})
	if err != nil {
		return "", err
	}
	if code != 200 {
		return "", fmt.Errorf("%s responses HTTP %d: %s", p.Title, code, apiErrorMessage(raw))
	}
	if p.Custom {
		setCustomProviderAPI(p.ID, "responses")
	}
	return "responses", nil
}
