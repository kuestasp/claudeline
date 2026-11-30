import Foundation

// Interactive agent session: `claudeline` with no arguments.

struct AgentConfig: Codable {
    var provider: String = Provider.claude.rawValue
    var models: [String: String] = [:]      // last model per provider
    var projects: [SavedProject] = []

    static let url = claudelineConfigDir.appendingPathComponent("config.json")

    init() {}

    // Fields added later must decode from older config files that lack them.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? Provider.claude.rawValue
        models = try c.decodeIfPresent([String: String].self, forKey: .models) ?? [:]
        projects = try c.decodeIfPresent([SavedProject].self, forKey: .projects) ?? []
    }

    static func load() -> AgentConfig {
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(AgentConfig.self, from: data) else { return AgentConfig() }
        return cfg
    }

    func save() {
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: Self.url, options: .atomic)
    }

    /// The model to start with for a provider: the saved one, or its default.
    func model(for p: Provider) -> String {
        if let saved = models[p.rawValue], !saved.isEmpty { return saved }
        return p.defaultModel
    }
}

/// Reads a line without echoing it (for API keys).
func readSecret(_ prompt: String) -> String? {
    print(prompt, terminator: ""); fflush(stdout)
    var old = termios()
    guard tcgetattr(STDIN_FILENO, &old) == 0 else {
        return readLine()?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    // ISIG off: ctrl-c arrives as byte 3 and cancels the prompt instead of killing claudeline mid-restore.
    var raw = old
    raw.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG)
    withUnsafeMutableBytes(of: &raw.c_cc) { cc in cc[Int(VMIN)] = 1; cc[Int(VTIME)] = 0 }
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
    defer { tcsetattr(STDIN_FILENO, TCSAFLUSH, &old); print() }

    var bytes: [UInt8] = []
    while true {
        var b: UInt8 = 0
        let n = read(STDIN_FILENO, &b, 1)
        if n < 0 && errno == EINTR { continue }
        guard n == 1 else { return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        switch b {
        case 3: return nil                                   // ctrl-c
        case 4: if bytes.isEmpty { return nil }              // ctrl-d on an empty line
        case 10, 13: return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        case 127, 8: if !bytes.isEmpty { bytes.removeLast() }
        case 21: bytes.removeAll()
        default: if b >= 32 { bytes.append(b) }
        }
    }
}

struct SlashCommand { let name: String; let args: String; let help: String }

let slashCommands: [SlashCommand] = [
    .init(name: "/projects", args: "", help: "choose a folder in Finder or open a saved project"),
    .init(name: "/project add", args: "[path]", help: "save a folder as a project (default: current folder)"),
    .init(name: "/project remove", args: "[name]", help: "forget a saved project (the folder isn't touched)"),
    .init(name: "/cd", args: "<path>", help: "change folder without saving it"),
    .init(name: "/init", args: "[ai]", help: "write AGENTS.md from the build files (ai: let the model write it)"),
    .init(name: "/agents", args: "", help: "edit AGENTS.md (creates it from the build files if missing)"),
    .init(name: "/claude", args: "", help: "edit CLAUDE.md"),
    .init(name: "/memory", args: "[clear]", help: "edit or clear what claudeline remembers across sessions"),
    .init(name: "/remember", args: "<fact>", help: "save a fact to memory"),
    .init(name: "/reveal", args: "[path]", help: "show a file or folder in the file manager"),
    .init(name: "/stats", args: "", help: "token and cost totals: today, 7 days, all time"),
    .init(name: "/system", args: "[edit|off]", help: "your own system prompt (SYSTEM.md), used with every model"),
    .init(name: "/model", args: "[name]", help: "pick a model, or set one (openai:gpt-5 switches provider too)"),
    .init(name: "/models", args: "[provider]", help: "print every model you can use"),
    .init(name: "/doctor", args: "", help: "check every connected provider: DNS, key, /models, a tiny completion"),
    .init(name: "/connect", args: "[url]", help: "add an API key — provider and models are detected for you"),
    .init(name: "/provider", args: "[name]", help: "switch provider"),
    .init(name: "/provider remove", args: "<name>", help: "delete a provider you added, and its key"),
    .init(name: "/login", args: "[provider]", help: "sign in: claude via browser, others with an API key"),
    .init(name: "/logout", args: "<provider>", help: "sign out / remove a key"),
    .init(name: "/new", args: "", help: "start a fresh conversation"),
    .init(name: "/retry", args: "", help: "resend your last message in a fresh conversation"),
    .init(name: "/yolo", args: "", help: "toggle running tools without asking"),
    .init(name: "/fast", args: "", help: "toggle high reasoning effort (more tokens)"),
    .init(name: "/minimal", args: "", help: "toggle the one-block prompt"),
    .init(name: "/throttle", args: "", help: "toggle retry with backoff on 429/503"),
    .init(name: "/limit-tools", args: "", help: "toggle capping tool output at 2 KB"),
    .init(name: "/agent", args: "<role> <task>", help: "run a subagent on a cheaper model"),
    .init(name: "/usage", args: "", help: "Claude plan limits"),
    .init(name: "/intro", args: "", help: "replay the intro animation"),
    .init(name: "/help", args: "", help: "this list"),
    .init(name: "/exit", args: "", help: "quit (or ctrl-d)"),
]

final class Repl {
    private var config = AgentConfig.load()
    private var provider: Provider
    private var model: String
    private let tools: ToolRunner
    private var claude: ClaudeCodeSession
    private var chat: ChatAgent?
    // Session toggles: not saved. Tools run without asking until /yolo turns that off.
    private var yolo = true
    private var minimal: Bool
    private var fast = false, throttle = false, limitTools = false

    // Prompt line state: computed after a turn or a folder change, never while drawing.
    private var git: GitState?
    private var sessionIn = 0, sessionOut = 0, cacheRead = 0, cacheWrite = 0
    private var sessionCostUSD = 0.0, lastTurnCostUSD = 0.0
    /// False once any turn had no price: the session total is then a lower bound and shows as "$?".
    private var costKnown = true
    private var lastLatency: TimeInterval?
    private var hasReplied = false

    init() {
        minimal = PromptConfig.load().minimal
        provider = Provider(rawValue: config.provider) ?? .claude
        model = config.model(for: provider)
        tools = ToolRunner(autoApprove: true)
        claude = ClaudeCodeSession(model: model)
        claude.permissionMode = "bypassPermissions"
        tools.afterShell = { [weak self] in self?.refreshGit() }
        rebuild()
    }

    /// Recreates the session for the current provider/model; keepHistory keeps the conversation on a model change.
    private func rebuild(keepHistory: Bool = false) {
        config.provider = provider.rawValue
        config.models[provider.rawValue] = model
        config.save()
        if provider == .claude {
            claude.model = model
            if !keepHistory { claude.reset() }
            chat = nil
        } else if keepHistory, let chat, chat.provider == provider {
            chat.model = model
        } else {
            chat = ChatAgent(provider: provider, model: model, tools: tools)
        }
        syncSettings()
    }

    func run() async {
        InterruptRouter.install()
        FontSetup.ensure()
        Updater.run()
        playIntro()
        banner()
        guard await requireLogin() else { return }
        refreshGit()
        let editor = LineEditor(commands: slashCommands)
        while true {
            print()
            let (header, prompt) = promptLines()
            if let header { print(header) }
            guard let line = editor.read(prompt: prompt) else { return }   // ctrl-d
            let input = line.trimmingCharacters(in: .whitespaces)
            if input.isEmpty { continue }
            if input.hasPrefix("/") {
                if await command(input) == false { return }
                continue
            }
            if let fact = Memory.fact(inMessage: input) { rememberFact(fact) }
            await send(input)
        }
    }

    /// The status header (nil in /minimal) and the input prompt below it. Drawn once per prompt;
    /// git and credit come from caches refreshed between turns.
    private func promptLines() -> (header: String?, input: String) {
        let ascii = ProcessInfo.processInfo.environment["CLAUDELINE_ASCII"] == "1"
        let (used, window) = contextUsage()
        var info = PromptInfo(provider: provider.rawValue, model: model, git: git, cwd: FileManager.default.currentDirectoryPath,
                              contextTokens: used, contextWindow: window, sessionCostUSD: sessionCostUSD, costKnown: costKnown,
                              latency: lastLatency, hasReplied: hasReplied, yolo: yolo)
        let creditIcon = ascii ? "" : "\u{F09D} "
        if provider == .claude {
            info.credit = claudeLimitSegment(icon: creditIcon)
        } else {
            Credits.refresh(provider)
            info.credit = Credits.cached(provider).map { creditSegment($0, icon: creditIcon) }
        }
        // /minimal owns this switch for the session; prompt.json only sets where it starts.
        var promptConfig = PromptConfig.load()
        promptConfig.minimal = false
        let segments = promptSegments(info, config: promptConfig, minimal: minimal, icons: !ascii)
        if minimal { return (nil, renderReplPrompt(segments, ascii: ascii)) }
        return (renderPromptHeader(segments, ascii: ascii), promptInputMarker(ascii: ascii))
    }

    private func refreshGit() { git = gitState(at: FileManager.default.currentDirectoryPath) }

    private var lastPrompt: String?

    private func send(_ prompt: String) async {
        if model.isEmpty {
            await ensureModel()
            guard !model.isEmpty else { return }
        }
        lastPrompt = prompt
        let started = Date()
        defer { refreshGit() }   // a turn may have changed the working tree
        if provider == .claude {
            let session = claude
            withInterrupt({ session.cancel() }) { session.send(prompt) }
            finishTurn(claude.turnUsage, claudeCost: claude.turnCostUSD, replied: claude.turnReplied, since: started)
            if claude.lastRefused {
                // Usually a false positive triggered by something earlier in the conversation.
                print(c("  Claude's safety check stopped this reply. If it was a normal request:", "33"))
                print(c("    /retry       send the same message again in a fresh conversation", "33"))
                print(c("    /model …     try another Claude model", "33"))
            }
        } else if let chat {
            let task = Task { await chat.send(prompt) }
            await withInterruptAsync({ task.cancel() }) { await task.value }
            chat.takeSubagentRuns().forEach(recordSubagent)
            learnContextWindow()
            finishTurn(chat.turnUsage, claudeCost: nil, replied: chat.turnReplied, since: started)
        }
    }

    /// Adds a finished turn to the session totals and to stats.json. Claude Code reports its own cost;
    /// every other provider is priced from the table (pricing.json over the seed), or counted as unpriced.
    private func finishTurn(_ usage: TurnUsage, claudeCost: Double?, replied: Bool, since started: Date) {
        if replied { hasReplied = true; lastLatency = Date().timeIntervalSince(started) }
        guard !usage.isEmpty || claudeCost != nil else { return }
        var cost = claudeCost
        if provider != .claude {
            cost = Pricing.lookup(provider: provider.rawValue, model: model, in: Pricing.table()).map { Pricing.cost(usage, $0) }
        }
        lastTurnCostUSD = cost ?? 0
        book(usage, cost: cost)
    }

    /// Adds usage to the session totals and stats.json; a nil cost marks the session total as a lower bound.
    private func book(_ usage: TurnUsage, cost: Double?) {
        sessionIn += usage.input; sessionOut += usage.output
        cacheRead += usage.cacheRead; cacheWrite += usage.cacheWrite
        sessionCostUSD += cost ?? 0
        if cost == nil { costKnown = false }
        Stats.record(usage, costUSD: cost)
    }

    /// Tokens the last reply left in context, and the model's window when known.
    private func contextUsage() -> (used: Int?, window: Int?) {
        provider == .claude ? (claude.contextTokens, claude.contextWindow)
                            : (chat?.contextTokens, ContextWindows.lookup(provider, model))
    }

    private var windowLookups: Set<String> = []

    /// Window sizes come from /models (context_length); fetched once per provider, off the prompt's path.
    private func learnContextWindow() {
        guard chat?.contextTokens != nil, ContextWindows.lookup(provider, model) == nil,
              windowLookups.insert(provider.rawValue).inserted else { return }
        let p = provider
        Task.detached { _ = try? await listModels(p) }
    }

    /// While `body` runs, ctrl-c calls `onInterrupt` instead of killing claudeline.
    private func withInterrupt(_ onInterrupt: @escaping () -> Void, _ body: () -> Void) {
        InterruptRouter.set(onInterrupt)
        defer { InterruptRouter.set(nil) }
        body()
    }

    private func withInterruptAsync(_ onInterrupt: @escaping () -> Void, _ body: () async -> Void) async {
        InterruptRouter.set(onInterrupt)
        defer { InterruptRouter.set(nil) }
        await body()
    }

    private func projectLabel() -> String {
        let cwd = FileManager.default.currentDirectoryPath
        return config.projects.first { $0.path == cwd }?.name ?? abbreviatePath(cwd)
    }

    private func banner() {
        print(c("  ✻ claudeline", "1;38;5;173") + c("  coding agent", "90"))
        let status = Provider.allCases.map { p in
            (isConnected(p) ? c("●", "32") : c("○", "90")) + " " + p.rawValue
        }.joined(separator: "   ")
        print("  " + status)
        print(c("  type / for commands · /connect adds an API key · \(projectInstructions() != nil ? "AGENTS.md loaded" : "no AGENTS.md — /init")", "90"))
    }

    /// Nobody uses claudeline without signing in with their own account.
    private func requireLogin() async -> Bool {
        if isConnected(provider) { return true }
        if let other = Provider.allCases.first(where: isConnected) {
            provider = other
            model = config.model(for: other)
            rebuild()
            return true
        }
        print(c("\n  Sign in to use claudeline. Each person signs in with their own account.", "1"))
        // A cancelled or failed sign-in brings the choice back; Esc in the list quits.
        while true {
            guard await login("") else {
                print(c("  not signed in — bye", "90"))
                return false
            }
            if let p = Provider.allCases.first(where: isConnected) {
                provider = p
                model = config.model(for: p)
                rebuild()
                return true
            }
            print(c("  not signed in yet — choose again, or Esc to quit", "33"))
        }
    }

    /// Returns false to quit.
    private func command(_ input: String) async -> Bool {
        let parts = input.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch parts[0] {
        case "/exit", "/quit", "/q": return false
        case "/help": help()
        case "/new", "/clear":
            rebuild()
            print(c("  new conversation", "90"))
        case "/retry":
            guard let prompt = lastPrompt else { print(c("  nothing to retry yet", "90")); break }
            rebuild()
            print(c("  new conversation · resending your last message", "90"))
            await send(prompt)
        case "/yolo":
            yolo.toggle()
            tools.autoApprove = yolo
            claude.permissionMode = yolo ? "bypassPermissions" : "acceptEdits"
            print(yolo ? c("  yolo on: tools run without asking", "31") : c("  yolo off: writes and commands ask first", "32"))
        case "/fast":
            fast.toggle(); syncSettings()
            print(fast ? c("  Fast mode ON. Burns more tokens.", "33") : c("  fast mode off", "90"))
        case "/minimal":
            minimal.toggle()
            print(c(minimal ? "  minimal prompt on" : "  minimal prompt off", "90"))
        case "/throttle":
            throttle.toggle(); syncSettings()
            print(c(throttle ? "  throttle on: 429/503 retry with backoff" : "  throttle off", "90"))
        case "/limit-tools":
            limitTools.toggle(); syncSettings()
            print(c(limitTools ? "  limit-tools on: tool output capped at 2 KB" : "  limit-tools off", "90"))
        case "/agent": await agentCommand(arg)
        case "/login": await login(arg)
        case "/connect": await connect(args: arg.isEmpty ? [] : [arg])
        case "/logout": logout(arg)
        case "/provider", "/providers": await switchProvider(arg)
        case "/model": await chooseModel(arg)
        case "/models": await printModels(arg)
        case "/doctor": _ = try? await cancellable { await runDoctor(self.config) }
        case "/usage": _ = try? await cancellable { await cmdLimits() }
        case "/projects": await openProject()
        case "/intro": playIntro()
        case "/project": projectCommand(arg)
        case "/cd":
            guard !arg.isEmpty else { print(c("  usage: /cd <path>", "33")); break }
            changeDirectory(arg)
        case "/init": await initAgents(arg)
        case "/agents": editProjectFile(agentsFileName, template: agentsScaffold(at: FileManager.default.currentDirectoryPath))
        case "/claude": editProjectFile("CLAUDE.md", template: "# CLAUDE.md\n\n")
        case "/memory": editMemory(arg)
        case "/remember":
            guard !arg.isEmpty else { print(c("  usage: /remember <fact>", "33")); break }
            if rememberFact(arg) { chat?.refreshSystem() }
        case "/reveal": revealInFinder(arg.isEmpty ? FileManager.default.currentDirectoryPath : arg)
        case "/stats": Stats.lines(Stats.load()).forEach { print($0) }
        case "/system": editSystemPrompt(arg)
        default: print(c("  unknown command — type / for the list", "33"))
        }
        return true
    }

    /// The toggles reach the chat agent and Claude Code session, which are recreated on a model or folder change.
    private func syncSettings() {
        claude.fast = fast
        chat?.fast = fast
        chat?.throttle = throttle
        chat?.limitTools = limitTools
    }

    /// `/agent <role> <task>`: the subagent runs outside the conversation; ctrl-c cancels it.
    private func agentCommand(_ arg: String) async {
        let parts = arg.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 2 else { print(c("  usage: /agent <role> <task>", "33")); return }
        let (role, task) = (parts[0], parts[1].trimmingCharacters(in: .whitespaces))
        if model.isEmpty {
            await ensureModel()
            guard !model.isEmpty else { return }
        }
        var key = ""
        if provider != .claude {
            guard let k = apiKey(for: provider) else {
                print(c("  ✗ \(provider.title) not connected — /login \(provider.rawValue)", "31"))
                return
            }
            key = k
        }
        let (p, current, fast, throttle) = (provider, model, fast, throttle)
        let responses = chat?.useResponses ?? p.usesResponses
        print(c("  ⏺ subagent \(role) · \(subagentModel(p, current))", "38;5;173"))
        let run = try? await cancellable {
            await Subagent.run(provider: p, currentModel: current, role: role, task: task, key: key,
                               fast: fast, throttle: throttle, useResponses: responses)
        }
        guard let run, !workCancelled else { print(c("  ⏹ stopped", "33")); return }
        recordSubagent(run)
        print(run.text)
    }

    /// Subagent tokens count toward the session and stats, priced with the subagent's own model.
    private func recordSubagent(_ run: SubagentRun) {
        guard !run.usage.isEmpty || run.claudeCost != nil else { return }
        let cost = run.claudeCost
            ?? Pricing.lookup(provider: run.provider.rawValue, model: run.model, in: Pricing.table()).map { Pricing.cost(run.usage, $0) }
        book(run.usage, cost: cost)
    }

    /// Opens a file in the editor, creating it from `template` first, then reloads the system message.
    private func editProjectFile(_ name: String, template: @autoclosure () -> String) {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            do { try template().write(to: url, atomically: true, encoding: .utf8) } catch {
                print(c("  ✗ can't write \(name): \(error.localizedDescription)", "31"))
                return
            }
        }
        openInEditor(url.path)
        chat?.refreshSystem()
        print(c("  ✓ \(name) reloaded", "32"))
    }

    private func editMemory(_ arg: String) {
        if arg == "clear" {
            Memory.clear()
            chat?.refreshSystem()
            print(c("  memory cleared", "90"))
            return
        }
        let url = Memory.url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        openInEditor(url.path)
        chat?.refreshSystem()
        print(c("  ✓ memory.md reloaded", "32"))
    }

    private func editSystemPrompt(_ arg: String) {
        let url = userSystemPromptURL
        switch arg {
        case "edit":
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            _ = runInteractive("/bin/sh", ["-c", "${EDITOR:-nano} \"$1\"", "sh", url.path])
            rebuild(keepHistory: provider == .claude) // Claude picks it up next message; others need a fresh system message
            print(c(userSystemPrompt() != nil ? "  ✓ system prompt saved — used from the next message" : "  system prompt is empty", "90"))
        case "off":
            try? FileManager.default.removeItem(at: url)
            rebuild(keepHistory: provider == .claude)
            print(c("  system prompt removed", "90"))
        default:
            if let text = userSystemPrompt() {
                print(c("  \(abbreviatePath(url.path)):", "90"))
                print(text)
            } else {
                print(c("  no system prompt — /system edit writes one (\(abbreviatePath(url.path)))", "90"))
            }
        }
    }

    private func help() {
        for cmd in slashCommands {
            print("  " + c(padRight("\(cmd.name) \(cmd.args)", 24), "1") + "  " + cmd.help)
        }
        print(c("""

          ctrl-c stops a reply · paste multi-line text freely · ↑ recalls earlier messages
          claude runs Claude Code with your own claude.ai login (Pro/Max), no API key.
          openai / gemini / openrouter use API keys kept in the macOS Keychain.
        """, "90"))
    }

    // MARK: - Projects

    private func changeDirectory(_ raw: String) {
        guard let path = resolveDirectory(raw) else { print(c("  ✗ not a folder: \(raw)", "31")); return }
        guard FileManager.default.changeCurrentDirectoryPath(path) else { print(c("  ✗ can't open \(path)", "31")); return }
        rebuild()
        refreshGit()
        print(c("  📁 \(projectLabel())  ·  new conversation  ·  ", "90")
              + c(projectInstructions() != nil ? "AGENTS.md loaded" : "no AGENTS.md — /init", "90"))
    }

    private func openProject() async {
        let finderRow = "📂 Choose a folder in Finder…"
        let path: String
        if config.projects.isEmpty {
            guard let chosen = chooseFolderInFinder() else { print(c("  no folder chosen", "90")); return }
            path = chosen
        } else {
            let rows = [finderRow] + config.projects.map { padRight($0.name, 24) + "  " + c(abbreviatePath($0.path), "90") }
            guard let i = pickList(title: "Projects", rows: rows,
                                   search: ["finder choose folder"] + config.projects.map { "\($0.name) \($0.path)" }) else { return }
            if i == 0 {
                guard let chosen = chooseFolderInFinder() else { print(c("  no folder chosen", "90")); return }
                path = chosen
            } else {
                let project = config.projects[i - 1]
                guard let resolved = resolveDirectory(project.path) else {
                    print(c("  ✗ \(project.path) no longer exists — /project remove \(project.name)", "31"))
                    return
                }
                path = resolved
            }
        }
        if !config.projects.contains(where: { $0.path == path }) { addProject(path) }
        changeDirectory(path)

        // New folder without instructions: offer to write AGENTS.md right away.
        if projectInstructions() == nil {
            print(c("  Create AGENTS.md in \(projectLabel()) now with \(provider.rawValue) · \(model)? [Y/n] ", "1"), terminator: "")
            fflush(stdout)
            let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? "n"
            if answer.isEmpty || answer == "y" || answer == "yes" { await initAgentsWithModel() }
        }
    }

    /// macOS folder chooser. Returns the resolved path, or nil if cancelled.
    private func chooseFolderInFinder() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        let start = FileManager.default.currentDirectoryPath.replacingOccurrences(of: "\"", with: "\\\"")
        p.arguments = ["-e", "activate",
                       "-e", "POSIX path of (choose folder with prompt \"Choose a project folder for claudeline\" default location (POSIX file \"\(start)\"))"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        print(c("  opening Finder…", "90"))
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }   // cancelled
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return resolveDirectory(raw)
    }

    private func projectCommand(_ arg: String) {
        let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
        let rest = parts.count > 1 ? parts[1] : ""
        switch parts.first {
        case "add": addProject(rest.isEmpty ? FileManager.default.currentDirectoryPath : rest)
        case "remove", "rm":
            let target = rest.isEmpty ? FileManager.default.currentDirectoryPath : rest
            let before = config.projects.count
            config.projects.removeAll { $0.name == target || $0.path == (resolveDirectory(target) ?? target) }
            config.save()
            print(c(before == config.projects.count ? "  no saved project matches \(target)" : "  removed \(target)", "90"))
        default: print(c("  usage: /project add [path] · /project remove [name]", "33"))
        }
    }

    private func addProject(_ raw: String) {
        guard let path = resolveDirectory(raw) else { print(c("  ✗ not a folder: \(raw)", "31")); return }
        if config.projects.contains(where: { $0.path == path }) { print(c("  already saved", "90")); return }
        var name = (path as NSString).lastPathComponent
        // Keep names unique so /project remove <name> is unambiguous.
        var n = 2
        while config.projects.contains(where: { $0.name == name }) { name = "\((path as NSString).lastPathComponent)-\(n)"; n += 1 }
        config.projects.append(SavedProject(name: name, path: path))
        config.projects.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        config.save()
        print(c("  ✓ saved project \(name) → \(abbreviatePath(path))", "32"))
    }

    /// Deterministic AGENTS.md from the build files; `/init ai` hands the job to the model instead.
    private func initAgents(_ arg: String) async {
        if arg == "ai" { await initAgentsWithModel(); return }
        let dir = FileManager.default.currentDirectoryPath
        let url = URL(fileURLWithPath: dir).appendingPathComponent(agentsFileName)
        if FileManager.default.fileExists(atPath: url.path) {
            print(c("  AGENTS.md already exists — left as is (/init ai updates it with the model)", "33"))
            return
        }
        do { try agentsScaffold(at: dir).write(to: url, atomically: true, encoding: .utf8) } catch {
            print(c("  ✗ can't write AGENTS.md: \(error.localizedDescription)", "31"))
            return
        }
        rebuild(keepHistory: true)
        if provider != .claude { chat?.reset() } // pick up the new instructions
        print(c("  ✓ AGENTS.md created from the build files — fill in ## Notes", "32"))
    }

    private func initAgentsWithModel() async {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(agentsFileName)
        let exists = FileManager.default.fileExists(atPath: url.path)
        print(c("  \(exists ? "updating" : "writing") AGENTS.md with \(provider.rawValue) · \(model)…", "90"))
        let before = try? String(contentsOf: url, encoding: .utf8)
        await send(initPrompt(exists: exists))
        let after = try? String(contentsOf: url, encoding: .utf8)
        if after != nil, after != before {
            rebuild(keepHistory: true)
            if provider != .claude { chat?.reset() } // pick up the new instructions
            print(c("  ✓ AGENTS.md \(exists ? "updated" : "created") — the agent follows it from now on", "32"))
        } else {
            print(c("  AGENTS.md wasn't changed", "33"))
        }
    }

    // MARK: - Providers and models

    private func parseProvider(_ s: String) -> Provider? {
        Provider(rawValue: s.lowercased()) ?? (s.lowercased() == "google" ? .gemini : s.lowercased() == "anthropic" ? .claude : nil)
    }

    /// Signs in to a provider. Returns false only when the user backs out of the provider list.
    @discardableResult
    private func login(_ arg: String) async -> Bool {
        let target: Provider
        if arg.isEmpty {
            let rows = Provider.allCases.map { (isConnected($0) ? "● " : "○ ") + $0.title }
            guard let i = pickList(title: "Sign in", rows: rows) else { return false }
            target = Provider.allCases[i]
        } else {
            guard let p = parseProvider(arg) else { print(c("  unknown provider: \(arg)", "31")); return true }
            target = p
        }

        if target == .claude {
            print(c("  Opening Claude sign-in in your browser — log in with your own Claude account…", "90"))
            if runClaudeLogin(), claudeLoggedIn(refresh: true) {
                _ = await cmdAccount()
            } else {
                _ = claudeLoggedIn(refresh: true)
                print(c("  ✗ not signed in to Claude — you're back in claudeline", "31"))
            }
            return true
        }

        if !target.keyURL.isEmpty {
            print("  Create a key at " + c(target.keyURL, "4;36") + " (opening it now)")
            _ = runInteractive("/usr/bin/open", [target.keyURL])
        }
        await connect(presetURL: target.baseURL?.absoluteString)
        return true
    }

    private func logout(_ arg: String) {
        guard let p = parseProvider(arg) else { print(c("  usage: /logout <provider>", "33")); return }
        if p == .claude { cmdLogout() } else { Keychain.delete(p.rawValue) }
        print(c("  ○ \(p.title) signed out", "90"))
    }

    private func switchProvider(_ arg: String) async {
        let parts = arg.split(separator: " ").map(String.init)
        if parts.first == "add" { await connect(args: Array(parts.dropFirst().prefix(1))); return }
        if parts.first == "remove" || parts.first == "rm" {
            guard parts.count == 2 else { print(c("  usage: /provider remove <name>", "33")); return }
            do {
                if try CustomProviders.remove(id: parts[1]) {
                    if provider.rawValue == parts[1] { provider = .claude; model = config.models["claude"] ?? Provider.claude.defaultModel; rebuild() }
                    print(c("  removed \(parts[1]) and its key", "90"))
                } else { print(c("  no custom provider named \(parts[1])", "33")) }
            } catch { print(c("  ✗ \(error)", "31")) }
            return
        }
        let target: Provider
        if arg.isEmpty {
            let rows = Provider.allCases.map { (isConnected($0) ? "● " : "○ ") + $0.title }
            guard let i = pickList(title: "Provider", rows: rows, initial: Provider.allCases.firstIndex(of: provider) ?? 0) else { return }
            target = Provider.allCases[i]
        } else {
            guard let p = parseProvider(arg) else { print(c("  unknown provider: \(arg)", "31")); return }
            target = p
        }
        if !isConnected(target) {
            print(c("  \(target.title) isn't connected yet", "33"))
            await login(target.rawValue)
            guard isConnected(target) else { return }
        }
        provider = target
        model = config.model(for: target)
        rebuild()
        print(c("  switched to \(target.title) · \(model)", "90"))
        await ensureModel()
    }

    /// A provider with no default model (a custom endpoint nothing was detected on yet) would send `model: ""`.
    private func ensureModel() async {
        guard model.isEmpty else { return }
        print(c("  \(provider.title) has no model set — pick one", "33"))
        await chooseModel("")
        if model.isEmpty { print(c("  no model set — /model picks one", "33")) }
    }

    private var workCancelled = false

    /// Runs awaited network work so ctrl-c cancels it (`workCancelled` tells) instead of killing claudeline
    /// with the terminal in a half-configured mode.
    private func cancellable<T>(_ work: @escaping () async throws -> T) async throws -> T {
        let task = Task { try await work() }
        var result: Result<T, Error>?
        await withInterruptAsync({ task.cancel() }) { result = await task.result }
        workCancelled = task.isCancelled
        return try result!.get()
    }

    /// `/connect [url]`: paste an API key (plus the endpoint URL for anything that isn't OpenAI,
    /// Gemini or OpenRouter). The key is tested, models are detected, and you pick one.
    @discardableResult
    private func connect(presetURL: String? = nil, args: [String] = []) async -> Bool {
        func ask(_ q: String) -> String {
            print(c("  \(q) ", "1"), terminator: ""); fflush(stdout)
            return readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
        }
        if presetURL == nil {
            print(c("  Paste an API key. OpenAI, Gemini and OpenRouter keys are recognised automatically;", "90"))
            print(c("  for any other OpenAI-compatible API, give its URL too. Models are detected for you.", "90"))
        }
        guard let key = readSecret("  API key (hidden): "), !key.isEmpty else { print(c("  cancelled", "90")); return false }

        var url = presetURL ?? args.first
        if url == nil, detectBuiltin(key: key, url: nil) == .openai {
            // "sk-…" keys are used by OpenAI and by many other services.
            let answer = ask("Endpoint URL (Enter = OpenAI, or paste e.g. https://api.example.com/v1):")
            if !answer.isEmpty { url = answer }
        }
        print(c("  checking the key and loading models…", "90"))
        let endpoint = url
        var result: ConnectResult
        do {
            result = try await cancellable { try await connectAPI(key: key, url: endpoint) }
        } catch {
            print(c("  ✗ \(friendlyError(error))", "31"))
            // Naming models by hand only helps when the endpoint lacks /models — not for a bad key or an unreachable host.
            guard let url, detectBuiltin(key: key, url: url) == nil, (error as? ProviderError)?.endpointMissing == true else { return false }
            let manual = ask("This endpoint has no model list. Type model ids, comma-separated (Enter cancels):")
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !manual.isEmpty else { print(c("  cancelled", "90")); return false }
            do { result = try await cancellable { try await connectAPI(key: key, url: url, manualModels: manual) } } catch {
                print(c("  ✗ \(friendlyError(error))", "31")); return false
            }
        }
        let p = result.provider
        print(c("  ✓ connected \(p.title) — \(result.models.count) models · key in Keychain, only on this Mac", "32"))
        guard !result.models.isEmpty else { return true }
        let rows = result.models.map { padRight($0, 34) + c(displayModelName($0), "90") }
        guard let pick = pickList(title: "Pick a model for \(p.title)", rows: rows, search: result.models) else {
            // Esc: the key is saved, but nothing was chosen, so the active provider stays as it is.
            print(c("  provider unchanged — /provider \(p.rawValue) to switch to it", "90"))
            return true
        }
        provider = p
        model = result.models[pick]
        rebuild()
        print(c("  using \(p.rawValue) · \(model) — /model switches any time", "90"))
        return true
    }

    private func chooseModel(_ arg: String) async {
        if !arg.isEmpty {
            // "provider:model" switches both.
            if let colon = arg.firstIndex(of: ":"), let p = parseProvider(String(arg[..<colon])) {
                guard isConnected(p) else { print(c("  \(p.title) isn't connected — /login \(p.rawValue)", "33")); return }
                provider = p
                model = String(arg[arg.index(after: colon)...])
                rebuild()
            } else {
                model = arg
                rebuild(keepHistory: true)
            }
            print(c("  model: \(provider.rawValue) · \(model)", "90"))
            return
        }
        // One list with every model from every provider; picking one switches provider too.
        struct Entry { let provider: Provider; let model: String?; let label: String }
        let claudeNotes = ["opus": "Claude Opus (latest) · most capable", "sonnet": "Claude Sonnet (latest) · fast + smart",
                           "haiku": "Claude Haiku (latest) · fastest", "opusplan": "Opus plans, Sonnet codes"]
        print(c("  loading models…", "90"))
        // Keys pressed while loading (arrows) shouldn't be echoed as ^[[A onto the screen.
        var savedTTY = termios()
        let ttyOK = tcgetattr(STDIN_FILENO, &savedTTY) == 0
        if ttyOK { var quiet = savedTTY; quiet.c_lflag &= ~tcflag_t(ECHO | ICANON); tcsetattr(STDIN_FILENO, TCSANOW, &quiet) }
        let (currentProvider, currentModel) = (provider, model)
        // ctrl-c cancels the loading; the terminal is restored below either way.
        let loading = Task { () -> [Entry] in
            var found: [Entry] = []
            for p in Provider.allCases {
                if Task.isCancelled { break }
                guard isConnected(p) else {
                    found.append(Entry(provider: p, model: nil, label: c("○ \(padRight(p.rawValue, 11)) sign in to use \(p.title) models", "90")))
                    continue
                }
                do {
                    for m in try await listModels(p) {
                        let current = p == currentProvider && m == currentModel
                        let note = p == .claude ? (claudeNotes[m] ?? "") : displayModelName(m)
                        found.append(Entry(provider: p, model: m,
                                           label: (current ? "● " : "  ") + padRight(p.rawValue, 11) + " " + padRight(m, 28) + c(note, "90")))
                    }
                } catch {
                    if Task.isCancelled { break }
                    found.append(Entry(provider: p, model: nil, label: c("✗ \(padRight(p.rawValue, 11)) \(error)", "31")))
                }
            }
            return found
        }
        var loaded: [Entry] = []
        await withInterruptAsync({ loading.cancel() }) { loaded = await loading.value }
        if ttyOK {
            tcsetattr(STDIN_FILENO, TCSANOW, &savedTTY)
            tcflush(STDIN_FILENO, TCIFLUSH)   // drop keys typed while waiting
        }
        if loading.isCancelled { print(c("  cancelled", "90")); return }
        let entries = loaded
        let initial = entries.firstIndex { $0.provider == provider && $0.model == model } ?? 0
        guard let i = pickList(title: "Models", rows: entries.map(\.label),
                               search: entries.map { "\($0.provider.rawValue) \($0.model ?? "sign in login")" },
                               initial: initial) else { return }
        let picked = entries[i]
        guard let newModel = picked.model else {
            await login(picked.provider.rawValue)
            if isConnected(picked.provider) { await chooseModel("") }
            return
        }
        let sameProvider = picked.provider == provider
        provider = picked.provider
        model = newModel
        rebuild(keepHistory: sameProvider)
        print(c("  model: \(provider.rawValue) · \(model)\(sameProvider ? "" : " · new conversation")", "90"))
    }

    private func printModels(_ arg: String) async {
        let targets = arg.isEmpty ? Provider.allCases.filter(isConnected) : [parseProvider(arg)].compactMap { $0 }
        guard !targets.isEmpty else { print(c("  nothing connected — /login", "33")); return }
        for p in targets {
            do {
                let models = try await cancellable { try await listModels(p) }
                print(c("  \(p.title) — \(models.count) models", "1"))
                for m in models { print("    \(p.rawValue):\(m)") }
            } catch {
                print(c("  ✗ \(error)", "31"))
                if workCancelled { return }
            }
        }
    }
}
