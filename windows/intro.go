package main

import (
	"math"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/term"
)

// Startup animation (same as the macOS version), about 4.5 s, any key skips it:
//  1. warp: stars stream past while the 3D Claude starburst flies in from the distance, spinning
//  2. burst: it flares with a shockwave and a spray of sparks, then floats up to its resting spot
//  3. the CLAUDELINE letters drop in one by one and bounce; a highlight sweeps across them
//  4. the tagline types itself out, then the frame dissolves into the app
//
// CLAUDELINE_NO_INTRO=1 turns it off.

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

// render draws the frame; dissolve (0…1) blanks a growing, scattered share of the cells.
func (cv *canvas) render(dissolve float64) string {
	var b strings.Builder
	b.Grow(cv.w * cv.h * 4)
	b.WriteString("\x1b[?2026h\x1b[H") // synchronized update: no tearing where supported
	cur := -2
	for y := range cv.h {
		for x := range cv.w {
			cl := cv.cells[y*cv.w+x]
			if dissolve > 0 && noise(x*7919+y*104729, 3) < dissolve {
				cl = cell{' ', -1}
			}
			if cl.color != cur {
				if cl.color < 0 {
					b.WriteString("\x1b[0m")
				} else {
					b.WriteString("\x1b[38;5;" + strconv.Itoa(cl.color) + "m")
				}
				cur = cl.color
			}
			b.WriteRune(cl.ch)
		}
		if y < cv.h-1 {
			b.WriteString("\r\n")
		}
	}
	b.WriteString("\x1b[0m\x1b[?2026l")
	return b.String()
}

var (
	ramp      = []rune("░▒▒▓▓██")
	oranges   = []int{94, 130, 166, 172, 173, 208, 209, 215, 216}
	sideTones = []int{52, 52, 88, 94, 130}
)

// drawLogo draws the Claude starburst as a 3D token: yaw turns it around the vertical axis (it
// narrows edge-on and darkens from behind), and a darker copy offset down-right gives it
// thickness. Rows count double so the shape stays round.
func drawLogo(cv *canvas, cx, cy, radius, spin, squashX, squashY, tilt, yaw float64) {
	facing := math.Cos(yaw)
	width := math.Max(0.08, math.Abs(facing))
	thickness := math.Max(0.8, radius*0.11)
	sideShift := thickness
	if math.Abs(math.Sin(yaw)) > 0.15 {
		sideShift = thickness * math.Sin(yaw)
	}
	starburst(cv, cx+sideShift, cy+thickness*0.45, radius, spin, squashX*width, squashY, tilt, true, 1)
	dim := 0.78 + 0.22*facing
	if facing < 0 {
		dim = 0.6
	}
	starburst(cv, cx, cy, radius, spin, squashX*width, squashY, tilt, false, dim)
}

func starburst(cv *canvas, cx, cy, radius, spin, sx, sy, tilt float64, side bool, dim float64) {
	const rays = 11.0
	rx, ry := radius*sx, radius*sy*tilt/2
	x0, x1 := max(0, int(cx-rx)-1), min(cv.w-1, int(cx+rx)+1)
	y0, y1 := max(0, int(cy-ry)-1), min(cv.h-1, int(cy+ry)+1)
	for y := y0; y <= y1; y++ {
		for x := x0; x <= x1; x++ {
			dx := (float64(x) - cx) / sx
			dy := (float64(y) - cy) * 2 / (sy * tilt)
			r := math.Sqrt(dx*dx+dy*dy) / radius
			if r > 1 {
				continue
			}
			f := (math.Atan2(dy, dx) + spin) * rays / (2 * math.Pi)
			f -= math.Floor(f)
			angular := math.Min(f, 1-f)
			halfWidth := 0.5*math.Pow(1-r, 0.9) + 0.03
			if r >= 0.3 && angular >= halfWidth {
				continue
			}
			if side {
				s := math.Max(0, math.Min(0.999, 1-r*0.6))
				ch := '▓'
				if s > 0.5 {
					ch = '█'
				}
				cv.set(x, y, ch, sideTones[int(s*float64(len(sideTones)))])
				continue
			}
			light := 0.65 - 0.35*(dx+dy)/(radius*1.4)
			ridge := 1.0
			if r >= 0.3 {
				ridge = 1 - angular/math.Max(halfWidth, 0.001)
			}
			bright := math.Max(0, math.Min(0.999, (1.05-r*0.55)*light*(0.55+0.45*ridge)*dim))
			cv.set(x, y, ramp[int(bright*float64(len(ramp)))], oranges[int(bright*float64(len(oranges)))])
		}
	}
}

