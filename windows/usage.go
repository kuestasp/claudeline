package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

// Token usage from claudeline's own Claude Code transcripts (<config>/claude/projects/**/*.jsonl).

type Tokens struct{ Input, Output, CacheWrite, CacheRead, Messages int }

func (t Tokens) total() int { return t.Input + t.Output + t.CacheWrite + t.CacheRead }

func (t *Tokens) add(o Tokens) {
	t.Input += o.Input
	t.Output += o.Output
	t.CacheWrite += o.CacheWrite
	t.CacheRead += o.CacheRead
	t.Messages += o.Messages
}

func scanUsage(since time.Time) map[string]Tokens {
	root := filepath.Join(claudeConfigDir(), "projects")
	type entry struct {
		model string
		t     Tokens
	}
	byID := map[string]entry{}
	filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, ".jsonl") {
			return nil
		}
		if info, e := d.Info(); e == nil && info.ModTime().Before(since) {
			return nil
		}
		f, e := os.Open(path)
		if e != nil {
			return nil
		}
		defer f.Close()
		sc := bufio.NewScanner(f)
		sc.Buffer(make([]byte, 1<<20), 64<<20)
		for sc.Scan() {
			line := sc.Bytes()
			if !bytes.Contains(line, []byte(`"usage"`)) {
				continue
			}
			var ev struct {
				Type      string `json:"type"`
				Timestamp string `json:"timestamp"`
				UUID      string `json:"uuid"`
				Message   struct {
					ID    string `json:"id"`
					Model string `json:"model"`
					Usage struct {
						Input      int `json:"input_tokens"`
						Output     int `json:"output_tokens"`
						CacheWrite int `json:"cache_creation_input_tokens"`
						CacheRead  int `json:"cache_read_input_tokens"`
					} `json:"usage"`
				} `json:"message"`
			}
			if json.Unmarshal(line, &ev) != nil || ev.Type != "assistant" || ev.Message.Model == "" || ev.Message.Model == "<synthetic>" {
				continue
			}
			ts, e := time.Parse(time.RFC3339Nano, ev.Timestamp)
			if e != nil || ts.Before(since) {
				continue
			}
			id := ev.Message.ID
			if id == "" {
				id = ev.UUID
			}
			u := ev.Message.Usage
			// Streaming writes a message several times; the last record wins.
			byID[id] = entry{ev.Message.Model, Tokens{u.Input, u.Output, u.CacheWrite, u.CacheRead, 1}}
		}
		return nil
	})
	result := map[string]Tokens{}
	for _, e := range byID {
		t := result[e.model]
		t.add(e.t)
		result[e.model] = t
	}
	return result
}

func human(n int) string {
	switch {
	case n >= 1_000_000_000:
		return fmt.Sprintf("%.2fB", float64(n)/1e9)
	case n >= 1_000_000:
		return fmt.Sprintf("%.1fM", float64(n)/1e6)
	case n >= 1_000:
		return fmt.Sprintf("%.1fk", float64(n)/1e3)
	}
	return fmt.Sprint(n)
}

var dateSuffixRE = regexp.MustCompile(`-\d{8}$`)

func shortModel(m string) string {
	return dateSuffixRE.ReplaceAllString(strings.TrimPrefix(m, "claude-"), "")
}

func printTable(header []string, rows [][]string, boldLast bool) {
	widths := make([]int, len(header))
	for i, h := range header {
		widths[i] = len([]rune(h))
		for _, r := range rows {
			widths[i] = max(widths[i], len([]rune(r[i])))
		}
	}
	format := func(r []string) string {
		cells := make([]string, len(r))
		for i, v := range r {
			pad := strings.Repeat(" ", widths[i]-len([]rune(v)))
			if i == 0 {
				cells[i] = v + pad
			} else {
				cells[i] = pad + v
			}
		}
		return strings.Join(cells, "  ")
	}
	println2("  " + c(format(header), "90"))
	for i, r := range rows {
		if boldLast && i == len(rows)-1 {
			println2("  " + c(format(r), "1"))
		} else {
			println2("  " + format(r))
		}
	}
}

func cmdUsage(days int) {
	y, m, d := time.Now().Date()
	since := time.Date(y, m, d, 0, 0, 0, 0, time.Local).AddDate(0, 0, -days)
	usage := scanUsage(since)
	label := "today"
	if days > 0 {
		label = fmt.Sprintf("last %d days", days+1)
	}
	println2(c("Usage — "+label+" (Claude via claudeline)", "1"))
	if len(usage) == 0 {
		println2("  " + c("no usage recorded", "90"))
		return
	}
	models := make([]string, 0, len(usage))
	for m := range usage {
		models = append(models, m)
	}
	sort.Slice(models, func(i, j int) bool { return usage[models[i]].total() > usage[models[j]].total() })
	var rows [][]string
	var sum Tokens
	for _, m := range models {
		t := usage[m]
		sum.add(t)
		rows = append(rows, []string{shortModel(m), fmt.Sprint(t.Messages), human(t.Input), human(t.Output), human(t.CacheWrite), human(t.CacheRead), human(t.total())})
	}
	rows = append(rows, []string{"TOTAL", fmt.Sprint(sum.Messages), human(sum.Input), human(sum.Output), human(sum.CacheWrite), human(sum.CacheRead), human(sum.total())})
	printTable([]string{"model", "msgs", "input", "output", "cache w", "cache r", "total"}, rows, true)
}

