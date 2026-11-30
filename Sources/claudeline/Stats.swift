import Foundation

// Token counts, prices and the per-day totals behind the prompt's cost segment and /stats.

/// Tokens one turn used, summed over every API call it made.
struct TurnUsage: Equatable {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0

    var isEmpty: Bool { input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 }

    mutating func add(_ o: TurnUsage) {
        input += o.input; output += o.output; cacheRead += o.cacheRead; cacheWrite += o.cacheWrite
    }
}

/// 842 → "842", 12_400 → "12.4k", 1_200_000 → "1.2M" (a ".0" is dropped).
func formatTokens(_ n: Int) -> String {
    func trimmed(_ v: Double, _ unit: String) -> String {
        let s = String(format: "%.1f", v)
        return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + unit
    }
    if n < 1000 { return "\(n)" }
    // 999_950 and up would print "1000.0k"; that is already a million.
    if n < 999_950 { return trimmed(Double(n) / 1e3, "k") }
    return trimmed(Double(n) / 1e6, "M")
}

// MARK: - Pricing

/// USD per 1M tokens. A missing (or 0) cache price falls back to the plain input price.
struct Price: Equatable {
    var input: Double
    var output: Double
    var cacheRead: Double?
    var cacheWrite: Double?
}

enum Pricing {
    /// A convenience snapshot of list prices; pricing.json overrides it entry by entry.
    static let seed: [String: Price] = [
        "openai:gpt-4o": Price(input: 2.50, output: 10.00, cacheRead: 1.25),
        "openai:gpt-4o-mini": Price(input: 0.15, output: 0.60, cacheRead: 0.075),
        "openai:gpt-4.1": Price(input: 2.00, output: 8.00, cacheRead: 0.50),
        "openai:gpt-4.1-mini": Price(input: 0.40, output: 1.60, cacheRead: 0.10),
        "openai:o3": Price(input: 2.00, output: 8.00, cacheRead: 0.50),
        "openai:o4-mini": Price(input: 1.10, output: 4.40, cacheRead: 0.275),
        "gemini:gemini-2.5-pro": Price(input: 1.25, output: 10.00, cacheRead: 0.31),
        "gemini:gemini-2.5-flash": Price(input: 0.30, output: 2.50, cacheRead: 0.075),
        "anthropic:claude-sonnet-4": Price(input: 3.00, output: 15.00, cacheRead: 0.30),
        "anthropic:claude-opus-4": Price(input: 15.00, output: 75.00, cacheRead: 1.50),
        "anthropic:claude-3-5-haiku": Price(input: 0.80, output: 4.00, cacheRead: 0.08),
    ]

    static var url: URL { claudelineConfigDir.appendingPathComponent("pricing.json") }

    /// The seed with the user's pricing.json entries on top. An unreadable file or entry leaves the seed.
    static func table(from url: URL = Pricing.url) -> [String: Price] {
        var table = seed
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return table }
        for (key, value) in obj {
            guard let e = value as? [String: Any], let input = e["in"] as? Double, let output = e["out"] as? Double else { continue }
            table[key] = Price(input: input, output: output, cacheRead: e["cacheRead"] as? Double, cacheWrite: e["cacheWrite"] as? Double)
        }
        return table
    }

    /// "provider:model" exactly, then any entry for that model id, then the id without its vendor prefix
    /// ("openai/gpt-4o" → "gpt-4o"). nil when nothing matches: the turn is unpriced.
    static func lookup(provider: String, model: String, in table: [String: Price]) -> Price? {
        if let exact = table["\(provider):\(model)"] { return exact }
        func byModelPart(_ id: String) -> Price? {
            table.keys.sorted().first { key in
                key.firstIndex(of: ":").map { key[key.index(after: $0)...] == id } ?? false
            }.flatMap { table[$0] }
        }
        if let p = byModelPart(model) { return p }
        if let slash = model.lastIndex(of: "/") { return byModelPart(String(model[model.index(after: slash)...])) }
        return nil
    }

    static func cost(_ u: TurnUsage, _ p: Price) -> Double {
        let fresh = Double(max(0, u.input - u.cacheRead))
        let read = p.cacheRead.flatMap { $0 > 0 ? $0 : nil } ?? p.input
        let write = p.cacheWrite.flatMap { $0 > 0 ? $0 : nil } ?? p.input
        return (fresh * p.input + Double(u.cacheRead) * read + Double(u.cacheWrite) * write + Double(u.output) * p.output) / 1e6
    }
}

