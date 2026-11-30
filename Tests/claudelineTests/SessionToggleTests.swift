import Foundation
import Testing
@testable import claudeline

// A fake HTTP server: requests to "https://<host>/…" are answered by the handler registered for that host,
// so tests running in parallel never see each other's traffic. Nothing here touches the config dir.
final class StubServer: URLProtocol {
    struct Answer { var status = 200; var headers: [String: String] = [:]; var body = "{}" }
    typealias Handler = (_ request: URLRequest, _ body: Data) -> Answer

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func serve(host: String, _ handler: @escaping Handler) {
        lock.lock(); handlers[host] = handler; lock.unlock()
    }

    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubServer.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                body.append(buf, count: n)
            }
            stream.close()
        } else { body = request.httpBody ?? Data() }
        // The session loads protocols one at a time on its own queue; answering elsewhere lets requests overlap.
        DispatchQueue.global().async { [self] in
            StubServer.lock.lock(); let handler = StubServer.handlers[request.url?.host ?? ""]; StubServer.lock.unlock()
            let answer = handler?(request, body) ?? Answer(status: 500, body: "no handler")
            let resp = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

/// The built-in OpenAI provider (compares equal to `.openai`) pointed at a stub host.
private func openai(host: String) -> Provider {
    Provider(rawValue: "openai", title: "OpenAI", defaultBaseURL: URL(string: "https://\(host)/v1"), keyURL: "",
             defaultModel: "gpt-4o", pinnedModels: [], isCustom: false)
}

private func chatAnswer(_ text: String) -> StubServer.Answer {
    let obj: [String: Any] = ["choices": [["message": ["role": "assistant", "content": text]]],
                              "usage": ["prompt_tokens": 10, "completion_tokens": 5]]
    return .init(body: String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self))
}

private func requestJSON(_ body: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
}

private func call(_ id: String, _ name: String, _ args: String) -> ChatAgent.ToolCall { .init(id: id, name: name, arguments: args) }

private final class Counter {
    private let lock = NSLock()
    private var current = 0
    private(set) var peak = 0
    private(set) var total = 0
    func enter() { lock.lock(); current += 1; total += 1; peak = max(peak, current); lock.unlock() }
    func leave() { lock.lock(); current -= 1; lock.unlock() }
}

// MARK: - Subagents and parallel calls

