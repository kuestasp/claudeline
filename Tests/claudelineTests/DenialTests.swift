import Foundation
import Testing
@testable import claudeline

private final class Recorder {
    var toolChoices: [String?] = []
    var requests: [[[String: Any]]] = []
    var approvals = 0
}

private func call(_ id: String, _ name: String, _ args: String) -> ChatAgent.ToolCall { .init(id: id, name: name, arguments: args) }

// A denied call must end the turn's tool use: later calls in the same reply don't run, and one more
// request goes out with tool_choice "none" so the model answers in text instead of trying again.
@Test func deniedToolCallStopsTheTurnAndForcesATextAnswer() async {
    let rec = Recorder()
    let tools = ToolRunner(autoApprove: false)
    tools.approvalOverride = { _, _ in rec.approvals += 1; return false }
    let agent = ChatAgent(provider: .openai, model: "gpt-4o", tools: tools, systemBuilder: { _, _ in "system" })
    agent.transport = { messages, choice in
        rec.toolChoices.append(choice)
        rec.requests.append(messages)
        if choice == nil {
            return .init(text: "", calls: [call("1", "bash", #"{"command":"rm -rf x"}"#), call("2", "bash", #"{"command":"ls"}"#)])
        }
        // Even if the model ignores tool_choice and asks again, nothing may run.
        return .init(text: "What did you mean?", calls: [call("3", "bash", #"{"command":"ls"}"#)])
    }
    await agent.send("clean up")

    #expect(rec.approvals == 1)
    #expect(rec.toolChoices.count == 2)
    #expect(rec.toolChoices[0] == nil && rec.toolChoices[1] == "none")
    let final = rec.requests[1]
    let toolMessages = final.filter { $0["role"] as? String == "tool" }
    #expect(toolMessages.map { $0["content"] as? String } == [
        "User denied this command. Do not try again. Stop and ask the user what they meant.",
        "Not run: the user denied an earlier call.",
    ])
    #expect(agent.turnReplied)
}

@Test func toolChoiceNoneReachesBothRequestBodies() {
    let messages: [[String: Any]] = [["role": "system", "content": "s"], ["role": "user", "content": "hi"]]
    let chat = ChatAgent.chatBody(provider: .openai, model: "m", messages: messages, toolChoice: "none")
    #expect(chat["tool_choice"] as? String == "none")
    #expect(ChatAgent.chatBody(provider: .openai, model: "m", messages: messages, toolChoice: nil)["tool_choice"] == nil)
    let responses = ChatAgent.responsesBody(model: "m", messages: messages, toolChoice: "none")
    #expect(responses["tool_choice"] as? String == "none")
    // usage reporting stays OpenAI/OpenRouter only
    #expect(chat["stream_options"] != nil)
    #expect(ChatAgent.chatBody(provider: .gemini, model: "m", messages: messages, toolChoice: nil)["stream_options"] == nil)
}

@Test func approvedCallsStillRunNormally() async {
    let rec = Recorder()
    let tools = ToolRunner(autoApprove: false)
    tools.approvalOverride = { _, _ in rec.approvals += 1; return true }
    let agent = ChatAgent(provider: .openai, model: "gpt-4o", tools: tools, systemBuilder: { _, _ in "system" })
    agent.transport = { messages, choice in
        rec.toolChoices.append(choice)
        return rec.toolChoices.count == 1 ? .init(text: "", calls: [call("1", "bash", #"{"command":"true"}"#)]) : .init(text: "done", calls: [])
    }
    await agent.send("go")
    #expect(rec.approvals == 1)
    #expect(rec.toolChoices.count == 2 && rec.toolChoices[1] == nil)
}
