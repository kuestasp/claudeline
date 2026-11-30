import Foundation

// Claude provider: drives the real Claude Code CLI in headless mode, so requests go through
// Anthropic's own client with a claude.ai subscription login. claudeline never touches the
// subscription token for inference.
//
// claudeline gives Claude Code its own config dir, so it has its own login: whoever runs
// claudeline must sign in with their own Claude account. It doesn't inherit the machine's
// `claude` login, and it ignores ~/.claude/settings.json (proxies, model remaps, hooks).

let claudelineClaudeDir = claudelineConfigDir.appendingPathComponent("claude")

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

    let out = Pipe(), input = Pipe()
    let writeFD = out.fileHandleForWriting.fileDescriptor
    let readFD = out.fileHandleForReading.fileDescriptor
    // Claude Code gets a pipe as stdin; claudeline keeps the keyboard so Esc / ctrl-c always work
    // and forwards a pasted code (the browser's fallback flow) when Enter is pressed.
    guard let pid = spawnForeground(exe, ["auth", "login", "--claudeai"], env: env,
                                    stdinFD: input.fileHandleForReading.fileDescriptor, stdoutFD: writeFD,
                                    closeInChild: [readFD, writeFD, input.fileHandleForWriting.fileDescriptor]) else {
        print(c("  ✗ could not start claude", "31"))
        return false
    }
    try? out.fileHandleForWriting.close()   // parent keeps only the read end, so EOF arrives on exit
    try? input.fileHandleForReading.close()

    // Forward Claude Code's output, minus its fallback link and its own paste prompt.
    let done = DispatchSemaphore(value: 0)
    DispatchQueue(label: "claudeline.login").async {
        let handle = out.fileHandleForReading
        while case let chunk = handle.availableData, !chunk.isEmpty {
            let text = String(decoding: chunk, as: UTF8.self)
            let kept = text.components(separatedBy: "\n").filter {
                !$0.contains("/oauth/authorize") && !$0.contains("If the browser didn't open")
                    && !$0.contains("Opening browser") && !$0.contains("Paste code here")
            }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for line in kept { FileHandle.standardOutput.write(Data("\r  \(line)\n".utf8)) }
        }
        done.signal()
    }

    // Raw keyboard with a 0.2s read timeout, so the loop can also watch the child and the clock.
    var original = termios()
    let isTTY = tcgetattr(STDIN_FILENO, &original) == 0
    if isTTY {
        var raw = original
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG)
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in cc[Int(VMIN)] = 0; cc[Int(VTIME)] = 2 }
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    }
    defer { if isTTY { tcsetattr(STDIN_FILENO, TCSANOW, &original) } }

    var shown = false, cancelled = false, timedOut = false
    var typed = ""
    var status: Int32 = 0
    let started = Date()
    let codePrompt = c("  code (only if the browser shows one) › ", "90")
    while true {
        var raw: Int32 = 0
        if waitpid(pid, &raw, WNOHANG) == pid {
            status = (raw & 0x7f) == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)
            break
        }
        if !timedOut, Date().timeIntervalSince(started) > 300 {
            timedOut = true
            kill(pid, SIGKILL)   // Claude Code ignores SIGTERM while waiting for the browser
        }
        if !shown, let rawURL = try? String(contentsOf: urlLog, encoding: .utf8),
           let url = rawURL.split(separator: "\n").first.map(String.init), url.hasPrefix("http") {
            shown = true
            let opened = runQuiet("/usr/bin/open", [url]) == 0
            runQuiet("/bin/sh", ["-c", "printf '%s' \"$1\" | pbcopy", "sh", url])
            // OSC 8 hyperlink: clickable in Terminal.app, iTerm2, Warp, Ghostty, kitty.
            let link = "\u{1B}]8;;\(url)\u{1B}\\\u{1B}[1;4;38;5;173mSign in to Claude\u{1B}[0m\u{1B}]8;;\u{1B}\\"
            print(opened ? c("\r  ✓ opened your browser — finish signing in there", "32")
                         : c("\r  ✗ couldn't open your browser automatically", "33"))
            print("\r  ➜ " + link + c("  (cmd-click it, or paste — the full link is on your clipboard)", "90"))
            print(c("\r  waiting for the browser… Esc or ctrl-c cancels and takes you back", "90"))
            print(codePrompt, terminator: "")
            fflush(stdout)
        }
        var b: UInt8 = 0
        guard isTTY, read(STDIN_FILENO, &b, 1) == 1 else { continue }
        switch b {
        case 3, 27:                         // ctrl-c, Esc
            if !cancelled { cancelled = true; kill(pid, SIGKILL) }
        case 13, 10:                        // Enter: hand the code to Claude Code
            if !typed.isEmpty {
                input.fileHandleForWriting.write(Data((typed + "\n").utf8))
                typed = ""
                print("\r\n" + codePrompt, terminator: "")
            }
        case 127, 8:
            if !typed.isEmpty { typed.removeLast(); print("\u{8} \u{8}", terminator: "") }
        default:
            if b >= 32 { typed.append(Character(UnicodeScalar(b))); print(Character(UnicodeScalar(b)), terminator: "") }
        }
        fflush(stdout)
    }
    try? input.fileHandleForWriting.close()
    done.wait()
    print("")
    if timedOut { print(c("  sign-in timed out after 5 minutes", "33")) }
    else if cancelled { print(c("  sign-in cancelled", "33")) }
    return status == 0 && !cancelled && !timedOut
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
    var permissionMode = "acceptEdits"   // edits allowed, shell commands need yolo (the REPL's default)
    /// /fast: Claude Code gets a large thinking budget.
    var fast = false
    private(set) var sessionID: String?
    /// True when the last reply was stopped by Anthropic's safety system (stop_reason "refusal").
    private(set) var lastRefused = false
    /// Tokens in context after the last API call of the last reply, and the model's window (from Claude Code's result).
    private(set) var contextTokens: Int?
    private(set) var contextWindow: Int?
    private var activeModel: String?
    /// Tokens and cost of the last send(), from Claude Code's result event. The cost is Claude Code's own
    /// figure (API-price equivalent), not claudeline's price table.
    private(set) var turnUsage = TurnUsage()
    private(set) var turnCostUSD: Double?
    /// True once the last send() ended in a successful result.
    private(set) var turnReplied = false

    init(model: String) { self.model = model }

    func reset() { sessionID = nil; contextTokens = nil }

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
        turnUsage = TurnUsage()
        turnCostUSD = nil
        turnReplied = false
        guard let claude = findClaude() else {
            print(c("  ✗ Claude Code is not installed: curl -fsSL https://claude.ai/install.sh | bash", "31"))
            return
        }
        var args = ["-p", prompt, "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--model", model]
        if permissionMode == "bypassPermissions" { args.append("--dangerously-skip-permissions") }
        else { args += ["--permission-mode", permissionMode] }
        if let sessionID { args += ["--resume", sessionID] }
        args += ["--append-system-prompt", claudeSystemPrompt()]

        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = args
        var env = claudeEnvironment()
        if fast { env["MAX_THINKING_TOKENS"] = fastThinkingTokens }
        p.environment = env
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
            print(c("  ⏹ stopped", "33"))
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
            // Subagent calls have their own context; only the main conversation fills this one.
            if e["parent_tool_use_id"] as? String == nil, let u = msg["usage"] as? [String: Any] {
                let sum = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
                    .reduce(0) { $0 + (u[$1] as? Int ?? 0) }
                if sum > 0 { contextTokens = sum }
            }
            for block in content where block["type"] as? String == "tool_use" {
                if midLine { print(); midLine = false }
                print(c("  ⏺ \(block["name"] as? String ?? "tool") ", "38;5;173") + c(summarize(block["input"]), "90"))
            }
        case "system":
            if e["subtype"] as? String == "init", let m = e["model"] as? String {
                activeModel = m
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
            // modelUsage also lists helper models (haiku for titles); the window that matters is the main model's.
            if let usage = e["modelUsage"] as? [String: [String: Any]] {
                let main = activeModel.flatMap { usage[$0] } ?? usage.values.max { ($0["contextWindow"] as? Int ?? 0) < ($1["contextWindow"] as? Int ?? 0) }
                if let w = main?["contextWindow"] as? Int, w > 0 { contextWindow = w }
            }
            if e["is_error"] as? Bool == true {
                print(c("  ✗ \(resultText.isEmpty ? e["subtype"] as? String ?? "error" : resultText)", "31"))
            } else { turnReplied = true }
            if let u = e["usage"] as? [String: Any] {
                turnUsage = TurnUsage(input: u["input_tokens"] as? Int ?? 0, output: u["output_tokens"] as? Int ?? 0,
                                      cacheRead: u["cache_read_input_tokens"] as? Int ?? 0,
                                      cacheWrite: u["cache_creation_input_tokens"] as? Int ?? 0)
            }
            if let cost = e["total_cost_usd"] as? Double { turnCostUSD = cost }
            var meta: [String] = []
            if let ms = e["duration_ms"] as? Double { meta.append(String(format: "%.1fs", ms / 1000)) }
            if let turns = e["num_turns"] as? Int { meta.append("\(turns) turn\(turns == 1 ? "" : "s")") }
            if let cost = e["total_cost_usd"] as? Double, cost > 0 {
                // Claude Code's own estimate of what this reply would cost at API prices.
                // On a subscription nothing is charged; it shows how much of the plan you're using.
                meta.append(String(format: "≈$%.4f API value", cost))
                CostLog.record(model: model, usd: cost)
            }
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
