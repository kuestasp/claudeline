import Foundation

// Providers the agent can talk to.
//  - claude: runs Claude Code headless (`claude -p`) so it uses your claude.ai subscription
//            login through Anthropic's own client. No API key.
//  - openai / gemini / openrouter: OpenAI-compatible chat completions with an API key
//            stored in the macOS Keychain.
//  - custom: any OpenAI-compatible endpoint a user adds on their own machine
//            (~/.config/claudeline/providers.json + Keychain). Never part of the repo.

struct Provider: Hashable {
    let rawValue: String
    let title: String
    let defaultBaseURL: URL?
    let keyURL: String
    let defaultModel: String
    /// Models always offered in the picker, even if the endpoint's /models list omits them.
    let pinnedModels: [String]
    let isCustom: Bool
    /// Speaks only the Responses API (/responses), not /chat/completions.
    var usesResponses = false

    static func == (a: Provider, b: Provider) -> Bool { a.rawValue == b.rawValue }
    func hash(into h: inout Hasher) { h.combine(rawValue) }

    static let claude = Provider(rawValue: "claude", title: "Claude (subscription via Claude Code)", defaultBaseURL: nil,
                                 keyURL: "", defaultModel: "sonnet", pinnedModels: [], isCustom: false)
    static let openai = Provider(rawValue: "openai", title: "OpenAI", defaultBaseURL: URL(string: "https://api.openai.com/v1"),
                                 keyURL: "https://platform.openai.com/api-keys", defaultModel: "gpt-4o", pinnedModels: [], isCustom: false)
    static let gemini = Provider(rawValue: "gemini", title: "Google Gemini",
                                 defaultBaseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai"),
                                 keyURL: "https://aistudio.google.com/apikey", defaultModel: "gemini-2.5-flash", pinnedModels: [], isCustom: false)
    static let openrouter = Provider(rawValue: "openrouter", title: "OpenRouter", defaultBaseURL: URL(string: "https://openrouter.ai/api/v1"),
                                     keyURL: "https://openrouter.ai/keys", defaultModel: "openrouter/auto", pinnedModels: [], isCustom: false)
    static let builtins = [claude, openai, gemini, openrouter]

    /// Built-ins plus this machine's custom providers.
    static var allCases: [Provider] { builtins + CustomProviders.load().map(\.provider) }

    init(rawValue: String, title: String, defaultBaseURL: URL?, keyURL: String, defaultModel: String,
         pinnedModels: [String], isCustom: Bool) {
        self.rawValue = rawValue; self.title = title; self.defaultBaseURL = defaultBaseURL; self.keyURL = keyURL
        self.defaultModel = defaultModel; self.pinnedModels = pinnedModels; self.isCustom = isCustom
    }

    init?(rawValue: String) {
        guard let p = Provider.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = p
    }

    /// API base; CLAUDELINE_<PROVIDER>_BASE_URL overrides it (proxies, local OpenAI-compatible servers).
    var baseURL: URL? {
        let key = "CLAUDELINE_\(rawValue.uppercased().replacingOccurrences(of: "-", with: "_"))_BASE_URL"
        if let v = ProcessInfo.processInfo.environment[key], !v.isEmpty { return URL(string: v) }
        return defaultBaseURL
    }
}

// MARK: - Custom providers (local to this machine)

struct CustomProviderConfig: Codable {
    var id: String
    var title: String
    var baseURL: String
    var models: [String]
    /// Last model list read from the endpoint's /models, still offered when it can't be reached.
    var detected: [String]?
    /// "responses" when the endpoint only speaks the Responses API; absent means chat completions.
    var api: String?

    var provider: Provider {
        let cached = (detected ?? []).filter { !models.contains($0) }
        var p = Provider(rawValue: id, title: title, defaultBaseURL: URL(string: baseURL), keyURL: "",
                         defaultModel: models.first ?? detected?.first ?? "", pinnedModels: models + cached, isCustom: true)
        p.usesResponses = api == "responses"
        return p
    }
}

enum CustomProviders {
    static let url = claudelineConfigDir.appendingPathComponent("providers.json")

