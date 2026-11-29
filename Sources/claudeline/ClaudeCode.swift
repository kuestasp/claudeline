import Foundation

// Claude provider: drives the real Claude Code CLI in headless mode, so requests go through
// Anthropic's own client with a claude.ai subscription login. claudeline never touches the
// subscription token for inference.
//
// claudeline gives Claude Code its own config dir, so it has its own login: whoever runs
// claudeline must sign in with their own Claude account. It doesn't inherit the machine's
// `claude` login, and it ignores ~/.claude/settings.json (proxies, model remaps, hooks).

let claudelineClaudeDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/claudeline/claude")

/// Environment for every `claude` process claudeline starts.
func claudeEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    for k in env.keys where k.hasPrefix("ANTHROPIC_") { env[k] = nil } // API keys/proxies would bypass the login
    env["CLAUDECODE"] = nil
    env["CLAUDE_CONFIG_DIR"] = claudelineClaudeDir.path
    return env
}

/// Runs `claude` with claudeline's config dir attached to this terminal; returns the exit status.
func runClaudeInteractive(_ args: [String]) -> Int32 {
    guard let exe = findClaude() else {
        print(c("  ✗ install Claude Code first: curl -fsSL https://claude.ai/install.sh | bash", "31"))
        return 127
    }
    try? FileManager.default.createDirectory(at: claudelineClaudeDir, withIntermediateDirectories: true)
    return runInteractive(exe, args, env: claudeEnvironment())
}

/// Claude subscription sign-in. Runs `claude auth login` and catches the sign-in URL it hands to
/// `open` (via a PATH shim), so claudeline can open the browser itself, show a working clickable
/// link, and copy it to the clipboard. The link Claude Code prints as a fallback isn't usable
/// when copied from the terminal, so it's hidden. Returns true when the login finished.
func runClaudeLogin() -> Bool {
    guard let exe = findClaude() else {
        print(c("  ✗ install Claude Code first: curl -fsSL https://claude.ai/install.sh | bash", "31"))
        return false
    }
    let fm = FileManager.default
    let shimDir = claudelineClaudeDir.deletingLastPathComponent().appendingPathComponent("bin")
    let urlLog = fm.temporaryDirectory.appendingPathComponent("claudeline-login-\(getpid()).txt")
    try? fm.createDirectory(at: claudelineClaudeDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: shimDir, withIntermediateDirectories: true)
    try? fm.removeItem(at: urlLog)
    defer { try? fm.removeItem(at: urlLog) }

    // Records the URL; claudeline opens it (avoids a second browser tab).
    let shim = shimDir.appendingPathComponent("open")
    try? "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$CLAUDELINE_OPEN_LOG\"\n".write(to: shim, atomically: true, encoding: .utf8)
    chmod(shim.path, 0o755)

    var env = claudeEnvironment()
    env["PATH"] = shimDir.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
    env["CLAUDELINE_OPEN_LOG"] = urlLog.path
    // A set $BROWSER changes how Claude Code launches the sign-in page and bypasses `open`.
    env["BROWSER"] = nil

    let out = Pipe()
    let writeFD = out.fileHandleForWriting.fileDescriptor
    let readFD = out.fileHandleForReading.fileDescriptor
    // Foreground group so the "paste code" prompt can read the terminal without being stopped.
    guard let pid = spawnForeground(exe, ["auth", "login", "--claudeai"], env: env,
                                    stdoutFD: writeFD, closeInChild: [readFD, writeFD]) else {
        print(c("  ✗ could not start claude", "31"))
        return false
    }
    try? out.fileHandleForWriting.close()   // parent keeps only the read end, so EOF arrives on exit

    // Forward Claude Code's output, minus its fallback link.
    let done = DispatchSemaphore(value: 0)
    DispatchQueue(label: "claudeline.login").async {
        let handle = out.fileHandleForReading
        while case let chunk = handle.availableData, !chunk.isEmpty {
            let text = String(decoding: chunk, as: UTF8.self)
            let kept = text.components(separatedBy: "\n").filter {
                !$0.contains("/oauth/authorize") && !$0.contains("If the browser didn't open") && !$0.contains("Opening browser")
            }.joined(separator: "\n")
            if !kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                FileHandle.standardOutput.write(Data(("  " + kept).utf8))
            }
        }
        done.signal()
    }

    var shown = false
    let status = waitForeground(pid) {
        guard !shown, let raw = try? String(contentsOf: urlLog, encoding: .utf8),
              let url = raw.split(separator: "\n").first.map(String.init), url.hasPrefix("http") else { return }
        shown = true
        let opened = runQuiet("/usr/bin/open", [url]) == 0
        runQuiet("/bin/sh", ["-c", "printf '%s' \"$1\" | pbcopy", "sh", url])
        // OSC 8 hyperlink: clickable in Terminal.app, iTerm2, Warp, Ghostty, kitty.
        let link = "\u{1B}]8;;\(url)\u{1B}\\\u{1B}[1;4;38;5;173mSign in to Claude\u{1B}[0m\u{1B}]8;;\u{1B}\\"
        print(opened ? c("\r  ✓ opened your browser — finish signing in there", "32")
                     : c("\r  ✗ couldn't open your browser automatically", "33"))
        print("  ➜ " + link + c("  (cmd-click it, or paste — the full link is on your clipboard)", "90"))
        print(c("  waiting for you to finish in the browser… (ctrl-c to cancel)", "90"))
        fflush(stdout)
    }
    done.wait()
    return status == 0
}

