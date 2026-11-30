package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Coding tools for the API providers (Claude Code brings its own).

func toolSchemas() []map[string]any {
	str := func(d string) map[string]any { return map[string]any{"type": "string", "description": d} }
	num := func(d string) map[string]any { return map[string]any{"type": "integer", "description": d} }
	tool := func(name, desc string, props map[string]any, required []string) map[string]any {
		return map[string]any{"type": "function", "function": map[string]any{
			"name": name, "description": desc,
			"parameters": map[string]any{"type": "object", "properties": props, "required": required},
		}}
	}
	return []map[string]any{
		tool("read_file", "Read a text file. Returns numbered lines.", map[string]any{
			"path":   str("File path, relative to the working directory or absolute"),
			"offset": num("First line to return, 1-based (default 1)"), "limit": num("Maximum lines to return (default 2000)"),
		}, []string{"path"}),
		tool("write_file", "Create or overwrite a file with the given content.", map[string]any{
			"path": str("File path"), "content": str("Full file content"),
		}, []string{"path", "content"}),
		tool("edit_file", "Replace one exact, unique occurrence of old_text with new_text in a file.", map[string]any{
			"path": str("File path"), "old_text": str("Exact text to replace; must occur exactly once"), "new_text": str("Replacement text"),
		}, []string{"path", "old_text", "new_text"}),
		tool("list_dir", "List a directory's entries (directories end with /).", map[string]any{
			"path": str("Directory path (default .)"),
		}, []string{}),
		tool(shellToolName, shellToolDescription, map[string]any{"command": str("Command to run")}, []string{"command"}),
		tool("remember", "Save a short fact about the user or project to keep across sessions.", map[string]any{
			"fact": str("The fact, in one line"),
		}, []string{"fact"}),
		tool(subagentToolName, "Hand a self-contained task to a subagent on a faster, cheaper model. It gets only the task (no conversation history, no tools) and returns its answer.", map[string]any{
			"role": str("What the subagent is, e.g. reviewer or summarizer"), "task": str("The complete task, with everything it needs"),
		}, []string{"role", "task"}),
	}
}

type ToolRunner struct {
	AutoApprove   bool
	alwaysAllowed map[string]bool
	ask           func(question string) (answer string, interrupted bool) // reads one answer line from the user
	// aborted is set when the user pressed ctrl-c at an approval prompt: the reply is cancelled.
	aborted bool
	// afterShell runs after every shell command (the prompt's git status can have changed).
	afterShell func()
	// Opts are the session's /fast, /throttle and /limit-tools settings.
	Opts SessionOpts
	// mu serializes what parallel calls must not do at once: the git refresh and memory appends.
	mu sync.Mutex
}

func newToolRunner(auto bool, ask func(string) (string, bool)) *ToolRunner {
	return &ToolRunner{AutoApprove: auto, alwaysAllowed: map[string]bool{}, ask: ask}
}

func resolvePath(p string) string {
	if strings.HasPrefix(p, "~") {
		home, _ := os.UserHomeDir()
		p = filepath.Join(home, p[1:])
	}
	if filepath.IsAbs(p) {
		return p
	}
	return filepath.Join(cwd(), p)
}

func (t *ToolRunner) approve(tool, summary string) bool {
	if t.AutoApprove || t.alwaysAllowed[tool] {
		return true
	}
	println2(c("  ? allow "+tool+": ", "33") + summary)
	answer, interrupted := t.ask(c("    [y]es  [n]o  [a]lways for "+tool+" > ", "33"))
	if interrupted {
		t.aborted = true
		return false
	}
	switch strings.ToLower(strings.TrimSpace(answer)) {
	case "y", "yes":
		return true
	case "a", "always":
		t.alwaysAllowed[tool] = true
		return true
	}
	return false
}