    static func load() -> [CustomProviderConfig] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CustomProviderConfig].self, from: data)) ?? []
    }

    static func save(_ list: [CustomProviderConfig]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(list).write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    /// Accepts a base URL or a full …/chat/completions URL and returns the base (…/v1).
    static func normalizeBaseURL(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in ["/chat/completions", "/chat/completion", "/completions", "/models"] where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
        }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), u.scheme == "https" || u.scheme == "http", u.host != nil else { return nil }
        return s
    }

    /// Adds or replaces a provider and stores its key in the Keychain.
    static func add(id rawID: String, baseURL: String, key: String, models: [String]) throws -> CustomProviderConfig {
        let id = rawID.lowercased().replacingOccurrences(of: "[^a-z0-9-]", with: "-", options: .regularExpression)
        guard !id.isEmpty, !Provider.builtins.contains(where: { $0.rawValue == id }) else {
            throw ProviderError(description: "pick a name other than \(Provider.builtins.map(\.rawValue).joined(separator: ", "))")
        }
        guard let base = normalizeBaseURL(baseURL) else { throw ProviderError(description: "not a valid URL: \(baseURL)") }
        guard Keychain.save(key, for: id) else { throw ProviderError(description: "could not save the key to the Keychain") }
        var list = load().filter { $0.id != id }
        var seen = Set<String>()
        let entry = CustomProviderConfig(id: id, title: rawID, baseURL: base, models: models.filter { seen.insert($0).inserted })
        list.append(entry)
        try save(list)
        return entry
    }

    /// Stores the model list an endpoint returned, so it's still offered when the endpoint is down.
    static func remember(detected ids: [String], for id: String) {
        var list = load()
        guard let i = list.firstIndex(where: { $0.id == id }), list[i].detected != ids.sorted() else { return }
        list[i].detected = ids.sorted()
        try? save(list)
    }

    /// Remembers that an endpoint wants the Responses API, so the next session goes there first.
    static func setAPI(_ api: String, for id: String) {
        var list = load()
        guard let i = list.firstIndex(where: { $0.id == id }), list[i].api != api else { return }
        list[i].api = api
        try? save(list)
    }

    /// Records which API answered when nothing is saved yet ("chat"); never overrides a saved choice.
    static func setAPIIfEmpty(_ api: String, for id: String) {
        var list = load()
        guard let i = list.firstIndex(where: { $0.id == id }), (list[i].api ?? "").isEmpty else { return }
        list[i].api = api
        try? save(list)
    }

    static func remove(id: String) throws -> Bool {
        let list = load()
        guard list.contains(where: { $0.id == id }) else { return false }
        try save(list.filter { $0.id != id })
        Keychain.delete(id)
        return true
    }
}

/// Human-readable name for a model id: "glm-5.3-flash" → "GLM 5.3 Flash", "kimi-k2-pro" → "Kimi K2 Pro".
func displayModelName(_ id: String) -> String {
    let acronyms = ["glm", "gpt", "ai", "llm", "qwq", "r1", "v3", "o1", "o3", "o4"]
    let base = id.split(separator: "/").last.map(String.init) ?? id
    return base.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { part -> String in
        let s = String(part)
        if acronyms.contains(s.lowercased()) { return s.uppercased() }
        if s.first?.isNumber == true { return s }
        if s.count <= 2, s.contains(where: \.isNumber) { return s.uppercased() }   // k2 → K2
        return s.prefix(1).uppercased() + s.dropFirst()
    }.joined(separator: " ")
}

/// One readable line for network failures instead of Foundation's full NSError dump.
func friendlyError(_ error: Error) -> String {
    if let e = error as? ProviderError { return e.description }
    guard let u = error as? URLError else { return error.localizedDescription }
    let host = u.failingURL?.host ?? "the server"
    switch u.code {
    case .cannotFindHost, .dnsLookupFailed:
        return "can't reach \(host): the name doesn't resolve (service down, wrong URL, or blocked on this network)"
    case .notConnectedToInternet: return "no internet connection"
    case .timedOut: return "\(host) didn't answer in time"
    case .cannotConnectToHost: return "\(host) refused the connection"
    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
        return "secure connection to \(host) failed"
    case .cancelled: return "cancelled"
    default: return "\(host): \(u.localizedDescription)"
    }
}

/// The "message" from an OpenAI-style error body, or the body itself.
func apiErrorMessage(_ body: String) -> String {
    if let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)),
       let dict = (obj as? [String: Any]) ?? (obj as? [[String: Any]])?.first,
       let err = dict["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
    return String(body.prefix(300))
}

