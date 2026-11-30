import Foundation

// Coding tools for the OpenAI-compatible providers. Claude Code brings its own tools.

let toolSchemas: [[String: Any]] = [
    tool("read_file", "Read a text file. Returns numbered lines.",
         ["path": str("File path, relative to the working directory or absolute"),
          "offset": int("First line to return, 1-based (default 1)"),
          "limit": int("Maximum lines to return (default 2000)")], required: ["path"]),
    tool("write_file", "Create or overwrite a file with the given content.",
         ["path": str("File path"), "content": str("Full file content")], required: ["path", "content"]),
    tool("edit_file", "Replace one exact, unique occurrence of old_text with new_text in a file.",
         ["path": str("File path"), "old_text": str("Exact text to replace; must occur exactly once"),
          "new_text": str("Replacement text")], required: ["path", "old_text", "new_text"]),
    tool("list_dir", "List a directory's entries (directories end with /).",
         ["path": str("Directory path (default .)")], required: []),
    tool("bash", "Run a shell command with zsh in the working directory. Returns stdout+stderr and exit code.",
         ["command": str("Command to run")], required: ["command"]),
    tool("remember", "Save a short fact about the user or project to keep across sessions.",
         ["fact": str("The fact, one short line")], required: ["fact"]),
    tool("spawn_subagent", "Hand a self-contained task to a subagent on a faster, cheaper model. It gets only the task (no conversation history, no tools) and returns its answer.",
         ["role": str("What the subagent is, e.g. reviewer or summarizer"), "task": str("The complete task, with everything it needs")],
         required: ["role", "task"]),
]

private func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
private func int(_ d: String) -> [String: Any] { ["type": "integer", "description": d] }
private func tool(_ name: String, _ desc: String, _ props: [String: Any], required: [String]) -> [String: Any] {
    ["type": "function",
     "function": ["name": name, "description": desc,
                  "parameters": ["type": "object", "properties": props, "required": required]]]
}

final class ToolRunner {
    var autoApprove: Bool
    private var alwaysAllowed: Set<String> = []
    /// Answers approval questions instead of asking on the terminal (tests).
    var approvalOverride: ((String, String) -> Bool)?
    /// Called after every bash command finishes (the REPL refreshes its git state with it).
    var afterShell: (() -> Void)?
    private let shellHook = NSLock()

    init(autoApprove: Bool) { self.autoApprove = autoApprove }

    /// True when the batch rules treat `name` as possibly asking: write_file, edit_file and bash, unless yolo is on.
    /// ("always allow" for a tool doesn't count; only yolo makes them concurrent.)
    func needsApproval(_ name: String) -> Bool {
        ["write_file", "edit_file", "bash"].contains(name) && !autoApprove
    }

