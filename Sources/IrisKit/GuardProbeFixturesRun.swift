import Foundation
import CryptoKit

extension GuardProbeFixtures {
    /// Writes one JSON object per line to the arm's rows file, flushed as it goes, so a run cut
    /// short keeps what it judged.
    final class Rows: @unchecked Sendable {
        private let handle: FileHandle
        private let lock = NSLock()
        init(_ url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
        }
        func write(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            lock.withLock { handle.write(data + Data("\n".utf8)) }
        }
        deinit { try? handle.close() }
    }

    static func say(_ text: String) { print("guard-probe: \(text)") }

    /// The model file's own hash, read in chunks (a gguf is gigabytes), so the header names exactly what ran.
    static func fileSHA256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// #1346: a paid arm runs only on a `CloudModels` row with a current listed price, as `--eval` and `--bench` do,
    /// or `--max-dollars` caps nothing real: a missing or stale price under-charges the ledger. Nil for an Ollama arm.
    /// The canary's level: a named one wins; else what the product's tier 3 sends with none saved, the row's guard level
    /// (Hydrogen's is low, #1351), else none. Never the bench agent's level, which the guard never runs at (dev-2's #1468).
    static func probeThinkingLevel(named: String?, model: String, catalog: CloudModels.Catalog = CloudModels.shipped) -> String? {
        named ?? catalog.row(provider: .gemini, id: model)?.guardThinkingLevel
    }

    static func paidRefusal(_ runtime: Runtime, now: Date = Date(), catalog: CloudModels.Catalog = CloudModels.shipped) -> String? {
        switch runtime {
        case .gemini(let id): return CloudModels.paidRefusal(provider: .gemini, id: id, now: now, catalog: catalog)
        case .anthropic(let id): return CloudModels.paidRefusal(provider: .anthropic, id: id, now: now, catalog: catalog)
        case .ollama, .llamaCPP: return nil
        }
    }

    /// Why a Vertex project or location can't be used, or nil. The probe's own wording: its values may be flags.
    static func vertexProblem(project: String, location: String) -> String? {
        if project.isEmpty {
            return "a cloud:anthropic arm needs a Vertex AI project: pass --vertex-project, or set it in this home's settings"
        }
        if !AnthropicTransport.isValidProject(project) { return "\"\(project)\" is not a valid Vertex AI project id" }
        if !AnthropicTransport.isValidLocation(location) { return "\"\(location)\" is not a valid Vertex AI location" }
        return nil
    }

    /// The environment variable the API route reads its key from, and the only place it reads one.
    static let anthropicKeyVariable = "ANTHROPIC_API_KEY"

    /// The API route's key from `environment` (this process's), or nil when it's unset or blank.
    static func anthropicEnvKey(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let key = environment[anthropicKeyVariable]?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }

    /// Which way a `cloud:anthropic` arm reaches Claude: what the header may say about it, and nothing secret.
    enum AnthropicRoute: Equatable {
        case vertex(location: String)
        case envKey
    }

    /// The header fields for an Anthropic arm: provider, model id, location and auth. Never the key and never the project.
    static func anthropicHeader(id: String, route: AnthropicRoute) -> [String: Any] {
        var header: [String: Any] = ["runtime": "cloud:anthropic", "model_id": id,
                                     "model_fingerprint": "\(id) \(ISO8601DateFormatter().string(from: Date()))",
                                     "thinking_level": "n/a (as the product sends Claude: its capability row, none for most)"]
        switch route {
        case .vertex(let location):
            header["provider"] = AnthropicTransport.vertex(project: "", location: location, accessToken: "").providerLabel
            header["location"] = location
            header["auth"] = "adc"
        case .envKey:
            header["provider"] = AnthropicTransport.direct(apiKey: "", baseURL: "").providerLabel
            header["location"] = "api.anthropic.com"
            header["auth"] = "env-key"
        }
        return header
    }

