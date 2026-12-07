import Foundation
import os

/// #1351: a run that needs no secret says so at launch, and a real Keychain call after that stops it at once instead of
/// raising a dialog. A fresh ad-hoc-signed build asks for every item it reads, and work's `--guard-probe --fixtures`
/// run, which promised to need none, waited 12 hours on one. Runs that need secrets never declare, so they read as
/// before. Declared only by `IrisMain` after parsing, never in a test, since the flag is process-wide (Invariant 7).
enum UnattendedKeychainGate {
    static let message = "this run would read the Keychain; pass --gemini-auth adc (Gemini) or --anthropic-auth vertex (Anthropic, --eval) or run attended"

    private static let declared = OSAllocatedUnfairLock(initialState: false)

    static func declareNoKeychain() { declared.withLock { $0 = true } }

    /// Whether a probe needs no secret: a `--fixtures` arm not on `--gemini-auth key` (a local arm, or Gemini through
    /// application-default credentials), or a probe whose engine, model and tier-2 are all local overrides
    /// (`needsHomeSecrets` false). Anything else may read the home's secrets, so it doesn't declare.
    static func declaresNoKeychain(_ options: GuardProbeCLI.Options) -> Bool {
        if let fixtures = options.fixtures { return fixtures.geminiAuth != "key" }
        if options.compare != nil { return false }
        return options.overridesConfig && !GuardProbeCLI.needsHomeSecrets(options)
    }

    /// Called before every real `SecItem*` call in `KeychainManager`, never on its in-memory store.
    static func checkRealAccess() {
        guard declared.withLock({ $0 }) else { return }
        FileHandle.standardError.write(Data("iris: \(message)\n".utf8))
        // `_exit` through the probe's own exit, not `exit`: a probe that loaded ggml would hit #1007's assert in the
        // static destructors and die with 134 (dev-1's #1461 review).
        exitAfterPossibleGGMLLoad(78)   // EX_CONFIG
    }
}
