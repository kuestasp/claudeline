package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// Settings, saved projects, the user's SYSTEM.md and per-folder instruction files.
// Everything lives in configDir(): %APPDATA%\claudeline on Windows.

type SavedProject struct {
	Name string `json:"name"`
	Path string `json:"path"`
}

type AgentConfig struct {
	Provider string            `json:"provider"`
	Models   map[string]string `json:"models"`
	Projects []SavedProject    `json:"projects"`
}

func configPath() string { return filepath.Join(configDir(), "config.json") }

func loadConfig() AgentConfig {
	cfg := AgentConfig{Provider: "claude", Models: map[string]string{}}
	if data, err := os.ReadFile(configPath()); err == nil {
		json.Unmarshal(data, &cfg)
	}
	if cfg.Provider == "" {
		cfg.Provider = "claude"
	}
	if cfg.Models == nil {
		cfg.Models = map[string]string{}
	}
	return cfg
}

func (c AgentConfig) save() {
	os.MkdirAll(configDir(), 0o700)
	data, _ := json.MarshalIndent(c, "", "  ")
	writeFileAtomic(configPath(), data, 0o600)
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// resolveDirectory makes a path absolute, follows symlinks, and checks it's a folder.
func resolveDirectory(raw string) (string, bool) {
	p := strings.TrimSpace(raw)
	if strings.HasPrefix(p, "~") {
		home, _ := os.UserHomeDir()
		p = filepath.Join(home, p[1:])
	}
	if !filepath.IsAbs(p) {
		wd, _ := os.Getwd()
		p = filepath.Join(wd, p)
	}
	if real, err := filepath.EvalSymlinks(p); err == nil {
		p = real
	}
	p = filepath.Clean(p)
	if st, err := os.Stat(p); err != nil || !st.IsDir() {
		return "", false
	}
	return p, true
}

func samePath(a, b string) bool {
	if platformName == "Windows" {
		return strings.EqualFold(filepath.Clean(a), filepath.Clean(b))
	}
	return filepath.Clean(a) == filepath.Clean(b)
}

func abbreviatePath(p string) string {
	home, _ := os.UserHomeDir()
	if home != "" && (samePath(p, home) || strings.HasPrefix(strings.ToLower(p), strings.ToLower(home+string(filepath.Separator)))) {
		p = "~" + p[len(home):]
	}
	sep := string(filepath.Separator)
	parts := strings.Split(p, sep)
	if len(parts) <= 4 {
		return p
	}
	return strings.Join(append([]string{parts[0], "…"}, parts[len(parts)-2:]...), sep)
}

func cwd() string { wd, _ := os.Getwd(); return wd }

// MARK: instruction files

const agentsFileName = "AGENTS.md"

func readInstructionFile(name string) (string, bool) {
	data, err := os.ReadFile(filepath.Join(cwd(), name))
	if err != nil {
		return "", false
	}
	text := strings.TrimSpace(string(data))
	if text == "" {
		return "", false
	}
	if r := []rune(text); len(r) > 40000 {
		text = string(r[:40000]) + "\n…[truncated]"
	}
	return text, true
}

func projectInstructions() (string, bool) { return readInstructionFile(agentsFileName) }

// projectContextPrompt passes instruction files as written, under a plain heading.
// Claude Code loads CLAUDE.md itself, so it's only added for the other providers.
func projectContextPrompt(includeClaudeMd bool) string {
	names := []string{agentsFileName}
	if includeClaudeMd {
		names = append(names, "CLAUDE.md")
	}
	var parts []string
	for _, n := range names {
		if t, ok := readInstructionFile(n); ok {
			parts = append(parts, "# "+n+"\n\n"+t)
		}
	}
	return strings.Join(parts, "\n\n")
}

func userSystemPromptPath() string { return filepath.Join(configDir(), "SYSTEM.md") }

func userSystemPrompt() string {
	data, err := os.ReadFile(userSystemPromptPath())
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

// extraSystemPrompt: the user's SYSTEM.md, then instruction files.
func extraSystemPrompt(includeClaudeMd bool) string {
	var parts []string
	for _, p := range []string{userSystemPrompt(), projectContextPrompt(includeClaudeMd)} {
		if p != "" {
			parts = append(parts, p)
		}
	}
	return strings.Join(parts, "\n\n")
}

func initPrompt(exists bool) string {
	verb := "Create AGENTS.md"
	keep := ""
	if exists {
		verb = "Update the existing AGENTS.md"
		keep = " Keep correct existing content and fix what's outdated."
	}
	return verb + ` in the current directory: instructions for AI coding agents working in this repository.

First explore the project: list the top-level files, read the README, package manifests and build configs, and skim the main source directories. Then write AGENTS.md with:
- a 2–3 sentence overview of what the project is
- how to build, run, lint and test it — exact commands, including how to run a single test
- the high-level architecture: main directories/modules and how they fit together
- code conventions you can actually see in the code (language version, formatting, naming, error handling)
- anything non-obvious an agent would get wrong

Only include facts you verified in the files. No generic advice, no invented commands.
Keep it concise: under ~150 lines.` + keep
}

func sortProjects(p []SavedProject) {
	sort.Slice(p, func(i, j int) bool { return strings.ToLower(p[i].Name) < strings.ToLower(p[j].Name) })
}
