import Foundation

/// #931 A3: files over A2A. Outbound, the owner's `/a2a ask <peer> --file <path>` sends one file: inline when it's at
/// most 128 KiB, else uploaded to the gateway's object store under the task id Iris minted for the send (romar §5).
/// Inbound, a peer's file in its answer is reassembled from its signed chunks, or downloaded by its signed `uri` and
/// checked against its signed SHA-256, then stored in the exchange as outside text, shown only as its
/// `iris-artifact://` link (planner's A3 rulings).
enum A2AFileTransfer {
    /// The one boundary between an inline part and the object store (romar §5): 128 KiB decoded.
    static let inlineLimit = 128 * 1024
    /// One file, either way, and every file of one answer together (romar §5.2's object cap).
    static let maxFileBytes = 64 * 1024 * 1024
    /// Chunks of one file: the cap's worth of full 128 KiB chunks.
    static let maxChunks = maxFileBytes / inlineLimit
    /// Files in one answer, as many as one send may attach (dev-1: an empty file costs no bytes, so bytes alone don't
    /// bound how many stores, refs and lines an answer makes).
    static let maxFiles = ArtifactLimits.perSend

    // MARK: Outbound

    /// Why a path isn't sent. Each is decided on the resolved path, every symlink followed, so a link can't carry one
    /// of these past the check (planner).
    enum PathRefusal: Error, Equatable, LocalizedError {
        case secretShaped(String)
        case irisHome(String)
        case keychains(String)
        case notAFile(String)
        case tooLarge(String, Int)
        case unreadable(String)
        case notAbsolute(String)

        var errorDescription: String? {
            switch self {
            case .notAbsolute(let path): "Not sent: \(path) isn't a full path; give one starting with / or ~/."
            case .secretShaped(let path): "Not sent: \(path) looks like a credential or a private file (a dot-folder, ~/Library, a key's name)."
            case .irisHome(let path): "Not sent: \(path) is in Iris's own home, which isn't sent to peers."
            case .keychains(let path): "Not sent: \(path) is in a Keychains folder."
            case .notAFile(let path): "Not sent: \(path) isn't a file."
            case .tooLarge(let path, let size):
                "Not sent: \(path) is \(ArtifactError.size(Int64(size))), over the \(ArtifactError.size(Int64(maxFileBytes))) a peer can be sent."
            case .unreadable(let path): "Not sent: \(path) couldn't be read."
            }
        }
    }

