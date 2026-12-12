import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXHuggingFace
import HuggingFace
import Tokenizers

public final class MLXEngine: AuxiliaryInferenceEngine, @unchecked Sendable {
    public static let shared = MLXEngine()
    
    private var container: ModelContainer?
    private let lock = NSLock()
    
    /// A guard model only returns a short verdict: the canary's SAFE or MALICIOUS, Vibecop's small JSON
    /// (this engine serves both). Without a cap a tiny or looping model babbled for minutes (309 s and
    /// 406 s measured, #845); `LlamaCPPEngine` stops at the same 128 for both.
    static let maxTokens = 128

    static var generateParameters: GenerateParameters { GenerateParameters(maxTokens: maxTokens) }

    /// Runs one prompt under the given parameters. A test replaces it; the product never does.
    typealias Respond = @Sendable (_ prompt: String, _ parameters: GenerateParameters) async throws -> String
    private let respondOverride: Respond?

    /// Loads only what the Hugging Face cache already holds, never asking the hub (#1697).
    private let cacheOnly: Bool

    /// `shared` is the product's. An eval builds its own so a canary it scores is its alone (#815). Vibecop's stand-in
    /// builds its own too, `cacheOnly`, so it never swaps out the canary's model in `shared` (#1697).
    init(respond: Respond? = nil, cacheOnly: Bool = false) {
        respondOverride = respond
        self.cacheOnly = cacheOnly
    }

    /// The pattern the hub's cache lookup is asked with. It finds a snapshot holding any one match, so `isComplete` checks
    /// the rest.
    static let weightsPattern = ["*.safetensors"]

    /// #1697: `id`'s snapshot when the Hugging Face cache holds it complete (`isComplete`), else nil. It is the cache lookup
    /// a load by `id` falls back to when the hub can't be reached, asked with `localFilesOnly`, so it never touches the
    /// network. `cacheDirectory` nil is the cache a load uses; a test passes its own.
    static func cachedSnapshot(id: String, cacheDirectory: URL? = nil) async -> URL? {
        guard let repo = Repo.ID(rawValue: id) else { return nil }
        let cache = cacheDirectory.map { HubCache(cacheDirectory: $0) } ?? .default
        guard let snapshot = try? await HubClient(cache: cache).downloadSnapshot(of: repo, revision: "main", matching: weightsPattern,
                                                                                 localFilesOnly: true) else { return nil }
        return isComplete(snapshot) ? snapshot : nil
    }

    /// Whether a cached snapshot can load: its `config.json`, and every shard its `model.safetensors.index.json` names. An
    /// unsharded model has no index, and its one weights file is what the lookup found. The hub's local lookup takes any one weights file, so an interrupted download
    /// passed, failed to load, and asked on every call of an outage instead of falling to the default (dev-2's #1710 review).
    static func isComplete(_ snapshot: URL) -> Bool {
        let fm = FileManager.default
        func has(_ name: String) -> Bool { fm.fileExists(atPath: snapshot.appendingPathComponent(name).path) }
        guard has("config.json") else { return false }
        let index = snapshot.appendingPathComponent("model.safetensors.index.json")
        guard let data = try? Data(contentsOf: index) else { return true }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let map = json["weight_map"] as? [String: String], !map.isEmpty else { return false }
        return Set(map.values).allSatisfy(has)
    }

    func loadModel(config: AuxiliaryModelConfig) async throws {
        let modelId = config.modelPathOrName
        let configuration: ModelConfiguration
        if cacheOnly {
            // The stand-in judges while a provider is down, which can mean the network is: a load by id asks the hub first.
            guard let snapshot = await Self.cachedSnapshot(id: modelId) else {
                throw NSError(domain: "MLXEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(modelId) isn't downloaded"])
            }
            configuration = ModelConfiguration(directory: snapshot)
        } else {
            configuration = ModelConfiguration(id: modelId)
        }
        let loadedContainer = try await #huggingFaceLoadModelContainer(
            configuration: configuration
        )
        lock.withLock {
            self.container = loadedContainer
        }
    }
    
    func unloadModel() async {
        lock.withLock {
            self.container = nil
        }
    }
    
    func generate(prompt: String, jsonSchema: String?) async throws -> String {
        if let respondOverride { return try await respondOverride(prompt, Self.generateParameters) }
        let currentContainer = lock.withLock { self.container }
        guard let container = currentContainer else {
            throw NSError(domain: "MLXEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Model not loaded"])
        }
        
        // ChatSession handles chat formatting, memory, and generation
        let session = ChatSession(container, generateParameters: Self.generateParameters)
        return try await session.respond(to: prompt)
    }
}
