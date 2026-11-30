package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// The REPL prompt: powerline blocks (provider, model, git, cwd, tokens, cost, latency) from prompt.json.
// prompt.go is the PowerShell prompt; this is the one inside claudeline.

var defaultPromptSegments = []string{"provider", "model", "git", "cwd", "tokens", "cost", "latency"}

type PromptConfig struct {
	Segments []string
	Minimal  bool
}

func promptConfigPath() string { return filepath.Join(configDir(), "prompt.json") }

// tokenColors: the tokens segment turns yellow from 50% of the context window and red above 85%;
// 240 gray when the window is unknown.
func tokenColors(used, window int) (bg, fg int) {
	switch {
	case window <= 0:
		return 240, 255
	case used*100 > 85*window:
		return 160, 255
	case used*100 >= 50*window:
		return 178, 16
	}
	return 28, 16
}

// loadPromptConfig: a missing file, a missing field or malformed JSON gives the defaults;
// unknown segment names are dropped.
func loadPromptConfig() PromptConfig {
	cfg := PromptConfig{Segments: defaultPromptSegments}
	data, err := os.ReadFile(promptConfigPath())
	if err != nil {
		return cfg
	}
	var raw struct {
		Segments *[]string `json:"segments"`
		Minimal  bool      `json:"minimal"`
	}
	if json.Unmarshal(data, &raw) != nil {
		return cfg
	}
	cfg.Minimal = raw.Minimal
	if raw.Segments != nil {
		cfg.Segments = nil
		for _, name := range *raw.Segments {
			if contains(defaultPromptSegments, name) {
				cfg.Segments = append(cfg.Segments, name)
			}
		}
	}
	return cfg
}

// cwdLabel: "~" for home, "~/a" one level below it, otherwise the last two path components.
func cwdLabel(p string) string {
	home, _ := os.UserHomeDir()
	if home != "" && samePath(p, home) {
		return "~"
	}
	if home != "" && len(p) > len(home) && strings.EqualFold(p[:len(home)], home) && os.IsPathSeparator(p[len(home)]) {
		rel := strings.FieldsFunc(p[len(home)+1:], func(r rune) bool { return r == '/' || r == '\\' })
		if len(rel) == 1 {
			return "~/" + rel[0]
		}
		return strings.Join(rel[len(rel)-2:], "/")
	}
	parts := strings.FieldsFunc(filepath.ToSlash(p), func(r rune) bool { return r == '/' })
	switch {
	case len(parts) == 0:
		return p
	case len(parts) == 1:
		return parts[0]
	}
	return strings.Join(parts[len(parts)-2:], "/")
}

// refreshGit re-reads the branch for the prompt. Called at startup, after each turn, after shell
// tools and folder changes: never per keystroke.
func (r *Repl) refreshGit() {
	r.git, r.inGit = gitStatus(cwd())
}

// promptSegments: the blocks that have content, in the configured order.
func (r *Repl) promptSegments() []segment {
	if r.minimal {
		return []segment{{238, 252, r.model}}
	}
	used, window := 0, 0
	if r.provider.ID == "claude" {
		used, window = r.claude.ContextTokens, r.claude.ContextWindow
	} else if r.chat != nil {
		used, window = r.chat.ContextTokens, contextWindow(r.provider, r.model)
	}
	var segs []segment
	for _, name := range r.promptCfg.Segments {
		switch name {
		case "provider":
			segs = append(segs, segment{173, 16, "✻ " + r.provider.ID})
		case "model":
			segs = append(segs, segment{238, 252, r.model})
		case "git":
			if r.inGit {
				s := segment{70, 16, r.git.branch}
				if r.git.dirty {
					s = segment{214, 16, r.git.branch + "*"}
				}
				segs = append(segs, s)
			}
		case "cwd":
			segs = append(segs, segment{31, 255, cwdLabel(cwd())})
		case "tokens":
			if used <= 0 {
				continue
			}
			bgc, fgc := tokenColors(used, window)
			segs = append(segs, segment{bgc, fgc, formatTokens(used) + " tk"})
		case "cost":
			if !r.replied {
				continue
			}
			text := "$?"
			if r.costKnown {
				text = fmt.Sprintf("$%.4f", r.sessionCostUSD)
			}
			segs = append(segs, segment{237, 250, text})
		case "latency":
			if r.replied {
				segs = append(segs, segment{236, 245, fmt.Sprintf("%.1fs", r.lastLatency.Seconds())})
			}
		}
	}
	if r.yolo {
		segs = append(segs, segment{124, 255, "yolo"})
	}
	return segs
}

// renderReplPrompt draws the blocks with powerline separators, or plain colored blocks with
// CLAUDELINE_ASCII=1 (fonts without the glyphs).
func renderReplPrompt(segs []segment, ascii bool) string {
	var b strings.Builder
	for i, s := range segs {
		if !ascii && i > 0 {
			b.WriteString(c("\ue0b0", fmt.Sprintf("38;5;%d;48;5;%d", segs[i-1].bg, s.bg)))
		}
		b.WriteString(c(" "+s.text+" ", fmt.Sprintf("48;5;%d;38;5;%d", s.bg, s.fg)))
	}
	if ascii {
		return b.String() + " > "
	}
	if len(segs) > 0 {
		b.WriteString(c("\ue0b0", fmt.Sprintf("38;5;%d;49", segs[len(segs)-1].bg)))
	}
	return b.String() + c(" ❯ ", "1;38;5;173")
}

func (r *Repl) promptLine() string {
	return renderReplPrompt(r.promptSegments(), os.Getenv("CLAUDELINE_ASCII") == "1")
}

// recordTurn folds one finished turn into the session totals and today's stats.json.
func (r *Repl) recordTurn(u TurnUsage, cost float64, priced bool, took time.Duration) {
	r.replied = true
	r.lastLatency = took
	r.lastTurnCostUSD = 0
	r.addUsage(u, cost, priced)
}

// addUsage adds one priced (or unpriced) amount of usage to the session and stats.json:
// a turn, or a subagent run priced with the subagent's model.
func (r *Repl) addUsage(u TurnUsage, cost float64, priced bool) {
	if u.zero() {
		return
	}
	r.sessionIn += u.In
	r.sessionOut += u.Out
	r.cacheRead += u.CacheRead
	r.cacheWrite += u.CacheWrite
	if priced {
		r.sessionCostUSD += cost
		r.lastTurnCostUSD += cost
	} else {
		r.costKnown = false
	}
	recordStats(time.Now(), u, cost, priced)
}

func (r *Repl) printStats() {
	for _, l := range statsLines(time.Now()) {
		println2(l)
	}
}
