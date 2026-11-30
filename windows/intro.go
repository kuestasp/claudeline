package main

import (
	"math"
	"math/rand/v2"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"time"

	"golang.org/x/term"
)

// Startup animation (same frames as the macOS version), 53 frames at 30 fps (~1.8 s), any key skips
// it. The frame is a pure function of its index:
//  1. the CLAUDELINE wordmark falls from the top, stretching as it speeds up
//  2. it hits the bottom of the window (squashed: a row dropped, letters spaced wider), rebounds
//     past its resting place and settles centered, with a short pop of wider letter spacing
//  3. version and tagline fade in, then one tip line (a different one each launch)
//
// CLAUDELINE_NO_INTRO=1 or CLAUDELINE_NO_ANIM=1 turn it off; so do TERM=dumb and a window that is too small.

var letterGlyphs = map[rune][]string{
	'C': {" ██████╗", "██╔════╝", "██║     ", "██║     ", "╚██████╗", " ╚═════╝"},
	'L': {"██╗     ", "██║     ", "██║     ", "██║     ", "███████╗", "╚══════╝"},
	'A': {" █████╗ ", "██╔══██╗", "███████║", "██╔══██║", "██║  ██║", "╚═╝  ╚═╝"},
	'U': {"██╗   ██╗", "██║   ██║", "██║   ██║", "██║   ██║", "╚██████╔╝", " ╚═════╝ "},
	'D': {"██████╗ ", "██╔══██╗", "██║  ██║", "██║  ██║", "██████╔╝", "╚═════╝ "},
	'E': {"███████╗", "██╔════╝", "█████╗  ", "██╔══╝  ", "███████╗", "╚══════╝"},
	'I': {"██╗", "██║", "██║", "██║", "██║", "╚═╝"},
	'N': {"███╗   ██╗", "████╗  ██║", "██╔██╗ ██║", "██║╚██╗██║", "██║ ╚████║", "╚═╝  ╚═══╝"},
}

// letter is one letter of the wordmark: its rows and the column where it starts.
type letter struct {
	rows [][]rune
	x    int
}

// wordmarkLetters returns big block letters when the window is wide enough, otherwise spaced
// lowercase on one row.
func wordmarkLetters(maxWidth int) (letters []letter, width, height int) {
	x := 0
	for _, ch := range "CLAUDELINE" {
		var rows [][]rune
		for _, r := range letterGlyphs[ch] {
			rows = append(rows, []rune(r))
		}
		letters = append(letters, letter{rows, x})
		x += len(rows[0])
	}
	if x <= maxWidth-2 {
		return letters, x, 6
	}
	letters = nil
	for i, ch := range "claudeline" {
		letters = append(letters, letter{[][]rune{{ch}}, i * 2})
	}
	return letters, 19, 1
}

type cell struct {
	ch    rune
	color int
}

type canvas struct {
	w, h  int
	cells []cell
}

func newCanvas(w, h int) *canvas { return &canvas{w: w, h: h, cells: make([]cell, w*h)} }

func (cv *canvas) clear() {
	for i := range cv.cells {
		cv.cells[i] = cell{' ', -1}
	}
}

func (cv *canvas) set(x, y int, ch rune, color int) {
	if x >= 0 && y >= 0 && x < cv.w && y < cv.h {
		cv.cells[y*cv.w+x] = cell{ch, color}
	}
}

func (cv *canvas) render() string {
	var b strings.Builder
	b.Grow(cv.w * cv.h * 6)
	b.WriteString("\x1b[?2026h\x1b[H") // synchronized update: no tearing where supported
	fg := -2
	for y := range cv.h {
		for x := range cv.w {
			cl := cv.cells[y*cv.w+x]
			if cl.color != fg {
				b.WriteString("\x1b[0m")
				if cl.color >= 0 {
					b.WriteString("\x1b[38;5;" + strconv.Itoa(cl.color) + "m")
				}
				fg = cl.color
			}
			b.WriteRune(cl.ch)
		}
		if y < cv.h-1 {
			b.WriteString("\x1b[0m\r\n")
			fg = -2
		}
	}
	b.WriteString("\x1b[0m\x1b[?2026l")
	return b.String()
}

// introTips: one is shown per launch.
var introTips = []string{
	"/doctor checks every provider",
	"/model switches models",
	"/remember <fact> keeps it across sessions",
	"ctrl-c stops a reply",
	"/reveal shows a file in the file manager",
	"claudeline --minimal for a one-block prompt",
}

var (
	letterGradient = []int{223, 216, 209, 173, 167, 131}           // top to bottom, warm
	grayRamp       = []int{236, 238, 240, 242, 244, 246, 248, 250} // dark to light gray for the fade-in
)

// Frame numbers (30 fps).
const (
	fallFrames, impactEnd, riseEnd, settleEnd, popEnd = 13, 15, 21, 25, 29
	versionStart, taglineStart, tipStart              = 26, 28, 36
	introFrameCount                                   = 53
)

