import Foundation

// /doctor: one line per connected provider. A DNS failure, a missing key or a gateway that
// rejects claudeline shows up in seconds, with the server's own error text.

struct DoctorLine { let ok: Bool; let detail: String }

func runDoctor(_ config: AgentConfig) async {
    let providers = Provider.allCases.filter(isConnected)
    guard !providers.isEmpty else { print(c("  nothing connected — /connect", "33")); return }
    let lines = await withTaskGroup(of: (Int, DoctorLine).self) { group in
        for (i, p) in providers.enumerated() {
            group.addTask { (i, await doctorCheck(p, model: config.model(for: p))) }
        }
        var out = [DoctorLine?](repeating: nil, count: providers.count)
        for await (i, line) in group { out[i] = line }
        return out.compactMap { $0 }
    }
    if Task.isCancelled { print(c("  cancelled", "90")); return }
    for (p, line) in zip(providers, lines) {
        print("  " + (line.ok ? c("✓", "32") : c("✗", "31")) + " " + padRight(p.rawValue, 11) + " "
              + c(line.detail, line.ok ? "90" : "31"))
    }
    let problems = lines.filter { !$0.ok }.count
    print(problems == 0 ? c("  all good", "32") : c("  \(problems) problem\(problems == 1 ? "" : "s")", "31"))
}

/// Checks in order and stops at the first failure; later steps can't pass without the earlier ones.
func doctorCheck(_ p: Provider, model: String) async -> DoctorLine {
    if p == .claude {
        guard findClaude() != nil else { return DoctorLine(ok: false, detail: "Claude Code not installed") }
        if let e = await dnsError("api.anthropic.com") { return DoctorLine(ok: false, detail: "dns api.anthropic.com: \(e)") }
        guard claudeLoggedIn(refresh: true) else { return DoctorLine(ok: false, detail: "dns ✓ · not signed in — /login claude") }
        return DoctorLine(ok: true, detail: "dns · login")
    }
    guard let base = p.baseURL, let host = base.host else { return DoctorLine(ok: false, detail: "no API URL") }
    if let e = await dnsError(host) { return DoctorLine(ok: false, detail: "dns \(host): \(e)") }
    guard let key = apiKey(for: p) else { return DoctorLine(ok: false, detail: "dns ✓ · no key — /connect") }
    var steps = ["dns", "key"]
    do {
        _ = try await fetchModelIDs(base: base, key: key, title: p.title)
        steps.append("/models")
    } catch {
        // Endpoints added with a hand-typed model list never had /models; that's not a fault.
        guard (error as? ProviderError)?.endpointMissing == true, !p.pinnedModels.isEmpty else {
            return DoctorLine(ok: false, detail: steps.joined(separator: " · ") + " ✓ · " + friendlyError(error))
        }
        steps.append("hand-typed, skipped")
    }
    guard !model.isEmpty else { return DoctorLine(ok: false, detail: steps.joined(separator: " · ") + " ✓ · no model set — /model") }
    do {
        let api = try await probeCompletion(p, key: key, model: model)
        steps.append("\(model) via \(api)")
        return DoctorLine(ok: true, detail: steps.joined(separator: " · "))
    } catch {
        return DoctorLine(ok: false, detail: steps.joined(separator: " · ") + " ✓ · " + friendlyError(error))
    }
}

/// nil when the host resolves, else the resolver's own message (SERVFAIL shows up here, not as an HTTP error).
func dnsError(_ host: String) async -> String? {
    await Task.detached {
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, nil, nil, &res)
        if let res { freeaddrinfo(res) }
        return rc == 0 ? nil : String(cString: gai_strerror(rc))
    }.value
}

/// The smallest real completion; returns which API answered ("chat" or "responses").
func probeCompletion(_ p: Provider, key: String, model: String) async throws -> String {
    func post(_ path: String, _ body: [String: Any]) async throws -> (Int, String) {
        let req = try providerRequest(p, path: path, key: key, body: body, timeout: 30)
        let (data, resp) = try await URLSession.shared.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data.prefix(2000), as: UTF8.self))
    }
    if !p.usesResponses {
        let messages = [["role": "user", "content": "ping"]]
        var (code, body) = try await post("chat/completions", ["model": model, "messages": messages, "max_tokens": 4])
        // OpenAI's reasoning models refuse max_tokens and name the replacement in the error.
        if code == 400, body.contains("max_completion_tokens") {
            (code, body) = try await post("chat/completions", ["model": model, "messages": messages, "max_completion_tokens": 4])
        }
        if code == 200 {
            if p.isCustom { CustomProviders.setAPIIfEmpty("chat", for: p.rawValue) }
            return "chat"
        }
        guard wantsResponsesAPI(code: code, body: body) else {
            throw ProviderError(description: "\(p.title) chat/completions HTTP \(code): \(apiErrorMessage(body))")
        }
    }
    // 16 is the Responses API's minimum for max_output_tokens.
    let (code, body) = try await post("responses", ["model": model, "input": "ping", "max_output_tokens": 16])
    guard code == 200 else { throw ProviderError(description: "\(p.title) responses HTTP \(code): \(apiErrorMessage(body))") }
    if p.isCustom { CustomProviders.setAPI("responses", for: p.rawValue) }
    return "responses"
}
