import Testing
import Foundation
@testable import IrisKit

/// #1644: Ollama answers a pull with 200 and reports a failure inside the stream, so only a `success` status means the
/// model arrived. Before this, an error line or a stream cut short was shown as done.
@Suite("Ollama pull stream: an error inside it is a failure (#1644)")
struct OllamaPullStreamTests {
    private func read(_ lines: [String]) async throws -> [String] {
        let progress = Locked<[String]>([])
        let stream = AsyncStream<String> { c in
            for line in lines { c.yield(line) }
            c.finish()
        }
        try await OllamaEngine.readPullStream(stream) { status in progress.mutate { $0.append(status) } }
        return progress.value
    }

    @Test("a normal pull ends in success, with each status reported")
    func success() async throws {
        let seen = try await read([#"{"status":"pulling manifest"}"#, #"{"status":"downloading","completed":10,"total":100}"#,
                                   #"{"status":"verifying sha256 digest"}"#, #"{"status":"success"}"#])
        #expect(seen == ["pulling manifest", "downloading", "verifying sha256 digest", "success"])
    }

    @Test("an error line mid-stream throws Ollama's own words, and nothing after it is read")
    func errorMidStream() async {
        await #expect(throws: OllamaEngine.PullFailed(message: "write /models/blobs: no space left on device")) {
            _ = try await read([#"{"status":"pulling manifest"}"#, #"{"error":"write /models/blobs: no space left on device"}"#,
                                #"{"status":"success"}"#])
        }
    }

    @Test("an error as the last line throws")
    func errorLast() async {
        await #expect(throws: OllamaEngine.PullFailed(message: "pull model manifest: file does not exist")) {
            _ = try await read([#"{"status":"pulling manifest"}"#, #"{"error":"pull model manifest: file does not exist"}"#])
        }
    }

    @Test("a stream that ends before a success status throws")
    func endsEarly() async {
        await #expect(throws: OllamaEngine.PullFailed.self) {
            _ = try await read([#"{"status":"pulling manifest"}"#, #"{"status":"downloading","completed":10,"total":100}"#])
        }
        await #expect(throws: OllamaEngine.PullFailed.self) { _ = try await read([]) }
    }

    @Test("the failure says what Ollama said")
    func message() {
        #expect(OllamaEngine.PullFailed(message: "file does not exist").localizedDescription
                == "Ollama couldn't pull the model: file does not exist")
    }
}
