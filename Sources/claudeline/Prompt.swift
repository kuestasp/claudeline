import Foundation

// Oh My Posh–style two-line powerline prompt, emitted as zsh prompt escapes (%K/%F colors),
// so zsh measures its width correctly without %{ %} wrappers.
//
//   ╭─ user  ~/path  branch ±  ✻ Pro · 5h 42% · 7d 13%
//   ╰─❯

struct Glyphs {
    let leftCap, sep, rightCap, apple, folder, branch, claude, prompt, fail: String

    static let nerd = Glyphs(leftCap: "\u{E0B6}", sep: "\u{E0B0}", rightCap: "\u{E0B4}",
                             apple: "\u{F179} ", folder: "\u{F07C} ", branch: "\u{E0A0} ",
                             claude: "✻ ", prompt: "❯", fail: "\u{F00D} ")
    // For terminals without a Nerd Font: CLAUDELINE_ASCII=1
    static let ascii = Glyphs(leftCap: "", sep: "", rightCap: "", apple: "", folder: "",
                              branch: "git:", claude: "claude ", prompt: ">", fail: "x ")
}

struct Segment { let bg: Int; let fg: Int; let text: String }

func zshEscape(_ s: String) -> String { s.replacingOccurrences(of: "%", with: "%%") }

func renderPowerline(_ segs: [Segment], _ g: Glyphs) -> String {
    guard let first = segs.first else { return "" }
    var out = "%k%F{\(first.bg)}\(g.leftCap)"
    for (i, s) in segs.enumerated() {
        if i > 0 { out += "%F{\(segs[i - 1].bg)}%K{\(s.bg)}\(g.sep)" }
        out += "%K{\(s.bg)}%F{\(s.fg)} \(zshEscape(s.text)) "
    }
    out += "%k%F{\(segs.last!.bg)}\(g.rightCap)%f"
    return out
}

func abbreviatePath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    var p = path
    if p == home { p = "~" } else if p.hasPrefix(home + "/") { p = "~" + p.dropFirst(home.count) }
    let parts = p.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count > 4 else { return p }
    return ([parts[0], "…"] + parts.suffix(2)).joined(separator: "/")
}

struct GitState { let branch: String; let dirty: Bool; let ahead: Int; let behind: Int }

func gitState(at dir: String) -> GitState? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", dir, "--no-optional-locks", "status", "--porcelain=v2", "--branch"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }

    var branch = "?", dirty = false, ahead = 0, behind = 0, oid = ""
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        if line.hasPrefix("# branch.head ") { branch = String(line.dropFirst(14)) }
        else if line.hasPrefix("# branch.oid ") { oid = String(line.dropFirst(13).prefix(7)) }
        else if line.hasPrefix("# branch.ab ") {
            let ab = line.dropFirst(12).split(separator: " ")
            ahead = Int(ab.first?.dropFirst() ?? "") ?? 0
            behind = Int(ab.last?.dropFirst() ?? "") ?? 0
        } else if !line.hasPrefix("#") { dirty = true }
    }
    if branch == "(detached)" { branch = oid }
    return GitState(branch: branch, dirty: dirty, ahead: ahead, behind: behind)
}

func claudeSegment(_ g: Glyphs) -> Segment {
    refreshInBackgroundIfStale(maxAge: 60)
    guard let s = loadStatus() else { return Segment(bg: 238, fg: 250, text: g.claude + "connecting…") }
    if let err = s.error, s.limits == nil { return Segment(bg: 160, fg: 255, text: g.claude + err) }

    var parts: [String] = []
    if let plan = s.plan { parts.append(plan.prefix(1).uppercased() + plan.dropFirst()) }
    let five = s.limits?.five_hour?.utilization
    if let five { parts.append("5h \(Int(five.rounded()))%") }
    if let week = s.limits?.seven_day?.utilization { parts.append("7d \(Int(week.rounded()))%") }

    let bg = (five ?? 0) >= 90 ? 160 : (five ?? 0) >= 70 ? 172 : 173
    return Segment(bg: bg, fg: 255, text: g.claude + parts.joined(separator: " · "))
}

func buildPrompt(cwd: String, lastStatus: Int) -> String {
    let g = ProcessInfo.processInfo.environment["CLAUDELINE_ASCII"] == "1" ? Glyphs.ascii : Glyphs.nerd
    var segs = [
        Segment(bg: 236, fg: 255, text: g.apple + NSUserName()),
        Segment(bg: 31, fg: 255, text: g.folder + abbreviatePath(cwd)),
    ]
    if let git = gitState(at: cwd) {
        var t = g.branch + git.branch
        if git.ahead > 0 { t += " ↑\(git.ahead)" }
        if git.behind > 0 { t += " ↓\(git.behind)" }
        if git.dirty { t += " ±" }
        segs.append(Segment(bg: git.dirty ? 214 : 70, fg: 16, text: t))
    }
    segs.append(claudeSegment(g))
    if lastStatus != 0 { segs.append(Segment(bg: 124, fg: 255, text: g.fail + "\(lastStatus)")) }

    let arrow = lastStatus == 0 ? "%F{76}\(g.prompt)%f" : "%F{196}\(g.prompt)%f"
    return "%F{240}╭─%f" + renderPowerline(segs, g) + "\n%F{240}╰─%f" + arrow + " "
}