func easeOutCubic(t float64) float64 { return 1 - math.Pow(1-t, 3) }
func clamp01(t float64) float64      { return math.Max(0, math.Min(1, t)) }

func easeOutBounce(t float64) float64 {
	const n, d = 7.5625, 2.75
	switch {
	case t < 1/d:
		return n * t * t
	case t < 2/d:
		u := t - 1.5/d
		return n*u*u + 0.75
	case t < 2.5/d:
		u := t - 2.25/d
		return n*u*u + 0.9375
	}
	u := t - 2.625/d
	return n*u*u + 0.984375
}

// noise is a deterministic pseudo-random number in [0, 1) for (index, salt): same picture every
// run, no state. Matches the macOS version.
func noise(i, salt int) float64 {
	z := uint64(i)*0x9E3779B97F4A7C15 + uint64(salt)*0xBF58476D1CE4E5B9
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ^ (z >> 27)) * 0x94D049BB133111EB
	z ^= z >> 31
	return float64(z>>11) / float64(uint64(1)<<53)
}

// Timeline, seconds.
const warpEnd, burstEnd, dropStart, typeStart, holdEnd, fadeEnd = 1.3, 2.1, 2.0, 3.15, 4.4, 4.7

// drawStars draws stars flying toward the viewer; fast during the warp, a slow drift afterwards.
func drawStars(cv *canvas, t float64) {
	count := cv.w * cv.h / 40
	calm := t > warpEnd+0.4 // after the burst the stars fade into the background
	travel := 1.9*warpEnd + 0.12*(t-warpEnd)
	if t < warpEnd {
		travel = 1.9 * warpEnd * easeOutCubic(t/warpEnd)
	}
	cx, cy := float64(cv.w)/2, float64(cv.h)/2
	for i := range count {
		sx, sy := noise(i, 1)*2-1, noise(i, 2)*2-1
		depth := travel + noise(i, 4)
		z := 1 - (depth-math.Floor(depth))*0.97 // 1 far … 0.03 near
		x, y := cx+sx/z*cx*0.5, cy+sy/z*cy*0.5
		near := 1 - z
		ch, color := '·', 239
		switch {
		case near > 0.8:
			ch, color = '•', 255
		case near > 0.55:
			ch, color = '∙', 250
		case near > 0.3:
			color = 245
		}
		if calm {
			color = min(color, 239)
		}
		cv.set(int(x), int(y), ch, color)
		if t < warpEnd+0.2 && near > 0.5 { // streak behind fast stars during the warp
			cv.set(int(cx+(x-cx)*0.88), int(cy+(y-cy)*0.88), '·', 240)
		}
	}
}

// drawBurst draws the shockwave ring and spark spray from the burst at warpEnd.
func drawBurst(cv *canvas, t, cx, cy float64) {
	tau := t - warpEnd
	if tau < 0 || tau >= 1.6 {
		return
	}
	if tau < 0.6 {
		p := easeOutCubic(tau / 0.6)
		r := 6 + p*float64(max(cv.w, cv.h*2))*0.55
		color := []int{231, 229, 223, 216, 180, 138, 239}[min(6, int(p*7))]
		ch := '·'
		if p < 0.5 {
			ch = '░'
		}
		steps := int(r * 6)
		for s := range steps {
			a := float64(s) / float64(steps) * 2 * math.Pi
			cv.set(int(cx+math.Cos(a)*r), int(cy+math.Sin(a)*r/2), ch, color)
		}
	}
	sparkColors := []int{94, 130, 173, 209, 215, 222, 229, 231}
	for i := range 90 {
		life := 0.6 + noise(i, 11)*0.9
		if tau >= life {
			continue
		}
		a, speed := noise(i, 12)*2*math.Pi, 14+noise(i, 13)*34
		const drag = 2.2
		k := (1 - math.Exp(-drag*tau)) / drag
		x := cx + math.Cos(a)*speed*k
		y := cy + math.Sin(a)*speed*0.5*k + 7*tau*tau // gravity pulls sparks down
		left := 1 - tau/life
		ch := '·'
		switch {
		case left > 0.7:
			ch = '✦'
		case left > 0.4:
			ch = '•'
		case left > 0.2:
			ch = '∙'
		}
		cv.set(int(x), int(y), ch, sparkColors[min(7, int(left*8))])
	}
}

