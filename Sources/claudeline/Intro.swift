import Foundation

// Startup animation: the Claude starburst drops in, bounces with squash-and-stretch and a floor
// shadow, spins up and zooms until it fills the screen, then the CLAUDELINE wordmark sweeps in
// with an extruded 3D shadow and a moving highlight. Any key skips it.
// Disabled with CLAUDELINE_NO_INTRO=1, and skipped when not on a terminal or the window is too small.

private let wordmark: [String] = {
    let letters: [Character: [String]] = [
        "C": [" ██████╗", "██╔════╝", "██║     ", "██║     ", "╚██████╗", " ╚═════╝"],
        "L": ["██╗     ", "██║     ", "██║     ", "██║     ", "███████╗", "╚══════╝"],
        "A": [" █████╗ ", "██╔══██╗", "███████║", "██╔══██║", "██║  ██║", "╚═╝  ╚═╝"],
        "U": ["██╗   ██╗", "██║   ██║", "██║   ██║", "██║   ██║", "╚██████╔╝", " ╚═════╝ "],
        "D": ["██████╗ ", "██╔══██╗", "██║  ██║", "██║  ██║", "██████╔╝", "╚═════╝ "],
        "E": ["███████╗", "██╔════╝", "█████╗  ", "██╔══╝  ", "███████╗", "╚══════╝"],
        "I": ["██╗", "██║", "██║", "██║", "██║", "╚═╝"],
        "N": ["███╗   ██╗", "████╗  ██║", "██╔██╗ ██║", "██║╚██╗██║", "██║ ╚████║", "╚═╝  ╚═══╝"],
    ]
    return (0..<6).map { row in "CLAUDELINE".map { letters[$0]![row] }.joined() }
}()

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
    func render() -> String {
        var out = "\u{1B}[H"
        out.reserveCapacity(w * h * 4)
        var current = -2
        for y in 0..<h {
            for x in 0..<w {
                let cell = cells[y * w + x]
                if cell.color != current {
                    out += cell.color < 0 ? "\u{1B}[0m" : "\u{1B}[38;5;\(cell.color)m"
                    current = cell.color
                }
                out.append(cell.ch)
            }
            if y < h - 1 { out += "\r\n" }
        }
        return out + "\u{1B}[0m"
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

func playIntro() {
    let env = ProcessInfo.processInfo.environment
    guard env["CLAUDELINE_NO_INTRO"] != "1", isatty(STDOUT_FILENO) != 0, let term = Terminal() else { return }
    let w = term.cols, h = term.rows
    guard w >= 40, h >= 14 else { return }
    let canvas = Canvas(w: w, h: h)
    let fps = 30.0
    let bounceEnd = 1.4, zoomEnd = 2.2, revealEnd = 3.2, holdEnd = 3.9
    let floorY = Double(h) * 0.75
    let small = 7.0
    let cx = Double(w) / 2
    let start = Date()

    while true {
        let t = Date().timeIntervalSince(start)
        if t > holdEnd || term.keyPressed() { break }
        canvas.clear()

        if t < bounceEnd {
            // Drop + decaying bounces, squash on impact, shadow tightening as it lands.
            let p = t / bounceEnd
            let rest = floorY - small / 2
            let height = (rest - small / 2) * exp(-2.6 * p) * abs(cos(p * 3.2 * .pi))
            let cy = rest - height
            let impact = max(0, 1 - height / (small * 0.6)) * 0.35 * exp(-1.5 * p)
            let shadowW = small * (1.1 - 0.5 * min(1, height / max(1, rest)))
            for x in Int(cx - shadowW)...Int(cx + shadowW) { canvas.set(x, Int(floorY) + 1, "▁", 238) }
            // Wobbles around its vertical axis while bouncing, like a coin landing.
            drawLogo(canvas, cx: cx, cy: cy, radius: small, spin: t * 1.5,
                     squashX: 1 + impact, squashY: 1 - impact, yaw: sin(t * 4.5) * 0.9 * exp(-1.2 * p))
        } else if t < zoomEnd {
            // Spin up, rise to the centre and zoom past the edges of the screen.
            let p = easeOutCubic((t - bounceEnd) / (zoomEnd - bounceEnd))
            let target = Double(max(w, h * 2)) * 0.9
            let from = floorY - small / 2
            let cy = from + (Double(h) / 2 - from) * p
            // Two full turns in 3D while it grows past the screen edges.
            drawLogo(canvas, cx: cx, cy: cy, radius: small + (target - small) * p,
                     spin: 2.1 + p * 4, tilt: 0.8 + 0.2 * cos(p * .pi * 2), yaw: p * 4 * .pi)
        } else {
            // Wordmark sweep: columns appear left to right while a highlight band travels across.
            let p = min(1, (t - zoomEnd) / (revealEnd - zoomEnd))
            let lines = w >= wordmark[0].count + 2 ? wordmark : ["c l a u d e l i n e"]
            let width = lines.map(\.count).max()!
            let left = (w - width) / 2, top = (h - lines.count) / 2 + 1
            let shown = Int(Double(width) * easeOutCubic(p))
            let shine = Double(width) * (p * 1.4 - 0.2)
            for (row, line) in lines.enumerated() {
                for (col, ch) in line.enumerated() where col <= shown && ch != " " {
                    let face = ch == "█"
                    let near = abs(Double(col) - shine) < 3
                    let color = face ? (near ? 223 : (row < 3 ? 209 : 173)) : 94   // box-drawing = extruded side
                    canvas.set(left + col, top + row, ch, color)
                }
            }
            // Starburst parked above the wordmark when there's room.
            if top >= 7 { drawLogo(canvas, cx: cx, cy: Double(top) - 4, radius: 5, spin: t * 2, yaw: sin(t * 2.2) * 0.7) }
            if p >= 1 {
                let tag = "coding agent · Claude · OpenAI · Gemini · OpenRouter"
                let tx = max(0, (w - tag.count) / 2)
                for (i, ch) in tag.enumerated() { canvas.set(tx + i, top + lines.count + 1, ch, 244) }
            }
        }

        term.write(canvas.render())
        let next = ((t * fps).rounded(.down) + 1) / fps
        let wait = next - Date().timeIntervalSince(start)
        if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
    }
}
