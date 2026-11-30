package main

import (
	"bufio"
	"fmt"
	"os"
	"strings"
)

// Input line with live slash-command suggestions: typing "/" lists the commands under the prompt
// and narrows them as you type. ↑↓ select, Tab completes, Enter runs, Esc hides. Also: ←→,
// Home/End, ctrl-a/e, ctrl-u, ↑↓ history, ctrl-c clears the line, ctrl-d quits on an empty line,
// and multi-line pastes arrive as one message.

type SlashCommand struct{ Name, Args, Help string }

func slashSuggestions(input string, cmds []SlashCommand) []SlashCommand {
	if !strings.HasPrefix(input, "/") {
		return nil
	}
	lower := strings.ToLower(input)
	var prefix []SlashCommand
	for _, c := range cmds {
		if strings.HasPrefix(c.Name, lower) || strings.HasPrefix(lower, c.Name+" ") {
			prefix = append(prefix, c)
		}
	}
	if len(prefix) > 0 {
		return prefix
	}
	word := strings.TrimPrefix(lower, "/")
	var loose []SlashCommand
	for _, c := range cmds {
		if strings.Contains(c.Name, word) || strings.Contains(strings.ToLower(c.Help), word) {
			loose = append(loose, c)
		}
	}
	return loose
}

type LineEditor struct {
	cmds    []SlashCommand
	history []string
	// interrupted: the last read ended with ctrl-c on an empty line (as opposed to Enter).
	interrupted bool
}

var stdinLines = bufio.NewReader(os.Stdin)

// readPlainLine is used when stdin isn't a terminal (piped input).
func readPlainLine() (string, bool) {
	line, err := stdinLines.ReadString('\n')
	if err != nil && line == "" {
		return "", false
	}
	return strings.TrimRight(line, "\r\n"), true
}

