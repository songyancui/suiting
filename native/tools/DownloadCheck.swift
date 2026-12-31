// swiftc -DSILENT_UI_TEST -swift-version 5 -target arm64-apple-macosx14.0 native/{ModelDownload.swift,tools/DownloadCheck.swift} -o /tmp/SuitingDownloadCheck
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
    #if SILENT_UI_TEST
    static func reuse(_ base: URL, sha: String) async throws {
        let fm = FileManager.default
        let size = Int64(MockHTTP.payload.count)
        let weight = ModelDownload.File("runtime/model.safetensors", size, sha)
        let license = ModelDownload.File("LICENSE", size, sha)
        let source = base.appending(path: "selected")
        let origin = source.appending(path: weight.name)
        let oldPartial = origin.appendingPathExtension("part")
        func package(_ name: String) -> ModelDownload {
            ModelDownload(root: base.appending(path: name), testFiles: [weight, license], transport: MockHTTP.self)
        }
        func rejected(_ target: ModelDownload, from folder: URL, _ message: String = "", line: Int = #line) async {
            do {
                _ = try await target.reuseExistingFiles(from: folder) { _,_ in }
                fatalError("unexpected reuse at \(line)")
            } catch {
                precondition(message.isEmpty || error.localizedDescription.contains(message), "\(line) \(error)")
            }
        }
        func checkBytes(_ url: URL, _ expected: Data, line: Int = #line) throws {
            let bytes = try Data(contentsOf: url)
            precondition(bytes == expected, "file changed at \(line)")
        }
        try fm.createDirectory(at: origin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try MockHTTP.payload.write(to: origin)
        // Official downloaders can leave an extra hard link with a .part suffix.
        try fm.linkItem(at: origin, to: oldPartial)
        let target = package("imported")
        let final = target.root.appending(path: weight.name)
        MockHTTP.respond(.success)
        let reused = try await target.reuseExistingFiles(from: source) { _,_ in }
        precondition(reused == size && target.existingBytes() == size && !target.isInstalled())
        precondition(!fm.fileExists(atPath: final.appendingPathExtension("part").path))
        var original = stat(), copy = stat()
        precondition(lstat(origin.path, &original) == 0 && lstat(final.path, &copy) == 0)
        precondition(original.st_nlink == 2 && copy.st_nlink == 1 && original.st_ino != copy.st_ino)
        let again = try await target.reuseExistingFiles(from: source) { _,_ in }
        precondition(again == 0 && MockHTTP.requests.isEmpty)
        let bad = Data(repeating: 12, count: Int(size))
        let writer = try FileHandle(forWritingTo: origin)
        try writer.write(contentsOf: bad)
        try writer.close()
        try checkBytes(final, MockHTTP.payload)
        try checkBytes(oldPartial, bad)
        let corrupt = package("corrupt-source")
        await rejected(corrupt, from: source, "不匹配")
        precondition(corrupt.existingBytes() == 0 && !corrupt.isInstalled())
        let names = try fm.contentsOfDirectory(atPath: corrupt.root.appending(path: "runtime").path)
        precondition(!names.contains { $0.hasPrefix(".suiting-reuse-") })
        try MockHTTP.payload.write(to: origin)
        let none = base.appending(path: "metadata")
        try fm.createDirectory(at: none, withIntermediateDirectories: true)
        try MockHTTP.payload.write(to: none.appending(path: "LICENSE"))
        await rejected(package("nothing"), from: none, "没有找到")
        await rejected(package("selected"), from: source, "互相包含")
        await rejected(package("selected/nested"), from: source, "互相包含")
        await rejected(ModelDownload(root: base, testFiles: [weight], transport: MockHTTP.self),
                       from: source, "互相包含")
        let link = base.appending(path: "link")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        await rejected(package("link-out"), from: link)
        await rejected(package("link/escaped"), from: source)
        let tree = base.appending(path: "tree")
        try fm.createDirectory(at: tree, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: tree.appending(path: "runtime"),
                                  withDestinationURL: origin.deletingLastPathComponent())
        await rejected(package("through-link"), from: tree)
        let alias = none.appending(path: weight.name)
        try fm.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: origin)
        await rejected(package("leaf-link"), from: none)
        precondition(!fm.fileExists(atPath: source.appending(path: "nested").path))
        precondition(!fm.fileExists(atPath: source.appending(path: "escaped").path))
        let conflict = package("conflict")
        let existing = conflict.root.appending(path: weight.name)
        try fm.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bad.write(to: existing)
        await rejected(conflict, from: source, "保留原文件")
        try checkBytes(existing, bad)
        let low = package("space")
        let saved = ModelDownload.reserve
        ModelDownload.reserve = Int64.max / 2
        await rejected(low, from: source, "还需")
        ModelDownload.reserve = saved
        precondition(low.existingBytes() == 0 && !low.isInstalled())
        let cancelled = package("cancel")
        let stop = Task {
            try await cancelled.reuseExistingFiles(from: source) { _,_ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await stop.value; fatalError("reuse ignored cancellation") } catch is CancellationError {}
        precondition(cancelled.existingBytes() == 0 && MockHTTP.requests.isEmpty)
        // Only an explicit install is allowed to fetch the missing static file.
        try await target.install { _,_ in }
        try await target.verifyInstallation()
        precondition(target.isInstalled() && MockHTTP.requests == [0])
        let paused = package("paused")
        MockHTTP.respond(.hang)
        let task = Task { try await paused.install { _,_ in } }
        defer { task.cancel() }
        try await until { paused.existingBytes() == MockHTTP.prefix }
        await rejected(paused, from: source, "另一个任务")
        task.cancel()
        do { try await task.value; fatalError("download ignored cancellation") } catch is CancellationError {}
        MockHTTP.respond(.success)
        let resumed = try await paused.reuseExistingFiles(from: source) { _,_ in }
        precondition(resumed == size && paused.existingBytes() == size && MockHTTP.requests.isEmpty)
        let partial = paused.root.appending(path: "runtime").appending(path: weight.partial)
        try checkBytes(partial, Data(MockHTTP.payload.prefix(MockHTTP.prefix)))
        try checkBytes(origin, MockHTTP.payload)
        print("PASS read-only APFS reuse, independent clone, digest, overlap, links, no network, reserve, locks, cancellation, partial and explicit completion")
    }

    // Exercise the actual preflight without filling any volume or touching the user's models.
    static func checkInsufficientSpace(_ target: ModelDownload, partial: Int) async throws {
        let reserve = ModelDownload.reserve
        defer { ModelDownload.reserve = reserve }
        ModelDownload.reserve = Int64.max / 2
        MockHTTP.respond(.success)
        do {
            try await target.install { _,_ in }
            fatalError("low space did not stop transfer")
        } catch let space as DownloadSpace {
            precondition(space.insufficient && space.remaining == Int64(MockHTTP.payload.count - partial))
            precondition(MockHTTP.requests.isEmpty && target.existingBytes() == partial && !target.isInstalled())
        }
    }
    #endif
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
        #if SILENT_UI_TEST
        let originalReserve = ModelDownload.reserve
        precondition(originalReserve == 2_500_000_000)
        let needed = originalReserve + Int64(fixture.count)
        precondition(DownloadSpace(remaining: Int64(fixture.count), available: needed - 1).insufficient)
        precondition(!DownloadSpace(remaining: Int64(fixture.count), available: needed).insufficient)
        defer { ModelDownload.reserve = originalReserve }
        try await checkInsufficientSpace(target, partial: 0)
        // Only the 256 KiB in-process HTTP fixtures use a smaller safety margin.
        if let free = ModelVolume.read(at: temp)?.available, free < originalReserve + 16_000_000 {
            ModelDownload.reserve = 16_000_000
        }
        try await reuse(temp.appending(path: "reuse"), sha: sha)
        #endif
        try await interrupt(target)
        #if SILENT_UI_TEST
        try await checkInsufficientSpace(target, partial: MockHTTP.prefix)
        print("2.5 GB boundary, no request on shortage and preserved partial download passed")
        #endif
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
        try await target.verifyInstallation()
        var edited = fixture
        edited[0] ^= 1
        let installedFile = target.root.appendingPathComponent(name)
        try edited.write(to: installedFile)
        do {
            try await target.verifyInstallation()
            fatalError("same-size edit reached inference")
        } catch {
            precondition(error.localizedDescription.contains(name) && error.localizedDescription.contains("重新下载"))
        }
        let preserved = try Data(contentsOf: installedFile)
        precondition(preserved == edited && MockHTTP.requests == [MockHTTP.prefix])
        try fixture.write(to: installedFile)
        try await target.verifyInstallation()
        print("Pre-launch digest rejected a same-size edit without overwriting it, restored file passed")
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
        #if SILENT_UI_TEST
        ModelDownload.reserve = originalReserve
        #endif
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