/// Runs a command with no output; returns its exit status.
@discardableResult
func runQuiet(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return 127 }
    p.waitUntilExit()
    return p.terminationStatus
}

private var cachedClaudeLogin: Bool?

/// Whether claudeline's own Claude Code config has a subscription login. Cached until invalidated.
func claudeLoggedIn(refresh: Bool = false) -> Bool {
    if let cachedClaudeLogin, !refresh { return cachedClaudeLogin }
    guard let exe = findClaude() else { cachedClaudeLogin = false; return false }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = ["auth", "status"]
    p.environment = claudeEnvironment()
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { cachedClaudeLogin = false; return false }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let ok = obj?["loggedIn"] as? Bool == true
    cachedClaudeLogin = ok
    return ok
}

final class ClaudeCodeSession {
    var model: String
    var permissionMode = "acceptEdits"   // edits allowed, shell commands need --yolo
    private(set) var sessionID: String?
    /// True when the last reply was stopped by Anthropic's safety system (stop_reason "refusal").
    private(set) var lastRefused = false

    init(model: String) { self.model = model }

    func reset() { sessionID = nil }

    private let lock = NSLock()
    private var running: Process?
    private var interrupted = false

    /// Stops the reply in progress (ctrl-c). Safe to call from a signal handler queue.
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        guard let p = running, p.isRunning else { return }
        interrupted = true
        p.interrupt()
    }

    /// Sends one prompt and streams Claude Code's reply to stdout.
    func send(_ prompt: String) {
        lastRefused = false
        guard let claude = findClaude() else {
            print(c("  ✗ Claude Code is not installed: curl -fsSL https://claude.ai/install.sh | bash", "31"))
            return
        }
        var args = ["-p", prompt, "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--model", model]
        if permissionMode == "bypassPermissions" { args.append("--dangerously-skip-permissions") }
        else { args += ["--permission-mode", permissionMode] }
        if let sessionID { args += ["--resume", sessionID] }
        if let extra = extraSystemPrompt(includeClaudeMd: false) { args += ["--append-system-prompt", extra] }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = args
        p.environment = claudeEnvironment()
        p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { print(c("  ✗ could not start claude: \(error.localizedDescription)", "31")); return }
        lock.lock(); running = p; interrupted = false; lock.unlock()
        defer { lock.lock(); running = nil; lock.unlock() }

        var buffer = Data()
        var midLine = false
        let handle = out.fileHandleForReading
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                handleEvent(Data(line), midLine: &midLine)
            }
        }
        p.waitUntilExit()
        if midLine { print() }
        lock.lock(); let wasInterrupted = interrupted; lock.unlock()
        if wasInterrupted {
            print(c("  ⏹ interrupted", "33"))
        } else if p.terminationStatus != 0 {
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").filter { !$0.hasPrefix("⚠") }.suffix(3).joined(separator: "\n")
            print(c("  ✗ claude exited \(p.terminationStatus)\(msg.isEmpty ? "" : ": " + msg)", "31"))
        }
    }

    private func handleEvent(_ line: Data, midLine: inout Bool) {
        guard let e = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = e["type"] as? String else { return }
        if let sid = e["session_id"] as? String { sessionID = sid }

        switch type {
        case "stream_event":
            // Live text as it streams.
            guard let ev = e["event"] as? [String: Any], ev["type"] as? String == "content_block_delta",
                  let delta = ev["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return }
            print(text, terminator: "")
            fflush(stdout)
            midLine = !text.hasSuffix("\n")
        case "assistant":
            // Text was already streamed; show the tools Claude decided to use.
            guard let msg = e["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
            if msg["stop_reason"] as? String == "refusal" { lastRefused = true }
            for block in content where block["type"] as? String == "tool_use" {
                if midLine { print(); midLine = false }
                print(c("  ⏺ \(block["name"] as? String ?? "tool") ", "38;5;173") + c(summarize(block["input"]), "90"))
            }
        case "system":
            if e["subtype"] as? String == "init", let m = e["model"] as? String {
                // apiKeySource "none" means Claude Code is on the claude.ai OAuth login.
                let src = e["apiKeySource"] as? String ?? "none"
                print(c("  ↳ \(m) · \(src == "none" ? "Claude subscription" : "auth: \(src)")", "90"))
            } else if e["subtype"] as? String == "api_retry", let n = e["attempt"] as? Int, let max = e["max_retries"] as? Int {
                if midLine { print(); midLine = false }
                print(c("  ↻ API retry \(n)/\(max)", "33"))
            }
        case "result":
            if midLine { print(); midLine = false }
            let resultText = e["result"] as? String ?? ""
            if resultText.contains("Usage Policy") || e["stop_reason"] as? String == "refusal" { lastRefused = true }
            if e["is_error"] as? Bool == true {
                print(c("  ✗ \(resultText.isEmpty ? e["subtype"] as? String ?? "error" : resultText)", "31"))
            }
            var meta: [String] = []
            if let ms = e["duration_ms"] as? Double { meta.append(String(format: "%.1fs", ms / 1000)) }
            if let turns = e["num_turns"] as? Int { meta.append("\(turns) turn\(turns == 1 ? "" : "s")") }
            if !meta.isEmpty { print(c("  " + meta.joined(separator: " · "), "90")) }
        default: break
        }
    }

    private func summarize(_ input: Any?) -> String {
        guard let d = input as? [String: Any] else { return "" }
        for key in ["command", "file_path", "path", "pattern", "url", "description"] {
            if let v = d[key] as? String { return String(v.prefix(100)) }
        }
        return ""
    }
}
