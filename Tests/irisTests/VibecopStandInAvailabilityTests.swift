import Testing
import Foundation
import os
@testable import IrisKit

/// #1697: what says an Ollama or MLX pick can stand in for a routed Vibecop, without stalling the judged call. Ollama's
/// daemon is stood in for by a closure, and MLX's cache by a temporary directory; nothing leaves the process.
@Suite("Vibecop's stand-in: is the local model there (#1697)", .timeLimit(.minutes(1)))
struct VibecopStandInAvailabilityTests {
    private static func tags(_ names: [String]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["models": names.map { ["name": $0] }])
    }

    @Test("a tag is served when /api/tags lists it, or lists a bare name as :latest")
    func tagMatching() {
        #expect(OllamaEngine.tagsList(["gemma4:12b", "llama3:latest"], serves: "gemma4:12b"))
        #expect(OllamaEngine.tagsList(["llama3:latest"], serves: "llama3"))
        #expect(!OllamaEngine.tagsList(["gemma4:12b"], serves: "gemma4:4b"))
        #expect(!OllamaEngine.tagsList(["gemma4:12b"], serves: "gemma4"), "a bare name means :latest, not any tag")
        #expect(!OllamaEngine.tagsList([], serves: "gemma4:12b"))
    }

    @Test("the daemon up and serving the tag says yes; down, or without the tag, says no")
    func servesAnswers() async {
        #expect(await OllamaEngine.serves("gemma4:12b", cache: .init(), tags: { Self.tags(["gemma4:12b"]) }))
        #expect(await !OllamaEngine.serves("gemma4:12b", cache: .init(), tags: { Self.tags(["qwen3:8b"]) }), "the tag isn't pulled")
        #expect(await !OllamaEngine.serves("gemma4:12b", cache: .init(), tags: { nil }), "the daemon isn't running")
    }

    @Test("a daemon that doesn't answer can't hold the judged call past the bound")
    func servesIsBounded() async {
        let start = TestClock.now()
        let served = await OllamaEngine.serves("gemma4:12b", cache: .init(), tags: {
            try? await Task.sleep(for: .seconds(10))
            return Self.tags(["gemma4:12b"])
        })
        #expect(!served)
        #expect(TestClock.seconds(since: start) < OllamaEngine.servesTimeout + 2, "\(TestClock.seconds(since: start)) s")
    }

    @Test("one answer is held for the probe's window, so an outage's calls don't each ask")
    func servesIsHeld() async {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let cache = CloudAuxiliaryEngine.ProviderHealthCache()
        let tags: @Sendable () async -> Data? = { asked.withLock { $0 += 1 }; return Self.tags(["gemma4:12b"]) }
        #expect(await OllamaEngine.serves("gemma4:12b", cache: cache, tags: tags))
        #expect(await OllamaEngine.serves("gemma4:12b", cache: cache, tags: tags))
        #expect(asked.withLock { $0 } == 1)
    }

    @Test("a no is held for the window too, and stays a no (dev-1's #1710 review)")
    func servesHoldsANo() async {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let cache = CloudAuxiliaryEngine.ProviderHealthCache()
        let down: @Sendable () async -> Data? = { asked.withLock { $0 += 1 }; return nil }
        #expect(await !OllamaEngine.serves("gemma4:12b", cache: cache, tags: down))
        #expect(await !OllamaEngine.serves("gemma4:12b", cache: cache, tags: down))
        #expect(asked.withLock { $0 } == 1)
    }

    /// A Hugging Face cache laid out as the hub client writes it: `refs/main` naming a snapshot that holds `files`.
    private func hubCache(_ repo: String, files: [String], ref: Bool = true, shards: [String]? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-hub-\(UUID().uuidString)")
        let repoDir = root.appendingPathComponent("models--" + repo.replacingOccurrences(of: "/", with: "--"))
        let commit = String(repeating: "a", count: 40)
        let snapshot = repoDir.appendingPathComponent("snapshots/\(commit)")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for file in files { FileManager.default.createFile(atPath: snapshot.appendingPathComponent(file).path, contents: Data("x".utf8)) }
        if let shards {
            let map = Dictionary(uniqueKeysWithValues: shards.enumerated().map { ("layer.\($0.offset).weight", $0.element) })
            try JSONSerialization.data(withJSONObject: ["metadata": [:], "weight_map": map])
                .write(to: snapshot.appendingPathComponent("model.safetensors.index.json"))
        }
        if ref {
            try FileManager.default.createDirectory(at: repoDir.appendingPathComponent("refs"), withIntermediateDirectories: true)
            try commit.write(to: repoDir.appendingPathComponent("refs/main"), atomically: true, encoding: .utf8)
        }
        return root
    }

    @Test("an MLX model is downloaded when the cache holds its weights; config files alone, or no snapshot, isn't")
    func mlxCache() async throws {
        let repo = "mlx-community/test-model-4bit"
        let full = try hubCache(repo, files: ["config.json", "tokenizer.json", "model.safetensors"])
        defer { try? FileManager.default.removeItem(at: full) }
        #expect(await MLXEngine.cachedSnapshot(id: repo, cacheDirectory: full) != nil)
        #expect(await MLXEngine.cachedSnapshot(id: "mlx-community/other-model", cacheDirectory: full) == nil)

        let partial = try hubCache(repo, files: ["config.json", "tokenizer.json"])
        defer { try? FileManager.default.removeItem(at: partial) }
        #expect(await MLXEngine.cachedSnapshot(id: repo, cacheDirectory: partial) == nil, "no weights yet")

        let unresolved = try hubCache(repo, files: ["config.json", "model.safetensors"], ref: false)
        defer { try? FileManager.default.removeItem(at: unresolved) }
        #expect(await MLXEngine.cachedSnapshot(id: repo, cacheDirectory: unresolved) == nil, "no ref names a snapshot")
        #expect(await MLXEngine.cachedSnapshot(id: "not a repo id", cacheDirectory: full) == nil)
    }

    @Test("an interrupted download isn't downloaded: a missing shard, or no config.json, falls to the default (dev-2's #1710 review)")
    func mlxCacheIncomplete() async throws {
        let repo = "mlx-community/sharded-model-4bit"
        let shards = ["model-00001-of-00003.safetensors", "model-00002-of-00003.safetensors", "model-00003-of-00003.safetensors"]
        let complete = try hubCache(repo, files: ["config.json"] + shards, shards: shards)
        defer { try? FileManager.default.removeItem(at: complete) }
        #expect(await MLXEngine.cachedSnapshot(id: repo, cacheDirectory: complete) != nil, "every shard the index names")

        let oneShard = try hubCache(repo, files: ["config.json", shards[0]], shards: shards)
        defer { try? FileManager.default.removeItem(at: oneShard) }
        #expect(await MLXEngine.cachedSnapshot(id: repo, cacheDirectory: oneShard) == nil, "one shard of three")

        let noConfig = try hubCache(repo, files: shards, shards: shards)
        defer { try? FileManager.default.removeItem(at: noConfig) }
        #expect(await MLXEngine.cachedSnapshot(id: repo, cacheDirectory: noConfig) == nil, "no config.json")

        let noConfigUnsharded = try hubCache(repo, files: ["model.safetensors"])
        defer { try? FileManager.default.removeItem(at: noConfigUnsharded) }
        #expect(await MLXEngine.cachedSnapshot(id: repo, cacheDirectory: noConfigUnsharded) == nil, "unsharded, no config.json")
    }
}
