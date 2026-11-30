package main

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Remaining credit for the prompt's "credit" block. Many OpenAI-compatible gateways (new-api / one-api)
// answer the old OpenAI billing endpoints with the key's quota; providers that don't (OpenAI itself,
// Gemini) just get no block. Fetched in the background, at most once a minute per provider.

var (
	creditsMu        sync.Mutex
	creditsRemaining = map[string]float64{}
	creditsFetchedAt = map[string]time.Time{}
	statusRefreshing atomic.Bool
)

// cachedCredit is the remaining USD, ok=false when unknown.
func cachedCredit(p Provider) (float64, bool) {
	creditsMu.Lock()
	defer creditsMu.Unlock()
	v, ok := creditsRemaining[p.ID]
	return v, ok
}

func refreshCredit(p Provider) {
	if p.ID == "claude" || p.apiBase() == "" {
		return
	}
	creditsMu.Lock()
	if t, ok := creditsFetchedAt[p.ID]; ok && time.Since(t) < time.Minute {
		creditsMu.Unlock()
		return
	}
	creditsFetchedAt[p.ID] = time.Now()
	creditsMu.Unlock()
	// Read the key only when actually fetching: the credential store isn't free either.
	key, ok := apiKey(p)
	if !ok {
		return
	}
	go func() {
		left, ok := fetchRemainingCredit(context.Background(), p.apiBase(), key)
		if !ok {
			return
		}
		creditsMu.Lock()
		creditsRemaining[p.ID] = left
		creditsMu.Unlock()
	}()
}

func fetchRemainingCredit(ctx context.Context, base, key string) (float64, bool) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	get := func(path string) map[string]any {
		req, err := http.NewRequestWithContext(ctx, "GET", base+path, nil)
		if err != nil {
			return nil
		}
		req.Header.Set("Authorization", "Bearer "+key)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			return nil
		}
		defer resp.Body.Close()
		var obj map[string]any
		if resp.StatusCode != 200 || json.NewDecoder(resp.Body).Decode(&obj) != nil {
			return nil
		}
		return obj
	}
	limit, ok := get("/dashboard/billing/subscription")["hard_limit_usd"].(float64)
	if !ok {
		return 0, false
	}
	// OpenAI's usage window is at most 100 days; gateways ignore the dates and report the key's total.
	start := time.Now().AddDate(0, 0, -99).Format("2006-01-02")
	end := time.Now().AddDate(0, 0, 1).Format("2006-01-02")
	cents, _ := get("/dashboard/billing/usage?start_date=" + start + "&end_date=" + end)["total_usage"].(float64)
	return limit - cents/100, true
}

// creditSegment: "$12.34 left", "∞ left" for unlimited keys (new-api reports 100,000,000); red under a dollar.
func creditSegment(remaining float64, icon string) segment {
	if remaining >= 1_000_000 {
		return segment{22, 255, icon + "∞ left"}
	}
	bg := 22
	if remaining < 1 {
		bg = 160
	}
	return segment{bg, 255, icon + fmt.Sprintf("$%.2f left", math.Max(remaining, 0))}
}

// claudeLimitSegment: Claude plan usage from the status cache, "5h 42% · 7d 13%"; orange from 70 %, red from 90 %.
func claudeLimitSegment(icon string) (segment, bool) {
	st, ok := loadStatus()
	if (!ok || time.Since(st.FetchedAt) > 2*time.Minute) && statusRefreshing.CompareAndSwap(false, true) {
		go func() {
			defer statusRefreshing.Store(false)
			refreshStatus()
		}()
	}
	if !ok || st.Limits == nil {
		return segment{}, false
	}
	var parts []string
	five := 0.0
	if w := st.Limits.FiveHour; w != nil && w.Utilization != nil {
		five = *w.Utilization
		parts = append(parts, fmt.Sprintf("5h %d%%", int(math.Round(five))))
	}
	if w := st.Limits.SevenDay; w != nil && w.Utilization != nil {
		parts = append(parts, fmt.Sprintf("7d %d%%", int(math.Round(*w.Utilization))))
	}
	if len(parts) == 0 {
		return segment{}, false
	}
	bg := 22
	switch {
	case five >= 90:
		bg = 160
	case five >= 70:
		bg = 172
	}
	return segment{bg, 255, icon + strings.Join(parts, " · ")}, true
}