func (t *ToolRunner) run(ctx context.Context, name, argsJSON string) string {
	var args map[string]any
	if json.Unmarshal([]byte(argsJSON), &args) != nil {
		return "error: arguments were not valid JSON: " + truncate(argsJSON, 200)
	}
	str := func(k string) (string, bool) { v, ok := args[k].(string); return v, ok }
	switch name {
	case "read_file":
		path, ok := str("path")
		if !ok {
			return "error: path is required"
		}
		data, err := os.ReadFile(resolvePath(path))
		if err != nil {
			return "error: cannot read " + path
		}
		lines := strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n")
		start, limit := 1, 2000
		if v, ok := args["offset"].(float64); ok && v >= 1 {
			start = int(v)
		}
		if v, ok := args["limit"].(float64); ok && v >= 1 && v < 2000 {
			limit = int(v)
		}
		if start > len(lines) {
			return fmt.Sprintf("error: %s has only %d lines", path, len(lines))
		}
		end := start + limit - 1
		if end > len(lines) {
			end = len(lines)
		}
		var b strings.Builder
		for i := start; i <= end; i++ {
			fmt.Fprintf(&b, "%d\t%s\n", i, lines[i-1])
		}
		if end < len(lines) {
			fmt.Fprintf(&b, "… %d more lines (use offset %d)", len(lines)-end, end+1)
		}
		return strings.TrimRight(b.String(), "\n")
	case "write_file":
		path, ok1 := str("path")
		content, ok2 := str("content")
		if !ok1 || !ok2 {
			return "error: path and content are required"
		}
		full := resolvePath(path)
		verb := "create"
		if _, err := os.Stat(full); err == nil {
			verb = "overwrite"
		}
		if !t.approve("write_file", fmt.Sprintf("%s %s (%d lines)", verb, path, strings.Count(content, "\n")+1)) {
			return deniedResult
		}
		os.MkdirAll(filepath.Dir(full), 0o755)
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			return "error: " + err.Error()
		}
		return "wrote " + path
	case "edit_file":
		path, _ := str("path")
		old, _ := str("old_text")
		repl, ok := str("new_text")
		if path == "" || old == "" || !ok {
			return "error: path, old_text (non-empty) and new_text are required"
		}
		full := resolvePath(path)
		data, err := os.ReadFile(full)
		if err != nil {
			return "error: cannot read " + path
		}
		text := string(data)
		// Files with Windows line endings: match the model's \n text against \r\n content.
		crlf := strings.Contains(text, "\r\n") && !strings.Contains(old, "\r\n")
		if crlf {
			old = strings.ReplaceAll(old, "\n", "\r\n")
			repl = strings.ReplaceAll(repl, "\n", "\r\n")
		}
		if n := strings.Count(text, old); n != 1 {
			return fmt.Sprintf("error: old_text occurs %d times in %s; it must occur exactly once", n, path)
		}
		summary := fmt.Sprintf("%s  %s %s", path, c(fmt.Sprintf("-%d", strings.Count(old, "\n")+1), "31"), c(fmt.Sprintf("+%d", strings.Count(repl, "\n")+1), "32"))
		if !t.approve("edit_file", summary) {
			return deniedResult
		}
		if err := os.WriteFile(full, []byte(strings.Replace(text, old, repl, 1)), 0o644); err != nil {
			return "error: " + err.Error()
		}
		return "edited " + path
	case "list_dir":
		path, _ := str("path")
		if path == "" {
			path = "."
		}
		entries, err := os.ReadDir(resolvePath(path))
		if err != nil {
			return "error: cannot list " + path
		}
		var names []string
		for _, e := range entries {
			n := e.Name()
			if e.IsDir() {
				n += "/"
			}
			names = append(names, n)
		}
		sort.Strings(names)
		return strings.Join(names, "\n")
	case shellToolName:
		command, ok := str("command")
		if !ok {
			return "error: command is required"
		}
		if !t.approve(shellToolName, c(command, "1")) {
			return deniedResult
		}
		ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
		defer cancel()
		cmd := shellCommand(command)
		cmd.Dir = cwd()
		var buf bytes.Buffer
		cmd.Stdout, cmd.Stderr = &buf, &buf
		// A grandchild (npm run dev …) can keep the output pipe open after the shell is killed.
		cmd.WaitDelay = 2 * time.Second
		if err := cmd.Start(); err != nil {
			return "error: " + err.Error()
		}
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()
		var err error
		killed := ""
		select {
		case err = <-done:
		case <-ctx.Done():
			killProcessTree(cmd)
			err = <-done
			killed = ", stopped (timeout or ctrl-c)"
		}
		outText := buf.String()
		if r := []rune(outText); len(r) > 30000 {
			outText = string(r[:15000]) + "\n… [truncated] …\n" + string(r[len(r)-15000:])
		}
		code := 0
		if cmd.ProcessState != nil {
			code = cmd.ProcessState.ExitCode()
		} else if err != nil {
			code = -1
		}
		if t.afterShell != nil {
			t.mu.Lock()
			t.afterShell()
			t.mu.Unlock()
		}
		return fmt.Sprintf("%s\n[exit %d%s]", outText, code, killed)
	case "remember":
		// No approval prompt: a one-line note in claudeline's own memory file changes nothing outside it.
		fact, _ := str("fact")
		if strings.TrimSpace(fact) == "" {
			return "error: fact is required"
		}
		t.mu.Lock()
		saved := rememberFact(fact)
		t.mu.Unlock()
		if !saved {
			return "error: could not save to memory"
		}
		return "remembered"
	}
	return "error: unknown tool " + name
}
