package main

import (
	"regexp"
	"strings"
)

// The system prompt for every provider, built from small sections so the Swift and Go builds
// send the same text. (prompt.go is the PowerShell prompt, unrelated.)

const ambiguityRule = "If the user's input is ambiguous, gibberish, or unclear, ask ONE clarifying question. Do not use bash or other tools to guess what they meant."

const denialRule = "If a tool call is denied by the user, halt the turn immediately and ask for guidance."

func basePrompt() string {
	return "You are a coding agent in the user's terminal on " + platformName + ". Working directory: " + cwd() + "\n" +
		"Do what the user asks, directly. Use the tools to inspect and change files and run commands; don't guess file contents. Prefer edit_file for small changes. Keep answers short and concrete.\n" +
		ambiguityRule + " " + denialRule
}

var idSegmentRE = regexp.MustCompile(`[^a-z0-9]+`)

// Model ids that think out loud first (reasoning streams to the user dimmed).
var reasoningSegments = map[string]bool{"o1": true, "o3": true, "o4": true, "r1": true, "reasoner": true, "thinking": true, "qwq": true, "glm": true}

func isReasoningModel(model string) bool {
	for _, seg := range idSegmentRE.Split(strings.ToLower(model), -1) {
		if reasoningSegments[seg] {
			return true
		}
	}
	return false
}

// registerLines: how each provider's models should phrase answers.
func registerLines(p Provider, model string) []string {
	if p.ID == "claude" {
		return []string{"Be a terse pair programmer."}
	}
	var lines []string
	if p.ID == "openai" {
		lines = append(lines, "When a choice is obvious, pick the obvious option and say which.")
	}
	if isReasoningModel(model) {
		lines = append(lines, "Your reasoning streams to the user first, dimmed; keep it brief and put the answer after it.")
	}
	return lines
}

// promptTail: memory, project instructions, then the user's own SYSTEM.md last so it has the final word.
// Claude Code loads CLAUDE.md itself, so it's only added for the other providers.
func promptTail(includeClaudeMd bool) []string {
	var parts []string
	if m := loadMemory(); m != "" {
		parts = append(parts, "# Memory (keep across sessions)\n\n"+m)
	}
	if p := projectContextPrompt(includeClaudeMd); p != "" {
		parts = append(parts, "# Project instructions (AGENTS.md / CLAUDE.md)\n\n"+p)
	}
	if u := userSystemPrompt(); u != "" {
		parts = append(parts, u)
	}
	return parts
}

// systemPrompt is the full system message for the API providers.
func systemPrompt(p Provider, model string) string {
	parts := []string{basePrompt()}
	if lines := registerLines(p, model); len(lines) > 0 {
		parts = append(parts, strings.Join(lines, "\n"))
	}
	return strings.Join(append(parts, promptTail(true)...), "\n\n")
}

// claudeAppendPrompt goes to Claude Code via --append-system-prompt-file; it has its own base prompt.
func claudeAppendPrompt() string {
	parts := []string{ambiguityRule, strings.Join(registerLines(pClaude, ""), "\n")}
	return strings.Join(append(parts, promptTail(false)...), "\n\n")
}
