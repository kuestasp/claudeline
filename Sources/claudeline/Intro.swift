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

private struct Cell { var ch: Character = " "; var color: Int = -1; var bg: Int = -1 }

private final class Canvas {
    let w: Int, h: Int
    var cells: [Cell]
    init(w: Int, h: Int) { self.w = w; self.h = h; cells = Array(repeating: Cell(), count: w * h) }
    func clear() { for i in cells.indices { cells[i] = Cell() } }
    func set(_ x: Int, _ y: Int, _ ch: Character, _ color: Int, bg: Int = -1) {
        guard x >= 0, y >= 0, x < w, y < h else { return }
        cells[y * w + x] = Cell(ch: ch, color: color, bg: bg)
    }
    /// Draws the frame; `dissolve` (0…1) blanks a growing, scattered share of the cells.
    func render(dissolve: Double = 0) -> String {
        var out = "\u{1B}[?2026h\u{1B}[H"   // synchronized update: no tearing where supported
        out.reserveCapacity(w * h * 6)
        var fg = -2, bg = -2
        for y in 0..<h {
            for x in 0..<w {
                var cell = cells[y * w + x]
                if dissolve > 0, noise(x * 7919 + y * 104_729, 3) < dissolve { cell = Cell() }
                if cell.color != fg || cell.bg != bg {
                    out += "\u{1B}[0m"
                    if cell.color >= 0 { out += "\u{1B}[38;5;\(cell.color)m" }
                    if cell.bg >= 0 { out += "\u{1B}[48;5;\(cell.bg)m" }
                    fg = cell.color; bg = cell.bg
                }
                out.append(cell.ch)
            }
            if y < h - 1 { out += "\u{1B}[0m\r\n"; fg = -2; bg = -2 }
        }
        return out + "\u{1B}[0m\u{1B}[?2026l"
    }
}

// MARK: - 3D Claude logo
//
// The starburst is a solid: a flat star (12 tapered, rounded rays of uneven length around a core)
// extruded to a thin slab. Each frame it's ray-cast with perspective: every character cell holds two
// square pixels (upper half block ▀ with foreground = top pixel, background = bottom pixel), each
// pixel finds where its view ray first enters the slab, and that point is lit with diffuse +
// specular light from the upper left. Faces get Claude orange, the extruded edge a darker burnt tone.

private let rayLengths: [Double] = [1.0, 0.84, 0.95, 0.80, 0.99, 0.88, 0.83, 0.97, 0.81, 0.93, 0.86, 0.96]

/// Positive inside the star outline, negative outside (roughly a distance, in logo units).
private func starShape(_ x: Double, _ y: Double) -> Double {
    let r = (x * x + y * y).squareRoot()
    var best = 0.2 - r                                        // round core
    let n = Double(rayLengths.count)
    let theta = atan2(y, x)
    let k0 = Int((theta / (2 * .pi) * n).rounded(.down))
    for k in [k0, k0 + 1] {                                   // the two rays around this angle
        let i = ((k % rayLengths.count) + rayLengths.count) % rayLengths.count
        let a = (Double(k) + 0.5) / n * 2 * .pi
        let along = x * cos(a) + y * sin(a), across = abs(-x * sin(a) + y * cos(a))
        let len = rayLengths[i]
        let halfWidth = 0.1 * (1 - along / len) + 0.03      // wide at the root, tapering to the tip
        best = max(best, min(halfWidth - across, len - along, along))
    }
    return best
}

private struct Vec { var x, y, z: Double }
private func rotX(_ v: Vec, _ a: Double) -> Vec { Vec(x: v.x, y: v.y * cos(a) - v.z * sin(a), z: v.y * sin(a) + v.z * cos(a)) }
private func rotY(_ v: Vec, _ a: Double) -> Vec { Vec(x: v.x * cos(a) + v.z * sin(a), y: v.y, z: -v.x * sin(a) + v.z * cos(a)) }
private func rotZ(_ v: Vec, _ a: Double) -> Vec { Vec(x: v.x * cos(a) - v.y * sin(a), y: v.x * sin(a) + v.y * cos(a), z: v.z) }
private func dot(_ a: Vec, _ b: Vec) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }
private func norm(_ v: Vec) -> Vec { let l = dot(v, v).squareRoot(); return Vec(x: v.x / l, y: v.y / l, z: v.z / l) }

// Dark → bright. Faces: Claude orange (the brand colour sits near 173/209); edge: burnt tones.
private let faceTones = [52, 88, 124, 131, 167, 173, 173, 209, 216, 223, 224, 230]
private let edgeTones = [52, 52, 88, 88, 124, 124, 131, 167]

