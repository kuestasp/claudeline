package main

import (
	"math"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/term"
)

// Startup animation (same as the macOS version): the Claude starburst drops in, bounces with
// squash-and-stretch and a floor shadow, spins up and zooms past the screen edges, then the
// CLAUDELINE wordmark sweeps in with an extruded edge and a moving highlight. Any key skips it;
// CLAUDELINE_NO_INTRO=1 turns it off.

var wordmark = func() []string {
	letters := map[rune][]string{
		'C': {" ██████╗", "██╔════╝", "██║     ", "██║     ", "╚██████╗", " ╚═════╝"},
		'L': {"██╗     ", "██║     ", "██║     ", "██║     ", "███████╗", "╚══════╝"},
		'A': {" █████╗ ", "██╔══██╗", "███████║", "██╔══██║", "██║  ██║", "╚═╝  ╚═╝"},
		'U': {"██╗   ██╗", "██║   ██║", "██║   ██║", "██║   ██║", "╚██████╔╝", " ╚═════╝ "},
		'D': {"██████╗ ", "██╔══██╗", "██║  ██║", "██║  ██║", "██████╔╝", "╚═════╝ "},
		'E': {"███████╗", "██╔════╝", "█████╗  ", "██╔══╝  ", "███████╗", "╚══════╝"},
		'I': {"██╗", "██║", "██║", "██║", "██║", "╚═╝"},
		'N': {"███╗   ██╗", "████╗  ██║", "██╔██╗ ██║", "██║╚██╗██║", "██║ ╚████║", "╚═╝  ╚═══╝"},
	}
	rows := make([]string, 6)
	for row := range 6 {
		var b strings.Builder
		for _, ch := range "CLAUDELINE" {
			b.WriteString(letters[ch][row])
		}
		rows[row] = b.String()
	}
	return rows
}()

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
	b.Grow(cv.w * cv.h * 4)
	b.WriteString("\x1b[H")
	cur := -2
	for y := range cv.h {
		for x := range cv.w {
			cl := cv.cells[y*cv.w+x]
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
	b.WriteString("\x1b[0m")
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
	const bounceEnd, zoomEnd, revealEnd, holdEnd = 1.4, 2.2, 3.2, 3.9
	floorY := float64(h) * 0.75
	small := 7.0
	cx := float64(w) / 2
	out("\x1b[?1049h\x1b[?25l")
	defer out("\x1b[?25h\x1b[?1049l")
	keyPressed() // drop anything typed before the intro started
	start := time.Now()

	for {
		t := time.Since(start).Seconds()
		if t > holdEnd || keyPressed() {
			break
		}
		cv.clear()
		switch {
		case t < bounceEnd:
			p := t / bounceEnd
			rest := floorY - small/2
			height := (rest - small/2) * math.Exp(-2.6*p) * math.Abs(math.Cos(p*3.2*math.Pi))
			cy := rest - height
			impact := math.Max(0, 1-height/(small*0.6)) * 0.35 * math.Exp(-1.5*p)
			shadowW := small * (1.1 - 0.5*math.Min(1, height/math.Max(1, rest)))
			for x := int(cx - shadowW); x <= int(cx+shadowW); x++ {
				cv.set(x, int(floorY)+1, '▁', 238)
			}
			drawLogo(cv, cx, cy, small, t*1.5, 1+impact, 1-impact, 1, math.Sin(t*4.5)*0.9*math.Exp(-1.2*p))
		case t < zoomEnd:
			p := easeOutCubic((t - bounceEnd) / (zoomEnd - bounceEnd))
			target := float64(max(w, h*2)) * 0.9
			from := floorY - small/2
			cy := from + (float64(h)/2-from)*p
			drawLogo(cv, cx, cy, small+(target-small)*p, 2.1+p*4, 1, 1, 0.8+0.2*math.Cos(p*math.Pi*2), p*4*math.Pi)
		default:
			p := math.Min(1, (t-zoomEnd)/(revealEnd-zoomEnd))
			lines := wordmark
			if w < len([]rune(wordmark[0]))+2 {
				lines = []string{"c l a u d e l i n e"}
			}
			width := 0
			for _, l := range lines {
				width = max(width, len([]rune(l)))
			}
			left, top := (w-width)/2, (h-len(lines))/2+1
			shown := int(float64(width) * easeOutCubic(p))
			shine := float64(width) * (p*1.4 - 0.2)
			for row, line := range lines {
				for col, ch := range []rune(line) {
					if col > shown || ch == ' ' {
						continue
					}
					color := 94 // box-drawing = extruded side
					if ch == '█' {
						switch {
						case math.Abs(float64(col)-shine) < 3:
							color = 223
						case row < 3:
							color = 209
						default:
							color = 173
						}
					}
					cv.set(left+col, top+row, ch, color)
				}
			}
			if top >= 7 {
				drawLogo(cv, cx, float64(top)-4, 5, t*2, 1, 1, 1, math.Sin(t*2.2)*0.7)
			}
			if p >= 1 {
				tag := "coding agent · Claude · OpenAI · Gemini · OpenRouter"
				tx := max(0, (w-len([]rune(tag)))/2)
				for i, ch := range []rune(tag) {
					cv.set(tx+i, top+len(lines)+1, ch, 244)
				}
			}
		}
		out(cv.render())
		next := (math.Floor(t*fps) + 1) / fps
		if wait := next - time.Since(start).Seconds(); wait > 0 {
			time.Sleep(time.Duration(wait * float64(time.Second)))
		}
	}
}
