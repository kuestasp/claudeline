import Foundation

// MARK: - Formatting helpers

let tty = isatty(STDOUT_FILENO) != 0
func c(_ s: String, _ code: String) -> String { tty ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("claudeline: \(msg)\n".utf8))
    exit(code)
}

func human(_ n: Int) -> String {
    switch n {
    case 1_000_000_000...: return String(format: "%.2fB", Double(n) / 1e9)
    case 1_000_000...: return String(format: "%.1fM", Double(n) / 1e6)
    case 1_000...: return String(format: "%.1fk", Double(n) / 1e3)
    default: return "\(n)"
    }
}

func shortModel(_ m: String) -> String {
    m.replacingOccurrences(of: "claude-", with: "")
        .replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
}

func bar(_ pct: Double, width: Int = 24) -> String {
    let filled = max(0, min(width, Int((pct / 100 * Double(width)).rounded())))
    let color = pct >= 90 ? "31" : pct >= 70 ? "33" : "38;5;173"
    return c(String(repeating: "█", count: filled), color) + c(String(repeating: "░", count: width - filled), "90")
}

func resetIn(_ s: String?) -> String {
    guard let d = parseISO(s) else { return "" }
    let mins = max(0, Int(d.timeIntervalSinceNow / 60))
    return mins >= 1440 ? "resets in \(mins / 1440)d \(mins % 1440 / 60)h"
                        : "resets in \(mins / 60)h \(mins % 60)m"
}

func table(_ header: [String], _ rows: [[String]], boldLast: Bool = false) {
    let widths = header.indices.map { i in ([header[i]] + rows.map { $0[i] }).map(\.count).max()! }
    func fmt(_ r: [String]) -> String {
        r.enumerated().map { i, v in i == 0 ? v.padding(toLength: widths[i], withPad: " ", startingAt: 0)
                                            : String(repeating: " ", count: widths[i] - v.count) + v }
         .joined(separator: "  ")
    }
    print("  " + c(fmt(header), "90"))
    for (i, r) in rows.enumerated() { print("  " + (boldLast && i == rows.count - 1 ? c(fmt(r), "1") : fmt(r))) }
}

