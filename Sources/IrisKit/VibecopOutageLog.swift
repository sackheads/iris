import Foundation
import os

/// #1768: Vibecop's outages, in the unified log, so how long they last and how often a stand-in judges can be measured
/// from the release app. The release app throws stdout away, so a `print` reached no one. A line carries only the event,
/// the stand-in's engine kind and numbers: never the command, a verdict, a model tag or a provider.
enum VibecopOutageLog {
    static let logger = Logger(subsystem: "com.bnaylor.iris", category: "vibecop")

    enum Event: Sendable, Equatable {
        /// The provider failed and nothing stood in, so the call asks the person.
        case asks
        /// A stand-in is about to judge. `loaded`: Iris already held its engine; for Ollama that's a handle, not whether
        /// the daemon still has the model in memory.
        case fellBack(engine: AuxiliaryEngineType, loaded: Bool)
        /// The stand-in gave a decision.
        case standInAnswered(engine: AuxiliaryEngineType, ms: Int)
        /// The stand-in couldn't judge: its engine didn't load, or threw.
        case standInFailed(engine: AuxiliaryEngineType, ms: Int)
        /// The call was cancelled while the stand-in judged: Vibecop's bound ran out, or the person pressed Stop.
        case standInCutOff(engine: AuxiliaryEngineType, ms: Int)
        /// The provider gave a verdict again. `ms`: on the uptime clock, from the outage's first failure.
        case recovered(ms: Int)
    }

    /// A test's view of `record`; nil in production.
    @TaskLocal static var recordEvent: (@Sendable (Event) -> Void)?

    /// The line as logged: built only from the event's name, its engine kind and numbers.
    static func line(_ event: Event) -> String {
        switch event {
        case .asks: "asks"
        case .fellBack(let engine, let loaded): "fell-back engine=\(engine.rawValue) loaded=\(loaded)"
        case .standInAnswered(let engine, let ms): "stand-in-answered engine=\(engine.rawValue) ms=\(ms)"
        case .standInFailed(let engine, let ms): "stand-in-failed engine=\(engine.rawValue) ms=\(ms)"
        case .standInCutOff(let engine, let ms): "stand-in-cut-off engine=\(engine.rawValue) ms=\(ms)"
        case .recovered(let ms): "recovered ms=\(ms)"
        }
    }

    static func record(_ event: Event) {
        if let recordEvent { recordEvent(event); return }
        // Public: `line` holds no text from a call, a model or a provider, only enums and integers.
        logger.notice("vibecop \(line(event), privacy: .public)")
    }

    /// When each provider's current outage began, on the uptime clock (it pauses in sleep, so a night asleep isn't outage).
    private static let began = OSAllocatedUnfairLock(initialState: [String: Double]())

    /// `ref`'s provider failed; the first failure of an outage starts its clock.
    static func failed(ref: String, clock: UptimeClock = .live) {
        let now = clock.now()
        began.withLock { if $0[ref] == nil { $0[ref] = now } }
    }

    /// `ref`'s provider gave a verdict: an outage in progress ends and says how long it lasted.
    static func answered(ref: String, clock: UptimeClock = .live) {
        guard let start = began.withLock({ $0.removeValue(forKey: ref) }) else { return }
        record(.recovered(ms: Int((clock.seconds(since: start) * 1000).rounded())))
    }
}
