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

enum FlashError: LocalizedError {
    case invalidPort, unavailable(URLError.Code), wrongService, wrongModel, notReady, changedModel
    case invalidRequest, malformed, timeout, stopped, failed, badAudio, planMismatch, http(Int)
    case invalidControls, unsupportedControls

    var isPlanMismatch: Bool {
        if case .planMismatch = self { return true }
        return false
    }

    var transientReadFailure: Bool {
        switch self {
        case .timeout, .unavailable(.networkConnectionLost), .unavailable(.cannotConnectToHost),
             .http(408), .http(502), .http(503), .http(504): return true
        default: return false
        }
    }

    // The preview endpoint can return 404 for a range that the running job
    // has announced but has not made readable yet. A finished WAV remains
    // authoritative, so this retry is limited to the same preview session.
    var previewTransientReadFailure: Bool {
        if transientReadFailure { return true }
        if case .http(404) = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .invalidPort: return "本机服务端口无效"
        case .unavailable: return "无法连接本机 ACE Music 服务"
        case .wrongService: return "此端口没有运行 ACE Music 服务"
        case .wrongModel: return "服务加载的模型与所选模型不一致"
        case .notReady: return "本机模型尚未就绪，请稍后重试"
        case .changedModel: return "服务报告的模型目录不一致，请重新连接"
        case .invalidRequest: return "请检查音乐描述、时长、速度、调性、拍号和演唱语言"
        case .invalidControls: return "请检查音乐生成参数的名称和取值范围"
        case .unsupportedControls: return "这些生成参数需要随听自带运行组件启动的 ACE Music V1 Flash"
        case .malformed: return "本机服务返回了无法识别的数据"
        case .timeout: return "本机生成超时，请稍后重试"
        case .stopped: return "本次生成已停止"
        case .failed: return "本机生成失败，请查看运行日志"
        case .badAudio: return "生成的音频无法播放"
        case .planMismatch: return "本机生成计划没有遵循明确的速度、拍号或调性要求"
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

// Shared by copies of one client. A cancelled POST can still return a session
// ID. Let its owner finish the stop request before admitting a replacement.
// Probes, other clients and the current player never have to wait here.
private actor FlashSubmissions {
    private var active = false
    private var pending: [(UUID, CheckedContinuation<Void, Error>)] = []

    private func remove(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.0 == id }) else { return }
        pending.remove(at: index).1.resume(throwing: CancellationError())
    }

    func perform(progress: @Sendable (String) -> Void,
                 operation: @Sendable () async throws -> Data) async throws -> Data {
        try Task.checkCancellation()
        if active {
            progress("正在切换生成要求")
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { pending.append((id, $0)) }
            } onCancel: {
                Task { await self.remove(id) }
            }
        }
        active = true
        defer {
            if pending.isEmpty { active = false }
            else { pending.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }
}

struct FlashClient: Equatable, Sendable {
    private let submissions = FlashSubmissions()
    let port: Int
    let model: LocalModel
    let supportsLiveSampler: Bool
    private let shortVocalRendering: Bool
    init(port: Int, model: LocalModel = .flash, supportsLiveSampler: Bool = false,
         shortVocalRendering: Bool = false) {
        self.port = port
        self.model = model
        self.supportsLiveSampler = supportsLiveSampler && model == .flash
        self.shortVocalRendering = self.supportsLiveSampler && shortVocalRendering
    }