func playIntro() {
	if os.Getenv("CLAUDELINE_NO_INTRO") == "1" || !term.IsTerminal(int(os.Stdout.Fd())) || !term.IsTerminal(int(os.Stdin.Fd())) {
		return
	}
	w, h := termSize()
	if w < 40 || h < 14 {
		return
	}
	cv := newCanvas(w, h)
	const fps = 30.0
	cx, cy := float64(w)/2, float64(h)/2
	letters, markW, markH := wordmarkLetters(w)
	left, top := (w-markW)/2, (h-markH)/2+1
	parked := top >= 7 // room for the small logo above the letters
	bigRadius := math.Min(9, float64(h)*0.42)
	tagline := []rune("coding agent · Claude · OpenAI · Gemini · OpenRouter · any API")
	footer := []rune("v" + strings.TrimPrefix(version, "v") + " · any key to skip")
	out("\x1b[?1049h\x1b[?25l")
	defer out("\x1b[?25h\x1b[?1049l")
	keyPressed() // drop anything typed before the intro started
	start := time.Now()

	for {
		t := time.Since(start).Seconds()
		if t > fadeEnd || keyPressed() {
			break
		}
		cv.clear()
		drawStars(cv, t)

		// The starburst: flies in spinning, flares, then settles above the wordmark.
		if t < warpEnd {
			p := easeOutCubic(t / warpEnd)
			if r := 0.5 + (bigRadius-0.5)*p; r >= 1 {
				drawLogo(cv, cx, cy, r, t*3, 1, 1, 1, (1-p)*6*math.Pi)
			}
		} else {
			drawBurst(cv, t, cx, cy)
			p := easeOutCubic(clamp01((t - warpEnd) / (burstEnd - warpEnd)))
			pulse := 1 + 0.18*math.Exp(-12*(t-warpEnd)) // flare on the burst
			toY, toR := cy, 0.0
			if parked {
				toY, toR = float64(top)-4, 5
			}
			if r := (bigRadius + (toR-bigRadius)*p) * pulse; r >= 1 {
				drawLogo(cv, cx, cy+(toY-cy)*p, r, t*2, 1, 1, 1, math.Sin(t*2.2)*0.7*p)
			}
		}

		// Letters drop in one by one with a bounce; the highlight sweeps once they've landed.
		if t >= dropStart {
			shine := float64(markW) * (clamp01((t-typeStart+0.05)/0.6)*1.4 - 0.2)
			for k, lt := range letters {
				q := clamp01((t - dropStart - float64(k)*0.07) / 0.5)
				if q <= 0 {
					continue
				}
				drop := int(math.Round(float64(top+markH+2) * (1 - easeOutBounce(q))))
				for row, line := range lt.rows {
					for col, ch := range line {
						x := lt.x + col
						if ch == ' ' { // drawn too, so stars don't show through the letter
							cv.set(left+x, top+row-drop, ' ', -1)
							continue
						}
						color := 94 // box-drawing = extruded side
						if ch == '█' || markH == 1 {
							switch {
							case math.Abs(float64(x)-shine) < 3:
								color = 223
							case row < 3:
								color = 209
							default:
								color = 173
							}
						}
						cv.set(left+x, top+row-drop, ch, color)
					}
				}
			}
		}

		// Tagline types itself out with a blinking cursor, then the version line.
		if t >= typeStart {
			typed := min(len(tagline), int((t-typeStart)*75))
			ty, tx := top+markH+1, max(0, (w-len(tagline))/2)
			for i, ch := range tagline[:typed] {
				cv.set(tx+i, ty, ch, 250)
			}
			if typed < len(tagline) || int(t*3)%2 == 0 {
				cv.set(tx+typed, ty, '▌', 209)
			}
			if typed == len(tagline) {
				fx := max(0, (w-len(footer))/2)
				for i, ch := range footer {
					cv.set(fx+i, ty+2, ch, 240)
				}
			}
		}

		out(cv.render(clamp01((t - holdEnd) / (fadeEnd - holdEnd))))
		next := (math.Floor(t*fps) + 1) / fps
		if wait := next - time.Since(start).Seconds(); wait > 0 {
			time.Sleep(time.Duration(wait * float64(time.Second)))
		}
	}
}
