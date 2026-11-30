import Foundation

// Agent loop for OpenAI-compatible providers (OpenAI, Gemini, OpenRouter): stream a reply,
// run any tool calls it makes, feed results back, repeat until the model stops calling tools.

final class ChatAgent {
    let provider: Provider
    var model: String
    let tools: ToolRunner
    private var messages: [[String: Any]] = []
    private let maxSteps = 40
    private var useResponses: Bool
    private var chatConfirmed = false
    /// Tokens the last reply reported in its usage block: what the next request starts from.
    private(set) var contextTokens: Int?
    /// Tokens the last send() used, summed over its API calls.
    private(set) var turnUsage = TurnUsage()
    /// True once the last send() got an answer from the model.
    private(set) var turnReplied = false
    private var callUsage = TurnUsage()

    static let deniedResult = "denied by user"
    static let deniedForModel = "User denied this command. Do not try again. Stop and ask the user what they meant."
    static let skippedAfterDenial = "Not run: the user denied an earlier call."

    /// Replaces the network and the system prompt (tests): gets the request's messages and tool_choice.
    var transport: (([[String: Any]], String?) async throws -> Reply)?
    private let systemBuilder: ((Provider, String) -> String)?

    init(provider: Provider, model: String, tools: ToolRunner, systemBuilder: ((Provider, String) -> String)? = nil) {
        self.provider = provider
        self.model = model
        self.tools = tools
        self.systemBuilder = systemBuilder
        useResponses = provider.usesResponses
        reset()
    }

    private func system() -> String {
        systemBuilder?(provider, model) ?? systemPrompt(provider: provider, model: model)
    }

    func reset() {
        messages = [["role": "system", "content": system()]]
        contextTokens = nil
    }

    /// Picks up edits to memory, AGENTS.md / CLAUDE.md and SYSTEM.md (or a model change) without losing the conversation.
    func refreshSystem() {
        guard messages.first?["role"] as? String == "system" else { return }
        messages[0]["content"] = system()
    }

