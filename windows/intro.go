package main

import (
	"math"
	"os"
	"os/signal"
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
	ch        rune
	color, bg int
}

type canvas struct {
	w, h  int
	cells []cell
}

func newCanvas(w, h int) *canvas { return &canvas{w: w, h: h, cells: make([]cell, w*h)} }

func (cv *canvas) clear() {
	for i := range cv.cells {
		cv.cells[i] = cell{' ', -1, -1}
	}
}

func (cv *canvas) set(x, y int, ch rune, color int) { cv.setBg(x, y, ch, color, -1) }

func (cv *canvas) setBg(x, y int, ch rune, color, bg int) {
	if x >= 0 && y >= 0 && x < cv.w && y < cv.h {
		cv.cells[y*cv.w+x] = cell{ch, color, bg}
	}
}

// render draws the frame; dissolve (0…1) blanks a growing, scattered share of the cells.
func (cv *canvas) render(dissolve float64) string {
	var b strings.Builder
	b.Grow(cv.w * cv.h * 6)
	b.WriteString("\x1b[?2026h\x1b[H") // synchronized update: no tearing where supported
	fg, bg := -2, -2
	for y := range cv.h {
		for x := range cv.w {
			cl := cv.cells[y*cv.w+x]
			if dissolve > 0 && noise(x*7919+y*104729, 3) < dissolve {
				cl = cell{' ', -1, -1}
			}
			if cl.color != fg || cl.bg != bg {
				b.WriteString("\x1b[0m")
				if cl.color >= 0 {
					b.WriteString("\x1b[38;5;" + strconv.Itoa(cl.color) + "m")
				}
				if cl.bg >= 0 {
					b.WriteString("\x1b[48;5;" + strconv.Itoa(cl.bg) + "m")
				}
				fg, bg = cl.color, cl.bg
			}
			b.WriteRune(cl.ch)
		}
		if y < cv.h-1 {
			b.WriteString("\x1b[0m\r\n")
			fg, bg = -2, -2
		}
	}
	b.WriteString("\x1b[0m\x1b[?2026l")
	return b.String()
}

// 3D Claude logo (same renderer as the macOS version): a flat star — 12 tapered rays of uneven
// length around a round core — extruded to a thin slab and ray-cast with perspective. Each cell
// holds two square pixels (▀ with foreground = top, background = bottom); each pixel finds where
// its view ray enters the slab and is lit with diffuse + specular light from the upper left, with
// a bevelled rim. Faces get Claude orange, the extruded edge darker burnt tones.

var rayLengths = []float64{1.0, 0.84, 0.95, 0.80, 0.99, 0.88, 0.83, 0.97, 0.81, 0.93, 0.86, 0.96}

// starShape is positive inside the star outline, negative outside (roughly a distance).
func starShape(x, y float64) float64 {
	best := 0.2 - math.Hypot(x, y) // round core
	n := float64(len(rayLengths))
	k0 := int(math.Floor(math.Atan2(y, x) / (2 * math.Pi) * n))
	for _, k := range []int{k0, k0 + 1} { // the two rays around this angle
		i := ((k % len(rayLengths)) + len(rayLengths)) % len(rayLengths)
		a := (float64(k) + 0.5) / n * 2 * math.Pi
		along, across := x*math.Cos(a)+y*math.Sin(a), math.Abs(-x*math.Sin(a)+y*math.Cos(a))
		l := rayLengths[i]
		halfWidth := 0.1*(1-along/l) + 0.03 // wide at the root, tapering to the tip
		best = math.Max(best, math.Min(halfWidth-across, math.Min(l-along, along)))
	}
	return best
}

type vec struct{ x, y, z float64 }

func rotX(v vec, a float64) vec {
	return vec{v.x, v.y*math.Cos(a) - v.z*math.Sin(a), v.y*math.Sin(a) + v.z*math.Cos(a)}
}
func rotY(v vec, a float64) vec {
	return vec{v.x*math.Cos(a) + v.z*math.Sin(a), v.y, -v.x*math.Sin(a) + v.z*math.Cos(a)}
}
func rotZ(v vec, a float64) vec {
	return vec{v.x*math.Cos(a) - v.y*math.Sin(a), v.x*math.Sin(a) + v.y*math.Cos(a), v.z}
}
func dot(a, b vec) float64 { return a.x*b.x + a.y*b.y + a.z*b.z }
func norm(v vec) vec {
	l := math.Sqrt(dot(v, v))
	return vec{v.x / l, v.y / l, v.z / l}
}

// Dark → bright. Faces: Claude orange (the brand colour sits near 173/209); edge: burnt tones.
var (
	faceTones = []int{52, 88, 124, 131, 167, 173, 173, 209, 216, 223, 224, 230}
	edgeTones = []int{52, 52, 88, 88, 124, 124, 131, 167}
)

