package main

import (
	"fmt"
	"os"
	"regexp"
	"strings"
	"unicode/utf8"

	"golang.org/x/term"
)

// Terminal helpers shared by the editor, pickers and intro. On Windows, enableVT (platform file)
// switches the console to ANSI/VT mode first so the same escape sequences work everywhere.

// ui is where interactive output goes: stdout normally, the console device for `projects --pick`
// (whose stdout is captured by the shell).
var ui = os.Stdout

var colorOut = term.IsTerminal(int(os.Stdout.Fd()))

// c wraps s in an ANSI SGR code when stdout is a terminal.
func c(s, code string) string {
	if !colorOut {
		return s
	}
	return "\x1b[" + code + "m" + s + "\x1b[0m"
}

func out(s string) { ui.WriteString(s) }

func println2(s string) { out(s + "\n") }

var ansiRE = regexp.MustCompile(`\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x1b\a]*(\x1b\\|\a)`)

func visibleWidth(s string) int { return utf8.RuneCountInString(ansiRE.ReplaceAllString(s, "")) }

func termSize() (cols, rows int) {
	w, h, err := term.GetSize(int(ui.Fd()))
	if err != nil || w <= 0 || h <= 0 {
		return 80, 24
	}
	return w, h
}

func padRight(s string, n int) string {
	r := []rune(s)
	if len(r) >= n {
		if n <= 1 {
			return string(r[:n])
		}
		return string(r[:n-1]) + "…"
	}
	return s + strings.Repeat(" ", n-len(r))
}

// rawInput puts stdin into raw mode and reads keys as bytes. Escape sequences (arrows, paste
// markers) arrive in the same read on Windows VT input and on Unix terminals, so they're parsed
// from a buffer instead of with timeouts.
type rawInput struct {
	state *term.State
	buf   []byte
}

func openRaw() (*rawInput, error) {
	fd := int(os.Stdin.Fd())
	if !term.IsTerminal(fd) {
		return nil, fmt.Errorf("not a terminal")
	}
	st, err := term.MakeRaw(fd)
	if err != nil {
		return nil, err
	}
	enableVTInput()
	return &rawInput{state: st}, nil
}

func (r *rawInput) close() { term.Restore(int(os.Stdin.Fd()), r.state) }

// fill reads more input; returns false at end of input.
func (r *rawInput) fill() bool {
	tmp := make([]byte, 4096)
	n, err := os.Stdin.Read(tmp)
	if n > 0 {
		r.buf = append(r.buf, tmp[:n]...)
	}
	return n > 0 || err == nil
}

type keyKind int

const (
	kChar keyKind = iota
	kEnter
	kTab
	kBackspace
	kDelete
	kUp
	kDown
	kLeft
	kRight
	kHome
	kEnd
	kEsc
	kCtrlC
	kCtrlD
	kCtrlU
	kCtrlA
	kCtrlE
	kPaste
	kEOF
	kOther
)

type key struct {
	kind keyKind
	r    rune
	text string // for kPaste
}

// next returns the next key press.
func (r *rawInput) next() key {
	for len(r.buf) == 0 {
		if !r.fill() {
			return key{kind: kEOF}
		}
	}
	b := r.buf[0]
	switch {
	case b == 27:
		return r.escape()
	case b == 13 || b == 10:
		r.buf = r.buf[1:]
		// Windows sends \r\n for Enter in some modes; swallow the pair.
		if b == 13 && len(r.buf) > 0 && r.buf[0] == 10 {
			r.buf = r.buf[1:]
		}
		return key{kind: kEnter}
	case b == 9:
		r.buf = r.buf[1:]
		return key{kind: kTab}
	case b == 127 || b == 8:
		r.buf = r.buf[1:]
		return key{kind: kBackspace}
	case b == 3:
		r.buf = r.buf[1:]
		return key{kind: kCtrlC}
	case b == 4:
		r.buf = r.buf[1:]
		return key{kind: kCtrlD}
	case b == 21:
		r.buf = r.buf[1:]
		return key{kind: kCtrlU}
	case b == 1:
		r.buf = r.buf[1:]
		return key{kind: kCtrlA}
	case b == 5:
		r.buf = r.buf[1:]
		return key{kind: kCtrlE}
	case b == 16:
		r.buf = r.buf[1:]
		return key{kind: kUp}
	case b == 14:
		r.buf = r.buf[1:]
		return key{kind: kDown}
	case b < 32:
		r.buf = r.buf[1:]
		return key{kind: kOther}
	}
	// UTF-8 character; wait for the rest of a multi-byte sequence if it was split.
	for !utf8.FullRune(r.buf) {
		if !r.fill() {
			break
		}
	}
	ru, size := utf8.DecodeRune(r.buf)
	r.buf = r.buf[size:]
	return key{kind: kChar, r: ru}
}

func (r *rawInput) escape() key {
	// Lone ESC: nothing else in the buffer from the same read.
	if len(r.buf) == 1 {
		r.buf = r.buf[1:]
		return key{kind: kEsc}
	}
	if r.buf[1] != '[' && r.buf[1] != 'O' {
		r.buf = r.buf[1:]
		return key{kind: kEsc}
	}
	// Bracketed paste: ESC[200~ … ESC[201~
	if strings.HasPrefix(string(r.buf), "\x1b[200~") {
		r.buf = r.buf[6:]
		end := "\x1b[201~"
		for !strings.Contains(string(r.buf), end) {
			if !r.fill() {
				break
			}
		}
		s := string(r.buf)
		i := strings.Index(s, end)
		text := s
		if i >= 0 {
			text = s[:i]
			r.buf = []byte(s[i+len(end):])
		} else {
			r.buf = nil
		}
		text = strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n")
		return key{kind: kPaste, text: text}
	}
	// CSI: ESC [ params final
	j := 2
	for j < len(r.buf) && (r.buf[j] < 0x40 || r.buf[j] > 0x7e) {
		j++
	}
	if j >= len(r.buf) {
		r.buf = nil
		return key{kind: kOther}
	}
	seq := string(r.buf[2 : j+1])
	r.buf = r.buf[j+1:]
	switch seq {
	case "A":
		return key{kind: kUp}
	case "B":
		return key{kind: kDown}
	case "C":
		return key{kind: kRight}
	case "D":
		return key{kind: kLeft}
	case "H", "1~", "7~":
		return key{kind: kHome}
	case "F", "4~", "8~":
		return key{kind: kEnd}
	case "3~":
		return key{kind: kDelete}
	}
	return key{kind: kOther}
}

// keyPressed reports whether input is waiting, without blocking (used to skip the intro).
// Implemented per platform in platform_*.go.
