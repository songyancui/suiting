// swiftc -O native/{SunoClient,SunoDownload,tools/SunoDownloadCheck}.swift -o /tmp/SunoDownloadCheck
// Every network request is intercepted. No user files, account or playback.
import Foundation

private final class DownloadMock: URLProtocol, @unchecked Sendable {
    typealias Object = [String: Any]
    enum Step {
        case tool(Object, confirmed: Bool = false, failed: Bool = false)
        case http(Int)
        case timeout
        case cdn(String, code: Int = 200, headers: [String: String] = [:], data: Data = Data())
        case hang
    }
    private static let lock = NSLock()
    private nonisolated(unsafe) static var steps: [Step] = []
    private nonisolated(unsafe) static var advertised = true
    static var done: Bool { lock.withLock { steps.isEmpty } }
    static func expect(_ sequence: [Step], hasTool: Bool = true) {
        lock.withLock {
            precondition(steps.isEmpty)
            steps = sequence
            advertised = hasTool
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let auth = request.value(forHTTPHeaderField: "Authorization")
        func next() -> Step { Self.lock.withLock { Self.steps.removeFirst() } }
        func deliver(_ data: Data, _ code: Int = 200, _ headers: [String: String] = [:]) {
            let reply = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client!.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
            client!.urlProtocol(self, didLoad: data)
            client!.urlProtocolDidFinishLoading(self)
        }
        if request.httpMethod == "GET" {
            precondition(auth == nil && request.value(forHTTPHeaderField: "Cookie") == nil)
            switch next() {
            case .cdn(let expected, let status, let headers, let data):
                precondition(url.absoluteString == expected)
                deliver(data, status, headers)
            case .hang: break
            default: fatalError("Unexpected file request")
            }
            return
        }
        precondition(auth == "Bearer demo" && url.absoluteString == "https://api.suno.com/mcp")
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let payload = try! JSONSerialization.jsonObject(with: data) as! Object
        func respond(_ value: Object) {
            let rpc: Object = ["jsonrpc": "2.0", "id": payload["id"]!, "result": value]
            deliver(try! JSONSerialization.data(withJSONObject: rpc))
        }
        switch payload["method"] as! String {
        case "initialize": respond(["protocolVersion":"2025-06-18"])
        case "notifications/initialized": deliver(Data(), 202)
        case "tools/list":
            let enabled = Self.lock.withLock { Self.advertised }
            respond(["tools": enabled ? [["name": "audio_download"]] : []])
        case "tools/call":
            let params = payload["params"] as! Object
            let args = params["arguments"] as! Object
            precondition(params["name"] as? String == "audio_download")
            precondition(args["id"] as? String == "demo-a" && args["format"] as? String == "mp3")
            switch next() {
            case .http(let code):
                precondition(args["confirm"] == nil)
                deliver(Data(), code)
            case .timeout:
                precondition(args["confirm"] as? Bool == true)
                client!.urlProtocol(self, didFailWithError: URLError(.timedOut))
            case .tool(let body, let confirmed, let failed):
                precondition(confirmed ? args["confirm"] as? Bool == true : args["confirm"] == nil)
                if failed { respond(["isError": true, "structuredContent": body]) }
                else {
                    let json = try! JSONSerialization.data(withJSONObject: body)
                    respond(["content":[["type":"text", "text":String(decoding: json, as: UTF8.self)]]])
                }
            default: fatalError("Unexpected request to MCP")
            }
        default: fatalError("Unexpected RPC method")
        }
    }
}

@main struct SunoDownloadCheck {
    static func main() async throws {
        let api = SunoClient(token: "demo", transport: DownloadMock.self)
        typealias Step = DownloadMock.Step
        let origin = "https://cdn1.suno.com/demo"
        let final = "https://audio.suno.ai/song.mp3"
        let credit = Step.tool(["status":"requires_credit", "credits_remaining": 3, "format":"mp3"])
        let ready: DownloadMock.Object = ["status":"ready", "format":"mp3", "url":origin]
        // 40 silent MPEG-1 Layer III frames. Verify the format using AVFoundation.
        var mp3 = Data()
        for _ in 0..<40 {
            mp3.append(contentsOf: [0xff, 0xfb, 0x90, 0x00])
            mp3.append(Data(count: 413))
        }

        func reject(_ sequence: [Step], confirm: Bool = false, message: String = "",
                    id: String = "demo-a", hasTool: Bool = true) async {
            DownloadMock.expect(sequence, hasTool: hasTool)
            do { _ = try await api.fetchDownload(id: id, confirm: confirm); fatalError("Expected rejection") }
            catch {
                precondition(message.isEmpty || error.localizedDescription.contains(message))
                precondition(DownloadMock.done)
            }
        }
        DownloadMock.expect([credit])
        guard case .requiresCredit(remaining: 3) = try await api.fetchDownload(id: "demo-a") else { fatalError() }
        DownloadMock.expect([credit, .tool(ready, confirmed: true),
            .cdn(origin, code: 302, headers: ["Location":final]), .cdn(final, data: mp3)])
        guard case .ready(let downloaded) = try await api.fetchDownload(id: "demo-a", confirm: true),
              downloaded == mp3 else { fatalError() }
        let delivery = "https://suno-data-uploads.s3.amazonaws.com/example.mp3"
        DownloadMock.expect([.tool(["status":"ok", "format":"mp3", "url":delivery]), .cdn(delivery, data: mp3)])
        guard case .ready(let original) = try await api.fetchDownload(id: "demo-a"),
              original == mp3 else { fatalError() }
        DownloadMock.expect([.tool(ready), .cdn(origin, data: mp3)])
        guard case .ready(let cached) = try await api.fetchDownload(id: "demo-a", confirm: true),
              cached == mp3 else { fatalError() }
        await reject([credit, .timeout], confirm: true, message: "核对")
        await reject([credit, .tool(["status":"processing"], confirmed: true)], confirm: true, message: "准备")
        await reject([credit, .tool(["status":"requires_credit"], confirmed: true)], confirm: true, message: "核对")
        await reject([.tool(["status":"requires_credit", "credits_remaining":0])], confirm: true, message: "用完")
        await reject([.tool(["status":"requires_credit", "id":"other"])], confirm: true)
        await reject([.tool(["status":"processing"])], message: "准备")
        await reject([], message: "授权", hasTool: false)
        await reject([], id: "../wrong")
        await reject([.http(402)], message: "下载次数")
        await reject([.http(403)], message: "授权")
        await reject([.tool(["reason":"plan_required", "error":"denied"], failed: true)], message: "套餐")
        await reject([.tool(["reason":"daily_limit_exceeded"], failed: true)], message: "每日")
        print("Download preflight, same-clip credit confirmation, already-owned track and no resubmission passed")

        for bad in ["https://other.s3.amazonaws.com/song.mp3", "https://suno-data-uploads.s3.amazonaws.com.invalid/a",
                    "https://cdn1.suno.com.invalid/a", "http://cdn1.suno.com/b",
                    "https://user@cdn1.suno.com/a", "https://cdn1.suno.com:8000/c"] {
            await reject([.tool(["url":bad])], message: "地址")
            await reject([.tool(ready), .cdn(origin, code: 307, headers: ["Location":bad])], message: "地址")
        }
        await reject([.tool(ready), .cdn(origin, headers: ["Content-Length": "128000001"])], message: "过大")
        await reject([credit, .tool(ready, confirmed: true), .cdn(origin, code: 403)], confirm: true, message: "下载文件")
        await reject([.tool(ready), .cdn(origin, data: Data([0,1,2]))], message: "MP3")
        DownloadMock.expect([.tool(ready), .hang])
        let stalled = Task { try await api.fetchDownload(id: "demo-a") }
        for _ in 0..<100 where !DownloadMock.done { try await Task.sleep(for: .milliseconds(10)) }
        precondition(DownloadMock.done)
        stalled.cancel()
        do { _ = try await stalled.value; fatalError("Ignored cancellation") }
        catch is CancellationError {}
        print("Signed delivery validation, safe redirects without bearer, size limit, format and cancellation passed")
    }
}
