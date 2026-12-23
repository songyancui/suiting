#if SUITING_MAGENTA
import Foundation
import Darwin
import CryptoKit

/// MRT2's exported graph requires the same MLX build as the exporter.
/// Keep both Python and the model-specific packages away from ACE and user site-packages.
enum MagentaRuntime {
    static let name = "Magenta-0.32.1-arm64"
    private static let pythonVersion = "3.13.18"
    private static let lockDigest = "24958cd97cd20c883651c290fcfc0556847f651d34149ec59d19a64969ff9913"
    private enum Failure: LocalizedError {
        case manifest, conflict, python, packages, validation, busy
        var errorDescription: String? {
            switch self {
            case .manifest: return "Magenta 的运行组件清单无效，请重新安装随听。"
            case .conflict: return "Magenta 运行目录异常，未覆盖原有文件。请检查随听的 Runtime 文件夹。"
            case .python: return "无法准备 Magenta 的独立 Python 环境，请检查网络和磁盘空间后重试。"
            case .packages: return "无法下载或校验 Magenta 运行组件，请检查网络和磁盘空间后重试。"
            case .validation: return "Magenta 运行组件未通过检查，请检查随听的 Runtime 文件夹。"
            case .busy: return "正在安装 Magenta 运行组件，请稍后重试。"
            }
        }
    }

    static func prepare(in base: URL, progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        guard let resources = Bundle.main.resourceURL else { throw Failure.manifest }
        return try await prepare(in: base, requirements: resources.appending(path: "Magenta/requirements.txt"),
                                 progress: progress)
    }

    static func prepare(in base: URL, requirements: URL, progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        try Task.checkCancellation()
        guard let lock = try? Data(contentsOf: requirements), lock.count < 65536,
              SHA256.hash(data: lock).map({ String(format: "%02x", $0) }).joined() == lockDigest
        else { throw Failure.manifest }
        progress("正在准备 Magenta 运行工具")
        let uv = try await ACERuntime.installUV(in: base, directoryName: name)
        let root = uv.deletingLastPathComponent()
        let fd = open(root.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.conflict }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        let fm = FileManager.default
        // A staged install becomes visible only once its interpreter and imports pass.
        let installed = root.appending(path: "env")
        let managed = root.appending(path: "python")
        func directoryExists(_ url: URL) throws -> Bool {
            var info = stat()
            if lstat(url.path, &info) != 0 && errno == ENOENT { return false }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0 else { throw Failure.conflict }
            return true
        }
        let hasPython = try directoryExists(managed)
        let scratch = root.appending(path: ".setup-" + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let env = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": scratch.path, "TMPDIR": scratch.path,
            "UV_PYTHON_INSTALL_DIR": managed.path, "UV_PYTHON_BIN_DIR": scratch.appending(path: "bin").path,
            "UV_CACHE_DIR": scratch.appending(path: "cache").path,
            "UV_HTTP_RETRIES": "2", "UV_HTTP_TIMEOUT": "35"
        ]
        func validate(_ folder: URL) async throws -> URL {
            let python = folder.appending(path: "bin/python")
            let expected = "python/cpython-\(pythonVersion)-macos-aarch64-none/bin/python3.13"
            guard python.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().appending(path: expected).path,
                  fm.isExecutableFile(atPath: python.path) else { throw Failure.conflict }
            let smoke = """
            import sys, mlx.core as mx, numpy, sentencepiece
            from ai_edge_litert.interpreter import Interpreter
            from safetensors import safe_open
            assert sys.prefix != sys.base_prefix and mx.__version__ == '0.32.1'
            assert mx.metal.is_available()
            """
            progress("正在检查 Magenta 运行组件")
            guard try await run(python, ["-I", "-B", "-c", smoke], env: env, at: scratch) else {
                throw Failure.validation
            }
            return python
        }
        if try directoryExists(installed) {
            guard hasPython else { throw Failure.conflict }
            return try await validate(installed)
        }
        let stage = scratch.appending(path: "env")
        let manifest = scratch.appending(path: "requirements.txt")
        try lock.write(to: manifest, options: .withoutOverwriting)
        let args = ["--no-config", "--no-progress", "--color", "never"]
        progress("正在准备 Magenta 独立环境")
        guard try await run(uv, args + ["venv", "--no-project", "--managed-python", "--relocatable",
                                        "--python", pythonVersion, stage.path], env: env, at: scratch)
        else { throw Failure.python }
        let pip = args + ["pip", "install", "--no-python-downloads", "--python", stage.appending(path: "bin/python").path,
                          "--only-binary", ":all:", "--link-mode", "hardlink", "--require-hashes", "-r", manifest.path,
                          "--default-index"]
        // All direct and transitive wheels are pinned by SHA-256, including on the mirror.
        progress("正在下载 Magenta 运行组件")
        if try await !run(uv, pip + ["https://pypi.tuna.tsinghua.edu.cn/simple"], env: env, at: scratch) {
            progress("正在从 PyPI 重试")
            guard try await run(uv, pip + ["https://pypi.org/simple"], env: env, at: scratch) else {
                throw Failure.packages
            }
        }
        _ = try await validate(stage)
        try Task.checkCancellation()
        guard renameatx_np(AT_FDCWD, stage.path, fd, "env", UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.conflict
        }
        return installed.appending(path: "bin/python")
    }

    private static func run(_ executable: URL, _ arguments: [String], env: [String: String],
                            at directory: URL) async throws -> Bool {
        try Task.checkCancellation()
        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.environment = env
        child.currentDirectoryURL = directory
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        do {
            while child.isRunning { try await Task.sleep(for: .milliseconds(100)) }
            try Task.checkCancellation()
        } catch {
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
            throw error
        }
        return child.terminationStatus == 0
    }
}
#endif