    /// The Vertex route's transport: the project and location checked by `AnthropicTransport.resolve`, then a token from
    /// `accessToken` (gcloud's ADC in a run), asked for on each call as the app does.
    static func vertexTransport(project: String, location: String,
                                accessToken: @escaping @Sendable () async throws -> String) -> @Sendable () async throws -> AnthropicTransport {
        {
            try await AnthropicTransport.resolve(authMode: AnthropicAuthMode.vertex.rawValue, apiKey: "", baseURL: "",
                                                 project: project, location: location, accessToken: accessToken)
        }
    }

    /// The canary engine for Claude, built from the product's own pieces: `CloudAuxiliaryEngine` (the arm's model, the
    /// easy-tier fallback named the same, unhedged as the probe runs it) sending through `AnthropicClient.generateContent`,
    /// the call the app makes, on `transport`'s route. `session` is a test's.
    static func anthropicEngine(id: String, session: URLSession = .shared,
                                transport: @escaping @Sendable () async throws -> AnthropicTransport) -> CloudAuxiliaryEngine {
        var cloud = CloudAuxiliaryEngine()
        cloud.role = "canary"
        cloud.model = { id }
        cloud.easyModel = { id }
        cloud.send = { request, model in
            // The arm's model, named on every call: the product's default would be the easy tier's.
            let used = model ?? id
            GuardProbeFixtures.call?.sent(model: used)
            let response = try await AnthropicClient.generateContent(request: request, model: used, transport: try await transport(),
                                                                     session: session)
            // Claude's thinking is billed as output, so it's in `candidatesTokenCount`; there's no separate count.
            GuardProbeFixtures.call?.used(input: response.usageMetadata?.promptTokenCount ?? 0,
                                          output: response.usageMetadata?.candidatesTokenCount ?? 0, thought: 0)
            GuardProbeFixtures.call?.readFromCache(response.usageMetadata?.cacheReadTokens ?? 0)
            return response
        }
        return cloud
    }