/// Full Claude model ids this Mac has actually used (from Claude Code transcripts), newest first.
/// Real ids only — nothing guessed. Claude Code accepts them with --model.
func seenClaudeModels() -> [String] {
    let roots = [claudeProjectsDir, claudelineClaudeDir.appendingPathComponent("projects")]
    let cutoff = Date().addingTimeInterval(-60 * 86400)
    let marker = Data("\"model\":\"claude-".utf8)
    var found: [String: Date] = [:]
    for root in roots {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            guard let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  mtime > cutoff, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            var start = data.startIndex
            while let r = data[start...].firstRange(of: marker) {
                let idStart = r.upperBound - 7   // keep the "claude-" prefix
                guard let end = data[r.upperBound...].firstIndex(of: UInt8(ascii: "\"")) else { break }
                let id = String(decoding: data[idStart..<end], as: UTF8.self)
                if id.count < 60, found[id].map({ $0 < mtime }) ?? true { found[id] = mtime }
                start = end
            }
        }
    }
    return found.sorted { $0.value > $1.value }.map(\.key)
}

// MARK: - Keychain

/// Keys are stored through /usr/bin/security. Items created by the claudeline binary itself are
/// tied to that exact build, so every update would make macOS ask for Keychain access again
/// (and block until someone clicks). The `security` tool's identity never changes.
enum Keychain {
    static let service = "claudeline"

