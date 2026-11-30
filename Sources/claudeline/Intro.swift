import Foundation

// Startup animation, about 4.5 s, any key skips it:
//   1. warp: stars stream past while the 3D Claude starburst flies in from the distance, spinning
//   2. burst: it flares with a shockwave and a spray of sparks, then floats up to its resting spot
//   3. the CLAUDELINE letters drop in one by one and bounce; a highlight sweeps across them
//   4. the tagline types itself out, then the frame dissolves into the app
// Disabled with CLAUDELINE_NO_INTRO=1, and skipped when not on a terminal or the window is too small.

private let letterGlyphs: [Character: [String]] = [
    "C": [" ██████╗", "██╔════╝", "██║     ", "██║     ", "╚██████╗", " ╚═════╝"],
    "L": ["██╗     ", "██║     ", "██║     ", "██║     ", "███████╗", "╚══════╝"],
    "A": [" █████╗ ", "██╔══██╗", "███████║", "██╔══██║", "██║  ██║", "╚═╝  ╚═╝"],
    "U": ["██╗   ██╗", "██║   ██║", "██║   ██║", "██║   ██║", "╚██████╔╝", " ╚═════╝ "],
    "D": ["██████╗ ", "██╔══██╗", "██║  ██║", "██║  ██║", "██████╔╝", "╚═════╝ "],
    "E": ["███████╗", "██╔════╝", "█████╗  ", "██╔══╝  ", "███████╗", "╚══════╝"],
    "I": ["██╗", "██║", "██║", "██║", "██║", "╚═╝"],
    "N": ["███╗   ██╗", "████╗  ██║", "██╔██╗ ██║", "██║╚██╗██║", "██║ ╚████║", "╚═╝  ╚═══╝"],
]

/// One letter of the wordmark: its rows and the column where it starts.
private struct Letter { let rows: [[Character]]; let x: Int }

/// Big block letters when the window is wide enough, otherwise spaced lowercase on one row.
private func wordmarkLetters(maxWidth: Int) -> (letters: [Letter], width: Int, height: Int) {
    var letters: [Letter] = [], x = 0
    for ch in "CLAUDELINE" {
        let rows = letterGlyphs[ch]!.map(Array.init)
        letters.append(Letter(rows: rows, x: x)); x += rows[0].count
    }
    if x <= maxWidth - 2 { return (letters, x, 6) }
    letters = "claudeline".enumerated().map { Letter(rows: [[$0.element]], x: $0.offset * 2) }
    return (letters, 19, 1)
}

private struct Cell { var ch: Character = " "; var color: Int = -1 }

private final class Canvas {
    let w: Int, h: Int
    var cells: [Cell]
    init(w: Int, h: Int) { self.w = w; self.h = h; cells = Array(repeating: Cell(), count: w * h) }
    func clear() { for i in cells.indices { cells[i] = Cell() } }
    func set(_ x: Int, _ y: Int, _ ch: Character, _ color: Int) {
        guard x >= 0, y >= 0, x < w, y < h else { return }
        cells[y * w + x] = Cell(ch: ch, color: color)
    }
    /// Draws the frame; `dissolve` (0…1) blanks a growing, scattered share of the cells.
    func render(dissolve: Double = 0) -> String {
        var out = "\u{1B}[?2026h\u{1B}[H"   // synchronized update: no tearing where supported
        out.reserveCapacity(w * h * 4)
        var current = -2
        for y in 0..<h {
            for x in 0..<w {
                var cell = cells[y * w + x]
                if dissolve > 0, noise(x * 7919 + y * 104_729, 3) < dissolve { cell = Cell() }
                if cell.color != current {
                    out += cell.color < 0 ? "\u{1B}[0m" : "\u{1B}[38;5;\(cell.color)m"
                    current = cell.color
                }
                out.append(cell.ch)
            }
            if y < h - 1 { out += "\r\n" }
        }
        return out + "\u{1B}[0m\u{1B}[?2026l"
    }
}

