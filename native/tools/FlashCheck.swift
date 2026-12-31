import Foundation
import AVFoundation

// --offline checks request serialization and, in silent QA builds, job recovery.
// Otherwise read-only by default. --generate-once creates one new session and never replaces a file.
@main struct FlashCheck {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Flash 验证失败：\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func checkRequests() throws {
        func request(_ model: LocalModel = .flash, lyrics: String = "Sample words", key: String? = nil,
                     beats: Int? = nil, language: String? = nil, bpm: Int = 120) throws -> [String: Any] {
            let body = try FlashClient(port: 0, model: model).requestBody(
                caption: "Piano", lyrics: lyrics, bpm: bpm, duration: 90, seed: 42,
                keyscale: key, timesignature: beats, language: language)
            guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                throw CocoaError(.coderReadCorrupt)
            }
            return json
        }

        let original = try request()
        precondition(Set(original.keys) == ["caption", "lyrics", "bpm", "duration", "seed"])
        let voice = try request(key: "D minor", beats: 3, language: "EN")
        precondition(voice["keyscale"] as? String == "D minor" && voice["timesignature"] as? Int == 3)
        precondition(voice["language"] as? String == "en" && voice["bpm"] as? Int == 120)
        precondition(voice["duration"] as? Int == 90 && voice["seed"] as? Int == 42)
        let instrumental = try request(lyrics: "", key: "B♭ major", beats: 6, language: "zh")
        precondition(instrumental["language"] == nil && instrumental["keyscale"] as? String == "B♭ major")
        precondition(instrumental["timesignature"] as? Int == 6)
        for model in [LocalModel.turbo, .sft] {
            let step = try request(model, key: "F# minor", beats: 3, language: "en")
            precondition(step["keyscale"] as? String == "F# minor" && step["timesignature"] as? Int == 3)
            precondition(step["language"] == nil)
        }
        precondition((try? request(key: "C major\nD minor")) == nil)
        precondition((try? request(language: "en-US")) == nil)
        precondition((try? request(beats: 0)) == nil && (try? request(beats: 33)) == nil)
        precondition((try? request(bpm: 301)) == nil)
        func live(_ duration: Int, model: LocalModel = .flash, supported: Bool = true,
                  low: Bool = true, automatic: Bool = false, lyrics: String = "") throws -> [String: Any] {
            let client = FlashClient(port: 1, model: model, supportsLiveSampler: supported)
            let data = try client.requestBody(caption: "Piano", lyrics: lyrics, bpm: 72, duration: duration,
                                              seed: 1, timesignature: 3, liveShortage: low, automaticDuration: automatic)
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
        // Editing a plan requires the known local Flash build. Unsupported
        // services, mismatched singer/plan pairs and invalid values stay unchanged.
        let pair = "Fingerstyle acoustic guitar leads a duet with acoustic piano."
        func serialized(_ model: LocalModel, _ known: Bool, _ lyrics: String, _ plan: String?, _ low: Bool = false) throws -> [String:Any] {
            let data = try FlashClient(port: 1, model: model, supportsLiveSampler: known)
                .requestBody(caption: pair, lyrics: lyrics, bpm: 72, duration: 24, seed: 42,
                             keyscale: "D major", timesignature: 3, liveShortage: low, planCaption: plan)
            return try JSONSerialization.jsonObject(with: data) as! [String:Any]
        }
        for low in [false, true] {
            let value = try serialized(.flash, true, "", pair, low)
            precondition(value["plan_caption"] as? String == pair && value["plan_caption_prompt"] as? Bool == true)
            precondition((value["steps"] as? Int == 15) == low)
        }
        let metal = "Powerful female vocal in English starts singing the first lyric on beat one. Heavy metal. 156 BPM, 4/4."
        let testVerse = "[Verse]\nOne more spark from the machine"
        let pinnedRock = try serialized(.flash, true, testVerse, metal)
        precondition(pinnedRock["plan_caption"] as? String == metal && pinnedRock["plan_caption_prompt"] as? Bool == true)
        let controlled = "Controlled male vocal in English starts singing the first lyric on beat one. Melodic rock with restrained dynamics. 120 BPM, 4/4."
        let gentle = try serialized(.flash, true, testVerse, controlled)
        let silent = try serialized(.flash, true, "", controlled)
        precondition(gentle["plan_caption"] as? String == controlled && silent["plan_caption"] == nil)
        for (known, words) in [(true, ""), (true, "[Intro]\n"+testVerse), (false, testVerse)] {
            let safe = try serialized(.flash, known, words, metal)
            precondition(safe["plan_caption"] == nil && safe["plan_caption_prompt"] == nil)
        }
        let scored = try FlashClient(port: 1, model: .flash, supportsLiveSampler: true).requestBody(
            caption: "Instrumental, clear hummable melody", lyrics: "", bpm: 72, duration: 48,
            seed: 42, liveShortage: false, useScore: true)
        let scoredValue = try JSONSerialization.jsonObject(with: scored) as! [String: Any]
        precondition(scoredValue["abc"] as? Bool == true)
        let fastScored = try FlashClient(port: 1, model: .flash, supportsLiveSampler: true).requestBody(
            caption: "Instrumental, clear hummable melody", lyrics: "", bpm: 72, duration: 48,
            seed: 42, liveShortage: true, useScore: true)
        let fastScoredValue = try JSONSerialization.jsonObject(with: fastScored) as! [String: Any]
        precondition(fastScoredValue["abc"] as? Bool == true && fastScoredValue["sampler"] as? String == "ab3")
        let automatic = try live(48)
        precondition(automatic["abc"] as? Bool == false)
        let palette = try FlashClient(port: 1, supportsLiveSampler: true).requestBody(
            caption: "Instrumental", lyrics: "", bpm: 76, duration: 47, seed: 1,
            liveShortage: true, planCaption: "Piano leads over cello. 76 BPM, 4/4.")
        let fields = try JSONSerialization.jsonObject(with: palette) as! [String: Any]
        precondition(fields["timesignature"] as? Int == 4 && fields["plan_caption_prompt"] as? Bool == true)
        for model in [LocalModel.flash, .turbo, .sft] {
            let compatible = try FlashClient(port: 1, model: model).requestBody(
                caption: "Instrumental", lyrics: "", bpm: 76, duration: 47, seed: 1,
                liveShortage: true, planCaption: "Piano leads over cello. 76 BPM, 4/4.", useScore: true)
            let body = try JSONSerialization.jsonObject(with: compatible) as! [String: Any]
            precondition(body["abc"] == nil && body["timesignature"] == nil && body["plan_caption"] == nil)
        }
        for (model, known, lyric) in [(LocalModel.flash, false, ""), (.flash, true, "Sample"),
                                     (.turbo, true, ""), (.sft, true, "")] {
            let output = try serialized(model, known, lyric, pair)
            precondition(output["plan_caption"] == nil && output["plan_caption_prompt"] == nil &&
                         output["caption"] as? String == pair)
        }
        for bad in ["", "<think>", "x\ny", "日本語", String(repeating: "x", count: 2049)] {
            let output = try serialized(.flash, true, "", bad)
            precondition(output["plan_caption"] == nil)
        }
        let entry = "Soft intimate female vocal in Mandarin Chinese starts singing the first lyric on beat one. Warm acoustic guitar. 72 BPM, 3/4."
        let words = "[Verse]\n窗棂落了一行光\n我借它量一量远方"
        for low in [true, false] {
            let voice = try serialized(.flash, true, words, entry, low)
            precondition(voice["plan_caption"] as? String == entry && voice["plan_caption_prompt"] as? Bool == true)
            precondition(voice["lyrics"] as? String == words && voice["sampler"] == nil && voice["steps"] == nil &&
                         voice["abc"] == nil && voice["duration"] as? Int == 24)
        }
        for (model, pinned) in [(LocalModel.flash,false), (.sft,true), (.turbo,true)] {
            let other = try serialized(model, pinned, words, entry)
            precondition(other["plan_caption"] == nil && other["plan_caption_prompt"] == nil)
        }
        for invalid in ["", "[Intro - Instrumental]\n" + words, "Sample", words + "<tag>",
                        words + String(repeating: "风", count: 4000)] {
            let fallback = try serialized(.flash, true, invalid, entry)
            precondition(fallback["plan_caption"] == nil && fallback["lyrics"] as? String == invalid)
        }
        print("PASS Flash-only duet and vocal plan, external compatibility, Step, lyrics, invalid values and sampler independence")
        let shortened = try live(57, automatic: true)
        precondition(shortened["duration"] as? Int == 48 && shortened["sampler"] as? String == "ab3")
        for length in [24, 48, 57, 60] {
            let fixed = try live(length)
            precondition(fixed["duration"] as? Int == length && fixed["steps"] as? Int == 15 &&
                         fixed["sampler"] as? String == "ab3")
        }
        for length in [23, 61] {
            let outside = try live(length)
            precondition(outside["sampler"] == nil && outside["steps"] == nil)
        }
        let normal = try [live(57, model: .turbo, automatic: true), live(57, model: .sft, automatic: true),
                          live(57, supported: false, automatic: true), live(57, low: false, automatic: true),
                          live(57, automatic: true, lyrics: "Morning light")]
        for input in normal {
            precondition(input["sampler"] == nil && input["steps"] == nil && input["duration"] as? Int == 57)
        }
    }

