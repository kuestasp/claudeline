import Foundation
import Security

// Providers the agent can talk to.
//  - claude: runs Claude Code headless (`claude -p`) so it uses your claude.ai subscription
//            login through Anthropic's own client. No API key.
//  - openai / gemini / openrouter: OpenAI-compatible chat completions with an API key
//            stored in the macOS Keychain.

enum Provider: String, CaseIterable {
    case claude, openai, gemini, openrouter

    var title: String {
        switch self {
        case .claude: return "Claude (subscription via Claude Code)"
        case .openai: return "OpenAI"
        case .gemini: return "Google Gemini"
        case .openrouter: return "OpenRouter"
        }
    }

    /// API base; CLAUDELINE_<PROVIDER>_BASE_URL overrides it (proxies, local OpenAI-compatible servers).
    var baseURL: URL? {
        if let v = ProcessInfo.processInfo.environment["CLAUDELINE_\(rawValue.uppercased())_BASE_URL"], !v.isEmpty {
            return URL(string: v)
        }
        switch self {
        case .claude: return nil
        case .openai: return URL(string: "https://api.openai.com/v1")
        case .gemini: return URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")
        case .openrouter: return URL(string: "https://openrouter.ai/api/v1")
        }
    }

    /// Where the user creates a key.
    var keyURL: String {
        switch self {
        case .claude: return ""
        case .openai: return "https://platform.openai.com/api-keys"
        case .gemini: return "https://aistudio.google.com/apikey"
        case .openrouter: return "https://openrouter.ai/keys"
        }
    }

    var defaultModel: String {
        switch self {
        case .claude: return "sonnet"
        case .openai: return "gpt-4o"
        case .gemini: return "gemini-2.5-flash"
        case .openrouter: return "openrouter/auto"
        }
    }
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
    var req = URLRequest(url: p.baseURL!.appendingPathComponent("models"))
    req.timeoutInterval = 15
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    let (data, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else {
        throw ProviderError(description: "\(p.title) /models returned HTTP \(code): \(String(decoding: data, as: UTF8.self).prefix(200))")
    }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = obj["data"] as? [[String: Any]] else {
        throw ProviderError(description: "\(p.title) /models returned an unexpected response")
    }
    var ids = list.compactMap { $0["id"] as? String }
    if p == .gemini { ids = ids.map { $0.replacingOccurrences(of: "models/", with: "") } }
    if p == .openai {
        // /v1/models also lists embeddings, audio, image and moderation models; keep chat models.
        let skip = ["embedding", "tts", "whisper", "dall-e", "image", "audio", "realtime", "transcribe",
                    "moderation", "davinci", "babbage", "search", "sora"]
        ids = ids.filter { id in !skip.contains { id.contains($0) } }
    }
    return ids.sorted()
}
