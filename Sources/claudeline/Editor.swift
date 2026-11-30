import Foundation

// Input line with live slash-command suggestions: typing "/" lists every command under the
// prompt and narrows the list as you type. ↑↓ select, Tab completes, Enter runs, Esc hides.
// Also: ←→, ctrl-a/e (home/end), ctrl-u (clear), ↑↓ history, ctrl-c (clear line), ctrl-d (quit on empty).

/// Terminal columns one character takes: 0 for controls and combining marks, 2 for CJK and emoji.
/// (wcwidth returns -1 for everything non-ASCII in the C locale a Swift binary runs in.)
private func charWidth(_ ch: Character) -> Int {
    guard let scalar = ch.unicodeScalars.first else { return 0 }
    let v = scalar.value
    if v < 0x20 || (0x7F..<0xA0).contains(v) { return 0 }
    if v < 0x300 { return 1 }
    if (0x300...0x36F).contains(v) || (0x200B...0x200F).contains(v) || (0xFE00...0xFE0F).contains(v) { return 0 }
    let wide: [ClosedRange<UInt32>] = [0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F,
                                       0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F680...0x1F6FF,
                                       0x1F900...0x1F9FF, 0x20000...0x3FFFD]
    return wide.contains { $0.contains(v) } ? 2 : 1
}

/// Splits a string into display tokens: each ANSI escape sequence (width 0) and each visible character.
private func displayTokens(_ s: String) -> [(text: String, width: Int)] {
    let chars = Array(s)
    var tokens: [(text: String, width: Int)] = []
    var i = 0
    while i < chars.count {
        if chars[i] == "\u{1B}", i + 1 < chars.count, chars[i + 1] == "[" {
            var j = i + 2
            while j < chars.count, !(chars[j].isASCII && chars[j].isLetter) { j += 1 }
            let end = min(j, chars.count - 1)
            tokens.append((String(chars[i...end]), 0))
            i = end + 1
        } else {
            tokens.append((String(chars[i]), charWidth(chars[i])))
            i += 1
        }
    }
    return tokens
}

private func visibleWidth(_ s: String) -> Int {
    displayTokens(s).reduce(0) { $0 + $1.width }
}

/// Shortens a prompt to `width` columns by cutting the middle ("✻ prov · long mod… ❯ "): the start and the
/// last two characters stay, escape sequences are all kept so colours still close.
private func fitPrompt(_ s: String, to width: Int) -> String {
    let tokens = displayTokens(s)
    guard tokens.reduce(0, { $0 + $1.width }) > width else { return s }
    let tailColumns = 2
    let headColumns = max(0, width - tailColumns - 1)
    let visible = tokens.indices.filter { tokens[$0].width > 0 }
    var keep = Set<Int>()
    var used = 0
    for i in visible {
        if used + tokens[i].width > headColumns { break }
        used += tokens[i].width
        keep.insert(i)
    }
    used = 0
    for i in visible.reversed() {
        if used + tokens[i].width > tailColumns { break }
        used += tokens[i].width
        keep.insert(i)
    }
    var out = ""
    var cut = false
    for (i, token) in tokens.enumerated() {
        if token.width == 0 || keep.contains(i) { out += token.text } else if !cut { out += "…"; cut = true }
    }
    return out
}

/// What the editor draws for a buffer character: tabs become a space, newlines ⏎, other control bytes ·.
private func glyph(_ ch: Character) -> Character {
    if ch == "\n" { return "⏎" }
    if ch == "\t" { return " " }
    if let v = ch.unicodeScalars.first?.value, v < 32 || v == 127 { return "·" }
    return ch
}

private func terminalColumns() -> Int {
    var ws = winsize()
    return ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 ? Int(ws.ws_col) : 80
}

private func writeOut(_ s: String) {
    FileHandle.standardOutput.write(Data(s.utf8))
}

/// Commands to suggest for the current input, best matches first.
func slashSuggestions(for input: String, in commands: [SlashCommand]) -> [SlashCommand] {
    guard input.hasPrefix("/") else { return [] }
    let lower = input.lowercased()
    let prefix = commands.filter { $0.name.hasPrefix(lower) || lower.hasPrefix($0.name + " ") }
    if !prefix.isEmpty { return prefix }
    let word = String(lower.dropFirst())
    return commands.filter { $0.name.contains(word) || $0.help.lowercased().contains(word) }
}

final class LineEditor {
    private var history: [String] = []
    private let commands: [SlashCommand]

    init(commands: [SlashCommand]) { self.commands = commands }

