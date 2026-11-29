package main

import (
	"fmt"
	"strings"
)

// pickList: full-screen filterable list. Returns the chosen row index, or -1 if cancelled.
// search holds the text the filter matches for each row (defaults to the row itself).
func pickList(title string, rows, search []string, initial int) int {
	if len(rows) == 0 {
		return -1
	}
	in, err := openRaw()
	if err != nil {
		return -1
	}
	out("\x1b[?1049h\x1b[?25l") // alternate screen, hide cursor
	defer func() { out("\x1b[?25h\x1b[?1049l"); in.close() }()
	if search == nil {
		search = rows
	}
	filter := []rune{}
	selected, scroll := max(0, initial), 0

	for {
		var shown []int
		f := strings.ToLower(string(filter))
		for i := range rows {
			if f == "" || strings.Contains(strings.ToLower(search[i]), f) {
				shown = append(shown, i)
			}
		}
		selected = min(selected, max(0, len(shown)-1))
		_, h := termSize()
		visible := max(1, h-5)
		if selected < scroll {
			scroll = selected
		}
		if selected >= scroll+visible {
			scroll = selected - visible + 1
		}

		var b strings.Builder
		b.WriteString("\x1b[H\x1b[2J")
		b.WriteString("\x1b[1;38;5;173m ✻ " + title + "\x1b[0m  \x1b[90m↑↓ move · enter select · type to filter · esc cancel\x1b[0m\r\n")
		b.WriteString(fmt.Sprintf(" \x1b[90mfilter:\x1b[0m %s\x1b[90m▏  %d/%d\x1b[0m\r\n\r\n", string(filter), len(shown), len(rows)))
		if len(shown) == 0 {
			b.WriteString("   \x1b[90mno matches\x1b[0m\r\n")
		}
		for i := scroll; i < len(shown) && i < scroll+visible; i++ {
			if i == selected {
				b.WriteString("\x1b[48;5;173;38;5;255m ❯ " + rows[shown[i]] + " \x1b[0m\r\n")
			} else {
				b.WriteString("   " + rows[shown[i]] + "\r\n")
			}
		}
		out(b.String())

		k := in.next()
		switch k.kind {
		case kUp:
			selected = max(0, selected-1)
		case kDown:
			selected = min(max(0, len(shown)-1), selected+1)
		case kEnter:
			if len(shown) > 0 {
				return shown[selected]
			}
		case kEsc, kCtrlC, kCtrlD, kEOF:
			return -1
		case kBackspace:
			if len(filter) > 0 {
				filter = filter[:len(filter)-1]
				selected = 0
			}
		case kChar:
			filter = append(filter, k.r)
			selected = 0
		case kPaste:
			filter = append(filter, []rune(strings.ReplaceAll(k.text, "\n", " "))...)
			selected = 0
		}
	}
}