// Shading ramp and Claude-orange palette, dark → bright; darker tones for the extruded side.
private let ramp: [Character] = Array("░▒▒▓▓██")
private let oranges = [94, 130, 166, 172, 173, 208, 209, 215, 216]
private let sideTones = [52, 52, 88, 94, 130]

/// Draws the Claude starburst as a 3D token: `yaw` turns it around the vertical axis (it narrows
/// edge-on and darkens from behind), and a darker copy offset down-right gives it thickness.
/// Coordinates are character cells; rows count double so the shape stays round.
private func drawLogo(_ c: Canvas, cx: Double, cy: Double, radius: Double, spin: Double,
                      squashX: Double = 1, squashY: Double = 1, tilt: Double = 1, yaw: Double = 0) {
    let facing = cos(yaw)
    let width = max(0.08, abs(facing))
    let thickness = max(0.8, radius * 0.11)
    // Back face / side wall first, shifted toward the turning edge and down (light is upper left).
    let sideShift = abs(sin(yaw)) > 0.15 ? thickness * sin(yaw) : thickness
    starburst(c, cx: cx + sideShift, cy: cy + thickness * 0.45, radius: radius, spin: spin,
              sx: squashX * width, sy: squashY, tilt: tilt, side: true, dim: 1)
    // Front face; seen from behind it's dimmer.
    let dim = facing < 0 ? 0.6 : 0.78 + 0.22 * facing
    starburst(c, cx: cx, cy: cy, radius: radius, spin: spin,
              sx: squashX * width, sy: squashY, tilt: tilt, side: false, dim: dim)
}

private func starburst(_ c: Canvas, cx: Double, cy: Double, radius: Double, spin: Double,
                       sx: Double, sy: Double, tilt: Double, side: Bool, dim: Double) {
    let rays = 11.0
    let rx = radius * sx, ry = radius * sy * tilt / 2
    let x0 = max(0, Int(cx - rx) - 1), x1 = min(c.w - 1, Int(cx + rx) + 1)
    let y0 = max(0, Int(cy - ry) - 1), y1 = min(c.h - 1, Int(cy + ry) + 1)
    guard x0 <= x1, y0 <= y1 else { return }
    for y in y0...y1 {
        for x in x0...x1 {
            let dx = (Double(x) - cx) / sx
            let dy = (Double(y) - cy) * 2 / (sy * tilt)
            let r = (dx * dx + dy * dy).squareRoot() / radius
            if r > 1 { continue }
            let theta = atan2(dy, dx) + spin
            var f = theta * rays / (2 * .pi)
            f -= f.rounded(.down)
            let angular = min(f, 1 - f)                    // 0 on a ray's centre line
            let halfWidth = 0.5 * pow(1 - r, 0.9) + 0.03   // thick at the base, tapering to a point
            guard r < 0.3 || angular < halfWidth else { continue }
            if side {
                let s = max(0, min(0.999, 1 - r * 0.6))
                c.set(x, y, s > 0.5 ? "█" : "▓", sideTones[Int(s * Double(sideTones.count))])
                continue
            }
            // Bright core and ray ridges, light from the upper left.
            let light = 0.65 - 0.35 * (dx + dy) / (radius * 1.4)
            let ridge = r < 0.3 ? 1 : 1 - angular / max(halfWidth, 0.001)
            let b = max(0, min(0.999, (1.05 - r * 0.55) * light * (0.55 + 0.45 * ridge) * dim))
            c.set(x, y, ramp[Int(b * Double(ramp.count))], oranges[Int(b * Double(oranges.count))])
        }
    }
}

private func easeOutCubic(_ t: Double) -> Double { 1 - pow(1 - t, 3) }
private func clamp01(_ t: Double) -> Double { max(0, min(1, t)) }

private func easeOutBounce(_ t: Double) -> Double {
    let n = 7.5625, d = 2.75
    if t < 1 / d { return n * t * t }
    if t < 2 / d { let u = t - 1.5 / d; return n * u * u + 0.75 }
    if t < 2.5 / d { let u = t - 2.25 / d; return n * u * u + 0.9375 }
    let u = t - 2.625 / d; return n * u * u + 0.984375
}

