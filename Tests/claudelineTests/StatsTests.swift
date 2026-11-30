import Foundation
import Testing
@testable import claudeline

private func tempFile(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("claudeline-test-\(UUID().uuidString)").appendingPathComponent(name)
}

@Test func formatTokensRoundsToShortForm() {
    #expect(formatTokens(842) == "842")
    #expect(formatTokens(12_400) == "12.4k")
    #expect(formatTokens(12_000) == "12k")
    #expect(formatTokens(1_200_000) == "1.2M")
    #expect(formatTokens(1_000_000) == "1M")
    #expect(formatTokens(999_999) == "1M")   // not "1000k"
}

@Test func priceLookupOrder() {
    let table = ["openai:gpt-4o": Price(input: 2.5, output: 10),
                 "custom:glm-5": Price(input: 1, output: 2)]
    // Exact "provider:model" first.
    #expect(Pricing.lookup(provider: "openai", model: "gpt-4o", in: table)?.input == 2.5)
    // Another provider serving the same model id.
    #expect(Pricing.lookup(provider: "openrouter", model: "gpt-4o", in: table)?.input == 2.5)
    // Vendor prefix stripped.
    #expect(Pricing.lookup(provider: "openrouter", model: "openai/gpt-4o", in: table)?.input == 2.5)
    #expect(Pricing.lookup(provider: "openai", model: "gpt-9", in: table) == nil)
    // The seed covers the models it lists.
    #expect(Pricing.lookup(provider: "openai", model: "gpt-4o-mini", in: Pricing.seed)?.output == 0.60)
}

@Test func costSplitsCachedTokensFromFreshOnes() {
    let price = Price(input: 2.50, output: 10.00, cacheRead: 1.25, cacheWrite: nil)
    // 1000 in of which 400 cached, 100 out: 600*2.5 + 400*1.25 + 100*10 = 3000 per 1M.
    let cost = Pricing.cost(TurnUsage(input: 1000, output: 100, cacheRead: 400, cacheWrite: 0), price)
    #expect(abs(cost - 0.003) < 1e-12)
    // No cacheWrite price: written tokens cost the plain input price.
    let write = Pricing.cost(TurnUsage(input: 0, output: 0, cacheRead: 0, cacheWrite: 1_000_000), price)
    #expect(abs(write - 2.50) < 1e-9)
}

@Test func userPricingOverridesSeed() throws {
    let file = tempFile("pricing.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try #"{"openai:gpt-4o": {"in": 9, "out": 18}, "x:y": {"in": 1}}"#.write(to: file, atomically: true, encoding: .utf8)
    let table = Pricing.table(from: file)
    #expect(table["openai:gpt-4o"] == Price(input: 9, output: 18, cacheRead: nil, cacheWrite: nil))
    #expect(table["x:y"] == nil)   // "out" is required
    #expect(table["openai:o3"] != nil)
}

@Test func statsAccumulatePerLocalDayAndCountUnpriced() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    func day(_ d: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 3, day: d, hour: 12))! }
    let file = tempFile("stats.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    Stats.record(TurnUsage(input: 100, output: 10, cacheRead: 40, cacheWrite: 0), costUSD: 0.5, at: day(10), to: file, calendar: cal)
    Stats.record(TurnUsage(input: 50, output: 5, cacheRead: 0, cacheWrite: 0), costUSD: nil, at: day(10), to: file, calendar: cal)
    Stats.record(TurnUsage(input: 7, output: 7, cacheRead: 0, cacheWrite: 0), costUSD: 0.25, at: day(1), to: file, calendar: cal)

    let days = Stats.load(from: file)
    #expect(days["2026-03-10"]?.input == 150)
    #expect(days["2026-03-10"]?.unpriced == 1)
    let t = Stats.totals(days, now: day(10), calendar: cal)
    #expect(t.today.costUSD == 0.5)
    #expect(t.week.input == 150)        // day 1 is outside the 7 days ending on the 10th
    #expect(t.all.input == 157)
    #expect(Stats.line("today", t.today) == "  today      150 in · 15 out · 40 cached · $0.5000 (+1 unpriced)")
    #expect(Stats.line("all time", t.all).hasPrefix("  all time   157 in"))
    // 0600: it holds usage figures.
    let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]) as? Int
    #expect(mode == 0o600)
}

@Test func usageBlocksParseForBothApis() {
    let chat = ChatAgent.parseUsage(["prompt_tokens": 120, "completion_tokens": 30, "prompt_tokens_details": ["cached_tokens": 100]])
    #expect(chat == TurnUsage(input: 120, output: 30, cacheRead: 100, cacheWrite: 0))
    let responses = ChatAgent.parseUsage(["input_tokens": 50, "output_tokens": 5, "input_tokens_details": ["cached_tokens": 20]])
    #expect(responses == TurnUsage(input: 50, output: 5, cacheRead: 20, cacheWrite: 0))
}
