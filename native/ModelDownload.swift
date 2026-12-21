import Foundation
import CryptoKit
import Darwin

/// Only the Apple silicon MLX bundle is installed. No repository code is executed.
struct ModelDownload: Sendable {
    let root: URL
    static let revision = "24af681c6be59f85cca8213a898de2e0b854ea04"
    static let repository = "https://hf-mirror.com/ACE-Music/ACE-Music-V1-Flash"
    static let reserve: Int64 = 2_500_000_000
    static var totalBytes: Int64 { manifest.reduce(0) { $0 + $1.size } }

    struct File: Sendable {
        let name: String
        let size: Int64
        let sha: String
        let url: URL
        init(_ name: String, _ size: Int64, _ sha: String, source: String? = nil) {
            self.name = name; self.size = size; self.sha = sha
            url = URL(string: source ?? "\(ModelDownload.repository)/resolve/\(ModelDownload.revision)/\(name)")!
        }
        var leaf: String { String(name.split(separator: "/").last!) }
        var partial: String { ".suiting-\(sha).part" }
        var valid: Bool {
            let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./")
            return url.scheme == "https" && ["hf-mirror.com", "huggingface.co"].contains(url.host)
                && url.user == nil && url.password == nil && url.port == nil
                && url.path.contains("/resolve/")
                && size > 0 && sha.count == 64 && sha.allSatisfy { $0.isASCII && $0.isHexDigit }
                && name.unicodeScalars.allSatisfy(safe.contains)
                && name.components(separatedBy: "/").allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
        }
    }

