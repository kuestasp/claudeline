import Foundation

// The REPL's own prompt line: a powerline of segments (provider, model, git, cwd, tokens, cost, latency)
// chosen in prompt.json. Not the zsh prompt; that one is Prompt.swift.

struct PromptConfig: Equatable {
    static let defaultSegments = ["provider", "model", "git", "cwd", "tokens", "cost", "latency"]

    var segments = PromptConfig.defaultSegments
    var minimal = false

    static var url: URL { claudelineConfigDir.appendingPathComponent("prompt.json") }

    static func load(from url: URL = PromptConfig.url) -> PromptConfig { parse(try? Data(contentsOf: url)) }

    /// Missing file or field gives the default; unknown segment names are dropped; broken JSON gives the defaults.
    static func parse(_ data: Data?) -> PromptConfig {
        var config = PromptConfig()
        guard let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return config }
        if let names = obj["segments"] as? [Any] {
            config.segments = names.compactMap { $0 as? String }.filter(defaultSegments.contains)
        }
        if let minimal = obj["minimal"] as? Bool { config.minimal = minimal }
        return config
    }
}

/// What the segments draw from. Cached by the REPL; nothing here is computed while drawing.
struct PromptInfo {
    var provider: String
    var model: String
    var git: GitState?
    var cwd: String
    var contextTokens: Int?
    var contextWindow: Int?
    var sessionCostUSD = 0.0
    var costKnown = true
    var latency: TimeInterval?
    /// False until the first reply: cost and latency are hidden until there is something to show.
    var hasReplied = false
    var yolo = false
}

/// "~" for home, "~/a" one level under it, otherwise the last two folders ("a/b", "tmp").
func promptCwd(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
    if path == home { return "~" }
    let comps = path.split(separator: "/").map(String.init)
    if path.hasPrefix(home + "/") {
        let rel = path.dropFirst(home.count + 1).split(separator: "/")
        if rel.count == 1 { return "~/" + rel[0] }
    }
    return comps.isEmpty ? "/" : comps.suffix(2).joined(separator: "/")
}

func promptSegments(_ info: PromptInfo, config: PromptConfig, minimal: Bool) -> [Segment] {
    if minimal || config.minimal { return [Segment(bg: 238, fg: 252, text: info.model)] }
    var out: [Segment] = []
    for name in config.segments {
        switch name {
        case "provider": out.append(Segment(bg: 173, fg: 16, text: "✻ " + info.provider))
        case "model": if !info.model.isEmpty { out.append(Segment(bg: 238, fg: 252, text: info.model)) }
        case "git":
            if let git = info.git { out.append(Segment(bg: git.dirty ? 214 : 70, fg: 16, text: git.branch + (git.dirty ? "*" : ""))) }
        case "cwd": out.append(Segment(bg: 31, fg: 255, text: promptCwd(info.cwd)))
        case "tokens":
            guard let used = info.contextTokens, used > 0 else { break }
            var bg = 240
            // Exact fractions: red above 85 %, yellow from 50 %.
            if let w = info.contextWindow, w > 0 { bg = used * 100 > 85 * w ? 160 : used * 100 >= 50 * w ? 178 : 28 }
            out.append(Segment(bg: bg, fg: bg == 240 || bg == 160 ? 255 : 16, text: formatTokens(used) + " tk"))
        case "cost":
            guard info.hasReplied else { break }
            out.append(Segment(bg: 237, fg: 250, text: info.costKnown ? String(format: "$%.4f", info.sessionCostUSD) : "$?"))
        case "latency":
            guard let t = info.latency else { break }
            out.append(Segment(bg: 236, fg: 245, text: String(format: "%.1fs", t)))
        default: break
        }
    }
    if info.yolo { out.append(Segment(bg: 124, fg: 255, text: "yolo")) }
    return out
}

/// Blocks joined by powerline arrows (U+E0B0), then " ❯ ". With ascii: plain blocks and " > ".
/// `color` wraps text in an SGR code; it is `c` outside tests.
func renderReplPrompt(_ segs: [Segment], ascii: Bool, color: (String, String) -> String = c) -> String {
    let arrow = "\u{E0B0}"
    var out = ""
    for (i, s) in segs.enumerated() {
        if i > 0, !ascii { out += color(arrow, "38;5;\(segs[i - 1].bg);48;5;\(s.bg)") }
        out += color(" \(s.text) ", "48;5;\(s.bg);38;5;\(s.fg)")
    }
    if !ascii, let last = segs.last { out += color(arrow, "38;5;\(last.bg)") }
    return out + color(ascii ? " > " : " ❯ ", "1;38;5;173")
}
