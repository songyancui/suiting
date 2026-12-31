import Foundation
import CryptoKit
import Darwin

/// An existing ACE installation keeps its own environment. A new installation
/// is private to Suiting and contains no model weights or shell setup scripts.
enum ACERuntime {
    private struct Asset {
        let name: String
        let url: String
        let size: Int
        let sha: String
        let member: String?
        let installedSize: Int
        let installedSHA: String
    }

    // The two original, unmodified binaries are available under Apache 2.0.
    // Archive hashes are the digests on the pinned GitHub releases. Pin the
    // extracted bytes independently, including when reopening an installation.
    private static let apache = "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"
    private static let assets = [
        Asset(name: "LICENSE-APACHE-2.0.txt",
              url: "https://raw.githubusercontent.com/ACE-Music/ACE-Music-V1-Flash/v0.3.2/LICENSE",
              size: 11_358, sha: apache, member: nil, installedSize: 11_358, installedSHA: apache),
        // Pin uv so ACE's first launch can prepare MLX without an installer script.
        Asset(name: "uv",
              url: "https://github.com/astral-sh/uv/releases/download/0.13.12/uv-aarch64-apple-darwin.tar.gz",
              size: 14_648_604, sha: "d905e1a64548255c3ed1235fc933e5f7d0d5b7351d2b458c715d47577fe1412c",
              member: "uv-aarch64-apple-darwin/uv", installedSize: 28_522_672,
              installedSHA: "fb57fbc82951dbe55d3d2733ec4632fc3ce7988a546cc82b998841d56fb6c2ce"),
        Asset(name: "acemusic",
              url: "https://github.com/ACE-Music/ACE-Music-V1-Flash/releases/download/v0.3.2/acemusic-darwin-arm64.tar.gz",
              size: 4_873_688, sha: "7a6e8156911ef95fe5fb66a4d0d2a1c4b1b073caad935a5873495be19fd15595",
              member: "acemusic", installedSize: 11_462_224,
              installedSHA: "8b19774713a74c64b63a6dfb0bdb5b9c57eff19e167e62041b4312350c52f4a3")
    ]

    private enum Failure: LocalizedError {
        case folder, conflict, download, digest, extract
        var errorDescription: String? {
            switch self {
            case .folder: return "无法创建随听的运行目录，请检查权限和可用空间。"
            case .conflict: return "运行目录已有异常文件，未覆盖。请检查随听的 Runtime 文件夹。"
            case .download: return "无法从 GitHub 下载运行组件，请检查网络后重试。"
            case .digest: return "运行组件校验失败，已取消安装。"
            case .extract: return "无法解压运行组件，请检查磁盘空间后重试。"
            }
        }
    }

    private static func folder(in base: URL) -> URL {
        base.appending(path: "Runtime/ACE-0.3.2-arm64", directoryHint: .isDirectory)
    }

    static func executable(in base: URL) -> URL? {
        let fm = FileManager.default
        let installed = [fm.homeDirectoryForCurrentUser.appending(path: ".local/bin/acemusic"),
                         URL(fileURLWithPath: "/opt/homebrew/bin/acemusic"),
                         URL(fileURLWithPath: "/usr/local/bin/acemusic")]
        if let path = installed.first(where: { fm.isExecutableFile(atPath: $0.path) }) { return path }
        guard let dir = try? directory(in: base, create: false) else { return nil }
        defer { close(dir) }
        guard assets.allSatisfy({ (try? verified($0, in: dir)) == true }) else { return nil }
        return folder(in: base).appending(path: "acemusic")
    }

    static func prepare(in base: URL) async throws -> URL {
        try Task.checkCancellation()
        if let existing = executable(in: base) { return existing }
        return try await installManaged(in: base)
    }