    func send(_ prompt: String) async {
        turnUsage = TurnUsage()
        turnReplied = false
        let key: String
        if transport != nil { key = "" } else if let k = apiKey(for: provider) { key = k } else {
            print(c("  ✗ \(provider.title) not connected — /login \(provider.rawValue)", "31"))
            return
        }
        refreshSystem()
        let startCount = messages.count
        messages.append(["role": "user", "content": prompt])

        for step in 0..<maxSteps {
            if Task.isCancelled { print(c("\n  ⏹ stopped", "33")); return }
            let reply: Reply
            do { reply = try await stream(key: key) } catch {
                let message = error is ProviderError ? friendlyError(error) : "\(provider.title): \(friendlyError(error))"
                print(Task.isCancelled ? c("\n  ⏹ stopped", "33") : c("\n  ✗ \(message)", "31"))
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
            turnReplied = true
            var assistant: [String: Any] = ["role": "assistant", "content": reply.text.isEmpty ? NSNull() : reply.text]
            if !reply.calls.isEmpty {
                assistant["tool_calls"] = reply.calls.map {
                    ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]]
                }
            }
            messages.append(assistant)
            if reply.calls.isEmpty { return }

            var denied = false
            for call in reply.calls {
                // After ctrl-c every call still needs a tool message, but none may run.
                if Task.isCancelled {
                    messages.append(["role": "tool", "tool_call_id": call.id, "content": "interrupted by user"])
                    continue
                }
                // A denial ends the reply's tool calls: the rest are answered without running.
                if denied {
                    messages.append(["role": "tool", "tool_call_id": call.id, "content": ChatAgent.skippedAfterDenial])
                    continue
                }
                print(c("  ⏺ \(call.name) ", "38;5;173") + c(preview(call.arguments), "90"))
                var result = tools.run(call.name, call.arguments)
                // ctrl-c at the approval prompt also reads as a denial; that is an interruption, not an answer.
                if result == ChatAgent.deniedResult {
                    if Task.isCancelled { result = "interrupted by user" } else { denied = true; result = ChatAgent.deniedForModel }
                }
                print(c("    ⎿ " + (result.split(separator: "\n").first.map(String.init) ?? "").prefix(120), "90"))
                messages.append(["role": "tool", "tool_call_id": call.id, "content": result])
            }
            if denied { await askAfterDenial(key: key); return }
        }
        print(c("  ✗ stopped after \(maxSteps) tool steps", "33"))
    }

    /// One more request with tools switched off, so the model has to answer in text instead of retrying.
    /// Any tool calls it still makes are ignored.
    private func askAfterDenial(key: String) async {
        print(c("  ✋ denied — asking the model to check with you", "33"))
        do {
            let reply = try await stream(key: key, toolChoice: "none")
            if !reply.text.isEmpty { messages.append(["role": "assistant", "content": reply.text]) }
        } catch {
            let message = error is ProviderError ? friendlyError(error) : "\(provider.title): \(friendlyError(error))"
            print(Task.isCancelled ? c("\n  ⏹ stopped", "33") : c("\n  ✗ \(message)", "31"))
        }
    }

    // MARK: - Streaming

    struct ToolCall { var id: String; var name: String; var arguments: String }
    struct Reply { var text = ""; var calls: [ToolCall] = [] }

    /// One model request; `toolChoice` "none" forces a text answer. Usage is added to the turn's total.
    private func stream(key: String, toolChoice: String? = nil) async throws -> Reply {
        if let transport { return try await transport(messages, toolChoice) }
        callUsage = TurnUsage()
        let reply = useResponses ? try await streamResponses(key: key, toolChoice: toolChoice)
                                 : try await streamChat(key: key, toolChoice: toolChoice)
        turnUsage.add(callUsage)
        return reply
    }

    static func chatBody(provider: Provider, model: String, messages: [[String: Any]], toolChoice: String?) -> [String: Any] {
        var body: [String: Any] = ["model": model, "messages": messages, "tools": toolSchemas, "stream": true]
        // Without this OpenAI and OpenRouter leave usage out of streamed replies; other servers may reject the field.
        if provider == .openai || provider == .openrouter { body["stream_options"] = ["include_usage": true] }
        if let toolChoice { body["tool_choice"] = toolChoice }
        return body
    }

    static func responsesBody(model: String, messages: [[String: Any]], toolChoice: String?) -> [String: Any] {
        let (instructions, input) = responsesInput(messages)
        var body: [String: Any] = ["model": model, "input": input, "tools": responsesToolSchemas(toolSchemas), "stream": true]
        if !instructions.isEmpty { body["instructions"] = instructions }
        if let toolChoice { body["tool_choice"] = toolChoice }
        return body
    }

    private func streamChat(key: String, toolChoice: String?) async throws -> Reply {
        let req = try providerRequest(provider, path: "chat/completions", key: key,
                                      body: ChatAgent.chatBody(provider: provider, model: model, messages: messages, toolChoice: toolChoice))

        var out = StreamOutput()
        out.wait(for: provider.title)
        defer { out.clearWaiting() }
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 {
            let body = try await errorBody(bytes)
            if wantsResponsesAPI(code: code, body: body) {
                out.clearWaiting()
                switchToResponses()
                return try await streamResponses(key: key, toolChoice: toolChoice)
            }
            throw ProviderError(description: "\(provider.title) returned HTTP \(code): \(apiErrorMessage(body))")
        }

        // This endpoint answers chat completions: remember it so a later session needn't probe.
        if provider.isCustom, !chatConfirmed {
            chatConfirmed = true
            CustomProviders.setAPIIfEmpty("chat", for: provider.rawValue)
        }
        var reply = Reply()
        var calls: [Int: ToolCall] = [:]
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            if let err = obj["error"] as? [String: Any] {
                throw ProviderError(description: "\(provider.title): \(err["message"] as? String ?? "stream error")")
            }
            // The usage chunk arrives last, with no choices.
            if let usage = obj["usage"] as? [String: Any] { recordUsage(usage) }
            guard let choice = (obj["choices"] as? [[String: Any]])?.first,
                  let delta = choice["delta"] as? [String: Any] else { continue }

            // Reasoning models (GLM, Kimi, DeepSeek) stream their thinking first, sometimes for a minute;
            // show it dimmed so a long think doesn't look like a hang. It isn't sent back as context.
            if let think = (delta["reasoning_content"] ?? delta["reasoning"]) as? String, !think.isEmpty {
                out.think(think)
            }
            if let text = delta["content"] as? String, !text.isEmpty {
                out.text(text)
                reply.text += text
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
        out.finish()
        reply.calls = completeCalls(calls.keys.sorted().map { calls[$0]! })
        return reply
    }

    /// Responses API (/responses): same conversation, sent as input items with the system prompt as instructions.
    private func streamResponses(key: String, toolChoice: String?) async throws -> Reply {
        let req = try providerRequest(provider, path: "responses", key: key,
                                      body: ChatAgent.responsesBody(model: model, messages: messages, toolChoice: toolChoice))

        var out = StreamOutput()
        out.wait(for: provider.title)
        defer { out.clearWaiting() }
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 {
            let body = try await errorBody(bytes)
            throw ProviderError(description: "\(provider.title) /responses returned HTTP \(code): \(apiErrorMessage(body))")
        }

        var reply = Reply()
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            switch type {
            case "response.output_text.delta":
                if let d = obj["delta"] as? String, !d.isEmpty { out.text(d); reply.text += d }
            case "response.reasoning_text.delta", "response.reasoning_summary_text.delta":
                if let d = obj["delta"] as? String, !d.isEmpty { out.think(d) }
            case "response.output_item.done":
                // Arguments stream in pieces too, but the finished item carries them whole.
                guard let item = obj["item"] as? [String: Any], item["type"] as? String == "function_call" else { break }
                reply.calls.append(ToolCall(id: item["call_id"] as? String ?? "", name: item["name"] as? String ?? "",
                                            arguments: item["arguments"] as? String ?? ""))
            case "response.completed", "response.incomplete":
                if let usage = (obj["response"] as? [String: Any])?["usage"] as? [String: Any] { recordUsage(usage) }
            case "response.failed":
                let err = (obj["response"] as? [String: Any])?["error"] as? [String: Any]
                throw ProviderError(description: "\(provider.title): \(err?["message"] as? String ?? "response failed")")
            case "error":
                let msg = obj["message"] as? String ?? (obj["error"] as? [String: Any])?["message"] as? String
                throw ProviderError(description: "\(provider.title): \(msg ?? "stream error")")
            default: break
            }
        }
        out.finish()
        reply.calls = completeCalls(reply.calls)
        return reply
    }

    private func switchToResponses() {
        useResponses = true
        if provider.isCustom { CustomProviders.setAPI("responses", for: provider.rawValue) }
        print(c("  ↻ \(provider.title) wants the Responses API — using /responses", "90"))
    }

    /// Chat completions name the fields prompt/completion, the Responses API input/output.
    private func recordUsage(_ u: [String: Any]) {
        callUsage = ChatAgent.parseUsage(u)
        if let total = u["total_tokens"] as? Int, total > 0 { contextTokens = total; return }
        let sum = ((u["prompt_tokens"] ?? u["input_tokens"]) as? Int ?? 0) + ((u["completion_tokens"] ?? u["output_tokens"]) as? Int ?? 0)
        if sum > 0 { contextTokens = sum }
    }

    /// The four token counts of a usage block. Cached tokens are part of the input count, not on top of it.
    static func parseUsage(_ u: [String: Any]) -> TurnUsage {
        let details = (u["prompt_tokens_details"] ?? u["input_tokens_details"]) as? [String: Any]
        return TurnUsage(input: (u["prompt_tokens"] ?? u["input_tokens"]) as? Int ?? 0,
                         output: (u["completion_tokens"] ?? u["output_tokens"]) as? Int ?? 0,
                         cacheRead: details?["cached_tokens"] as? Int ?? 0, cacheWrite: 0)
    }

    /// Some providers (Gemini) omit tool call ids; the API still needs one to pair results.
    private func completeCalls(_ calls: [ToolCall]) -> [ToolCall] {
        calls.enumerated().map { i, c in
            var call = c
            if call.id.isEmpty { call.id = "call_\(i)_\(UUID().uuidString.prefix(8))" }
            if call.arguments.isEmpty { call.arguments = "{}" }
            return call
        }
    }

    private func errorBody(_ bytes: URLSession.AsyncBytes) async throws -> String {
        var body = ""
        for try await line in bytes.lines { body += line; if body.count > 600 { break } }
        return body
    }

    private func preview(_ json: String) -> String {
        guard let d = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return "" }
        for key in ["command", "path"] { if let v = d[key] as? String { return String(v.prefix(100)) } }
        return ""
    }
}

