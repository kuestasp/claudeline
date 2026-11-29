import Foundation

// Token usage read from Claude Code transcripts (~/.claude/projects/<encoded-path>/*.jsonl).

struct Tokens {
    var input = 0, output = 0, cacheWrite = 0, cacheRead = 0, messages = 0
    var total: Int { input + output + cacheWrite + cacheRead }
    mutating func add(_ o: Tokens) {
        input += o.input; output += o.output; cacheWrite += o.cacheWrite
        cacheRead += o.cacheRead; messages += o.messages
    }
}

let claudeProjectsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")

/// Claude Code names a project's transcript folder after its path with every non-alphanumeric
/// character replaced by "-".
func transcriptDir(forProject path: String) -> URL {
    claudeProjectsDir.appendingPathComponent(
        path.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression))
}

private let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

func parseISO(_ s: String?) -> Date? {
    guard let s else { return nil }
    return isoFrac.date(from: s) ?? ISO8601DateFormatter().date(from: s)
}

/// Per-model totals for messages at or after `since`, from transcripts under `root`.
/// Streaming writes the same message id several times; the last record per id wins.
func scanUsage(root: URL = claudeProjectsDir, since: Date) -> [String: Tokens] {
    guard let walker = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [:] }

    let marker = Data("\"usage\"".utf8)
    var byMessage: [String: (model: String, tokens: Tokens)] = [:]

    for case let url as URL in walker where url.pathExtension == "jsonl" {
        // A file not written since `since` cannot hold newer messages.
        if let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           m < since { continue }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }

        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.firstRange(of: marker) != nil,
                  let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let msg = obj["message"] as? [String: Any],
                  let usage = msg["usage"] as? [String: Any],
                  let model = msg["model"] as? String, model != "<synthetic>",
                  let ts = parseISO(obj["timestamp"] as? String), ts >= since
            else { continue }

            let id = (msg["id"] as? String) ?? (obj["uuid"] as? String) ?? UUID().uuidString
            byMessage[id] = (model, Tokens(
                input: usage["input_tokens"] as? Int ?? 0,
                output: usage["output_tokens"] as? Int ?? 0,
                cacheWrite: usage["cache_creation_input_tokens"] as? Int ?? 0,
                cacheRead: usage["cache_read_input_tokens"] as? Int ?? 0,
                messages: 1))
        }
    }

    var out: [String: Tokens] = [:]
    for (_, v) in byMessage { out[v.model, default: Tokens()].add(v.tokens) }
    return out
}

/// Newest transcript modification time in a directory, nil if it has none.
func lastActivity(in dir: URL) -> Date? {
    let files = (try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    return files.filter { $0.pathExtension == "jsonl" }
        .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        .max()
}

// MARK: - Cost log

/// Per-reply cost that Claude Code reports (`total_cost_usd`, API-price equivalent), kept so
/// claudeline can show spend per limit window. Local file; one JSON line per reply.
enum CostLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/claudeline/costs.jsonl")

    static func record(model: String, usd: Double) {
        let line = String(format: "{\"t\":%.0f,\"model\":\"%@\",\"usd\":%.6f}\n",
                          Date().timeIntervalSince1970, model.replacingOccurrences(of: "\"", with: ""), usd)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    static func total(since: Date) -> Double {
        guard let data = try? Data(contentsOf: url) else { return 0 }
        var sum = 0.0
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let t = obj["t"] as? Double, let usd = obj["usd"] as? Double,
                  t >= since.timeIntervalSince1970 else { continue }
            sum += usd
        }
        return sum
    }
}
