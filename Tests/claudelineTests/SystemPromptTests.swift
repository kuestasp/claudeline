import Foundation
import Testing
@testable import claudeline

@Test func systemPromptSectionsComeInOrder() {
    let text = systemPrompt(provider: .openai, model: "o3-mini", cwd: "/work", memory: "- uses zsh",
                            project: "# AGENTS.md\n\nrules", user: "my own rules")
    let marks = ["You are a coding agent in the user's terminal on macOS. Working directory: /work",
                 "If the user's input is ambiguous, gibberish, or unclear, ask ONE clarifying question.",
                 "halt the turn immediately and ask for guidance.",
                 "When a choice is obvious, pick the obvious option and say which.",
                 "Your reasoning streams to the user first, dimmed",
                 "# Memory (keep across sessions)\n\n- uses zsh",
                 "# Project instructions (AGENTS.md / CLAUDE.md)\n\n# AGENTS.md\n\nrules",
                 "my own rules"]
    let positions = marks.map { text.range(of: $0)?.lowerBound }
    #expect(positions.allSatisfy { $0 != nil })
    #expect(positions.compactMap { $0 } == positions.compactMap { $0 }.sorted())
}

@Test func registerLinesFollowProviderAndModel() {
    let plain = systemPrompt(provider: .gemini, model: "gemini-2.5-flash", cwd: "/w", memory: nil, project: nil, user: nil)
    #expect(!plain.contains("obvious option") && !plain.contains("reasoning streams"))
    #expect(!plain.contains("# Memory") && !plain.contains("# Project instructions"))
    // "gpt-4o" must not read as the "o4" reasoning family.
    #expect(!isReasoningModel("gpt-4o") && isReasoningModel("o4-mini") && isReasoningModel("deepseek-r1")
            && isReasoningModel("GLM-5.3-Flash") && isReasoningModel("moonshot/kimi-k2-thinking"))
    let both = systemPrompt(provider: .openai, model: "o3", cwd: "/w", memory: nil, project: nil, user: nil)
    #expect(both.contains("obvious option and say which.\nYour reasoning streams"))
}

@Test func claudeVariantCarriesOnlyTheExtras() {
    let text = claudeSystemPrompt(memory: "- m", project: "# AGENTS.md\n\nx", user: "u")
    #expect(!text.contains("You are a coding agent"))
    #expect(text.hasPrefix("If the user's input is ambiguous"))
    #expect(text.contains("\n\nBe a terse pair programmer.\n\n# Memory (keep across sessions)\n\n- m\n\n# Project instructions"))
    #expect(text.hasSuffix("\n\nu"))
}