/// Terminal side of a streamed reply: the waiting line, dimmed reasoning, then the answer.
private struct StreamOutput {
    private var waiting = false, thinking = false, midLine = false

    /// Some models answer only after a long silent think; say so instead of looking frozen.
    mutating func wait(for title: String) {
        print(c("  ⋯ waiting for \(title) · ctrl-c stops", "90"), terminator: "")
        fflush(stdout)
        waiting = true
    }

    mutating func clearWaiting() { if waiting { print("\r\u{1B}[2K", terminator: ""); waiting = false } }

    mutating func think(_ s: String) {
        clearWaiting()
        if !thinking { print(c("  ✻ thinking ", "2;3"), terminator: ""); thinking = true }
        print("\u{1B}[2;3m\(s.replacingOccurrences(of: "\n", with: " "))\u{1B}[0m", terminator: "")
        fflush(stdout)
        midLine = true
    }

    mutating func text(_ s: String) {
        clearWaiting()
        if thinking { print("\n"); thinking = false }
        print(s, terminator: "")
        fflush(stdout)
        midLine = !s.hasSuffix("\n")
    }

    mutating func finish() { if midLine { print() } }
}

/// A POST to a provider endpoint with its key and the headers it asks clients to send.
func providerRequest(_ p: Provider, path: String, key: String, body: [String: Any], timeout: TimeInterval = 300) throws -> URLRequest {
    guard let base = p.baseURL else { throw ProviderError(description: "\(p.title) has no API URL") }
    var req = URLRequest(url: base.appendingPathComponent(path))
    req.httpMethod = "POST"
    req.timeoutInterval = timeout
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if p == .openrouter {
        req.setValue("https://github.com/claudeline", forHTTPHeaderField: "HTTP-Referer")
        req.setValue("claudeline", forHTTPHeaderField: "X-Title")
    }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    return req
}

