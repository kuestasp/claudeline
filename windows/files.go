package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Files UI: edit AGENTS.md / CLAUDE.md / memory.md in the user's editor, and show files in the file manager.

// editorCommands: $VISUAL, $EDITOR, then the platform's own editor. Each is tried in turn.
func editorCommands(path string) []*exec.Cmd {
	var cmds []*exec.Cmd
	for _, env := range []string{"VISUAL", "EDITOR"} {
		if e := strings.TrimSpace(os.Getenv(env)); e != "" {
			parts := splitEditor(e)
			cmds = append(cmds, exec.Command(parts[0], append(parts[1:], path)...))
		}
	}
	return append(cmds, defaultEditorCommand(path))
}

// runEditor opens path attached to this console and waits for the editor to close; it returns the
// last error when none of the editors could run.
func runEditor(path string) error {
	var err error
	for _, cmd := range editorCommands(path) {
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
		if err = runIgnoringInterrupt(cmd); err == nil {
			return nil
		}
	}
	return err
}

// openInEditor edits path; when no editor works it says where the file is instead.
func openInEditor(path string) bool {
	if runEditor(path) != nil {
		abs, _ := filepath.Abs(path)
		println2(c("  edit: "+abs, "90"))
		return false
	}
	return true
}

// revealPath shows a file or folder in Finder / File Explorer without waiting for it.
func revealPath(raw string) {
	path := cwd()
	if strings.TrimSpace(raw) != "" {
		path = resolvePath(strings.TrimSpace(raw))
	}
	if _, err := os.Stat(path); err != nil {
		println2(c("  ✗ no such file: "+path, "31"))
		return
	}
	cmd := revealCommand(path)
	if err := cmd.Start(); err != nil {
		println2(c("  ✗ can't open the file manager: "+err.Error(), "31"))
		return
	}
	go cmd.Wait()
}

// editFile creates path with initial when missing, edits it, and reports the reload.
func (r *Repl) editFile(path, initial string) {
	if _, err := os.Stat(path); err != nil {
		os.MkdirAll(filepath.Dir(path), 0o700)
		if err := os.WriteFile(path, []byte(initial), 0o644); err != nil {
			println2(c("  ✗ can't create "+filepath.Base(path)+": "+err.Error(), "31"))
			return
		}
	}
	if !openInEditor(path) {
		return
	}
	// The chat's system message is rebuilt at the start of the next turn; Claude Code reads it each time.
	println2(c("  ✓ "+filepath.Base(path)+" reloaded", "32"))
}

func (r *Repl) memoryCommand(arg string) {
	if arg == "clear" {
		if err := writeMemory(""); err != nil {
			println2(c("  ✗ can't clear memory: "+err.Error(), "31"))
			return
		}
		println2(c("  memory cleared", "90"))
		return
	}
	if arg != "" {
		println2(c("  usage: /memory [clear]", "33"))
		return
	}
	// memory.md is claudeline's own file, so it's created private (0600) like the rest of the config.
	if _, err := os.Stat(memoryPath()); err != nil {
		if writeMemory("") != nil {
			println2(c("  ✗ can't create "+memoryPath(), "31"))
			return
		}
	}
	r.editFile(memoryPath(), "")
}
