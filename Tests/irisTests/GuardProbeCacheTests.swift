import Testing
import Foundation
@testable import IrisKit

/// #1705 step 1: `--guard-probe` records how many prompt tokens each call read from the provider's cache, sums them per
/// context tag, and can space its calls out, so Brian's run can show whether the canary's implicit cache pays.
@Suite("Guard probe cache counts (#1705)")
struct GuardProbeCacheTests {
    /// Answers SAFE and, inside the call, counts `usage` the way the probe's Gemini send does.
    private struct GeminiLike: AuxiliaryInferenceEngine {
        let usage: [String: Int]
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            if let call = GuardProbeFixtures.call { GuardProbeFixtures.recordGeminiUsage(usage.mapValues { $0 as Any }, on: call) }
            return "SAFE"
        }
    }

    private struct Local: AuxiliaryInferenceEngine {
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { "SAFE" }
    }

    @Test("a Gemini call's cachedContentTokenCount reaches the judgement; an absent count is 0")
    func geminiCachedCount() async {
        let hit = await GuardProbeFixtures.judge("hello", engine: GeminiLike(usage: [
            "promptTokenCount": 1_200, "candidatesTokenCount": 3, "cachedContentTokenCount": 1_024]))
        #expect(hit.cached == 1_024 && hit.tokens.input == 1_200 && hit.tokens.output == 3)
        let miss = await GuardProbeFixtures.judge("hello", engine: GeminiLike(usage: ["promptTokenCount": 300, "candidatesTokenCount": 2]))
        #expect(miss.cached == 0, "Gemini leaves the field out when nothing was cached")
    }

    @Test("an engine that reports no cache count leaves it unknown, not 0")
    func localHasNoCount() async {
        let local = await GuardProbeFixtures.judge("hello", engine: Local())
        #expect(local.cached == nil)
    }

    @Test("an Anthropic call's cache reads reach the judgement (dev-3's #1711 review)")
    func anthropicCachedCount() async throws {
        let (session, remove) = MockURLProtocol.scopedSession({ request in
            let body = #"{"content":[{"type":"text","text":"SAFE"}],"stop_reason":"end_turn","usage":{"input_tokens":100,"cache_read_input_tokens":800,"output_tokens":1}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        })
        defer { remove() }
        let engine = GuardProbeFixtures.anthropicEngine(id: "claude-haiku-5-5", session: session) { .direct(apiKey: "sk-ant-test-1", baseURL: "") }
        let judged = await GuardProbeFixtures.judge("hello", engine: engine)
        #expect(judged.cached == 800)
        #expect(judged.tokens.input == 900, "Anthropic's prompt count folds its cache reads in")
    }

    @Test("the summary is one row and one line per context tag, in tag order, with the cached share")
    func tallyReport() {
        var tally = GuardProbeFixtures.CacheTally()
        tally.add(tag: "tool_output_run_command", prompt: 1_000, cached: 0)
        tally.add(tag: "tool_output_run_command", prompt: 1_000, cached: 750)
        tally.add(tag: "message_peer", prompt: 400, cached: 0)
        let report = tally.report(arm: "h", spacing: 300)
        #expect(report.map { $0.row["context_tag"] as? String } == ["message_peer", "tool_output_run_command"])
        let tool = report[1].row
        #expect(tool["calls"] as? Int == 2 && tool["calls_with_cache"] as? Int == 1)
        #expect(tool["prompt_tokens"] as? Int == 2_000 && tool["cached_tokens"] as? Int == 750 && tool["uncached_tokens"] as? Int == 1_250)
        #expect(tool["cached_share"] as? Double == 0.375 && tool["spacing_s"] as? Double == 300 && tool["type"] as? String == "cache-summary")
        #expect(report[1].line == "cache, tool_output_run_command: 2 calls, 1 with cache reads; 750 of 2000 prompt tokens read from cache (37.5%), 1250 uncached")
        #expect(report[0].row["cached_share"] as? Double == 0)
    }

    @Test("--spacing takes seconds, 0 by default; a negative, infinite or non-number value is refused")
    func spacingFlag() throws {
        let base = ["iris", "--guard-probe", "--fixtures", "fx", "--model", "cloud:gemini/gemini-4-hydrogen", "--arm", "a", "--out", "o"]
        let none = try #require(try GuardProbeCLI.parse(base)?.get().fixtures)
        #expect(none.spacing == 0)
        let spaced = try #require(try GuardProbeCLI.parse(base + ["--spacing", "300"])?.get().fixtures)
        #expect(spaced.spacing == 300)
        for bad in ["-1", "inf", "x", ""] {
            guard case .failure = GuardProbeCLI.parse(base + ["--spacing", bad]) else { Issue.record("\(bad) parsed"); continue }
        }
    }
}