/// Deterministic pseudo-random number in [0, 1) for (index, salt): same picture every run, no state.
private func noise(_ i: Int, _ salt: Int) -> Double {
    var z = UInt64(bitPattern: Int64(i)) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(salt) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    z ^= z >> 31
    return Double(z >> 11) / Double(1 << 53)
}

// Timeline, seconds.
private let warpEnd = 1.3, burstEnd = 2.1, dropStart = 2.0, typeStart = 3.15, holdEnd = 4.4, fadeEnd = 4.7

/// Stars flying toward the viewer; fast during the warp, a slow drift afterwards.
private func drawStars(_ c: Canvas, t: Double) {
    let count = c.w * c.h / 40
    let calm = t > warpEnd + 0.4   // after the burst the stars fade into the background
    let travel = t < warpEnd ? 1.9 * warpEnd * easeOutCubic(t / warpEnd) : 1.9 * warpEnd + 0.12 * (t - warpEnd)
    let cx = Double(c.w) / 2, cy = Double(c.h) / 2
    for i in 0..<count {
        let sx = noise(i, 1) * 2 - 1, sy = noise(i, 2) * 2 - 1
        let depth = travel + noise(i, 4)
        let z = 1 - (depth - depth.rounded(.down)) * 0.97          // 1 far … 0.03 near
        let x = cx + sx / z * cx * 0.5, y = cy + sy / z * cy * 0.5
        let near = 1 - z
        let (ch, color): (Character, Int) = near > 0.8 ? ("•", 255) : near > 0.55 ? ("∙", 250) : near > 0.3 ? ("·", 245) : ("·", 239)
        c.set(Int(x), Int(y), ch, calm ? min(color, 239) : color)
        // Streak behind fast stars during the warp.
        if t < warpEnd + 0.2, near > 0.5 {
            c.set(Int(cx + (x - cx) * 0.88), Int(cy + (y - cy) * 0.88), "·", 240)
        }
    }
}

/// Shockwave ring and spark spray from the burst at `warpEnd`.
private func drawBurst(_ c: Canvas, t: Double, cx: Double, cy: Double) {
    let tau = t - warpEnd
    guard tau >= 0, tau < 1.6 else { return }
    if tau < 0.6 {
        let p = easeOutCubic(tau / 0.6)
        let r = 6 + p * Double(max(c.w, c.h * 2)) * 0.55
        let color = [231, 229, 223, 216, 180, 138, 239][min(6, Int(p * 7))]
        let steps = Int(r * 6)
        for s in 0..<steps {
            let a = Double(s) / Double(steps) * 2 * .pi
            c.set(Int(cx + cos(a) * r), Int(cy + sin(a) * r / 2), p < 0.5 ? "░" : "·", color)
        }
    }
    let sparkColors = [94, 130, 173, 209, 215, 222, 229, 231]
    for i in 0..<90 {
        let life = 0.6 + noise(i, 11) * 0.9
        guard tau < life else { continue }
        let a = noise(i, 12) * 2 * .pi, speed = 14 + noise(i, 13) * 34
        let drag = 2.2, k = (1 - exp(-drag * tau)) / drag
        let x = cx + cos(a) * speed * k
        let y = cy + sin(a) * speed * 0.5 * k + 7 * tau * tau        // gravity pulls sparks down
        let left = 1 - tau / life
        let ch: Character = left > 0.7 ? "✦" : left > 0.4 ? "•" : left > 0.2 ? "∙" : "·"
        c.set(Int(x), Int(y), ch, sparkColors[min(7, Int(left * 8))])
    }
}

