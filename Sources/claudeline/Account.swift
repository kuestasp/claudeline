import CryptoKit
import Foundation

// The Claude account is the one Claude Code is signed into: OAuth credentials live in the
// login Keychain ("Claude Code-credentials"), profile details in ~/.claude.json.

struct Credentials {
    let accessToken: String
    let expiresAt: Date?
    let plan: String?          // e.g. "pro", "max"
    var expired: Bool { expiresAt.map { $0 < Date() } ?? false }
}

struct Profile {
    let name: String?
    let email: String?
    let organization: String?
}

enum AccountError: Error, CustomStringConvertible {
    case notLoggedIn, expired, http(Int, String), decode
    var description: String {
        switch self {
        case .notLoggedIn: return "not signed in — run `claudeline login`"
        case .expired: return "session expired — run `claudeline login` (or just open `claude` once)"
        case .http(let c, let b): return "usage endpoint returned HTTP \(c): \(b.prefix(200))"
        case .decode: return "usage endpoint returned an unexpected response"
        }
    }
    /// Short label for the prompt.
    var short: String {
        switch self {
        case .notLoggedIn: return "not signed in"
        case .expired: return "session expired"
        case .http(let c, _): return "HTTP \(c)"
        case .decode: return "bad response"
        }
    }
}

/// Keychain service Claude Code uses for a custom CLAUDE_CONFIG_DIR:
/// "Claude Code-credentials-" + first 8 hex chars of sha256(config dir).
func claudelineKeychainService() -> String {
    let dir = claudelineClaudeDir.path.precomposedStringWithCanonicalMapping
    let hex = SHA256.hash(data: Data(dir.utf8)).map { String(format: "%02x", $0) }.joined()
    return "Claude Code-credentials-" + hex.prefix(8)
}

/// OAuth credentials of claudeline's own Claude login (not the machine-wide `claude` login).
func readCredentials() throws -> Credentials {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-s", claudelineKeychainService(), "-w"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0,
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let oauth = obj["claudeAiOauth"] as? [String: Any],
          let token = oauth["accessToken"] as? String, !token.isEmpty
    else { throw AccountError.notLoggedIn }
    return Credentials(
        accessToken: token,
        expiresAt: (oauth["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
        plan: oauth["subscriptionType"] as? String)
}

let claudeConfigURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")

func readClaudeConfig() -> [String: Any] {
    guard let data = try? Data(contentsOf: claudeConfigURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

func readProfile() -> Profile? {
    let url = claudelineClaudeDir.appendingPathComponent(".claude.json")
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let a = obj["oauthAccount"] as? [String: Any] else { return nil }
    return Profile(name: (a["displayName"] ?? a["fullName"]) as? String,
                   email: a["emailAddress"] as? String,
                   organization: a["organizationName"] as? String)
}

// MARK: - Plan limits (undocumented endpoint used by Claude Code's /usage)

struct Window: Codable { let utilization: Double?; let resets_at: String? }
struct Limits: Codable {
    let five_hour: Window?
    let seven_day: Window?
    let seven_day_opus: Window?
    let seven_day_sonnet: Window?
}

func fetchLimits(token: String) async throws -> Limits {
    var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
    req.timeoutInterval = 8
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    let (data, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    if code == 401 { throw AccountError.expired }
    guard code == 200 else { throw AccountError.http(code, String(decoding: data, as: UTF8.self)) }
    guard let limits = try? JSONDecoder().decode(Limits.self, from: data) else { throw AccountError.decode }
    return limits
}

// MARK: - Status cache (keeps the prompt off the network and the Keychain)

struct StatusCache: Codable {
    var plan: String?
    var limits: Limits?
    var error: String?        // short label when the last refresh failed
    var fetchedAt: Date
}

let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("claudeline")
let statusURL = cacheDir.appendingPathComponent("status.json")
let refreshLockURL = cacheDir.appendingPathComponent("refresh.lock")

func loadStatus() -> StatusCache? {
    guard let data = try? Data(contentsOf: statusURL) else { return nil }
    let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
    return try? d.decode(StatusCache.self, from: data)
}

/// Fetches plan + limits and writes the cache. Returns the fresh state.
@discardableResult
func refreshStatus() async -> (StatusCache, AccountError?) {
    var state = StatusCache(plan: nil, limits: nil, error: nil, fetchedAt: Date())
    var failure: AccountError?
    do {
        let creds = try readCredentials()
        state.plan = creds.plan
        if creds.expired { throw AccountError.expired }
        state.limits = try await fetchLimits(token: creds.accessToken)
    } catch let e as AccountError {
        failure = e
    } catch {
        failure = .http(0, error.localizedDescription)
    }
    state.error = failure?.short

    try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    try? enc.encode(state).write(to: statusURL, options: .atomic)
    try? FileManager.default.removeItem(at: refreshLockURL)
    return (state, failure)
}

/// Starts `claudeline refresh` detached if the cache is older than `maxAge`. Never blocks the caller.
func refreshInBackgroundIfStale(maxAge: TimeInterval) {
    let fm = FileManager.default
    if let s = loadStatus(), Date().timeIntervalSince(s.fetchedAt) < maxAge { return }
    // A lock younger than 30s means a refresh is already running.
    if let attrs = try? fm.attributesOfItem(atPath: refreshLockURL.path),
       let m = attrs[.modificationDate] as? Date, Date().timeIntervalSince(m) < 30 { return }
    try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    fm.createFile(atPath: refreshLockURL.path, contents: nil)

    let p = Process()
    p.executableURL = URL(fileURLWithPath: selfPath())
    p.arguments = ["refresh"]
    // Null stdio so the prompt's command substitution doesn't wait for the child.
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

func selfPath() -> String {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return CommandLine.arguments[0] }
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}
