import Foundation
import Testing
@testable import claudeline

@Test func promptConfigDefaultsAndParsing() {
    #expect(PromptConfig.parse(nil) == PromptConfig())
    #expect(PromptConfig.parse(Data("{not json".utf8)) == PromptConfig())
    let c = PromptConfig.parse(Data(#"{"segments": ["cwd", "bogus", "model", 5], "minimal": true}"#.utf8))
    #expect(c.segments == ["cwd", "model"])
    #expect(c.minimal)
    // A missing field keeps its default.
    let only = PromptConfig.parse(Data(#"{"minimal": true}"#.utf8))
    #expect(only.segments == PromptConfig.defaultSegments)
}

private func tag(_ text: String, _ code: String) -> String { "<\(code)>\(text)</>" }

@Test func powerlineJoinsBlocksWithArrows() {
    let segs = [Segment(bg: 173, fg: 16, text: "a"), Segment(bg: 238, fg: 252, text: "b")]
    let out = renderReplPrompt(segs, ascii: false, color: tag)
    #expect(out == "<48;5;173;38;5;16> a </><38;5;173;48;5;238>\u{E0B0}</><48;5;238;38;5;252> b </><38;5;238>\u{E0B0}</><1;38;5;173> ❯ </>")
    let ascii = renderReplPrompt(segs, ascii: true, color: tag)
    #expect(ascii == "<48;5;173;38;5;16> a </><48;5;238;38;5;252> b </><1;38;5;173> > </>")
}

@Test func segmentsShowOnlyWhenTheyHaveContent() {
    var info = PromptInfo(provider: "openai", model: "gpt-4o", git: nil, cwd: "/tmp/a/b")
    let before = promptSegments(info, config: PromptConfig(), minimal: false)
    #expect(before.map(\.text) == ["✻ openai", "gpt-4o", "a/b"])   // no git, no tokens, no cost/latency yet

    info.git = GitState(branch: "main", dirty: true, ahead: 0, behind: 0)
    info.contextTokens = 12_400; info.contextWindow = 100_000
    info.hasReplied = true; info.latency = 1.234; info.sessionCostUSD = 0.01416
    info.yolo = true
    let after = promptSegments(info, config: PromptConfig(), minimal: false)
    #expect(after.map(\.text) == ["✻ openai", "gpt-4o", "main*", "a/b", "12.4k tk", "$0.0142", "1.2s", "yolo"])
    #expect(after[2].bg == 214)
    #expect(after[4].bg == 28)

    info.costKnown = false; info.contextTokens = 90_000
    let hot = promptSegments(info, config: PromptConfig(), minimal: false)
    #expect(hot[4].bg == 160 && hot[4].fg == 255)
    #expect(hot.first { $0.text.hasPrefix("$") }?.text == "$?")
}

@Test func minimalPromptIsJustTheModel() {
    let info = PromptInfo(provider: "openai", model: "gpt-4o", git: nil, cwd: "/tmp", yolo: true)
    #expect(promptSegments(info, config: PromptConfig(), minimal: true).map(\.text) == ["gpt-4o"])
    #expect(promptSegments(info, config: PromptConfig(segments: [], minimal: true), minimal: false).map(\.text) == ["gpt-4o"])
}

@Test func cwdSegmentIsTheLastTwoFolders() {
    #expect(promptCwd("/Users/me", home: "/Users/me") == "~")
    #expect(promptCwd("/Users/me/claudeline", home: "/Users/me") == "~/claudeline")
    #expect(promptCwd("/Users/me/a/b/c", home: "/Users/me") == "b/c")
    #expect(promptCwd("/tmp", home: "/Users/me") == "tmp")
}

@Test func headerIsOhMyPoshStyleWithInputBelow() {
    let segs = [Segment(bg: 173, fg: 16, text: "a"), Segment(bg: 238, fg: 252, text: "b")]
    #expect(renderPromptHeader(segs, ascii: false, color: tag)
        == "<38;5;240>╭─</><38;5;173>\u{E0B6}</><48;5;173;38;5;16> a </><38;5;173;48;5;238>\u{E0B0}</><48;5;238;38;5;252> b </><38;5;238>\u{E0B0}</>")
    #expect(renderPromptHeader(segs, ascii: true, color: tag) == "<38;5;240>+-</><48;5;173;38;5;16> a </><48;5;238;38;5;252> b </>")
    #expect(promptInputMarker(ascii: false, color: tag) == "<38;5;240>╰─</><1;38;5;173>❯ </>")
}

@Test func creditBlockShowsRemainingAndUnlimited() {
    let s = creditSegment(12.345, icon: "")
    #expect(s.bg == 22 && s.fg == 255 && s.text == "$12.35 left")
    #expect(creditSegment(0.4, icon: "").bg == 160)
    #expect(creditSegment(100_000_000, icon: "").text == "∞ left")
    var info = PromptInfo(provider: "gw", model: "m", git: nil, cwd: "/tmp")
    info.credit = creditSegment(5, icon: "")
    #expect(promptSegments(info, config: PromptConfig(), minimal: false).map(\.text) == ["✻ gw", "m", "tmp", "$5.00 left"])
    #expect(promptSegments(info, config: PromptConfig(), minimal: false, icons: true)[1].text == "\u{F2DB} m")
}