// fadeColor is the gray for a line that starts fading in at frame start, or -1 before that.
func fadeColor(f, start int) int {
	if f < start {
		return -1
	}
	return grayRamp[min(len(grayRamp)-1, f-start)]
}

func easeOutQuad(t float64) float64 { return 1 - (1-t)*(1-t) }

// drawIntroFrame draws frame f (0 ..< introFrameCount) of the intro.
func drawIntroFrame(cv *canvas, f int, letters []letter, markW, mh int, tip, version string) {
	w, h := cv.w, cv.h
	cv.clear()
	// Wordmark + blank + version + tagline + blank + tip, centered as one block when settled.
	top := max(0, (h-(mh+5))/2)
	finalBottom := top + mh
	apexBottom := max(mh, finalBottom-3)

	// Where the bottom edge is, how many rows are drawn (squash / stretch), extra letter spacing.
	bottom, squash, spacing := finalBottom, 0, 0
	switch {
	case f < fallFrames:
		u := float64(f+1) / 14
		bottom = int(math.Round(float64(h) * u * u))
		if u > 0.5 { // stretched while falling fast
			squash = 1
		}
	case f < impactEnd:
		bottom, squash, spacing = h, -1, 1 // impact: a row short, letters wider
	case f < riseEnd:
		e := easeOutQuad(float64(f-impactEnd+1) / 6)
		bottom = int(math.Round(float64(h) - float64(h-apexBottom)*e))
	case f < settleEnd:
		v := float64(f-riseEnd+1) / 4
		bottom = int(math.Round(float64(apexBottom) + float64(finalBottom-apexBottom)*v*v))
	case f < popEnd:
		spacing = 1 // a slight scale-up before settling
	}
	if markW+9*spacing > w-2 {
		spacing = 0
	}
	if mh == 1 {
		squash = 0
	}

	src := make([]int, 0, mh+1)
	for s := range mh {
		if s == mh/2 && squash < 0 {
			continue
		}
		src = append(src, s)
		if s == mh/2 && squash > 0 {
			src = append(src, s)
		}
	}
	left := (w - (markW + 9*spacing)) / 2
	for row, s := range src {
		color := letterGradient[2]
		if mh > 1 {
			color = letterGradient[s*(len(letterGradient)-1)/(mh-1)]
		}
		for k, lt := range letters {
			for col, ch := range lt.rows[s] {
				if ch != ' ' {
					cv.set(left+lt.x+k*spacing+col, bottom-len(src)+row, ch, color)
				}
			}
		}
	}

	centered := func(text string, row, color int) {
		r := []rune(text)
		x := max(0, (w-len(r))/2)
		for i, ch := range r {
			cv.set(x+i, row, ch, color)
		}
	}
	if color := fadeColor(f, versionStart); color >= 0 {
		centered(version, finalBottom+1, color)
	}
	if color := fadeColor(f, taglineStart); color >= 0 {
		centered("coding agent · Claude · OpenAI · Gemini · OpenRouter · any API", finalBottom+2, color)
	}
	if color := fadeColor(f, tipStart); color >= 0 {
		line := []rune("Tip: " + tip)
		x := max(0, (w-len(line))/2)
		for i, ch := range line {
			c := color
			if i < 4 {
				c = 173
			}
			cv.set(x+i, finalBottom+4, ch, c)
		}
	}
}

func playIntro() {
	if os.Getenv("CLAUDELINE_NO_INTRO") == "1" || os.Getenv("CLAUDELINE_NO_ANIM") == "1" || os.Getenv("TERM") == "dumb" ||
		!term.IsTerminal(int(os.Stdout.Fd())) || !term.IsTerminal(int(os.Stdin.Fd())) {
		return
	}
	w, h := termSize()
	if w < 40 || h < 14 {
		return
	}
	cv := newCanvas(w, h)
	const fps = 30.0
	letters, markW, markH := wordmarkLetters(w)
	tip := introTips[rand.IntN(len(introTips))]
	version := "v" + strings.TrimPrefix(version, "v")
	out("\x1b[?1049h\x1b[?25l")
	defer out("\x1b[?25h\x1b[?1049l")
	keyPressed() // drop anything typed before the intro started
	// ctrl-c ends the intro and restores the screen instead of killing the process mid-animation.
	interrupt := make(chan os.Signal, 1)
	signal.Notify(interrupt, os.Interrupt)
	defer signal.Stop(interrupt)
	start := time.Now()

	for {
		f := int(time.Since(start).Seconds() * fps)
		interrupted := false
		select {
		case <-interrupt:
			interrupted = true
		default:
		}
		if f >= introFrameCount || interrupted || keyPressed() {
			break
		}
		drawIntroFrame(cv, f, letters, markW, markH, tip, version)
		out(cv.render())
		if wait := float64(f+1)/fps - time.Since(start).Seconds(); wait > 0 {
			time.Sleep(time.Duration(wait * float64(time.Second)))
		}
	}
}
