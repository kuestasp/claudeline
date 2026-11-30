import Foundation

// The system prompt every model gets: base rules, a line for the provider's register, then memory,
// project instructions and the user's own SYSTEM.md. (Prompt.swift is the zsh prompt, not this.)

private let askWhenUnclear = """
If the user's input is ambiguous, gibberish, or unclear, ask ONE clarifying question. \
Do not use bash or other tools to guess what they meant.
"""

/// Model ids are matched on their lowercase segments ("o3-mini" has "o3", "gpt-4o" has no "o4").
private let reasoningSegments: Set<String> = ["o1", "o3", "o4", "r1", "reasoner", "thinking", "qwq", "glm"]

func isReasoningModel(_ model: String) -> Bool {
    let lower = model.lowercased()
    if lower.contains("kimi-k2-thinking") { return true }
    return lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { reasoningSegments.contains(String($0)) }
}

/// Lines that fit the provider and model; several can apply.
private func registerLines(provider: Provider, model: String) -> [String] {
    var lines: [String] = []
    if provider == .openai { lines.append("When a choice is obvious, pick the obvious option and say which.") }
    if isReasoningModel(model) {
        lines.append("Your reasoning streams to the user first, dimmed; keep it brief and put the answer after it.")
    }
    if provider == .claude { lines.append("Be a terse pair programmer.") }
    return lines
}

/// Memory, project instructions and SYSTEM.md, in that order. Defaults read the real files.
private func contextSections(memory: String?, project: String?, user: String?) -> [String] {
    var parts: [String] = []
    if let memory { parts.append("# Memory (keep across sessions)\n\n" + memory) }
    if let project { parts.append("# Project instructions (AGENTS.md / CLAUDE.md)\n\n" + project) }
    if let user { parts.append(user) }
    return parts
}

func systemPrompt(provider: Provider, model: String, cwd: String = FileManager.default.currentDirectoryPath,
                  memory: String? = Memory.read(), project: String? = projectContextPrompt(includeClaudeMd: true),
                  user: String? = userSystemPrompt()) -> String {
    let base = """
    You are a coding agent in the user's terminal on macOS. Working directory: \(cwd)
    Do what the user asks, directly. Use the tools to inspect and change files and run commands; \
    don't guess file contents. Prefer edit_file for small changes. Keep answers short and concrete.
    \(askWhenUnclear) If a tool call is denied by the user, halt the turn immediately and ask for guidance.
    """
    var parts = [base]
    let register = registerLines(provider: provider, model: model)
    if !register.isEmpty { parts.append(register.joined(separator: "\n")) }
    return (parts + contextSections(memory: memory, project: project, user: user)).joined(separator: "\n\n")
}

/// What `claude --append-system-prompt` gets. Claude Code brings its own base prompt and tools and loads
/// CLAUDE.md itself, so this is only the ambiguity rule, the register, memory, AGENTS.md and SYSTEM.md.
func claudeSystemPrompt(memory: String? = Memory.read(), project: String? = projectContextPrompt(includeClaudeMd: false),
                        user: String? = userSystemPrompt()) -> String {
    ([askWhenUnclear, "Be a terse pair programmer."] + contextSections(memory: memory, project: project, user: user))
        .joined(separator: "\n\n")
}