    private static func security(_ args: [String], input: String? = nil) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let pipe = Pipe()
        let stdin = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        if input == nil { p.standardInput = FileHandle.nullDevice } else { p.standardInput = stdin }
        guard (try? p.run()) != nil else { return (127, "") }
        if let input {
            // We still hold the read end, so this can't raise SIGPIPE.
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The secret goes to `security -i` on stdin, never into argv where `ps` could show it.
    static func save(_ secret: String, for account: String) -> Bool {
        guard !secret.contains("\n"), !secret.contains("\r") else { return false }
        func quoted(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let command = "add-generic-password -U -s \(quoted(service)) -a \(quoted(account)) -w \(quoted(secret))\n"
        return security(["-i"], input: command).status == 0
    }

    static func load(_ account: String) -> String? {
        let r = security(["find-generic-password", "-s", service, "-a", account, "-w"])
        guard r.status == 0 else { return nil }
        let value = r.output.trimmingCharacters(in: .newlines)
        return value.isEmpty ? nil : value
    }

    static func delete(_ account: String) {
        _ = security(["delete-generic-password", "-s", service, "-a", account])
    }
}

func apiKey(for p: Provider) -> String? {
    let env = ["openai": "OPENAI_API_KEY", "gemini": "GEMINI_API_KEY", "openrouter": "OPENROUTER_API_KEY"][p.rawValue]
    if let env, let v = ProcessInfo.processInfo.environment[env], !v.isEmpty { return v }
    return Keychain.load(p.rawValue)
}

func isConnected(_ p: Provider) -> Bool {
    p == .claude ? claudeLoggedIn() : apiKey(for: p) != nil
}

// MARK: - Model lists

struct ProviderError: Error, CustomStringConvertible {
    let description: String
    /// The endpoint has no usable /models (404, 405, or a reply that isn't a model list).
    var endpointMissing = false
}

/// Context window sizes some /models lists include, keyed by endpoint and model id.
enum ContextWindows {
    private static let lock = NSLock()
    private static var sizes: [String: Int] = [:]

    static func record(base: URL, _ list: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        for m in list {
            guard let id = m["id"] as? String else { continue }
            // Field names differ by server: OpenRouter, vLLM, and assorted gateways.
            let n = ["context_length", "context_window", "max_context_length", "max_model_len"].lazy.compactMap { m[$0] as? Int }.first
            if let n, n > 0 { sizes[base.absoluteString + " " + id.replacingOccurrences(of: "models/", with: "")] = n }
        }
    }

    static func lookup(_ p: Provider, _ model: String) -> Int? {
        guard let base = p.baseURL else { return nil }
        lock.lock(); defer { lock.unlock() }
        return sizes[base.absoluteString + " " + model]
    }
}

func listModels(_ p: Provider) async throws -> [String] {
    if p == .claude {
        // Claude Code takes these aliases (always the latest of each family) or a full model id.
        let aliases = ["opus", "sonnet", "haiku", "opusplan"]
        return aliases + seenClaudeModels().filter { !aliases.contains($0) }
    }
    guard let key = apiKey(for: p) else { throw ProviderError(description: "\(p.title) not connected — /connect") }
    guard let base = p.baseURL else { throw ProviderError(description: "\(p.title) has no API URL") }
    var ids: [String] = []
    do {
        ids = try await fetchModelIDs(base: base, key: key, title: p.title)
        if p.isCustom { CustomProviders.remember(detected: ids, for: p.rawValue) }
    } catch {
        // Custom endpoints often don't implement /models; their pinned models still work.
        guard !p.pinnedModels.isEmpty else { throw error }
    }
    if p == .gemini { ids = ids.map { $0.replacingOccurrences(of: "models/", with: "") } }
    if p == .openai {
        // /v1/models also lists embeddings, audio, image and moderation models; keep chat models.
        let skip = ["embedding", "tts", "whisper", "dall-e", "image", "audio", "realtime", "transcribe",
                    "moderation", "davinci", "babbage", "search", "sora"]
        ids = ids.filter { id in !skip.contains { id.contains($0) } }
    }
    let fetched = ids.sorted()
    return p.pinnedModels + fetched.filter { !p.pinnedModels.contains($0) }
}

/// GET <base>/models with a bearer key. Works before anything is saved, so /connect can test a key.
func fetchModelIDs(base: URL, key: String, title: String) async throws -> [String] {
    var req = URLRequest(url: base.appendingPathComponent("models"))
    req.timeoutInterval = 15
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    let data: Data, resp: URLResponse
    do { (data, resp) = try await URLSession.shared.data(for: req) } catch {
        throw ProviderError(description: "\(title): \(friendlyError(error))")
    }
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else {
        throw ProviderError(description: "\(title) /models returned HTTP \(code): \(apiErrorMessage(String(decoding: data, as: UTF8.self)))",
                            endpointMissing: code == 404 || code == 405)
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = obj["data"] as? [[String: Any]] else {
        throw ProviderError(description: "\(title) /models returned an unexpected response", endpointMissing: true)
    }
    ContextWindows.record(base: base, list)
    return list.compactMap { $0["id"] as? String }
}

// MARK: - Connect: paste a key (and a URL if needed); provider and models are detected

/// Which built-in provider a key or URL belongs to, if any.
func detectBuiltin(key: String, url: String?) -> Provider? {
    if let url, !url.isEmpty {
        let host = URL(string: url.hasPrefix("http") ? url : "https://" + url)?.host ?? ""
        if host.hasSuffix("openai.com") { return .openai }
        if host.hasSuffix("openrouter.ai") { return .openrouter }
        if host.hasSuffix("generativelanguage.googleapis.com") { return .gemini }
        return nil
    }
    if key.hasPrefix("sk-or-") { return .openrouter }
    if key.hasPrefix("AIza") { return .gemini }
    return .openai
}

/// Short provider name from an endpoint host: "api.example.cn" → "example".
func providerName(fromHost host: String) -> String {
    let skip: Set<String> = ["api", "www", "openai", "v1", "gateway", "llm"]
    if host == "localhost" || host.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) { return "local" }
    let labels = host.lowercased().split(separator: ".").map(String.init)
    let core = labels.count > 1 ? Array(labels.dropLast()) : labels
    return core.first { !skip.contains($0) } ?? core.last ?? "custom"
}

struct ConnectResult { let provider: Provider; let models: [String] }

/// Tests the key, then saves it. Built-in providers are recognised from the key or URL; anything
/// else becomes a custom provider named after its host. `manualModels` is used when the endpoint
/// has no /models list.
func connectAPI(key rawKey: String, url rawURL: String?, manualModels: [String] = []) async throws -> ConnectResult {
    let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { throw ProviderError(description: "no API key given") }
    if key.hasPrefix("sk-ant-") {
        throw ProviderError(description: "that's an Anthropic API key — for Claude use your subscription: /login claude")
    }
    let url = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines)

    if let builtin = detectBuiltin(key: key, url: url) {
        let ids = try await fetchModelIDs(base: builtin.baseURL!, key: key, title: builtin.title)
        guard Keychain.save(key, for: builtin.rawValue) else { throw ProviderError(description: "could not save the key to the Keychain") }
        // listModels applies per-provider filtering (e.g. drops OpenAI's non-chat models).
        return ConnectResult(provider: builtin, models: (try? await listModels(builtin)) ?? ids)
    }

    guard let url, let base = CustomProviders.normalizeBaseURL(url.hasPrefix("http") ? url : "https://" + url),
          let baseURL = URL(string: base), let host = baseURL.host else {
        throw ProviderError(description: "not a valid URL: \(rawURL ?? "")")
    }
    let name = providerName(fromHost: host)
    var ids: [String] = []
    do {
        ids = try await fetchModelIDs(base: baseURL, key: key, title: name)
    } catch {
        // No model list: still usable when the user names the models. A bad key or an unreachable host is not that.
        guard !manualModels.isEmpty, (error as? ProviderError)?.endpointMissing == true else { throw error }
    }
    let entry = try CustomProviders.add(id: name, baseURL: base, key: key, models: manualModels)
    return ConnectResult(provider: entry.provider, models: manualModels + ids.sorted().filter { !manualModels.contains($0) })
}
