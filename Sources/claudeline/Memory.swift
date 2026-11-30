import Foundation

// What claudeline remembers across sessions: memory.md in the config dir, injected into the system prompt.
// Facts are "- " lines; session summaries are "## Session <date>" sections after them.

enum Memory {
    static let maxBytes = 4096
    private static let sessionHeader = "## Session "
    /// Parallel remember calls each read, change and rewrite the file.
    private static let appendLock = NSLock()
    private static let maxSessions = 5

    static var url: URL { claudelineConfigDir.appendingPathComponent("memory.md") }

    /// The memory text, nil when the file is missing or blank.
    static func read(from url: URL = Memory.url) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Keys and bearer tokens never go into a file that is sent to every model.
    static func redact(_ text: String) -> (text: String, changed: Bool) {
        var out = text.replacingOccurrences(of: #"sk-[A-Za-z0-9_-]{20,}"#, with: "[redacted]", options: .regularExpression)
        out = out.replacingOccurrences(of: #"Bearer \S+"#, with: "Bearer [redacted]", options: .regularExpression)
        return (out, out != text)
    }

    /// The fact in a message that starts with "remember ", "remember:" or "remember that "; nil otherwise.
    static func fact(inMessage message: String) -> String? {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        for prefix in ["remember that ", "remember: ", "remember:", "remember "] where lower.hasPrefix(prefix) {
            let rest = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    /// Appends "- <fact>" (one line, secrets removed). Returns nil for an empty fact, else whether anything was redacted.
    @discardableResult
    static func append(_ fact: String, to url: URL = Memory.url) -> Bool? {
        let oneLine = fact.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !oneLine.isEmpty else { return nil }
        let (clean, changed) = redact(oneLine)
        appendLock.lock(); defer { appendLock.unlock() }
        write(cap((read(from: url).map { $0 + "\n" } ?? "") + "- " + clean), to: url)
        return changed
    }

    /// Adds a "## Session <date>" section; only the last 5 are kept. For a future conversation summary.
    static func appendSessionSummary(date: String, text: String, to url: URL = Memory.url) {
        let clean = redact(text.trimmingCharacters(in: .whitespacesAndNewlines)).text
        guard !clean.isEmpty else { return }
        write(cap((read(from: url).map { $0 + "\n\n" } ?? "") + sessionHeader + date + "\n" + clean), to: url)
    }

    static func clear(at url: URL = Memory.url) { write("", to: url) }

    /// Fits memory into 4096 bytes: at most the last 5 sessions, then the oldest "- " facts go first, then the
    /// oldest sessions. Lines are dropped whole, never cut.
    static func cap(_ text: String) -> String {
        var preamble: [String] = []
        var sessions: [[String]] = []
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix(sessionHeader) { sessions.append([line]) }
            else if sessions.isEmpty { preamble.append(line) }
            else { sessions[sessions.count - 1].append(line) }
        }
        if sessions.count > maxSessions { sessions.removeFirst(sessions.count - maxSessions) }

        func render() -> String {
            let parts = [preamble.joined(separator: "\n")] + sessions.map { $0.joined(separator: "\n") }
            return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        var out = render()
        while out.utf8.count > maxBytes {
            if let i = preamble.firstIndex(where: { $0.hasPrefix("- ") }) { preamble.remove(at: i) }
            else if !sessions.isEmpty { sessions.removeFirst() }
            else if !preamble.isEmpty { preamble.removeFirst() }
            else { break }
            out = render()
        }
        return out
    }

    private static func write(_ text: String, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data((text.isEmpty ? "" : text + "\n").utf8).write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }
}

/// Saves a fact for the next sessions and says so. Shared by /remember, "remember …" messages and the remember tool.
@discardableResult
func rememberFact(_ fact: String) -> Bool {
    guard let redacted = Memory.append(fact) else { return false }
    print(c("  ✓ remembered", "32") + (redacted ? c(" (secret redacted)", "33") : ""))
    return true
}