/// Colour of the logo at one pixel, or -1 when the ray misses. (px, py) are logo units, y down.
/// Object rotation = yaw (around the vertical axis) · pitch (forward tilt) · spin (in its own plane).
private func shadeLogo(_ px: Double, _ py: Double, spin: Double, yaw: Double, pitch: Double) -> Int {
    let camDist = 3.2, half = 0.07                            // camera distance, slab half-thickness
    // World ray from the camera through the pixel, then into the object's frame (inverse rotation).
    func toLocal(_ v: Vec) -> Vec { rotZ(rotX(rotY(v, -yaw), -pitch), -spin) }
    func toWorld(_ v: Vec) -> Vec { rotY(rotX(rotZ(v, spin), pitch), yaw) }
    let o = toLocal(Vec(x: 0, y: 0, z: -camDist))
    let d = toLocal(norm(Vec(x: px, y: py, z: camDist)))
    guard abs(d.z) > 1e-6 else { return -1 }
    var t0 = (-half - o.z) / d.z, t1 = (half - o.z) / d.z
    if t0 > t1 { swap(&t0, &t1) }
    func outward(_ x: Double, _ y: Double) -> Vec {           // in-plane normal of the outline
        let e = 0.004
        let gx = starShape(x + e, y) - starShape(x - e, y)
        let gy = starShape(x, y + e) - starShape(x, y - e)
        return norm(Vec(x: -gx, y: -gy, z: 0))
    }
    // Entering through a face?
    let fx = o.x + d.x * t0, fy = o.y + d.y * t0
    var normal: Vec
    let isFace: Bool
    let inside = starShape(fx, fy)
    if inside > 0 {
        isFace = true
        let face = Vec(x: 0, y: 0, z: d.z > 0 ? -1 : 1)
        // Bevelled rim: near the outline the surface rolls toward the edge, so light catches it.
        let bevel = 0.035
        if inside < bevel {
            let k = inside / bevel, side = outward(fx, fy)
            normal = norm(Vec(x: side.x * (1 - k), y: side.y * (1 - k), z: face.z * (0.35 + k)))
        } else {
            normal = face
        }
    } else {
        // Otherwise march through the slab looking for the side wall.
        let steps = 14
        var hit: (Double, Double)?
        for s in 1...steps {
            let t = t0 + (t1 - t0) * Double(s) / Double(steps)
            let x = o.x + d.x * t, y = o.y + d.y * t
            if starShape(x, y) > 0 { hit = (x, y); break }
        }
        guard let (hx, hy) = hit else { return -1 }
        isFace = false
        normal = outward(hx, hy)
    }
    let n = toWorld(normal)
    let light = norm(Vec(x: -0.55, y: -0.75, z: -1))          // upper left, in front
    let view = Vec(x: -px, y: -py, z: -camDist)
    let diffuse = max(0, dot(n, light))
    let h = norm(Vec(x: light.x + norm(view).x, y: light.y + norm(view).y, z: light.z + norm(view).z))
    let spec = pow(max(0, dot(n, h)), 24)
    let tones = isFace ? faceTones : edgeTones
    let level = max(0, min(0.999, (isFace ? 0.28 : 0.15) + 0.62 * diffuse + 0.55 * spec))
    return tones[Int(level * Double(tones.count))]
}

/// Draws the 3D logo centred on cell (cx, cy); `radius` is the ray length in columns.
private func drawLogo(_ c: Canvas, cx: Double, cy: Double, radius: Double, spin: Double,
                      yaw: Double = 0, pitch: Double = 0.35) {
    guard radius >= 1 else { return }
    let reach = radius * 1.15
    let x0 = max(0, Int(cx - reach)), x1 = min(c.w - 1, Int(cx + reach) + 1)
    let y0 = max(0, Int(cy - reach / 2)), y1 = min(c.h - 1, Int(cy + reach / 2) + 1)
    guard x0 <= x1, y0 <= y1 else { return }
    for y in y0...y1 {
        for x in x0...x1 {
            // Two square pixels per cell: cells are about twice as tall as wide.
            let px = (Double(x) + 0.5 - cx) / radius
            let top = shadeLogo(px, (Double(y) + 0.25 - cy) * 2 / radius, spin: spin, yaw: yaw, pitch: pitch)
            let bottom = shadeLogo(px, (Double(y) + 0.75 - cy) * 2 / radius, spin: spin, yaw: yaw, pitch: pitch)
            switch (top >= 0, bottom >= 0) {
            case (true, true): c.set(x, y, "▀", top, bg: bottom)
            case (true, false): c.set(x, y, "▀", top)
            case (false, true): c.set(x, y, "▄", bottom)
            default: break
            }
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
    let bigRadius = min(Double(w) * 0.2, Double(h) * 0.75)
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