// read returns the entered line; ok=false on ctrl-d with an empty line or end of input.
func (e *LineEditor) read(prompt string) (string, bool) {
	e.interrupted = false
	in, err := openRaw()
	if err != nil {
		out(prompt)
		return readPlainLine()
	}
	out("\x1b[?2004h") // bracketed paste
	defer func() { out("\x1b[?2004l"); in.close() }()

	var buf []rune
	cursor, selected, histIdx := 0, 0, len(e.history)
	menuHidden := false
	var draft []rune

	suggestions := func() []SlashCommand {
		if menuHidden {
			return nil
		}
		return slashSuggestions(string(buf), e.cmds)
	}
	set := func(s string) { buf = []rune(s); cursor = len(buf); selected = 0; menuHidden = false }

	render := func(showMenu bool) {
		cols, _ := termSize()
		pw := visibleWidth(prompt)
		room := max(10, cols-pw-1)
		start := max(0, cursor-room+1)
		end := min(len(buf), start+room)
		shown := strings.ReplaceAll(string(buf[start:end]), "\n", "⏎")
		var b strings.Builder
		b.WriteString("\r\x1b[J" + prompt + shown)
		lines := 0
		if showMenu {
			items := suggestions()
			if len(items) > 0 {
				if selected >= len(items) {
					selected = len(items) - 1
				}
				const maxRows = 8
				first := max(0, min(selected-maxRows/2, len(items)-maxRows))
				for i := first; i < len(items) && i < first+maxRows; i++ {
					cmd := items[i]
					label := padRight(cmd.Name+" "+cmd.Args, 24)
					if i == selected {
						b.WriteString("\r\n\x1b[48;5;173;38;5;255m ❯ " + truncate(label+"  "+cmd.Help, max(10, cols-5)) + " \x1b[0m")
					} else {
						b.WriteString("\r\n   \x1b[1m" + label + "\x1b[0m  \x1b[90m" + truncate(cmd.Help, max(0, cols-30)) + "\x1b[0m")
					}
					lines++
				}
				hint := "↑↓ select · tab complete · enter run · esc hide"
				if len(items) > maxRows {
					hint = fmt.Sprintf("%d commands · %s", len(items), hint)
				}
				b.WriteString("\r\n   \x1b[90m" + hint + "\x1b[0m")
				lines++
				b.WriteString(fmt.Sprintf("\x1b[%dA", lines))
			}
		}
		col := pw + (cursor - start)
		b.WriteString("\r")
		if col > 0 {
			b.WriteString(fmt.Sprintf("\x1b[%dC", col))
		}
		out(b.String())
	}
	finish := func() { render(false); out("\r\n") }

	render(true)
	for {
		k := in.next()
		items := suggestions()
		switch k.kind {
		case kEOF:
			finish()
			return "", false
		case kEnter:
			text := string(buf)
			if selected < len(items) && !strings.Contains(text, " ") && strings.ToLower(text) != items[selected].Name {
				cmd := items[selected]
				// Commands that need an argument wait for it.
				if strings.HasPrefix(cmd.Args, "<") {
					set(cmd.Name + " ")
					render(true)
					continue
				}
				set(cmd.Name)
			}
			finish()
			line := string(buf)
			if strings.TrimSpace(line) != "" && (len(e.history) == 0 || e.history[len(e.history)-1] != line) {
				e.history = append(e.history, line)
			}
			return line, true
		case kTab:
			if selected < len(items) {
				cmd := items[selected]
				if cmd.Args == "" {
					set(cmd.Name)
				} else {
					set(cmd.Name + " ")
				}
			}
		case kCtrlC:
			if len(buf) == 0 {
				finish()
				e.interrupted = true
				return "", true
			}
			set("")
		case kCtrlD:
			if len(buf) == 0 {
				finish()
				return "", false
			}
			if cursor < len(buf) {
				buf = append(buf[:cursor], buf[cursor+1:]...)
			}
		case kCtrlA, kHome:
			cursor = 0
		case kCtrlE, kEnd:
			cursor = len(buf)
		case kCtrlU:
			set("")
		case kBackspace:
			if cursor > 0 {
				buf = append(buf[:cursor-1], buf[cursor:]...)
				cursor--
				selected, menuHidden = 0, false
			}
		case kDelete:
			if cursor < len(buf) {
				buf = append(buf[:cursor], buf[cursor+1:]...)
			}
		case kEsc:
			menuHidden = true
		case kLeft:
			cursor = max(0, cursor-1)
		case kRight:
			cursor = min(len(buf), cursor+1)
		case kUp:
			if len(items) > 0 {
				selected = max(0, selected-1)
			} else if histIdx > 0 {
				if histIdx == len(e.history) {
					draft = append([]rune{}, buf...)
				}
				histIdx--
				buf = []rune(e.history[histIdx])
				cursor, menuHidden = len(buf), true
			}
		case kDown:
			if len(items) > 0 {
				selected = min(len(items)-1, selected+1)
			} else if histIdx < len(e.history) {
				histIdx++
				if histIdx == len(e.history) {
					buf = append([]rune{}, draft...)
				} else {
					buf = []rune(e.history[histIdx])
				}
				cursor, menuHidden = len(buf), true
			}
		case kPaste:
			ins := []rune(k.text)
			buf = append(buf[:cursor], append(ins, buf[cursor:]...)...)
			cursor += len(ins)
			selected, menuHidden = 0, true
		case kChar:
			buf = append(buf[:cursor], append([]rune{k.r}, buf[cursor:]...)...)
			cursor++
			selected, menuHidden = 0, false
		}
		render(true)
	}
}

// askLine reads one plain answer (y/n prompts, names). Uses the raw editor without suggestions.
func askLine(prompt string) string {
	s, _ := askLineInterruptible(prompt)
	return s
}

// askLineInterruptible is askLine that also reports whether the user pressed ctrl-c.
func askLineInterruptible(prompt string) (string, bool) {
	e := &LineEditor{}
	s, _ := e.read(prompt)
	return strings.TrimSpace(s), e.interrupted
}

// askSecret reads a line without showing it (API keys).
func askSecret(prompt string) string {
	in, err := openRaw()
	if err != nil {
		out(prompt)
		s, _ := readPlainLine()
		return strings.TrimSpace(s)
	}
	defer in.close()
	out(prompt)
	var buf []rune
	for {
		k := in.next()
		switch k.kind {
		case kEnter, kEOF:
			out("\r\n")
			return strings.TrimSpace(string(buf))
		case kCtrlC, kEsc:
			out("\r\n")
			return ""
		case kBackspace:
			if len(buf) > 0 {
				buf = buf[:len(buf)-1]
			}
		case kPaste:
			buf = append(buf, []rune(k.text)...)
		case kChar:
			buf = append(buf, k.r)
		}
	}
}
