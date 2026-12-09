import Foundation
import Testing
@testable import IrisKit

/// #931 A3: files over A2A, against a local fake gateway, never the live one.
@Suite("A2A file transfer (#931 A3)", .timeLimit(.minutes(1)))
struct A2AFileTransferTests {
    private static func temp() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return URL(fileURLWithPath: IrisPaths.canonicalPath(root.path))
    }

    // MARK: Parsing

    @Test("--file takes a path, quoted when it has spaces, and still needs a message")
    func parse() {
        #expect(A2ACommand.parse("/a2a ask clomp --file /tmp/a.log what broke?") == .ask(peer: "clomp", text: "what broke?", file: "/tmp/a.log"))
        #expect(A2ACommand.parse("/a2a ask clomp --file \"/tmp/my notes.md\" read this") == .ask(peer: "clomp", text: "read this", file: "/tmp/my notes.md"))
        #expect(A2ACommand.parse("/a2a ask clomp --file ~/a.md go") == .ask(peer: "clomp", text: "go", file: "~/a.md"))
        #expect(A2ACommand.parse("/a2a ask clomp --file /tmp/a.log") == .invalid("What should Iris ask clomp? \(A2ACommand.usage)"))
        #expect(A2ACommand.parse("/a2a ask clomp --file") == .invalid("Which file? \(A2ACommand.usage)"))
        #expect(A2ACommand.parse("/a2a ask clomp --file \"/tmp/open go") == .invalid("Which file? \(A2ACommand.usage)"))
        #expect(A2ACommand.parse("/a2a ask clomp --filed is a word") == .ask(peer: "clomp", text: "--filed is a word"))
    }

    // MARK: The owner's file

    @Test("refused after resolving symlinks: a link to ~/.ssh, a path in Iris's home and a link into it, a Keychains folder, a relative path")
    func pathRefusals() throws {
        let root = try Self.temp(); defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let home = root.appendingPathComponent("home")
        let ssh = home.appendingPathComponent(".ssh")
        try fm.createDirectory(at: ssh, withIntermediateDirectories: true)
        try Data("PRIVATE KEY".utf8).write(to: ssh.appendingPathComponent("id_ed25519"))
        let work = home.appendingPathComponent("work")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: work.appendingPathComponent("innocent.txt"), withDestinationURL: ssh.appendingPathComponent("id_ed25519"))
        let irisHome = IrisPaths(root: root.appendingPathComponent("iris-home"))
        try fm.createDirectory(at: irisHome.memoryDir, withIntermediateDirectories: true)
        try Data("facts".utf8).write(to: irisHome.memoryDir.appendingPathComponent("memory.md"))
        try fm.createSymbolicLink(at: work.appendingPathComponent("notes.md"), withDestinationURL: irisHome.memoryDir.appendingPathComponent("memory.md"))
        let keychains = home.appendingPathComponent("Documents/Library/Keychains")
        try fm.createDirectory(at: keychains, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: keychains.appendingPathComponent("login.keychain-db"))
        try Data("hello".utf8).write(to: work.appendingPathComponent("report.txt"))

        func read(_ path: String) -> Result<(url: URL, data: Data), A2AFileTransfer.PathRefusal> {
            A2AFileTransfer.readOwnersFile(path, homes: [irisHome], home: home.path)
        }
        #expect(read(work.appendingPathComponent("innocent.txt").path).failure == .secretShaped(work.appendingPathComponent("innocent.txt").path),
                "a symlink to ~/.ssh is judged by where it leads")
        #expect(read(ssh.appendingPathComponent("id_ed25519").path).failure == .secretShaped(ssh.appendingPathComponent("id_ed25519").path))
        #expect(read(irisHome.memoryDir.appendingPathComponent("memory.md").path).failure == .irisHome(irisHome.memoryDir.appendingPathComponent("memory.md").path))
        #expect(read(work.appendingPathComponent("notes.md").path).failure == .irisHome(work.appendingPathComponent("notes.md").path),
                "a symlink into Iris's home")
        #expect(read(keychains.appendingPathComponent("login.keychain-db").path).failure == .keychains(keychains.appendingPathComponent("login.keychain-db").path))
        #expect(read("work/report.txt").failure == .notAbsolute("work/report.txt"))
        #expect(read(work.path).failure == .notAFile(work.path))
        let ok = try read("~/work/report.txt").get()
        #expect(ok.data == Data("hello".utf8) && ok.url.lastPathComponent == "report.txt", "~ is the user's home")
    }

    // MARK: Outbound part

    @Test("at most 128 KiB goes inline; one byte more is uploaded under the send's task id; both carry the file's SHA-256")
    func outboundBoundary() async throws {
        let small = Data(repeating: 7, count: A2AFileTransfer.inlineLimit)
        let inline = try await A2AFileTransfer.outboundPart(small, name: "a.bin", taskId: "iris--000000000000000000000001") { _, _ in
            Issue.record("no upload at the limit"); throw CancellationError()
        }
        guard case .file(let file) = inline else { Issue.record("not a file part"); return }
        #expect(file.bytes == small.base64EncodedString() && file.uri == nil && file.sha256 == ArtifactStore.sha256(small))

        let big = Data(repeating: 7, count: A2AFileTransfer.inlineLimit + 1)
        let uploads = Box<[String]>([])
        let stored = try await A2AFileTransfer.outboundPart(big, name: "b.bin", taskId: "iris--000000000000000000000002") { task, data in
            uploads.mutate { $0.append(task) }
            let sha = ArtifactStore.sha256(data)
            return .init(uri: "/v1/objects/\(task)/\(sha)", sha256: sha, sizeBytes: data.count)
        }
        guard case .file(let object) = stored else { Issue.record("not a file part"); return }
        #expect(uploads.value == ["iris--000000000000000000000002"])
        #expect(object.bytes == nil && object.uri == "/v1/objects/iris--000000000000000000000002/\(ArtifactStore.sha256(big))")
        #expect(object.sha256 == ArtifactStore.sha256(big))
    }

    // MARK: Object store

    @Test("PUT goes to /v1/objects/{taskId}/{sha256} and a 201 for another object is refused")
    func putObject() async throws {
        let data = Data("object bytes".utf8)
        let sha = ArtifactStore.sha256(data)
        let seen = Box<[String]>([])
        let wrong = Box(false)
        let scoped = MockURLProtocol.scopedSession { request in
            seen.mutate { $0.append("\(request.httpMethod ?? "") \(request.url?.path ?? "") \(request.value(forHTTPHeaderField: "Authorization") ?? "")") }
            #expect(request.bodyData == data)
            let answer = wrong.value ? String(repeating: "0", count: 64) : sha
            let body = #"{"uri":"/v1/objects/iris--000000000000000000000003/\#(answer)","sha256":"\#(answer)","sizeBytes":12}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        defer { scoped.remove() }
        let transport = A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session)
        let stored = try await transport.putObject(taskId: "iris--000000000000000000000003", data: data)
        #expect(stored.uri == "/v1/objects/iris--000000000000000000000003/\(sha)")
        #expect(seen.value == ["PUT /v1/objects/iris--000000000000000000000003/\(sha) Bearer t"])
        wrong.value = true
        await #expect(throws: A2AError.self) { try await transport.putObject(taskId: "iris--000000000000000000000003", data: data) }
    }

    @Test("a download is checked against the signed digest, and a uri off this gateway or for another digest is never fetched")
    func getObject() async throws {
        let data = Data("the peer's file".utf8)
        let sha = ArtifactStore.sha256(data)
        let served = Box(data)
        let requests = Box(0)
        let scoped = MockURLProtocol.scopedSession { request in
            requests.mutate { $0 += 1 }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, served.value)
        }
        defer { scoped.remove() }
        let transport = A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session)
        let path = "/v1/objects/clomp--0123456789ab/\(sha)"
        #expect(try await transport.getObject(uri: path, sha256: sha) == data)
        #expect(try await transport.getObject(uri: "https://gateway.test" + path, sha256: sha) == data)
        served.value = Data("something else".utf8)
        await #expect(throws: A2AError.self) { try await transport.getObject(uri: path, sha256: sha) }
        let before = requests.value
        for uri in ["https://evil.test" + path, "https://gateway.test.evil.test" + path, "/v1/objects/clomp--0123456789ab/\(String(repeating: "a", count: 64))",
                    "/v1/objects/../\(sha)", "/v2/objects/clomp--0123456789ab/\(sha)", "//evil.test" + path] {
            await #expect(throws: A2AError.self, "\(uri)") { try await transport.getObject(uri: uri, sha256: sha) }
        }
        #expect(requests.value == before, "the bearer token never left for another host or object")
    }

    // MARK: Reassembly

    private static func update(_ id: String, _ bytes: Data?, append: Bool?, last: Bool?, sha: String? = nil, uri: String? = nil) -> A2AArtifactUpdate {
        A2AArtifactUpdate(taskId: "iris--000000000000000000000004", contextId: nil,
                          artifact: A2AArtifact(artifactId: id, name: "file", parts: [
                            .file(.init(name: "../../out.log", mimeType: "text/plain", bytes: bytes?.base64EncodedString(), uri: uri, sha256: sha))]),
                          append: append, lastChunk: last)
    }

    private static let noDownload: @Sendable (String, String) async throws -> Data = { _, _ in Issue.record("no download"); throw CancellationError() }

    @Test("chunks in order make the file: start, continuations, last; the name is reduced to its last component")
    func reassembles() async throws {
        let whole = Data((0..<300).map { UInt8($0 % 251) })
        var assembler = A2AFileTransfer.Assembler()
        #expect(try await assembler.feed(Self.update("f", whole[0..<100], append: false, last: false), download: Self.noDownload).isEmpty)
        #expect(try await assembler.feed(Self.update("f", whole[100..<200], append: true, last: false), download: Self.noDownload).isEmpty)
        let done = try await assembler.feed(Self.update("f", whole[200...], append: true, last: true, sha: ArtifactStore.sha256(whole)), download: Self.noDownload)
        #expect(done == [.init(artifactId: "f", name: "out.log", data: whole)])
        try assembler.finish()

        var one = A2AFileTransfer.Assembler()
        #expect(try await one.feed(Self.update("w", whole, append: nil, last: nil), download: Self.noDownload).count == 1, "an unchunked artifact is whole")
        var text = A2AFileTransfer.Assembler()
        let plain = A2AArtifactUpdate(taskId: "t", contextId: nil, artifact: A2AArtifact(artifactId: "x", name: nil, parts: [.text("hi")]), append: false, lastChunk: false)
        #expect(try await text.feed(plain, download: Self.noDownload).isEmpty)
        try text.finish()
    }

    @Test("a continuation with no start, a second start, a chunk after the last, or an end before the last keeps nothing")
    func strictOrder() async throws {
        let bytes = Data("abc".utf8)
        var a = A2AFileTransfer.Assembler()
        await #expect(throws: A2AFileTransfer.ReceiveError.incomplete(artifactId: "f", why: "a continuation with no start")) {
            _ = try await a.feed(Self.update("f", bytes, append: true, last: true), download: Self.noDownload)
        }
        var b = A2AFileTransfer.Assembler()
        _ = try await b.feed(Self.update("f", bytes, append: false, last: false), download: Self.noDownload)
        await #expect(throws: A2AFileTransfer.ReceiveError.incomplete(artifactId: "f", why: "a second start")) {
            _ = try await b.feed(Self.update("f", bytes, append: false, last: true), download: Self.noDownload)
        }
        var c = A2AFileTransfer.Assembler()
        _ = try await c.feed(Self.update("f", bytes, append: false, last: true), download: Self.noDownload)
        await #expect(throws: A2AFileTransfer.ReceiveError.incomplete(artifactId: "f", why: "a chunk after its last")) {
            _ = try await c.feed(Self.update("f", bytes, append: true, last: false), download: Self.noDownload)
        }
        // A fresh start under a finished artifact's id: only the after-the-last check catches this one.
        await #expect(throws: A2AFileTransfer.ReceiveError.incomplete(artifactId: "f", why: "a chunk after its last")) {
            _ = try await c.feed(Self.update("f", bytes, append: false, last: true), download: Self.noDownload)
        }
        var d = A2AFileTransfer.Assembler()
        _ = try await d.feed(Self.update("f", bytes, append: false, last: false), download: Self.noDownload)
        #expect(throws: A2AFileTransfer.ReceiveError.incomplete(artifactId: "f", why: "the answer ended before its last chunk")) { try d.finish() }
    }

    @Test("bounded: more than the chunk cap, or a digest the bytes don't match, keeps nothing")
    func bounds() async throws {
        var a = A2AFileTransfer.Assembler()
        _ = try await a.feed(Self.update("f", Data([1]), append: false, last: false), download: Self.noDownload)
        await #expect(throws: A2AFileTransfer.ReceiveError.tooLarge(artifactId: "f")) {
            for _ in 0..<A2AFileTransfer.maxChunks { _ = try await a.feed(Self.update("f", Data([1]), append: true, last: false), download: Self.noDownload) }
        }
        // The cap is per answer, not per file: two whole files that fit alone pass it together (dev-2).
        var big = A2AFileTransfer.Assembler()
        let half = Data(repeating: 1, count: A2AFileTransfer.maxFileBytes / 2 + 1)
        #expect(try await big.feed(Self.update("one", half, append: nil, last: nil), download: Self.noDownload).count == 1)
        await #expect(throws: A2AFileTransfer.ReceiveError.tooLarge(artifactId: "two")) {
            _ = try await big.feed(Self.update("two", half, append: nil, last: nil), download: Self.noDownload)
        }
        var b = A2AFileTransfer.Assembler()
        await #expect(throws: A2AFileTransfer.ReceiveError.digestMismatch(artifactId: "f")) {
            _ = try await b.feed(Self.update("f", Data("abc".utf8), append: false, last: true, sha: String(repeating: "0", count: 64)), download: Self.noDownload)
        }
    }

    @Test("an answer carries at most maxFiles files, empty ones included, and an artifact carries one file part (dev-1)")
    func fileCount() async throws {
        var a = A2AFileTransfer.Assembler()
        for i in 0..<A2AFileTransfer.maxFiles {
            #expect(try await a.feed(Self.update("f\(i)", Data(), append: nil, last: nil), download: Self.noDownload).count == 1)
        }
        await #expect(throws: A2AFileTransfer.ReceiveError.tooManyFiles(artifactId: "one-more")) {
            _ = try await a.feed(Self.update("one-more", Data(), append: nil, last: nil), download: Self.noDownload)
        }
        var b = A2AFileTransfer.Assembler()
        let two = A2AArtifactUpdate(taskId: "t", contextId: nil, artifact: A2AArtifact(artifactId: "two", name: nil, parts: [
            .file(.init(name: "a", mimeType: nil, bytes: Data("a".utf8).base64EncodedString())),
            .file(.init(name: "b", mimeType: nil, bytes: Data("b".utf8).base64EncodedString()))]), append: nil, lastChunk: nil)
        await #expect(throws: A2AFileTransfer.ReceiveError.unreadable(artifactId: "two", why: "several files in one artifact")) {
            _ = try await b.feed(two, download: Self.noDownload)
        }
    }

    @Test("a uri part needs its signed SHA-256, and is downloaded and checked whole")
    func uriParts() async throws {
        let data = Data("object".utf8)
        let sha = ArtifactStore.sha256(data)
        var a = A2AFileTransfer.Assembler()
        await #expect(throws: A2AFileTransfer.ReceiveError.unreadable(artifactId: "f", why: "its uri part carries no signed SHA-256")) {
            _ = try await a.feed(Self.update("f", nil, append: nil, last: true, uri: "/v1/objects/t/\(sha)"), download: Self.noDownload)
        }
        var b = A2AFileTransfer.Assembler()
        let got = try await b.feed(Self.update("g", nil, append: nil, last: true, sha: sha, uri: "/v1/objects/t/\(sha)")) { uri, digest in
            #expect(uri == "/v1/objects/t/\(sha)" && digest == sha)
            return data
        }
        #expect(got.map(\.data) == [data])
        var c = A2AFileTransfer.Assembler()
        await #expect(throws: A2AFileTransfer.ReceiveError.digestMismatch(artifactId: "h")) {
            _ = try await c.feed(Self.update("h", nil, append: nil, last: true, sha: sha, uri: "/v1/objects/t/\(sha)")) { _, _ in Data("other".utf8) }
        }
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ value: T) { stored = value }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func mutate(_ change: (inout T) -> Void) { lock.withLock { change(&stored) } }
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let error) = self { error } else { nil } }
}