    // An installed CLI may predate the tested Flash sampler. Use the pinned
    // binary's actual bytes, never its filename or an external server's port.
    static func supportsLiveSampler(_ executable: URL) -> Bool {
        guard executable.isFileURL, let cli = assets.first(where: { $0.name == "acemusic" }) else { return false }
        let fd = open(executable.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return (try? matches(handle, cli)) == true
    }

    /// These changes apply only to the child process running the private CLI.
    static func configure(_ env: inout [String: String], for executable: URL, in base: URL) {
        let dir = folder(in: base)
        guard executable.standardizedFileURL == dir.appending(path: "acemusic").standardizedFileURL else { return }
        for key in ["ACEMUSIC_PYTHON", "VIRTUAL_ENV", "CONDA_PREFIX", "PYTHONHOME", "PYTHONPATH"] {
            env.removeValue(forKey: key)
        }
        env["ACEMUSIC_UV"] = dir.appending(path: "uv").path
        env["ACEMUSIC_RUNTIME_DIR"] = dir.appending(path: "mlx").path
        env["UV_CACHE_DIR"] = dir.appending(path: "uv-cache").path
    }

    private static func directory(in base: URL, create: Bool, name: String? = nil) throws -> Int32 {
        guard base.isFileURL else { throw Failure.folder }
        if create { try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true) }
        let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(base.path, flags)
        guard fd >= 0 else { throw Failure.folder }
        for part in ["Runtime", name ?? folder(in: base).lastPathComponent] {
            if create, mkdirat(fd, part, 0o700) != 0 && errno != EEXIST {
                close(fd)
                throw Failure.folder
            }
            let next = openat(fd, part, flags)
            close(fd)
            var info = stat()
            guard next >= 0, fstat(next, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0 else {
                if next >= 0 { close(next) }
                throw Failure.conflict
            }
            fd = next
        }
        return fd
    }

    /// False means absent. Anything present that doesn't match is a conflict.
    private static func verified(_ asset: Asset, in dir: Int32) throws -> Bool {
        let fd = openat(dir, asset.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return false }
        guard fd >= 0 else { throw Failure.conflict }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              asset.member == nil || info.st_mode & S_IXUSR != 0,
              try matches(handle, asset) else { throw Failure.conflict }
        return true
    }

    private static func matches(_ file: FileHandle, _ asset: Asset) throws -> Bool {
        guard try file.seekToEnd() == asset.installedSize else { return false }
        try file.seek(toOffset: 0)
        var hash = SHA256()
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == asset.installedSHA
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443, url.host == "release-assets.githubusercontent.com"
            else { completionHandler(nil); return }
            completionHandler(request)
        }
    }

    private static func fetch(_ asset: Asset, using session: URLSession) async throws -> Data {
        do {
            var request = URLRequest(url: URL(string: asset.url)!)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  response.expectedContentLength == -1 || response.expectedContentLength == asset.size
            else { throw Failure.download }
            var data = Data()
            data.reserveCapacity(asset.size)
            for try await byte in bytes {
                guard data.count < asset.size else { throw Failure.digest }
                data.append(byte)
            }
            try Task.checkCancellation()
            guard data.count == asset.size,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == asset.sha
            else { throw Failure.digest }
            return data
        } catch {
            try Task.checkCancellation()
            throw error as? Failure ?? Failure.download
        }
    }

    // Extract only the pinned executable to stdout. No archive paths, symlinks,
    // permissions, installer scripts or other members are materialized on disk.
    private static func extract(_ data: Data, member: String, into file: FileHandle) throws {
        guard let archive = tmpfile() else { throw Failure.extract }
        defer { fclose(archive) }
        let input = FileHandle(fileDescriptor: fileno(archive), closeOnDealloc: false)
        try input.write(contentsOf: data)
        try input.seek(toOffset: 0)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xOzf", "-", member]
        tar.environment = ["PATH": "/usr/bin:/bin"]
        tar.standardInput = input
        tar.standardOutput = file
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw Failure.extract }
    }

    static func installManaged(in base: URL) async throws -> URL {
        try await install(assets, in: base, directoryName: folder(in: base).lastPathComponent)
        return folder(in: base).appending(path: "acemusic")
    }

    /// Use the same verified extractor for an independent MLX runtime. It does
    /// not require an ACE installation, its Python environment or a shell.
    static func installUV(in base: URL, directoryName: String) async throws -> URL {
        guard !directoryName.isEmpty, directoryName != ".", directoryName != "..",
              !directoryName.contains("/"), !directoryName.utf8.contains(0),
              let uv = assets.first(where: { $0.name == "uv" }) else { throw Failure.folder }
        try await install([uv], in: base, directoryName: directoryName)
        return base.appending(path: "Runtime").appending(path: directoryName).appending(path: "uv")
    }

    private static func install(_ assets: [Asset], in base: URL, directoryName: String) async throws {
        try Task.checkCancellation()
        let dir = try directory(in: base, create: true, name: directoryName)
        defer { close(dir) }
        let needed = try assets.filter { try !verified($0, in: dir) }
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for asset in needed {
            try Task.checkCancellation()
            let bytes = try await fetch(asset, using: session)
            let temp = ".partial-" + UUID().uuidString
            let fd = openat(dir, temp, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw Failure.folder }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close(); unlinkat(dir, temp, 0) }
            if let member = asset.member { try extract(bytes, member: member, into: file) }
            else { try file.write(contentsOf: bytes) }
            try Task.checkCancellation()
            guard try matches(file, asset) else { throw Failure.digest }
            if asset.member != nil, fchmod(fd, 0o700) != 0 { throw Failure.extract }
            try file.synchronize()
            guard renameatx_np(dir, temp, dir, asset.name, UInt32(RENAME_EXCL)) == 0
            else { throw Failure.conflict }
        }
        try Task.checkCancellation()
        for asset in assets where try !verified(asset, in: dir) { throw Failure.conflict }
    }
}
