import Testing
@testable import claudeline

// The real block message from a gateway that switched off chat completions.
@Test func chineseBlockMessageTriggersResponsesFallback() {
    let body = #"{"error":{"message":"本站已停用 /v1/chat/completions，请改用 /v1/responses","type":"invalid_request_error"}}"#
    #expect(wantsResponsesAPI(code: 400, body: body))
    #expect(!wantsResponsesAPI(code: 401, body: body))
    #expect(!wantsResponsesAPI(code: 400, body: #"{"error":{"message":"bad model"}}"#))
}