@Test func subagentToolSendsOnlyTheTaskToACheaperModel() async {
    let host = "subagent-tool.test"
    let seen = LockedBox<[String: Any]>([:])
    StubServer.serve(host: host) { _, body in seen.set(requestJSON(body)); return chatAnswer("LGTM") }

    let agent = ChatAgent(provider: openai(host: host), model: "gpt-4o", tools: ToolRunner(autoApprove: false),
                          systemBuilder: { _, _ in "system" })
    agent.session = StubServer.session
    let followUp = LockedBox<[[String: Any]]>([])
    var step = 0
    agent.transport = { messages, _ in
        step += 1
        if step == 1 { return .init(text: "", calls: [call("s1", "spawn_subagent", #"{"role":"reviewer","task":"check this diff"}"#)]) }
        followUp.set(messages)
        return .init(text: "done", calls: [])
    }
    await agent.send("review it")

    let request = seen.get()
    #expect(request["model"] as? String == "gpt-4o-mini")
    let messages = request["messages"] as? [[String: String]]
    #expect(messages == [["role": "system", "content": "You are a reviewer subagent. Do the task and reply with the result only."],
                         ["role": "user", "content": "check this diff"]])
    let tool = followUp.get().first { $0["role"] as? String == "tool" }
    #expect(tool?["tool_call_id"] as? String == "s1")
    #expect(tool?["content"] as? String == "LGTM")
    // Its tokens are handed to the REPL for the session totals, priced with the subagent's model.
    let runs = agent.takeSubagentRuns()
    #expect(runs.count == 1 && runs[0].model == "gpt-4o-mini" && runs[0].usage == TurnUsage(input: 10, output: 5))
    #expect(agent.takeSubagentRuns().isEmpty)
}

@Test func callsThatNeedNoApprovalRunTogetherAndKeepTheirOrder() async throws {
    let host = "parallel.test"
    let counter = Counter()
    StubServer.serve(host: host) { _, _ in
        counter.enter(); defer { counter.leave() }
        Thread.sleep(forTimeInterval: 0.3)   // long enough that overlapping requests are both inside
        return chatAnswer("sub")
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claudeline-par-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("a.txt"), b = dir.appendingPathComponent("b.txt")
    try "alpha".write(to: a, atomically: true, encoding: .utf8)
    try "beta".write(to: b, atomically: true, encoding: .utf8)

    let tools = ToolRunner(autoApprove: false)
    tools.approvalOverride = { _, _ in Issue.record("nothing here may ask"); return false }
    let agent = ChatAgent(provider: openai(host: host), model: "gpt-4o", tools: tools, systemBuilder: { _, _ in "system" })
    agent.session = StubServer.session
    let history = LockedBox<[[String: Any]]>([])
    var step = 0
    agent.transport = { messages, _ in
        step += 1
        if step == 1 {
            return .init(text: "", calls: [
                call("1", "read_file", #"{"path":"\#(a.path)"}"#),
                call("2", "spawn_subagent", #"{"role":"x","task":"t1"}"#),
                call("3", "read_file", #"{"path":"\#(b.path)"}"#),
                call("4", "spawn_subagent", #"{"role":"y","task":"t2"}"#),
            ])
        }
        history.set(messages)
        return .init(text: "done", calls: [])
    }
    await agent.send("go")

    #expect(counter.total == 2 && counter.peak == 2)   // the subagents overlapped
    let toolMessages = history.get().filter { $0["role"] as? String == "tool" }
    #expect(toolMessages.map { $0["tool_call_id"] as? String } == ["1", "2", "3", "4"])
    #expect(toolMessages.map { $0["content"] as? String } == ["1\talpha", "sub", "1\tbeta", "sub"])
}

@Test func aCallThatNeedsApprovalKeepsTheBatchSequential() async {
    let host = "sequential.test"
    let counter = Counter()
    StubServer.serve(host: host) { _, _ in
        counter.enter(); defer { counter.leave() }
        Thread.sleep(forTimeInterval: 0.2)
        return chatAnswer("sub")
    }
    let tools = ToolRunner(autoApprove: false)
    tools.approvalOverride = { _, _ in true }
    let agent = ChatAgent(provider: openai(host: host), model: "gpt-4o", tools: tools, systemBuilder: { _, _ in "system" })
    agent.session = StubServer.session
    var step = 0
    agent.transport = { _, _ in
        step += 1
        return step == 1
            ? .init(text: "", calls: [call("1", "spawn_subagent", #"{"role":"x","task":"t1"}"#),
                                      call("2", "bash", #"{"command":"true"}"#),
                                      call("3", "spawn_subagent", #"{"role":"y","task":"t2"}"#)])
            : .init(text: "done", calls: [])
    }
    await agent.send("go")
    #expect(counter.total == 2 && counter.peak == 1)
}

@Test func subagentFailureIsReportedWithProviderStatusAndMessage() async {
    let host = "subagent-fail.test"
    StubServer.serve(host: host) { _, _ in .init(status: 401, body: #"{"error":{"message":"bad key"}}"#) }
    let run = await Subagent.run(provider: openai(host: host), currentModel: "gpt-4o", role: "r", task: "t", key: "k",
                                 fast: false, throttle: false, useResponses: false, session: StubServer.session)
    #expect(run.text == "subagent error: OpenAI HTTP 401: bad key")
}

@Test func subagentModelPerProvider() {
    #expect(subagentModel(.openai, "gpt-4o") == "gpt-4o-mini")
    #expect(subagentModel(.gemini, "gemini-2.5-pro") == "gemini-2.5-flash")
    #expect(subagentModel(.openrouter, "x/y") == "openai/gpt-4o-mini")
    #expect(subagentModel(.claude, "opus") == "haiku")
    let custom = Provider(rawValue: "mine", title: "Mine", defaultBaseURL: nil, keyURL: "", defaultModel: "m", pinnedModels: [], isCustom: true)
    #expect(subagentModel(custom, "my-model") == "my-model")
}

// MARK: - /throttle

@Test func throttleRetriesOnceOn429ThenSucceeds() async {
    let host = "throttle.test"
    let counter = Counter()
    StubServer.serve(host: host) { _, _ in
        counter.enter(); counter.leave()
        return counter.total == 1 ? .init(status: 429, headers: ["Retry-After": "0"], body: #"{"error":{"message":"slow down"}}"#)
                                  : chatAnswer("ok")
    }
    let run = await Subagent.run(provider: openai(host: host), currentModel: "gpt-4o", role: "r", task: "t", key: "k",
                                 fast: false, throttle: true, useResponses: false, session: StubServer.session)
    #expect(run.text == "ok")
    #expect(counter.total == 2)
}

@Test func withoutThrottleA429IsAnError() async {
    let host = "no-throttle.test"
    let counter = Counter()
    StubServer.serve(host: host) { _, _ in
        counter.enter(); counter.leave()
        return .init(status: 429, headers: ["Retry-After": "0"], body: #"{"error":{"message":"slow down"}}"#)
    }
    let run = await Subagent.run(provider: openai(host: host), currentModel: "gpt-4o", role: "r", task: "t", key: "k",
                                 fast: false, throttle: false, useResponses: false, session: StubServer.session)
    #expect(run.text == "subagent error: OpenAI HTTP 429: slow down")
    #expect(counter.total == 1)
}

@Test func throttleGivesUpAfterFourRetries() async {
    let host = "throttle-limit.test"
    let counter = Counter()
    StubServer.serve(host: host) { _, _ in
        counter.enter(); counter.leave()
        return .init(status: 503, headers: ["Retry-After": "0"], body: #"{"error":{"message":"busy"}}"#)
    }
    let run = await Subagent.run(provider: openai(host: host), currentModel: "gpt-4o", role: "r", task: "t", key: "k",
                                 fast: false, throttle: true, useResponses: false, session: StubServer.session)
    #expect(run.text == "subagent error: OpenAI HTTP 503: busy")
    #expect(counter.total == 5)   // the first try and four retries
}

@Test func throttleDelayHonoursRetryAfterWithACap() {
    #expect(throttleDelay(retryAfter: "5", attempt: 0) == 5)
    #expect(throttleDelay(retryAfter: "120", attempt: 0) == 30)
    #expect(throttleDelay(retryAfter: nil, attempt: 0) == 1)
    #expect([0, 1, 2, 3].map { throttleDelay(retryAfter: nil, attempt: $0) } == [1, 2, 4, 8])
}

// MARK: - /limit-tools

@Test func limitToolsCutsAtTwoKilobytesOnACharacterBoundary() {
    #expect(limitToolOutput(String(repeating: "a", count: 2048)) == String(repeating: "a", count: 2048))
    let ascii = limitToolOutput(String(repeating: "a", count: 3000))
    #expect(ascii == String(repeating: "a", count: 2048) + "\n…[truncated 952 bytes]")

    // "é" is two bytes; 2047 + 2 straddles the 2048 limit, so the whole character goes.
    let text = String(repeating: "a", count: 2047) + String(repeating: "é", count: 100)
    let cut = limitToolOutput(text)
    #expect(cut == String(repeating: "a", count: 2047) + "\n…[truncated \(2047 + 200 - 2047) bytes]")
    #expect(!cut.contains("\u{FFFD}"))
}

@Test func limitToolsAppliesToWhatTheModelSees() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("claudeline-limit-\(UUID().uuidString).txt")
    try String(repeating: "x", count: 5000).write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }

    for limited in [true, false] {
        let agent = ChatAgent(provider: .openai, model: "gpt-4o", tools: ToolRunner(autoApprove: true), systemBuilder: { _, _ in "system" })
        agent.limitTools = limited
        let seen = LockedBox<[[String: Any]]>([])
        var step = 0
        agent.transport = { messages, _ in
            step += 1
            if step == 1 { return .init(text: "", calls: [call("1", "read_file", #"{"path":"\#(file.path)"}"#)]) }
            seen.set(messages)
            return .init(text: "done", calls: [])
        }
        await agent.send("read")
        let content = seen.get().first { $0["role"] as? String == "tool" }?["content"] as? String ?? ""
        #expect(limited ? content.hasPrefix("1\txxx") && content.contains("\n…[truncated ") && content.utf8.count < 2100
                        : content.utf8.count > 5000)
    }
}

// MARK: - /fast

@Test func fastAddsReasoningEffortOnlyWhenOn() {
    let messages: [[String: Any]] = [["role": "system", "content": "s"], ["role": "user", "content": "hi"]]
    #expect(ChatAgent.chatBody(provider: .openai, model: "gpt-4o", messages: messages, toolChoice: nil, fast: true)["reasoning_effort"] as? String == "high")
    #expect(ChatAgent.chatBody(provider: .openai, model: "gpt-4o", messages: messages, toolChoice: nil, fast: false)["reasoning_effort"] == nil)
    #expect(ChatAgent.chatBody(provider: .openai, model: "gpt-4o", messages: messages, toolChoice: nil)["reasoning_effort"] == nil)

    let responses = ChatAgent.responsesBody(model: "o3", messages: messages, toolChoice: nil, fast: true)
    #expect((responses["reasoning"] as? [String: String]) == ["effort": "high"])
    #expect(ChatAgent.responsesBody(model: "o3", messages: messages, toolChoice: nil)["reasoning"] == nil)

    let custom = Provider(rawValue: "ds", title: "DS", defaultBaseURL: nil, keyURL: "", defaultModel: "", pinnedModels: [], isCustom: true)
    let deepseek = ChatAgent.chatBody(provider: custom, model: "DeepSeek-Chat", messages: messages, toolChoice: nil, fast: true)
    #expect((deepseek["thinking"] as? [String: String]) == ["type": "enabled"])
    #expect(deepseek["reasoning_effort"] == nil)
    // Other providers get nothing, except OpenRouter, which takes reasoning_effort.
    let other = ChatAgent.chatBody(provider: custom, model: "llama", messages: messages, toolChoice: nil, fast: true)
    #expect(other["thinking"] == nil && other["reasoning_effort"] == nil)
    #expect(ChatAgent.chatBody(provider: .gemini, model: "gemini-2.5-flash", messages: messages, toolChoice: nil, fast: true)["reasoning_effort"] == nil)
    #expect(ChatAgent.chatBody(provider: .openrouter, model: "openai/gpt-4o", messages: messages, toolChoice: nil, fast: true)["reasoning_effort"] as? String == "high")
}

// MARK: - Prompt tokens color

@Test func tokensColorFollowsContextUse() {
    func bg(_ used: Int, window: Int?) -> Int? {
        let info = PromptInfo(provider: "openai", model: "m", git: nil, cwd: "/tmp", contextTokens: used, contextWindow: window)
        return promptSegments(info, config: PromptConfig(segments: ["tokens"], minimal: false), minimal: false).first?.bg
    }
    #expect(bg(49_000, window: 100_000) == 28)
    #expect(bg(50_000, window: 100_000) == 178)
    #expect(bg(85_000, window: 100_000) == 178)   // 85 % exactly is still yellow
    #expect(bg(86_000, window: 100_000) == 160)
    #expect(bg(10_000, window: nil) == 240)
}

/// A value shared between the test and closures that run elsewhere.
final class LockedBox<T> {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}
