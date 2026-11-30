import Foundation

// Session toggles that change what goes over the wire: /fast (high reasoning effort), /throttle
// (retry 429/503 with backoff) and /limit-tools (cap tool output). None of them is persisted.

/// Extra request fields for /fast. Responses API: reasoning.effort; OpenAI chat: reasoning_effort;
/// DeepSeek models: thinking; OpenRouter: reasoning_effort; anything else gets nothing (it could reject the field).
func fastFields(provider: Provider, model: String, responses: Bool) -> [String: Any] {
    if responses { return ["reasoning": ["effort": "high"]] }
    if provider == .openai { return ["reasoning_effort": "high"] }
    if model.lowercased().contains("deepseek") { return ["thinking": ["type": "enabled"]] }
    if provider == .openrouter { return ["reasoning_effort": "high"] }
    return [:]
}

/// Claude Code reads its thinking budget from this variable.
let fastThinkingTokens = "31999"

// MARK: - /throttle

/// Seconds to wait before retry number `attempt` (0-based): the server's Retry-After (capped at 30) or 1, 2, 4, 8.
func throttleDelay(retryAfter: String?, attempt: Int) -> Int {
    if let s = retryAfter?.trimmingCharacters(in: .whitespaces), let n = Int(s), n >= 0 { return min(30, n) }
    return 1 << min(attempt, 3)
}

/// Runs `send`; with `enabled`, a 429 or 503 is retried up to 4 times after a visible wait.
/// `beforeWait` lets the caller clear its own status line first. ctrl-c (task cancellation) aborts the wait.
func withThrottle<T>(_ enabled: Bool, title: String, beforeWait: (() -> Void)? = nil,
                     _ send: () async throws -> (T, URLResponse)) async throws -> (T, URLResponse) {
    var attempt = 0
    while true {
        let result = try await send()
        let http = result.1 as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        guard enabled, code == 429 || code == 503, attempt < 4 else { return result }
        let wait = throttleDelay(retryAfter: http?.value(forHTTPHeaderField: "Retry-After"), attempt: attempt)
        beforeWait?()
        print(c("  ↻ \(title) HTTP \(code) — retrying in \(wait)s", "33"))
        try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
        attempt += 1
    }
}

// MARK: - /limit-tools

let toolOutputLimit = 2048

/// A result longer than 2048 bytes keeps its first 2048 bytes (cut on a UTF-8 boundary) plus a note with the bytes removed.
func limitToolOutput(_ text: String, limit: Int = toolOutputLimit) -> String {
    let total = text.utf8.count
    guard total > limit else { return text }
    let bytes = Array(text.utf8)
    var cut = limit
    while cut > 0, bytes[cut] & 0xC0 == 0x80 { cut -= 1 }   // never end inside a multi-byte character
    return String(decoding: bytes[..<cut], as: UTF8.self) + "\n…[truncated \(total - cut) bytes]"
}