    /// Returns the entered line, or nil on ctrl-d with an empty line / end of input.
    func read(prompt: String) -> String? {
        var original = termios()
        guard isatty(STDIN_FILENO) != 0, tcgetattr(STDIN_FILENO, &original) == 0 else {
            // Not interactive (piped input): plain line reading.
            print(prompt, terminator: ""); fflush(stdout)
            return readLine()
        }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG | IEXTEN)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)   // TCSANOW keeps anything typed ahead
        // Bracketed paste: a multi-line paste arrives as one input instead of one message per line.
        writeOut("\u{1B}[?2004h")
        defer { writeOut("\u{1B}[?2004l"); tcsetattr(STDIN_FILENO, TCSANOW, &original) }

        var buffer: [Character] = []
        var cursor = 0
        var selected = 0
        var menuHidden = false
        var historyIndex = history.count
        var draft: [Character] = []

        func suggestions() -> [SlashCommand] {
            menuHidden ? [] : slashSuggestions(for: String(buffer), in: commands)
        }

        func render(showMenu: Bool = true) {
            let cols = terminalColumns()
            // A prompt wider than the terminal wraps and every redraw leaves a copy behind: keep room for typing.
            let fitted = fitPrompt(prompt, to: max(4, cols - 21))
            let promptWidth = visibleWidth(fitted)
            // Keep the cursor visible on long input by scrolling the text horizontally (in columns, not characters).
            let room = max(10, cols - promptWidth - 1)
            var start = cursor, beforeCursor = 0
            while start > 0 {
                let w = charWidth(glyph(buffer[start - 1]))
                if beforeCursor + w > room - 1 { break }
                beforeCursor += w
                start -= 1
            }
            var end = cursor, used = beforeCursor
            while end < buffer.count {
                let w = charWidth(glyph(buffer[end]))
                if used + w > room { break }
                used += w
                end += 1
            }
            let shown = String(buffer[start..<end].map(glyph))
            var out = "\r\u{1B}[J" + fitted + shown

            let items = showMenu ? suggestions() : []
            var lines = 0
            if !items.isEmpty {
                let maxRows = 8
                selected = min(selected, items.count - 1)
                let first = max(0, min(selected - maxRows / 2, items.count - maxRows))
                for (i, cmd) in items.enumerated().dropFirst(first).prefix(maxRows) {
                    let label = padRight("\(cmd.name) \(cmd.args)", 24)
                    let text = String((label + "  " + cmd.help).prefix(max(10, cols - 4)))
                    out += "\r\n" + (i == selected
                        ? "\u{1B}[48;5;173;38;5;255m ❯ \(text) \u{1B}[0m"
                        : "   \u{1B}[1m\(label)\u{1B}[0m  \u{1B}[90m\(String(cmd.help.prefix(max(0, cols - 30))))\u{1B}[0m")
                    lines += 1
                }
                if items.count > maxRows {
                    out += "\r\n   \u{1B}[90m\(items.count) commands · ↑↓ select · tab complete · enter run · esc hide\u{1B}[0m"
                    lines += 1
                } else {
                    out += "\r\n   \u{1B}[90m↑↓ select · tab complete · enter run · esc hide\u{1B}[0m"
                    lines += 1
                }
                out += "\u{1B}[\(lines)A"
            }
            let col = promptWidth + beforeCursor
            out += "\r" + (col > 0 ? "\u{1B}[\(col)C" : "")
            writeOut(out)
        }

        func setBuffer(_ s: String) {
            buffer = Array(s); cursor = buffer.count; selected = 0; menuHidden = false
        }

        func readByte(timeoutTenths: UInt8? = nil) -> UInt8? {
            var t = termios()
            if let timeoutTenths {
                tcgetattr(STDIN_FILENO, &t)
                var q = t
                withUnsafeMutableBytes(of: &q.c_cc) { cc in cc[Int(VMIN)] = 0; cc[Int(VTIME)] = timeoutTenths }
                tcsetattr(STDIN_FILENO, TCSANOW, &q)
            }
            defer { if timeoutTenths != nil { tcsetattr(STDIN_FILENO, TCSANOW, &t) } }
            var b: UInt8 = 0
            return Darwin.read(STDIN_FILENO, &b, 1) == 1 ? b : nil
        }

        render()
        while true {
            guard let b = readByte() else { render(showMenu: false); writeOut("\r\n"); return nil }
            let items = suggestions()

            switch b {
            case 13, 10: // Enter
                let text = String(buffer)
                if let cmd = items.indices.contains(selected) ? items[selected] : nil,
                   !text.contains(" "), text.lowercased() != cmd.name {
                    // Accept the highlighted command; commands that need an argument wait for it.
                    if cmd.args.hasPrefix("<") { setBuffer(cmd.name + " "); render(); continue }
                    setBuffer(cmd.name)
                }
                render(showMenu: false)
                writeOut("\r\n")
                let line = String(buffer)
                if !line.trimmingCharacters(in: .whitespaces).isEmpty, history.last != line { history.append(line) }
                return line
            case 9: // Tab
                if items.indices.contains(selected) {
                    let cmd = items[selected]
                    setBuffer(cmd.name + (cmd.args.isEmpty ? "" : " "))
                }
            case 3: // ctrl-c clears the line
                if buffer.isEmpty { render(showMenu: false); writeOut("\r\n"); return "" }
                setBuffer("")
            case 4: // ctrl-d
                if buffer.isEmpty { render(showMenu: false); writeOut("\r\n"); return nil }
                if cursor < buffer.count { buffer.remove(at: cursor) }
            case 1: cursor = 0
            case 5: cursor = buffer.count
            case 21: setBuffer("")
            case 127, 8:
                if cursor > 0 { buffer.remove(at: cursor - 1); cursor -= 1; selected = 0; menuHidden = false }
            case 27:
                guard let b1 = readByte(timeoutTenths: 1) else { menuHidden = true; break } // lone Esc
                guard b1 == 91 || b1 == 79, var final = readByte(timeoutTenths: 1) else { break }
                // CSI: parameter/intermediate bytes (0x20–0x3F) run until a final byte (0x40–0x7E), so Ctrl/Alt+arrows
                // (ESC [ 1 ; 5 C), PageUp (ESC [ 5 ~) and friends are consumed whole instead of leaking into the text.
                var params: [UInt8] = []
                if b1 == 91 {
                    while final < 0x40 || final > 0x7E {
                        params.append(final)
                        guard params.count < 32, let n = readByte(timeoutTenths: 1) else { final = 0; break }
                        final = n
                    }
                }
                let firstParam = String(decoding: params.prefix { $0 != 59 }, as: UTF8.self)
                switch final {
                case 65: // ↑
                    if !items.isEmpty { selected = max(0, selected - 1) }
                    else if historyIndex > 0 {
                        if historyIndex == history.count { draft = buffer }
                        historyIndex -= 1; buffer = Array(history[historyIndex]); cursor = buffer.count; menuHidden = true
                    }
                case 66: // ↓
                    if !items.isEmpty { selected = min(items.count - 1, selected + 1) }
                    else if historyIndex < history.count {
                        historyIndex += 1
                        buffer = historyIndex == history.count ? draft : Array(history[historyIndex])
                        cursor = buffer.count; menuHidden = true
                    }
                case 67: cursor = min(buffer.count, cursor + 1)
                case 68: cursor = max(0, cursor - 1)
                case 72: cursor = 0
                case 70: cursor = buffer.count
                case 126: // ESC [ n ~
                    switch firstParam {
                    case "3": if cursor < buffer.count { buffer.remove(at: cursor) } // Delete
                    case "1", "7": cursor = 0
                    case "4", "8": cursor = buffer.count
                    case "200": // paste start: insert everything verbatim until ESC [ 2 0 1 ~
                        var pasted: [UInt8] = []
                        let end = Array("\u{1B}[201~".utf8)
                        while let n = readByte(timeoutTenths: 10) {
                            pasted.append(n)
                            if pasted.count >= end.count, Array(pasted.suffix(end.count)) == end {
                                pasted.removeLast(end.count)
                                break
                            }
                        }
                        let text = String(decoding: pasted, as: UTF8.self)
                            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                        for ch in text { buffer.insert(ch, at: cursor); cursor += 1 }
                        selected = 0
                        menuHidden = true
                    default: break
                    }
                default: break
                }
            default:
                guard b >= 32 else { break }
                // Decode one UTF-8 character (pasted text and non-ASCII input).
                var bytes = [b]
                let extra = b >= 0xF0 ? 3 : b >= 0xE0 ? 2 : b >= 0xC0 ? 1 : 0
                for _ in 0..<extra { if let n = readByte(timeoutTenths: 1) { bytes.append(n) } }
                for ch in String(decoding: bytes, as: UTF8.self) { buffer.insert(ch, at: cursor); cursor += 1 }
                selected = 0
                menuHidden = false
            }
            render()
        }
    }
}
