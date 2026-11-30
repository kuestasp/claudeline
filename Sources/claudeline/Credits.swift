import Foundation

// Remaining credit for the prompt's "credit" block. Many OpenAI-compatible gateways (new-api / one-api)
// answer the old OpenAI billing endpoints with the key's quota; providers that don't (OpenAI itself,
// Gemini) just get no block. Fetched in the background, at most once a minute per provider.

enum Credits {
    private static let lock = NSLock()
    private static var remaining: [String: Double] = [:]
    private static var fetchedAt: [String: Date] = [:]

    /// Remaining USD, or nil when unknown. new-api reports an unlimited key as a quota of 100,000,000.
    static func cached(_ p: Provider) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return remaining[p.rawValue]
    }

    static func refresh(_ p: Provider) {
        guard p != .claude, let base = p.baseURL else { return }
        lock.lock()
        if let t = fetchedAt[p.rawValue], Date().timeIntervalSince(t) < 60 { lock.unlock(); return }
        fetchedAt[p.rawValue] = Date()
        lock.unlock()
        // Read the key only when actually fetching: each Keychain read starts a `security` process.
        guard let key = apiKey(for: p) else { return }
        Task.detached {
            guard let left = await fetchRemaining(base: base, key: key) else { return }
            store(left, for: p.rawValue)
        }
    }

    private static func store(_ left: Double, for id: String) {
        lock.lock(); remaining[id] = left; lock.unlock()
    }

    static func fetchRemaining(base: URL, key: String) async -> Double? {
        func get(_ path: String) async -> [String: Any]? {
            guard let url = URL(string: base.absoluteString + path) else { return nil }
            var req = URLRequest(url: url)
            req.timeoutInterval = 10
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let sub = await get("/dashboard/billing/subscription"),
              let limit = (sub["hard_limit_usd"] as? NSNumber)?.doubleValue else { return nil }
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        // OpenAI's usage window is at most 100 days; gateways ignore the dates and report the key's total.
        let start = day.string(from: Date().addingTimeInterval(-99 * 86400))
        let end = day.string(from: Date().addingTimeInterval(86400))
        let used = await get("/dashboard/billing/usage?start_date=\(start)&end_date=\(end)")
        let cents = (used?["total_usage"] as? NSNumber)?.doubleValue ?? 0
        return limit - cents / 100
    }
}

/// "$12.34 left", "∞ left" for unlimited keys; red under a dollar.
func creditSegment(_ remaining: Double, icon: String) -> Segment {
    if remaining >= 1_000_000 { return Segment(bg: 22, fg: 255, text: icon + "∞ left") }
    return Segment(bg: remaining < 1 ? 160 : 22, fg: 255, text: icon + String(format: "$%.2f left", max(remaining, 0)))
}

/// Claude plan usage from the status cache: "5h 42% · 7d 13%"; orange from 70 %, red from 90 %.
func claudeLimitSegment(icon: String) -> Segment? {
    refreshInBackgroundIfStale(maxAge: 120)
    guard let limits = loadStatus()?.limits else { return nil }
    var parts: [String] = []
    let five = limits.five_hour?.utilization
    if let five { parts.append("5h \(Int(five.rounded()))%") }
    if let week = limits.seven_day?.utilization { parts.append("7d \(Int(week.rounded()))%") }
    guard !parts.isEmpty else { return nil }
    let bg = (five ?? 0) >= 90 ? 160 : (five ?? 0) >= 70 ? 172 : 22
    return Segment(bg: bg, fg: 255, text: icon + parts.joined(separator: " · "))
}