    /// The file the owner named, read, or why not. `homes` are Iris's own homes (the injected one, this build's and the
    /// release app's); `home` is the user's home folder, where `~` points.
    static func readOwnersFile(_ raw: String, homes: [IrisPaths], home: String = NSHomeDirectory()) -> Result<(url: URL, data: Data), PathRefusal> {
        var spelled = raw
        if spelled == "~" || spelled.hasPrefix("~/") { spelled = home + spelled.dropFirst(1) }
        // A typed command has no working directory of its own; the process's would be an accident.
        guard spelled.hasPrefix("/") else { return .failure(.notAbsolute(raw)) }
        let resolved = IrisPaths.canonicalPath(spelled)
        if resolved.lowercased().contains("/library/keychains") { return .failure(.keychains(raw)) }
        for paths in homes {
            let root = IrisPaths.canonicalPath(paths.root.path)
            if resolved == root || resolved.hasPrefix(root + "/") { return .failure(.irisHome(raw)) }
        }
        if SecretReadShape.asks(path: resolved, cwd: nil, workspace: nil, home: home) { return .failure(.secretShaped(raw)) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .failure(.notAFile(raw))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: resolved)[.size] as? Int) ?? 0
        guard size <= maxFileBytes else { return .failure(.tooLarge(raw, size)) }
        guard let data = FileManager.default.contents(atPath: resolved) else { return .failure(.unreadable(raw)) }
        guard data.count <= maxFileBytes else { return .failure(.tooLarge(raw, data.count)) }
        return .success((URL(fileURLWithPath: resolved), data))
    }

    /// The signed part that carries `data`: inline at or under `inlineLimit`, else uploaded under `taskId` and named by
    /// its `uri`. Either way the part carries the file's SHA-256, inside what Iris signs.
    static func outboundPart(_ data: Data, name: String, taskId: String,
                             upload: @Sendable (String, Data) async throws -> A2ATransport.StoredObject) async throws -> A2APart {
        let sha = ArtifactStore.sha256(data)
        let mime = ArtifactStore.mimeType(forName: name)
        if data.count <= inlineLimit {
            return .file(.init(name: name, mimeType: mime, bytes: data.base64EncodedString(), sha256: sha))
        }
        let stored = try await upload(taskId, data)
        return .file(.init(name: name, mimeType: mime, uri: stored.uri, sha256: sha))
    }

    // MARK: Inbound

    /// A peer's whole file, reassembled or downloaded and checked; not yet stored.
    struct Received: Sendable, Equatable {
        let artifactId: String
        /// The peer's name for it, made safe to show and to store as a name: its last path component, at most 200
        /// characters, no control characters.
        let name: String
        let data: Data
    }

    /// Why a peer's file was not kept. Nothing of it is stored.
    enum ReceiveError: Error, Equatable, LocalizedError {
        case incomplete(artifactId: String, why: String)
        case tooLarge(artifactId: String)
        case digestMismatch(artifactId: String)
        case unreadable(artifactId: String, why: String)
        case tooManyFiles(artifactId: String)

        /// Each ends the answer: Iris stops reading it (files already stored stay, each shown with its own line).
        var errorDescription: String? {
            switch self {
            case .incomplete(let id, let why): "The peer's file \(A2AError.shown(id)) arrived incomplete (\(why)), so none of it was kept and Iris stopped reading the answer."
            case .tooLarge(let id):
                "The peer's file \(A2AError.shown(id)) passed the \(ArtifactError.size(Int64(maxFileBytes))) or \(maxChunks)-chunk limit for an answer, so none of it was kept and Iris stopped reading the answer."
            case .digestMismatch(let id): "The peer's file \(A2AError.shown(id)) doesn't match the SHA-256 it signed, so none of it was kept and Iris stopped reading the answer."
            case .unreadable(let id, let why): "The peer's file \(A2AError.shown(id)) couldn't be read (\(why)), so none of it was kept and Iris stopped reading the answer."
            case .tooManyFiles(let id): "The peer's file \(A2AError.shown(id)) is past the \(maxFiles) files an answer may carry, so Iris stopped reading the answer."
            }
        }
    }

    /// Rebuilds the files of one answer from its verified `artifact-update` frames (planner's A3 rulings). An artifact
    /// with a file part starts with `append` false, continues with `append` true, and ends with `lastChunk`, strictly in
    /// that order: a continuation with no start, a second start, a chunk after the last, or an answer that ends before
    /// the last (`finish`) each throw `incomplete`, nothing of that file is kept, and the answer ends there. One answer
    /// carries at most `maxFiles` files, and an artifact carries one file part. A frame with neither `append` nor
    /// `lastChunk` is a whole file in one frame, as A2A sends an unchunked artifact; one with `append` false and no
    /// `lastChunk` is a start, so it's refused when the answer ends without its last chunk. When the peer signed a SHA-256 the
    /// whole file is checked against it; without one, inline chunks carry no whole-file integrity beyond each frame's
    /// own signature. A part named by `uri` must carry its signed SHA-256 and is downloaded and checked whole.
    struct Assembler {
        private struct Open {
            var name: String
            var data = Data()
            var chunks = 0
            var sha256: String?
        }

        private var open: [String: Open] = [:]
        private var finished: Set<String> = []
        private var total = 0

        /// The files `update` completes, or none while one is still arriving. Text and data parts aren't its business.
        mutating func feed(_ update: A2AArtifactUpdate,
                           download: @Sendable (String, String) async throws -> Data) async throws -> [Received] {
            let id = update.artifact.artifactId
            let files = update.artifact.parts.compactMap { part -> A2APart.File? in
                if case .file(let file) = part { return file } else { return nil }
            }
            guard !files.isEmpty else { return [] }
            if finished.contains(id) { throw ReceiveError.incomplete(artifactId: id, why: "a chunk after its last") }
            // One file per artifact, so a frame's parts can't be joined under one name (dev-1).
            guard files.count == 1 else { throw ReceiveError.unreadable(artifactId: id, why: "several files in one artifact") }
            if open[id] == nil, finished.count + open.count >= maxFiles { throw ReceiveError.tooManyFiles(artifactId: id) }
            let name = Self.safeName(files.first?.name ?? update.artifact.name, fallback: id)

            if let byURI = files.first(where: { $0.uri != nil }) {
                // An object is a whole file: one part, in one frame that's neither a continuation nor half of a chunked one.
                guard update.append != true, open[id] == nil, let uri = byURI.uri else {
                    throw ReceiveError.incomplete(artifactId: id, why: "a stored object mixed with chunks")
                }
                guard let sha = byURI.sha256, A2ATransport.isSHA256(sha) else {
                    throw ReceiveError.unreadable(artifactId: id, why: "its uri part carries no signed SHA-256")
                }
                let data: Data
                do { data = try await download(uri, sha) }
                catch { throw ReceiveError.unreadable(artifactId: id, why: (error as? LocalizedError)?.errorDescription ?? A2AError.shown("\(error)")) }
                guard ArtifactStore.sha256(data) == sha else { throw ReceiveError.digestMismatch(artifactId: id) }
                try count(data.count, id: id)
                finished.insert(id)
                return [Received(artifactId: id, name: name, data: data)]
            }

            let isStart = update.append != true
            let isWhole = update.append == nil && update.lastChunk == nil
            var file: Open
            if isStart {
                if open[id] != nil { throw ReceiveError.incomplete(artifactId: id, why: "a second start") }
                file = Open(name: name)
            } else {
                guard let existing = open[id] else { throw ReceiveError.incomplete(artifactId: id, why: "a continuation with no start") }
                file = existing
            }
            for part in files {
                guard let base64 = part.bytes, let bytes = Data(base64Encoded: base64) else {
                    throw ReceiveError.unreadable(artifactId: id, why: "a chunk that isn't base64")
                }
                file.chunks += 1
                guard file.chunks <= maxChunks else { throw ReceiveError.tooLarge(artifactId: id) }
                try count(bytes.count, id: id)
                file.data.append(bytes)
                if let sha = part.sha256 {
                    if let earlier = file.sha256, earlier != sha { throw ReceiveError.digestMismatch(artifactId: id) }
                    file.sha256 = sha
                }
            }
            guard update.lastChunk == true || isWhole else {
                open[id] = file
                return []
            }
            open[id] = nil
            finished.insert(id)
            if let sha = file.sha256, ArtifactStore.sha256(file.data) != sha { throw ReceiveError.digestMismatch(artifactId: id) }
            return [Received(artifactId: id, name: file.name, data: file.data)]
        }

        /// The answer ended: a file still arriving is incomplete.
        func finish() throws {
            if let id = open.keys.sorted().first { throw ReceiveError.incomplete(artifactId: id, why: "the answer ended before its last chunk") }
        }

        private mutating func count(_ bytes: Int, id: String) throws {
            total += bytes
            guard total <= maxFileBytes else { throw ReceiveError.tooLarge(artifactId: id) }
        }

        static func safeName(_ raw: String?, fallback: String) -> String {
            let last = (raw ?? "").split(separator: "/").last.map(String.init) ?? ""
            let shown = A2AError.shown(last).trimmingCharacters(in: .whitespaces)
            return shown.isEmpty || shown == "." || shown == ".." ? A2AError.shown(fallback) : shown
        }
    }

    /// Keeps a received file in the exchange, referenced by `conversationId` so the owner can open it there, and marked
    /// by its origin as a peer's: a read of it, by its link or its path, is outside text (#925).
    static func store(_ file: Received, peer: String, taskId: String, conversationId: UUID, paths: IrisPaths,
                      ledger: ArtifactLedger, capBytes: Int64) throws -> ArtifactSidecar {
        let side = try ArtifactStore(paths: paths).put(file.data, name: file.name, sender: nil,
                                                       origin: origin(peer: peer, taskId: taskId), capBytes: capBytes)
        try ledger.insert(sha: side.sha256, conversationId: conversationId, msgId: "a2a:\(taskId):\(file.artifactId)",
                          sent: false, bytes: file.data.count, name: file.name)
        return side
    }

    static func origin(peer: String, taskId: String) -> String { "a2a:\(peer):\(taskId)" }
}
