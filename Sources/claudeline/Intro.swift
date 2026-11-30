import Foundation

// Startup animation, 53 frames at 30 fps (~1.8 s), any key skips it. The frame is a pure function
// of its index, so the macOS and Windows builds draw identical pictures:
//   1. the CLAUDELINE wordmark falls from the top, stretching as it speeds up
//   2. it hits the bottom of the window (squashed: a row dropped, letters spaced wider), rebounds
//      past its resting place and settles centered, with a short pop of wider letter spacing
//   3. version and tagline fade in, then one tip line (a different one each launch)
// Disabled with CLAUDELINE_NO_INTRO=1 or CLAUDELINE_NO_ANIM=1, and skipped when TERM=dumb, when not
// on a terminal, or when the window is too small.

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
    func render() -> String {
        var out = "\u{1B}[?2026h\u{1B}[H"   // synchronized update: no tearing where supported
        out.reserveCapacity(w * h * 6)
        var fg = -2
        for y in 0..<h {
            for x in 0..<w {
                let cell = cells[y * w + x]
                if cell.color != fg {
                    out += "\u{1B}[0m"
                    if cell.color >= 0 { out += "\u{1B}[38;5;\(cell.color)m" }
                    fg = cell.color
                }
                out.append(cell.ch)
            }
            if y < h - 1 { out += "\u{1B}[0m\r\n"; fg = -2 }
        }
        return out + "\u{1B}[0m\u{1B}[?2026l"
    }
}

/// One tip is shown per launch.
private let introTips = [
    "/doctor checks every provider",
    "/model switches models",
    "/remember <fact> keeps it across sessions",
    "ctrl-c stops a reply",
    "/reveal shows a file in the file manager",
    "claudeline --minimal for a one-block prompt",
]

// Top to bottom, warm.
private let letterGradient = [223, 216, 209, 173, 167, 131]
// Dark to light gray for the fade-in.
private let grayRamp = [236, 238, 240, 242, 244, 246, 248, 250]

// Frame numbers (30 fps).
private let fallFrames = 13, impactEnd = 15, riseEnd = 21, settleEnd = 25, popEnd = 29
private let versionStart = 26, taglineStart = 28, tipStart = 36
private let introFrameCount = 53

private func fadeColor(_ f: Int, from start: Int) -> Int? {
    f < start ? nil : grayRamp[min(grayRamp.count - 1, f - start)]
}

private func easeOutQuad(_ t: Double) -> Double { 1 - (1 - t) * (1 - t) }

/// Draws frame `f` (0 ..< introFrameCount) of the intro.
private func drawIntroFrame(_ c: Canvas, _ f: Int, mark: (letters: [Letter], width: Int, height: Int),
                            tip: String, version: String) {
    let w = c.w, h = c.h, mh = mark.height
    c.clear()
    // Wordmark + blank + version + tagline + blank + tip, centered as one block when settled.
    let top = max(0, (h - (mh + 5)) / 2)
    let finalBottom = top + mh
    let apexBottom = max(mh, finalBottom - 3)

    // Where the bottom edge is, how many rows are drawn (squash / stretch), extra letter spacing.
    var bottom = finalBottom, squash = 0, spacing = 0
    if f < fallFrames {
        let u = Double(f + 1) / 14
        bottom = Int((Double(h) * u * u).rounded())
        if u > 0.5 { squash = 1 }                       // stretched while falling fast
    } else if f < impactEnd {
        bottom = h; squash = -1; spacing = 1            // impact: a row short, letters wider
    } else if f < riseEnd {
        let e = easeOutQuad(Double(f - impactEnd + 1) / 6)
        bottom = Int((Double(h) - Double(h - apexBottom) * e).rounded())
    } else if f < settleEnd {
        let v = Double(f - riseEnd + 1) / 4
        bottom = Int((Double(apexBottom) + Double(finalBottom - apexBottom) * v * v).rounded())
    } else if f < popEnd {
        spacing = 1                                     // a slight scale-up before settling
    }
    if mark.width + 9 * spacing > w - 2 { spacing = 0 }
    if mh == 1 { squash = 0 }

    var src = Array(0..<mh)
    if squash > 0 { src.insert(mh / 2, at: mh / 2) }
    if squash < 0 { src.remove(at: mh / 2) }
    let width = mark.width + 9 * spacing
    let left = (w - width) / 2
    for (row, s) in src.enumerated() {
        let color = letterGradient[mh == 1 ? 2 : s * (letterGradient.count - 1) / (mh - 1)]
        for (k, letter) in mark.letters.enumerated() {
            for (col, ch) in letter.rows[s].enumerated() where ch != " " {
                c.set(left + letter.x + k * spacing + col, bottom - src.count + row, ch, color)
            }
        }
    }

    func centered(_ text: String, row: Int, color: Int) {
        let x = max(0, (w - text.count) / 2)
        for (i, ch) in text.enumerated() { c.set(x + i, row, ch, color) }
    }
    if let color = fadeColor(f, from: versionStart) { centered(version, row: finalBottom + 1, color: color) }
    if let color = fadeColor(f, from: taglineStart) {
        centered("coding agent · Claude · OpenAI · Gemini · OpenRouter · any API", row: finalBottom + 2, color: color)
    }
    if let color = fadeColor(f, from: tipStart) {
        let line = "Tip: " + tip
        let x = max(0, (w - line.count) / 2)
        for (i, ch) in line.enumerated() { c.set(x + i, finalBottom + 4, ch, i < 4 ? 173 : color) }
    }
}

func playIntro() {
    let env = ProcessInfo.processInfo.environment
    guard env["CLAUDELINE_NO_INTRO"] != "1", env["CLAUDELINE_NO_ANIM"] != "1", env["TERM"] != "dumb",
          isatty(STDOUT_FILENO) != 0, let term = Terminal() else { return }
    let w = term.cols, h = term.rows
    guard w >= 40, h >= 14 else { return }
    let canvas = Canvas(w: w, h: h)
    let fps = 30.0
    let mark = wordmarkLetters(maxWidth: w)
    let tip = introTips.randomElement()!
    let start = Date()

    while true {
        let t = Date().timeIntervalSince(start)
        let f = Int(t * fps)
        if f >= introFrameCount || term.keyPressed() { break }
        drawIntroFrame(canvas, f, mark: mark, tip: tip, version: "v\(claudelineVersion)")
        term.write(canvas.render())
        let wait = Double(f + 1) / fps - Date().timeIntervalSince(start)
        if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
    }
}
