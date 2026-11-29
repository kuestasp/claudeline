import Foundation

// Projects saved in claudeline, plus instruction files (AGENTS.md, CLAUDE.md) for the current folder.

let agentsFileName = "AGENTS.md"

private func readInstructionFile(_ name: String) -> String? {
    let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(name)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    // Cap so a huge file can't swamp the context.
    return trimmed.count > 40_000 ? String(trimmed.prefix(40_000)) + "\n…[truncated]" : trimmed
}

/// AGENTS.md in the current folder, if any.
func projectInstructions() -> String? { readInstructionFile(agentsFileName) }

/// Instruction files as plain context, passed as written with no extra framing.
/// Claude Code already loads CLAUDE.md itself, so it's only added for the other providers.
func projectContextPrompt(includeClaudeMd: Bool) -> String? {
    var names = [agentsFileName]
    if includeClaudeMd { names.append("CLAUDE.md") }
    let parts = names.compactMap { name in readInstructionFile(name).map { "# \(name)\n\n\($0)" } }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
}

/// The user's own system prompt, sent to every provider: ~/.config/claudeline/SYSTEM.md.
let userSystemPromptURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/claudeline/SYSTEM.md")

func userSystemPrompt() -> String? {
    guard let text = try? String(contentsOf: userSystemPromptURL, encoding: .utf8) else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

/// Everything claudeline adds to the model's system prompt: the user's SYSTEM.md, then instruction files.
func extraSystemPrompt(includeClaudeMd: Bool) -> String? {
    let parts = [userSystemPrompt(), projectContextPrompt(includeClaudeMd: includeClaudeMd)].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
}

/// Prompt that makes the current model write AGENTS.md, like Claude Code's /init.
func initPrompt(exists: Bool) -> String {
    """
    \(exists ? "Update the existing AGENTS.md" : "Create AGENTS.md") in the current directory: instructions for \
    AI coding agents working in this repository.

    First explore the project: list the top-level files, read the README, package manifests and build \
    configs, and skim the main source directories. Then write AGENTS.md with:
    - a 2–3 sentence overview of what the project is
    - how to build, run, lint and test it — exact commands, including how to run a single test
    - the high-level architecture: main directories/modules and how they fit together
    - code conventions you can actually see in the code (language version, formatting, naming, error handling)
    - anything non-obvious an agent would get wrong

    Only include facts you verified in the files. No generic advice, no invented commands.
    Keep it concise: under ~150 lines.\(exists ? " Keep correct existing content and fix what's outdated." : "")
    """
}

struct SavedProject: Codable, Equatable {
    var name: String
    var path: String
}

/// Resolves `~`, relative paths and symlinks (/tmp → /private/tmp); nil if it isn't an existing directory.
func resolveDirectory(_ raw: String) -> String? {
    let expanded = (raw as NSString).expandingTildeInPath
    let absolute = expanded.hasPrefix("/") ? expanded
        : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded)
    guard let real = realpath(absolute, nil) else { return nil }
    defer { free(real) }
    let path = String(cString: real)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
    return path
}
