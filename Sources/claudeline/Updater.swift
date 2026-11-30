import Foundation

// Automatic updates: once a day claudeline asks GitHub for the latest release. When a newer one
// exists, the next start installs it in the background (the same one-line installer, without
// questions) and the start after that runs the new version.

let claudelineVersion = "1.3.2"

enum Updater {
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/claudeline")
    static let state = dir.appendingPathComponent("update.json")
    static let log = dir.appendingPathComponent("update.log")
    static let lock = dir.appendingPathComponent("update.lock")
    static let latestURL = URL(string: "https://api.github.com/repos/kuestasp/claudeline/releases/latest")!
    static let installer = "https://raw.githubusercontent.com/kuestasp/claudeline/main/get.sh"

    struct State: Codable { var checkedAt: Date; var latest: String }

    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] { v.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    static func load() -> State? {
        guard let data = try? Data(contentsOf: state) else { return nil }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return try? d.decode(State.self, from: data)
    }

    /// Called at startup. Starts a background update if one is known to exist, and refreshes the
    /// "latest version" info at most once a day. Never blocks; prints one line when updating.
    static func run() {
        guard ProcessInfo.processInfo.environment["CLAUDELINE_NO_UPDATE"] != "1" else { return }
        if let s = load(), isNewer(s.latest, than: claudelineVersion) { startBackgroundUpdate(to: s.latest) }
        if (load()?.checkedAt).map({ Date().timeIntervalSince($0) > 86400 }) ?? true {
            Task.detached { await check() }
        }
    }

    static func check() async {
        var req = URLRequest(url: latestURL)
        req.timeoutInterval = 8
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try? e.encode(State(checkedAt: Date(), latest: tag)).write(to: state, options: .atomic)
    }

    static func startBackgroundUpdate(to version: String) {
        // One updater at a time; a lock older than 15 minutes is from a run that died.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: lock.path),
           let m = attrs[.modificationDate] as? Date, Date().timeIntervalSince(m) < 900 { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: lock.path, contents: nil)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", "curl -fsSL \(installer) | zsh; rm -f '\(lock.path)'"]
        var env = ProcessInfo.processInfo.environment
        env["CLAUDELINE_NONINTERACTIVE"] = "1"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        if let h = try? FileHandle(forWritingTo: log) { p.standardOutput = h; p.standardError = h }
        guard (try? p.run()) != nil else { try? FileManager.default.removeItem(at: lock); return }
        print(c("  ⟳ updating claudeline to \(version) in the background — the next start uses it", "90"))
    }
}
