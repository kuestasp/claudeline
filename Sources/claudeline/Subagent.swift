import Foundation

// Subagents: one self-contained task handed to a faster, cheaper model. It gets only the task (no history,
// no tools) and returns its answer. Used by the spawn_subagent tool and by /agent.

/// The cheap model for a provider. Custom endpoints have no known cheap model, so they keep the current one.
func subagentModel(_ provider: Provider, _ currentModel: String) -> String {
    switch provider.rawValue {
    case Provider.openai.rawValue: return "gpt-4o-mini"
    case Provider.gemini.rawValue: return "gemini-2.5-flash"
    case Provider.openrouter.rawValue: return "openai/gpt-4o-mini"
    case Provider.claude.rawValue: return "haiku"
    default: return currentModel
    }
}

func subagentSystemLine(_ role: String) -> String {
    "You are a \(role) subagent. Do the task and reply with the result only."
}

/// One finished subagent call: its answer and what it used, for the session totals and stats.
struct SubagentRun {
    var provider: Provider
    var model: String
    var text: String
    var usage = TurnUsage()
    /// Claude Code's own cost figure; other providers are priced from the table.
    var claudeCost: Double?
}

enum Subagent {
    /// Runs the task and never throws: a failure is the text "subagent error: …" so the model can read it.
    static func run(provider: Provider, currentModel: String, role: String, task: String, key: String,
                    fast: Bool, throttle: Bool, useResponses: Bool, session: URLSession = .shared) async -> SubagentRun {
        let model = subagentModel(provider, currentModel)
        var run = SubagentRun(provider: provider, model: model, text: "")
        if provider == .claude { return await runClaude(run, role: role, task: task, fast: fast) }
        do {
            run.text = try await runAPI(&run, role: role, task: task, key: key, fast: fast, throttle: throttle,
                                        responses: useResponses, session: session)
        } catch let e as ProviderError {
            run.text = "subagent error: \(e.description)"
        } catch {
            run.text = "subagent error: \(provider.title): \(friendlyError(error))"
        }
        return run
    }

    private static func runAPI(_ run: inout SubagentRun, role: String, task: String, key: String, fast: Bool,
                               throttle: Bool, responses: Bool, session: URLSession) async throws -> String {
        let provider = run.provider
        let messages: [[String: Any]] = [["role": "system", "content": subagentSystemLine(role)], ["role": "user", "content": task]]
        var useResponses = responses
        while true {
            var body: [String: Any]
            if useResponses {
                let (instructions, input) = responsesInput(messages)
                body = ["model": run.model, "input": input, "instructions": instructions]
            } else {
                body = ["model": run.model, "messages": messages]
            }
            if fast { body.merge(fastFields(provider: provider, model: run.model, responses: useResponses)) { mine, _ in mine } }
            let req = try providerRequest(provider, path: useResponses ? "responses" : "chat/completions", key: key, body: body)
            let (data, resp) = try await withThrottle(throttle, title: provider.title) { try await session.data(for: req) }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let text = String(decoding: data, as: UTF8.self)
            if code != 200 {
                if !useResponses, wantsResponsesAPI(code: code, body: text) { useResponses = true; continue }
                throw ProviderError(description: "\(provider.title) HTTP \(code): \(apiErrorMessage(text))")
            }
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw ProviderError(description: "\(provider.title) HTTP \(code): not a JSON answer")
            }
            if let usage = obj["usage"] as? [String: Any] { run.usage = ChatAgent.parseUsage(usage) }
            return useResponses ? responsesText(obj) : chatText(obj)
        }
    }

    private static func chatText(_ obj: [String: Any]) -> String {
        let message = ((obj["choices"] as? [[String: Any]])?.first)?["message"] as? [String: Any]
        return (message?["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func responsesText(_ obj: [String: Any]) -> String {
        var parts: [String] = []
        for item in obj["output"] as? [[String: Any]] ?? [] where item["type"] as? String == "message" {
            for part in item["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "output_text" {
                if let t = part["text"] as? String { parts.append(t) }
            }
        }
        return parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude Code headless with every tool disallowed (`--allowedTools ""` is not reliable).
    private static func runClaude(_ run: SubagentRun, role: String, task: String, fast: Bool) async -> SubagentRun {
        let title = run.provider.title
        func failed(_ why: String) -> SubagentRun { var r = run; r.text = "subagent error: \(title): \(why)"; return r }
        guard let exe = findClaude() else { return failed("Claude Code is not installed") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-p", task, "--model", run.model, "--output-format", "json",
                       "--append-system-prompt", subagentSystemLine(role),
                       "--disallowedTools", "Bash,Edit,Write,Read,Glob,Grep,WebFetch,WebSearch,Task"]
        var env = claudeEnvironment()
        if fast { env["MAX_THINKING_TOKENS"] = fastThinkingTokens }
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        if Task.isCancelled { return failed("cancelled") }
        let data: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                DispatchQueue.global().async {
                    guard (try? p.run()) != nil else { cont.resume(returning: nil); return }
                    let d = out.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    cont.resume(returning: d)
                }
            }
        } onCancel: {
            if p.isRunning { p.interrupt() }
        }
        guard let data else { return failed("could not start claude") }
        if Task.isCancelled { return failed("cancelled") }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return failed("claude exited \(p.terminationStatus)")
        }
        let result = (obj["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if obj["is_error"] as? Bool == true { return failed(result.isEmpty ? "error" : result) }
        var r = run
        r.text = result
        if let u = obj["usage"] as? [String: Any] {
            r.usage = TurnUsage(input: u["input_tokens"] as? Int ?? 0, output: u["output_tokens"] as? Int ?? 0,
                                cacheRead: u["cache_read_input_tokens"] as? Int ?? 0,
                                cacheWrite: u["cache_creation_input_tokens"] as? Int ?? 0)
        }
        r.claudeCost = obj["total_cost_usd"] as? Double
        return r
    }
}