    #if SILENT_UI_TEST
    private var mockTransport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))?
    init(supportsLiveSampler: Bool = false, shortVocalRendering: Bool = false,
         mockTransport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.init(port: 1, supportsLiveSampler: supportsLiveSampler, shortVocalRendering: shortVocalRendering)
        self.mockTransport = mockTransport
    }
    #endif
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.port == rhs.port && lhs.model == rhs.model && lhs.supportsLiveSampler == rhs.supportsLiveSampler &&
            lhs.shortVocalRendering == rhs.shortVocalRendering
    }

    static var normalMemoryPressure: Bool {
        var level: Int32 = 0
        var size = MemoryLayout.size(ofValue: level)
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 &&
            size == MemoryLayout<Int32>.size && level == 1
    }

    // One full-context pass can beat even the first playable prefix of a
    // two-window vocal. Only the owned, verified staged service opts in.
    // Make the decision on a copy, once, before the POST. The listener's
    // actual sampler choices and the feedback preset stay on the recipe.
    func deliveryControls(_ input: ACEControls, lyrics: String, duration: Int,
                          normalPressure: @autoclosure () -> Bool) -> ACEControls {
        guard shortVocalRendering, (31...46).contains(duration),
              !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              input.streaming == nil, input.sampler == nil, input.steps == nil,
              input.quickRender == nil, input.cfg == nil, input.score != false,
              normalPressure() else { return input }
        var chosen = input
        chosen.streaming = false
        return chosen
    }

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
    private struct PlanNumber: Decodable {
        let value: Int?
        private(set) var fraction: String?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Int.self) { value = number; return }
            if let raw = try? container.decode(String.self) {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if decoder.codingPath.last?.stringValue == "timesignature",
                   text.range(of: #"^\d{1,2}\s*/\s*(2|4|8|16)$"#, options: .regularExpression) != nil {
                    let meter = text.filter { !$0.isWhitespace }
                    fraction = meter
                    value = Int(meter.prefix { $0 != "/" })
                } else { value = Int(text) }
                return
            }
            value = nil
        }
    }
    private struct PlanMetadata: Decodable {
        let bpm: PlanNumber?
        let timesignature: PlanNumber?
        let keyscale: String?
    }
    private struct PlanPage: Decodable {
        let status: String
        let events: [Event]
        struct Event: Decodable {
            let seq: Int
            let metadata: PlanMetadata?
            enum Keys: CodingKey { case seq, event, metadata }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: Keys.self)
                seq = try container.decode(Int.self, forKey: .seq)
                let kind = try container.decode(String.self, forKey: .event)
                metadata = kind == "metadata" ? try container.decodeIfPresent(PlanMetadata.self, forKey: .metadata) : nil
            }
        }
    }
    private struct PlanExpectation {
        let bpm: Int
        let timesignature: Int?
        let meter: String?
        let keyscale: String?
    }

    // Every template that Suiting locks explicitly names its metre. When
    // no override was given FlashPrompt writes 4/4, so send four beats as
    // a separate field too. An unlocked planner retains its own defaults.
    private func planExpectation(_ caption: String?, lyrics: String, bpm: Int,
                                 beats: Int?, key: String?) -> PlanExpectation? {
        guard acceptedPlanCaption(caption, lyrics: lyrics), let caption else { return nil }
        let meter = caption.range(of: #"\b\d{1,2}/(?:2|4|8|16)\b"#, options: .regularExpression)
            .map { String(caption[$0]) }
        return PlanExpectation(bpm: bpm, timesignature: beats ?? 4, meter: meter, keyscale: key)
    }
    private struct SongRequest: Encodable {
        let caption, lyrics: String
        let bpm, duration, seed: Int
        let keyscale: String?
        let timesignature: Int?
        let language: String?
        let sampler: String?
        let steps: Int?
        let plan_caption: String?
        let plan_caption_prompt: Bool?
        let abc: Bool?
        let cfg_scale: Double?
        let streaming: Bool?
        let sampling: [String: [String: Double]]?
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        #if SILENT_UI_TEST
        if let mockTransport { return try await mockTransport(request) }
        #endif
        return try await Self.session.data(for: request)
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
            let (bytes, reply) = try await send(req)
            guard let http = reply as? HTTPURLResponse, http.url?.host == "127.0.0.1",
                  http.url?.port == port else { throw FlashError.wrongService }
            guard (200...299).contains(http.statusCode) else { throw FlashError.http(http.statusCode) }
            return bytes
        } catch let error as URLError {
            if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
            if error.code == .timedOut { throw FlashError.timeout }
            throw FlashError.unavailable(error.code)
        }
    }

    // Only GETs for our validated session ID are repeatable. Recover a short
    // interruption without creating another song or stopping one still running.
    private func readJob(_ job: Job, audio: Bool = false) async throws -> Data {
        let path = "sessions/" + job.id + (audio ? "/wav" : "")
        let delays: [Duration] = [.milliseconds(200), .milliseconds(500)]
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let timeout: TimeInterval = attempt == 0 ? (audio ? 90 : 8) : 4
                return try await request(path, timeout: timeout)
            } catch let error as FlashError where error.transientReadFailure && attempt < delays.count {
                try await Task.sleep(for: delays[attempt])
                attempt += 1
            }
        }
    }

    private func json<T: Decodable>(_ path: String, body: Data? = nil, timeout: TimeInterval = 8) async throws -> T {
        let data = try await request(path, body: body, timeout: timeout)
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { throw FlashError.malformed }
        return value
    }

    // The service emits the resolved plan as a metadata event. This is a
    // read-only check after completion and never creates a second song.
    private func readPlan(_ path: String) async throws -> PlanMetadata? {
        var since = 0
        for _ in 0..<8 {
            let page: PlanPage = try await json(path + "/events?since=\(since)&progress=1", timeout: 8)
            guard page.events.count <= 256 else { throw FlashError.malformed }
            for event in page.events {
                guard event.seq > since else { throw FlashError.malformed }
                if let metadata = event.metadata { return metadata }
            }
            guard page.events.count == 256, let last = page.events.last else { return nil }
            since = last.seq
        }
        return nil
    }

    private func validate(_ metadata: PlanMetadata, against expected: PlanExpectation) throws {
        // Check every supplied field for conflicts before deciding that
        // information is missing. An incomplete plan can use the finished
        // WAV fallback, but is never sufficient to start a live preview.
        let tempo = metadata.bpm?.value
        let beats = metadata.timesignature?.value
        let key = metadata.keyscale?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let tempo, tempo != expected.bpm { throw FlashError.planMismatch }
        if let beats, let requested = expected.timesignature, beats != requested { throw FlashError.planMismatch }
        if let fraction = metadata.timesignature?.fraction, let meter = expected.meter, fraction != meter {
            throw FlashError.planMismatch
        }
        if let key, !key.isEmpty, let requested = expected.keyscale, key != requested { throw FlashError.planMismatch }
        guard tempo != nil, expected.timesignature == nil || beats != nil,
              expected.keyscale == nil || key?.isEmpty == false else { throw FlashError.malformed }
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

    // The pinned Flash service publishes the same immutable PCM windows
    // for vocals and instrumentals. Preview is transport only: a vocal or
    // longer take keeps its original sampler, score, lyrics and duration.
    // Stay within the 90 s limit shared by readPCM and FlashPlayback.
    private func supportsPreview(duration: Int) -> Bool {
        supportsLiveSampler && (24...90).contains(duration)
    }

    func acceptedPlanCaption(_ planCaption: String?, lyrics: String) -> Bool {
        guard supportsLiveSampler,
              let planCaption, !planCaption.isEmpty, planCaption.utf8.count <= 2048,
              !planCaption.contains("<"), !planCaption.contains(">") else { return false }
        // The pinned runtime accepts a combined caption/lyric prompt of
        // 4096 scalars. Never pair an instrumental plan with sung text, or a
        // vocal entrance with a rest, instrumental intro or custom structure.
        let words = lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        let vocal = planCaption.range(of: #"^(?:Soft intimate|Powerful|Controlled) (female|male) vocal in (Mandarin Chinese|Cantonese Chinese|English) starts singing the first lyric on beat one\. "#,
                                      options: .regularExpression) != nil
        if !words.isEmpty || vocal {
            guard vocal, words.hasPrefix("[Verse]\n"), words.count > 8,
                  !words.contains("<"), !words.contains(">"),
                  "# Caption\n\(planCaption)\n\n# Lyric\n\(lyrics)\n".unicodeScalars.count <= 4096 else { return false }
        }
        return planCaption.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value <= 126 }
    }

    // ACE 0.3.2 uses the number of beats per bar. The caption retains the full metre.
    // Step 1.5 infers the vocal language directly from the lyrics.
    func requestBody(caption: String, lyrics: String, bpm: Int, duration: Int, seed: Int,
                     keyscale: String? = nil, timesignature: Int? = nil, language: String? = nil,
                     liveShortage: Bool = false, automaticDuration: Bool = false,
                     planCaption: String? = nil, useScore: Bool = false,
                     controls: ACEControls = .init()) throws -> Data {
        guard controls.valid else { throw FlashError.invalidControls }
        guard !controls.needsFlash || supportsLiveSampler else { throw FlashError.unsupportedControls }
        let sungLanguage = model == .flash && !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? language?.lowercased() : nil
        guard !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ((model == .flash ? 1 : 10)...600).contains(duration), (1...300).contains(bpm),
              timesignature.map({ (1...32).contains($0) }) ?? true,
              keyscale.map({ $0.range(of: #"^[A-G][#♭]? (major|minor)\z"#, options: .regularExpression) != nil }) ?? true,
              sungLanguage.map({ $0.range(of: #"^[a-z]{2,3}\z"#, options: .regularExpression) != nil }) ?? true
        else { throw FlashError.invalidRequest }
        let (fast, length) = controls.renderSettings(supported: supportsLiveSampler, shortage: liveShortage,
            automatic: automaticDuration, instrumental: lyrics.isEmpty, bpm: bpm, beats: timesignature, duration: duration)
        // Only the pinned local Flash runtime is known to support both
        // sampling controls and plan editing. Keep external and Step requests
        // unchanged. No retry with another generated song on a server error.
        let plan = planExpectation(planCaption, lyrics: lyrics, bpm: bpm, beats: timesignature, key: keyscale)
        let locked: String? = plan == nil ? nil : planCaption
        // The pinned runtime writes ABC by default. The low-supply path
        // may skip it, except when the listener asks to tune that stage.
        // An explicit switch takes precedence in either direction.
        let score: Bool?
        if let choice = controls.score { score = choice }
        else if controls.sampling["abc"] != nil { score = true }
        else if fast && controls.quickRender == nil { score = useScore }
        else { score = supportsLiveSampler && useScore && lyrics.isEmpty ? true : nil }
        let input = SongRequest(caption: caption, lyrics: lyrics, bpm: bpm, duration: length,
                                seed: controls.seed ?? seed,
                                keyscale: keyscale, timesignature: plan?.timesignature ?? timesignature, language: sungLanguage,
                                sampler: fast ? "ab3" : controls.sampler, steps: fast ? 15 : controls.steps,
                                plan_caption: locked,
                                // The edited plan must also reach the score and music stages.
                                // Without this flag ACE may show the corrected plan while the
                                // DiT still conditions on the original caption.
                                plan_caption_prompt: locked == nil ? nil : true,
                                abc: score, cfg_scale: controls.cfg, streaming: controls.streaming,
                                sampling: controls.sampling.isEmpty ? nil : controls.sampling)
        let body = try JSONEncoder().encode(input)
        guard body.count <= 65536 else { throw FlashError.invalidRequest }
        return body
    }

    func generate(caption: String, lyrics: String, bpm: Int, duration: Int, seed: Int,
                  keyscale: String? = nil, timesignature: Int? = nil, language: String? = nil,
                  liveShortage: Bool = false, automaticDuration: Bool = false,
                  planCaption: String? = nil,
                  useScore: Bool = false,
                  controls: ACEControls = .init(),
                  previewRequested: (@Sendable () async -> Bool)? = nil,
                  onPCM: (@Sendable (Int, Data, Bool) async -> Void)? = nil,
                  progress: @escaping @Sendable (String) -> Void) async throws -> Data {
        let automatic = controls.streaming == nil
        let controls = deliveryControls(controls, lyrics: lyrics, duration: duration,
                                        normalPressure: Self.normalMemoryPressure)
        let body = try requestBody(caption: caption, lyrics: lyrics, bpm: bpm, duration: duration, seed: seed,
                                   keyscale: keyscale, timesignature: timesignature, language: language,
                                   liveShortage: liveShortage, automaticDuration: automaticDuration,
                                   planCaption: planCaption, useScore: useScore, controls: controls)
        let expectation = planExpectation(planCaption, lyrics: lyrics, bpm: bpm, beats: timesignature, key: keyscale)
        let previewEnabled = controls.streaming != false && supportsPreview(duration: duration) && onPCM != nil &&
            (liveShortage || previewRequested != nil)
        if controls.streaming == false && onPCM != nil {
            progress(automatic ? "短人声 · 整首生成中" : "按要求生成整首后播放")
        } else if previewEnabled && liveShortage {
            progress("实时预览已启用")
        } else if liveShortage && onPCM != nil {
            progress("当前运行组件不支持实时预览 · 使用完整音频")
        }
        let preview = previewEnabled ? onPCM : nil
        let settings = controls.renderSettings(supported: supportsLiveSampler, shortage: liveShortage,
            automatic: automaticDuration, instrumental: lyrics.isEmpty, bpm: bpm, beats: timesignature, duration: duration)
        return try await submissions.perform(progress: progress) {
            try await self.submit(body, onPCM: preview,
                                  previewRequested: previewEnabled && !liveShortage ? previewRequested : nil,
                                  expectation: expectation,
                                  standardDuration: settings.fast ? nil : settings.seconds,
                                  fastDuration: settings.fast ? settings.seconds : nil, progress: progress)
        }
    }

    private struct PCMPage: Decodable {
        let status: String
        let events: [Event]
        struct Event: Decodable {
            let seq: Int
            let audio: Audio?
            let metadata: PlanMetadata?
            struct Audio: Decodable { let start, end, sample_rate: Int }
            struct Render: Decodable { let start: Int?; let end: Int; let seconds: Double }
            let denoise, decode: Render?
            enum Keys: CodingKey { case seq, event, metadata }
            init(from decoder: Decoder) throws {
                let keys = try decoder.container(keyedBy: Keys.self)
                seq = try keys.decode(Int.self, forKey: .seq)
                // Non-audio events can have other meanings and units for start/end.
                let kind = try keys.decode(String.self, forKey: .event)
                audio = kind == "audio" ? try Audio(from: decoder) : nil
                metadata = kind == "metadata" ? try keys.decodeIfPresent(PlanMetadata.self, forKey: .metadata) : nil
                denoise = kind == "dit" ? try? Render(from: decoder) : nil
                decode = kind == "decoder" ? try? Render(from: decoder) : nil
            }
        }
    }

    // A completed second denoise pass gives us another observation while the
    // decoder is still working. Estimate the time until its audio arrives,
    // plus the deficit for one more full window and five seconds of headroom.
    // Do not extrapolate to longer takes or a machine that is slowing down.
    static func earlyPreviewWindow(duration: Int, first: Double, decode: Double,
                                   second: Double, secondEnd: Int = 1280) -> Range<Double>? {
        guard (31...60).contains(duration), first.isFinite, decode.isFinite, second.isFinite,
              first > 0, second > 0, decode > 0, second <= first * 1.05 else { return nil }
        let hop = 512.0 / 25
        let decoder = decode * max(1, second / first)
        // A partial second window is the last one in the pinned, fixed
        // 768-frame scheduler. Reserve a full decoder pass, but not an
        // imaginary third window. Never trust an inconsistent frame count.
        if secondEnd != 1280 {
            guard duration <= 51, secondEnd > 768, secondEnd <= duration * 25,
                  decoder + 5 <= hop else { return nil }
            return 0..<decoder
        }
        let deficit = max(0, max(first, second) + decoder - hop)
        let wait = max(0, decoder + deficit + 5 - hop)
        guard wait < decoder, decoder < hop else { return nil }
        return wait..<decoder
    }

    // A 31...51 second request on this Flash runtime has at most two
    // windows (768 + 512 music frames at 25 Hz). A slow first window
    // can still cover the tail after waiting part of the render time.
    static func shortPreviewWindow(duration: Int, denoise: Double, decode: Double) -> Range<Double>? {
        let hop = 512.0 / 25
        let cost = denoise + decode
        let delay = cost + 5 - hop
        guard (31...51).contains(duration), denoise > 0, decode > 0, cost.isFinite,
              cost > hop, delay < hop else { return nil }
        return delay..<cost
    }

    // The first decoder pass can publish 4.48 seconds before it reports
    // timings. At 20.48 seconds we have a complete playable hop. If the next
    // hop is likely to miss its downbeat, shift that risk before playback.
    static func fastPreviewDelay(duration: Int, denoise: Double, decode: Double) -> Double {
        let hop = 512.0 / 25
        let cost = denoise + decode
        guard (31...60).contains(duration), denoise > 0, decode > 0, cost.isFinite,
              cost + 0.70 >= hop else { return 0 }
        return min(hop, cost + 5 - hop)
    }

    private struct PCMCursor {
        var seq = 0
        var frame = 0
        var announced = 0
        var planChecked = false
        var standardDuration: Int?
        var fastDuration: Int?
        var startAfter: ContinuousClock.Instant?
        var denoise: PCMPage.Event.Render?
        var decode: PCMPage.Event.Render?
        var awaitingDecoder = false

        var earlyRead: Range<ContinuousClock.Instant>?

        mutating func observe(_ event: PCMPage.Event) {
            if let render = event.denoise {
                awaitingDecoder = false
                earlyRead = nil
                if frame == 0, announced == 983_040, let standardDuration,
                   let first = denoise, let decode, first.start == 0, decode.start == 0,
                   first.end == 768, decode.end == 768, render.start == 512,
                   let window = FlashClient.earlyPreviewWindow(duration: standardDuration,
                       first: first.seconds, decode: decode.seconds, second: render.seconds, secondEnd: render.end) {
                    let now = ContinuousClock.now
                    let start = now.advanced(by: .seconds(window.lowerBound))
                    earlyRead = start..<now.advanced(by: .seconds(window.upperBound))
                }
                denoise = render
            }
            if let render = event.decode { decode = render }
            if event.decode != nil || event.audio != nil { earlyRead = nil }
        }

        // Standard renders may publish PCM before reporting the cost of
        // decoding that same window. Revisit only a newly extended prefix,
        // never an old window or an idle poll that would rearm earlyRead.
        func matchesDeferredDecoder(_ event: PCMPage.Event) -> Bool {
            guard awaitingDecoder, frame == 0, announced >= 5 * 48_000,
                  let denoise, let timing = event.decode,
                  denoise.seconds > 0, timing.seconds > 0,
                  denoise.start == timing.start, denoise.end == timing.end,
                  (timing.start ?? 0) >= 0, timing.end > (timing.start ?? 0) else { return false }
            return true
        }

        // Full-quality Flash renders can take 30 s per 20.48 s of new
        // music. Handing off a single window would split a sung phrase.
        // Before the first read, use this job's measured time to decide
        // whether the remaining windows can arrive before their downbeats.
        // Published PCM stays on the service until it can be read from
        // frame zero. Never withhold a tail once playback has started.
        mutating func canStartPreview(running: Bool) -> Bool {
            if let fastDuration {
                // Even 4.48 s can be admitted by Deck alongside the tail
                // of an earlier song. Once any frame was sent, never hold
                // back the rest. Only stage the known short first packet.
                guard running, frame == 0, (31...60).contains(fastDuration),
                      let denoise, denoise.start == 0, denoise.end == 768,
                      denoise.seconds > 0, denoise.seconds.isFinite else {
                    startAfter = nil
                    return true
                }
                if announced == 215_040 && decode == nil { return false }
                guard announced == 983_040, let decode, decode.start == 0, decode.end == 768 else {
                    startAfter = nil
                    return true
                }
                if startAfter == nil {
                    let delay = FlashClient.fastPreviewDelay(duration: fastDuration,
                        denoise: denoise.seconds, decode: decode.seconds)
                    if delay > 0 { startAfter = .now.advanced(by: .seconds(delay)) }
                }
                return startAfter.map { .now >= $0 } ?? true
            }
            guard frame == 0, let standardDuration else { return true }
            guard running else { return false }
            guard let denoise else { return true }
            guard let decode, decode.end == denoise.end else { return false }
            let hop = 512.0 / 25  // fixed 768-frame windows, 256-frame overlap
            let windows = ceil((Double(standardDuration) - Double(decode.end) / 25) / hop)
            if windows <= 0 { return true }
            let ready = Double(announced) / 48_000
            let cost = denoise.seconds + decode.seconds
            if announced == 983_040, denoise.start == 0, decode.start == 0, decode.end == 768,
               let window = FlashClient.shortPreviewWindow(duration: standardDuration,
                    denoise: denoise.seconds, decode: decode.seconds) {
                let now = ContinuousClock.now
                earlyRead = now.advanced(by: .seconds(window.lowerBound))..<now.advanced(by: .seconds(window.upperBound))
                return false
            }
            let deficit = max(0, cost - hop) * (windows - 1)
            return ready >= cost + deficit
        }
    }

    // ACE 0.3.2 publishes immutable frame ranges. Keep the preview mix even
    // for the tail: the final WAV has a different, track-wide loudness gain.
    private func readPCM(_ path: String, cursor: inout PCMCursor, expectation: PlanExpectation?,
                         deliver: @Sendable (Int, Data, Bool) async -> Void) async throws {
        // A completed short song can still expose a large event backlog and
        // several PCM ranges. Give the drain enough time on a busy local GPU,
        // while the individual HTTP requests remain tightly bounded.
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, cursor.seq < 65_536 else { throw FlashError.timeout }
            let page: PCMPage = try await json(path + "/events?since=\(cursor.seq)&progress=1", timeout: 2)
            guard page.events.count <= 256, page.status == "running" || page.status == "complete"
            else { throw FlashError.malformed }
            for event in page.events {
                guard event.seq == cursor.seq + 1 else { throw FlashError.malformed }
                cursor.observe(event)
                if let expectation, let metadata = event.metadata {
                    try validate(metadata, against: expectation)
                    cursor.planChecked = true
                }
                if let range = event.audio {
                    // Never audibly start a plan that the final check would
                    // reject. Missing metadata leaves the final WAV path intact.
                    guard expectation == nil || cursor.planChecked else { throw FlashError.malformed }
                    guard range.sample_rate == 48_000, range.start >= 0, range.start <= cursor.announced,
                          range.start < range.end, range.end <= 90 * 48_000 else { throw FlashError.badAudio }
                    if range.end > cursor.announced {
                        cursor.awaitingDecoder = cursor.standardDuration != nil && cursor.denoise?.end != cursor.decode?.end
                        cursor.announced = range.end
                    }
                }
                if event.audio != nil || cursor.matchesDeferredDecoder(event) {
                    if cursor.canStartPreview(running: page.status == "running") {
                        try await drainPCM(path, cursor: &cursor, deadline: deadline,
                                           running: page.status == "running", deliver: deliver)
                    }
                    if event.decode != nil { cursor.awaitingDecoder = false }
                }
                cursor.seq = event.seq
            }
            if page.events.count < 256 {
                // Revisit the verified prefix on normal polls, without a new
                // timer or extra HTTP polls. A failed read can resume at the
                // last delivered frame even after advancing the event cursor.
                let allowed = cursor.startAfter.map { page.status == "complete" || .now >= $0 }
                    ?? (cursor.frame > 0 || (page.status == "running" && cursor.earlyRead?.contains(.now) == true))
                if cursor.frame < cursor.announced, allowed {
                    try await drainPCM(path, cursor: &cursor, deadline: deadline, running: page.status == "running",
                                       deliver: deliver)
                    cursor.startAfter = nil
                }
                return
            }
        }
    }

    private func drainPCM(_ path: String, cursor: inout PCMCursor, deadline: ContinuousClock.Instant,
                          running: Bool, deliver: @Sendable (Int, Data, Bool) async -> Void) async throws {
        // An overlapping interval may only extend the prefix once.
        while cursor.frame < cursor.announced {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw FlashError.timeout }
            let first = cursor.frame, end = min(first + 480_000, cursor.announced)
            let bytes = try await request(path + "/pcm?start=\(first)&end=\(end)&mix=preview", timeout: 2)
            guard bytes.count == (end - first) * 8, bytes.withUnsafeBytes({ raw in
                stride(from: 0, to: raw.count, by: 4).allSatisfy {
                    let bits = raw.loadUnaligned(fromByteOffset: $0, as: UInt32.self)
                    return Float(bitPattern: UInt32(littleEndian: bits)).isFinite
                }
            }) else { throw FlashError.badAudio }
            try Task.checkCancellation()
            await deliver(first, bytes, running)
            cursor.frame = end
        }
    }

    private func submit(_ body: Data, onPCM: (@Sendable (Int, Data, Bool) async -> Void)?,
                        previewRequested: (@Sendable () async -> Bool)?,
                        expectation: PlanExpectation?,
                        standardDuration: Int?, fastDuration: Int?,
                        progress: @escaping @Sendable (String) -> Void) async throws -> Data {
        let status = try await probe()
        guard status.model == model else { throw FlashError.wrongModel }
        guard status.ready else { throw FlashError.notReady }
        try Task.checkCancellation()
        progress("正在提交给本机 \(model.shortName)")
        // Once submitted, receive its ID even if cancelled during the HTTP handshake.
        // Never use /api/info.current here: it might belong to a different client.
        var job = try await Task.detached { try await self.create(body) }.value
        let path = "sessions/" + job.id
        let start = ContinuousClock.now
        var preview = previewRequested == nil ? onPCM : nil
        var pendingPreview = previewRequested
        var cursor = PCMCursor(standardDuration: standardDuration, fastDuration: fastDuration)
        var finalPreviewRetries = 0
        var previewReadFailures = 0
        do {
            while true {
                try Task.checkCancellation()
                if job.status != "running" { cursor.earlyRead = nil }
                // A change of listening mode cannot change a submitted job.
                // Only start reading its published audio, from frame zero.
                // Poll the player on existing status ticks until admitted.
                // Never reactivate a broken preview or read a completed job
                // for the first time when its WAV is already available.
                if job.status == "running", let requested = pendingPreview, await requested() {
                    try Task.checkCancellation()
                    pendingPreview = nil
                    preview = onPCM
                    progress("实时预览已启用")
                }
                if let deliver = preview, (job.status == "running" || job.status == "complete") {
                    do {
                        try await readPCM(path, cursor: &cursor, expectation: expectation, deliver: deliver)
                        finalPreviewRetries = 0
                        previewReadFailures = 0
                    } catch let error as FlashError where error.isPlanMismatch {
                        throw error
                    } catch let error as FlashError where error.transientReadFailure && job.status == "complete" && finalPreviewRetries < 2 {
                        // The service may mark the job complete just before
                        // the final PCM page becomes readable. Retry the same
                        // session without creating another song.
                        finalPreviewRetries += 1
                        try await Task.sleep(for: .milliseconds(250))
                        continue
                    } catch let error as FlashError where error.previewTransientReadFailure && job.status != "complete" {
                        // Keep the same job and cursor after a short-lived
                        // preview read failure. The next status poll can resume
                        // from the last verified PCM frame.
                        cursor.earlyRead = nil
                        previewReadFailures += 1
                        if previewReadFailures <= 2 {
                            progress("预览缓冲读取重试")
                        } else {
                            // Stop polling a broken preview endpoint while the
                            // generator continues. The completed WAV remains
                            // available through the same job and no new POST is
                            // made just because the preview path is unhealthy.
                            preview = nil
                            progress("实时预览暂不可用 · 继续读取完整音频")
                        }
                    } catch {
                        // A terminal status can race the final event page. Give
                        // the same session one last short reread before falling
                        // back to the completed WAV without preview callbacks.
                        if job.status == "complete" && finalPreviewRetries < 2 {
                            finalPreviewRetries += 1
                            try await Task.sleep(for: .milliseconds(250))
                            continue
                        }
                        // A missing or invalid preview must never discard a good
                        // song or trigger a second submission. Cancellation still
                        // follows the same owned-job stop path below.
                        if let flashError = error as? FlashError, case .badAudio = flashError {
                            progress("预览 PCM 数据格式异常 · 继续读取完整音频")
                        }
                        preview = nil
                        progress("实时预览暂不可用 · 继续读取完整音频")
                    }
                    try Task.checkCancellation()
                }
                if job.status == "complete" { break }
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
                try await Task.sleep(for: preview != nil && job.status == "running" ? .milliseconds(350) : .seconds(1))
                let data = try await readJob(job)
                guard let updated = try? JSONDecoder().decode(Job.self, from: data),
                      job.id == updated.id else { throw FlashError.malformed }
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
        if let expectation {
            do {
                if let metadata = try await readPlan(path) {
                    try validate(metadata, against: expectation)
                } else {
                    // Older compatible services may omit metadata. Preserve
                    // the finished audio and expose the missing evidence.
                    progress("计划回读不可用 · 已保留音频")
                }
            } catch let error as FlashError where error.isPlanMismatch {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A transient read failure must not discard a valid WAV.
                progress("计划回读失败 · 已保留音频")
            }
        }
        progress("正在读取音频")
        let audio = try await readJob(job, audio: true)
        try Task.checkCancellation()
        guard audio.starts(with: "RIFF".utf8), audio.dropFirst(8).starts(with: "WAVE".utf8),
              let player = try? AVAudioPlayer(data: audio), player.duration.isFinite,
              player.duration > 0, player.numberOfChannels > 0 else { throw FlashError.badAudio }
        return audio
    }
}
