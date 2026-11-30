package main

import (
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// Token counts and cost per turn: price lookup, session totals and the daily stats.json.

// TurnUsage is the tokens one turn used, summed over all its API calls.
type TurnUsage struct{ In, Out, CacheRead, CacheWrite int }

func (u TurnUsage) zero() bool { return u == TurnUsage{} }

func (u *TurnUsage) add(o TurnUsage) {
	u.In += o.In
	u.Out += o.Out
	u.CacheRead += o.CacheRead
	u.CacheWrite += o.CacheWrite
}

// Price is USD per 1M tokens. A zero cache price means "same as In".
type Price struct{ In, Out, CacheRead, CacheWrite float64 }

type priceEntry struct {
	key   string // "provider:model"
	price Price
}

// seedPrices is a convenience snapshot, not a source of truth: pricing.json overrides it.
var seedPrices = []priceEntry{
	{"openai:gpt-4o", Price{2.50, 10.00, 1.25, 0}},
	{"openai:gpt-4o-mini", Price{0.15, 0.60, 0.075, 0}},
	{"openai:gpt-4.1", Price{2.00, 8.00, 0.50, 0}},
	{"openai:gpt-4.1-mini", Price{0.40, 1.60, 0.10, 0}},
	{"openai:o3", Price{2.00, 8.00, 0.50, 0}},
	{"openai:o4-mini", Price{1.10, 4.40, 0.275, 0}},
	{"gemini:gemini-2.5-pro", Price{1.25, 10.00, 0.31, 0}},
	{"gemini:gemini-2.5-flash", Price{0.30, 2.50, 0.075, 0}},
	{"anthropic:claude-sonnet-4", Price{3.00, 15.00, 0.30, 0}},
	{"anthropic:claude-opus-4", Price{15.00, 75.00, 1.50, 0}},
	{"anthropic:claude-3-5-haiku", Price{0.80, 4.00, 0.08, 0}},
}

func pricingPath() string { return filepath.Join(configDir(), "pricing.json") }

// loadPricing: the user's entries first (sorted, so lookups are deterministic), then the seed
// entries they didn't override. Entries without in/out are ignored; a malformed file is too.
func loadPricing() []priceEntry {
	var user map[string]struct {
		In         *float64 `json:"in"`
		Out        *float64 `json:"out"`
		CacheRead  float64  `json:"cacheRead"`
		CacheWrite float64  `json:"cacheWrite"`
	}
	var entries []priceEntry
	if data, err := os.ReadFile(pricingPath()); err == nil && json.Unmarshal(data, &user) == nil {
		keys := make([]string, 0, len(user))
		for k := range user {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			if e := user[k]; e.In != nil && e.Out != nil {
				entries = append(entries, priceEntry{k, Price{*e.In, *e.Out, e.CacheRead, e.CacheWrite}})
			}
		}
	}
	overridden := map[string]bool{}
	for _, e := range entries {
		overridden[e.key] = true
	}
	for _, e := range seedPrices {
		if !overridden[e.key] {
			entries = append(entries, e)
		}
	}
	return entries
}

func pricedModel(key string) string {
	_, m, _ := strings.Cut(key, ":")
	return m
}

// lookupPrice: exact "provider:model", then any provider's entry for that model,
// then the model without its vendor prefix ("openai/gpt-4o" → "gpt-4o").
func lookupPrice(providerID, model string) (Price, bool) {
	entries := loadPricing()
	exact := providerID + ":" + model
	for _, e := range entries {
		if e.key == exact {
			return e.price, true
		}
	}
	for _, e := range entries {
		if pricedModel(e.key) == model {
			return e.price, true
		}
	}
	if i := strings.LastIndex(model, "/"); i >= 0 {
		for _, e := range entries {
			if pricedModel(e.key) == model[i+1:] {
				return e.price, true
			}
		}
	}
	return Price{}, false
}

// costUSD: cached input tokens are charged at the cache price (or the input price when none is set).
func costUSD(p Price, u TurnUsage) float64 {
	cacheRead, cacheWrite := p.CacheRead, p.CacheWrite
	if cacheRead <= 0 {
		cacheRead = p.In
	}
	if cacheWrite <= 0 {
		cacheWrite = p.In
	}
	fresh := max(0, u.In-u.CacheRead)
	return (float64(fresh)*p.In + float64(u.CacheRead)*cacheRead + float64(u.CacheWrite)*cacheWrite + float64(u.Out)*p.Out) / 1e6
}

// turnCost prices a turn; priced=false when the model has no price.
func turnCost(p Provider, model string, u TurnUsage) (cost float64, priced bool) {
	price, ok := lookupPrice(p.ID, model)
	if !ok {
		return 0, false
	}
	return costUSD(price, u), true
}

// formatTokens: 842, 12.4k, 1.2M.
func formatTokens(n int) string {
	short := func(v float64, unit string) string {
		return strings.TrimSuffix(fmt.Sprintf("%.1f", v), ".0") + unit
	}
	if n < 1000 {
		return fmt.Sprint(n)
	}
	if k := math.Round(float64(n)/100) / 10; n < 1_000_000 && k < 1000 {
		return short(k, "k")
	}
	return short(float64(n)/1e6, "M")
}

// MARK: stats.json

type DayStats struct {
	In         int     `json:"in"`
	Out        int     `json:"out"`
	CacheRead  int     `json:"cacheRead"`
	CacheWrite int     `json:"cacheWrite"`
	CostUSD    float64 `json:"costUSD"`
	Unpriced   int     `json:"unpriced"` // turns whose model had no price
}

type statsFile struct {
	Days map[string]DayStats `json:"days"`
}

func statsPath() string { return filepath.Join(configDir(), "stats.json") }

func loadStats() statsFile {
	s := statsFile{Days: map[string]DayStats{}}
	if data, err := os.ReadFile(statsPath()); err == nil {
		json.Unmarshal(data, &s)
	}
	if s.Days == nil {
		s.Days = map[string]DayStats{}
	}
	return s
}

// recordStats adds one turn to the local day's totals.
func recordStats(now time.Time, u TurnUsage, cost float64, priced bool) error {
	s := loadStats()
	day := now.Format("2006-01-02")
	d := s.Days[day]
	d.In += u.In
	d.Out += u.Out
	d.CacheRead += u.CacheRead
	d.CacheWrite += u.CacheWrite
	if priced {
		d.CostUSD += cost
	} else {
		d.Unpriced++
	}
	s.Days[day] = d
	os.MkdirAll(configDir(), 0o700)
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(statsPath(), data, 0o600)
}

func statsLine(label string, d DayStats) string {
	line := fmt.Sprintf("  %s %s in · %s out · %s cached · $%.4f", padRight(label, 10), formatTokens(d.In), formatTokens(d.Out), formatTokens(d.CacheRead), d.CostUSD)
	if d.Unpriced > 0 {
		line += fmt.Sprintf(" (+%d unpriced)", d.Unpriced)
	}
	return line
}

// statsLines: today, the last 7 local days (today included) and everything.
func statsLines(now time.Time) []string {
	s := loadStats()
	var today, week, all DayStats
	sum := func(t *DayStats, d DayStats) {
		t.In += d.In
		t.Out += d.Out
		t.CacheRead += d.CacheRead
		t.CacheWrite += d.CacheWrite
		t.CostUSD += d.CostUSD
		t.Unpriced += d.Unpriced
	}
	for _, d := range s.Days {
		sum(&all, d)
	}
	today = s.Days[now.Format("2006-01-02")]
	for i := range 7 {
		sum(&week, s.Days[now.AddDate(0, 0, -i).Format("2006-01-02")])
	}
	return []string{statsLine("today", today), statsLine("7 days", week), statsLine("all time", all)}
}
