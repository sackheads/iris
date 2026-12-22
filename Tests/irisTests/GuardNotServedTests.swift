import Testing
import Foundation
@testable import IrisKit

/// #1610: when the provider doesn't serve the cloud canary's easy-tier model, the guard still fails closed, but
/// the light and the notice say what's wrong and which setting fixes it, instead of the provider's raw error.
@MainActor
@Suite("Guard health: a model the provider doesn't serve (#1610)", .timeLimit(.minutes(1)))
struct GuardNotServedTests {
    private struct PassingTier2: CoreMLModelProtocol {
        func evaluate(text: String) async throws -> Double { 0 }
        func tokenCount(_ text: String) -> Int { max(1, text.utf8.count / 4) }
    }

    /// The easy tier on Anthropic, answering `status` with `body`, and no model of the canary's own.
    private func engine(status: Int, body: String, provider: String = "Anthropic") -> CloudAuxiliaryEngine {
        var cloud = CloudAuxiliaryEngine()
        cloud.role = CloudAuxiliaryEngine.canaryRole
        cloud.model = { nil }
        cloud.easyModel = { "claude-haiku-5-5" }
        cloud.vertexProject = { "my-proj" }
        cloud.send = { _, _ in throw APIError.http(provider: provider, statusCode: status, body: Data(body.utf8)) }
        cloud.notice = { _ in }
        return cloud
    }

    private let notFound = #"{"error":{"type":"not_found_error","message":"Publisher model claude-haiku-5-5 not found."}}"#

    /// One guarded text through tier 3 with `cloud` as the canary, recorded into `health`.
    private func guarded(_ cloud: CloudAuxiliaryEngine, _ health: GuardTierHealth) async -> (outcome: InjectionGuard.GuardOutcome, cacheable: Bool) {
        await GuardTierHealth.$scoped.withValue(health) {
            await AuxiliaryModelManager.$scopedEngines.withValue([CloudAuxiliaryEngine.canaryRole: cloud]) {
                await CoreMLEvaluator.$scopedModel.withValue(.init(PassingTier2())) {
                    await InjectionGuard.classifyUntrustedDetailed("Build complete. \(UUID().uuidString)",
                                                                   contextTag: "tool_output_run_command",
                                                                   maxTier: .tier3_canary, protectionEnabled: true)
                }
            }
        }
    }

