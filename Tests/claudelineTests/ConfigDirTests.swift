import Foundation
import Testing
@testable import claudeline

// CLAUDELINE_CONFIG_DIR must win over the home directory, or a test run rewrites the user's real config.
@Test func configDirOverride() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claudeline-test-\(getpid())")
    defer { try? FileManager.default.removeItem(at: dir) }
    setenv("CLAUDELINE_CONFIG_DIR", dir.path, 1)
    #expect(claudelineConfigDir.path == dir.path)
    #expect(AgentConfig.url.path == dir.appendingPathComponent("config.json").path)
    #expect(CustomProviders.url.path == dir.appendingPathComponent("providers.json").path)

    var cfg = AgentConfig()
    cfg.provider = "openai"
    cfg.save()
    try CustomProviders.save([CustomProviderConfig(id: "t", title: "t", baseURL: "https://example.invalid/v1", models: [])])
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("providers.json").path))
    #expect(AgentConfig.load().provider == "openai")
}
