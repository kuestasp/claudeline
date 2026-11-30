import Foundation

// Projects Claude Code knows about (keys of "projects" in ~/.claude.json), plus an
// interactive picker drawn on /dev/tty so the chosen path can go to stdout.

struct Project {
    let path: String
    var name: String { (path as NSString).lastPathComponent }
    let lastActive: Date?
    let tokens7d: Int
}

func loadProjects(withUsage: Bool) -> [Project] {
    let paths = (readClaudeConfig()["projects"] as? [String: Any])?.keys.map { $0 } ?? []
    let weekAgo = Date().addingTimeInterval(-7 * 86400)
    var isDir: ObjCBool = false
    var out: [Project] = []
    for path in paths {
        // Claude desktop's throwaway scratch folders aren't projects anyone wants to reopen.
        if path.contains("/Claude/scratch-workspaces/") { continue }
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
        let dir = transcriptDir(forProject: path)
        var tokens = 0
        if withUsage {
            for t in scanUsage(root: dir, since: weekAgo).values { tokens += t.total }
        }
        out.append(Project(path: path, lastActive: lastActivity(in: dir), tokens7d: tokens))
    }
    return out.sorted { ($0.lastActive ?? .distantPast) > ($1.lastActive ?? .distantPast) }
}

func timeAgo(_ d: Date?) -> String {
    guard let d else { return "never" }
    let s = Int(Date().timeIntervalSince(d))
    switch s {
    case ..<60: return "just now"
    case ..<3600: return "\(s / 60)m ago"
    case ..<86400: return "\(s / 3600)h ago"
    default: return "\(s / 86400)d ago"
    }
}

func padRight(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n - 1)) + "…" : s + String(repeating: " ", count: n - s.count)
}

// MARK: - Raw terminal

final class Terminal {
    let fd: Int32
    private var original = termios()

    init?() {
        fd = open("/dev/tty", O_RDWR)
        guard fd >= 0, tcgetattr(fd, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG)
        tcsetattr(fd, TCSAFLUSH, &raw)
        write("\u{1B}[?1049h\u{1B}[?25l") // alt screen, hide cursor
    }

    deinit {
        write("\u{1B}[?25h\u{1B}[?1049l")
        tcsetattr(fd, TCSAFLUSH, &original)
        close(fd)
    }

    func write(_ s: String) {
        let bytes = Array(s.utf8)
        var off = 0
        bytes.withUnsafeBytes { buf in
            while off < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    var rows: Int {
        var ws = winsize()
        return ioctl(fd, TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0 ? Int(ws.ws_row) : 24
    }

    var cols: Int {
        var ws = winsize()
        return ioctl(fd, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 ? Int(ws.ws_col) : 80
    }

    /// Non-blocking: true if a key was pressed (the key is consumed).
    func keyPressed() -> Bool {
        var t = termios()
        tcgetattr(fd, &t)
        let saved = t
        withUnsafeMutableBytes(of: &t.c_cc) { cc in cc[Int(VMIN)] = 0; cc[Int(VTIME)] = 0 }
        tcsetattr(fd, TCSANOW, &t)
        defer { var s = saved; tcsetattr(fd, TCSANOW, &s) }
        var b: UInt8 = 0
        return read(fd, &b, 1) == 1
    }

    enum Key { case up, down, enter, cancel, backspace, char(Character), other }

    func readKey() -> Key {
        var b: UInt8 = 0
        guard read(fd, &b, 1) == 1 else { return .cancel }
        switch b {
        case 3, 4: return .cancel                       // ctrl-c, ctrl-d
        case 13, 10: return .enter
        case 127, 8: return .backspace
        case 16: return .up                             // ctrl-p
        case 14: return .down                           // ctrl-n
        case 27:
            // Lone ESC cancels; CSI (ESC [ … final) and SS3 (ESC O x) sequences are consumed whole so their
            // tail never lands in the filter. poll() doesn't work on ttys on macOS, so wait for each
            // byte with a 100ms VTIME read instead.
            var t = termios()
            tcgetattr(fd, &t)
            let saved = t
            withUnsafeMutableBytes(of: &t.c_cc) { cc in cc[Int(VMIN)] = 0; cc[Int(VTIME)] = 1 }
            tcsetattr(fd, TCSANOW, &t)
            defer { var s = saved; tcsetattr(fd, TCSANOW, &s) }
            func next() -> UInt8? {
                var byte: UInt8 = 0
                return read(fd, &byte, 1) == 1 ? byte : nil
            }
            guard let intro = next() else { return .cancel }
            guard intro == 91 || intro == 79, var final = next() else { return .other }
            if intro == 91 {
                var count = 0
                while final < 0x40 || final > 0x7E {   // parameter and intermediate bytes
                    count += 1
                    guard count < 32, let n = next() else { return .other }
                    final = n
                }
            }
            return final == 65 ? .up : final == 66 ? .down : .other
        default:
            guard b >= 32, b < 127 else { return .other }
            return .char(Character(UnicodeScalar(b)))
        }
    }
}

/// Returns the chosen project path, or nil if cancelled.
func pickProject(_ projects: [Project]) -> String? {
    let rows = projects.map {
        "\(padRight($0.name, 24)) \(padRight(abbreviatePath($0.path), 44)) \(padRight(timeAgo($0.lastActive), 10)) \($0.tokens7d > 0 ? human($0.tokens7d) + " /7d" : "")"
    }
    return pickList(title: "Claude projects", rows: rows, search: projects.map(\.path)).map { projects[$0].path }
}

/// Full-screen filterable list on /dev/tty. Returns the index of the chosen row, or nil if cancelled.
/// `search` is the text matched by the filter for each row (defaults to the row itself).
func pickList(title: String, rows: [String], search: [String]? = nil, initial: Int = 0) -> Int? {
    guard !rows.isEmpty, let term = Terminal() else { return nil }
    let keys = search ?? rows
    var filter = "", selected = initial, scroll = 0

    while true {
        let shown = rows.indices.filter { filter.isEmpty || keys[$0].localizedCaseInsensitiveContains(filter) }
        selected = min(selected, max(0, shown.count - 1))
        let visible = max(1, term.rows - 5)
        if selected < scroll { scroll = selected }
        if selected >= scroll + visible { scroll = selected - visible + 1 }

        var out = "\u{1B}[H\u{1B}[2J"
        out += "\u{1B}[1;38;5;173m ✻ \(title)\u{1B}[0m  \u{1B}[90m↑↓ move · enter select · type to filter · esc cancel\u{1B}[0m\r\n"
        out += " \u{1B}[90mfilter:\u{1B}[0m \(filter)\u{1B}[90m▏  \(shown.count)/\(rows.count)\u{1B}[0m\r\n\r\n"
        if shown.isEmpty { out += "   \u{1B}[90mno matches\u{1B}[0m\r\n" }
        for (i, row) in shown.enumerated().dropFirst(scroll).prefix(visible) {
            out += i == selected ? "\u{1B}[48;5;173;38;5;255m ❯ \(rows[row]) \u{1B}[0m\r\n" : "   \(rows[row])\r\n"
        }
        term.write(out)

        switch term.readKey() {
        case .up: selected = max(0, selected - 1)
        case .down: selected = min(max(0, shown.count - 1), selected + 1)
        case .enter: if !shown.isEmpty { return shown[selected] }
        case .cancel: return nil
        case .backspace: if !filter.isEmpty { filter.removeLast(); selected = 0 }
        case .char(let ch): filter.append(ch); selected = 0
        case .other: break
        }
    }
}
