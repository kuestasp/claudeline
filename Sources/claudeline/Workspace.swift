import Foundation

// Projects saved in claudeline, plus instruction files (AGENTS.md, CLAUDE.md) for the current folder.

let agentsFileName = "AGENTS.md"

/// Where claudeline keeps config.json, providers.json and the rest. CLAUDELINE_CONFIG_DIR overrides it:
/// homeDirectoryForCurrentUser ignores $HOME, so without this a test run writes the user's real config.
let claudelineConfigDir: URL = {
    if let dir = ProcessInfo.processInfo.environment["CLAUDELINE_CONFIG_DIR"], !dir.isEmpty {
        return URL(fileURLWithPath: dir, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/claudeline")
}()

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
let userSystemPromptURL = claudelineConfigDir.appendingPathComponent("SYSTEM.md")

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

/// AGENTS.md written from the build files alone: the same folder always gives the same text, no model involved.
func agentsScaffold(at dir: String) -> String {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: dir)
    // Build output and dependency folders say nothing about the project's layout.
    let generated: Set<String> = ["node_modules", "build", "dist", "target", "vendor", "__pycache__", "venv", "out"]
    let dirs = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { name in
        var isDir: ObjCBool = false
        return !name.hasPrefix(".") && !generated.contains(name)
            && fm.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDir) && isDir.boolValue
    }.sorted()

    var build: [String] = []
    for sub in [""] + dirs {
        let here = sub.isEmpty ? root : root.appendingPathComponent(sub)
        let prefix = sub.isEmpty ? "" : "cd \(sub) && "
        for (manifest, commands) in manifestCommands(in: here) {
            build.append("- `\(sub.isEmpty ? "" : sub + "/")\(manifest)`")
            build += commands.map { "  - `\(prefix)\($0)`" }
        }
    }

    var text = "# AGENTS.md\n\n## Build and test\n\n"
    text += build.isEmpty ? "No build files found.\n" : build.joined(separator: "\n") + "\n"
    text += "\n## Layout\n\n"
    text += dirs.isEmpty ? "Everything is at the top level.\n" : dirs.map { "- `\($0)/`" }.joined(separator: "\n") + "\n"
    text += "\n## Notes\n\n"
    return text
}

/// Commands each recognised manifest in `dir` supports, in a fixed order. Only commands the file itself implies.
private func manifestCommands(in dir: URL) -> [(String, [String])] {
    let fm = FileManager.default
    func read(_ name: String) -> String? { try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) }
    func exists(_ name: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(name).path) }
    var found: [(String, [String])] = []

    if exists("Package.swift") {
        found.append(("Package.swift", ["swift build"] + (exists("Tests") ? ["swift test"] : [])))
    }
    if exists("go.mod") { found.append(("go.mod", ["go build ./...", "go vet ./...", "go test ./..."])) }
    if let json = read("package.json") {
        let pm = exists("pnpm-lock.yaml") ? "pnpm" : exists("yarn.lock") ? "yarn" : exists("bun.lockb") || exists("bun.lock") ? "bun" : "npm"
        let scripts = ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])?["scripts"] as? [String: Any] ?? [:]
        var cmds = ["\(pm) install"]
        for s in ["build", "test", "lint"] where scripts[s] != nil {
            // `bun test` is Bun's own runner, not the package's test script.
            cmds.append(s == "test" && pm != "bun" ? "\(pm) test" : "\(pm) run \(s)")
        }
        found.append(("package.json", cmds))
    }
    if exists("Cargo.toml") { found.append(("Cargo.toml", ["cargo build", "cargo test"])) }
    if let py = read("pyproject.toml") {
        found.append(("pyproject.toml", ["pip install -e ."] + (py.contains("pytest") ? ["pytest"] : [])))
    }
    if let make = read("Makefile") {
        let targets = Set(make.split(separator: "\n").compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix("\t"), !line.hasPrefix(".") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            // "x := y" is an assignment, not a target.
            return line[colon...].hasPrefix(":=") ? nil : name
        })
        let wanted = ["all", "build", "test", "check", "lint"].filter(targets.contains)
        if !wanted.isEmpty { found.append(("Makefile", wanted.map { "make \($0)" })) }
    }
    return found
}