/// #931 A3 through the composer: a file sent with `/a2a ask --file`, and a peer's file in its answer, stored and shown
/// only as its link.
@MainActor
@Suite("/a2a files through the composer (#931 A3)", .timeLimit(.minutes(1)))
struct A2AFileCommandTests {
    private struct World {
        let state: AppState
        let cid: UUID
        let root: URL
        let paths: IrisPaths
        let remove: () -> Void
        func done() { remove(); try? FileManager.default.removeItem(at: root) }
    }

    private func world(_ gateway: FileGateway, peerKey: IrisSigningKey) throws -> World {
        let root = URL(fileURLWithPath: IrisPaths.canonicalPath(NSTemporaryDirectory())).appendingPathComponent("iris-a2a-filecmd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let paths = IrisPaths(root: root.appendingPathComponent("iris-home"))
        state.permissions = PermissionManager(paths: paths)
        state.a2aPaths = paths
        let cid = state.createNewConversation(isBackground: false, select: true)
        let registry = PeerKeyRegistry(paths: IrisPaths(root: root.appendingPathComponent("peers")))
        try registry.enroll(RegisteredKey(profile: "clomp", keyId: "clomp", publicKey: peerKey.publicKeyWireString))
        let iris = IrisSigningKey()
        let scoped = MockURLProtocol.scopedSession { try gateway.handle($0) }
        state.a2aClient = {
            var client = A2AClient(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: scoped.session),
                                   principal: "iris-dev", signingKey: { iris }, registry: registry)
            client.pause = { _ in }
            return client
        }
        return World(state: state, cid: cid, root: root, paths: paths, remove: scoped.remove)
    }

