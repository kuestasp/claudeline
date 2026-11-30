package main

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Automatic updates: once a day claudeline asks GitHub for the latest release. When a newer one
// exists, the next start runs the installer in the background (it can replace the running exe),
// and the start after that uses the new version. CLAUDELINE_NO_UPDATE=1 turns it off.

type updateState struct {
	CheckedAt time.Time `json:"checkedAt"`
	Latest    string    `json:"latest"`
}

func updateStatePath() string { return filepath.Join(configDir(), "update.json") }

func versionNewer(a, b string) bool {
	parts := func(v string) []int {
		var out []int
		for _, p := range strings.Split(strings.TrimPrefix(v, "v"), ".") {
			n, _ := strconv.Atoi(p)
			out = append(out, n)
		}
		return out
	}
	x, y := parts(a), parts(b)
	for i := range max(len(x), len(y)) {
		l, r := 0, 0
		if i < len(x) {
			l = x[i]
		}
		if i < len(y) {
			r = y[i]
		}
		if l != r {
			return l > r
		}
	}
	return false
}

func loadUpdateState() (updateState, bool) {
	var s updateState
	data, err := os.ReadFile(updateStatePath())
	return s, err == nil && json.Unmarshal(data, &s) == nil
}

// autoUpdate runs at startup and never blocks.
func autoUpdate() {
	if version == "dev" || platformName != "Windows" || os.Getenv("CLAUDELINE_NO_UPDATE") == "1" {
		return
	}
	s, ok := loadUpdateState()
	if ok && versionNewer(s.Latest, version) {
		startBackgroundUpdate(s.Latest)
	}
	if !ok || time.Since(s.CheckedAt) > 24*time.Hour {
		go checkLatest()
	}
}

func checkLatest() {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", "https://api.github.com/repos/kuestasp/claudeline/releases/latest", nil)
	req.Header.Set("Accept", "application/vnd.github+json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return
	}
	defer resp.Body.Close()
	var rel struct {
		Tag string `json:"tag_name"`
	}
	if resp.StatusCode != 200 || json.NewDecoder(resp.Body).Decode(&rel) != nil || rel.Tag == "" {
		return
	}
	os.MkdirAll(configDir(), 0o700)
	data, _ := json.Marshal(updateState{CheckedAt: time.Now(), Latest: rel.Tag})
	writeFileAtomic(updateStatePath(), data, 0o600)
}

func startBackgroundUpdate(latest string) {
	lock := filepath.Join(configDir(), "update.lock")
	if info, err := os.Stat(lock); err == nil && time.Since(info.ModTime()) < 15*time.Minute {
		return
	}
	os.MkdirAll(configDir(), 0o700)
	os.WriteFile(lock, nil, 0o600)
	logFile, _ := os.Create(filepath.Join(configDir(), "update.log"))
	script := "$env:CLAUDELINE_NONINTERACTIVE='1'; irm " + installPS1 + " | iex; Remove-Item -Force '" + strings.ReplaceAll(lock, "'", "''") + "'"
	cmd := exec.Command("powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script)
	cmd.Stdout, cmd.Stderr = logFile, logFile
	detach(cmd)
	if cmd.Start() != nil {
		os.Remove(lock)
		return
	}
	println2(c("  ⟳ updating claudeline to "+latest+" in the background — the next start uses it", "90"))
}