// shadeLogo returns the colour of the logo at one pixel, or -1 when the ray misses. (px, py) are
// logo units, y down. Rotation = yaw (vertical axis) · pitch (forward tilt) · spin (own plane).
func shadeLogo(px, py, spin, yaw, pitch float64) int {
	const camDist, half = 3.2, 0.07 // camera distance, slab half-thickness
	toLocal := func(v vec) vec { return rotZ(rotX(rotY(v, -yaw), -pitch), -spin) }
	toWorld := func(v vec) vec { return rotY(rotX(rotZ(v, spin), pitch), yaw) }
	o := toLocal(vec{0, 0, -camDist})
	d := toLocal(norm(vec{px, py, camDist}))
	if math.Abs(d.z) < 1e-6 {
		return -1
	}
	t0, t1 := (-half-o.z)/d.z, (half-o.z)/d.z
	if t0 > t1 {
		t0, t1 = t1, t0
	}
	outward := func(x, y float64) vec { // in-plane normal of the outline
		const e = 0.004
		gx := starShape(x+e, y) - starShape(x-e, y)
		gy := starShape(x, y+e) - starShape(x, y-e)
		return norm(vec{-gx, -gy, 0})
	}
	fx, fy := o.x+d.x*t0, o.y+d.y*t0
	var normal vec
	isFace := false
	if inside := starShape(fx, fy); inside > 0 {
		isFace = true
		faceZ := 1.0
		if d.z > 0 {
			faceZ = -1
		}
		normal = vec{0, 0, faceZ}
		const bevel = 0.035 // the rim rolls toward the edge, so light catches it
		if inside < bevel {
			k, side := inside/bevel, outward(fx, fy)
			normal = norm(vec{side.x * (1 - k), side.y * (1 - k), faceZ * (0.35 + k)})
		}
	} else {
		const steps = 14 // march through the slab looking for the side wall
		hit := false
		var hx, hy float64
		for s := 1; s <= steps; s++ {
			t := t0 + (t1-t0)*float64(s)/steps
			hx, hy = o.x+d.x*t, o.y+d.y*t
			if starShape(hx, hy) > 0 {
				hit = true
				break
			}
		}
		if !hit {
			return -1
		}
		normal = outward(hx, hy)
	}
	n := toWorld(normal)
	light := norm(vec{-0.55, -0.75, -1}) // upper left, in front
	view := norm(vec{-px, -py, -camDist})
	diffuse := math.Max(0, dot(n, light))
	h := norm(vec{light.x + view.x, light.y + view.y, light.z + view.z})
	spec := math.Pow(math.Max(0, dot(n, h)), 24)
	tones, base := edgeTones, 0.15
	if isFace {
		tones, base = faceTones, 0.28
	}
	level := math.Max(0, math.Min(0.999, base+0.62*diffuse+0.55*spec))
	return tones[int(level*float64(len(tones)))]
}

// drawLogo draws the 3D logo centred on cell (cx, cy); radius is the ray length in columns.
func drawLogo(cv *canvas, cx, cy, radius, spin, yaw, pitch float64) {
	if radius < 1 {
		return
	}
	reach := radius * 1.15
	x0, x1 := max(0, int(cx-reach)), min(cv.w-1, int(cx+reach)+1)
	y0, y1 := max(0, int(cy-reach/2)), min(cv.h-1, int(cy+reach/2)+1)
	for y := y0; y <= y1; y++ {
		for x := x0; x <= x1; x++ {
			// Two square pixels per cell: cells are about twice as tall as wide.
			px := (float64(x) + 0.5 - cx) / radius
			top := shadeLogo(px, (float64(y)+0.25-cy)*2/radius, spin, yaw, pitch)
			bottom := shadeLogo(px, (float64(y)+0.75-cy)*2/radius, spin, yaw, pitch)
			switch {
			case top >= 0 && bottom >= 0:
				cv.setBg(x, y, '▀', top, bottom)
			case top >= 0:
				cv.set(x, y, '▀', top)
			case bottom >= 0:
				cv.set(x, y, '▄', bottom)
			}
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
	bigRadius := math.Min(float64(w)*0.2, float64(h)*0.75)
	tagline := []rune("coding agent · Claude · OpenAI · Gemini · OpenRouter · any API")
	footer := []rune("v" + strings.TrimPrefix(version, "v") + " · any key to skip")
	out("\x1b[?1049h\x1b[?25l")
	defer out("\x1b[?25h\x1b[?1049l")
	keyPressed() // drop anything typed before the intro started
	// ctrl-c ends the intro and restores the screen instead of killing the process mid-animation.
	interrupt := make(chan os.Signal, 1)
	signal.Notify(interrupt, os.Interrupt)
	defer signal.Stop(interrupt)
	start := time.Now()

	for {
		t := time.Since(start).Seconds()
		interrupted := false
		select {
		case <-interrupt:
			interrupted = true
		default:
		}
		if t > fadeEnd || interrupted || keyPressed() {
			break
		}
		cv.clear()
		drawStars(cv, t)

		// The starburst: flies in spinning, flares, then settles above the wordmark.
		if t < warpEnd {
			p := easeOutCubic(t / warpEnd)
			if r := 0.5 + (bigRadius-0.5)*p; r >= 1 {
				drawLogo(cv, cx, cy, r, t*3, (1-p)*6*math.Pi, 0.35)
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
				drawLogo(cv, cx, cy+(toY-cy)*p, r, t*2, math.Sin(t*2.2)*0.7*p, 0.35)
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
