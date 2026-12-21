// swiftc -swift-version 5 -O native/{SunoClient,SunoDownload,SunoFiles,SunoCatalog,tools/SunoCatalogCheck}.swift -o /tmp/SunoCatalogCheck
// Only the login state is stubbed. All HTTP is intercepted and all local
// originals live in a disposable folder. The test never starts playback.
import Foundation

@MainActor final class SunoSession {
    let files: SunoFiles
    var signedIn = false
    var authorizing = false
    var accountEpoch = UUID()
    var scope = false
    var canDownload: Bool { signedIn && scope }
    var holdClient = false
    var requests = 0
    var refreshes = 0

    init(root: URL) { files = SunoFiles(root: root, minimumFreeBytes: 0) }
    func client() async throws -> SunoClient {
        requests += 1
        while holdClient { try await Task.sleep(for: .milliseconds(5)) }
        try Task.checkCancellation()
        precondition(signedIn)
        return SunoClient(token: "mock", transport: CatalogMock.self)
    }
    func replay(id: String) async throws -> Data { try await client().stream(id: id) }
    func refreshUsage() { refreshes += 1 }
}

private final class CatalogMock: URLProtocol, @unchecked Sendable {
    typealias Object = [String: Any]
    private static let lock = NSLock()
    private nonisolated(unsafe) static var events = [String]()
    static var log: [String] { lock.withLock { events } }
    static let mp3: Data = {
        var bytes = Data()
        for _ in 0..<40 {
            bytes.append(contentsOf: [0xff, 0xfb, 0x90, 0x00])
            bytes.append(Data(count: 413))
        }
        return bytes
    }()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        func log(_ action: String) { Self.lock.withLock { Self.events.append(action) } }
        func deliver(_ data: Data, _ code: Int = 200) {
            let http = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client!.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client!.urlProtocol(self, didLoad: data)
            client!.urlProtocolDidFinishLoading(self)
        }
        let auth = request.value(forHTTPHeaderField: "Authorization")
        if url.absoluteString == "https://cdn1.suno.com/a.mp3" {
            precondition(auth == nil && request.httpMethod == "GET")
            log("save:a")
            deliver(Self.mp3)
            return
        }
        precondition(auth == "Bearer mock" && url.host == "api.suno.com")
        if url.path == "/v0/audio/a/stream" {
            precondition(request.httpMethod == "GET")
            log("stream:a")
            deliver(Data(), 403)
            return
        }
        precondition(request.httpMethod == "POST" && url.path == "/mcp")
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        let payload = try! JSONSerialization.jsonObject(with: bytes) as! Object
        func reply(_ obj: Object) {
            let response: Object = ["jsonrpc":"2.0", "id":payload["id"]!, "result":obj]
            deliver(try! JSONSerialization.data(withJSONObject: response))
        }
        func tool(_ body: Object) { reply(["structuredContent":body]) }
        switch payload["method"] as! String {
        case "initialize": reply(["protocolVersion":"2025-06-18"])
        case "notifications/initialized": deliver(Data(), 202)
        case "tools/list":
            reply(["tools":["library-list", "audio-retrieve", "audio-download"].map { ["name":$0] }])
        case "tools/call":
            let params = payload["params"] as! Object
            let args = params["arguments"] as! Object
            let id = args["id"] as? String ?? ""
            switch params["name"] as! String {
            case "library-list":
                precondition(args["limit"] as? Int == 20)
                let first: Object = ["id":"a", "status":"complete", "title":" 晨曲 ",
                                     "created_at":"2026-12-20T03:00:01.000Z", "metadata":["duration":57.9]]
                if args["cursor"] == nil {
                    log("page1")
                    let rows: [Object] = [first, first, ["id":"bad/id","status":"complete"],
                                          ["id":"later","status":"processing"]]
                    tool(["items":rows, "next_cursor":"second"])
                } else {
                    precondition(args["cursor"] as? String == "second")
                    log("page2")
                    tool(["items":[first, ["id":"b","status":"complete","title":" "]], "next_cursor":"second"])
                }
            case "audio-retrieve":
                precondition(id == "a")
                log("retrieve:a")
                tool(["id":id, "status":"complete"])
            case "audio-download":
                precondition(["a","b"].contains(id) && args["format"] as? String == "mp3")
                if args["confirm"] == nil {
                    log("check:" + id)
                    tool(["status":"requires_credit", "credits_remaining":3])
                } else {
                    precondition(id == "a" && args["confirm"] as? Bool == true)
                    log("charge:a")
                    tool(["status":"ready", "url":"https://cdn1.suno.com/a.mp3"])
                }
            default: fatalError("Unexpected operation, including song generation")
            }
        default: fatalError("Unexpected RPC method")
        }
    }
}