func playIntro() {
    let env = ProcessInfo.processInfo.environment
    guard env["CLAUDELINE_NO_INTRO"] != "1", isatty(STDOUT_FILENO) != 0, let term = Terminal() else { return }
    let w = term.cols, h = term.rows
    guard w >= 40, h >= 14 else { return }
    let canvas = Canvas(w: w, h: h)
    let fps = 30.0
    let cx = Double(w) / 2, cy = Double(h) / 2
    let mark = wordmarkLetters(maxWidth: w)
    let left = (w - mark.width) / 2, top = (h - mark.height) / 2 + 1
    let parked = top >= 7                    // room for the small logo above the letters
    let bigRadius = min(9, Double(h) * 0.42)
    let tagline = "coding agent · Claude · OpenAI · Gemini · OpenRouter · any API"
    let footer = "v\(claudelineVersion) · any key to skip"
    let start = Date()

    while true {
        let t = Date().timeIntervalSince(start)
        if t > fadeEnd || term.keyPressed() { break }
        canvas.clear()
        drawStars(canvas, t: t)

        // The starburst: flies in spinning, flares, then settles above the wordmark.
        if t < warpEnd {
            let p = easeOutCubic(t / warpEnd)
            let r = 0.5 + (bigRadius - 0.5) * p
            if r >= 1 { drawLogo(canvas, cx: cx, cy: cy, radius: r, spin: t * 3, yaw: (1 - p) * 6 * .pi) }
        } else {
            drawBurst(canvas, t: t, cx: cx, cy: cy)
            let p = easeOutCubic(clamp01((t - warpEnd) / (burstEnd - warpEnd)))
            let pulse = 1 + 0.18 * exp(-12 * (t - warpEnd)) // flare on the burst
            let toY = parked ? Double(top) - 4 : cy, toR = parked ? 5.0 : 0
            let r = (bigRadius + (toR - bigRadius) * p) * pulse
            if r >= 1 {
                drawLogo(canvas, cx: cx, cy: cy + (toY - cy) * p, radius: r, spin: t * 2,
                         yaw: sin(t * 2.2) * 0.7 * p)
            }
        }

        // Letters drop in one by one with a bounce; the highlight sweeps once they've landed.
        if t >= dropStart {
            let shine = Double(mark.width) * (clamp01((t - typeStart + 0.05) / 0.6) * 1.4 - 0.2)
            for (k, letter) in mark.letters.enumerated() {
                let q = clamp01((t - dropStart - Double(k) * 0.07) / 0.5)
                guard q > 0 else { continue }
                let drop = Int((Double(top + mark.height + 2) * (1 - easeOutBounce(q))).rounded())
                for (row, line) in letter.rows.enumerated() {
                    for (col, ch) in line.enumerated() {
                        let x = letter.x + col
                        // Spaces inside a letter are drawn too, so stars don't show through it.
                        guard ch != " " else { canvas.set(left + x, top + row - drop, " ", -1); continue }
                        let face = ch == "█" || mark.height == 1
                        let color = !face ? 94 : abs(Double(x) - shine) < 3 ? 223 : (row < 3 ? 209 : 173)
                        canvas.set(left + x, top + row - drop, ch, color)
                    }
                }
            }
        }

        // Tagline types itself out with a blinking cursor, then the version line.
        if t >= typeStart {
            let typed = min(tagline.count, Int((t - typeStart) * 75))
            let ty = top + mark.height + 1, tx = max(0, (w - tagline.count) / 2)
            for (i, ch) in tagline.prefix(typed).enumerated() { canvas.set(tx + i, ty, ch, 250) }
            if typed < tagline.count || Int(t * 3) % 2 == 0 { canvas.set(tx + typed, ty, "▌", 209) }
            if typed == tagline.count {
                let fx = max(0, (w - footer.count) / 2)
                for (i, ch) in footer.enumerated() { canvas.set(fx + i, ty + 2, ch, 240) }
            }
        }

        term.write(canvas.render(dissolve: clamp01((t - holdEnd) / (fadeEnd - holdEnd))))
        let next = ((t * fps).rounded(.down) + 1) / fps
        let wait = next - Date().timeIntervalSince(start)
        if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
    }
}