    @Test("the engine says a 404 or a not-found 400 on the easy tier is a model not served; a 500 stays the provider's error")
    func classifier() async {
        for (status, body) in [(404, notFound), (400, #"{"error":{"message":"model claude-haiku-5-5 does not exist"}}"#)] {
            await #expect(throws: CloudAuxiliaryEngine.ModelNotServed(provider: "Anthropic", model: "claude-haiku-5-5",
                                                                      detail: APIError.http(provider: "Anthropic", statusCode: status, body: Data(body.utf8)).message)) {
                _ = try await engine(status: status, body: body).generate(prompt: "p", jsonSchema: nil)
            }
        }
        await #expect(throws: APIError.self) {
            _ = try await engine(status: 500, body: #"{"error":{"message":"internal"}}"#).generate(prompt: "p", jsonSchema: nil)
        }
        await #expect(throws: APIError.self, "a 400 that isn't about the model is the provider's error") {
            _ = try await engine(status: 400, body: #"{"error":{"message":"max_tokens: too large"}}"#).generate(prompt: "p", jsonSchema: nil)
        }
    }

    @Test("through the guard, a 404 still blocks, uncached, and the light names the model and the provider")
    func notServedThroughTheGuard() async {
        let health = GuardTierHealth()
        let verdict = await guarded(engine(status: 404, body: notFound), health)
        guard case .blocked = verdict.outcome else { Issue.record("not blocked: \(verdict.outcome)"); return }
        #expect(!verdict.cacheable, "a failure is never cached, as before")
        #expect(health.tier3Failure == "model not served by this provider (Anthropic, claude-haiku-5-5)")
    }

    @Test("through the guard, a 500 blocks the same way and keeps the generic reason")
    func otherFailureKeepsTheGenericReason() async {
        let health = GuardTierHealth()
        let verdict = await guarded(engine(status: 500, body: #"{"error":{"message":"internal"}}"#), health)
        guard case .blocked = verdict.outcome else { Issue.record("not blocked: \(verdict.outcome)"); return }
        #expect(!verdict.cacheable)
        let reason = health.tier3Failure ?? ""
        #expect(reason.contains("HTTP 500") && !reason.contains("not served"), "\(reason)")
    }

    @Test("the notice names the model, the provider and the setting, and offers no off-switch; announced once, after a second failure")
    func notice() {
        let health = GuardTierHealth()
        var said: [String] = []
        health.announce = { said.append($0); return true }
        let notServed = CloudAuxiliaryEngine.ModelNotServed(provider: "Anthropic", model: "claude-haiku-5-5", detail: "not found")
        health.recordTier3NotServed(notServed, engine: "cloud")
        #expect(said.isEmpty, "a remote engine waits for a second failure, as any remote failure does")
        health.recordTier3NotServed(notServed, engine: "cloud")
        health.recordTier3NotServed(notServed, engine: "cloud")
        #expect(said.count == 1)
        let text = said.first ?? ""
        #expect(text.contains("claude-haiku-5-5") && text.contains("Anthropic answered that it doesn't have it"))
        #expect(text.contains("project or location"), "a 404 can also be a wrong project or location, so it doesn't blame the model alone")
        #expect(text.contains("Easy Subagent Model") && text.contains("Tier 3: Canary Probe"))
        #expect(!text.contains("turn off"), "the fix is a model, not less protection")
        health.clearTier3()
        #expect(health.tier3Failure == nil)
    }

    @Test("a library's own canary records the reason beside the libraries, not on the global light")
    func libraryRole() {
        let health = GuardTierHealth()
        health.recordTier3NotServed(.init(provider: "Anthropic", model: "claude-haiku-5-5", detail: "x"), engine: "cloud", role: "library")
        #expect(health.libraryCanaryFailure == "model not served by this provider (Anthropic, claude-haiku-5-5)")
        #expect(health.tier3Failure == nil)
    }

    // MARK: #1622, Claude on Vertex AI

    private let vertex = AnthropicTransport.vertex(project: "p", location: "global", accessToken: "t").providerLabel

    @Test("on Vertex AI a 403 is a model not served too, since a Claude model not enabled in Model Garden answers 403, unless its reason is the project's; on the direct API it stays the provider's error")
    func vertexForbidden() async {
        let body = #"{"error":{"code":403,"message":"Permission denied","status":"PERMISSION_DENIED"}}"#
        await #expect(throws: CloudAuxiliaryEngine.ModelNotServed(provider: vertex, model: "claude-haiku-5-5",
                                                                  detail: APIError.http(provider: vertex, statusCode: 403, body: Data(body.utf8)).message,
                                                                  forbidden: true, project: "my-proj")) {
            _ = try await engine(status: 403, body: body, provider: vertex).generate(prompt: "p", jsonSchema: nil)
        }
        await #expect(throws: APIError.self, "a 403 from the direct API is the provider's error") {
            _ = try await engine(status: 403, body: body).generate(prompt: "p", jsonSchema: nil)
        }
        // A Vertex 403 whose reason is the project's, not the model's, stays the provider's error (dev-3's review).
        for reason in ["SERVICE_DISABLED", "BILLING_DISABLED"] {
            let project = #"{"error":{"code":403,"message":"Vertex AI API has not been used in project p before or it is disabled.","status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":""# + reason + #""}]}}"#
            await #expect(throws: APIError.self, "\(reason) is about the project, not the model") {
                _ = try await engine(status: 403, body: project, provider: vertex).generate(prompt: "p", jsonSchema: nil)
            }
        }
    }

    @Test("the notice on Vertex AI names Model Garden and the Vertex AI User role, keeping the project-or-location hedge; the direct API's names neither")
    func vertexNotice() {
        let onVertex = GuardTierHealth.notServedNotice(.init(provider: vertex, model: "claude-haiku-5-5", detail: "x"))
        #expect(onVertex.contains("Model Garden") && onVertex.contains("Vertex AI User role"), "\(onVertex)")
        #expect(onVertex.contains("project or location"))
        #expect(onVertex.contains("may need enabling in Model Garden for your Vertex AI project, or may not be available in this region or project yet; try another location or wait."),
                "\(onVertex)")
        let direct = GuardTierHealth.notServedNotice(.init(provider: "Anthropic", model: "claude-haiku-5-5", detail: "x"))
        #expect(!direct.contains("Model Garden") && !direct.contains("Vertex AI User"), "\(direct)")
        #expect(direct.contains("project or location"))
    }

    @Test("a Vertex 403 leads with the fix (Model Garden for the named project, the Vertex AI User role for the ADC account) before another model, and the light says not enabled or not allowed")
    func vertexForbiddenNotice() {
        let refused = CloudAuxiliaryEngine.ModelNotServed(provider: vertex, model: "claude-haiku-5-5", detail: "Permission denied",
                                                          forbidden: true, project: "my-proj")
        let text = GuardTierHealth.notServedNotice(refused)
        #expect(text.contains("refused it for project my-proj (a 403)"), "\(text)")
        #expect(text.contains("Vertex AI → Model Garden for project my-proj") && text.contains("gcloud application-default account")
                && text.contains("roles/aiplatform.user"))
        let garden = text.range(of: "Model Garden")!.lowerBound, other = text.range(of: "Easy Subagent Model")!.lowerBound
        #expect(garden < other, "enabling the model comes before switching models")
        #expect(GuardTierHealth.notServedReason(refused) == "model not enabled or not allowed on Vertex AI (\(vertex), claude-haiku-5-5)")
        // A Vertex 404 names the project too; with no project known it says so rather than guessing one.
        let missing = GuardTierHealth.notServedNotice(.init(provider: vertex, model: "m", detail: "x", project: "my-proj"))
        #expect(missing.contains("may need enabling in Model Garden for project my-proj"))
        #expect(GuardTierHealth.notServedNotice(.init(provider: vertex, model: "m", detail: "x")).contains("your Vertex AI project"))
    }
}
