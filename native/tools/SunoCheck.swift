// swiftc -swift-version 5 native/{SunoClient,tools/SunoCheck}.swift -o /tmp/SunoCheck
// Offline only. All network requests are intercepted, no account or speaker required.
import AVFoundation
import Foundation

private final class MockSuno: URLProtocol, @unchecked Sendable {
    typealias Object = [String: Any]
    enum Mode {
        case instrumental, singing, noCredits, timeout, badHost, invalidAudio, invalidID, single, partial, noTools
        case missingCreate, createForbidden, bothStreamsForbidden, oneStreamForbidden
        case scopeDenied, planDenied, audienceDenied
    }
    private static let lock = NSLock()
    private nonisolated(unsafe) static var mode = Mode.instrumental
    private nonisolated(unsafe) static var calls: [String] = []
    static var log: [String] { lock.withLock { calls } }
    static func reset(_ value: Mode) { lock.withLock { mode = value; calls = [] } }
    static let wave: Data = {
        var data = Data()
        func word(_ x: Int, _ n: Int = 4) {
            for i in 0..<n { data.append(UInt8(truncatingIfNeeded: x >> (8 * i))) }
        }
        data.append(contentsOf: "RIFF".utf8); word(32036)
        data.append(contentsOf: "WAVEfmt ".utf8); word(16); word(1, 2); word(1, 2)
        word(16000); word(32000); word(2, 2); word(16, 2)
        data.append(contentsOf: "data".utf8); word(32000); data.append(Data(count: 32000))
        return data
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let mode = Self.lock.withLock { Self.mode }
        precondition(url.scheme == "https" && !url.path.contains("download"))
        let auth = request.value(forHTTPHeaderField: "Authorization")
        func log(_ event: String) { Self.lock.withLock { Self.calls.append(event) } }
        func deliver(_ data: Data, _ code: Int = 200, _ type: String = "application/json", _ extra: [String: String] = [:]) {
            var headers = extra
            headers["Content-Type"] = type
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client!.urlProtocol(self, didLoad: data)
            client!.urlProtocolDidFinishLoading(self)
        }
        guard url.host == "api.suno.com" else {
            precondition(url.host == "cdn1.suno.com" && auth == nil && request.httpMethod == "GET")
            log("cdn")
            deliver(mode == .invalidAudio ? Data([0]) : Self.wave, 200, "audio/wav")
            return
        }
        precondition(auth == "Bearer demo")
        if url.path.hasSuffix("/stream") {
            precondition(request.httpMethod == "GET" && ["/v0/audio/a-1/stream","/v0/audio/b_2/stream"].contains(url.path))
            if mode == .scopeDenied {
                deliver(Data(), 403, "application/json", ["WWW-Authenticate": #"Bearer error="insufficient_scope""#])
                return
            }
            if mode == .planDenied || mode == .audienceDenied {
                let reason = mode == .planDenied ? "plan_required" : "invalid_audience"
                let error = ["error": ["reason": reason, "details": "must not surface"]]
                deliver(try! JSONSerialization.data(withJSONObject: error), 403)
                return
            }
            if mode == .bothStreamsForbidden || mode == .oneStreamForbidden {
                let id = url.deletingLastPathComponent().lastPathComponent
                log("stream:" + id)
                if mode == .bothStreamsForbidden || id == "a-1" {
                    deliver(Data(), 403)
                    return
                }
            } else { log("stream") }
            let redirect = mode == .badHost ? "https://cdn1.suno.com.invalid/track" : "https://cdn1.suno.com/track"
            deliver(Data(), 302, "text/plain", ["Location": redirect])
            return
        }
        precondition(url.path == "/mcp" && request.httpMethod == "POST")
        var body = request.httpBody ?? Data()
        if body.isEmpty, let input = request.httpBodyStream {
            input.open()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while input.hasBytesAvailable {
                let count = input.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                body.append(contentsOf: bytes.prefix(count))
            }
            input.close()
        }
        func encode(_ value: Object) -> Data { try! JSONSerialization.data(withJSONObject: value) }
        let rpc = try! JSONSerialization.jsonObject(with: body) as! Object
        let method = rpc["method"] as! String
        func success(_ value: Object, sse: Bool = false) {
            let envelope = encode(["jsonrpc": "2.0", "id": rpc["id"]!, "result": value])
            if sse {
                let stream = ": ping\r\n\r\nevent: message\r\ndata: " + String(decoding: envelope, as: UTF8.self) + "\r\n\r\n"
                deliver(Data(stream.utf8), 200, "text/event-stream")
            } else { deliver(envelope, 200, "application/json", ["Mcp-Session-Id": "fake-session"]) }
        }

        if method == "initialize" { success(["protocolVersion": "2025-06-18"]); return }
        precondition(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "fake-session")
        precondition(request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-06-18")
        if method == "notifications/initialized" { deliver(Data(), 202); return }
        let params = rpc["params"] as! Object
        if method == "tools/list" {
            if mode == .noTools { success(["tools": []]); return }
            if params["cursor"] == nil {
                var names = [["name":"account-usage"]]
                if mode != .missingCreate { names.append(["name":"audio-create"]) }
                success(["tools": names, "nextCursor": "p2"])
            } else {
                success(["tools": [["name":"audio_wait"],["name":"audio-retrieve"]]])
            }
            return
        }
        precondition(method == "tools/call")
        let name = params["name"] as! String
        let args = params["arguments"] as! Object
        log(name)
        switch name {
        case "account-usage":
            let json = encode(["suno_account": ["credits_remaining": 21, "download_credits_remaining": 12]])
            success(["content": [["type":"text", "text":String(decoding: json, as: UTF8.self)]]], sse: true)
        case "audio-create":
            precondition(args["idempotency_key"] as? String == "fixed-key")
            precondition(args["description"] == nil && args["max_mode"] == nil)
            if mode == .singing { precondition(args["lyrics"] as? String == "春风" && args["instrumental"] == nil) }
            else { precondition(args["lyrics"] == nil && args["instrumental"] as? Bool == true) }
            if mode == .timeout { client!.urlProtocol(self, didFailWithError: URLError(.timedOut)); return }
            if mode == .createForbidden { deliver(Data(), 403); return }
            if mode == .noCredits { success(["isError":true,"content":[["type":"text","text":"insufficient_credits"]]]); return }
            if mode == .invalidID { success(["structuredContent":["id":"../wrong"]]); return }
            if mode == .single { success(["structuredContent":["id":"a-1"]]); return }
            success(["structuredContent": ["clip_ids":["a-1","b_2"]]], sse: true)
        case "audio_wait":
            precondition(args["until"] as? String == "complete")
            if mode == .single { success(["structuredContent":["id":"a-1","status":"complete"]]); return }
            precondition(args["ids"] as? [String] == ["a-1","b_2"])
            if mode == .bothStreamsForbidden || mode == .oneStreamForbidden {
                // Only web player links are available. The wait result can arrive out of order.
                let songs = ["b_2", "a-1"].map { ["id":$0, "status":"complete", "song_url":"https://suno.com/song/" + $0] }
                success(["structuredContent":["clips":songs]])
                return
            }
            if mode == .partial {
                let result: Object = ["error":"failed","clips":[["id":"a-1","error":"failed"],
                    ["id":"b_2","status":"complete","audio_url":"https://cdn1.suno.com/second"]]]
                success(["structuredContent": result])
                return
            }
            if mode == .instrumental && Self.log.filter({ $0 == name }).count == 1 {
                success(["structuredContent":["id":"a-1","status":"streaming"]])
                return
            }
            success(["structuredContent": ["clips":[["id":"b_2","status":"complete","audio_url":"https://cdn1.suno.com/second"],
                           ["id":"a-1","status":"complete"]]]])
        case "audio-retrieve": success(["structuredContent":["id":"a-1","status":"complete"]])
        default: fatalError("Unexpected tool")
        }
    }
}

@main struct SunoCheck {
    static func main() async throws {
        let api = SunoClient(token: "demo", transport: MockSuno.self)
        let remaining = try await api.usage()
        precondition(remaining.contains("21 积分"))
        func render(_ mode: MockSuno.Mode) async throws -> [SunoClip] {
            MockSuno.reset(mode)
            return try await api.generate(style: "piano", lyrics: mode == .singing ? "春风" : "",
                title: "晨", duration: 60, idempotencyKey: "fixed-key") { _ in }
        }
        let clips = try await render(.instrumental)
        precondition(clips.map(\.id) == ["a-1","b_2"] && clips.allSatisfy { $0.data == MockSuno.wave })
        precondition(MockSuno.log == ["audio-create", "audio_wait", "audio_wait", "stream", "cdn", "cdn"])
        let vocals = try await render(.singing)
        precondition(vocals.count == 2)
        let one = try await render(.single)
        precondition(one.count == 1)
        let partial = try await render(.partial)
        precondition(partial.map(\.id) == ["b_2"])
        let data = try await api.stream(id: "a-1")
        precondition(data == MockSuno.wave)
        func checkForbidden(_ error: Error) {
            precondition(error.localizedDescription.contains("403") && !error.localizedDescription.contains("套餐"))
        }
        do { _ = try await render(.bothStreamsForbidden); fatalError("Expected blocked playback") }
        catch let error as SunoPlaybackIssue {
            precondition(error.ids == ["a-1", "b_2"] && error.statusCode == 403)
            checkForbidden(error)
        }
        precondition(MockSuno.log == ["audio-create", "audio_wait", "stream:a-1", "stream:b_2"])
        let playable = try await render(.oneStreamForbidden)
        precondition(playable.map(\.id) == ["b_2"] && playable.first?.data == MockSuno.wave)
        precondition(MockSuno.log == ["audio-create", "audio_wait", "stream:a-1", "stream:b_2", "cdn"])

        MockSuno.reset(.missingCreate)
        let readable = try await api.usage()
        precondition(readable.contains("21 积分"))
        do { _ = try await render(.missingCreate); fatalError("Expected missing creation tool") }
        catch {
            precondition(!(error is SunoPlaybackIssue) && !error.localizedDescription.contains("套餐"))
            precondition(MockSuno.log.isEmpty)
        }
        do { _ = try await render(.createForbidden); fatalError("Expected blocked creation") }
        catch {
            precondition(!(error is SunoPlaybackIssue))
            checkForbidden(error)
            precondition(MockSuno.log == ["audio-create"])
        }
        MockSuno.reset(.bothStreamsForbidden)
        do { _ = try await api.stream(id: "a-1"); fatalError("Expected blocked replay") }
        catch {
            precondition(!(error is SunoPlaybackIssue))
            checkForbidden(error)
            precondition(MockSuno.log == ["audio-retrieve", "stream:a-1"])
        }
        for (mode, expected) in [(MockSuno.Mode.scopeDenied, "权限"), (.planDenied, "套餐"), (.audienceDenied, "授权")] {
            MockSuno.reset(mode)
            do { _ = try await api.stream(id: "a-1"); fatalError("Expected 403") }
            catch {
                precondition(error.localizedDescription.contains(expected))
                precondition(!error.localizedDescription.contains("must not surface"))
            }
        }
        print("Missing creation tool, creation 403, complete takes with full/partial stream 403 and replay 403 passed")
        for failure in [MockSuno.Mode.timeout, .noCredits, .invalidID, .invalidAudio, .noTools] {
            do { _ = try await render(failure); fatalError("Expected failure") }
            catch {
                if failure == .noCredits { precondition(error.localizedDescription.contains("积分不足")) }
                precondition(MockSuno.log.filter { $0 == "audio-create" }.count == (failure == .noTools ? 0 : 1))
            }
        }
        MockSuno.reset(.badHost)
        do { _ = try await api.stream(id:"a-1"); fatalError("Unexpected cross-host fetch") } catch {}
        precondition(MockSuno.log == ["audio-retrieve", "stream"])
        MockSuno.reset(.invalidID)
        do { _ = try await api.stream(id:"x/y"); fatalError("Expected invalid id") } catch {}
        precondition(MockSuno.log.isEmpty)
        print("Offline Suno MCP, usage, multi-take, wait, playback, redirects, metering and error handling passed")
    }
}