    private func resolve(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded)
            : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(expanded)
    }

    /// Asks before anything that changes the machine. "a" allows that tool for the rest of the session.
    private func approve(_ tool: String, _ summary: String) -> Bool {
        if Task.isCancelled { return false }
        if autoApprove || alwaysAllowed.contains(tool) { return true }
        if let approvalOverride { return approvalOverride(tool, summary) }
        print(c("  ? allow \(tool): ", "33") + summary)
        print(c("    [y]es  [n]o  [a]lways for \(tool) > ", "33"), terminator: "")
        fflush(stdout)
        let answer = readLine()?.lowercased().trimmingCharacters(in: .whitespaces)
        if Task.isCancelled { return false }   // ctrl-c while the prompt was waiting
        switch answer {
        case "y", "yes": return true
        case "a", "always": alwaysAllowed.insert(tool); return true
        default: return false
        }
    }

    func run(_ name: String, _ argsJSON: String) -> String {
        guard let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8))) as? [String: Any] else {
            return "error: arguments were not valid JSON: \(argsJSON.prefix(200))"
        }
        switch name {
        case "read_file": return readFile(args)
        case "write_file": return writeFile(args)
        case "edit_file": return editFile(args)
        case "list_dir": return listDir(args)
        case "bash": return bash(args)
        case "remember":
            guard let fact = args["fact"] as? String else { return "error: fact is required" }
            return rememberFact(fact) ? "remembered" : "error: fact is empty"
        default: return "error: unknown tool \(name)"
        }
    }

    private func readFile(_ a: [String: Any]) -> String {
        guard let path = a["path"] as? String else { return "error: path is required" }
        guard let text = try? String(contentsOf: resolve(path), encoding: .utf8) else { return "error: cannot read \(path)" }
        let lines = text.components(separatedBy: "\n")
        let start = max(1, a["offset"] as? Int ?? 1)
        let limit = max(1, min(a["limit"] as? Int ?? 2000, 2000))
        guard start <= lines.count else { return "error: \(path) has only \(lines.count) lines" }
        let end = min(lines.count, start + limit - 1)
        var out = (start...end).map { "\($0)\t\(lines[$0 - 1])" }.joined(separator: "\n")
        if end < lines.count { out += "\n… \(lines.count - end) more lines (use offset \(end + 1))" }
        return out
    }

    private func writeFile(_ a: [String: Any]) -> String {
        guard let path = a["path"] as? String, let content = a["content"] as? String else {
            return "error: path and content are required"
        }
        let url = resolve(path)
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard approve("write_file", "\(exists ? "overwrite" : "create") \(path) (\(content.split(separator: "\n", omittingEmptySubsequences: false).count) lines)") else {
            return ChatAgent.deniedResult
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            return "wrote \(path)"
        } catch { return "error: \(error.localizedDescription)" }
    }

    private func editFile(_ a: [String: Any]) -> String {
        guard let path = a["path"] as? String, let old = a["old_text"] as? String, let new = a["new_text"] as? String,
              !old.isEmpty else { return "error: path, old_text (non-empty) and new_text are required" }
        let url = resolve(path)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "error: cannot read \(path)" }
        let count = text.components(separatedBy: old).count - 1
        guard count == 1 else { return "error: old_text occurs \(count) times in \(path); it must occur exactly once" }
        let removed = old.split(separator: "\n", omittingEmptySubsequences: false).count
        let added = new.split(separator: "\n", omittingEmptySubsequences: false).count
        guard approve("edit_file", "\(path)  " + c("-\(removed)", "31") + " " + c("+\(added)", "32")) else { return ChatAgent.deniedResult }
        do {
            try text.replacingOccurrences(of: old, with: new).write(to: url, atomically: true, encoding: .utf8)
            return "edited \(path)"
        } catch { return "error: \(error.localizedDescription)" }
    }

    private func listDir(_ a: [String: Any]) -> String {
        let path = a["path"] as? String ?? "."
        let url = resolve(path)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey]) else { return "error: cannot list \(path)" }
        return items.map { u in
            let dir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return u.lastPathComponent + (dir ? "/" : "")
        }.sorted().joined(separator: "\n")
    }

    private func bash(_ a: [String: Any]) -> String {
        guard let cmd = a["command"] as? String else { return "error: command is required" }
        guard approve("bash", c(cmd, "1")) else { return ChatAgent.deniedResult }
        // Calls may run in parallel; hooks (the REPL's git refresh) must not overlap.
        defer { shellHook.lock(); afterShell?(); shellHook.unlock() }

        // The command runs as leader of its own process group so a timeout or ctrl-c can kill everything it started.
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return "error: cannot create a pipe" }
        let (readFD, writeFD) = (fds[0], fds[1])
        let nullFD = open("/dev/null", O_RDONLY)
        defer { close(readFD); if nullFD >= 0 { close(nullFD) } }
        guard let pid = spawnForeground("/bin/zsh", ["-c", cmd], stdinFD: nullFD >= 0 ? nullFD : nil,
                                        stdoutFD: writeFD, closeInChild: [readFD], ownGroup: true) else {
            close(writeFD)
            return "error: cannot start /bin/zsh"
        }
        close(writeFD)
        _ = fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK)

        // Read with poll instead of to EOF: a background child (`server &`) keeps the pipe open after the
        // shell exits, and EOF would never come.
        let started = Date()
        let grace: TimeInterval = 0.3
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let capacity = chunk.count
        var eof = false, exited = false, timedOut = false, interrupted = false
        var status: Int32 = 0
        var stopAt: Date?   // once set, read for at most this much longer
        while true {
            if !timedOut, !interrupted, !exited {
                if Task.isCancelled { interrupted = true } else if Date().timeIntervalSince(started) > 120 { timedOut = true }
                if interrupted || timedOut { kill(-pid, SIGKILL); stopAt = Date().addingTimeInterval(1) }
            }
            if !eof {
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                _ = poll(&pfd, 1, 50)
                while true {
                    let n = read(readFD, &chunk, capacity)
                    if n > 0 { data.append(chunk, count: n) } else if n == 0 { eof = true; break } else if errno != EINTR { break }
                }
            } else {
                usleep(20_000)
            }
            if !exited {
                let r = waitpid(pid, &status, WNOHANG)
                if r == pid || (r < 0 && errno != EINTR) {
                    exited = true
                    if stopAt == nil { stopAt = Date().addingTimeInterval(grace) }
                }
            }
            if exited && eof { break }
            if let stopAt, Date() > stopAt { break }
        }
        if !exited { _ = waitpid(pid, &status, WNOHANG) }

        var out = String(decoding: data, as: UTF8.self)
        if out.count > 30_000 { out = String(out.prefix(15_000)) + "\n… [truncated] …\n" + String(out.suffix(15_000)) }
        let sig = status & 0x7f
        let code = sig == 0 ? (status >> 8) & 0xff : 128 + sig
        let note = timedOut ? ", killed after 120s" : interrupted ? ", interrupted" : sig != 0 ? ", killed by signal \(sig)" : ""
        return out + "\n[exit \(code)\(note)]"
    }
}
