import Foundation
import Testing
@testable import IrisKit

/// #1871: a lapsed Google ADC login is a credentials failure, typed, so the guard on its own provider falls back to the
/// local guard with the credentials notice (#1668) instead of blocking every text.
@Suite("No ADC token, typed by its cause (#1871)")
struct ADCFailureTests {
    @Test("the token endpoint's answer: a token, a refused sign-in, or nothing said about it")
    func refreshOutcome() {
        let ok = Data(#"{"access_token":"ya29.x","expires_in":1200}"#.utf8)
        #expect(ADCCredentialManager.refreshOutcome(status: 200, body: ok) == .token(.init(token: "ya29.x", expiresIn: 1200)))
        let grant = Data(#"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#.utf8)
        #expect(ADCCredentialManager.refreshOutcome(status: 400, body: grant) == .refused)
        #expect(ADCCredentialManager.refreshOutcome(status: 401, body: Data()) == .refused)
        #expect(ADCCredentialManager.refreshOutcome(status: 403, body: Data()) == .refused)
        for status in [408, 429, 503] {
            #expect(ADCCredentialManager.refreshOutcome(status: status, body: Data()) == .unreachable(URLError(.badServerResponse)),
                    "\(status): a throttle or outage isn't a refused sign-in (dev-1)")
        }
        #expect(ADCCredentialManager.refreshOutcome(status: 200, body: Data("{}".utf8)) == .unreachable(URLError(.cannotParseResponse)))
    }

    @Test("what's thrown: a missing or refused sign-in says how to log in again; an unreachable endpoint is its URLError")
    func noToken() throws {
        let missing = try #require(ADCCredentialManager.noToken(after: .noFile) as? APIError)
        #expect(missing.adcFailure == .noCredentials)
        #expect(missing.message.hasPrefix("Application Default Credentials (ADC) token not found."), "the old headline, kept")
        let refused = try #require(ADCCredentialManager.noToken(after: .refused) as? APIError)
        #expect(refused.adcFailure == .refreshRefused)
        #expect(refused.message.contains("expired or was revoked") && refused.message.contains("gcloud auth application-default login"))
        #expect(ADCCredentialManager.noToken(after: .unreachable(URLError(.timedOut))) as? URLError == URLError(.timedOut))
    }

    @Test("the health probe, its fixed text refused for a lapsed login too, says credentials")
    func probeSaysCredentials() async {
        for error in [ADCCredentialManager.noToken(after: .noFile), ADCCredentialManager.noToken(after: .refused)] {
            let probe = CloudAuxiliaryEngine.healthProbe { _, _ in throw error }
            #expect(await probe(nil) == .credentials, "\(error)")
        }
        let down = CloudAuxiliaryEngine.healthProbe { _, _ in throw ADCCredentialManager.noToken(after: .unreachable(URLError(.notConnectedToInternet))) }
        #expect(await down(nil) == .down)
    }
}