    private func messages(_ w: World) -> [ChatMessage] { w.state.conversations.first { $0.id == w.cid }?.messages ?? [] }

    private func wait(_ w: World, until done: () -> Bool) async throws {
        let deadline = TestClock.deadline(10)
        while !done(), TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test("a file over 128 KiB is uploaded under the task the send then names, and the signed part carries its uri and digest")
    func sendsAFile() async throws {
        let peer = IrisSigningKey()
        let gateway = FileGateway(peer: peer, chunks: [])
        let w = try world(gateway, peerKey: peer); defer { w.done() }
        let file = w.root.appendingPathComponent("trace.bin")
        let data = Data((0..<(A2AFileTransfer.inlineLimit + 10)).map { UInt8($0 % 253) })
        try data.write(to: file)
        w.state.sendMessage("/a2a ask clomp --file \(file.path) look at this")
        try await wait(w) { messages(w).contains { $0.content.contains("· completed") } }
        let sha = ArtifactStore.sha256(data)
        let sent = try #require(gateway.sent)
        #expect(gateway.puts == ["/v1/objects/\(sent.taskId ?? "")/\(sha)"], "uploaded under the task the message names")
        guard case .message(let message) = sent.payload, case .file(let part) = message.parts.last else { Issue.record("no file part"); return }
        #expect(part.uri == "/v1/objects/\(sent.taskId ?? "")/\(sha)" && part.sha256 == sha && part.bytes == nil)
        #expect(message.parts.first == .text("look at this"))
        #expect(messages(w).contains { $0.content.hasPrefix("A2A · clomp · sending file · trace.bin ·") })
    }

    @Test("a file from Iris's home is refused before anything is sent")
    func refusesIrisHome() async throws {
        let peer = IrisSigningKey()
        let gateway = FileGateway(peer: peer, chunks: [])
        let w = try world(gateway, peerKey: peer); defer { w.done() }
        try FileManager.default.createDirectory(at: w.paths.memoryDir, withIntermediateDirectories: true)
        let file = w.paths.memoryDir.appendingPathComponent("memory.md")
        try Data("facts".utf8).write(to: file)
        w.state.sendMessage("/a2a ask clomp --file \(file.path) read")
        try await wait(w) { messages(w).contains { $0.content.contains("· stopped") } }
        #expect(messages(w).contains { $0.content.contains("is in Iris's own home") })
        #expect(gateway.sent == nil && gateway.puts.isEmpty, "nothing reached the gateway")
    }

    @Test("a peer's chunked file is stored as outside text, referenced by the conversation, and shown only as its link")
    func storesAPeersFile() async throws {
        let peer = IrisSigningKey()
        let whole = Data((0..<(2 * A2AFileTransfer.inlineLimit + 5)).map { UInt8($0 % 241) })
        let chunks = [whole[0..<A2AFileTransfer.inlineLimit], whole[A2AFileTransfer.inlineLimit..<(2 * A2AFileTransfer.inlineLimit)],
                      whole[(2 * A2AFileTransfer.inlineLimit)...]].map { Data($0) }
        let gateway = FileGateway(peer: peer, chunks: chunks, sha: ArtifactStore.sha256(whole))
        let w = try world(gateway, peerKey: peer); defer { w.done() }
        let historyBefore = w.state.conversations.first { $0.id == w.cid }?.history.count
        w.state.sendMessage("/a2a ask clomp send the log")
        try await wait(w) { messages(w).contains { $0.content.contains("· completed") } }
        let sha = ArtifactStore.sha256(whole)
        let line = try #require(messages(w).first { $0.content.contains("· file stored ·") })
        #expect(line.content.components(separatedBy: "\n")[0].contains(ArtifactURI.string(sha)))
        #expect(line.content.components(separatedBy: "\n").dropFirst().allSatisfy { $0.hasPrefix(A2ARender.quoteMark) })
        #expect(messages(w).filter { $0.content.contains("· file stored ·") }.count == 1, "one line for the file, none per chunk")
        #expect(!messages(w).contains { $0.content.contains(whole.prefix(64).base64EncodedString().prefix(40)) }, "never its bytes")
        let stored = try ArtifactStore(paths: w.paths).read(sha)
        #expect(stored.data == whole && stored.sidecar.origin.hasPrefix("a2a:clomp:iris-dev--") && stored.sidecar.name == "peer.log")
        #expect(try w.state.store.artifacts.hasRef(sha: sha, conversationId: w.cid))
        // #925: a later read of it, by its link or its exchange path, is outside text.
        #expect(IrisEngine.taintSource("read_file", args: ["path": .string(ArtifactURI.string(sha))], fleetCode: false) == .outside)
        #expect(HeldOutsideText.contains(ArtifactStore(paths: w.paths).fileURL(sha).path, paths: w.paths))
        #expect(w.state.conversations.first { $0.id == w.cid }?.history.count == historyBefore, "nothing entered the model's history")
    }

    @Test("an answer that ends before its file's last chunk stops, and nothing is stored")
    func incompleteStoresNothing() async throws {
        let peer = IrisSigningKey()
        let gateway = FileGateway(peer: peer, chunks: [Data("part one".utf8)], lastChunk: false)
        let w = try world(gateway, peerKey: peer); defer { w.done() }
        w.state.sendMessage("/a2a ask clomp send it")
        try await wait(w) { messages(w).contains { $0.content.contains("· stopped") } }
        #expect(messages(w).contains { $0.content.contains("arrived incomplete") })
        #expect(ArtifactStore(paths: w.paths).allHashes().isEmpty)
    }

    @Test("a uri part naming another task's object is refused before any download (dev-1)")
    func otherTasksObject() async throws {
        let peer = IrisSigningKey()
        let sha = ArtifactStore.sha256(Data("x".utf8))
        let gateway = FileGateway(peer: peer, chunks: [], uri: "/v1/objects/clomp--0123456789ab/\(sha)", uriSHA: sha)
        let w = try world(gateway, peerKey: peer); defer { w.done() }
        w.state.sendMessage("/a2a ask clomp send it")
        try await wait(w) { messages(w).contains { $0.content.contains("· stopped") } }
        #expect(messages(w).contains { $0.content.contains("isn't an object of this task") })
        #expect(gateway.gets == 0 && ArtifactStore(paths: w.paths).allHashes().isEmpty)
    }

    /// Answers a send with the given file chunks (one artifact), then a completed status; records uploads and the send.
    final class FileGateway: @unchecked Sendable {
        let peer: IrisSigningKey
        let chunks: [Data]
        let sha: String?
        let lastChunk: Bool
        private let lock = NSLock()
        private var _sent: A2AEnvelope?
        private var _puts: [String] = []
        private var _gets = 0
        let uri: String?
        let uriSHA: String?
        var sent: A2AEnvelope? { lock.withLock { _sent } }
        var puts: [String] { lock.withLock { _puts } }
        var gets: Int { lock.withLock { _gets } }

        init(peer: IrisSigningKey, chunks: [Data], sha: String? = nil, lastChunk: Bool = true, uri: String? = nil, uriSHA: String? = nil) {
            self.peer = peer; self.chunks = chunks; self.sha = sha; self.lastChunk = lastChunk; self.uri = uri; self.uriSHA = uriSHA
        }

        private func frame(_ payload: A2APayload, taskId: String, correlationId: String?) throws -> String {
            let envelope = A2AEnvelope(envelopeId: "env-\(UUID().uuidString.lowercased())", correlationId: correlationId, taskId: taskId,
                                       ts: A2AClient.rfc3339(Date()), from: .init(profile: "clomp"), to: nil, payload: payload)
            let parts = PeerSigner(key: peer).sign(envelopeBytes: try envelope.signedBytes(), principal: "clomp", keyId: nil)
            return String(decoding: try A2AWireFrame.bytes(for: parts), as: UTF8.self)
        }

        func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
            if request.httpMethod == "GET" {
                lock.withLock { _gets += 1 }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("x".utf8))
            }
            if request.httpMethod == "PUT" {
                let path = request.url?.path ?? ""
                lock.withLock { _puts.append(path) }
                let sha = String(path.split(separator: "/").last ?? "")
                let body = #"{"uri":"\#(path)","sha256":"\#(sha)","sizeBytes":\#(request.bodyData?.count ?? 0)}"#
                return (HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            let body = try #require(request.bodyData.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            let id = body["id"] as? String ?? ""
            func reply(_ type: String, _ text: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!, Data(text.utf8))
            }
            switch body["method"] as? String {
            case "message/send":
                let frame = try JSONSerialization.data(withJSONObject: try #require((body["params"] as? [String: Any])?["frame"]))
                let envelope = try A2AEnvelope.decode(try A2AWireFrame.parts(from: frame).envelopeBytes)
                lock.withLock { _sent = envelope }
                if let refused = FakeGatewayOwnership.refusal(taskId: envelope.taskId, url: request.url!) { return refused }
                return reply("application/json", #"{"jsonrpc":"2.0","id":"\#(id)","result":{"kind":"task","id":"\#(envelope.taskId ?? "")","status":{"state":"submitted"}}}"#)
            default:
                let envelope = try #require(sent)
                let t = envelope.taskId ?? "", c = envelope.correlationId
                var events: [String] = []
                for (i, chunk) in chunks.enumerated() {
                    let last = i == chunks.count - 1
                    let part = A2APart.file(.init(name: "dir/peer.log", mimeType: "text/plain", bytes: chunk.base64EncodedString(),
                                                  sha256: last ? sha : nil))
                    events.append(try frame(.artifactUpdate(A2AArtifactUpdate(taskId: t, contextId: nil, artifact: A2AArtifact(artifactId: "log", name: "file", parts: [part]),
                                                                              append: i > 0, lastChunk: last && lastChunk)), taskId: t, correlationId: c))
                }
                if let uri {
                    let part = A2APart.file(.init(name: "obj.bin", mimeType: nil, uri: uri, sha256: uriSHA))
                    events.append(try frame(.artifactUpdate(A2AArtifactUpdate(taskId: t, contextId: nil, artifact: A2AArtifact(artifactId: "obj", name: "file", parts: [part]),
                                                                              append: nil, lastChunk: true)), taskId: t, correlationId: c))
                }
                events.append(try frame(.statusUpdate(A2AStatusUpdate(taskId: t, status: A2AStatus(state: "completed"), isFinal: true)), taskId: t, correlationId: c))
                return reply("text/event-stream", events.enumerated().map { "id: \($0.offset + 1)\nevent: x\ndata: \($0.element)\n\n" }.joined())
            }
        }
    }
}