// MARK: - Daily totals

struct DayStats: Codable, Equatable {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    var costUSD = 0.0
    /// Turns whose model had no price, so costUSD is a lower bound.
    var unpriced = 0

    enum CodingKeys: String, CodingKey { case input = "in", output = "out", cacheRead, cacheWrite, costUSD, unpriced }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = try c.decodeIfPresent(Int.self, forKey: .input) ?? 0
        output = try c.decodeIfPresent(Int.self, forKey: .output) ?? 0
        cacheRead = try c.decodeIfPresent(Int.self, forKey: .cacheRead) ?? 0
        cacheWrite = try c.decodeIfPresent(Int.self, forKey: .cacheWrite) ?? 0
        costUSD = try c.decodeIfPresent(Double.self, forKey: .costUSD) ?? 0
        unpriced = try c.decodeIfPresent(Int.self, forKey: .unpriced) ?? 0
    }

    mutating func add(_ o: DayStats) {
        input += o.input; output += o.output; cacheRead += o.cacheRead; cacheWrite += o.cacheWrite
        costUSD += o.costUSD; unpriced += o.unpriced
    }
}

enum Stats {
    private struct File: Codable { var days: [String: DayStats] }

    static var url: URL { claudelineConfigDir.appendingPathComponent("stats.json") }

    /// Local calendar date, "YYYY-MM-DD".
    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
    }

    static func load(from url: URL = Stats.url) -> [String: DayStats] {
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) else { return [:] }
        return file.days
    }

    /// Adds one turn to its day. `costUSD` nil means the turn had no price.
    static func record(_ usage: TurnUsage, costUSD: Double?, at date: Date = Date(), to url: URL = Stats.url,
                       calendar: Calendar = .current) {
        var days = load(from: url)
        var day = days[dayKey(date, calendar: calendar)] ?? DayStats()
        day.input += usage.input; day.output += usage.output
        day.cacheRead += usage.cacheRead; day.cacheWrite += usage.cacheWrite
        if let costUSD { day.costUSD += costUSD } else { day.unpriced += 1 }
        days[dayKey(date, calendar: calendar)] = day

        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(File(days: days)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    /// Today, the last 7 days (today included) and everything.
    static func totals(_ days: [String: DayStats], now: Date = Date(), calendar: Calendar = .current)
        -> (today: DayStats, week: DayStats, all: DayStats) {
        var week = DayStats(), all = DayStats()
        let recent = Set((0..<7).compactMap { calendar.date(byAdding: .day, value: -$0, to: now) }.map { dayKey($0, calendar: calendar) })
        for (key, d) in days {
            all.add(d)
            if recent.contains(key) { week.add(d) }
        }
        return (days[dayKey(now, calendar: calendar)] ?? DayStats(), week, all)
    }

    static func line(_ label: String, _ d: DayStats) -> String {
        "  " + padRight(label, 11) + "\(formatTokens(d.input)) in · \(formatTokens(d.output)) out · \(formatTokens(d.cacheRead)) cached · "
            + String(format: "$%.4f", d.costUSD) + (d.unpriced > 0 ? " (+\(d.unpriced) unpriced)" : "")
    }

    static func lines(_ days: [String: DayStats], now: Date = Date(), calendar: Calendar = .current) -> [String] {
        let t = totals(days, now: now, calendar: calendar)
        return [line("today", t.today), line("7 days", t.week), line("all time", t.all)]
    }
}
