package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// memory.md: facts claudeline keeps across sessions, injected into the system prompt.
// Layout: "- fact" lines on top, then "## Session <date>" sections. Capped at memoryMaxBytes so it
// can't grow into the context window.

const (
	memoryMaxBytes   = 4096
	memoryMaxSession = 5
	sessionHeader    = "## Session "
)

func memoryPath() string { return filepath.Join(configDir(), "memory.md") }

func loadMemory() string {
	data, err := os.ReadFile(memoryPath())
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

var (
	skKeyRE   = regexp.MustCompile(`sk-[A-Za-z0-9_-]{20,}`)
	bearerRE  = regexp.MustCompile(`Bearer \S+`)
	newlineRE = regexp.MustCompile(`\r\n|\r|\n`)
)

// redactSecrets keeps API keys and bearer tokens out of a file that is sent to the model on every turn.
func redactSecrets(s string) (string, bool) {
	r := skKeyRE.ReplaceAllString(s, "[redacted]")
	r = bearerRE.ReplaceAllString(r, "Bearer [redacted]")
	return r, r != s
}

type memorySession struct {
	header string
	body   []string
}

func splitMemory(text string) (preamble []string, sessions []memorySession) {
	for _, line := range strings.Split(strings.TrimSpace(text), "\n") {
		line = strings.TrimRight(line, " \t\r")
		switch {
		case strings.HasPrefix(line, sessionHeader):
			sessions = append(sessions, memorySession{header: line})
		case len(sessions) > 0:
			if line != "" {
				last := &sessions[len(sessions)-1]
				last.body = append(last.body, line)
			}
		default:
			preamble = append(preamble, line)
		}
	}
	for len(preamble) > 0 && preamble[len(preamble)-1] == "" {
		preamble = preamble[:len(preamble)-1]
	}
	return
}

func joinMemory(preamble []string, sessions []memorySession) string {
	var lines []string
	lines = append(lines, preamble...)
	for _, s := range sessions {
		if len(lines) > 0 {
			lines = append(lines, "")
		}
		lines = append(lines, s.header)
		lines = append(lines, s.body...)
	}
	if len(lines) == 0 {
		return ""
	}
	return strings.Join(lines, "\n") + "\n"
}

// trimMemory enforces the caps without ever cutting a line: at most the last 5 sessions, then the
// oldest "- " facts go first, then older sessions, then any other leftover top lines.
func trimMemory(text string) string {
	preamble, sessions := splitMemory(text)
	if len(sessions) > memoryMaxSession {
		sessions = sessions[len(sessions)-memoryMaxSession:]
	}
	for len(joinMemory(preamble, sessions)) > memoryMaxBytes {
		dropped := false
		for i, l := range preamble {
			if strings.HasPrefix(l, "- ") {
				preamble = append(preamble[:i:i], preamble[i+1:]...)
				dropped = true
				break
			}
		}
		if !dropped && len(sessions) > 0 {
			sessions = sessions[1:]
			dropped = true
		}
		if !dropped && len(preamble) > 0 {
			preamble = preamble[1:]
			dropped = true
		}
		if !dropped {
			break
		}
	}
	return joinMemory(preamble, sessions)
}

func writeMemory(text string) error {
	os.MkdirAll(configDir(), 0o700)
	return writeFileAtomic(memoryPath(), []byte(text), 0o600)
}

// appendMemory adds "- <fact>" (one line, secrets redacted). Returns whether a secret was removed;
// ok=false when there was nothing to save or the file couldn't be written.
func appendMemory(fact string) (redacted, ok bool) {
	fact = strings.TrimSpace(newlineRE.ReplaceAllString(fact, " "))
	if fact == "" {
		return false, false
	}
	fact, redacted = redactSecrets(fact)
	preamble, sessions := splitMemory(loadMemory())
	preamble = append(preamble, "- "+fact)
	return redacted, writeMemory(trimMemory(joinMemory(preamble, sessions))) == nil
}

// appendSessionSummary stores a filtered summary as "## Session <date>", keeping the last 5 sessions.
// claudeline has no conversation compaction yet; this is the hook for whatever summarises a session.
func appendSessionSummary(date, text string) bool {
	text, _ = redactSecrets(text)
	var body []string
	for _, l := range strings.Split(newlineRE.ReplaceAllString(text, "\n"), "\n") {
		if l = strings.TrimSpace(l); l != "" {
			body = append(body, l)
		}
	}
	if len(body) == 0 {
		return false
	}
	preamble, sessions := splitMemory(loadMemory())
	sessions = append(sessions, memorySession{sessionHeader + date, body})
	return writeMemory(trimMemory(joinMemory(preamble, sessions))) == nil
}

// rememberFact saves a fact and tells the user; used by /remember, "remember …" messages and the remember tool.
func rememberFact(fact string) bool {
	redacted, ok := appendMemory(fact)
	if !ok {
		println2(c("  ✗ nothing saved to memory", "31"))
		return false
	}
	line := c("  ✓ remembered", "32")
	if redacted {
		line += c(" (secret redacted)", "33")
	}
	println2(line)
	return true
}

// memoryFactFromMessage: "remember …", "remember: …", "remember that …" (any case) → the fact.
func memoryFactFromMessage(input string) (string, bool) {
	lower := strings.ToLower(input)
	for _, prefix := range []string{"remember that ", "remember: ", "remember:", "remember "} {
		if strings.HasPrefix(lower, prefix) {
			fact := strings.TrimSpace(input[len(prefix):])
			return fact, fact != ""
		}
	}
	return "", false
}
