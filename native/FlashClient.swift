import AVFoundation
import Foundation

enum LocalModel: String, CaseIterable, Identifiable, Sendable {
    // The release catalog and persisted IDs use the same closed set.
    case flash
    #if SUITING_MAGENTA
    case magenta
    #endif
    case turbo, sft
    var id: String { rawValue }
    var shortName: String {
        switch self {
        #if SUITING_MAGENTA
        case .magenta: "Magenta"
        #endif
        case .flash: "Flash"
        case .turbo: "Turbo"
        case .sft: "SFT"
        }
    }
    var name: String {
        switch self {
        #if SUITING_MAGENTA
        case .magenta: "Magenta RT 2 Small"
        #endif
        case .flash: "ACE Music V1 Flash"
        case .turbo, .sft: "ACE-Step 1.5 \(shortName)"
        }
    }

    // Magenta uses a separate streaming runtime, never an ACE model or service.
    var arguments: [String] {
        switch self {
        #if SUITING_MAGENTA
        case .magenta: []
        #endif
        case .flash: ["--model", "flash", "--bits", "4"]
        case .turbo, .sft:
            ["--model", "ace-step-1.5", "--step-dit", rawValue, "--step-lm", "0.6B", "--step-vae", "official"]
        }
    }

    static func identify(_ config: Data) throws -> LocalModel? {
        struct Configuration: Decodable {
            let model, lm, dit, vae: String?
            enum CodingKeys: String, CodingKey {
                case model, lm = "step-lm", dit = "step-dit", vae = "step-vae"
            }
        }
        let value = try JSONDecoder().decode(Configuration.self, from: config)
        if value.model == "flash" { return .flash }
        guard value.model == "ace-step-1.5", value.lm?.lowercased() == "0.6b",
              (value.vae ?? "official") == "official", let dit = value.dit,
              dit == "turbo" || dit == "sft" else { return nil }
        return LocalModel(rawValue: dit)
    }
}

struct FlashStatus: Sendable {
    let ready: Bool
    let model: LocalModel?
    var isFlash: Bool { model == .flash }
    let root: URL?
    let busy: Bool
    let state: String
}

private enum FlashError: LocalizedError {
    case invalidPort, unavailable, wrongService, wrongModel, notReady, changedModel
    case invalidRequest, malformed, timeout, stopped, failed, badAudio, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPort: return "本机服务端口无效"
        case .unavailable: return "无法连接本机 ACE Music 服务"
        case .wrongService: return "此端口没有运行 ACE Music 服务"
        case .wrongModel: return "服务加载的模型与所选模型不一致"
        case .notReady: return "本机模型尚未就绪，请稍后重试"
        case .changedModel: return "服务报告的模型目录不一致，请重新连接"
        case .invalidRequest: return "请检查音乐描述、时长和节奏"
        case .malformed: return "本机服务返回了无法识别的数据"
        case .timeout: return "本机生成超时，请稍后重试"
        case .stopped: return "本次生成已停止"
        case .failed: return "本机生成失败，请查看运行日志"
        case .badAudio: return "生成的音频无法播放"
        case .http(503): return "本机模型暂未就绪"
        case .http(400), .http(422): return "本机服务无法处理这次请求，请检查生成参数"
        case .http(let code): return "本机服务请求失败（HTTP \(code)）"
        }
    }
}