    private static func checkControls() throws {
        let local = FlashClient(port: 1, supportsLiveSampler: true)
        let staged = FlashClient(port: 1, supportsLiveSampler: true, shortVocalRendering: true)
        precondition(staged != local)
        let controls = ACEControls(seed: 93073, score: true, sampling: ["music":["top_p":0.9]])
        for client in [staged, local, FlashClient(port: 1, shortVocalRendering: true),
                       FlashClient(port: 1, model: .sft, supportsLiveSampler: true, shortVocalRendering: true)] {
            for seconds in [24,30,31,36,46,47,51,56,60,90] {
                for words in ["", "  ", "First line"] {
                    for normal in [false,true] {
                        let resolved = client.deliveryControls(controls, lyrics: words, duration: seconds,
                                                               normalPressure: normal)
                        var expected = controls
                        if client == staged, (31...46).contains(seconds), words == "First line", normal {
                            expected.streaming = false
                        }
                        precondition(resolved == expected && controls.streaming == nil)
                    }
                }
            }
        }
        for override: ACEControls in [.init(streaming:true), .init(streaming:false), .init(sampler:"midpoint"),
                                      .init(steps:22), .init(score:false), .init(cfg:1.2),
                                      .init(quickRender:true), .init(quickRender:false)] {
            precondition(staged.deliveryControls(override, lyrics:"First line", duration:36, normalPressure:true) == override)
        }
        print("PASS short vocal decision, memory pressure, playback mode, custom controls and no recipe mutation.")
        func fields(_ controls: ACEControls, on client: FlashClient, low: Bool = true,
                    score: Bool = false, words: String = "") throws -> [String: Any] {
            let data = try client.requestBody(caption: "Soft duet", lyrics: words, bpm: 72,
                                              duration: 57, seed: 42, liveShortage: low,
                                              automaticDuration: true, useScore: score, controls: controls)
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
        let sampling = ["music": ["temperature": 0.85, "top_k": 70.0, "top_p": 0.9,
                                  "window": 60.0, "penalty": 1.22],
                        "plan": ["temperature": 0.7], "abc": ["window": 75.0]]
        for words in ["", "First line"] {
            for low in [false,true] {
                let prefer = try fields(.init(quickRender:true), on:staged, low:low, words:words)
                precondition(prefer["sampler"] as? String == "ab3" && prefer["steps"] as? Int == 15)
                precondition(prefer["duration"] as? Int == 57 && prefer["lyrics"] as? String == words &&
                             prefer["abc"] == nil && prefer["streaming"] == nil)
                let disable = try fields(.init(quickRender:false), on:staged, low:low, words:words)
                precondition(disable["sampler"] == nil && disable["duration"] as? Int == 57)
            }
        }
        let custom = ACEControls(seed: 0, sampler: "midpoint", steps: 28, cfg: 1.2, score: false,
                                 streaming: false, sampling: sampling)
        let body = try fields(custom, on: local, score: true)
        precondition(body["seed"] as? Int == 0 && body["steps"] as? Int == 28)
        precondition(body["cfg_scale"] as? Double == 1.2 && body["sampler"] as? String == "midpoint")
        precondition(body["duration"] as? Int == 57 && body["streaming"] as? Bool == false)
        precondition(body["abc"] as? Bool == false && body["sampling"] as? [String: [String: Double]] == sampling)
        let stepOnly = try fields(.init(steps: 25), on: local)
        precondition(stepOnly["steps"] as? Int == 25 && stepOnly["sampler"] == nil)
        let solverOnly = try fields(.init(sampler: "euler50"), on: local)
        precondition(solverOnly["sampler"] as? String == "euler50" && solverOnly["steps"] == nil)
        let fast = try fields(.init(score: true, streaming: true), on: local)
        precondition(fast["abc"] as? Bool == true && fast["streaming"] as? Bool == true)
        precondition(fast["sampler"] as? String == "ab3" && fast["steps"] as? Int == 15)
        let sung = try fields(.init(score: true), on: local, words: "First light")
        precondition(sung["abc"] as? Bool == true && sung["sampler"] == nil)
        for low in [false, true] {
            let abc = try fields(.init(sampling: ["abc": ["top_k": 90]]), on: local, low: low)
            precondition(abc["abc"] as? Bool == true)
            let other = try fields(.init(sampling: ["music": ["window": 50]]), on: local, low: low)
            precondition(low ? other["abc"] as? Bool == false : other["abc"] == nil)
        }
        for client in [FlashClient(port: 1), FlashClient(port: 1, model: .turbo, supportsLiveSampler: true),
                       FlashClient(port: 1, model: .sft, supportsLiveSampler: true)] {
            let seeded = try fields(.init(seed: 91), on: client)
            precondition(seeded["seed"] as? Int == 91 &&
                         Set(seeded.keys) == ["caption", "lyrics", "bpm", "duration", "seed"])
            for control in [ACEControls(steps: 15), .init(sampler: "ab3"), .init(cfg: 1),
                            .init(score: false), .init(streaming: false), .init(sampling: sampling)] {
                do {
                    _ = try fields(control, on: client)
                    preconditionFailure("Unsupported control silently ignored")
                } catch FlashError.unsupportedControls {}
            }
        }
        for invalid in [ACEControls(seed: -1), .init(steps: 101), .init(cfg: .infinity), .init(cfg: 0.9),
                        .init(sampler: "unknown"), .init(sampling: ["music": ["temperature": .nan]]),
                        .init(sampling: ["music": ["top_k": 3.5]]), .init(sampling: ["lyrics": ["top_p": 0.7]]),
                        .init(sampling: ["plan": ["unrecognized": 1]])] {
            do {
                _ = try fields(invalid, on: local)
                preconditionFailure("Invalid parameter reached request body")
            } catch FlashError.invalidControls {}
        }
        print("PASS Flash controls, solver precedence, explicit score, scoped sampling, seed compatibility and rejection.")
    }

    #if SILENT_UI_TEST
    // A strict script exercises the real create/poll/download/stop flow without
    // a network endpoint. An unexpected extra submission or stop fails here.
    private actor Script {
        enum Reply: Sendable { case data(Data), http(Int), failure(URLError.Code) }
        var remaining: [(String, Reply)]
        init(_ steps: [(String, Reply)]) { remaining = steps }
        var finished: Bool { remaining.isEmpty }

        func receive(_ frame: Int, _ bytes: Data) {
            precondition(remaining.first?.0 == "PCM \(frame)", "Unexpected preview offset or timing")
            guard case .data(let expected) = remaining.removeFirst().1 else { preconditionFailure() }
            precondition(bytes == expected)
        }

        func send(_ request: URLRequest) throws -> (Data, URLResponse) {
            let url = request.url!
            precondition(url.scheme == "http" && url.host == "127.0.0.1" && url.port == 1)
            let route = (request.httpMethod ?? "GET") + " " + url.path + (url.query.map { "?" + $0 } ?? "")
            let reply: Reply
            switch route {
            case "GET /api/identity": reply = .data(Data(#"{"service":"acemusic"}"#.utf8))
            case "GET /api/service/config": reply = .data(Data(#"{"model":"flash"}"#.utf8))
            case "GET /api/startup": reply = .data(Data(#"{"readiness":"ready"}"#.utf8))
            case "GET /api/info": reply = .data(Data(#"{"readiness":"ready","busy":false}"#.utf8))
            default:
                precondition(remaining.first?.0 == route, "Unexpected request: \(route)")
                reply = remaining.removeFirst().1
            }
            let code: Int, bytes: Data
            switch reply {
            case .data(let value): code = 200; bytes = value
            case .http(let status): code = status; bytes = Data()
            case .failure(let failure): throw URLError(failure)
            }
            return (bytes, HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func checkRecovery() async throws {
        let create = "POST /api/sessions", poll = "GET /api/sessions/job_1"
        let wav = poll + "/wav", stop = "POST /api/sessions/job_1/stop"
        let running = Script.Reply.data(Data(#"{"id":"job_1","status":"running"}"#.utf8))
        let complete = Script.Reply.data(Data(#"{"id":"job_1","status":"complete"}"#.utf8))
        // 100 ms of mono silence, 16 kHz signed 16-bit PCM.
        var audio = Data("RIFF".utf8)
        func word(_ value: Int, _ count: Int = 4) {
            for i in 0..<count { audio.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
        }
        word(3236); audio.append(contentsOf: "WAVEfmt ".utf8)
        word(16); word(1, 2); word(1, 2); word(16000); word(32000); word(2, 2); word(16, 2)
        audio.append(contentsOf: "data".utf8); word(3200); audio.append(Data(count: 3200))

        func run(_ steps: [(String, Script.Reply)], failure: String? = nil, cancel: Bool = false) async throws {
            let script = Script(steps)
            let client = FlashClient(mockTransport: { try await script.send($0) })
            let task = Task {
                try await client.generate(caption: "test", lyrics: "", bpm: 72, duration: 24,
                                          seed: 1, progress: { _ in })
            }
            if cancel {
                for _ in 0..<400 {
                    if await script.finished { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                task.cancel()
            }
            do {
                let data = try await task.value
                precondition(failure == nil && !cancel && data == audio)
            } catch is CancellationError {
                precondition(cancel)
            } catch {
                precondition(failure == error.localizedDescription, "Unexpected error: \(error)")
            }
            let finished = await script.finished
            precondition(finished, "Missed request in job handling")
        }

        try await run([(create, running), (poll, .failure(.networkConnectionLost)), (poll, .http(503)),
                       (poll, complete), (wav, .failure(.timedOut)), (wav, .data(audio))])
        try await run([(create, .failure(.timedOut))], failure: "本机生成超时，请稍后重试")
        try await run([(create, complete), (wav, .http(404))], failure: "本机服务请求失败（HTTP 404）")
        try await run([(create, complete), (wav, .data(Data()))], failure: "生成的音频无法播放")
        try await run([(create, complete), (wav, .http(503)), (wav, .http(503)), (wav, .http(504))],
                      failure: "本机服务请求失败（HTTP 504）")
        try await run([(create, running), (poll, .data(Data(#"{"id":"other","status":"complete"}"#.utf8))),
                       (stop, .failure(.timedOut))], failure: "本机服务返回了无法识别的数据")
        try await run([(create, complete), (wav, .failure(.networkConnectionLost))], cancel: true)
        try await checkHandoff(audio)
        try await checkPreview(audio)
        print("PASS bounded same-job status and WAV retries, terminal errors, single POSTs and cancellation")
    }

    private static func checkPlanReadback() async throws {
        var audio = Data("RIFF".utf8)
        func word(_ value: Int, _ count: Int = 4) {
            for i in 0..<count { audio.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
        }
        word(3236); audio.append(contentsOf: "WAVEfmt ".utf8)
        word(16); word(1, 2); word(1, 2); word(16000); word(32000); word(2, 2); word(16, 2)
        audio.append(contentsOf: "data".utf8); word(3200); audio.append(Data(count: 3200))
        let events = "GET /api/sessions/plan_job/events?since=0&progress=1"
        let wav = "GET /api/sessions/plan_job/wav"
        let expectedPlan = "Violin-led instrumental. 72 BPM, 4/4."
        let metadata = Data(#"{"events":[{"seq":1,"event":"metadata","metadata":{"bpm":72,"timesignature":4,"keyscale":"D major"}}],"status":"complete"}"#.utf8)
        let script = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"plan_job","status":"complete"}"#.utf8))),
            (events, .data(metadata)),
            (wav, .data(audio))
        ])
        let client = FlashClient(supportsLiveSampler: true, mockTransport: { request in
            if request.httpMethod == "POST", request.url?.path == "/api/sessions" {
                let fields = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                precondition(fields["plan_caption"] as? String == expectedPlan)
                precondition(fields["plan_caption_prompt"] as? Bool == true)
            }
            return try await script.send(request)
        })
        let bytes = try await client.generate(caption: "caption", lyrics: "", bpm: 72, duration: 24,
                                              seed: 7, keyscale: "D major", timesignature: 4, planCaption: expectedPlan,
                                              progress: { _ in })
        let finished = await script.finished
        precondition(bytes == audio && finished)

        // Whole-song mode must not poll events or request preview bytes
        // even when LIVE has asked to read a prefix as soon as possible.
        let whole = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"plan_job","status":"complete"}"#.utf8))),
            (wav, .data(audio))
        ])
        let clientWhole = FlashClient(supportsLiveSampler: true, mockTransport: { request in
            if request.httpMethod == "POST" {
                let fields = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                precondition(fields["streaming"] as? Bool == false && fields["seed"] as? Int == 88)
                precondition(fields["steps"] as? Int == 16 && fields["sampler"] == nil)
                precondition(fields["sampling"] as? [String: [String: Double]] == ["music": ["temperature": 0.92]])
            }
            return try await whole.send(request)
        })
        let final = try await clientWhole.generate(caption: "test", lyrics: "", bpm: 76, duration: 24, seed: 2,
            liveShortage: true, controls: .init(seed: 88, steps: 16, streaming: false,
                                               sampling: ["music": ["temperature": 0.92]]),
            previewRequested: { preconditionFailure("Unexpected preview demand") },
            onPCM: { _,_,_ in preconditionFailure("Unexpected preview bytes") }, progress: { _ in })
        let consumed = await whole.finished
        precondition(consumed && final == audio)
        let incompatible = FlashClient(mockTransport: { _ in preconditionFailure("Unexpected network call") })
        do {
            _ = try await incompatible.generate(caption: "test", lyrics: "", bpm: 76, duration: 24, seed: 2,
                                                controls: .init(steps: 20), progress: { _ in })
            preconditionFailure("Unsupported control accepted")
        } catch FlashError.unsupportedControls {}
        print("PASS explicit whole-song mode uses one POST, no preview calls and no unsupported submissions.")

        for (resolved, incomplete) in [
            (#"{"bpm":"72","timesignature":"4/4","keyscale":"D major"}"#, false),
            (#"{"bpm":72}"#, true)
        ] {
            let page = Data(#"{"events":[{"seq":1,"event":"metadata","metadata":\#(resolved)}],"status":"complete"}"#.utf8)
            let partial = Script([
                ("POST /api/sessions", .data(Data(#"{"id":"plan_job","status":"complete"}"#.utf8))),
                (events, .data(page)), (wav, .data(audio))
            ])
            let log = ProgressLog()
            let service = FlashClient(supportsLiveSampler: true, mockTransport: { try await partial.send($0) })
            let output = try await service.generate(caption: "caption", lyrics: "", bpm: 72, duration: 24, seed: 7,
                keyscale: "D major", timesignature: 4, planCaption: expectedPlan, progress: { log.append($0) })
            let read = await partial.finished
            precondition(output == audio && read && log.contains("计划回读失败 · 已保留音频") == incomplete)
        }
        // Missing tempo must not conceal a conflicting full time signature.
        let meterConflict = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"plan_job","status":"complete"}"#.utf8))),
            (events, .data(Data(#"{"events":[{"seq":1,"event":"metadata","metadata":{"timesignature":"4/8"}}],"status":"complete"}"#.utf8)))
        ])
        let conflict = FlashClient(supportsLiveSampler: true, mockTransport: { try await meterConflict.send($0) })
        do {
            _ = try await conflict.generate(caption: "caption", lyrics: "", bpm: 72, duration: 24, seed: 7,
                timesignature: 4, planCaption: expectedPlan, progress: { _ in })
            preconditionFailure("meter denominator conflict accepted")
        } catch FlashError.planMismatch {}
        let checked = await meterConflict.finished
        precondition(checked)

        let badScript = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"bad_plan","status":"complete"}"#.utf8))),
            ("GET /api/sessions/bad_plan/events?since=0&progress=1",
             .data(Data(#"{"events":[{"seq":1,"event":"metadata","metadata":{"bpm":68,"timesignature":4,"keyscale":"D major"}}],"status":"complete"}"#.utf8)))
        ])
        let badClient = FlashClient(supportsLiveSampler: true, mockTransport: { try await badScript.send($0) })
        do {
            _ = try await badClient.generate(caption: "caption", lyrics: "", bpm: 72, duration: 24,
                                             seed: 7, keyscale: "D major", timesignature: 4, planCaption: expectedPlan,
                                             progress: { _ in })
            preconditionFailure("Mismatched plan was accepted")
        } catch {
            precondition(error.localizedDescription == "本机生成计划没有遵循明确的速度、拍号或调性要求")
        }
        let badFinished = await badScript.finished
        precondition(badFinished)

        let badKeyScript = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"bad_key_plan","status":"complete"}"#.utf8))),
            ("GET /api/sessions/bad_key_plan/events?since=0&progress=1",
             .data(Data(#"{"events":[{"seq":1,"event":"metadata","metadata":{"bpm":72,"timesignature":4,"keyscale":"F major"}}],"status":"complete"}"#.utf8)))
        ])
        let badKeyClient = FlashClient(supportsLiveSampler: true, mockTransport: { try await badKeyScript.send($0) })
        do {
            _ = try await badKeyClient.generate(caption: "caption", lyrics: "", bpm: 72, duration: 24,
                                                seed: 7, keyscale: "D major", timesignature: 4, planCaption: expectedPlan,
                                                progress: { _ in })
            preconditionFailure("Mismatched key was accepted")
        } catch {
            precondition(error.localizedDescription == "本机生成计划没有遵循明确的速度、拍号或调性要求")
        }
        let badKeyFinished = await badKeyScript.finished
        precondition(badKeyFinished)

        // A running job may announce the plan and PCM in the same page.
        // Reject before issuing even a single PCM GET, then stop our own job.
        let mismatched = Data(#"{"events":[{"seq":1,"event":"metadata","metadata":{"bpm":72,"timesignature":"2"}},{"seq":2,"event":"audio","start":0,"end":240000,"sample_rate":48000}],"status":"running"}"#.utf8)
        let running = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"plan_job","status":"running"}"#.utf8))),
            (events, .data(mismatched)),
            ("POST /api/sessions/plan_job/stop", .data(Data()))
        ])
        let early = FlashClient(supportsLiveSampler: true, mockTransport: { try await running.send($0) })
        do {
            _ = try await early.generate(caption: "test", lyrics: "", bpm: 72, duration: 48,
                seed: 9, liveShortage: true, planCaption: expectedPlan,
                onPCM: { _, _, _ in preconditionFailure("mismatch reached playback") }, progress: { _ in })
            preconditionFailure("expected rejection before preview")
        } catch FlashError.planMismatch {}
        let stopped = await running.finished
        precondition(stopped)
        print("PASS running plan rejected before preview and stopped without re-submission")
        print("PASS resolved ACE metadata preserves matching BPM, metre and key, rejects mismatched hard plans without downloading audio")
    }

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ value: String) {
            lock.lock(); defer { lock.unlock() }
            values.append(value)
        }
        func contains(_ value: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return values.contains(value)
        }
    }

    private static func checkPreview(_ wav: Data) async throws {
        typealias Step = (String, Script.Reply)
        let job = "GET /api/sessions/preview_1"
        let running = Script.Reply.data(Data(#"{"id":"preview_1","status":"running"}"#.utf8))
        let complete = Script.Reply.data(Data(#"{"id":"preview_1","status":"complete"}"#.utf8))
        let finish: Step = (job + "/wav", .data(wav))
        func events(_ since: Int) -> String { job + "/events?since=\(since)&progress=1" }
        func pcm(_ from: Int, _ to: Int) -> String { job + "/pcm?start=\(from)&end=\(to)&mix=preview" }
        func page(_ since: Int, _ records: [String], done: Bool = false) -> Step {
            let state = done ? "complete" : "running"
            let data = #"{"events":[\#(records.joined(separator: ","))],"status":"\#(state)"}"#
            return (events(since), .data(Data(data.utf8)))
        }
        func range(_ seq: Int, _ from: Int, _ to: Int, rate: Int = 48_000) -> String {
            #"{"seq":\#(seq),"event":"audio","sample_rate":\#(rate),"start":\#(from),"end":\#(to)}"#
        }
        func piece(_ from: Int, _ to: Int) -> [Step] {
            precondition(to - from <= 480_000)
            let data = Data(repeating: UInt8((from % 31) + 1), count: (to - from) * 8)
            return [(pcm(from, to), .data(data)), ("PCM \(from)", .data(data))]
        }
        actor Demand {
            var polls = 0
            func request() -> Bool {
                polls += 1
                return polls == 2
            }
        }
        func run(_ reads: [Step], supported: Bool = true, shortage: Bool = true,
                 duration: Int = 48, lyrics: String = "", callback: Bool = true, cancel: Bool = false,
                 terminal: Bool = false, expectFallback: Bool = false,
                 expectBadAudio: Bool = false, expectedPolls: Int? = nil) async throws {
            let initial = terminal || reads.isEmpty ? complete : running
            let script = Script([("POST /api/sessions", initial)] + reads +
                                (cancel ? [("POST /api/sessions/preview_1/stop", .data(Data()))] : [finish]))
            let client = FlashClient(supportsLiveSampler: supported, mockTransport: { try await script.send($0) })
            let messages = ProgressLog()
            let demand = Demand()
            let request: @Sendable () async -> Bool = { await demand.request() }
            let receive: @Sendable (Int, Data, Bool) async -> Void = { frame, bytes, _ in
                await script.receive(frame, bytes)
                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let task = Task {
                try await client.generate(caption: "test", lyrics: lyrics, bpm: 72, duration: duration,
                                          seed: 1, liveShortage: shortage,
                                          previewRequested: expectedPolls == nil ? nil : request,
                                          onPCM: callback ? receive : nil,
                                          progress: { messages.append($0) })
            }
            do {
                let data = try await task.value
                precondition(!cancel && data == wav)
            } catch is CancellationError { precondition(cancel) }
            let finished = await script.finished
            precondition(finished, "Preview stopped before expected callback or final WAV")
            let polls = await demand.polls
            precondition(polls == (expectedPolls ?? 0))
            let shouldEnable = callback && supported && (shortage || polls == 2) && (24...90).contains(duration)
            precondition(messages.contains("实时预览已启用") == shouldEnable,
                         "Preview enablement diagnostic did not match the client capabilities")
            if expectFallback {
                precondition(messages.contains("实时预览暂不可用 · 继续读取完整音频"), "Missing preview fallback notice")
            }
            if expectBadAudio {
                precondition(messages.contains("预览 PCM 数据格式异常 · 继续读取完整音频"), "Missing PCM format diagnostic")
            }
        }

        // First full page carries no audio. Deliver 4.48 s, then 20.48 s,
        // then the final 47.48 s while ignoring repeated and overlapping frames.
        let first = (1...256).map { #"{"event":"dit","seq":\#($0),"start":0.5}"# }
        var stream: [Step] = [page(0, first), page(256, [range(257, 0, 215_040), range(258, 0, 215_040)])]
        stream += piece(0, 215_040)
        stream += [(job, running), page(258, [range(259, 214_000, 983_040)])]
        stream += piece(215_040, 695_040) + piece(695_040, 983_040)
        stream += [(job, complete), page(259, [range(260, 983_040, 2_279_040)], done: true)]
        stream += piece(983_040, 1_463_040) + piece(1_463_040, 1_943_040) + piece(1_943_040, 2_279_040)
        try await run(stream)

        // Reproduce the 58 s vocal trace. A 30 s render cycle cannot
        // continuously feed a 20.48 s first window. Keep the prefix on
        // the server, then read from frame zero with the second window.
        func cost(_ seq: Int, _ kind: String, _ end: Int, _ seconds: Double) -> String {
            #"{"seq":\#(seq),"event":"\#(kind)","seconds":\#(seconds),"end":\#(end)}"#
        }
        let window = 983_040
        func chunks(through end: Int) -> [Step] {
            stride(from: 0, to: end, by: 480_000).flatMap { piece($0, min($0 + 480_000, end)) }
        }
        let slow: [Step] = [
            page(0, [cost(1,"dit",768,20.38),range(2,0,215_040)]), (job,running),
            page(2, [cost(3,"decoder",768,9.31),range(4,215_040,window)]), (job,running)
        ]
        let later = page(4, [cost(5,"dit",1280,21.63),cost(6,"decoder",1280,11.58),
                             range(7,window,2*window)])
        let done: [Step] = [(job,complete),page(7,[],done:true)]
        try await run(slow + [later] + chunks(through:2*window) + done, duration:58, lyrics:"Morning light")
        // Long takes need coverage for more than just the next window.
        // At 90 s even 40.96 s cannot cover two more 33 s windows.
        try await run(slow + [later] + done, duration:90, lyrics:"Morning light")
        // First window can sustain the song on a faster machine. Preserve
        // existing transport and play as soon as its prefix is available.
        let quick = page(0,[cost(1,"dit",768,8),cost(2,"decoder",768,7),range(3,0,window)])
        try await run([quick] + chunks(through:window) + [(job,complete),page(3,[],done:true)],
                      duration:58, lyrics:"Morning light")
        // Switch an in-flight ordinary render to LIVE only on its second
        // running poll. There must be no second POST or premature PCM read.
        let delayed: [Step] = [(job,running),quick] + chunks(through:window)
        try await run(delayed + [(job,running),page(3,[]),(job,complete),page(3,[],done:true)],
                      shortage:false,duration:58,expectedPolls:2)
        try await run([(job,complete)], shortage:false,expectedPolls:1)
        try await run([], shortage:false,expectedPolls:0)
        try await run([(job,running),(job,complete)], supported:false,shortage:false,expectedPolls:0)
        try await run([(job,running),(job,complete)], shortage:false,duration:91,expectedPolls:0)
        print("PASS ordinary render joins LIVE only on demand, no extra reads after completion or for unsupported jobs")
        // Missed discontinuities in deferred ranges must not reach playback.
        try await run(slow + [page(4,[range(5,window+1,2*window)]),(job,complete)],
                      duration:58, lyrics:"Morning light",expectBadAudio:true)
        // A slow job that has already finished should use its WAV, without
        // fetching an entire preview which could never start early.
        try await run(slow + [page(4,[],done:true),(job,complete),page(4,[range(5,window,2*window)],done:true)],
                      duration:48, lyrics:"Morning light")
        print("PASS early start on fast render, delayed contiguous standard preview, no idle PCM fetch or discontinuity")

        // Use the second denoise event while its corresponding decoder is
        // still running. Reserve time for the final window, not just the next.
        let estimate = FlashClient.earlyPreviewWindow(duration: 58, first: 20.39, decode: 10.25, second: 20.44)!
        precondition(!estimate.contains(4.9) && estimate.contains(5.2) && !estimate.contains(10.4))
        for (length, a, b, c) in [(90,20.0,10.0,20.0), (58,20,10,21.1),
                                    (58,26,13,26), (58,20,0,20), (58,Double.nan,10,20)] {
            precondition(FlashClient.earlyPreviewWindow(duration: length, first: a, decode: b, second: c) == nil)
        }
        func progress(_ seq: Int, _ event: String, _ start: Int, _ seconds: Double) -> String {
            #"{"seq":\#(seq),"event":"\#(event)","start":\#(start),"end":\#(start+768),"seconds":\#(seconds)}"#
        }
        // During a standard render, the immutable audio can precede its
        // decoder timing. Read the eligible prefix on that event, never
        // before it, without needing another audio announcement.
        let firstAudio = page(0, [progress(1,"dit",0,8), range(2,0,window)])
        let lateDecoder = page(2, [progress(3,"decoder",0,7)])
        let untilDecode: [Step] = [firstAudio, (job,running), page(2,[]), (job,running), lateDecoder]
        let endDecode: [Step] = [(job,complete),page(3,[],done:true)]
        try await run(untilDecode + chunks(through:window) + [(job,running),page(3,[])] + endDecode,
                      duration:58, lyrics:"First line")
        // A legacy service may omit both starts. A timed-out first read
        // must retry the very same event and offset, without a new POST.
        let legacy = page(0, [cost(1,"dit",768,8),range(2,0,window),cost(3,"decoder",768,7)])
        let repeatTiming = page(2,[cost(3,"decoder",768,7)])
        let retryTiming: [Step] = [legacy,(pcm(0,480_000),.failure(.timedOut)),(job,running),repeatTiming]
        try await run(retryTiming + chunks(through:window) + endDecode, duration:58, lyrics:"First line")
        // At the last window no extrapolation is necessary. Do not start
        // a timing-only read one frame short of five seconds.
        for frames in [215_040,239_999,240_000] {
            let head = page(0, [cost(1,"dit",600,8),range(2,0,frames),cost(3,"decoder",600,7)])
            let expected = frames < 240_000 ? [] : piece(0,frames)
            try await run([head] + expected + endDecode, duration:24, lyrics:"First line")
        }
        // A slow, wrong, or already completed decoder cannot promote the
        // first hop. Nor can a later window with only an overlapping range.
        for timing in [progress(3,"decoder",0,20), progress(3,"decoder",512,7),
                       progress(3,"decoder",0,0), cost(3,"decoder",768,7)] {
            try await run([firstAudio,(job,running),page(2,[timing]),(job,running),page(3,[])] + endDecode,
                          duration:58, lyrics:"First line")
        }
        try await run([firstAudio,(job,complete),page(2,[progress(3,"decoder",0,7)],done:true)],
                      duration:58, lyrics:"First line")
        let stale = page(2,[progress(3,"dit",512,7),range(4,0,window),progress(5,"decoder",512,7)])
        try await run([firstAudio,(job,running),stale,(job,complete),page(5,[],done:true)],
                      duration:58, lyrics:"First line")
        print("PASS late decoder, five-second threshold, legacy timing, same-session retry and stale window veto")
        let short = FlashClient.shortPreviewWindow(duration: 36, denoise: 20.35, decode: 10.33)!
        precondition(abs(short.lowerBound - 15.2) < 0.001 && !short.contains(15) && short.contains(15.3))
        for (length, a, b) in [(30,20.35,10.33), (52,20.35,10.33), (36,26,12), (36,11,9),
                               (36,0,25), (36,22,0), (36,Double.infinity,1), (36,20,Double.nan)] {
            precondition(FlashClient.shortPreviewWindow(duration: length, denoise: a, decode: b) == nil)
        }
        let tailRace = FlashClient.earlyPreviewWindow(duration: 36, first: 20.35, decode: 10.33,
                                                      second: 19.67, secondEnd: 878)
        precondition(tailRace?.contains(0) == true)
        for (length, end, second, decoder) in [(36,768,19.67,10.33), (36,901,19.67,10.33),
                                                (36,878,22,10.33), (36,878,20,16), (58,878,20,10.33)] {
            precondition(FlashClient.earlyPreviewWindow(duration: length, first: 20.35, decode: decoder,
                                                        second: second, secondEnd: end) == nil)
        }
        let firstStable = page(0,[progress(1,"dit",0,20.35),range(2,0,215_040),
                                  progress(3,"decoder",0,10.33),range(4,215_040,window)])
        func lastPass(_ seconds: Double) -> Step {
            page(4,[#"{"seq":5,"event":"dit","start":512,"end":878,"seconds":\#(seconds)}"#])
        }
        let completeShort = [(job,complete),page(5,[],done:true)]
        try await run([firstStable,(job,running),lastPass(19.67)] + chunks(through:window) + completeShort,
                      duration:36, lyrics:"First line")
        try await run([firstStable,(job,running),lastPass(22.0)] + completeShort,
                      duration:36, lyrics:"First line")
        print("PASS standard two-window preview, short final denoise, slowdown veto and duration boundaries.")
        // A 4.48 s packet can become audible together with another WAV.
        // If we need to pace the first window, start before sending frame 0.
        precondition(abs(FlashClient.fastPreviewDelay(duration: 49, denoise: 10.22, decode: 9.75) - 4.49) < 0.001)
        precondition(FlashClient.fastPreviewDelay(duration: 48, denoise: 9, decode: 9.78) == 0)
        precondition(FlashClient.fastPreviewDelay(duration: 24, denoise: 11, decode: 10) == 0)
        precondition(FlashClient.fastPreviewDelay(duration: 48, denoise: .nan, decode: 10) == 0)
        precondition(FlashClient.fastPreviewDelay(duration: 48, denoise: 80, decode: 24) == 20.48)
        let head = page(0, [progress(1,"dit",0,10.22),range(2,0,215_040)])
        let paced = page(2, [progress(3,"decoder",0,9.75),range(4,215_040,window)])
        let firstHop = [head,(job,running),paced,(job,running),page(4,[])]
        try await run(firstHop + [(job,running),later] + chunks(through:2*window) + done, duration:49)
        let timely = page(2, [progress(3,"decoder",0,8.1),range(4,215_040,window)])
        try await run([head,(job,running),timely] + chunks(through:window) +
                      [(job,complete),page(4,[],done:true)], duration:49)
        // A renderer with no valid initial timing has already delivered
        // the first packet. The rest must not be held on its way to Deck.
        let early = [page(0,[range(1,0,215_040)])] + piece(0,215_040) + [(job,running),
            page(1,[progress(2,"dit",0,11),progress(3,"decoder",0,10),range(4,215_040,window)])]
        try await run(early + piece(215_040,695_040) + piece(695_040,window) +
                      [(job,complete),page(4,[],done:true)], duration:49)
        print("PASS slow AB3 startup gate, fast window, full release and already admitted prefix.")
        func render(_ second: Double, first: Double = 20, decoder: Double = 8) -> Step {
            page(0, [progress(1,"dit",0,first), progress(2,"decoder",0,decoder), range(3,0,window),
                     progress(4,"dit",512,second)])
        }
        // With these costs the first page arrives 40 ms too early. The
        // next empty page can release the prefix, without a new audio event.
        let deferred = [render(20), (job,running), page(4,[])]
        let finishFirst = [(job,complete),page(4,[],done:true)]
        try await run(deferred + chunks(through:window) + finishFirst, duration:58, lyrics:"First line")
        try await run([render(22), (job,running), page(4,[])] + finishFirst, duration:58, lyrics:"First line")
        // After the first chunk, retry a transient failure without replaying
        // a frame or needing the service to announce the range again.
        var retry = deferred + piece(0,480_000)
        retry += [(pcm(480_000,960_000), .failure(.timedOut)), (job,running), page(4,[])]
        retry += piece(480_000,960_000) + piece(960_000,window) + finishFirst
        try await run(retry, duration:58, lyrics:"First line")
        let paused: Script.Reply = .data(Data(#"{"id":"preview_1","status":"paused"}"#.utf8))
        try await run([render(20), (job,paused), (job,running), page(4,[])] + finishFirst,
                      duration:58, lyrics:"First line")
        print("PASS timed first prefix on idle poll, slow-down veto, partial read retry and paused job")

        let prefix = [page(0, [range(1, 0, 2)])] + piece(0, 2)
        try await run(prefix, cancel: true)
        for bad in [range(1, 2, 4), range(3, 2, 4), range(2, 3, 4), range(2, 2, 4, rate: 44_100)] {
            try await run(prefix + [(job, running), page(1, [bad]), (job, complete)])
        }
        for reply in [Script.Reply.data(Data(count: 7)), .data(Data([0, 0, 192, 127, 0, 0, 0, 0]))] {
            try await run([page(0, [range(1, 0, 1)]), (pcm(0, 1), reply), (job, complete)], expectBadAudio: true)
        }
        // A running job may announce a range a moment before its PCM endpoint
        // is ready. Treat only that 404 as a bounded same-job retry.
        try await run([page(0, [range(1, 0, 1)]), (pcm(0, 1), .http(404)),
                       (job, complete), page(0, [range(1, 0, 1)])] + piece(0, 1))
        // A transient PCM timeout keeps the same cursor and retries after the
        // job reaches complete instead of permanently disabling preview.
        try await run([page(0, [range(1, 0, 1)]), (pcm(0, 1), .failure(.timedOut)),
                       (job, complete), page(0, [range(1, 0, 1)])] + piece(0, 1))
        // A terminal job can expose its event page just before the PCM range
        // is readable. Re-read the same session after the 404 instead of
        // silently abandoning the preview or submitting a second song.
        try await run([page(0, [range(1, 0, 1)]), (pcm(0, 1), .http(404)),
                       page(0, [range(1, 0, 1)])] + piece(0, 1), terminal: true)
        // A real completed job can expose its whole event backlog on the first
        // read. Keep this separate from the running-job cases above so a
        // terminal page cannot accidentally suppress the preview callback.
        actor TerminalSink {
            var calls = 0
            var frames = 0
            var runningStates: [Bool] = []
            func append(frame: Int, bytes: Int, running: Bool) {
                calls += 1
                frames += bytes / 8
                runningStates.append(running)
                precondition(frame >= 0)
            }
        }
        let terminalJob = "GET /api/sessions/preview_terminal"
        let terminalEvents = terminalJob + "/events?since=0&progress=1"
        let terminalNext = terminalJob + "/events?since=256&progress=1"
        func terminalPCM(_ from: Int, _ to: Int) -> String {
            terminalJob + "/pcm?start=\(from)&end=\(to)&mix=preview"
        }
        let terminalRange = 1_152_000
        let firstTerminalPage = (1...256).map { #"{"event":"dit","seq":\#($0),"start":0.5}"# }
        let secondTerminalPage = (257...331).map { seq -> String in
            if seq == 327 { return range(seq, 0, 215_040) }
            if seq == 330 { return range(seq, 215_040, terminalRange) }
            return #"{"event":"dit","seq":\#(seq),"start":0.5}"#
        }
        func completedPage(_ records: [String]) -> Script.Reply {
            let json = #"{"events":[\#(records.joined(separator: ","))],"status":"complete"}"#
            return .data(Data(json.utf8))
        }
        func terminalPCMData(_ from: Int, _ to: Int) -> Script.Reply {
            .data(Data(repeating: 1, count: (to - from) * 8))
        }
        let sink = TerminalSink()
        let terminalScript = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"preview_terminal","status":"complete"}"#.utf8))),
            (terminalEvents, completedPage(firstTerminalPage)),
            (terminalNext, completedPage(secondTerminalPage)),
            (terminalPCM(0, 215_040), terminalPCMData(0, 215_040)),
            (terminalPCM(215_040, 695_040), terminalPCMData(215_040, 695_040)),
            (terminalPCM(695_040, terminalRange), terminalPCMData(695_040, terminalRange)),
            (terminalJob + "/wav", .data(wav))
        ])
        let terminalClient = FlashClient(supportsLiveSampler: true, mockTransport: { try await terminalScript.send($0) })
        let terminalAudio = try await terminalClient.generate(caption: "test", lyrics: "", bpm: 72,
                                                               duration: 24, seed: 1, liveShortage: true,
                                                               onPCM: { frame, bytes, running in
                                                                   await sink.append(frame: frame, bytes: bytes.count, running: running)
                                                               }, progress: { _ in })
        let terminalCalls = await sink.calls
        let terminalFrames = await sink.frames
        let terminalStates = await sink.runningStates
        let terminalFinished = await terminalScript.finished
        precondition(terminalAudio == wav && terminalCalls == 3 && terminalFrames == terminalRange &&
                     terminalStates == [false, false, false] && terminalFinished,
                     "Completed event backlog did not deliver the expected preview callbacks")
        // Persistent running failures stop preview polling after three tries,
        // while the same job continues to a complete WAV with a clear notice.
        try await run([page(0, [range(1, 0, 1)]), (pcm(0, 1), .http(404)), (job, running),
                       page(0, [range(1, 0, 1)]), (pcm(0, 1), .http(404)), (job, running),
                       page(0, [range(1, 0, 1)]), (pcm(0, 1), .http(404)), (job, complete)],
                      expectFallback: true)
        try await run([], callback: false)
        try await run([], supported: false)
        try await run([], shortage: false)
        try await run([], duration: 23)
        try await run([], duration: 91)
        try await run([], duration: 91, lyrics: "Morning light")
        try await run([], supported: false, lyrics: "Morning light")
        try await run([], shortage: false, lyrics: "Morning light")
        for (duration, lyrics) in [(61, ""), (90, ""), (57, "Morning light"), (90, "Morning light")] {
            try await run(prefix + [(job, complete), page(1, [], done: true)], duration: duration, lyrics: lyrics)
        }
        try await run(prefix, duration: 57, lyrics: "Morning light", cancel: true)
        print("PASS vocal and extended Flash previews with unmodified sampling, boundaries and cancellation")
        print("PASS same-job preview, pagination, 4.48/20.48/47.48 s, overlaps, invalid data, fallback and cancellation")
    }

    private actor Handoff {
        var reached = Set<String>()
        var released = Set<String>()
        func mark(_ key: String) { reached.insert(key) }
        func release(_ key: String) { released.insert(key) }
        func wait(_ key: String, untilReleased: Bool = false) async throws {
            for _ in 0..<1000 {
                if (untilReleased ? released : reached).contains(key) { return }
                try await Task.sleep(for: .milliseconds(3))
            }
            preconditionFailure("Generation handoff stalled at " + key)
        }
        func suspend(_ key: String) async throws {
            mark(key)
            try await wait(key, untilReleased: true)
        }
    }

    // Hold both responses so the test never depends on the exact timing of
    // the server. Cancelled edits must not even reach POST /sessions.
    private static func checkHandoff(_ audio: Data) async throws {
        let script = Script([
            ("POST /api/sessions", .data(Data(#"{"id":"old","status":"queued"}"#.utf8))),
            ("POST /api/sessions/old/stop", .data(Data())),
            ("POST /api/sessions", .data(Data(#"{"id":"latest","status":"complete"}"#.utf8))),
            ("GET /api/sessions/latest/wav", .data(audio))
        ])
        let gate = Handoff()
        let client = FlashClient(mockTransport: { request in
            let response = try await script.send(request)
            if request.url?.path == "/api/sessions" {
                let fields = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                if fields["seed"] as? Int == 1 { try await gate.suspend("create") }
                else {
                    let stopped = await gate.released.contains("stop")
                    precondition(stopped && fields["seed"] as? Int == 12)
                }
            } else if request.url?.path.hasSuffix("/stop") == true { try await gate.suspend("stop") }
            return response
        })
        func start(_ id: Int) -> Task<Data, Error> {
            Task {
                try await client.generate(caption: "edit " + String(id), lyrics: "", bpm: 72,
                                          duration: 24, seed: id) { message in
                    if message == "正在切换生成要求" { Task { await gate.mark(String(id)) } }
                }
            }
        }
        func expectCancellation(_ task: Task<Data, Error>) async throws {
            do { _ = try await task.value; preconditionFailure("Obsolete audio returned") }
            catch is CancellationError { }
        }
        let old = start(1)
        try await gate.wait("create")
        old.cancel()
        for id in 2...11 {
            if id == 7 {
                await gate.release("create")
                try await gate.wait("stop")
            }
            let intermediate = start(id)
            try await gate.wait(String(id))
            intermediate.cancel()
            try await expectCancellation(intermediate)
        }
        let newest = start(12)
        try await gate.wait("12")
        let status = try await client.probe()
        precondition(status.ready)
        await gate.release("stop")
        try await expectCancellation(old)
        let bytes = try await newest.value
        let finished = await script.finished
        precondition(finished && bytes == audio)
        print("PASS 12 rapid edits, 2 creates, 1 owned stop, no stale WAV, independent probe")
    }
    #endif

    static func run() async throws {
        try checkRequests()
        try checkControls()
        #if SILENT_UI_TEST
        try await checkRecovery()
        try await checkPlanReadback()
        #endif
        if CommandLine.arguments.dropFirst().first == "--offline" {
            print("PASS Flash and ACE-Step request serialization, optional fields and validation")
            return
        }
        let client = FlashClient(port: 23765)
        let state = try await client.probe()
        print("Flash \(state.isFlash) · \(state.state) · busy \(state.busy)")
        guard state.isFlash, state.ready, !state.busy, state.root != nil,
              CommandLine.arguments.dropFirst().first == "--generate-once" else { return }
        let out = URL(fileURLWithPath: "随听-Flash实测.wav")
        guard !FileManager.default.fileExists(atPath: out.path) else { print("文件已存在，跳过生成"); return }
        let bytes = try await client.generate(
            caption: "Instrumental intimate felt piano, slow and serene, warm delicate melody, gentle sustained chords, soft room ambience, no vocals, no drums. A short lyrical miniature with a natural quiet ending.",
            lyrics: "", bpm: 66, duration: 24, seed: 82761,
            progress: { print($0) })
        try bytes.write(to: out, options: .withoutOverwriting)
        let player = try AVAudioPlayer(data: bytes)
        print("已验证 \(player.duration) 秒 · \(player.numberOfChannels) 声道 · \(bytes.count) 字节")
    }
}