@main @MainActor struct SunoCatalogCheck {
    static func until(_ condition: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("Timed out at line \(line)")
    }

    static func main() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = SunoSession(root: root)
        let catalog = SunoCatalog()
        defer { catalog.cancel() }
        catalog.reset(session)
        precondition(catalog.offline && !catalog.fetching && session.requests == 0)
        session.signedIn = true
        catalog.reset(session)
        try await until { !catalog.fetching }
        precondition(catalog.songs.map(\.id) == ["a"] && catalog.cursor == "second")
        catalog.load(session, more: true)
        try await until { !catalog.fetching }
        precondition(catalog.songs.map(\.id) == ["a","b"] && catalog.cursor == nil)
        let a = catalog.songs[0], b = catalog.songs[1]
        precondition(a.title == "晨曲" && a.details.hasSuffix("0:58") && b.title == "未命名")
        var fallbacks = 0
        catalog.stream(a, session: session, ready: { _ in fatalError("Expected 403") },
                       fallback: { fallbacks += 1 })
        try await until { catalog.busyID == nil }
        precondition(fallbacks == 1 && catalog.notice?.contains("403") == true)
        catalog.download(a, session: session)
        precondition(catalog.askToAuthorize && catalog.busyID == nil && catalog.consent == nil)
        precondition(CatalogMock.log == ["page1","page2","retrieve:a","stream:a"] && session.files.items.isEmpty)
        print("Song list, page deduplication, stream fallback and permission gate passed")

        catalog.cancel()
        session.scope = true
        func ticket(_ song: SunoSong) async throws -> SunoCatalog.Consent {
            catalog.download(song, session: session)
            try await until { catalog.busyID == nil }
            let value = catalog.consent!
            precondition(value.song.id == song.id && value.remaining == 3)
            return value
        }
        let rejected = try await ticket(a)
        catalog.decline()
        catalog.approve(rejected, session: session)
        let other = try await ticket(b)
        catalog.approve(rejected, session: session)
        precondition(catalog.consent?.id == other.id)
        catalog.cancel()
        catalog.approve(other, session: session)
        let expired = try await ticket(a)
        session.accountEpoch = UUID()
        catalog.approve(expired, session: session)
        precondition(catalog.busyID == nil && !catalog.confirmingCharge && catalog.consent == nil)
        precondition(CatalogMock.log.suffix(3) == ["check:a","check:b","check:a"])
        catalog.reset(session)
        try await until { !catalog.fetching }
        let revoked = try await ticket(a)
        session.scope = false
        catalog.approve(revoked, session: session)
        precondition(catalog.busyID == nil && session.refreshes == 0)
        session.scope = true
        let pending = try await ticket(a)
        let requests = session.requests
        session.holdClient = true
        catalog.approve(pending, session: session)
        try await until { session.requests > requests }
        catalog.cancel()
        session.holdClient = false
        try await until { session.refreshes == 1 }
        precondition(CatalogMock.log.allSatisfy { !$0.hasPrefix("charge:") })
        precondition(session.files.items.isEmpty)
        print("Decline, stale consent, account changes, scope revocation and cancellation passed")

        let approved = try await ticket(a)
        let events = CatalogMock.log.count
        let before = session.refreshes
        catalog.approve(approved, session: session)
        catalog.approve(approved, session: session)
        catalog.download(b, session: session)
        precondition(catalog.confirmingCharge && catalog.busyID == a.id && catalog.consent == nil)
        try await until { catalog.busyID == nil }
        precondition(session.refreshes == before + 1 && !catalog.confirmingCharge)
        catalog.approve(approved, session: session)
        catalog.download(a, session: session)
        precondition(catalog.busyID == nil && CatalogMock.log.dropFirst(events) == ["check:a","charge:a","save:a"])
        precondition(session.files.items.map(\.id) == ["a"] && session.files.audio(for: "a") == CatalogMock.mp3)
        let restored = SunoFiles(root: root, minimumFreeBytes: 0)
        precondition(restored.items.first?.title == a.title && restored.audio(for: a.id) == CatalogMock.mp3)
        session.signedIn = false
        session.accountEpoch = UUID()
        catalog.reset(session)
        precondition(catalog.songs.isEmpty && catalog.offline && catalog.consent == nil)
        print("Double confirmation made exactly one charge and saved one playable MP3, including after restart")
    }
}