    // Content digests for ordinary Git blobs and LFS objects, pinned to the revision above.
    static let manifest: [File] = [
        File("LICENSE", 14145, "a1a67b8bb86ac2b13a203a5029acf119c79b72f6e7c8715d848d5fe1316a4f16"),
        File("LICENSE-APACHE-2.0.txt", 11358, "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
        File("config.json", 1304, "5b421ab6ad6abcdfa6ca82b9025d7fb8e2492f9b3cc0650544e4cea8ea639c6c"),
        File("decoder/config.json", 144, "f1a440488800691f618fa7a8141dab9802a286f539e0a1ab6be0c885f36fd080"),
        File("decoder/weights.safetensors", 724341928, "e36eb8810b8eb80ab82de01996c911a3633eeb4b7ddb0c54c7ca469219790d77"),
        File("dit/config.json", 2580, "4a99c114858753c95bc1a11f5a5abcb3b5d3373dd9adbc8c4575ba08682979b4"),
        File("dit/tokenizer/merges.txt", 3353259, "a9d356d7bdf1ef4949e3e748e95b8e10ad9d4e2e838eddc38a0a7b6b94d1db8d"),
        File("dit/tokenizer/tokenizer.json", 12807982, "5f9e4d4901a92b997e463c1f46055088b6cca5ca61a6522d1b9f64c4bb81cb42"),
        File("dit/tokenizer/tokenizer_config.json", 16709, "49e2b6e395f959f077f1e992b338919c0d4a9732fc6e613995e06557f843500c"),
        File("dit/tokenizer/vocab.json", 6722759, "ce99b4cb2983d118806ce0a8b777a35b093e2000a503ebde25853284c9dfa003"),
        File("dit/weights.safetensors", 5875962576, "338b34787ac0dd4b35310de62f6025bd0a1fd4a33e89daf0aa602cc2f1252db9"),
        File("drafter/config.json", 1433, "d25d45ce88c30fc28690bdfafaafb12278a6db889ecb7d73529e4dc24892fa29"),
        File("drafter/model.safetensors", 3112621250, "7e7eb20cabb49896bba6128b68b96dc05a51d9af68e14969dcb048421e135ed9"),
        File("lm-mlx-4bit/chat_template.jinja", 7755, "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        File("lm-mlx-4bit/config.json", 3094, "9c1a64c681da9d30bf6cc21f8daf7b43a6fd9144ef5e211a74db1d8d4b5acd91"),
        File("lm-mlx-4bit/loop/config.json", 105, "f29204824559f53becbb0ac54f29e12ffcc2ea61339c6b63314dbffe9e66a4cf"),
        File("lm-mlx-4bit/loop/weights.safetensors", 8397032, "c89242cc2f040dc5c845f7c200cc2eb699a5158362968727b1d09ee0beb42c75"),
        File("lm-mlx-4bit/model.safetensors", 1096873622, "c5386ed0a8bc4a2d5dc6861d1d1088c7c350e69e58c2ae2fc2b191955b683208"),
        File("lm-mlx-4bit/preprocessor_config.json", 390, "27225450ac9c6529872ee1924fcb0962ff5634834f817040f444118116f4e516"),
        File("lm-mlx-4bit/processor_config.json", 1192, "d601e2fe0de1bc11852de3aa843f01a1677ca84f4dc743916c9ce4b8d30fb384"),
        File("lm-mlx-4bit/tokenizer.json", 26084173, "180dc437638af067d84fa6fc44cc14a0073785b6451684dd2a0c25115b4814e9"),
        File("lm-mlx-4bit/tokenizer_config.json", 1167, "1c1b379d36cfe15f429377390bbd59f8668051231a5e1ffe0ea0ee32ca3f8937"),
    ]
    let files: [File]
    private let version: String
    private let transport: URLProtocol.Type?
    init(root: URL, files: [File] = Self.manifest, revision: String = Self.revision) {
        self.root = root
        self.files = files
        version = revision
        transport = nil
    }
    // Allows deterministic offline HTTP tests without making the production endpoint configurable.
    init(root: URL, testFiles: [File], transport: URLProtocol.Type?, revision: String = Self.revision) {
        self.root = root
        self.files = testFiles
        version = revision
        self.transport = transport
    }

    private var stamp: Data {
        Data(([version] + files.map { "\($0.sha) \($0.name)" }).joined(separator: "\n").utf8)
    }
    private var stampName: String { ".suiting-installed-\(version)" }
    var allBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    private func folder(create: Bool) throws -> Directory {
        guard root.isFileURL, !version.isEmpty, version.utf8.count < 180,
              version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
              !files.isEmpty, files.allSatisfy(\.valid),
              Set(files.map(\.name)).count == files.count else { throw Failure.unsafe }
        if create { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        return try Directory(fd: Darwin.open(root.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
    }

    func existingBytes() -> Int64 {
        inventory().values.reduce(0, +)
    }

    func inventory() -> [String: Int64] {
        guard let dir = try? folder(create: false) else { return [:] }
        return files.reduce(into: [:]) { result, file in
            result[file.name] = (try? dir.parent(of: file, create: false).count(file)) ?? 0
        }
    }

    /// A read-only probe for a folder prepared by the official runtime, without our marker.
    /// Only inference assets are required. A Hugging Face cache snapshot can use symlinks.
    func hasRuntimeFiles() -> Bool {
        guard root.isFileURL, files.allSatisfy(\.valid) else { return false }
        let assets = files.filter { $0.name.contains("/") }
        return !assets.isEmpty && assets.allSatisfy { file in
            var info = stat()
            return stat(root.appendingPathComponent(file.name).path, &info) == 0
                && info.st_mode & S_IFMT == S_IFREG && info.st_size == file.size
        }
    }

    func isInstalled() -> Bool {
        do {
            let dir = try folder(create: false)
            guard try dir.stamped(stampName, data: stamp) else { return false }
            for file in files {
                let parent = try dir.parent(of: file, create: false)
                guard try parent.size(file.leaf) == file.size else { return false }
            }
            return true
        } catch { return false }
    }

    func install(progress: @escaping @Sendable (Int64, String) -> Void) async throws {
        try Task.checkCancellation()
        let dir = try folder(create: true)
        // Older versions take LOCK_EX on the entire folder. New versions may share
        // that folder, but each installation marker has only one writer.
        guard flock(dir.fd, LOCK_SH | LOCK_NB) == 0 else { throw Failure.busy }
        defer { _ = flock(dir.fd, LOCK_UN) }
        guard let lease = try dir.claim(".suiting-install-\(version).lock") else { throw Failure.busy }
        defer { try? lease.close() }
        let hasStamp = try dir.stamped(stampName, data: stamp)
        let destinations = try files.map { ($0, try dir.parent(of: $0, create: true)) }
        // Re-read sizes because a sibling model can advance shared files while
        // we're downloading its distinct weights. Never count a partial twice.
        @Sendable func received() throws -> Int64 {
            try destinations.reduce(0) { try $0 + $1.1.count($1.0) }
        }
        let total = allBytes
        try Self.checkSpace(dir.fd, remaining: total - received())
        func verify(_ file: File, _ parent: Directory) throws {
            progress(try received(), "校验 \(file.name)")
            let handle = try parent.openFile(file.leaf)
            defer { try? handle.close() }
            guard try Self.matches(handle, file) else { throw Failure.conflict(file.name) }
        }
        // Validate existing files first so a foreign file never gets replaced or triggers a large download.
        var jobs: [(File, Directory)] = []
        for (file, parent) in destinations {
            try Task.checkCancellation()
            if try parent.size(file.leaf) == nil { jobs.append((file, parent)); continue }
            try verify(file, parent)
        }
        while !jobs.isEmpty {
            var deferred: [(File, Directory)] = []
            for (file, parent) in jobs {
                try Task.checkCancellation()
                // Skip contested shared assets and download the other files now.
                // After cancellation or failure a sibling can resume this same partial.
                guard let claim = try parent.claim(".suiting-\(file.sha).lock") else {
                    deferred.append((file, parent))
                    continue
                }
                defer { try? claim.close() }
                if try parent.size(file.leaf) != nil {
                    try verify(file, parent)
                    continue
                }
                try Self.checkSpace(dir.fd, remaining: total - received())
                try await download(file, parent: parent) { detail in
                    if let bytes = try? received() { progress(bytes, detail) }
                }
            }
            if deferred.count == jobs.count {
                progress(try received(), "正在下载共用文件")
                try await Task.sleep(for: .milliseconds(250))
            }
            jobs = deferred
        }
        try Task.checkCancellation()
        if !hasStamp { try dir.writeStamp(stampName, data: stamp) }
        guard isInstalled() else { throw Failure.unsafe }
        progress(total, "校验完成")
    }

    private func download(_ file: File, parent: Directory,
                          progress: @escaping @Sendable (String) -> Void) async throws {
        let temp = try parent.partial(file)
        defer { try? temp.close() }
        for attempt in 0..<4 {
            try Task.checkCancellation()
            let position = try temp.seekToEnd()
            guard position <= file.size else { throw Failure.unsafe }
            let offset = Int64(position)
            do {
                if offset < file.size {
                    try Self.checkSpace(parent.fd, remaining: file.size - offset)
                    progress(file.name)
                    let transfer = Stream(file: file, handle: temp, offset: offset, transport: transport) { _ in
                        progress(file.name)
                    }
                    try await transfer.run(useOrigin: transport == nil && attempt % 2 == 1)
                }
                try Task.checkCancellation()
                try temp.synchronize()
                progress("校验 \(file.name)")
                guard try Self.matches(temp, file) else {
                    try temp.truncate(atOffset: 0)
                    progress("校验失败 · \(file.name)")
                    throw Failure.digest(file.name)
                }
                try Task.checkCancellation()
                try parent.commit(file.partial, as: file.leaf, handle: temp)
                return
            } catch {
                try Task.checkCancellation()
                let retry = (error as? Failure)?.retry ?? (error is URLError)
                guard retry, attempt < 3 else { throw error }
                progress("正在重试 · \(file.name)")
                try await Task.sleep(nanoseconds: UInt64(500_000_000 << attempt))
            }
        }
    }

    private static func matches(_ handle: FileHandle, _ file: File) throws -> Bool {
        guard try handle.seekToEnd() == file.size else { return false }
        try handle.seek(toOffset: 0)
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty else { return false }
                hash.update(data: block)
                return true
            }
            if !consumed { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha
    }

    fileprivate static func checkSpace(_ fd: Int32, remaining: Int64) throws {
        var stats = statfs()
        guard fstatfs(fd, &stats) == 0 else { throw ioError() }
        guard Int64(stats.f_bavail) * Int64(stats.f_bsize) >= remaining + reserve else {
            throw Failure.space(remaining + reserve)
        }
    }
}

private func ioError() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

private enum Failure: LocalizedError {
    case busy, unsafe, space(Int64), conflict(String), digest(String), http(Int, String), invalid, interrupted
    var retry: Bool {
        switch self {
        case .http(let code, _): return [403, 404, 408, 429].contains(code) || code >= 500
        case .interrupted: return true
        default: return false
        }
    }
    var errorDescription: String? {
        switch self {
        case .busy: return "另一个任务正在下载该模型。"
        case .unsafe: return "模型目录或临时文件异常，未覆盖已有文件。"
        case .space(let need): return String(format: "磁盘空间不足，需约 %.2f GB 可用空间，含 2.5 GB 预留。", Double(need) / 1e9)
        case .conflict(let path): return "已有文件与模型不符，已保留原文件：\(path)"
        case .digest(let path): return "校验失败，请重试下载：\(path)"
        case .http(let code, let path): return "模型下载返回 HTTP \(code)：\(path)"
        case .invalid: return "镜像返回的下载地址或数据范围无效。"
        case .interrupted: return "下载中断，已保留进度。"
        }
    }
}

/// Every repository-relative path is walked from a held directory descriptor. Never follow
/// symlinks, even between the initial scan and the final, no-replace rename.
private final class Directory: Sendable {
    let fd: Int32
    init(fd: Int32) throws {
        guard fd >= 0 else { throw ioError() }
        self.fd = fd
    }
    deinit { _ = Darwin.close(fd) }

    func parent(of file: ModelDownload.File, create: Bool) throws -> Directory {
        var current = self
        for component in file.name.split(separator: "/").dropLast() {
            let name = String(component)
            if create && mkdirat(current.fd, name, 0o700) < 0 && errno != EEXIST { throw ioError() }
            current = try Directory(fd: openat(current.fd, name, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW))
        }
        return current
    }

    func size(_ name: String) throws -> Int64? {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw ioError() }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.unsafe }
        return info.st_size
    }

    func openFile(_ name: String, flags: Int32 = O_RDONLY) throws -> FileHandle {
        let raw = openat(fd, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard raw >= 0 else { throw ioError() }
        let output = FileHandle(fileDescriptor: raw, closeOnDealloc: true)
        var info = stat()
        guard fstat(raw, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              flags == O_RDONLY || (info.st_nlink == 1 && info.st_uid == geteuid())
        else { throw Failure.unsafe }
        return output
    }

    // Keep the zero-byte lock inode stable across partial-to-final renames.
    // The kernel releases the lock when its owner closes the handle or exits.
    func claim(_ name: String) throws -> FileHandle? {
        // On APFS, two simultaneous O_CREAT calls can race and return ENOENT.
        // Create exclusively; the loser opens the inode created by the winner.
        let handle: FileHandle
        do { handle = try openFile(name, flags: O_RDWR | O_CREAT | O_EXCL) }
        catch let error as POSIXError where error.code == .EEXIST {
            handle = try openFile(name, flags: O_RDWR)
        }
        if flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 { return handle }
        let code = errno
        try? handle.close()
        guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return nil
    }

    // Only the app's staging files are writable. A coincidentally matching filename
    // without our extended attribute is a conflict, never a candidate for truncation.
    func partial(_ file: ModelDownload.File) throws -> FileHandle {
        let fresh = try size(file.partial) == nil
        let handle = try openFile(file.partial, flags: fresh ? O_RDWR | O_CREAT | O_EXCL : O_RDWR)
        let tag = "local.suiting.flash-part"
        let id = Array(file.sha.utf8)
        if fresh {
            guard fsetxattr(handle.fileDescriptor, tag, id, id.count, 0, XATTR_CREATE) == 0 else {
                let error = ioError()
                _ = unlinkat(fd, file.partial, 0)
                throw error
            }
        } else {
            var bytes = [UInt8](repeating: 0, count: id.count)
            guard fgetxattr(handle.fileDescriptor, tag, &bytes, bytes.count, 0, 0) == id.count, bytes == id
            else { throw Failure.unsafe }
        }
        return handle
    }

    func count(_ file: ModelDownload.File) throws -> Int64 {
        if let length = try size(file.leaf) {
            guard length == file.size else { throw Failure.conflict(file.name) }
            return length
        }
        guard let length = try size(file.partial) else {
            // The atomic rename may have landed between the two stat calls.
            guard let final = try size(file.leaf) else { return 0 }
            guard final == file.size else { throw Failure.conflict(file.name) }
            return final
        }
        guard length <= file.size else { throw Failure.unsafe }
        return length
    }

    func commit(_ from: String, as to: String, handle: FileHandle) throws {
        var a = stat(), b = stat()
        guard fstat(handle.fileDescriptor, &a) == 0, a.st_nlink == 1,
              fstatat(fd, from, &b, AT_SYMLINK_NOFOLLOW) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev
        else { throw Failure.unsafe }
        guard renameatx_np(fd, from, fd, to, UInt32(RENAME_EXCL)) == 0 else { throw ioError() }
    }

    func stamped(_ name: String, data: Data) throws -> Bool {
        guard let count = try size(name) else { return false }
        guard count == data.count else { throw Failure.unsafe }
        let reader = try openFile(name)
        defer { try? reader.close() }
        guard try reader.read(upToCount: data.count) == data else { throw Failure.unsafe }
        return true
    }

    func writeStamp(_ name: String, data: Data) throws {
        let temp = ".suiting-" + UUID().uuidString
        let handle = try openFile(temp, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try commit(temp, as: name, handle: handle)
        } catch {
            _ = unlinkat(fd, temp, 0)
            throw error
        }
    }
}

/// URLSession's serial delegate queue writes directly to the partial file. No full-file
/// memory buffer or second multi-GB temporary download is needed. Cancellation is synchronized
/// with task creation; the file is not closed until the delegate has drained.
private final class Stream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let file: ModelDownload.File
    let handle: FileHandle
    let transport: URLProtocol.Type?
    let progress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var offset: Int64
    private var checkedAt: Int64
    private var lastUpdate = 0.0
    private var failure: Error?
    private var accepted = false

    init(file: ModelDownload.File, handle: FileHandle, offset: Int64,
         transport: URLProtocol.Type?, progress: @escaping @Sendable (Int64) -> Void) {
        self.file = file; self.handle = handle; self.offset = offset
        self.transport = transport; self.progress = progress; self.checkedAt = offset
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func run(useOrigin: Bool) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let config = URLSessionConfiguration.ephemeral
                config.urlCache = nil
                config.urlCredentialStorage = nil
                config.httpCookieStorage = nil
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 12 * 3600
                if let transport { config.protocolClasses = [transport] }
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                var location = URLComponents(url: file.url, resolvingAgainstBaseURL: false)!
                if useOrigin { location.host = "huggingface.co" }
                let current = session.dataTask(with: request(location.url!))
                continuation = c
                lock.withLock {
                    task = current
                    current.resume()
                    if cancelled { current.cancel() }
                }
            }
        } onCancel: {
            self.lock.withLock {
                self.cancelled = true
                self.task?.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest redirected: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = redirected.url, url.scheme == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              ["hf-mirror.com", "huggingface.co", "hf.co"].contains(where: { host == $0 || host.hasSuffix("." + $0) })
        else { failure = Failure.invalid; completionHandler(nil); return }
        completionHandler(request(url))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
            switch http.statusCode {
            case 206:
                let expected = "bytes \(offset)-\(file.size - 1)/\(file.size)"
                guard http.value(forHTTPHeaderField: "Content-Range") == expected else { throw Failure.invalid }
            case 200:
                // Some servers ignore Range. Only rewind after confirming a full-size response.
                if offset > 0 {
                    guard http.expectedContentLength == file.size else { throw Failure.invalid }
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    offset = 0; checkedAt = 0; progress(0)
                }
            default: throw Failure.http(http.statusCode, file.name)
            }
            guard http.expectedContentLength < 0 || http.expectedContentLength == file.size - offset
            else { throw Failure.invalid }
            accepted = true
            completionHandler(.allow)
        } catch { failure = error; completionHandler(.cancel) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, accepted else { return }
        do {
            guard offset + Int64(data.count) <= file.size else { throw Failure.invalid }
            if offset - checkedAt >= 32 * 1024 * 1024 {
                try ModelDownload.checkSpace(handle.fileDescriptor, remaining: file.size - offset)
                checkedAt = offset
            }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUpdate > 0.15 || offset == file.size { progress(offset); lastUpdate = now }
        } catch { failure = error; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        let stopped = lock.withLock { self.task = nil; return cancelled }
        defer { continuation = nil }
        if stopped { continuation?.resume(throwing: CancellationError()) }
        else if let problem = failure ?? error { continuation?.resume(throwing: problem) }
        else if !accepted || offset != file.size { continuation?.resume(throwing: Failure.interrupted) }
        else { continuation?.resume() }
    }
}