func bar(pct float64, width int) string {
	filled := max(0, min(width, int(pct/100*float64(width)+0.5)))
	color := "38;5;173"
	if pct >= 90 {
		color = "31"
	} else if pct >= 70 {
		color = "33"
	}
	return c(strings.Repeat("█", filled), color) + c(strings.Repeat("░", width-filled), "90")
}

func resetIn(s string) string {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return ""
	}
	mins := max(0, int(time.Until(t).Minutes()))
	if mins >= 1440 {
		return fmt.Sprintf("resets in %dd %dh", mins/1440, mins%1440/60)
	}
	return fmt.Sprintf("resets in %dh %dm", mins/60, mins%60)
}

func cmdLimits() bool {
	st, err := refreshStatus()
	if err != nil {
		println2(c("  ✗ "+err.Error(), "31"))
		printCostSummary()
		return false
	}
	println2(c("Plan limits", "1"))
	windows := []struct {
		name   string
		w      *Window
		length time.Duration
	}{{"5-hour", st.Limits.FiveHour, 5 * time.Hour}, {"weekly", st.Limits.SevenDay, 7 * 24 * time.Hour},
		{"weekly opus", st.Limits.SevenDayOpus, 7 * 24 * time.Hour}, {"weekly sonnet", st.Limits.SevenDaySonet, 7 * 24 * time.Hour}}
	for _, x := range windows {
		if x.w == nil || x.w.Utilization == nil {
			continue
		}
		u := *x.w.Utilization
		spend := ""
		if reset, err := time.Parse(time.RFC3339Nano, x.w.ResetsAt); err == nil {
			// What claudeline's Claude replies in this window would have cost at API prices.
			if usd := costSince(reset.Add(-x.length)); usd > 0 {
				spend = fmt.Sprintf(" · ≈$%.2f API value", usd)
			}
		}
		println2(fmt.Sprintf("  %s %s %5.1f%%  %s", padRight(x.name, 14), bar(u, 24), u, c(resetIn(x.w.ResetsAt)+spend, "90")))
	}
	printCostSummary()
	return true
}

func printCostSummary() {
	y, m, d := time.Now().Date()
	today := costSince(time.Date(y, m, d, 0, 0, 0, 0, time.Local))
	week := costSince(time.Now().Add(-7 * 24 * time.Hour))
	println2(c(fmt.Sprintf("  API value of claudeline's Claude replies: today ≈$%.2f · 7 days ≈$%.2f", today, week), "90"))
	println2(c("  (Claude Code's estimate at API prices — a subscription isn't charged per reply)", "90"))
}

func costLogPath() string { return filepath.Join(configDir(), "costs.jsonl") }

func recordCost(model string, usd float64) {
	os.MkdirAll(configDir(), 0o700)
	f, err := os.OpenFile(costLogPath(), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	line, _ := json.Marshal(map[string]any{"t": time.Now().Unix(), "model": model, "usd": usd})
	f.Write(append(line, '\n'))
}

func costSince(since time.Time) float64 {
	data, err := os.ReadFile(costLogPath())
	if err != nil {
		return 0
	}
	sum := 0.0
	for _, line := range bytes.Split(data, []byte("\n")) {
		var e struct {
			T   int64   `json:"t"`
			USD float64 `json:"usd"`
		}
		if json.Unmarshal(line, &e) == nil && e.T >= since.Unix() {
			sum += e.USD
		}
	}
	return sum
}

func cmdAccount() bool {
	println2(c("✻ Claude account", "1;38;5;173"))
	if p, ok := readProfile(); ok {
		if p.Name != "" {
			println2("  name     " + p.Name)
		}
		println2("  email    " + p.Email)
		if p.Org != "" {
			println2("  org      " + p.Org)
		}
	}
	if creds, err := readCreds(); err == nil && creds.Plan != "" {
		println2("  plan     " + strings.ToUpper(creds.Plan[:1]) + creds.Plan[1:])
	}
	if claudeLoggedIn(true) {
		println2("  status   " + c("● connected", "32"))
		return true
	}
	println2("  status   " + c("✗ not signed in — claudeline login", "31"))
	return false
}
