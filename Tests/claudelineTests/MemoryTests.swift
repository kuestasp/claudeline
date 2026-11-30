import Foundation
import Testing
@testable import claudeline

private func tempMemory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("claudeline-test-\(UUID().uuidString)").appendingPathComponent("memory.md")
}

// Built from pieces so the repo's own secret scan (sk- followed by 20+ hex chars) never matches a fixture.
private let fakeKey = "sk-" + "abcdef0123456789" + "abcdef01"

@Test func secretsAreRedactedBeforeTheyReachMemory() throws {
    let file = tempMemory()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let redacted = Memory.append("my key is \(fakeKey) and header Bearer eyJhbGciOi.xyz\nsecond line", to: file)
    #expect(redacted == true)
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text == "- my key is [redacted] and header Bearer [redacted] second line\n")
    #expect(Memory.append("tabs not spaces", to: file) == false)
    #expect(Memory.append("  \n ", to: file) == nil)
}

@Test func memoryStaysUnder4KBByDroppingOldestFactsWhole() throws {
    let file = tempMemory()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    for i in 0..<80 { Memory.append("fact \(i) " + String(repeating: "x", count: 90), to: file) }
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text.utf8.count <= Memory.maxBytes)
    let lines = text.split(separator: "\n")
    #expect(lines.allSatisfy { $0.hasPrefix("- fact ") && $0.hasSuffix("x") })   // nothing cut mid-line
    #expect(lines.last?.hasPrefix("- fact 79 ") == true)
    #expect(!text.contains("- fact 0 "))
}

@Test func onlyLastFiveSessionSummariesAreKept() throws {
    let file = tempMemory()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    Memory.append("likes tabs", to: file)
    for d in 1...7 { Memory.appendSessionSummary(date: "2026-03-0\(d)", text: "did thing \(d) \(fakeKey)", to: file) }
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text.components(separatedBy: "## Session ").count - 1 == 5)
    #expect(!text.contains("2026-03-02") && text.contains("2026-03-03") && text.contains("2026-03-07"))
    #expect(!text.contains("sk-abcdef"))
    #expect(text.hasPrefix("- likes tabs"))
}

@Test func rememberMessagesAreRecognised() {
    #expect(Memory.fact(inMessage: "Remember that I use zsh") == "I use zsh")
    #expect(Memory.fact(inMessage: "remember: tests live in Tests/") == "tests live in Tests/")
    #expect(Memory.fact(inMessage: "REMEMBER the build is slow") == "the build is slow")
    #expect(Memory.fact(inMessage: "remember") == nil)
    #expect(Memory.fact(inMessage: "do you remember me?") == nil)
}
