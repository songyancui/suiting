// swiftc -swift-version 5 -target arm64-apple-macosx14.0 native/{ModelDownload.swift,tools/DownloadCheck.swift} -o /tmp/SuitingDownloadCheck
// Optional --live fetches only the 1,304-byte config.json via hf-mirror.com.
import Foundation
import CryptoKit
import Darwin

private final class MockHTTP: URLProtocol, @unchecked Sendable {
    enum Mode { case success, hang, badRange, full, corrupt, transient }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var mode = Mode.success
    nonisolated(unsafe) private static var offsets = [Int]()
    static let payload = Data(repeating: 82, count: 262144)
    static let prefix = 131072
    static func respond(_ new: Mode) { lock.withLock { mode = new; offsets.removeAll() } }
    static var requests: [Int] { lock.withLock { offsets } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        precondition(request.url!.host == "hf-mirror.com")
        precondition(request.url!.path.contains("/resolve/\(ModelDownload.revision)/"))
        let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
        let offset = Int(range.dropFirst(6).dropLast())!
        let mode = Self.lock.withLock {
            Self.offsets.append(offset)
            let current = Self.mode
            if current == .transient { Self.mode = .success }
            return current
        }
        let total = Self.payload.count
        let code = mode == .transient ? 503 : offset > 0 && mode != .full ? 206 : 200
        let start = code == 206 ? offset : 0
        var headers = ["Content-Length": String(total - start)]
        if code == 206 { headers["Content-Range"] = "bytes \(mode == .badRange ? 1 : start)-\(total - 1)/\(total)" }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if mode == .hang {
            client?.urlProtocol(self, didLoad: Self.payload.prefix(Self.prefix))
            return
        }
        if code != 503 {
            var data = Self.payload.dropFirst(start)
            if mode == .corrupt { data[data.startIndex] ^= 1 }
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main struct DownloadCheck {
    static func until(_ condition: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("timed out at \(line)")
    }

    static func sharedDirectory(_ base: URL, sha: String) async throws {
        let size = Int64(MockHTTP.payload.count)
        func step(_ root: URL, _ name: String) -> ModelDownload {
            let files = ["common", name].map { ModelDownload.File("step15/\($0)/data.bin", size, sha) }
            return ModelDownload(root: root, testFiles: files, transport: MockHTTP.self, revision: name)
        }
        let root = base.appending(path: "shared")
        let turbo = step(root, "turbo"), sft = step(root, "sft")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
        let locked = try await reportedError(turbo)
        precondition(locked.contains("另一个任务") && flock(fd, LOCK_UN) == 0)

        // Leave Turbo hanging halfway through a shared file. SFT must independently
        // reach its own file, including after a checksum failure and pause.
        MockHTTP.respond(.hang)
        let owner = Task { try await turbo.install { _,_ in } }
        defer { owner.cancel() }
        try await until { turbo.existingBytes() == MockHTTP.prefix }
        MockHTTP.respond(.corrupt)
        let corrupt = try await reportedError(sft)
        precondition(corrupt.contains("校验失败") && MockHTTP.requests == [0])
        MockHTTP.respond(.success)
        let other = Task { try await sft.install { _,_ in } }
        defer { other.cancel() }
        try await until { FileManager.default.fileExists(atPath: root.appending(path: "step15/sft/data.bin").path) }
        precondition(!sft.isInstalled() && !turbo.isInstalled() && MockHTTP.requests == [0])
        precondition(sft.existingBytes() == size + Int64(MockHTTP.prefix))
        other.cancel()
        do { try await other.value; fatalError("waiting task ignored cancellation") } catch is CancellationError {}
        precondition(turbo.existingBytes() == MockHTTP.prefix)
        let successor = Task { try await sft.install { _,_ in } }
        defer { successor.cancel() }
        owner.cancel()
        do { try await owner.value; fatalError("owner ignored cancellation") } catch is CancellationError {}
        try await successor.value
        precondition(MockHTTP.requests == [0, MockHTTP.prefix])
        precondition(sft.isInstalled() && !turbo.isInstalled() && turbo.existingBytes() == size)
        try await turbo.install { _,_ in }
        precondition(MockHTTP.requests == [0, MockHTTP.prefix, 0] && turbo.isInstalled() && sft.isInstalled())

        // A fresh concurrent pair shares exactly one transfer. Neither task can
        // claim the other installation unless all of its own files also match.
        let fresh = base.appending(path: "pair")
        let one = step(fresh, "turbo"), two = step(fresh, "sft")
        MockHTTP.respond(.success)
        async let a: Void = one.install { _,_ in }
        async let b: Void = two.install { _,_ in }
        _ = try await (a, b)
        precondition(MockHTTP.requests == [0, 0, 0] && one.isInstalled() && two.isInstalled())
        print("Parallel presets, one shared transfer, independent error/retry, cancellation, takeover and legacy lock passed")
    }

    static func reportedError(_ target: ModelDownload) async throws -> String {
        do {
            try await target.install { _,_ in }
            fatalError("expected failure")
        } catch { return error.localizedDescription }
    }
    static func interrupt(_ target: ModelDownload) async throws {
        MockHTTP.respond(.hang)
        let task = Task { try await target.install { _,_ in } }
        for _ in 0..<300 {
            if target.existingBytes() == MockHTTP.prefix { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        if target.existingBytes() != MockHTTP.prefix {
            task.cancel()
            do { try await task.value } catch { fatalError("interruption: \(error), bytes \(target.existingBytes()), requests \(MockHTTP.requests)") }
        }
        let conflict = try await reportedError(target)
        precondition(conflict.contains("另一个任务"))
        task.cancel()
        do { try await task.value; fatalError("cancel ignored") } catch is CancellationError {}
        precondition(target.existingBytes() == MockHTTP.prefix && !target.isInstalled())
    }
    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Suiting-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = MockHTTP.payload
        let sha = SHA256.hash(data: fixture).map { String(format:"%02x", $0) }.joined()
        let name = "a/b/data.bin"
        func test(_ id: String, _ path: String? = nil) -> ModelDownload {
            let file = ModelDownload.File(path ?? name, Int64(fixture.count), sha)
            return ModelDownload(root: temp.appendingPathComponent(id), testFiles: [file], transport: MockHTTP.self)
        }
        precondition(ModelDownload.totalBytes == 10_867_225_957)
        precondition(ModelDownload.manifest.count == 22)
        precondition(ModelDownload.manifest.filter { $0.name.contains("/") }.count == 19)
        let target = test("resume")
        try await interrupt(target)
        MockHTTP.respond(.badRange)
        let invalid = try await reportedError(target)
        precondition(invalid.contains("范围无效") && target.existingBytes() == MockHTTP.prefix)
        MockHTTP.respond(.success)
        try await target.install { _,_ in }
        precondition(MockHTTP.requests == [MockHTTP.prefix] && target.isInstalled())
        precondition(target.hasRuntimeFiles() && target.existingBytes() == fixture.count)
        let result = try Data(contentsOf: target.root.appendingPathComponent(name))
        precondition(result == fixture)
        try await target.install { _,_ in }
        precondition(MockHTTP.requests == [MockHTTP.prefix])
        try Data([1]).write(to: target.root.appendingPathComponent(name))
        precondition(!target.isInstalled() && !target.hasRuntimeFiles())
        print("Cancellation, concurrent install, invalid range, resume and installed state passed")
        let reset = test("full")
        try await interrupt(reset)
        MockHTTP.respond(.full)
        try await reset.install { _,_ in }
        precondition(MockHTTP.requests == [MockHTTP.prefix] && reset.isInstalled())
        let bad = test("bad")
        MockHTTP.respond(.corrupt)
        let problem = try await reportedError(bad)
        precondition(problem.contains("校验失败") && bad.existingBytes() == 0 && !bad.isInstalled())
        precondition(!FileManager.default.fileExists(atPath: bad.root.appendingPathComponent(name).path))
        MockHTTP.respond(.transient)
        try await bad.install { _,_ in }
        precondition(MockHTTP.requests == [0,0] && bad.isInstalled())
        print("Server ignoring Range, wrong SHA-256 and HTTP retry passed")
        MockHTTP.respond(.success)
        let foreign = test("foreign")
        let final = foreign.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data(repeating: 9, count: fixture.count)
        try bytes.write(to: final)
        let conflict = try await reportedError(foreign)
        let untouched = try Data(contentsOf: final)
        precondition(conflict.contains("保留原文件") && untouched == bytes)
        _ = try await reportedError(test("traversal","../outside"))
        let link = test("symlink")
        try FileManager.default.createDirectory(at: link.root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link.root.appendingPathComponent("a"), withDestinationURL: temp)
        _ = try await reportedError(link)
        precondition(!FileManager.default.fileExists(atPath: temp.appendingPathComponent("b").path))
        precondition(MockHTTP.requests.isEmpty)
        print("Foreign target, traversal and symlink protection passed")
        try await sharedDirectory(temp, sha: sha)
        if CommandLine.arguments.contains("--live") {
            let config = ModelDownload.manifest.first { $0.name == "config.json" }!
            precondition(config.size == 1304)
            let live = ModelDownload(root: temp.appendingPathComponent("live"), testFiles: [config], transport: nil)
            try await live.install { _,_ in }
            precondition(live.isInstalled() && live.existingBytes() == 1304)
            print("hf-mirror.com pinned config.json fetched, SHA-256 verified")
        }
    }
}
