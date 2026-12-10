import Testing
import SwiftUI
import Foundation
@testable import IrisKit

/// #1663: a Settings field's draft is saved on Return, focus loss and the section going away, and a draft that differs
/// from the saved value says so. The owner pasted a gateway URL, moved on, and the status said "No gateway URL."
@MainActor
@Suite("Settings fields save a draft without Return, and say when one isn't saved (#1663)", .serialized)
struct CommitOnBlurTests {
    private static func isolated() -> (ConfigManager, KeychainManager, () -> Void) {
        let name = "iris-1663-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        let keychain = KeychainManager(serviceSuffix: ".a2a-test-\(UUID().uuidString)")
        let config = ConfigManager(store: store)
        return (config, keychain, {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
            keychain.deleteSecrets(service: KeychainManager.a2aGatewayService)
        })
    }

    @Test("a committed URL is saved trimmed and the status reads the saved value; a non-https one names the https rule")
    func commitURL() {
        let (config, keychain, done) = Self.isolated(); defer { done() }
        #expect(A2AConfig.status(config: config, keychain: keychain) == "No gateway URL.")
        let status = A2AGatewaySection.commitURL("  https://gateway.test/base \n", config: config, keychain: keychain)
        #expect(config.a2aGatewayBaseURL == "https://gateway.test/base")
        #expect(status == "No gateway token.", "the URL counts once saved")
        let bad = A2AGatewaySection.commitURL("http://gateway.test", config: config, keychain: keychain)
        #expect(config.a2aGatewayBaseURL == "http://gateway.test")
        #expect(bad == "The gateway URL must be https://host[:port][/path], with no user, query or fragment.")
    }

    @Test("a draft that differs from the saved value is marked unsaved; one that matches, spaces aside, isn't")
    func unsavedNote() {
        #expect(UnsavedDraft.note(draft: "https://gateway.test", saved: "") != nil)
        #expect(UnsavedDraft.note(draft: "https://gateway.test", saved: "https://old.test") != nil)
        #expect(UnsavedDraft.note(draft: " https://gateway.test ", saved: "https://gateway.test") == nil)
        #expect(UnsavedDraft.note(draft: "", saved: "") == nil)
        // The minder's #1671 pass: a typed token that isn't saved says so; an empty field doesn't.
        #expect(UnsavedDraft.tokenNote("tok-1") == "Not saved yet: press Return or Save Token.")
        #expect(UnsavedDraft.tokenNote("") == nil)
        // #1679: the GitHub token's note names that section's own button.
        #expect(UnsavedDraft.tokenNote("ghp_x", button: "Save token") == "Not saved yet: press Return or Save token.")
    }

    @Observable final class Probe {
        var shown = true
        var commits = 0
        var text = "https://gateway.test"
    }

    private struct Field: View {
        let probe: Probe
        var body: some View {
            VStack {
                if probe.shown { TextField("URL", text: Bindable(probe).text).commitsOnBlur { probe.commits += 1 } }
            }
        }
    }

    @Test("a field that goes away saves its draft")
    func disappearCommits() {
        let probe = Probe()
        let host = ViewHost { Field(probe: probe) }
        _ = host.snapshot()
        #expect(probe.commits == 0)
        probe.shown = false
        _ = host.snapshot()
        #expect(probe.commits == 1, "removed: saved once")
    }

    /// Focus loss needs a key window, which a test can't have without taking the screen; the wiring is pinned in the source.
    @Test("the URL saves on blur; the principal on Return only, since peers pinned it; the modifier commits on Return, focus loss and disappear")
    func wiring() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/IrisKit")
        let read = { (f: String) in try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8) }
        let gateway = try read("A2AGatewaySection.swift"), identity = try read("A2AIdentitySection.swift"), modifier = try read("CommitOnBlur.swift")
        #expect(gateway.contains(".commitsOnBlur { commitURL() }") && !gateway.contains(".onSubmit { commitURL() }"))
        #expect(gateway.contains("UnsavedDraft.tokenNote(tokenDraft)"), "the token field shows its unsaved note")
        // #1679: the GitHub token field shows it too, naming a button that exists in that section.
        let github = try read("GitHubSettingsSection.swift")
        #expect(github.contains("UnsavedDraft.tokenNote(tokenDraft, button: \"Save token\")"), "the GitHub token field shows its unsaved note")
        #expect(github.contains("Button(\"Save token\""), "the button the note names is that section's own")
        #expect(identity.contains(".onSubmit { commitPrincipal() }") && !identity.contains(".commitsOnBlur { commitPrincipal() }"),
                "a half-typed principal is never saved by leaving the field (dev-3's review)")
        #expect(UnsavedDraft.principalNote("iri", saved: "iris").contains("press Return to sign as iri"))
        // The minder's #1671 pass: a principal pasted with a trailing space or line break is accepted, trimmed.
        #expect(A2AIdentitySection.committablePrincipal("iris-dev \n") == "iris-dev")
        #expect(A2AIdentitySection.committablePrincipal(" iris") == "iris")
        #expect(A2AIdentitySection.committablePrincipal("iris--dev ") == nil, "trimming never makes a bad name pass")
        #expect(modifier.contains(".onSubmit(commit)") && modifier.contains("if !now { commit() }") && modifier.contains(".onDisappear(perform: commit)"))
    }
}