// Never forward captions or lyrics to a redirect destination, even on localhost.
private final class LoopbackOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct FlashClient: Equatable, Sendable {
    let port: Int
    let model: LocalModel
    init(port: Int, model: LocalModel = .flash) { self.port = port; self.model = model }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: LoopbackOnly(), delegateQueue: nil)
    }()

    private struct Identity: Decodable { let service: String }
    private struct Config: Decodable { let models: String? }
    private struct Startup: Decodable { let models_root: String?; let readiness: String? }
    private struct Info: Decodable { let readiness: String; let busy: Bool }
    private struct Job: Decodable { let id: String; let status: String }
    private struct SongRequest: Encodable {
        let caption, lyrics: String
        let bpm, duration, seed: Int
    }

    private func request(_ path: String, body: Data? = nil, timeout: TimeInterval = 8) async throws -> Data {
        guard (1...65535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)/api/" + path) else { throw FlashError.invalidPort }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        do {
            let (bytes, reply) = try await Self.session.data(for: req)
            guard let http = reply as? HTTPURLResponse, http.url?.host == "127.0.0.1",
                  http.url?.port == port else { throw FlashError.wrongService }
            guard (200...299).contains(http.statusCode) else { throw FlashError.http(http.statusCode) }
            return bytes
        } catch let error as URLError {
            if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
            if error.code == .timedOut { throw FlashError.timeout }
            throw FlashError.unavailable
        }
    }

    private func json<T: Decodable>(_ path: String, body: Data? = nil, timeout: TimeInterval = 8) async throws -> T {
        let data = try await request(path, body: body, timeout: timeout)
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { throw FlashError.malformed }
        return value
    }

    func probe() async throws -> FlashStatus {
        let identity: Identity = try await json("identity", timeout: 3)
        guard identity.service == "acemusic" else { throw FlashError.wrongService }
        let data = try await request("service/config")
        let config = try JSONDecoder().decode(Config.self, from: data)
        let loaded = try LocalModel.identify(data)
        let startup: Startup = try await json("startup")
        let info: Info = try await json("info")
        func directory(_ path: String?) -> URL? {
            guard let path, path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        let root = directory(startup.models_root)
        if let root, let requested = directory(config.models),
           root.resolvingSymlinksInPath().path != requested.resolvingSymlinksInPath().path {
            throw FlashError.changedModel
        }
        let state = info.readiness == "ready" ? (startup.readiness ?? info.readiness) : info.readiness
        return FlashStatus(ready: loaded == model && state == "ready", model: loaded,
                           root: root, busy: info.busy, state: state)
    }

    private func create(_ encoded: Data) async throws -> Job {
        let job: Job = try await json("sessions", body: encoded, timeout: 30)
        guard (1...128).contains(job.id.utf8.count),
              job.id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { throw FlashError.malformed }
        return job
    }

    func generate(caption: String, lyrics: String, bpm: Int, duration: Int, seed: Int,
                  progress: @escaping @Sendable (String) -> Void) async throws -> Data {
        guard !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ((model == .flash ? 1 : 10)...600).contains(duration), bpm > 0 else { throw FlashError.invalidRequest }
        let status = try await probe()
        guard status.model == model else { throw FlashError.wrongModel }
        guard status.ready else { throw FlashError.notReady }
        let input = SongRequest(caption: caption, lyrics: lyrics, bpm: bpm, duration: duration, seed: seed)
        let body = try JSONEncoder().encode(input)
        guard body.count <= 65536 else { throw FlashError.invalidRequest }
        try Task.checkCancellation()
        progress("正在提交给本机 \(model.shortName)")
        // Once submitted, receive its ID even if cancelled during the HTTP handshake.
        // Never use /api/info.current here: it might belong to a different client.
        var job = try await Task.detached { try await self.create(body) }.value
        let path = "sessions/" + job.id
        let start = ContinuousClock.now
        do {
            while job.status != "complete" {
                try Task.checkCancellation()
                let elapsed = start.duration(to: .now).components.seconds
                guard elapsed < 1800 else { throw FlashError.timeout }
                switch job.status {
                case "created", "queued": progress("正在排队 · \(elapsed) 秒")
                case "pausing", "paused": progress("本机生成已暂停")
                case "running": progress("正在生成 · \(elapsed) 秒")
                case "failed": throw FlashError.failed
                case "stopped": throw FlashError.stopped
                default: throw FlashError.malformed
                }
                try await Task.sleep(for: .seconds(1))
                let updated: Job = try await json(path)
                guard job.id == updated.id else { throw FlashError.malformed }
                job = updated
            }
        } catch {
            if ["created", "queued", "running", "pausing", "paused"].contains(job.status) {
                // This cleanup must survive cancellation of the requesting task.
                await Task.detached {
                    _ = try? await self.request(path + "/stop", body: Data("{}".utf8), timeout: 5)
                }.value
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
        progress("正在读取音频")
        let audio = try await request(path + "/wav", timeout: 90)
        try Task.checkCancellation()
        guard audio.starts(with: "RIFF".utf8), audio.dropFirst(8).starts(with: "WAVE".utf8),
              let player = try? AVAudioPlayer(data: audio), player.duration.isFinite,
              player.duration > 0, player.numberOfChannels > 0 else { throw FlashError.badAudio }
        return audio
    }
}