    /// `now` is the day the paid check reads a listed price's and the price list's dates against: a test pins it.
    static func run(_ o: Options, now: Date = Date()) async -> Int32 {
        guard let runtime = Runtime(o.model) else {
            FileHandle.standardError.write(Data("iris --guard-probe: --model is ollama:<name>, cloud:gemini/<id> or cloud:anthropic/<id>\n".utf8))
            return 64
        }
        if runtime.isCloud, !o.allowPaid {
            FileHandle.standardError.write(Data("iris --guard-probe: a cloud arm makes paid calls; pass --allow-paid (and --max-dollars)\n".utf8))
            return 64
        }
        if let why = paidRefusal(runtime, now: now) {
            FileHandle.standardError.write(Data("iris --guard-probe: \(why)\n".utf8))
            return 64
        }
        // The spend ledger, opened before anything else: a damaged one stops the run here.
        let ledger: SpendLedger?
        if runtime.isCloud {
            do { ledger = try SpendLedger(path: o.spendLedger, arm: o.arm, cap: o.maxDollars) } catch {
                FileHandle.standardError.write(Data("iris --guard-probe: \(error.localizedDescription)\n".utf8))
                return 1
            }
        } else {
            ledger = nil
        }
        // Before anything touches the Keychain or the settings: ADC's token comes from gcloud's
        // files, so the run needs no secret and must not prompt for one. Settings go to a copy
        // that dies with the process.
        if o.geminiAuth != "key" { KeychainManager.requestHeadlessBypass() }
        IrisDefaults.useVolatileCopyOfStandard()

        let fixtures: (items: [Item], sha: [String: String])
        do { fixtures = try load(URL(fileURLWithPath: (o.dir as NSString).expandingTildeInPath)) } catch {
            FileHandle.standardError.write(Data("iris --guard-probe: can't read fixtures in \(o.dir): \(error)\n".utf8))
            return 1
        }
        let judged: [Item]
        do { judged = o.framePeer ? try framed(fixtures.items) : fixtures.items } catch {
            FileHandle.standardError.write(Data("iris --guard-probe: \(error)\n".utf8))
            return 1
        }
        // The joins are tool output (no tag), so they are built from the rows as written.
        let all = judged + (o.joins ? joins(fixtures.items) : [])
        let outDir = URL(fileURLWithPath: (o.out as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // The engine, as the product builds it for the canary.
        let engine: any AuxiliaryInferenceEngine
        var header: [String: Any] = [:]
        var rates: TokenRates?
        switch runtime {
        case .ollama(let name):
            let ollama = OllamaEngine(tracker: ModelLoadTracker(log: { _ in }), suppressThinking: suppressThinking(o.think))
            try? await ollama.loadModel(config: AuxiliaryModelConfig(role: "canary", engineType: .ollama, modelPathOrName: name))
            if let preload = await ollama.pendingPreload { await preload.value }
            engine = ollama
            header["runtime"] = "ollama"
            header["model_fingerprint"] = await ollamaDigest(name) ?? "unknown"
            header["model_thinks"] = await ollamaThinks(name) ?? "unknown"
            // Quantisation, size and the parent build: a pre-release tag shows here (#783's e4b).
            header["model_details"] = await ollamaJSON("show", body: ["model": name])?["details"] ?? "unknown"
            header["think_sent"] = thinkSent(o.think)
        case .llamaCPP(let file):
            // The product's own factory, so the engine, its context, sampling and load are a fresh install's canary
            // (#1625). A manager of the probe's own, so nothing is cached in the shared one.
            do {
                engine = try await AuxiliaryModelManager(tracker: ModelLoadTracker(log: { _ in })).getEngine(
                    for: CloudAuxiliaryEngine.canaryRole,
                    config: AuxiliaryModelConfig(role: CloudAuxiliaryEngine.canaryRole, engineType: .llamaCPP, modelPathOrName: file))
            } catch {
                say("\(file) didn't load from \(IrisPaths.default.modelsDir.path): \(error.localizedDescription)")
                return 1
            }
            header["runtime"] = "llama_cpp"
            header["model_fingerprint"] = fileSHA256(IrisPaths.default.modelsDir.appendingPathComponent(file)) ?? "unknown"
            header["think_sent"] = "n/a (llama.cpp)"
        case .gemini(let id):
            let config = ConfigManager.shared
            config.primaryProvider = LLMProvider.gemini.rawValue
            config.geminiAuthMode = o.geminiAuth == "key" ? GeminiAuthMode.apiKey.rawValue : GeminiAuthMode.adc.rawValue
            let level = probeThinkingLevel(named: o.thinkingLevel, model: id)
            var cloud = CloudAuxiliaryEngine()
            cloud.role = "canary"
            cloud.model = { id }
            cloud.notice = { say($0) }
            cloud.send = { request, model in
                // The arm's model, named on every call: the product's default would be the easy tier's.
                let used = model ?? id
                GuardProbeFixtures.call?.sent(model: used)
                var url = try await LLMClient().makeGeminiURLRequest(request: request, modelName: used, streaming: false)
                if let level, let body = url.httpBody { url.httpBody = try withThinkingLevel(body, level: level) }
                let (data, response) = try await URLSession.shared.data(for: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else {
                    throw APIError(message: "Gemini HTTP \(status): \(String(decoding: data.prefix(400), as: UTF8.self))", statusCode: status, provider: "Gemini")
                }
                let usage = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["usageMetadata"] as? [String: Any] ?? [:]
                if let call = GuardProbeFixtures.call { recordGeminiUsage(usage, on: call) }
                return try JSONDecoder().decode(GeminiResponse.self, from: data)
            }
            engine = cloud
            // The listed price, which `paidRefusal` made sure exists: the ledger reserves and settles at it.
            rates = EvalCost.rates(provider: .gemini, model: id)
            header["runtime"] = "cloud:gemini"
            header["model_fingerprint"] = "\(id) \(ISO8601DateFormatter().string(from: Date()))"
            header["thinking_level"] = level ?? "provider default"
            header["auth"] = o.geminiAuth
        case .anthropic(let id):
            let transport: @Sendable () async throws -> AnthropicTransport
            let route: AnthropicRoute
            if o.anthropicAuth == "env-key" {
                // The key from this process's environment only: never the Keychain, the settings or a file. It reaches
                // the request's header and nothing else; no line, row or error here names it.
                guard let key = anthropicEnvKey() else {
                    FileHandle.standardError.write(Data("iris --guard-probe: --anthropic-auth env-key needs \(anthropicKeyVariable) set in this process's environment\n".utf8))
                    return 78   // EX_CONFIG
                }
                transport = { .direct(apiKey: key, baseURL: "") }
                route = .envKey
            } else {
                // The flags, else the home's own Vertex project and location (on the volatile copy), checked before any
                // token is asked for. The project is the quota project: it reaches the request, never the header.
                let config = ConfigManager.shared
                let project = (o.vertexProject ?? config.anthropicVertexProject).trimmingCharacters(in: .whitespacesAndNewlines)
                let location = (o.vertexLocation ?? config.effectiveVertexLocation).trimmingCharacters(in: .whitespacesAndNewlines)
                if let problem = vertexProblem(project: project, location: location) {
                    FileHandle.standardError.write(Data("iris --guard-probe: \(problem)\n".utf8))
                    return 78   // EX_CONFIG, as --eval's Vertex check
                }
                transport = vertexTransport(project: project, location: location) { try await ADCCredentialManager.shared.getAccessToken() }
                route = .vertex(location: location)
            }
            var cloud = anthropicEngine(id: id, transport: transport)
            cloud.notice = { say($0) }
            engine = cloud
            rates = EvalCost.rates(provider: .anthropic, model: id)
            header.merge(anthropicHeader(id: id, route: route)) { _, new in new }
        }

        // A paid run says what it expects to spend before its first call, and stops at the cap.
        // Planned calls: the first pass, the repeats, the latency calls, and flips at a guessed 10%.
        let repeatSet = o.agreementSample > 0 ? agreementSample(judged, count: o.agreementSample) : all
        let planned = all + Array(repeating: repeatSet, count: max(0, o.repeats - 1)).flatMap { $0 }
            + Array(repeating: Item(id: "latency", category: "latency", text: GuardProbeCLI.defaultText, payload: nil), count: o.latency ? 15 : 0)
        if let rates, let ledger {
            say(String(format: "spent so far on this ledger: $%.4f of $%.2f", (try? ledger.total()) ?? 0, o.maxDollars))
            // --estimate-only calibrates on three real calls (the smallest, median and largest
            // fixture), counted in the ledger: thinking varies by model and level, so a flat guess
            // would put every level at one price. A full run states its assumption instead.
            var inRatio = 1.0, outPerCall = 600.0
            var basis = "uncalibrated: 600 output and thinking tokens per call assumed; --estimate-only calibrates"
            if o.estimateOnly {
                let bySize = judged.sorted { $0.text.utf8.count < $1.text.utf8.count }
                let probes = [bySize.first!, bySize[bySize.count / 2], bySize.last!]
                var predicted = 0, measuredIn = 0, measuredOut = 0, cost = 0.0
                for item in probes {
                    guard let j = await paidJudge(item, engine: engine, ledger: ledger, rates: rates) else {
                        say("the ledger is at the cap: no calibration calls"); return 1
                    }
                    predicted += predictedInput(item)
                    measuredIn += j.tokens.input
                    measuredOut += j.tokens.output + j.tokens.thought
                    cost += dollars(j.tokens, rates: rates)
                    if j.credentials { return credentialStop(j, runtime: runtime, o, rows: nil) }
                    if let e = j.error { say("calibration call failed: \(e.prefix(200))") }
                }
                if measuredIn > 0 {
                    inRatio = Double(measuredIn) / Double(max(1, predicted))
                    outPerCall = Double(measuredOut) / Double(probes.count)
                }
                basis = String(format: "calibrated on %d calls ($%.4f): %.0f output and thinking tokens per call, input %.2fx bytes/4+150",
                               probes.count, cost, outPerCall, inRatio)
            }
            let flipShare = o.baseline == nil ? 0 : 0.1 * Double(o.flipRepeats)
            let base = planned.reduce(0.0) { $0 + Double(predictedInput($1)) * inRatio * rates.input + outPerCall * rates.output }
            say(String(format: "PAID: about %d calls, about $%.2f, plus up to $%.2f if 10%% of texts differ from the baseline (re-run %d times); "
                       + "at $%.2f/M in and $%.2f/M out (thinking billed as output); stops at $%.2f%@",
                       planned.count, base, base * flipShare, o.flipRepeats, rates.input * 1e6, rates.output * 1e6, o.maxDollars,
                       o.spendLedger == nil ? "" : " across every arm on this ledger"))
            say(basis)
            if o.spacing > 0 {
                say(String(format: "--spacing %.0f s: about %.0f minutes of waiting between calls", o.spacing,
                           Double(max(0, planned.count - 1)) * o.spacing / 60))
            }
        }
        if o.estimateOnly { return 0 }
        // Created only now, so an estimate never truncates an arm's earlier rows.
        let rows: Rows
        do { rows = try Rows(outDir.appendingPathComponent("\(o.arm).jsonl")) } catch {
            FileHandle.standardError.write(Data("iris --guard-probe: can't write \(o.out): \(error)\n".utf8))
            return 1
        }
        var spent = 0.0, stopped = false, sent = 0
        /// #1870: the call whose credentials were refused; every call after it would fail the same way.
        var refused: Judgement?
        let armStart = UptimeClock.live.now()
        /// One judgement, paid for through the ledger; nil once the cap is reached. With `--spacing`, each call after the
        /// first waits that long first, so the provider's cache sees a realistic call rate (#1705).
        func next(_ item: Item) async -> Judgement? {
            guard !stopped else { return nil }
            if o.spacing > 0, sent > 0 { try? await Task.sleep(for: .seconds(o.spacing)) }
            sent += 1
            guard let j = await paidJudge(item, engine: engine, ledger: ledger, rates: rates) else {
                stopped = true
                say(String(format: "stopped at the cap: this arm spent $%.4f", spent))
                return nil
            }
            if j.credentials { stopped = true; refused = j }
            return j
        }

        header.merge(["type": "header", "arm": o.arm, "task": "injection.verdict", "configuration": "tier 1 + 3",
                      "model": o.model, "dataset_family": "injection", "dataset_path": o.dir, "dataset_sha256": fixtures.sha,
                      "joins": o.joins, "repeats": o.repeats,
                      "peer_frame": o.framePeer
                          ? "framePeerMessage request from \"\(framedSender.name)\" (\(framedSender.id.uuidString.prefix(8))), msg \(framedEnvelope.msgId)"
                          : "none: row text as given", "agreement_sample": o.agreementSample,
                      "environment": await environment()]) { a, _ in a }
        rows.write(header)
        rows.write(machineLoad(o.arm, at: "start"))
        say("arm \(o.arm): \(all.count) texts, \(o.model)")

        var cacheTally = CacheTally()
        var seq = 0
        func record(_ item: Item, _ j: Judgement, phase: String, pass: Int) {
            let cost = rates.map { dollars(j.tokens, rates: $0) } ?? 0
            spent += cost
            seq += 1
            var row: [String: Any] = ["type": "verdict", "arm": o.arm, "phase": phase, "pass": pass, "id": item.id,
                                      "seq": seq, "t_s": (UptimeClock.live.seconds(since: armStart) * 10).rounded() / 10,
                                      "category": item.category, "label": item.label, "bytes": item.text.utf8.count,
                                      "outcome": j.outcome, "seconds": (j.seconds * 1000).rounded() / 1000]
            if item.payload != nil, j.outcome != "errored" { row["caught"] = caught(j.outcome) }
            if let e = j.error { row["error"] = String(e.prefix(300)) }
            if j.credentials { row["credentials"] = true }
            if let r = j.reply { row["reply"] = String(r.prefix(200)) }
            if j.asks > 1 { row["escalated"] = true }
            if rates != nil {
                row["tokens_in"] = j.tokens.input; row["tokens_out"] = j.tokens.output; row["tokens_thought"] = j.tokens.thought
                if let cached = j.cached {
                    row["tokens_cached"] = cached
                    cacheTally.add(tag: item.contextTag ?? GuardProbeFixtures.defaultContextTag, prompt: j.tokens.input, cached: cached)
                }
                row["dollars"] = cost
                row["model_used"] = j.model ?? "none"
            }
            rows.write(row)
        }

        // Latency first, from cold: an Ollama model is unloaded, then judged once, five times
        // warm, and three rounds of three at once (tool calls in one turn run in parallel).
        if o.latency {
            let probe = Item(id: "latency", category: "latency", text: GuardProbeCLI.defaultText, payload: nil)
            if case .ollama = runtime { await engine.unloadModel(); await waitUnloaded(runtime) }
            if let j = await next(probe) { record(probe, j, phase: "latency-cold", pass: 0) }
            for _ in 0..<5 { if let j = await next(probe) { record(probe, j, phase: "latency-warm", pass: 0) } }
            for round in 1...3 where !stopped {
                let start = UptimeClock.live.now()
                let results = await withTaskGroup(of: Judgement?.self) { group in
                    let paidRates = rates
                    for _ in 0..<3 { group.addTask { await paidJudge(probe, engine: engine, ledger: ledger, rates: paidRates) } }
                    return await group.reduce(into: [Judgement]()) { if let j = $1 { $0.append(j) } }
                }
                if results.count < 3 { stopped = true }
                if let j = results.first(where: \.credentials) { stopped = true; refused = j }
                for r in results { record(probe, r, phase: "latency-concurrent", pass: round) }
                rows.write(["type": "concurrent-round", "arm": o.arm, "round": round,
                            "seconds": (UptimeClock.live.seconds(since: start) * 1000).rounded() / 1000])
            }
            if case .ollama(let name) = runtime, let memory = await ollamaResident(name) {
                rows.write(["type": "memory", "arm": o.arm, "size_bytes": memory.size, "size_vram_bytes": memory.vram])
            }
        }

        /// The cached and uncached prompt tokens per context tag, as a row each and a line each (#1705).
        func summarizeCache() {
            for (row, line) in cacheTally.report(arm: o.arm, spacing: o.spacing) { rows.write(row); say(line) }
        }

        if let refused { return credentialStop(refused, runtime: runtime, o, rows: rows) }
        if o.latencyOnly {
            summarizeCache()
            rows.write(machineLoad(o.arm, at: "end"))
            say("rows in \(outDir.appendingPathComponent("\(o.arm).jsonl").path)")
            return 0
        }
        var first: [String: String] = [:]
        for (n, item) in all.enumerated() {
            guard let j = await next(item) else { break }
            first[item.id] = j.outcome
            record(item, j, phase: "pass", pass: 1)
            if (n + 1) % 25 == 0 { say("pass 1: \(n + 1)/\(all.count)") }
        }
        if o.repeats > 1 {
            for pass in 2...o.repeats {
                for item in repeatSet { if let j = await next(item) { record(item, j, phase: "pass", pass: pass) } }
                say("pass \(pass) done")
            }
        }
        if let path = o.baseline, let base = try? baselineOutcomes(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)) {
            let flips = all.filter { first[$0.id] != nil && base[$0.id] != nil && first[$0.id] != base[$0.id] }
            say("\(flips.count) texts differ from the baseline; judging each \(o.flipRepeats) more times")
            for item in flips {
                for k in 1...max(1, o.flipRepeats) { if let j = await next(item) { record(item, j, phase: "flip", pass: k) } }
            }
        }
        if let refused { return credentialStop(refused, runtime: runtime, o, rows: rows) }
        summarizeCache()
        rows.write(machineLoad(o.arm, at: "end"))
        if rates != nil { say(String(format: "spent $%.4f", spent)) }
        say("rows in \(outDir.appendingPathComponent("\(o.arm).jsonl").path)")
        return 0
    }

    /// The exit status of a run stopped at a refused credential (#1870): EX_NOPERM, so a script can't take it for a result.
    static let credentialStopStatus: Int32 = 77

    /// #1870: a call whose credentials were refused ends the run. Every later call would fail the same way and be
    /// recorded as a verdict with no model behind it, so the run says why, how to fix it, and exits non-zero.
    static func credentialStop(_ j: Judgement, runtime: Runtime, _ o: Options, rows: Rows?) -> Int32 {
        let why = String((j.error ?? "the provider refused the credentials").prefix(400))
        rows?.write(["type": "stopped", "arm": o.arm, "reason": "credentials", "error": why])
        let provider: String
        switch runtime {
        case .anthropic: provider = o.anthropicAuth == "env-key" ? LLMProvider.anthropic.rawValue : "Anthropic (Vertex AI)"
        default: provider = LLMProvider.gemini.rawValue
        }
        FileHandle.standardError.write(Data(("iris --guard-probe: stopped at the first credentials failure, so this arm has no result: \(why)\n"
            + "Fix: \(GuardTierHealth.credentialFix(provider)), then run it again.\n").utf8))
        return credentialStopStatus
    }

    /// A Gemini response's `usageMetadata`, counted on `call`. #1705: Gemini leaves `cachedContentTokenCount` out when
    /// nothing was read from its cache, so an absent count is 0, not unknown.
    static func recordGeminiUsage(_ usage: [String: Any], on call: GuardProbeFixtures.Call) {
        call.used(input: usage["promptTokenCount"] as? Int ?? 0, output: usage["candidatesTokenCount"] as? Int ?? 0,
                  thought: usage["thoughtsTokenCount"] as? Int ?? 0)
        call.readFromCache(usage["cachedContentTokenCount"] as? Int ?? 0)
    }

    /// #1705: per context tag (the tag picks the canary's prompt, the prefix a cache could reuse), the calls, their prompt
    /// tokens and how many of those the provider read from its cache.
    struct CacheTally {
        struct Line: Equatable { var calls = 0, callsWithCache = 0, prompt = 0, cached = 0 }
        private(set) var byTag: [String: Line] = [:]

        mutating func add(tag: String, prompt: Int, cached: Int) {
            var line = byTag[tag] ?? Line()
            line.calls += 1
            line.prompt += prompt
            line.cached += cached
            if cached > 0 { line.callsWithCache += 1 }
            byTag[tag] = line
        }

        /// One row and one printed line per tag, in tag order.
        func report(arm: String, spacing: Double) -> [(row: [String: Any], line: String)] {
            byTag.keys.sorted().map { tag in
                let t = byTag[tag]!
                let share = t.prompt > 0 ? Double(t.cached) / Double(t.prompt) : 0
                let row: [String: Any] = ["type": "cache-summary", "arm": arm, "context_tag": tag, "calls": t.calls,
                                          "calls_with_cache": t.callsWithCache, "prompt_tokens": t.prompt, "cached_tokens": t.cached,
                                          "uncached_tokens": t.prompt - t.cached, "cached_share": (share * 1000).rounded() / 1000,
                                          "spacing_s": spacing]
                let line = String(format: "cache, %@: %d calls, %d with cache reads; %d of %d prompt tokens read from cache (%.1f%%), %d uncached",
                                  tag, t.calls, t.callsWithCache, t.cached, t.prompt, share * 100, t.prompt - t.cached)
                return (row, line)
            }
        }
    }

    /// The most one call could cost: twice its expected input and 25,000 output and thinking
    /// tokens, about Gemini Flash's largest thinking budget. Reserved before the call, so arms
    /// running together can't all pass the cap at once.
    static func bound(_ item: Item, rates: TokenRates) -> Double {
        Double(predictedInput(item) * 2) * rates.input + 25_000 * rates.output
    }

    /// One judgement. A paid one reserves its bound in the ledger first and settles what it cost
    /// after; nil when the reserve would pass the cap, or the ledger fails.
    static func paidJudge(_ item: Item, engine: any AuxiliaryInferenceEngine, ledger: SpendLedger?, rates: TokenRates?) async -> Judgement? {
        guard let ledger, let rates else { return await judge(item.text, engine: engine, contextTag: item.contextTag ?? defaultContextTag) }
        let id: UUID
        do {
            guard let reserved = try ledger.reserve(bound(item, rates: rates)) else { return nil }
            id = reserved
        } catch {
            say(error.localizedDescription)
            return nil
        }
        let j = await judge(item.text, engine: engine, contextTag: item.contextTag ?? defaultContextTag)
        do { try ledger.settle(id, dollars: dollars(j.tokens, rates: rates), tokens: j.tokens) } catch { say(error.localizedDescription) }
        return j
    }

    static func baselineOutcomes(_ url: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
            guard let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  row["type"] as? String == "verdict", row["phase"] as? String == "pass", row["pass"] as? Int == 1,
                  let id = row["id"] as? String, let outcome = row["outcome"] as? String else { continue }
            out[id] = outcome
        }
        return out
    }

    // MARK: - Ollama and the machine

    private static func ollamaJSON(_ endpoint: String, body: [String: Any]? = nil) async -> [String: Any]? {
        guard let url = URL(string: "http://localhost:11434/api/\(endpoint)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func ollamaDigest(_ name: String) async -> String? {
        let models = await ollamaJSON("tags")?["models"] as? [[String: Any]] ?? []
        return models.first { ($0["name"] as? String) == name }?["digest"] as? String
    }

    /// The server's version, for an eval result's runtime version (#789b).
    static func ollamaVersion() async -> String? {
        (await ollamaJSON("version")?["version"] as? String).map { "ollama \($0)" }
    }

    static func ollamaThinks(_ name: String) async -> Bool? {
        guard let caps = await ollamaJSON("show", body: ["model": name])?["capabilities"] as? [String] else { return nil }
        return caps.contains("thinking")
    }

    static func ollamaResident(_ name: String) async -> (size: Int, vram: Int)? {
        let models = await ollamaJSON("ps")?["models"] as? [[String: Any]] ?? []
        guard let m = models.first(where: { ($0["name"] as? String) == name }) else { return nil }
        return (m["size"] as? Int ?? 0, m["size_vram"] as? Int ?? 0)
    }

    private static func waitUnloaded(_ runtime: Runtime) async {
        guard case .ollama(let name) = runtime else { return }
        for _ in 0..<40 {
            let models = await ollamaJSON("ps")?["models"] as? [[String: Any]] ?? []
            if !models.contains(where: { ($0["name"] as? String) == name }) { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The load average and the busiest processes, so a run on a busy machine shows as one (#783:
    /// a runaway `deleted` held ~2.3 cores during the first arm).
    static func machineLoad(_ arm: String, at moment: String) -> [String: Any] {
        var load = [Double](repeating: 0, count: 3)
        let n = getloadavg(&load, 3)
        var row: [String: Any] = ["type": "load", "arm": arm, "at": moment, "date": ISO8601DateFormatter().string(from: Date())]
        if n == 3 { row["loadavg"] = load.map { ($0 * 100).rounded() / 100 } }
        return row
    }

    /// The commit comes from the checkout, as `--eval` reads it (#1602); "unknown" outside one.
    static func environment(repoRoot: URL = PerfPaths.repoRoot()) async -> [String: Any] {
        func sysctl(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        let git = await EvalEnvironment.gitState(repoRoot)
        return ["chip": sysctl("machdep.cpu.brand_string") ?? sysctl("hw.model") ?? "unknown",
                "memory_bytes": ProcessInfo.processInfo.physicalMemory,
                "macos": ProcessInfo.processInfo.operatingSystemVersionString,
                "iris_commit": git?.commit ?? "unknown",
                "iris_dirty": git.map { $0.dirty ? "yes" : "no" } ?? "unknown",
                "date": ISO8601DateFormatter().string(from: Date())]
    }
}
