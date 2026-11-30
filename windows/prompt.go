package main

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

// Oh My Posh–style powerline prompt for PowerShell, the Windows counterpart of the zsh prompt:
//   ╭─  user   ~\path   branch ±  ✻ Pro · 5h 42% · 7d 13%
//   ╰─❯
// Colors are emitted as ANSI escapes; PowerShell 5.1+ and 7 print them as-is in Windows Terminal.

type segment struct {
	bg, fg int
	text   string
}

type glyphs struct{ leftCap, sep, rightCap, user, folder, branch, claude, prompt, fail string }

var nerdGlyphs = glyphs{"\ue0b6", "\ue0b0", "\ue0b4", "\uf17a ", "\uf07c ", "\ue0a0 ", "✻ ", "❯", "\uf00d "}
var asciiGlyphs = glyphs{"", "", "", "", "", "git:", "claude ", ">", "x "}

func fg(n int) string { return fmt.Sprintf("\x1b[38;5;%dm", n) }
func bg(n int) string { return fmt.Sprintf("\x1b[48;5;%dm", n) }

func renderPowerline(segs []segment, g glyphs) string {
	if len(segs) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("\x1b[49m" + fg(segs[0].bg) + g.leftCap)
	for i, s := range segs {
		if i > 0 {
			b.WriteString(fg(segs[i-1].bg) + bg(s.bg) + g.sep)
		}
		b.WriteString(bg(s.bg) + fg(s.fg) + " " + s.text + " ")
	}
	b.WriteString("\x1b[49m" + fg(segs[len(segs)-1].bg) + g.rightCap + "\x1b[0m")
	return b.String()
}

type gitInfo struct {
	branch        string
	ahead, behind int
	dirty         bool
}

// gitStatus reads the branch and whether the work tree is dirty; ok=false outside a git repository.
func gitStatus(dir string) (gitInfo, bool) {
	cmd := exec.Command("git", "-C", dir, "--no-optional-locks", "status", "--porcelain=v2", "--branch")
	out, err := cmd.Output()
	if err != nil {
		return gitInfo{}, false
	}
	g, oid := gitInfo{branch: "?"}, ""
	for _, line := range strings.Split(string(out), "\n") {
		switch {
		case strings.HasPrefix(line, "# branch.head "):
			g.branch = strings.TrimPrefix(line, "# branch.head ")
		case strings.HasPrefix(line, "# branch.oid "):
			oid = strings.TrimPrefix(line, "# branch.oid ")
		case strings.HasPrefix(line, "# branch.ab "):
			fmt.Sscanf(strings.TrimPrefix(line, "# branch.ab "), "+%d -%d", &g.ahead, &g.behind)
		case line != "" && !strings.HasPrefix(line, "#"):
			g.dirty = true
		}
	}
	if g.branch == "(detached)" && len(oid) >= 7 {
		g.branch = oid[:7]
	}
	return g, true
}

func gitSegment(dir string, g glyphs) (segment, bool) {
	info, ok := gitStatus(dir)
	if !ok {
		return segment{}, false
	}
	text := g.branch + info.branch
	if info.ahead > 0 {
		text += fmt.Sprintf(" ↑%d", info.ahead)
	}
	if info.behind > 0 {
		text += fmt.Sprintf(" ↓%d", info.behind)
	}
	color := 70
	if info.dirty {
		text += " ±"
		color = 214
	}
	return segment{color, 16, text}, true
}

func claudeSegment(g glyphs) segment {
	refreshInBackgroundIfStale(60 * time.Second)
	st, ok := loadStatus()
	if !ok {
		return segment{238, 250, g.claude + "connecting…"}
	}
	if st.Error != "" && st.Limits == nil {
		msg := "not signed in"
		if strings.Contains(st.Error, "expired") {
			msg = "session expired"
		}
		return segment{160, 255, g.claude + msg}
	}
	var parts []string
	if st.Plan != "" {
		parts = append(parts, strings.ToUpper(st.Plan[:1])+st.Plan[1:])
	}
	five := 0.0
	if st.Limits != nil {
		if w := st.Limits.FiveHour; w != nil && w.Utilization != nil {
			five = *w.Utilization
			parts = append(parts, fmt.Sprintf("5h %d%%", int(five+0.5)))
		}
		if w := st.Limits.SevenDay; w != nil && w.Utilization != nil {
			parts = append(parts, fmt.Sprintf("7d %d%%", int(*w.Utilization+0.5)))
		}
	}
	color := 173
	if five >= 90 {
		color = 160
	} else if five >= 70 {
		color = 172
	}
	return segment{color, 255, g.claude + strings.Join(parts, " · ")}
}

// refreshInBackgroundIfStale starts `claudeline refresh` detached so the prompt never waits.
func refreshInBackgroundIfStale(maxAge time.Duration) {
	if st, ok := loadStatus(); ok && time.Since(st.FetchedAt) < maxAge {
		return
	}
	lock := statusCachePath() + ".lock"
	if info, err := os.Stat(lock); err == nil && time.Since(info.ModTime()) < 30*time.Second {
		return
	}
	os.MkdirAll(configDir(), 0o700)
	os.WriteFile(lock, nil, 0o600)
	exe, err := os.Executable()
	if err != nil {
		return
	}
	cmd := exec.Command(exe, "refresh")
	detach(cmd)
	cmd.Start()
}

func buildPrompt(dir string, lastOK bool) string {
	g := nerdGlyphs
	if os.Getenv("CLAUDELINE_ASCII") == "1" {
		g = asciiGlyphs
	}
	user := os.Getenv("USERNAME")
	if user == "" {
		user = os.Getenv("USER")
	}
	segs := []segment{{236, 255, g.user + user}, {31, 255, g.folder + abbreviatePath(dir)}}
	if s, ok := gitSegment(dir, g); ok {
		segs = append(segs, s)
	}
	segs = append(segs, claudeSegment(g))
	if !lastOK {
		segs = append(segs, segment{124, 255, g.fail + "error"})
	}
	arrow := fg(76) + g.prompt + "\x1b[0m"
	if !lastOK {
		arrow = fg(196) + g.prompt + "\x1b[0m"
	}
	return fg(240) + "╭─\x1b[0m" + renderPowerline(segs, g) + "\n" + fg(240) + "╰─\x1b[0m" + arrow + " "
}

// powershellInit is added to the PowerShell profile by the installer (only if the user agrees).
func powershellInit() string {
	exe, _ := os.Executable()
	exe = strings.ReplaceAll(exe, "'", "''")
	return `# claudeline: powerline prompt + cc project launcher
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
function global:prompt {
  $ok = $?
  $p = & '` + exe + `' prompt --cwd "$($PWD.ProviderPath)" --ok $ok 2>$null
  if ($p) { return ($p -join [Environment]::NewLine) }
  return "PS $($PWD.ProviderPath)> "
}
# cc: pick a Claude project, go there, start Claude Code (extra arguments go to claude)
function global:cc {
  $dir = & '` + exe + `' projects --pick
  if ($LASTEXITCODE -eq 0 -and $dir) { Set-Location -LiteralPath $dir; claude @args }
}
`
}
