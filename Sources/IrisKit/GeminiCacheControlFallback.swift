import Foundation

/// #1705 (dev-2's review): Google documents `cacheControl` for `generateContent` and says it can be sent "ahead of time",
/// but no Iris build has sent it live. If an endpoint answers it with a 400 that names the field, the one-shot call is sent
/// again without it, and that endpoint isn't sent it again in this process. A refusal costs the call the 1.25x write rate,
/// never the call itself: a guard, Vibecop or fleet-judge call that 400ed would otherwise block or hold every check.
enum GeminiCacheControlFallback {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var refusedKeys = Set<String>()

    /// Whether `key` (`GeminiThinkingFallback.endpointKey`) has refused the field in this process.
    static func refused(key: String) -> Bool { lock.withLock { refusedKeys.contains(key) } }

    /// A 400 whose message or body names the field: Gemini's "Unknown name \"cacheControl\"". The text can't choose
    /// anything worse than going without the opt-out.
    static func isFieldRefusal(_ error: Error) -> Bool {
        guard let api = error as? APIError, api.statusCode == 400 else { return false }
        let said = (api.message + " " + (api.detail ?? "")).lowercased()
        return said.contains("cachecontrol") || said.contains("cache_control")
    }

    /// Sends with the field when `oneShot`, and once more without it after a refusal that names it.
    static func run<T>(key: String, oneShot: Bool, send: (Bool) async throws -> T) async throws -> T {
        guard oneShot else { return try await send(false) }
        do {
            return try await send(true)
        } catch where isFieldRefusal(error) {
            lock.withLock { _ = refusedKeys.insert(key) }
            return try await send(false)
        }
    }

    /// Tests only: forget refusals, so one test's endpoint doesn't decide another's.
    static func forgetForTesting(key: String) { lock.withLock { _ = refusedKeys.remove(key) } }
}