// MARK: - Responses API

/// A 400/403/404 whose body points at the Responses API: the endpoint won't serve /chat/completions.
func wantsResponsesAPI(code: Int, body: String) -> Bool {
    [400, 403, 404].contains(code) && body.lowercased().contains("responses")
}

/// Chat messages as Responses input items; system messages become the top-level instructions.
func responsesInput(_ messages: [[String: Any]]) -> (instructions: String, input: [[String: Any]]) {
    var instructions: [String] = []
    var input: [[String: Any]] = []
    for m in messages {
        let content = m["content"] as? String ?? ""
        switch m["role"] as? String {
        case "system": instructions.append(content)
        case "tool": input.append(["type": "function_call_output", "call_id": m["tool_call_id"] as? String ?? "", "output": content])
        case "assistant":
            if !content.isEmpty { input.append(["role": "assistant", "content": content]) }
            for tc in m["tool_calls"] as? [[String: Any]] ?? [] {
                let fn = tc["function"] as? [String: Any] ?? [:]
                input.append(["type": "function_call", "call_id": tc["id"] as? String ?? "",
                              "name": fn["name"] as? String ?? "", "arguments": fn["arguments"] as? String ?? "{}"])
            }
        default: input.append(["role": "user", "content": content])
        }
    }
    return (instructions.joined(separator: "\n\n"), input)
}

/// The Responses API takes function tools flat, without the chat API's nested "function" object.
func responsesToolSchemas(_ chat: [[String: Any]]) -> [[String: Any]] {
    chat.compactMap { t in
        guard let fn = t["function"] as? [String: Any] else { return nil }
        var flat: [String: Any] = ["type": "function"]
        for (k, v) in fn { flat[k] = v }
        return flat
    }
}
