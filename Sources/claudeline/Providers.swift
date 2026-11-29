import Foundation
import Security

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

    var provider: Provider {
        Provider(rawValue: id, title: title, defaultBaseURL: URL(string: baseURL), keyURL: "",
                 defaultModel: models.first ?? "", pinnedModels: models, isCustom: true)
    }
}

enum CustomProviders {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/claudeline/providers.json")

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
        let entry = CustomProviderConfig(id: id, title: rawID, baseURL: base, models: models)
        list.append(entry)
        try save(list)
        return entry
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

// MARK: - Keychain

enum Keychain {
    static let service = "claudeline"

    static func save(_ secret: String, for account: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(secret.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func load(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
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
}

func listModels(_ p: Provider) async throws -> [String] {
    if p == .claude {
        // Claude Code takes these aliases (always the latest of each family) or a full model id.
        return ["opus", "sonnet", "haiku", "opusplan"]
    }
    guard let key = apiKey(for: p) else { throw ProviderError(description: "\(p.title) not connected — /login \(p.rawValue)") }
    guard let base = p.baseURL else { throw ProviderError(description: "\(p.title) has no API URL") }
    var req = URLRequest(url: base.appendingPathComponent("models"))
    req.timeoutInterval = 15
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

    var ids: [String] = []
    do {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw ProviderError(description: "\(p.title) /models returned HTTP \(code): \(String(decoding: data, as: UTF8.self).prefix(200))")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else {
            throw ProviderError(description: "\(p.title) /models returned an unexpected response")
        }
        ids = list.compactMap { $0["id"] as? String }
    } catch {
        // Custom endpoints often don't implement /models; their pinned models still work.
        guard !p.pinnedModels.isEmpty else {
            throw (error as? ProviderError) ?? ProviderError(description: "\(p.title): \(error.localizedDescription)")
        }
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
