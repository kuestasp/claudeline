import Foundation

// Agent loop for OpenAI-compatible providers (OpenAI, Gemini, OpenRouter): stream a reply,
// run any tool calls it makes, feed results back, repeat until the model stops calling tools.

final class ChatAgent {
    let provider: Provider
    var model: String
    let tools: ToolRunner
    private var messages: [[String: Any]] = []
    private let maxSteps = 40

    init(provider: Provider, model: String, tools: ToolRunner) {
        self.provider = provider
        self.model = model
        self.tools = tools
        reset()
    }

    func reset() {
        let cwd = FileManager.default.currentDirectoryPath
        var system = """
        You are a coding agent in the user's terminal on macOS. Working directory: \(cwd)
        Do what the user asks, directly. Use the tools to inspect and change files and run commands; \
        don't guess file contents. Prefer edit_file for small changes. Keep answers short and concrete.
        """
        if let extra = extraSystemPrompt(includeClaudeMd: true) { system += "\n\n" + extra }
        messages = [["role": "system", "content": system]]
    }

    func send(_ prompt: String) async {
        guard let key = apiKey(for: provider) else {
            print(c("  ✗ \(provider.title) not connected — /login \(provider.rawValue)", "31"))
            return
        }
        let startCount = messages.count
        messages.append(["role": "user", "content": prompt])

        for step in 0..<maxSteps {
            if Task.isCancelled { print(c("\n  ⏹ interrupted", "33")); return }
            let reply: Reply
            do { reply = try await stream(key: key) } catch {
                let message = error is ProviderError ? friendlyError(error) : "\(provider.title): \(friendlyError(error))"
                print(Task.isCancelled ? c("\n  ⏹ interrupted", "33") : c("\n  ✗ \(message)", "31"))
                // Nothing came back for this prompt: drop it so /retry or a resend doesn't duplicate it.
                if step == 0 { messages.removeSubrange(startCount...) }
                return
            }

            if reply.text.isEmpty && reply.calls.isEmpty {
                // Reasoning-only or cut-off stream. An assistant message with null content would make later requests fail.
                print(c("  ⚠ \(provider.title) returned no answer (it may have run out of tokens while thinking) — try again or /model", "33"))
                if step == 0 { messages.removeSubrange(startCount...) }
                return
            }
            var assistant: [String: Any] = ["role": "assistant", "content": reply.text.isEmpty ? NSNull() : reply.text]
            if !reply.calls.isEmpty {
                assistant["tool_calls"] = reply.calls.map {
                    ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]]
                }
            }
            messages.append(assistant)
            if reply.calls.isEmpty { return }

            for call in reply.calls {
                // After ctrl-c every call still needs a tool message, but none may run.
                if Task.isCancelled {
                    messages.append(["role": "tool", "tool_call_id": call.id, "content": "interrupted by user"])
                    continue
                }
                print(c("  ⏺ \(call.name) ", "38;5;173") + c(preview(call.arguments), "90"))
                let result = tools.run(call.name, call.arguments)
                print(c("    ⎿ " + (result.split(separator: "\n").first.map(String.init) ?? "").prefix(120), "90"))
                messages.append(["role": "tool", "tool_call_id": call.id, "content": result])
            }
        }
        print(c("  ✗ stopped after \(maxSteps) tool steps", "33"))
    }

    // MARK: - Streaming

    struct ToolCall { var id: String; var name: String; var arguments: String }
    struct Reply { var text = ""; var calls: [ToolCall] = [] }

    private func stream(key: String) async throws -> Reply {
        var req = URLRequest(url: provider.baseURL!.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if provider == .openrouter {
            req.setValue("https://github.com/claudeline", forHTTPHeaderField: "HTTP-Referer")
            req.setValue("claudeline", forHTTPHeaderField: "X-Title")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "messages": messages, "tools": toolSchemas, "stream": true,
        ] as [String: Any])

        // Some models answer only after a long silent think; say so instead of looking frozen.
        print(c("  ⋯ waiting for \(provider.title) · ctrl-c stops", "90"), terminator: "")
        fflush(stdout)
        var waiting = true
        func clearWaiting() { if waiting { print("\r\u{1B}[2K", terminator: ""); waiting = false } }
        defer { clearWaiting() }
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 {
            var body = ""
            for try await line in bytes.lines { body += line; if body.count > 600 { break } }
            throw ProviderError(description: "\(provider.title) returned HTTP \(code): \(apiErrorMessage(body))")
        }

        var reply = Reply()
        var calls: [Int: ToolCall] = [:]
        var midLine = false
        var thinking = false   // currently printing dimmed reasoning
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            if let err = obj["error"] as? [String: Any] {
                throw ProviderError(description: err["message"] as? String ?? "stream error")
            }
            guard let choice = (obj["choices"] as? [[String: Any]])?.first,
                  let delta = choice["delta"] as? [String: Any] else { continue }

            // Reasoning models (GLM, Kimi, DeepSeek) stream their thinking first, sometimes for a minute;
            // show it dimmed so a long think doesn't look like a hang. It isn't sent back as context.
            if let think = (delta["reasoning_content"] ?? delta["reasoning"]) as? String, !think.isEmpty {
                clearWaiting()
                if !thinking { print(c("  ✻ thinking ", "2;3"), terminator: ""); thinking = true }
                print("\u{1B}[2;3m\(think.replacingOccurrences(of: "\n", with: " "))\u{1B}[0m", terminator: "")
                fflush(stdout)
                midLine = true
            }
            if let text = delta["content"] as? String, !text.isEmpty {
                clearWaiting()
                if thinking { print("\n"); thinking = false }
                print(text, terminator: "")
                fflush(stdout)
                reply.text += text
                midLine = !text.hasSuffix("\n")
            }
            for tc in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let i = tc["index"] as? Int ?? calls.count
                var call = calls[i] ?? ToolCall(id: "", name: "", arguments: "")
                if let id = tc["id"] as? String, !id.isEmpty { call.id = id }
                if let fn = tc["function"] as? [String: Any] {
                    if let n = fn["name"] as? String { call.name += n }
                    if let a = fn["arguments"] as? String { call.arguments += a }
                }
                calls[i] = call
            }
        }
        if midLine { print() }
        // Some providers (Gemini) omit tool call ids; the API still needs one to pair results.
        reply.calls = calls.keys.sorted().map { i in
            var call = calls[i]!
            if call.id.isEmpty { call.id = "call_\(i)_\(UUID().uuidString.prefix(8))" }
            if call.arguments.isEmpty { call.arguments = "{}" }
            return call
        }
        return reply
    }

    private func preview(_ json: String) -> String {
        guard let d = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return "" }
        for key in ["command", "path"] { if let v = d[key] as? String { return String(v.prefix(100)) } }
        return ""
    }
}
