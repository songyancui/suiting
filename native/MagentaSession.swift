#if SUITING_MAGENTA
import Foundation
import Darwin

enum MagentaFailure: LocalizedError {
    case launch, stopped, timeout, output, missing
    var errorDescription: String? {
        switch self {
        case .missing: "找不到 Magenta 运行脚本，请重新安装随听。"
        case .launch: "Magenta 启动失败，请查看运行日志。"
        case .stopped: "Magenta 已停止，请重新启用。"
        case .timeout: "Magenta 响应超时，请重新启用。"
        case .output: "无法播放 Magenta 音频，请检查输出设备。"
        }
    }
}

/// A private child, not an HTTP server. All request/reply pairs are serialized.
/// Even on cancellation drain the current second so the next reply stays aligned.
final class MagentaSession: @unchecked Sendable {
    private let child = Process()
    private let input = Pipe(), output = Pipe()
    private let io = DispatchQueue(label: "local.suiting.magenta", qos: .userInitiated)
    var isRunning: Bool { child.isRunning }
    static let bytesPerSecond = 48_000 * 2 * 2

    init(python: URL, root: URL, base: URL, worker: URL,
         onExit: @escaping @Sendable () -> Void) throws {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: worker.path) else { throw MagentaFailure.missing }
        let runtime = base.appending(path: "Runtime", directoryHint: .isDirectory)
        try fm.createDirectory(at: runtime, withIntermediateDirectories: true)
        let manifest = Dictionary(uniqueKeysWithValues: MagentaAssets.files.map { ($0.name, $0.sha) })
        let digests = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
        let logURL = runtime.appending(path: "magenta.log")
        try Data().write(to: logURL, options: .atomic)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        child.standardError = log
        child.standardInput = input
        child.standardOutput = output
        child.currentDirectoryURL = runtime
        child.executableURL = python
        child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": runtime.path,
                             "TMPDIR": fm.temporaryDirectory.path, "OMP_NUM_THREADS": "1", "LC_CTYPE": "UTF-8"]
        child.arguments = ["-I", "-B", worker.path, root.path, digests]
        child.terminationHandler = { _ in onExit() }
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1
        else { throw MagentaFailure.launch }
        try child.run()
    }

    func stop() { if child.isRunning { child.terminate() } }
    deinit { stop() }

    func waitUntilReady() async throws {
        try await withTaskCancellationHandler {
            do {
                let header = try await exchange(nil, count: 4)
                guard header == Data("MRT2".utf8), child.isRunning else { throw MagentaFailure.launch }
            } catch {
                stop()
                try Task.checkCancellation()
                throw MagentaFailure.launch
            }
        } onCancel: { self.stop() }
    }

    private func exchange(_ command: Data?, count: Int) async throws -> Data {
        try Task.checkCancellation()
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            io.async { [self] in
                do {
                    guard child.isRunning else { throw MagentaFailure.stopped }
                    if let command { try input.fileHandleForWriting.write(contentsOf: command) }
                    let fd = output.fileHandleForReading.fileDescriptor
                    var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    var bytes = Data(count: count)
                    try bytes.withUnsafeMutableBytes { raw in
                        var at = 0
                        while at < count {
                            let status = poll(&poller, 1, command == nil ? 90_000 : 30_000)
                            if status < 0 && errno == EINTR { continue }
                            if status == 0 { throw MagentaFailure.timeout }
                            guard status > 0 else { throw MagentaFailure.stopped }
                            let size = Darwin.read(fd, raw.baseAddress!.advanced(by: at), count - at)
                            if size < 0 && errno == EINTR { continue }
                            guard size > 0 else { throw MagentaFailure.stopped }
                            at += size
                        }
                    }
                    continuation.resume(returning: bytes)
                } catch {
                    stop()
                    continuation.resume(throwing: error)
                }
            }
        }
        try Task.checkCancellation()
        return data
    }

    func second(prompt: String, reset: Bool) async throws -> Data {
        struct Command: Encodable { let prompt: String; let reset: Bool; let seed: Int }
        let request = Command(prompt: String(prompt.prefix(512)), reset: reset, seed: Int.random(in: 1...Int(Int32.max)))
        var line = try JSONEncoder().encode(request)
        line.append(10)
        return try await exchange(line, count: Self.bytesPerSecond)
    }

    /// With LIVE off the deck retains normal, seekable, one-song lookahead.
    func render(_ piece: Piece, progress: @escaping @Sendable (String) -> Void) async throws -> Data {
        var pcm = Data(capacity: 60 * Self.bytesPerSecond)
        let prompt = piece.magentaPrompt
        for index in 0..<60 {
            if index % 5 == 0 { progress("Magenta · 正在生成 \(index) / 60 秒") }
            pcm.append(try await second(prompt: prompt, reset: index == 0))
        }
        return Self.wav(pcm)
    }

    /// Fade only standalone recordings. Live PCM goes straight into the player node.
    static func wav(_ pcm: Data) -> Data {
        var wav = Data(capacity: 44 + pcm.count)
        func word(_ n: Int, _ length: Int = 4) {
            for i in 0..<length { wav.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        wav.append(contentsOf: "RIFF".utf8); word(36 + pcm.count)
        wav.append(contentsOf: "WAVEfmt ".utf8); word(16); word(1, 2); word(2, 2)
        word(48_000); word(bytesPerSecond); word(4, 2); word(16, 2)
        wav.append(contentsOf: "data".utf8); word(pcm.count); wav.append(pcm)
        wav.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: Int16.self)
            let frames = min(19_200, pcm.count / 8)
            for i in 0..<frames {
                for side in 0...1 {
                    let idx = words.count - 2 - i * 2 + side
                    words[idx] = Int16(Int(words[idx]) * i / frames)
                }
            }
        }
        return wav
    }
}
#endif