func findClaude() -> String? {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let candidates = path.split(separator: ":").map { "\($0)/claude" }
        + [FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin/claude"]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
}

// MARK: - Commands

func cmdAccount() async -> Bool {
    let profile = readProfile()
    let (state, err) = await refreshStatus()
    print(c("✻ Claude account", "1;38;5;173"))
    if let name = profile?.name { print("  name     \(name)") }
    if let email = profile?.email { print("  email    \(email)") }
    if let org = profile?.organization { print("  org      \(org)") }
    if let plan = state.plan { print("  plan     \(plan.capitalized)") }
    if let err {
        print("  status   " + c("✗ \(err)", "31"))
        return false
    }
    print("  status   " + c("● connected", "32"))
    return true
}

func cmdLimits() async -> Bool {
    let (state, err) = await refreshStatus()
    if let err {
        FileHandle.standardError.write(Data("claudeline: \(err)\n".utf8))
        printCostSummary()
        return false
    }
    print(c("Plan limits", "1"))
    let windows: [(String, Window?, TimeInterval)] = [("5-hour", state.limits?.five_hour, 5 * 3600),
                                                      ("weekly", state.limits?.seven_day, 7 * 86400),
                                                      ("weekly opus", state.limits?.seven_day_opus, 7 * 86400),
                                                      ("weekly sonnet", state.limits?.seven_day_sonnet, 7 * 86400)]
    for (name, w, length) in windows {
        guard let w, let u = w.utilization else { continue }
        var spend = ""
        if let reset = parseISO(w.resets_at) {
            // What claudeline's Claude replies in this window would have cost at API prices.
            let usd = CostLog.total(since: reset.addingTimeInterval(-length))
            if usd > 0 { spend = String(format: " · ≈$%.2f API value", usd) }
        }
        print("  \(name.padding(toLength: 14, withPad: " ", startingAt: 0)) \(bar(u)) \(String(format: "%5.1f%%", u))  \(c(resetIn(w.resets_at) + spend, "90"))")
    }
    printCostSummary()
    return true
}

func printCostSummary() {
    let today = CostLog.total(since: Calendar.current.startOfDay(for: Date()))
    let week = CostLog.total(since: Date().addingTimeInterval(-7 * 86400))
    print(c(String(format: "  API value of claudeline's Claude replies: today ≈$%.2f · 7 days ≈$%.2f", today, week), "90"))
    print(c("  (Claude Code's estimate at API prices — a subscription isn't charged per reply)", "90"))
}

func cmdUsage(days: Int, root: URL = claudeProjectsDir, title: String? = nil) {
    let since = Calendar.current.date(byAdding: .day, value: -days, to: Calendar.current.startOfDay(for: Date()))!
    let rows = scanUsage(root: root, since: since).sorted { $0.value.total > $1.value.total }
    let label = days == 0 ? "today" : "last \(days + 1) days"
    print(c("Usage — \(title.map { "\($0), " } ?? "")\(label)", "1"))
    guard !rows.isEmpty else { print("  " + c("no usage recorded", "90")); return }

    var body = rows.map { m, t in
        [shortModel(m), "\(t.messages)", human(t.input), human(t.output), human(t.cacheWrite), human(t.cacheRead), human(t.total)]
    }
    var sum = Tokens(); rows.forEach { sum.add($0.value) }
    body.append(["TOTAL", "\(sum.messages)", human(sum.input), human(sum.output), human(sum.cacheWrite), human(sum.cacheRead), human(sum.total)])
    table(["model", "msgs", "input", "output", "cache w", "cache r", "total"], body, boldLast: true)
}

func cmdLogin() async -> Bool {
    print(c("Opening Claude sign-in in your browser — use your own Claude account.", "90"))
    guard runClaudeLogin() else { fail("login was cancelled or failed") }
    _ = claudeLoggedIn(refresh: true)
    return await cmdAccount()
}

func cmdLogout() {
    _ = runClaudeInteractive(["auth", "logout"])
    _ = claudeLoggedIn(refresh: true)
    try? FileManager.default.removeItem(at: statusURL)
}

func cmdProjects(pick: Bool) {
    let projects = loadProjects(withUsage: true)
    guard !projects.isEmpty else { fail("no Claude Code projects yet — run `claude` inside a folder first") }
    if pick {
        guard let path = pickProject(projects) else { exit(130) }
        print(path)
        return
    }
    print(c("✻ Claude projects", "1;38;5;173"))
    table(["project", "path", "last used", "tokens 7d"],
          projects.map { [$0.name, abbreviatePath($0.path), timeAgo($0.lastActive), $0.tokens7d > 0 ? human($0.tokens7d) : "–"] })
}

func cmdInit(_ shell: String) {
    guard shell == "zsh" else { fail("only zsh is supported (macOS default shell)", code: 2) }
    let exe = selfPath().replacingOccurrences(of: "'", with: "'\\''")
    print("""
    # claudeline: powerline prompt + Claude project launcher
    _claudeline_precmd() {
      local s=$?
      PROMPT="$('\(exe)' prompt --status $s --cwd "$PWD" 2>/dev/null)"
    }
    typeset -ga precmd_functions
    precmd_functions=(${precmd_functions:#_claudeline_precmd} _claudeline_precmd)
    RPROMPT=''

    # cc: pick a Claude project, cd into it, start Claude Code there (extra args go to claude)
    cc() {
      local dir
      dir="$('\(exe)' projects --pick)" || return
      cd "$dir" && claude "$@"
    }
    """)
}

let help = """
\(c("✻ claudeline", "1;38;5;173")) — Claude account, usage, and an Oh My Posh–style prompt

  claudeline [--yolo] [--minimal] [--no-anim]
                                open the coding agent (Claude subscription, OpenAI, Gemini, OpenRouter)
                                --yolo runs tools without asking · --minimal shows only the model in
                                the prompt · --no-anim skips the intro animation
  claudeline status             account, plan limits, today's usage
  claudeline update             download and install the latest version
  claudeline provider add <name> <url> [model …]
                                add an OpenAI-compatible API on this Mac (key read from stdin or prompted)
  claudeline provider list|remove <name>
  claudeline login              sign in with your Claude account (same login as Claude Code)
  claudeline logout             sign out
  claudeline account            who you're signed in as + connection status
  claudeline limits             5-hour / weekly plan limits
  claudeline usage [--days N]   tokens per model, today plus the previous N days
                   [--here]     only the project in the current folder
  claudeline projects           list Claude Code projects
  claudeline projects --pick    interactive picker (prints the chosen path)
  claudeline init zsh           shell setup: add  eval "$(claudeline init zsh)"  to ~/.zshrc
                                then use  cc  to pick a project and open Claude in it

  CLAUDELINE_ASCII=1            prompt without Nerd Font glyphs
"""

let args = Array(CommandLine.arguments.dropFirst())
func flagValue(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// Flags of the interactive agent: any mix of them, in any order, opens it.
let replFlags: Set<String> = ["--yolo", "--minimal", "--no-anim"]

switch args.first {
case _ where args.allSatisfy(replFlags.contains):
    // The intro reads CLAUDELINE_NO_ANIM, so the flag only has to set it before the REPL starts.
    if args.contains("--no-anim") { setenv("CLAUDELINE_NO_ANIM", "1", 1) }
    await Repl(yolo: args.contains("--yolo"), minimal: args.contains("--minimal")).run()
case "status":
    let ok = await cmdAccount()
    print()
    if ok { _ = await cmdLimits(); print() }
    cmdUsage(days: 0)
case "login": exit(await cmdLogin() ? 0 : 1)
case "logout": cmdLogout()
case "account", "whoami": exit(await cmdAccount() ? 0 : 1)
case "limits": exit(await cmdLimits() ? 0 : 1)
case "usage":
    var days = 0
    if let v = flagValue("--days") {
        guard let n = Int(v), n >= 0 else { fail("--days needs a number ≥ 0", code: 2) }
        days = n
    }
    if args.contains("--here") {
        let cwd = FileManager.default.currentDirectoryPath
        cmdUsage(days: days, root: transcriptDir(forProject: cwd), title: abbreviatePath(cwd))
    } else {
        cmdUsage(days: days)
    }
case "projects": cmdProjects(pick: args.contains("--pick"))
case "prompt":
    let cwd = flagValue("--cwd") ?? FileManager.default.currentDirectoryPath
    print(buildPrompt(cwd: cwd, lastStatus: Int(flagValue("--status") ?? "0") ?? 0), terminator: "")
case "refresh": await refreshStatus()
case "provider":
    switch args.count > 1 ? args[1] : "list" {
    case "add":
        guard args.count >= 4 else { fail("usage: claudeline provider add <name> <url> [model …]", code: 2) }
        let key: String?
        if isatty(STDIN_FILENO) != 0 { key = readSecret("API key for \(args[2]) (hidden): ") }
        else { key = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let key, !key.isEmpty else { fail("no API key given") }
        do {
            let entry = try CustomProviders.add(id: args[2], baseURL: args[3], key: key, models: Array(args.dropFirst(4)))
            print("added \(entry.id) → \(entry.baseURL)\(entry.models.isEmpty ? "" : " · models: " + entry.models.joined(separator: ", "))")
        } catch { fail("\(error)") }
    case "remove", "rm":
        guard args.count == 3 else { fail("usage: claudeline provider remove <name>", code: 2) }
        do { print(try CustomProviders.remove(id: args[2]) ? "removed \(args[2])" : "no custom provider named \(args[2])") }
        catch { fail("\(error)") }
    default:
        let list = CustomProviders.load()
        if list.isEmpty { print("no custom providers — claudeline provider add <name> <url>") }
        for p in list { print("\(p.id)  \(p.baseURL)  \(p.models.joined(separator: ", "))  key: \(Keychain.load(p.id) != nil ? "set" : "missing")") }
    }
case "init": cmdInit(args.count > 1 ? args[1] : "zsh")
case "update":
    exit(runInteractive("/bin/zsh", ["-c", "curl -fsSL https://raw.githubusercontent.com/kuestasp/claudeline/main/get.sh | zsh"]))
case "-h", "--help", "help": print(help)
case "--version", "version": print("claudeline \(claudelineVersion) (macOS)")
default: print(help); exit(2)
}
