// swiftc -O native/{ACEControls,Deck,FlashPlayback,ModelDownload,FlashShelf,FlashPrompt,Direction,MusicPreview,MusicTraits,ListeningMemory,FavoriteLibrary,RecentLibrary,SunoAuth,SunoClient,SunoSession,SunoFiles,tools/LiveCheck}.swift -o /tmp/LiveCheck
// Drive the production queue and AVAudioPlayers with silent PCM and an isolated producer.
import AVFoundation
import Combine

@MainActor final class GeneratorStore: ObservableObject {
    let memory: ListeningMemory
    // This is an isolated silent test store. Do not make its history writes
    // depend on the developer machine's remaining disk reserve.
    lazy var recent = RecentLibrary(root: memory.recentRoot, favorites: memory.library,
                                    minimumFreeBytes: 0, minimumIndexFreeBytes: 0)
    var useFlashOnOpen = true
    lazy var suno = SunoSession(downloadFolder: memory.recentRoot.appending(path: "TestSongs"))
    private var privacyObserver: AnyCancellable?
    init(root: URL, now: @escaping () -> Date = Date.init) {
        memory = ListeningMemory(root: root, now: now)
        // Match GeneratorStore's ownership of the on-disk recent index.
        privacyObserver = memory.changes.sink { [weak self] change in
            if case .clear = change { self?.recent.clear() }
        }
    }
    @Published var client: FlashClient? = FlashClient()
    @Published var flashSelected = true
    @Published var selected = FlashShelf.Source.flash
    @Published var retryID = 0
    var starting = false
    var warming = false
    var generation = ""
    var generationError: String?
    var freeBytes: Int64 = 4_000_000_000
    var volumeReadable = true
    var generationFreeBytes: Int64? { volumeReadable ? freeBytes : nil }
    var bootstrapDelay = 0
    var bootComplete = false
    func bootstrap() async {
        try? await Task.sleep(for: .milliseconds(bootstrapDelay))
        bootComplete = true
    }
}

struct FlashClient: Equatable {
    let supportsLiveSampler = true
    func acceptedPlanCaption(_ plan: String?, lyrics: String) -> Bool { plan != nil }
    @MainActor static var calls = 0
    @MainActor static var receive: (@Sendable (Int, Data, Bool) async -> Void)?
    @MainActor static var previewDemand: (@Sendable () async -> Bool)?
    @MainActor static var completed = 0
    @MainActor static var delay = 55
    @MainActor static var duration = 1200
    @MainActor static var failOnce = false
    @MainActor static var active = 0
    @MainActor static var controls: (key: String?, beats: Int?, language: String?)?
    @MainActor static var lastLyrics = ""
    @MainActor static var lastCaption = ""
    @MainActor static var completedCaptions: [String]?
    @MainActor static var lastPlan: String?
    @MainActor static var lastControls = ACEControls()
    @MainActor static var lastSeed = 0
    @MainActor static var lastUseScore = false
    @MainActor static var supply: (low: Bool, automatic: Bool) = (false, false)
    // When non-nil, the test controls exactly when a complete WAV arrives.
    @MainActor static var deliveries: [Int]?

    static func silent(_ milliseconds: Int) -> Data {
        let frames = milliseconds * 16
        var bytes = Data()
        func word(_ n: Int, _ size: Int = 4) {
            for i in 0..<size { bytes.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        bytes.append(contentsOf: "RIFF".utf8); word(36 + frames * 2)
        bytes.append(contentsOf: "WAVEfmt ".utf8); word(16); word(1, 2); word(1, 2)
        word(16000); word(32000); word(2, 2); word(16, 2)
        bytes.append(contentsOf: "data".utf8); word(frames * 2); bytes.append(Data(count: frames * 2))
        return bytes
    }

    @MainActor func generate(caption: String, lyrics: String, bpm: Int, duration: Int, seed: Int,
                             keyscale: String? = nil, timesignature: Int? = nil, language: String? = nil,
                             liveShortage: Bool = false, automaticDuration: Bool = false,
                             planCaption: String? = nil,
                             useScore: Bool = false,
                             controls: ACEControls = .init(),
                             previewRequested: (@Sendable () async -> Bool)? = nil,
                             onPCM: (@Sendable (Int, Data, Bool) async -> Void)? = nil,
                             progress: @escaping @Sendable (String) -> Void) async throws -> Data {
        // Match FlashSubmissions: a task cancelled on the hop back to the
        // main actor must not own a callback or count as a submission.
        try Task.checkCancellation()
        Self.calls += 1
        Self.previewDemand = previewRequested
        Self.receive = onPCM
        Self.supply = (liveShortage, automaticDuration)
        Self.controls = (keyscale, timesignature, language)
        Self.lastLyrics = lyrics
        Self.lastCaption = caption
        Self.lastPlan = planCaption
        Self.lastControls = controls
        Self.lastSeed = seed
        Self.lastUseScore = useScore
        Self.active += 1
        defer { Self.active -= 1 }
        try await Task.sleep(for: .milliseconds(Self.delay))
        if Self.failOnce {
            Self.failOnce = false
            throw URLError(.timedOut)
        }
        while Self.deliveries?.isEmpty == true {
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        Self.completed += 1
        Self.completedCaptions?.append(caption)
        if let ms = Self.deliveries?.removeFirst() {
            // A negative duration requests a distinct recording of the same length.
            var wav = Self.silent(abs(ms))
            if ms < 0 { wav[44] = 1 }
            return wav
        }
        return Self.silent(Self.duration + Self.completed)
    }
}

private final class BridgeReadGate: @unchecked Sendable {
    private let started=DispatchSemaphore(value:0)
    private let release=DispatchSemaphore(value:0)
    func lock() { started.signal(); _ = release.wait(timeout:.now()+6) }
    var hasStarted:Bool { started.wait(timeout:.now()) == .success }
    func unlock() { release.signal() }
}
extension FlashShelf {
    fileprivate func holdForBridgeTest(_ gate:BridgeReadGate) { gate.lock() }
}

@main struct LiveCheck {
    static func verify(_ passed: Bool, line: Int = #line) {
        guard passed else { print("Check failed at line", line); exit(1) }
    }
    @MainActor static func until(_ test: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<500 {
            if test() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        verify(false, line: line)
    }

    @MainActor static func checkEmptyStartup(_ root: URL) async throws {
        for live in [true, false] {
            for delayed in [false, true] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(delayed)")
                let store = GeneratorStore(root: dir)
                // Simulate the model warming up with no prior recordings or demo.
                store.client = nil
                store.warming = true
                store.flashSelected = !delayed
                var clock = 0.0
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max), uptime: { clock })
                var resumed: [Double] = []
                deck.onLiveResumeForCheck = { available, kind in
                    verify(kind == "wav")
                    resumed.append(available)
                }
                let before = FlashClient.calls
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.start(store, live: live)
                if delayed {
                    clock += 8
                    verify(deck.timing.waitCount == 0)
                    store.flashSelected = true
                    try await until { deck.waiting }
                }
                verify(deck.waiting && deck.buffering == live && deck.playbackRequested)
                verify(!deck.playing && !deck.hasOutput && deck.history.isEmpty)
                clock += 3
                verify(deck.liveWaits.total == (live ? 3 : 0))
                deck.toggle()
                store.warming = false
                store.client = FlashClient()
                FlashClient.deliveries = [4999]
                try await until { deck.bufferedSeconds == 4 && FlashClient.calls > before }
                clock += 15
                verify(!deck.playbackRequested && !deck.playing && !deck.hasOutput)
                verify(deck.waiting && deck.history.isEmpty && resumed.isEmpty)
                verify(deck.liveWaits.total == (live ? 3 : 0))
                deck.toggle()
                if live {
                    verify(deck.buffering && !deck.hasOutput && deck.resumeBuffer == 4)
                    clock += 2
                    FlashClient.deliveries = [1]
                    try await until { deck.playing && deck.hasOutput }
                    verify(resumed == [5] && deck.timing.waitCount == 2)
                    verify(deck.liveWaits.total == 5 && deck.liveWaits.longest == 3)
                } else {
                    verify(resumed.isEmpty && deck.timing.waitCount == 0)
                    verify(deck.playing && deck.hasOutput && deck.liveWaits.total == 0)
                }
                verify(!deck.waiting && deck.history.count == 1 && deck.gapCount == 0)
            }
        }
        print("PASS empty startup, late local selection, paused WAV, active waiting only and 4.999/5 s LIVE gate")
    }

    // Off-device signal checks. A 1 kHz test tone has no model or hardware
    // dependency. Reference gains use independent 48 kHz BS.1770 filtering.
    static func checkPreviewLevel() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        func sound(_ count: Int, offset: Int = 0, level: Float = 0.5, right: Float = -0.5) -> AVAudioPCMBuffer {
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            b.frameLength = b.frameCapacity
            let ch = b.floatChannelData!
            for i in 0..<count {
                let x = level * Float(sin(2 * Double.pi * Double(offset + i) / 48))
                ch[0][i] = x
                ch[1][i] = x * right
            }
            return b
        }
        let level = FlashPreviewLevel.openingGain
        verify(level([]) == 1 && level([sound(1)]) == 1)
        verify(level([sound(48000, level: 0)]) == 1 && level([sound(48000, level: 0.001)]) == 1)
        let tone = sound(48000)
        let expected = level([tone])
        verify(abs(expected - 0.4006424) < 0.00001)
        verify(abs(level([sound(48000, right: 1)]) - 0.31673563) < 0.00001)
        verify(abs(level([sound(48000, right: 0)]) - 0.44793182) < 0.00001)
        verify(abs(level([tone, sound(48000, level: 0.0005), sound(48000, level: 0)]) - 0.43455315) < 0.00001)
        // A one-frame first packet and a split inside a hop must not reset
        // either K-weighting filter or start a fresh loudness window.
        let split = [sound(1), sound(4797, offset: 1), sound(43202, offset: 4798)]
        verify(level(split) == expected)
        let twenty = Array(repeating: tone, count: 20)
        verify(level(twenty) == level(twenty + [sound(48000, level: 18)]))
        let first = tone.floatChannelData!
        verify(first[0][12] == 0.5 && first[1][12] == -0.25)
        FlashPreviewLevel.prepare(tone, gain: expected)
        verify(first[0][12] == 0.5 * expected && first[1][12] == -0.25 * expected)
        let spike = sound(1400, level: 32)
        FlashPreviewLevel.prepare(spike, gain: 1)
        let channels = spike.floatChannelData!
        for i in 0..<Int(spike.frameLength) {
            verify(abs(channels[0][i]) <= 0.99001 && channels[1][i] == -0.5 * channels[0][i])
        }
        verify(channels[0][12] > 0.98 && channels[0][36] < -0.98)
        print("PASS Flash preview level, independent stereo filtering, silence, gating, packet seams and linked peak control.")
    }

    @MainActor static func checkAudibleTempoCorrection(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "ordinary")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            let clip = FlashClient.silent(24017)
            let key = ListeningMemory.recordingKey(clip)
            let base = Direction().adjustFlash("民谣，纯音乐，96 BPM，4/4拍，E小调，24秒")
            let piece = Piece(id: 2, direction: base, viaFlash: true)
            let p = piece.flashPrompt()
            store.memory.rememberCached(key, traits: MusicTrait.fromPiece(piece, submitted: p),
                                        direction: base, recording: .init(base, prompt: p))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: live, saved: [clip])
            let playing = deck.recordingForCheck
            try await until { FlashClient.active == 1 }
            let first = "再快一点"
            deck.update(deck.flashRevision(first), note: first)
            try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("102 BPM") }
            let old = FlashClient.receive, calls = FlashClient.calls
            let next = "不是快一点，是躁一点"
            let notes = store.memory.notes.map(\.id)
            guard let preview = deck.editorRevision(next, useGenerator: true, temporary: false, sessionOnly: true)
            else { verify(false); return }
            verify(preview.targetBPM == 96 && deck.direction.targetBPM == 102 && FlashClient.calls == calls)
            deck.update(preview, note: next)
            try await until { FlashClient.active == 1 && FlashClient.calls > calls }
            verify(deck.direction == preview && deck.currentKeyForCheck == key && deck.recordingForCheck === playing)
            verify(FlashClient.lastPlan?.contains("hard rock.") == true && FlashClient.lastCaption.contains("96 BPM"))
            await old?(0, Data(count: 240000 * 8), true)
            verify(!deck.previewing && !deck.ready && deck.resumeBuffer == 0 && deck.gapCount == 0)
            verify(store.memory.notes.map(\.id) == notes && deck.playing && FlashClient.calls == calls + 1)
        }
        print("PASS tempo correction follows audible 96 BPM, drops pending 102 BPM and its late callback.")
    }

    @MainActor static func checkUnexpectedVoice(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "regular")
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.setFirstTakeForCheck(3)
            deck.start(store, live: live)
            deck.update(Direction().adjustFlash("硬摇滚，纯音乐，132 BPM，4/4拍，E小调，24秒"))
            let before = FlashClient.calls
            store.client = FlashClient()
            try await until { FlashClient.calls == before + 1 }
            let wav = FlashClient.silent(24009), key = ListeningMemory.recordingKey(wav)
            FlashClient.deliveries = [24009]
            try await until { deck.currentKeyForCheck == key && FlashClient.calls == before + 2 && deck.playing }
            deck.like()
            let original = deck.piece, player = deck.recordingForCheck
            let report = "说好了纯音乐，怎么还有人声"
            guard let proposed = deck.editorRevision(report, useGenerator: true, temporary: false,
                                                     sessionOnly: false) else { verify(false); return }
            verify(proposed.instrumentalRepair == original.id && proposed.sessionOnly)
            deck.update(proposed, note: report)
            try await until { FlashClient.calls == before + 3 }
            verify(FlashClient.lastLyrics.isEmpty && FlashClient.lastCaption.contains("hard rock"))
            verify(FlashClient.lastPlan?.contains("Electric guitars play every melodic phrase") == true)
            verify(deck.recordingFeedback(report, temporary: false)?.issue != nil)
            verify(deck.piece == original && deck.recordingForCheck === player && deck.playing && deck.gapCount == 0)
            verify(deck.isFavorite && store.memory.library.audio(for: key) == wav)
            verify(store.memory.notes.isEmpty && store.memory.excludedRecordingKeys.isEmpty)
            let next = "下一首爵士，英文女声，96 BPM，3/4拍，G大调，36秒"
            guard let singer = deck.editorRevision(next, useGenerator: true, temporary: false,
                                                   sessionOnly: false) else { verify(false); return }
            deck.update(singer, note: next)
            try await until { FlashClient.calls == before + 4 }
            verify(!FlashClient.lastLyrics.isEmpty && deck.direction.instrumentalRepair == nil)
            let complaint = deck.recordingFeedback("这首怎么还有人声", temporary: false)
            verify(complaint?.rule == .quality && complaint?.edit == nil && complaint?.issue == nil)
            verify(deck.recordingForCheck === player && store.memory.library.audio(for: key) == wav)
            let notes = store.memory.notes.map(\.id)
            for blocked in ["副歌只要哼唱，主歌正常唱", "这里有人在哼吗", "记住我喜欢哼唱"] {
                verify(deck.editorRevision(blocked, useGenerator: true, temporary: false, sessionOnly: false) == nil)
                verify(deck.revisionIssue(blocked) != nil)
            }
            for (index, text) in ["只要哼唱，不要歌词", "恢复正常唱"].enumerated() {
                guard let edit = deck.editorRevision(text, useGenerator: true, temporary: false,
                                                    sessionOnly: false) else { verify(false); return }
                verify(edit.isHumming == (index == 0) && edit.sessionOnly)
                deck.update(edit, note: text)
                try await until { FlashClient.calls == before + 5 + index }
                verify(FlashClient.lastCaption.contains("female vocal") && !FlashClient.lastLyrics.isEmpty)
                if index == 0 {
                    verify(FlashClient.lastLyrics.contains("Mmm") && FlashClient.lastPlan == nil)
                } else {
                    verify(!FlashClient.lastLyrics.contains("Mmm") && FlashClient.lastCaption.contains("in English"))
                }
                verify(deck.recordingForCheck === player && deck.playing && deck.gapCount == 0)
                verify(store.memory.notes.map(\.id) == notes && store.memory.library.audio(for: key) == wav)
            }
        }
        print("PASS regular and LIVE keep playing while switching from singing to humming and back.")
        print("PASS unexpected vocals: fresh instrumental, playback and favorite retained, later singer respected.")
    }

    @MainActor static func checkFavoriteStorage(_ root: URL) async throws {
        for live in [false,true] {
            for scenario in ["full", "preview", "skip", "private", "discard", "clear", "disable", "close"] {
                try await until { FlashClient.active == 0 }
                let name = "\(live)-\(scenario)"
                let dir = root.appending(path: name)
                let store = GeneratorStore(root: dir)
                let memory = store.memory
                let library = memory.library
                let a = FlashClient.silent(7180), b = FlashClient.silent(6320)
                let c = FlashClient.silent(3400)
                let ka = ListeningMemory.recordingKey(a), kb = ListeningMemory.recordingKey(b)
                let kc = ListeningMemory.recordingKey(c)
                library.simulatedAvailableBytes = 600_000_000
                try library.add(key: kc, title: "已存", viaFlash: true, data: c)
                let exact = 512_000_000 + Int64(a.count)
                library.simulatedAvailableBytes = exact - 1
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                store.client = nil
                deck.start(store, live: live)
                var order = Direction().adjustFlash("硬摇滚，纯音乐，132 BPM，24秒")
                order.sessionOnly = scenario == "private"
                deck.update(order)
                store.client = FlashClient()
                try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("hard rock") }
                let source: Piece
                if scenario == "full" {
                    FlashClient.deliveries = [7180]
                    try await until { deck.playing && deck.currentKeyForCheck == ka }
                    source = deck.piece
                    deck.like()
                } else {
                    guard let demand = FlashClient.previewDemand, let feed = FlashClient.receive else { verify(false); return }
                    verify(await demand())
                    await feed(0,Data(count: 240000 * 8),true)
                    try await until { deck.previewing && deck.playing }
                    source = deck.piece
                    deck.like()
                    verify(deck.favoritePending)
                    if scenario != "preview" { deck.advance() }
                    FlashClient.deliveries = [7180]
                }
                try await until { deck.nextFavoriteRetry?.key == ka && !deck.favoritePending }
                verify(deck.nextFavoriteRetry?.title == source.title && deck.favoriteIssue?.contains("空间不足") == true)
                verify(memory.likedCount == 0 && library.audio(for: ka) == nil && !deck.isFavorite(source))
                verify(deck.favorites.count == 1 && library.audio(for: kc) == c)
                deck.favoriteIssue = nil
                deck.retryFavoriteSave(ka)
                verify(deck.nextFavoriteRetry?.count == 1 && library.audio(for: ka) == nil)
                if scenario == "full" || scenario == "preview" { deck.advance() }
                FlashClient.deliveries = [6320]
                try await until { deck.currentKeyForCheck == kb && deck.playing }
                let current = deck.piece, player = deck.recordingForCheck
                switch scenario {
                case "clear": memory.clear()
                case "disable": memory.setEnabled(false)
                case "close": deck.close()
                case "discard": deck.discardFavoriteSave(ka)
                default: break
                }
                let posts = FlashClient.calls
                let save = ["full","preview","skip","private"].contains(scenario)
                verify((deck.nextFavoriteRetry != nil) == save)
                library.simulatedAvailableBytes = exact
                deck.retryFavoriteSave(kb)
                verify(library.audio(for: ka) == nil && library.audio(for: kb) == nil)
                deck.retryFavoriteSave(ka)
                deck.retryFavoriteSave(ka)
                verify(deck.nextFavoriteRetry == nil && FlashClient.calls == posts)
                if save {
                    verify(deck.playing && deck.piece == current && deck.recordingForCheck === player && !deck.isFavorite)
                    verify(deck.favorites.count == 2 && deck.favorites.first?.id == source.id)
                }
                let cold = ListeningMemory(root: dir)
                verify(cold.library.audio(for: kc) == c && cold.library.audio(for: kb) == nil)
                verify(cold.library.audio(for: ka) == (save ? a : nil))
                verify(cold.likedCount == (save && scenario != "private" ? 1 : 0))
                print("PASS favorite storage",name,"saved",save,"votes",cold.likedCount)
            }
        }
    }

    @MainActor static func checkCollectionResume(_ root: URL) async throws {
        let waves = [6101, 6202, 6303, 6404].map(FlashClient.silent)
        let keys = waves.map(ListeningMemory.recordingKey)
        for scenario in ["queued", "reserve", "heard", "fresh", "once"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: scenario)
            let store = GeneratorStore(root: dir)
            let library = store.memory.library
            library.simulatedAvailableBytes = 600_000_000
            if scenario == "heard" {
                store.memory.record(.finished, key: keys[1], traits: [.piano])
            } else {
                for i in [2, 1] { try library.add(key: keys[i], title: "录音 \(i)", viaFlash: true, data: waves[i]) }
            }
            var clock = 0.0
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max), uptime: { clock })
            store.freeBytes = 800_000_000
            let initial = FlashClient.calls
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            let stock = [waves[0], waves[1]] + (scenario == "fresh" ? [waves[3]] : [])
            let live = scenario != "heard" && scenario != "reserve"
            deck.start(store, live: live, saved: stock)
            verify(deck.playing && deck.currentKeyForCheck == keys[0])
            if live { deck.setLive(false) }
            if scenario == "once" {
                let words = "只改下一首，纯音乐，73 BPM，之后照旧"
                guard let next = deck.editorRevision(words, useGenerator: true, temporary: false,
                                                     sessionOnly: true) else { verify(false); return }
                deck.update(next, note: words)
            }
            if scenario != "heard" {
                deck.playFavorites()
                verify(deck.playingFavorites && deck.currentKeyForCheck == keys[1])
                if scenario == "reserve" { deck.advance(); verify(deck.currentKeyForCheck == keys[2]) }
                deck.leaveFavorites()
            }
            deck.advance()
            verify(!deck.repeating && FlashClient.calls == initial && deck.storageDeficitMB == 700)
            if scenario == "fresh" { verify(deck.playing && deck.currentKeyForCheck == keys[3]) }
            else { verify(deck.waiting && !deck.playing && !deck.hasOutput) }
            verify(deck.onlyNextTrack == (scenario == "once"))
            store.freeBytes = 1_500_000_000
            clock = 5
            deck.tick()
            try await until { FlashClient.active == 1 }
            verify(FlashClient.calls == initial + 1 && deck.storageHold == nil)
            if scenario == "once" { verify(FlashClient.lastCaption.contains("73 BPM") && FlashClient.lastLyrics.isEmpty) }
            if scenario != "heard" {
                verify(store.memory.recentlyHeardKeys.isEmpty)
                verify(library.audio(for: keys[1]) == waves[1] && library.audio(for: keys[2]) == waves[2])
            }
        }
        print("PASS leave offline favorites, no phantom stock, no stale replay, latest request resumes once.")
    }

    @MainActor static func checkFavoriteRecovery(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "regular")
            let source = FlashClient.silent(6924), other = FlashClient.silent(7146)
            let key = ListeningMemory.recordingKey(source)
            let former = GeneratorStore(root: dir)
            verify(former.recent.remember(key: key, title: "雨天", viaFlash: true, artwork: 2,
                traits: [.jazz, .instrumental], data: source, bpm: 96, meter: "3/4", keyscale: "G major") == .saved)
            let store = GeneratorStore(root: dir)
            store.client = nil
            var clock = 0.0
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max),
                            historyAudioLimit: 0, uptime: { clock })
            defer { deck.close() }
            deck.start(store, live: live, saved: [other])
            guard let old = deck.history.first(where: { $0.title == "雨天" }) else { verify(false); return }
            let current = deck.piece, player = deck.recordingForCheck, calls = FlashClient.calls
            let library = store.memory.library
            let boundary = 512_000_000 + Int64(source.count)
            library.simulatedAvailableBytes = boundary - 1
            deck.like(old)
            guard let revoked = deck.nextFavoriteRetry else { verify(false); return }
            verify(revoked.key == key && deck.unsavedFavoriteCount == 1 && !deck.isFavorite(old))
            deck.discardFavoriteSave(key, id: revoked.id)
            deck.like(old)
            guard let active = deck.nextFavoriteRetry else { verify(false); return }
            verify(active.id != revoked.id && deck.waitingForFavoriteSpace(old) && !deck.waitingForFavoriteSpace(current))
            deck.discardFavoriteSave(key, id: revoked.id)
            clock = 5
            deck.tick()
            verify(deck.unsavedFavoriteCount == 1 && store.memory.likedCount == 0 && library.items.isEmpty)
            deck.favoriteIssue = "另一首的提示"
            library.simulatedAvailableBytes = boundary
            deck.retryFavoriteSave(key, id: revoked.id)
            clock = 9.99
            deck.tick()
            verify(library.items.isEmpty && deck.nextFavoriteRetry?.id == active.id)
            clock = 10
            deck.tick()
            deck.retryFavoriteSave(key, id: active.id)
            deck.recheckStorage()
            verify(deck.favoriteIssue == "另一首的提示")
            verify(deck.unsavedFavoriteCount == 0 && library.audio(for: key) == source)
            verify(deck.isFavorite(old) && !deck.isFavorite && store.memory.likedCount == 1)
            verify(store.memory.knownBPM(for: key) == 96 && FlashClient.calls == calls)
            verify(player === deck.recordingForCheck && current == deck.piece && deck.playing && deck.gapCount == 0)
            verify(library.fullWrites + library.clonedWrites == 1)
            let recovered = ListeningMemory(root: dir)
            verify(recovered.library.audio(for: key) == source && recovered.likedCount == 1)
            print("PASS cold history auto-save, same-key stale controls, one vote, no takeover", live,
                  "clone/full", library.clonedWrites, library.fullWrites)
        }
    }

    @MainActor static func checkFavoriteRelink(_ root: URL) async throws {
        for clear in [false, true] {
            let dir = root.appending(path: clear ? "clear" : "rebind")
            let source = FlashClient.silent(15630)
            let key = ListeningMemory.recordingKey(source)
            let store = GeneratorStore(root: dir)
            let memory = store.memory, library = memory.library
            store.client = nil
            library.simulatedAvailableBytes = 600_000_000
            try library.add(key: key, title: "旧收藏", viaFlash: true, data: source)
            let recent = RecentLibrary(root: memory.recentRoot, favorites: library,
                                       minimumFreeBytes: .max, minimumIndexFreeBytes: 0)
            store.recent = recent
            verify(recent.remember(key: key, title: "旧收藏", viaFlash: true, artwork: 0,
                traits: [.femaleVoice, .jazz, .restrainedRhythm], data: source, vocalLanguage: .english,
                bpm: 96, meter: "3/4", keyscale: "G major", drumPart: .soft, requestedSeconds: 24) == .saved)
            var clock = 0.0
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max),
                            historyAudioLimit: 0, uptime: { clock })
            defer { deck.close() }
            deck.start(store, live: true)
            guard let selected = deck.offlineFavorites.first else { verify(false); return }
            deck.playFavorites(startingAt: selected)
            try await until { deck.currentKeyForCheck == key && deck.playing }
            deck.leaveFavorites()
            let date = recent.items.first?.date
            let player = deck.recordingForCheck
            deck.like()
            verify(!deck.isFavorite && recent.items.isEmpty && library.audio(for: key) == nil)
            for _ in 0..<3 {
                clock += 6
                deck.recheckStorage()
                deck.tick()
                try await Task.sleep(for: .milliseconds(30))
                verify(recent.items.isEmpty && library.items.isEmpty && !deck.retryingHistory)
            }
            if clear { memory.clear() }
            deck.like()
            verify(deck.isFavorite && deck.recordingForCheck === player && library.audio(for: key) == source)
            if clear {
                verify(recent.items.isEmpty && !deck.canFollow(deck.piece))
            } else {
                verify(recent.items.count == 1 && recent.items.first?.date == date)
                let again = RecentLibrary(root: memory.recentRoot, favorites: library)
                verify(again.audio(for: key) == source && again.items.first?.date == date)
                verify(again.items.first?.vocalLanguage == .english && again.items.first?.drumPart == .soft)
                verify(again.items.first?.requestedSeconds == 24 && again.items.first?.meter == "3/4")
            }
        }
        print("PASS no history resurrection after unlike, exact re-like binding, clear prevents rebind.")
    }

    @MainActor static func checkFavoriteRetryQueue(_ root: URL) async throws {
        let store = GeneratorStore(root: root)
        store.client = nil
        let library = store.memory.library
        library.simulatedAvailableBytes = 0
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close() }
        let songs = [6101, 6202, 6303, 6404].map(FlashClient.silent)
        deck.start(store, saved: songs)
        var keys = [String]()
        for i in 0..<4 {
            guard let key = deck.currentKeyForCheck else { verify(false); return }
            keys.append(key)
            deck.like()
            deck.like()
            verify(deck.nextFavoriteRetry?.count == min(3, i + 1) && !deck.isFavorite)
            if i < 3 { deck.advance() }
        }
        verify(Set(keys).count == 4 && deck.favoriteIssue?.contains("上限") == true)
        library.simulatedAvailableBytes = 600_000_000
        deck.discardFavoriteSave(keys[0])
        deck.retryFavoriteSave(keys[0])
        verify(deck.nextFavoriteRetry?.key == keys[1] && library.items.isEmpty)
        deck.retryFavoriteSave(keys[1])
        deck.retryFavoriteSave(keys[2])
        verify(deck.nextFavoriteRetry == nil && library.items.count == 2 && store.memory.likedCount == 2)
        verify(library.audio(for: keys[0]) == nil && library.audio(for: keys[3]) == nil)
        verify(deck.currentKeyForCheck == keys[3] && !deck.isFavorite)
        print("PASS bounded retry queue, duplicate requests, explicit discard and stale recovery controls.")
    }

    @MainActor static func checkLastFavoriteVote(_ root: URL) async throws {
        for scenario in ["chosen", "auto", "early"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: scenario)
            let store = GeneratorStore(root: dir)
            let memory = store.memory
            memory.library.simulatedAvailableBytes = 600_000_000
            let a = FlashClient.silent(1600), b = FlashClient.silent(6300)
            let key = ListeningMemory.recordingKey(a)
            memory.rememberCached(key, traits: [.jazz])
            try memory.library.add(key: key, title: "回听", viaFlash: true, data: a)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            let posts = FlashClient.calls
            store.freeBytes = 800_000_000
            defer { deck.close() }
            deck.start(store, live: scenario == "early", saved: [FlashClient.silent(7200), b])
            guard let item = deck.favorites.first else { verify(false); return }
            deck.playFavorites(startingAt: scenario == "auto" ? nil : item)
            guard let player = deck.recordingForCheck else { verify(false); return }
            verify(player.data == a && player.volume == 0)
            deck.like() // remove the only remaining row while listening
            // No UI tick. The action itself must sample this exact player.
            try await until { player.currentTime >= (scenario == "early" ? 0.5 : 1.31) }
            verify(player.isPlaying && deck.favorites.isEmpty)
            deck.advance()
            verify(!deck.playingFavorites && !deck.playbackRequested && !deck.hasOutput && !player.isPlaying)
            let expected = scenario == "chosen"
            verify(memory.recentlyHeardKeys.contains(key) == expected)
            deck.toggle()
            try await until { deck.recordingForCheck?.data == b && deck.playing }
            deck.tick()
            let cold = ListeningMemory(root: dir)
            verify(cold.recentFocusTraits.contains(.jazz) == expected && cold.likedCount == 0)
            verify(cold.recentlyHeardKeys.contains(key) == expected && FlashClient.calls == posts)
        }
        print("PASS last favorite: explicit replay settled once, auto and early exits neutral, new queue on resume.")
    }

    @MainActor static func checkOfflineFavorites(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "regular")
            let a = FlashClient.silent(7100), b = FlashClient.silent(6300)
            let keyA = ListeningMemory.recordingKey(a), keyB = ListeningMemory.recordingKey(b)
            let first = GeneratorStore(root: dir)
            let player = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { player.close(); FlashClient.deliveries = nil }
            player.start(first, live: live)
            try await until { FlashClient.active == 1 }
            player.update(Direction().adjustFlash("硬摇滚，纯音乐，132 BPM，24秒"))
            try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("hard rock") }
            guard let demand = FlashClient.previewDemand, let feed = FlashClient.receive else { verify(false); return }
            verify(await demand())
            await feed(0, Data(count: 240000 * 8), true)
            try await until { player.previewing && player.playing }
            let origin = player.piece
            let posts = FlashClient.calls
            player.like()
            verify(player.favoritePending && player.favorites.isEmpty)
            player.advance()
            verify(!player.previewing && FlashClient.calls == posts)
            FlashClient.deliveries = [7100]
            try await until { player.favorites.count == 1 && FlashClient.calls == posts + 1 }
            verify(player.favorites.first?.id == origin.id && first.memory.library.audio(for: keyA) == a)
            verify(player.currentKeyForCheck != keyA && !player.favoritePending)
            FlashClient.deliveries = [6300]
            try await until { player.currentKeyForCheck == keyB && player.playing }
            verify(!player.isFavorite)
            player.like()
            verify(first.memory.library.audio(for: keyB) == b && player.isFavorite)
            first.memory.clear()
            player.close()
            try await until { FlashClient.active == 0 }
            let localID = "qa-offline-song", onlineID = "qa-link-only"
            let downloaded = FlashClient.silent(3200)
            try first.memory.library.bookmark(id: localID, title: "本机已下载")
            try first.memory.library.bookmark(id: onlineID, title: "仅在线")
            try first.suno.files.save(id: localID, title: "本机已下载", data: downloaded)
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close() }
            let before = FlashClient.calls
            deck.start(store, live: live)
            guard let aSong = deck.favorites.first(where: { deck.favoriteFileURL($0)?.lastPathComponent == "favorite-" + keyA + ".wav" }),
                  let link = deck.favorites.first(where: { $0.sunoID == onlineID }) else { verify(false); return }
            verify(deck.favorites.count == 4 && deck.offlineFavorites.count == 3 && !deck.isOfflineFavorite(link))
            deck.playFavorites()
            try await until { (deck.recordingForCheck?.currentTime ?? 0) > 0.04 }
            verify(deck.playingFavorites && deck.currentKeyForCheck == keyB && deck.recordingForCheck?.data == b)
            deck.replay(link)
            verify(deck.playingFavorites && deck.currentKeyForCheck == keyB && deck.favoriteIssue != nil)
            deck.favoriteIssue = nil
            deck.seek(0.985)
            try await until { deck.currentKeyForCheck == keyA && deck.playing }
            verify(deck.recordingForCheck?.data == a && deck.isCurrent(aSong))
            deck.toggle()
            deck.advance()
            verify(!deck.playing && deck.piece.sunoID == localID && deck.recordingForCheck?.data == downloaded)
            deck.toggle()
            deck.advance()
            verify(deck.currentKeyForCheck == keyB && FlashClient.calls == before && !deck.generating)
            deck.playFavorites(startingAt: aSong)
            verify(deck.playingFavorites && deck.currentKeyForCheck == keyA)
            deck.like()
            verify(!deck.isFavorite && store.memory.library.audio(for: keyA) == nil)
            verify(first.memory.library.audio(for: keyB) == b && deck.recordingForCheck?.data == a)
            deck.advance()
            verify(deck.piece.sunoID == localID && FlashClient.calls == before)
            deck.leaveFavorites()
            verify(!deck.playingFavorites && deck.live == live && deck.playing)
        }
        print("PASS original offline favorites, deferred save after skip, cold playback, queue order, Suno and removal.")
    }

    // Keep the rapid seek positions and start threshold from the crash
    // reproducer. Waiting for a settled player here masks the failure.
    @MainActor static func checkRapidTransitions(_ root: URL) async throws {
        let originalDelay = FlashClient.delay
        defer { FlashClient.delay = originalDelay; FlashClient.deliveries = nil }
        FlashClient.delay = 8
        for skip in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: skip ? "skip" : "seek")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            let lengths = (0..<8).map { 5560 + 37 * $0 }
            let keys = lengths.map { ListeningMemory.recordingKey(FlashClient.silent($0)) }
            FlashClient.deliveries = [lengths[0]]
            defer { deck.close() }
            deck.start(store, live: false)
            try await until { deck.currentKeyForCheck == keys[0] && FlashClient.active == 1 &&
                (deck.recordingForCheck?.currentTime ?? 0) > 0.065 }
            let released = { [weak first = deck.recordingForCheck] in first == nil }
            for i in 1..<lengths.count {
                guard let old = deck.recordingForCheck else { verify(false); return }
                FlashClient.deliveries = [lengths[i]]
                try await until { deck.ready }
                if skip && i <= 6 { deck.advance() } else { deck.seek(0.968) }
                try await until { deck.tick(); return deck.recordingForCheck !== old && deck.playing &&
                    (deck.recordingForCheck?.currentTime ?? 0) > 0.04 }
                verify(deck.currentKeyForCheck == keys[i] && deck.gapCount == 0)
            }
            let current = deck.recordingForCheck
            try await Task.sleep(for: .milliseconds(750))
            verify(released() && deck.recordingForCheck === current && current?.isPlaying == true)
            verify(deck.currentKeyForCheck == keys.last && !deck.waiting && deck.error == nil)
        }
        print("PASS rapid WAV seeks and skips release previous players without advancing the new recording.")
    }

    @MainActor static func checkSessionReplay(_ root: URL) async throws {
        let lengths = [23480, 24000, 17760, 24039]
        let keys = lengths.map { ListeningMemory.recordingKey(FlashClient.silent($0)) }
        let preference = "记住我喜欢硬摇滚，纯音乐，132 BPM，4/4拍，E小调，24秒"
        for scenario in ["rotate", "like", "undo", "skip", "veto", "fresh", "prefix", "short", "cold"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: scenario)
            let store = GeneratorStore(root: dir)
            verify(store.memory.addNote(preference) != nil)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max), historyAudioLimit: 0)
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.setFirstTakeForCheck(1)
            let initial = FlashClient.calls
            FlashClient.deliveries = Array(lengths.prefix(3))
            deck.start(store, live: false)
            try await until { deck.currentKeyForCheck == keys[0] && deck.ready }
            if scenario == "skip" { deck.advance() } else { deck.seek(0.995) }
            try await until { deck.currentKeyForCheck == keys[1] && deck.ready }
            let b = deck.piece
            if ["like", "undo", "veto", "fresh", "prefix", "short"].contains(scenario) { deck.like() }
            deck.seek(0.995)
            try await until { deck.currentKeyForCheck == keys[2] && FlashClient.calls == initial + 4 }
            let original = deck.recordingForCheck
            let picks = deck.automaticPicksForCheck
            try await Task.sleep(for: .milliseconds(85))
            verify(store.recent.prepareRead(keys[0]) != nil && store.recent.prepareRead(keys[1]) != nil)
            verify(!deck.ready && deck.bufferedSeconds == 0 && !deck.repeating)
            if scenario == "undo" { deck.like(b) }
            if scenario == "veto" { store.memory.excludeRecording(key: keys[1], title: b.title) }
            if scenario == "cold" {
                deck.close()
                try await until { FlashClient.active == 0 }
                let reopened = GeneratorStore(root: dir)
                let fresh = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max), historyAudioLimit: 0)
                defer { fresh.close() }
                let opening = FlashClient.silent(24080)
                let key = ListeningMemory.recordingKey(opening)
                FlashClient.deliveries = [24080]
                fresh.start(reopened, live: false)
                try await until { fresh.currentKeyForCheck == key && FlashClient.active == 1 }
                fresh.seek(0.995)
                try await until { fresh.repeating || fresh.waiting }
                verify(fresh.currentKeyForCheck == key && fresh.repeating)
                continue
            }
            deck.seek(0.974)
            if scenario == "fresh" { FlashClient.deliveries = [lengths[3]] }
            if scenario == "prefix" || scenario == "short" {
                guard let demand = FlashClient.previewDemand, let feed = FlashClient.receive else { verify(false); return }
                verify(await demand())
                await feed(0, Data(count: (scenario == "prefix" ? 240000 : 239952) * 8), true)
            }
            try await Task.sleep(for: .milliseconds(100))
            verify(deck.recordingForCheck === original && original?.isPlaying == true)
            try await until { deck.recordingForCheck !== original && deck.playing }
            verify(deck.gapCount == 0 && !deck.waiting && !deck.playingEditBuffer)
            if scenario == "prefix" { verify(deck.previewing && !deck.repeating); continue }
            if scenario == "fresh" { verify(deck.currentKeyForCheck == keys[3] && !deck.repeating); continue }
            let expectB = ["like", "skip", "short"].contains(scenario)
            verify(deck.currentKeyForCheck == keys[expectB ? 1 : 0] && deck.repeating)
            verify(deck.automaticPicksForCheck == picks && FlashClient.calls == initial + 4)
            verify(deck.bufferedSeconds == 0 && !deck.ready && store.recent.items.first?.key == keys[2])
            if scenario == "rotate" {
                for expected in [1, 0, 1] {
                    deck.seek(0.99)
                    try await until { deck.currentKeyForCheck == keys[expected] }
                    verify(deck.repeating && deck.automaticPicksForCheck == picks && deck.gapCount == 0)
                }
            }
        }
        print("PASS current-session Flash replay, storage eviction, priority, fair rotation, feedback, cold and 5 s preview.")
    }

    @MainActor static func checkAutomaticLoop(_ root: URL) async throws {
        // One linear fade across several packet sizes, identical in both
        // channels. The later samples must retain their original gain.
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffers = [1, 6300, 15600, 500].map { frames -> AVAudioPCMBuffer in
            let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            block.frameLength = block.frameCapacity
            let channels = block.floatChannelData!
            for j in 0..<frames { channels[0][j] = 0.75; channels[1][j] = -0.375 }
            return block
        }
        FlashPlayback.fadeOpening(buffers, seconds: 0.45)
        var offset = 0
        for block in buffers {
            let channels = block.floatChannelData!
            for j in 0..<Int(block.frameLength) {
                let expected = min(1, Float(offset + j) / 21600) * 0.75
                verify(abs(channels[0][j] - expected) < 0.00001 && channels[1][j] == -0.5 * channels[0][j])
            }
            offset += Int(block.frameLength)
        }
        print("PASS 450 ms stereo repeat crossfade across packet boundaries.")
        for mode in ["master", "preview", "pause", "manual", "seek", "change", "skip"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: mode)
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil }
            FlashClient.deliveries = []
            store.freeBytes = 800_000_000
            deck.start(store, live: false)
            let first = FlashClient.calls
            let cue = Direction().adjustFlash("硬摇滚，纯音乐，132 BPM，4/4拍，24秒")
            deck.update(cue)
            store.freeBytes = 4_000_000_000
            deck.recheckStorage()
            try await until { FlashClient.calls == first + 1 }
            let a = mode == "preview" ? 15440 : 5263
            let b = 6821
            let aKey = ListeningMemory.recordingKey(FlashClient.silent(a))
            let bKey = ListeningMemory.recordingKey(FlashClient.silent(b))
            FlashClient.deliveries = [a]
            try await until { deck.currentKeyForCheck == aKey && FlashClient.calls == first + 2 }
            let original = deck.piece
            let firstOutput = deck.recordingForCheck
            if mode == "skip" {
                FlashClient.deliveries = [b]
                try await until { deck.ready }
                deck.advance()
                verify(deck.currentKeyForCheck == bKey)
                deck.seek(0.995)
                try await until { deck.repeating || deck.waiting }
                verify(deck.currentKeyForCheck != aKey)
                deck.replay(original)
                verify(!deck.repeating && deck.currentKeyForCheck == aKey)
                continue
            }
            guard let demand = FlashClient.previewDemand, let feed = FlashClient.receive else { verify(false); return }
            if mode == "preview" { verify(await demand() == false) }
            deck.seek(0.995)
            try await until { deck.repeating && (deck.recordingForCheck?.currentTime ?? 0) > 0.15 }
            guard let old = deck.recordingForCheck else { verify(false); return }
            verify(old !== firstOutput && deck.currentKeyForCheck == aKey && deck.fallbackCount == 1)
            if mode == "preview" {
                verify(await demand())
                await feed(0, Data(count: 239952 * 8), true)
                verify(!deck.previewing && deck.recordingForCheck === old)
                await feed(239952, Data(count: 48 * 8), true)
            } else {
                FlashClient.deliveries = [b]
                try await until { deck.ready }
            }
            if mode == "pause" { deck.toggle() }
            if mode == "manual" { deck.replay(original) }
            if mode == "seek" { deck.seek(0.24) }
            if mode == "change" { deck.update(Direction().adjustFlash("爵士，纯音乐，96 BPM")) }
            if ["pause", "manual", "seek", "change"].contains(mode) {
                // Cross the timer even without a UI tick.
                try await Task.sleep(for: .milliseconds(2050))
                verify(deck.currentKeyForCheck == aKey && deck.gapCount == 0)
                if mode != "pause" { continue }
                verify(!deck.playing && !old.isPlaying)
                deck.toggle()
            }
            try await until { deck.previewing || deck.currentKeyForCheck == bKey }
            verify(!deck.repeating && deck.playing && old.isPlaying && old.currentTime < 2.35)
            verify(!deck.waiting && deck.gapCount == 0 && deck.fallbackCount == 1)
            if mode == "preview" {
                verify(deck.previewing && FlashClient.calls == first + 2)
                FlashClient.deliveries = [b]
                try await until { !deck.previewing && deck.currentKeyForCheck == bKey }
            }
            try await Task.sleep(for: .milliseconds(650))
            verify(!old.isPlaying && deck.playing && deck.currentKeyForCheck == bKey)
        }
        print("PASS automatic loop release, original and manual protections, skip, pause, seek, edit, PCM and master.")
    }

    @MainActor static func checkVocalPreview(_ root: URL) async throws {
        let delay = FlashClient.delay
        FlashClient.delay = 6
        defer { FlashClient.delay = delay }
        for scenario in ["explicit", "edit", "tail", "pause", "once", "stale", "short", "complete",
                         "whole", "tooShort", "tooLong", "unrequested", "mode", "section",
                         "edge24", "edge90", "first4480"] {
            try await until { FlashClient.active == 0 }
            print("Vocal prefix", scenario)
            let dir = root.appending(path: scenario)
            let store = GeneratorStore(root: dir)
            store.freeBytes = 800_000_000
            FlashClient.deliveries = []
            FlashClient.previewDemand = nil
            FlashClient.receive = nil
            let deck = Deck(shelf: FlashShelf(root: dir.appending(path: "test-shelf"), minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil; FlashClient.previewDemand = nil }
            let calls = FlashClient.calls
            let opening = scenario != "explicit"
            deck.setFirstTakeForCheck(1)
            deck.start(store, live: false, saved: opening ? [FlashClient.silent(23000)] : [])
            let first = deck.recordingForCheck
            let seconds: Int
            switch scenario {
            case "tooShort": seconds = 23
            case "edge24", "first4480": seconds = 24
            case "edge90": seconds = 90
            case "tooLong": seconds = 91
            default: seconds = 58
            }
            let plain = "普通话女声，爵士，78 BPM，4/4拍，\(seconds)秒"
            var command = plain
            switch scenario {
            case "explicit", "tooShort", "tooLong": command += "，边生成边听"
            case "whole": command += "，整首生成后播放"
            case "section": command += "，只在副歌换个男的唱"
            case "once": command = "只改下一首，" + plain + "，之后照旧"
            default: break
            }
            if scenario == "unrequested" {
                verify(store.memory.addNote("记住我喜欢英文女声，爵士，58秒") != nil)
            } else {
                guard let rev = deck.editorRevision(command, useGenerator: true, temporary: false,
                                                    sessionOnly: MusicInstruction(command).scope == .session)
                else { verify(false); return }
                deck.update(rev, note: command)
            }
            store.freeBytes = 4_000_000_000
            deck.recheckStorage()
            try await until { FlashClient.calls == calls+1 && FlashClient.active == 1 }
            guard let demand = FlashClient.previewDemand, let feed = FlashClient.receive else { verify(false); return }
            if scenario != "unrequested" {
                verify(!FlashClient.lastLyrics.isEmpty && FlashClient.controls?.language == "zh")
                verify(deck.direction.targetSeconds == seconds && deck.direction.targetBPM == 78)
                verify(!FlashClient.supply.low && !deck.live)
            }
            if scenario == "section" { verify(FlashClient.lastLyrics.contains("[Chorus - Male Vocal")) }
            if opening {
                verify(first === deck.recordingForCheck && deck.playing && !deck.ready)
                verify(await demand() == false)
                if scenario == "tail" || scenario == "unrequested" {
                    deck.seek(0.70)
                } else {
                    deck.advance()
                }
            }
            if ["whole","tooShort","tooLong","unrequested"].contains(scenario) {
                if scenario == "whole" { verify(FlashClient.lastControls.streaming == false) }
                verify(!FlashClient.lastLyrics.isEmpty)
                verify(await demand() == false)
                await feed(0, Data(count: 240000 * 8), true)
                verify(!deck.previewing)
                continue
            }
            if scenario == "explicit" { verify(FlashClient.lastControls.streaming == true) }
            let original = deck.direction, seed = FlashClient.lastSeed
            verify(await demand())
            if scenario == "first4480" {
                // One short Flash window may publish just 4.48 s before
                // completion. Never start that prefix on a terminal page.
                await feed(0, Data(count: 215040 * 8), true)
                verify(deck.waiting && !deck.previewing && !deck.hasOutput)
                await feed(215040, Data(count: 480000 * 8), false)
                verify(deck.waiting && !deck.previewing)
                FlashClient.deliveries = [23720]
                try await until { deck.playing && deck.hasOutput }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(23720)))
                verify(!deck.previewing && !deck.repeating)
                continue
            }
            await feed(0, Data(count: 239952 * 8), true)
            verify(!deck.previewing)
            if scenario == "stale" {
                let edit = "改成纯音乐，硬摇滚，146 BPM"
                deck.update(deck.flashRevision(edit), note: edit)
                try await until { FlashClient.calls == calls+2 }
                verify(await demand() == false)
                await feed(239952, Data(count: 48 * 8), true)
                await feed(0, Data(count: 240000 * 8), true)
                verify(!deck.previewing && deck.direction.targetBPM == 146)
                continue
            }
            if scenario == "short" || scenario == "complete" {
                if scenario == "short" { await feed(239953, Data(count: 48 * 8), true) }
                else { await feed(239952, Data(count: 48 * 8), false) }
                verify(deck.waiting && !deck.previewing)
                FlashClient.deliveries = [6127]
                try await until { deck.playing && !deck.previewing && deck.hasOutput }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(6127)))
                continue
            }
            if scenario == "pause" { deck.toggle(); verify(await demand() == false) }
            if scenario == "mode" { deck.setLive(true); deck.setLive(false) }
            await feed(239952, Data(count: 48 * 8), true)
            if scenario == "pause" { verify(!deck.playing && !deck.previewing); deck.toggle() }
            if scenario == "tail" {
                verify(deck.recordingForCheck === first && first?.isPlaying == true && !deck.previewing)
                deck.seek(0.985)
            }
            try await until { deck.tick(); return deck.previewing && deck.playing && deck.progress > 0 }
            verify(deck.piece.direction == original && FlashClient.calls == calls+1 && FlashClient.lastSeed == seed)
            if scenario == "once" { verify(deck.direction == Direction() && deck.piece.direction.sessionOnly) }
            let heard = deck.piece
            FlashClient.deliveries = [12627]
            try await until { deck.tick(); return deck.playing && !deck.previewing && deck.currentKeyForCheck != nil }
            verify(deck.piece.id == heard.id && !deck.repeating)
            verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(12627)))
            verify(deck.history.filter { $0.id == heard.id }.count == 1)
        }
        try await until { FlashClient.active == 0 }
        print("PASS vocal preview, explicit start, active edits, complete-only, stale, pause, mode and section controls.")
    }

    @MainActor static func checkRegularPreview(_ root: URL) async throws {
        let delay = FlashClient.delay
        FlashClient.delay = 5
        defer { FlashClient.delay = delay }
        for test in ["tail", "open", "pause", "once", "stale", "drain", "short", "whole", "vocal", "long", "invalid"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: test)
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            let n = FlashClient.calls
            FlashClient.deliveries = []
            FlashClient.previewDemand = nil
            FlashClient.receive = nil
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil; FlashClient.previewDemand = nil }
            // Connect the client before editing but hold the first POST.
            store.freeBytes = 800_000_000
            let opening = ["tail","once"].contains(test)
            deck.start(store, live: false, saved: opening ? [FlashClient.silent(23000)] : [])
            let cue = "摇滚，纯音乐，134 BPM，4/4拍，E小调，48秒"
            let text: String
            switch test {
            case "once": text = "只改下一首，" + cue + "，之后照旧"
            case "vocal": text = "爵士，英文女声，48秒"
            case "whole": text = cue + "，整首生成后播放"
            case "long": text = "摇滚，纯音乐，91秒"
            default: text = cue
            }
            deck.update(deck.flashRevision(text), note: text)
            store.freeBytes = 4_000_000_000
            deck.recheckStorage()
            try await until { FlashClient.calls == n + 1 && FlashClient.active == 1 }
            guard let demand = FlashClient.previewDemand, let feed = FlashClient.receive else { verify(false); return }
            verify(!FlashClient.supply.low && !deck.live)
            let seed = FlashClient.lastSeed
            if ["vocal","whole","long"].contains(test) {
                if test == "whole" { verify(FlashClient.lastControls.streaming == false) }
                if test == "vocal" { verify(!FlashClient.lastLyrics.isEmpty) }
                verify(await demand() == false)
                await feed(0, Data(count: 240000 * 8), true)
                verify(!deck.previewing && deck.waiting)
                continue
            }
            if opening {
                verify(await demand() == false)
                if test == "tail" { deck.seek(0.70) } else { deck.advance() }
            }
            verify(await demand())
            let old = deck.recordingForCheck
            let gaps = deck.gapCount, waits = deck.timing.waitCount
            await feed(0, Data(count: 239952 * 8), true)
            verify(!deck.previewing)
            if test == "stale" {
                let new = Direction().adjustFlash("民谣，纯音乐，87 BPM")
                deck.update(new)
                try await until { FlashClient.calls == n + 2 }
                verify(await demand() == false)
                await feed(239952, Data(count: 48 * 8), true)
                await feed(0, Data(count: 240000 * 8), true)
                verify(!deck.previewing && deck.waiting && deck.direction == new)
                continue
            }
            if test == "invalid" || test == "short" {
                // A missing frame or a final page cannot qualify a short prefix.
                await feed(test == "invalid" ? 239953 : 239952, Data(count: 48 * 8), test == "invalid")
                verify(!deck.previewing && deck.waiting)
                FlashClient.deliveries = [4300]
                try await until { deck.playing && deck.recordingForCheck != nil }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(4300)))
                continue
            }
            if test == "pause" { deck.toggle(); verify(await demand() == false) }
            await feed(239952, Data(count: 48 * 8), true)
            if test == "pause" { verify(!deck.playing && !deck.previewing); deck.toggle() }
            if test == "tail" {
                verify(deck.recordingForCheck === old && old?.isPlaying == true && !deck.previewing)
                deck.seek(0.98)
            }
            try await until { deck.tick(); return deck.previewing && deck.playing && deck.progress > 0 }
            verify(deck.timing.waitCount == waits && deck.gapCount == gaps)
            verify(FlashClient.calls == n + 1 && FlashClient.lastSeed == seed && FlashClient.lastUseScore)
            if test == "once" { verify(!deck.onlyNextTrack && deck.piece.direction.sessionOnly && deck.direction == Direction()) }
            let heard = deck.piece
            if test == "drain" {
                try await until { deck.tick(); return deck.waiting && !deck.playing }
                verify(deck.gapCount == gaps + 1 && deck.timing.waitCount == waits + 1)
                await feed(240000, Data(count: 239952 * 8), true)
                verify(deck.waiting && !deck.playing)
                await feed(479952, Data(count: 48 * 8), true)
                try await until { deck.playing && !deck.waiting }
            }
            FlashClient.deliveries = [12033]
            try await until { deck.playing && !deck.previewing && deck.recordingForCheck?.isPlaying == true }
            verify(deck.piece == heard && deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(12033)))
            verify(deck.history.filter { $0.id == heard.id }.count == 1 && !deck.repeating)
        }
        print("PASS ordinary instrumental previews follow verified demand, five seconds, scope, natural end and full WAV priority.")
    }

    @MainActor static func checkPreviewSwitch(_ root: URL) async throws {
        for initialLive in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: initialLive ? "reserve" : "ordinary")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            let before = FlashClient.calls
            FlashClient.deliveries = initialLive ? [60000] : []
            defer {
                deck.close()
                FlashClient.deliveries = nil
                FlashClient.previewDemand = nil
                FlashClient.receive = nil
            }
            deck.start(store, live: initialLive, saved: [FlashClient.silent(90000)])
            let submitted = before + (initialLive ? 2 : 1)
            try await until { FlashClient.calls == submitted && FlashClient.active == 1 }
            verify(!FlashClient.supply.low && deck.bufferedSeconds == (initialLive ? 60 : 0))
            guard let demand = FlashClient.previewDemand, let feed = FlashClient.receive else {
                verify(false)
                return
            }
            verify(await demand() == false)
            if initialLive { deck.advance() } else { deck.setLive(true) }
            verify(deck.bufferedSeconds == 0 && deck.hasOutput && deck.playing)
            verify(await demand())
            deck.toggle()
            verify(await demand() == false)
            deck.toggle()
            deck.advance()
            verify(await demand())
            verify(deck.buffering && !deck.hasOutput && FlashClient.calls == submitted)
            await feed(0, Data(count: 4999 * 48 * 8), true)
            verify(deck.resumeBuffer == 4 && !deck.playing && !deck.hasOutput)
            if initialLive {
                deck.update(Direction().adjustFlash("钢琴主奏，纯音乐"))
                try await until { FlashClient.calls == submitted + 1 && FlashClient.active == 1 }
                verify(await demand() == false)
                await feed(4999 * 48, Data(count: 48 * 8), true)
                await feed(0, Data(count: 5000 * 48 * 8), true)
                verify(deck.buffering && !deck.hasOutput && deck.resumeBuffer == 0)
                verify(await FlashClient.previewDemand?() == true)
            } else {
                deck.toggle()
                await feed(4999 * 48, Data(count: 48 * 8), true)
                verify(!deck.hasOutput && deck.resumeBuffer == 5 && !deck.playbackRequested)
                deck.toggle()
                try await until { deck.tick(); return deck.previewing && deck.progress > 0 }
                verify(deck.playing && FlashClient.calls == submitted && !FlashClient.supply.low)
            }
            deck.close()
            verify(await demand() == false)
        }
        try await until { FlashClient.active == 0 }
        print("PASS dynamic preview on existing standard jobs, LIVE switch, depleted 60 s reserve, pause and stale callbacks")
    }

    @MainActor static func checkRegularReserve(_ root: URL) async throws {
        var timing = LiveTiming()
        timing.generated(seconds: 51.44, elapsed: 108.45)
        verify(timing.regularTarget(requestedSeconds: nil) == nil)
        timing.generated(seconds: 52.56, elapsed: 122.33)
        verify(timing.secondsPerMinute == 27)
        verify(abs((timing.regularTarget(requestedSeconds: 57) ?? 0) - 131.484) < 0.01)
        verify(timing.regularTarget(requestedSeconds: 91) == nil)
        verify(timing.regularTarget(requestedSeconds: 24) == 60)
        for _ in 0..<5 { timing.generated(seconds: 30, elapsed: 30) }
        verify(timing.regularTarget(requestedSeconds: 57) == nil)
        timing.generated(seconds: 30, elapsed: 30.1)
        verify(timing.secondsPerMinute == 60 && timing.regularTarget(requestedSeconds: 57) != nil)
        try await until { FlashClient.active == 0 }
        var clock = 0.0
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max), uptime: { clock })
        let calls = FlashClient.calls
        defer { deck.close(); FlashClient.deliveries = nil }
        FlashClient.deliveries = []
        deck.start(store, live: false)
        try await until { FlashClient.active == 1 }
        clock += 108.45
        FlashClient.deliveries = [51440]
        try await until { deck.playing && deck.hasOutput && FlashClient.calls == calls + 2 }
        let first = deck.piece
        clock += 122.33
        FlashClient.deliveries = [52560]
        try await until { deck.buffered == 1 && FlashClient.calls == calls + 3 }
        verify(!deck.live && !FlashClient.supply.low && deck.timing.secondsPerMinute == 27)
        deck.toggle()
        clock += 55
        FlashClient.deliveries = [24012]
        try await until { deck.buffered == 2 && !deck.generating }
        verify(!deck.playing && deck.piece == first && FlashClient.calls == calls + 3)
        deck.toggle()
        try await until { FlashClient.active == 1 }
        clock += 71
        FlashClient.deliveries = [31013]
        try await until { deck.buffered == 3 && !deck.generating }
        verify(deck.bufferedSeconds == 107 && FlashClient.calls == calls + 4)
        let edit = "多加点钢琴，57秒，80 BPM"
        deck.update(deck.flashRevision(edit), note: edit)
        try await until { FlashClient.active == 1 && FlashClient.calls == calls + 5 }
        verify(deck.piece == first && deck.pendingChange && deck.bufferedSeconds == 0)
        // The 52 s take is too long now. The shortest sufficient take
        // covers the remaining estimate without delaying the new music.
        clock += 110
        deck.seek(0.995)
        try await until { deck.tick(); return deck.playingEditBuffer }
        verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(24012)))
        verify(deck.bufferedSeconds == 0 && !deck.ready && !deck.repeating && deck.gapCount == 0)
        clock += 8
        FlashClient.deliveries = [56005]
        try await until { deck.ready }
        verify(deck.playingEditBuffer && deck.pendingChange)
        deck.seek(0.99)
        try await until { deck.tick(); return !deck.playingEditBuffer && !deck.pendingChange }
        verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(56005)))
        verify(deck.gapCount == 0 && deck.playing && !deck.live)
        print("PASS slow ordinary reserve, pause, cap, elapsed render time and timely edit handoff.")
    }

    @MainActor static func checkLowSupply(_ root: URL) async throws {
        var observed = LiveTiming()
        verify(observed.supplyHorizon(requestedSeconds: nil) == nil)
        observed.generated(seconds: 48, elapsed: 68)
        verify(observed.supplyHorizon(requestedSeconds: nil) == nil)
        observed.generated(seconds: 48, elapsed: 68)
        verify(abs((observed.supplyHorizon(requestedSeconds: nil) ?? 0) - 84.333333) < 0.001)
        verify(observed.supplyHorizon(requestedSeconds: 24) == 60)
        verify(observed.supplyHorizon(requestedSeconds: 600) == 132.5)
        for _ in 0..<5 { observed.generated(seconds: 48, elapsed: 30) }
        verify(observed.supplyHorizon(requestedSeconds: nil) == 60)
        for _ in 0..<5 { observed.generated(seconds: 48, elapsed: 190) }
        verify(observed.supplyHorizon(requestedSeconds: nil) == 150)
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = []
        defer { deck.close(); FlashClient.deliveries = nil }
        var count = FlashClient.calls
        deck.start(store, live: true, saved: [FlashClient.silent(90000)])
        try await until { FlashClient.calls > count }
        verify(FlashClient.supply.low && FlashClient.supply.automatic)
        count = FlashClient.calls
        FlashClient.deliveries = [60000]
        try await until { FlashClient.calls > count }
        verify(deck.bufferedSeconds == 60 && !FlashClient.supply.low)
        count = FlashClient.calls
        deck.update(Direction().adjustFlash("吉他主奏，钢琴伴奏，纯音乐，56秒"))
        try await until { FlashClient.calls > count }
        verify(FlashClient.supply.low && !FlashClient.supply.automatic)
        count = FlashClient.calls
        deck.update(Direction().adjustFlash("不要57秒"))
        try await until { FlashClient.calls > count }
        verify(FlashClient.supply.low && !FlashClient.supply.automatic)
        count = FlashClient.calls
        deck.setLive(false)
        deck.update(Direction().adjustFlash("舒缓一点"))
        try await until { FlashClient.calls > count }
        verify(!FlashClient.supply.low)
        print("PASS LIVE shortage, healthy reserve, fixed or excluded duration and ordinary play")
    }

    @MainActor static func checkBridgeSupply(_ root: URL) async throws {
        for live in [false, true] {
            for scenario in ["warm", "crowded", "delayed", "pressed", "ready", "private", "wrong", "slow",
                             "warming", "starting", "disconnected", "skip", "revised", "warmPause", "two"] {
                try await until { FlashClient.active == 0 }
                // Keep the simulated shelf through all assertions for this
                // scenario, then close the player before reclaiming its WAVs.
                let folder = root.appending(path: "refill-\(live)-\(scenario)")
                precondition(!FileManager.default.fileExists(atPath: folder.path))
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = GeneratorStore(root: folder)
                let shelf = FlashShelf(root: folder, minimumFreeBytes: 0)
                let deck = Deck(shelf: shelf)
                let startup = scenario == "delayed" || scenario == "pressed"
                let beforeService = ["warming", "starting", "disconnected", "skip", "revised", "warmPause"].contains(scenario)
                let warming = beforeService || ["warm", "ready", "private", "wrong"].contains(scenario)
                if warming {
                    store.client = nil
                    store.starting = scenario == "starting"
                    store.warming = scenario != "disconnected" && !store.starting
                }
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; deck.beforeReserveMergeForCheck = nil }
                var dates = 0
                func add(_ title: String, _ bpm: Int, _ duration: Int) async throws -> String {
                    let d = Direction().adjustFlash(title + "，纯音乐，\(bpm) BPM")
                    let piece = Piece(id: 0, direction: d, viaFlash: true)
                    let song = piece.flashPrompt()
                    let clip = FlashClient.silent(duration)
                    let key = ListeningMemory.recordingKey(clip)
                    let traits = MusicTrait.fromPiece(piece, submitted: song)
                    store.memory.rememberCached(key, traits: traits, direction: d, recording: .init(d, prompt: song))
                    await shelf.save(clip)
                    dates += 1
                    let url = folder.appending(path: "Live/flash-\(key).wav")
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1600000000 + dates))], ofItemAtPath: url.path)
                    return key
                }
                let wanted = try await add("硬摇滚", 140, 10347)
                let second = scenario == "two" ? try await add("硬摇滚", 144, 10449) : nil
                if startup {
                    // The initial four files exclude the target. In the large
                    // case the rest exceed the in-memory duration budget.
                    for j in 0..<4 {
                        _ = try await add("软摇滚", 104, (scenario == "pressed" ? 324000 : 11200) + j * 11)
                    }
                } else {
                    if scenario == "crowded" || scenario == "slow" {
                        _ = try await add("硬摇滚", 60, 10653)
                        _ = try await add("硬摇滚", 70, 10823)
                    }
                    verify(store.memory.addNote("记住我喜欢软摇滚") != nil)
                }
                let opening = try await add("软摇滚", 104, 11031)
                var merged = false
                var sent = false
                var before = 0
                func request() {
                    before = FlashClient.calls
                    let line = scenario == "wrong" ? "今晚重金属，纯音乐" :
                        scenario == "slow" ? "今晚硬摇滚，纯音乐，70 BPM" : "今晚硬摇滚，纯音乐"
                    deck.update(deck.flashRevision(line), note: line)
                    sent = true
                }
                if startup {
                    deck.beforeReserveMergeForCheck = {
                        if scenario == "delayed" { request() }
                        merged = true
                    }
                }
                await deck.open(store, live: live)
                try await until { deck.playing && (!startup || merged) }
                verify(deck.currentKeyForCheck == opening)
                if !sent { request() }
                if warming {
                    verify(FlashClient.calls == before && deck.pendingChange)
                    if scenario == "private" { store.memory.setEnabled(false) }
                    if beforeService {
                        if scenario == "revised" { deck.update(deck.flashRevision("今晚重金属，纯音乐"), note: "今晚重金属，纯音乐") }
                        if scenario == "warmPause" { deck.toggle() }
                        try await Task.sleep(for: .milliseconds(230))
                        if scenario == "warmPause" {
                            verify(!deck.playing && deck.currentKeyForCheck == opening && !deck.playbackRequested)
                            deck.toggle()
                        }
                        if scenario == "skip" { deck.advance() } else { deck.seek(0.999) }
                        try await until { deck.waiting || deck.currentKeyForCheck != opening }
                        let shouldBridge = ["warming", "starting", "warmPause"].contains(scenario)
                        let covered = deck.currentKeyForCheck == wanted && deck.playingEditBuffer && deck.playing
                        let ok = (shouldBridge ? covered : deck.waiting && !deck.playingEditBuffer)
                            && FlashClient.calls == before && !deck.ready && deck.bufferedSeconds == 0
                        print("CASE", live, scenario, ok, "bridge", deck.playingEditBuffer, "waiting", deck.waiting)
                        fflush(stdout)
                        verify(ok)
                    }
                    store.starting = false
                    store.warming = false
                    store.client = FlashClient()
                }
                try await until { FlashClient.calls > before && FlashClient.active == 1 }
                let calls = FlashClient.calls
                let fresh = FlashClient.silent(13621)
                let newKey = ListeningMemory.recordingKey(fresh)
                if beforeService {
                    if scenario == "revised" { verify(FlashClient.lastCaption.contains("Heavy metal.")) }
                    FlashClient.deliveries = [13621]
                    try await until { deck.ready || deck.currentKeyForCheck == newKey }
                    if deck.playingEditBuffer { deck.seek(0.999) }
                    try await until { deck.currentKeyForCheck == newKey && !deck.pendingChange }
                    verify(deck.playing && !deck.playingEditBuffer)
                    continue
                }
                if scenario == "ready" {
                    FlashClient.deliveries = [13621]
                    try await until { deck.ready }
                }
                try await Task.sleep(for: .milliseconds(200))
                verify(deck.currentKeyForCheck == opening && deck.playing && deck.pendingChange)
                if scenario != "ready" { verify(!deck.ready && deck.bufferedSeconds == 0) }
                deck.seek(0.999)
                try await until { deck.waiting || deck.currentKeyForCheck != opening }
                if let second {
                    verify(deck.currentKeyForCheck == second && deck.playingEditBuffer && deck.bufferedSeconds == 0)
                    deck.seek(0.999)
                    try await until { deck.waiting || deck.currentKeyForCheck != second }
                }
                let actual = deck.currentKeyForCheck
                let ok: Bool
                if scenario == "ready" { ok = actual == newKey && !deck.pendingChange && !deck.playingEditBuffer }
                else if scenario == "private" || scenario == "wrong" { ok = deck.waiting && !deck.playingEditBuffer }
                else {
                    let match = scenario == "slow" ? ListeningMemory.recordingKey(FlashClient.silent(10823)) : wanted
                    ok = actual == match && deck.playingEditBuffer && deck.pendingChange && deck.gapCount == 0 &&
                        deck.playing && !deck.ready && !deck.repeating && deck.bufferedSeconds == 0 && FlashClient.calls == calls
                }
                print("CASE", live, scenario, ok, "bridge", deck.playingEditBuffer, "waiting", deck.waiting)
                fflush(stdout)
                verify(ok)
                if deck.playingEditBuffer {
                    FlashClient.deliveries = [13621]
                    try await until { deck.ready }
                    deck.seek(0.999)
                    try await until { deck.currentKeyForCheck == newKey && !deck.pendingChange }
                    verify(!deck.playingEditBuffer && !store.memory.recentlyHeardKeys.contains(wanted))
                }
            }
        }
        print("PASS cold-scan timing, bounded shelf selection, warm-up, pause, veto and fresh priority")
    }

    @MainActor static func checkRevisedBridge(_ root: URL) async throws {
        for live in [false, true] {
            for scenario in ["pending", "prepared", "correction", "restore", "superseded"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "revised-\(live)-\(scenario)")
                let store = GeneratorStore(root: dir)
                let clips = [11117,12127].map(FlashClient.silent)
                let keys = clips.map(ListeningMemory.recordingKey)
                for (i,line) in ["软摇滚，纯音乐，108 BPM","硬摇滚，纯音乐，140 BPM"].enumerated() {
                    let value = Direction().adjustFlash(line)
                    let song = Piece(id: 0, direction: value, viaFlash: true)
                    let plan = song.flashPrompt()
                    store.memory.rememberCached(keys[i], traits: MusicTrait.fromPiece(song, submitted: plan),
                                                direction: value, recording: .init(value, prompt: plan))
                }
                let correcting = scenario == "correction" || scenario == "restore"
                if correcting {
                    for i in 0..<3 { store.memory.setLiked(true, key: "flute-\(i)", traits: [.flute]) }
                }
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.start(store, live: live, saved: scenario == "superseded" ? [clips[0]] : clips)
                try await until { deck.playing && FlashClient.active == 1 }
                let current = deck.recordingForCheck
                if !correcting {
                    let n = FlashClient.calls
                    deck.update(deck.flashRevision("男声"), note: "男声")
                    try await until { FlashClient.active == 1 && FlashClient.calls > n }
                    verify(deck.direction.simpleVoiceChoice == .maleVoice)
                    if scenario != "pending" {
                        FlashClient.deliveries = [10453]
                        try await until { deck.ready }
                    }
                }
                let n = FlashClient.calls
                let text = "硬摇滚，纯音乐，140 BPM"
                deck.update(deck.flashRevision(text), note: text)
                try await until { FlashClient.active == 1 && FlashClient.calls > n &&
                    FlashClient.lastCaption.contains("hard rock.") }
                let sent = FlashClient.calls
                if correcting {
                    store.memory.setCorrected(true, trait: .flute)
                    if scenario == "restore" { store.memory.setCorrected(false, trait: .flute) }
                }
                verify(!deck.ready && deck.playing && deck.recordingForCheck === current)
                let previous = deck.piece
                deck.seek(0.999)
                try await until { deck.tick(); return deck.waiting || deck.piece != previous }
                if scenario == "superseded" {
                    verify(deck.waiting && !deck.playingEditBuffer)
                } else {
                    verify(deck.playing && deck.playingEditBuffer && deck.currentKeyForCheck == keys[1])
                    verify(deck.pendingChange && !deck.ready && !deck.repeating && deck.gapCount == 0)
                }
                verify(FlashClient.calls == sent && !store.memory.recentlyHeardKeys.contains(keys[1]))
            }
        }
        print("PASS eligible stock after strict voice edit or unrelated correction, without reusing superseded requests.")
    }

    // Auto-generated arrangements can carry full guitar/bass metadata.
    // Broad instrument cues need the players and a verified band recipe.
    @MainActor static func checkAutomaticBandPlan(_ root: URL) async throws {
        let baseline = Date(timeIntervalSince1970: 1_790_000_000)
        for live in [false, true] {
            for kind in ["inferred","declared","single","duration","melody","intensity","stock"] {
                try await until { FlashClient.active == 0 }
                let folder=root.appending(path:"automatic-\(live)-\(kind)")
                let recipe = Direction().adjustFlash(kind=="intensity" ? "记住重金属，力度收一点，纯音乐" : "重金属，纯音乐")
                for n in 0..<(kind=="single" ? 1:3) {
                    let day = baseline.addingTimeInterval(-Double(3-n)*86400)
                    let m = ListeningMemory(root:folder,now:{day})
                    let item = Piece(id:n,direction:recipe,viaFlash:true)
                    let plan = item.flashPrompt()
                    let tags = MusicTrait.fromPiece(item,submitted:plan)
                    let key = "earlier-\(n)"
                    m.rememberCached(key, traits:tags, direction:recipe, recording:.init(recipe,prompt:plan))
                    if n==1 { m.record(.replay,key:key,traits:tags) }
                    else { m.setLiked(true,key:key,traits:tags) }
                }
                let store=GeneratorStore(root:folder,now:{baseline})
                if kind=="declared" {verify(store.memory.addNote("记住加入贝斯") != nil)}
                if kind=="duration" {verify(store.memory.addNote("记住24秒") != nil)}
                let deck=Deck(shelf:FlashShelf(root:folder,minimumFreeBytes:.max))
                FlashClient.deliveries = []
                defer {deck.close();FlashClient.deliveries=nil}
                let initial = kind=="stock" ? [72117,81031].map(FlashClient.silent) : []
                for bytes in initial {
                    store.memory.rememberCached(ListeningMemory.recordingKey(bytes),
                        traits:[.metal,.instrumental,.guitar,.bass,.brisk],direction:recipe)
                }
                deck.start(store,live:live,saved:initial)
                if kind=="stock" {
                    // Disk reserves can be ready while the regular queue
                    // requests a fresh take. Both must keep the score.
                    verify(deck.ready && deck.playing && deck.bufferedSeconds >= 60)
                    if !live && !deck.generating {continue}
                }
                try await until {FlashClient.active==1}
                if kind=="melody" {
                    let n = FlashClient.calls
                    let words="重金属，纯音乐，加入贝斯，要有旋律"
                    deck.update(deck.flashRevision(words),note:words)
                    try await until {FlashClient.calls > n && FlashClient.active == 1}
                    verify(FlashClient.lastPlan?.contains("hummable main melody") == true)
                }
                verify(FlashClient.lastCaption.contains("metal") && FlashClient.lastLyrics.isEmpty)
                verify(FlashClient.lastPlan != nil && FlashClient.lastControls==ACEControls())
                print("BAND",kind,"live",live,"low",FlashClient.supply.low,"score",FlashClient.lastUseScore,"ready",deck.bufferedSeconds)
                let direct = live && kind=="inferred"
                verify(FlashClient.lastUseScore == !direct)
                if kind=="stock" {verify(deck.playing && !FlashClient.supply.low)}
                if kind=="duration" {verify(!FlashClient.supply.automatic)}
                if direct {
                    let n = FlashClient.calls
                    deck.setLive(false)
                    verify(FlashClient.calls == n && !FlashClient.lastUseScore)
                    FlashClient.deliveries = [11291]
                    try await until {deck.playing && deck.hasOutput}
                    verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(11291)))
                    verify(store.memory.notes.isEmpty && store.memory.likedCount == 2)
                }
            }
        }
        print("PASS automatic LIVE band plans preserve explicit players, melody, duration, intensity, warm stock and job identity.")
    }

    @MainActor static func checkBandPlayers(_ root: URL) async throws {
        let store = GeneratorStore(root: root)
        let words = "重金属，纯音乐，力度更强，140 BPM，4/4 拍，E 小调，24 秒"
        let d = Direction().adjustFlash("记住" + words)
        let privateTake = Direction().adjustFlash(words)
        verify(!d.sessionOnly && privateTake.sessionOnly)
        let item = Piece(id: 0, direction: d, viaFlash: true)
        let prompt = item.flashPrompt()
        let tags = MusicTrait.fromPiece(item, submitted: prompt)
        verify(tags.isSuperset(of: [.guitar,.bass,.drums,.metal,.instrumental]))
        for (key,values) in [("full",tags),("strings",tags.subtracting([.bass])),("bass",tags.subtracting([.guitar]))] {
            store.memory.rememberCached(key, traits: values, direction: d, recording: .init(d,prompt:prompt))
        }
        store.memory.rememberCached("untagged",traits:tags)
        store.memory.rememberCached("private",traits:tags,direction:privateTake,recording:.init(privateTake,prompt:prompt))
        verify(store.memory.cachedControls(for:"private") == nil)
        var request = d
        request.request = "纯音乐，加入吉他，加入贝斯，重金属风格"
        verify(Piece.verifiableBandEdit(request))
        verify(store.memory.bandRecordingKeys(for: request) == ["full"])
        request.request = "纯音乐，加入贝斯，重金属风格"
        verify(store.memory.bandRecordingKeys(for: request) == ["full","bass"])
        for cue in ["吉他主奏", "贝斯独奏", "不要失真", "副歌加入吉他", "主题是夜路"] {
            request.request = "重金属，纯音乐，" + cue
            verify(!Piece.verifiableBandEdit(request) && store.memory.bandRecordingKeys(for:request).isEmpty)
        }
        print("PASS verified band players, missing submissions, timbres, named roles and sections.")
    }


    @MainActor static func checkLateBridge(_ root: URL) async throws {
        for live in [false,true] {
            for mode in ["ontime","late","behindShort","exact","short","pause","new","skip","veto","forget","replace","single","preview"] {
                if !live && ["preview","behindShort"].contains(mode) {continue}
                try await until {FlashClient.active == 0}
                FlashClient.deliveries=[]
                let dir = root.appending(path:"late-\(live)-\(mode)")
                let audio=FlashClient.silent(13953)
                let duration = mode=="short" ? 4999 : mode=="exact" ? 5000 : 12782
                let bridge=FlashClient.silent(duration)
                let start=ListeningMemory.recordingKey(audio), key=ListeningMemory.recordingKey(bridge)
                let store=GeneratorStore(root:dir)
                let memory=store.memory
                let shelf=FlashShelf(root:dir,minimumFreeBytes:0)
                let deck=Deck(shelf:shelf)
                let gate=BridgeReadGate()
                defer {gate.unlock();deck.close();FlashClient.deliveries=nil}
                let original=Direction().adjustFlash("软摇滚，纯音乐，116 BPM")
                memory.rememberCached(start,traits:[.rock,.instrumental],direction:original)
                await shelf.save(audio)
                await deck.open(store,live:live)
                try await until {deck.playing && deck.currentKeyForCheck==start && FlashClient.active==1}
                let target=Direction().adjustFlash("重金属，纯音乐，140 BPM")
                let sample=Piece(id:0,direction:target,viaFlash:true)
                let p=sample.flashPrompt()
                memory.rememberCached(key,traits:MusicTrait.fromPiece(sample,submitted:p),direction:target,
                                       recording:.init(target,prompt:p))
                await shelf.save(bridge)
                if mode == "behindShort" {
                    for ms in [4998,4999] {
                        let tiny = FlashClient.silent(ms)
                        memory.rememberCached(ListeningMemory.recordingKey(tiny), traits: MusicTrait.fromPiece(sample,submitted:p),
                                              direction:target,recording:.init(target,prompt:p))
                        await shelf.save(tiny)
                    }
                    let recent = await shelf.recordings(limit:2)
                    verify(recent.count==2 && recent.allSatisfy { $0.seconds<5 })
                }
                // Hold only the isolated disk actor. Never stall the main actor.
                Task.detached {await shelf.holdForBridgeTest(gate)}
                try await until { gate.hasStarted }
                let words=mode=="single" ? "只改下一首，重金属，纯音乐，140 BPM，之后照旧" : "今晚重金属，纯音乐，140 BPM"
                let n=FlashClient.calls
                deck.update(deck.flashRevision(words),note:words)
                try await until { FlashClient.calls>n && FlashClient.active==1 }
                verify(deck.playing && deck.currentKeyForCheck==start && deck.bufferedSeconds==0)
                var starts=[Double]()
                deck.onLiveResumeForCheck = {secs,_ in starts.append(secs)}
                if mode=="ontime" {gate.unlock();try await Task.sleep(for:.milliseconds(150))}
                if mode=="skip" {deck.advance()}else {deck.seek(0.999)}
                try await until {deck.tick();return deck.waiting || deck.currentKeyForCheck != start}
                let waited=deck.waiting
                if mode=="pause" {deck.toggle()}
                if mode=="veto" {memory.excludeRecording(key:key,title:"移除备曲")}
                if mode=="forget" {memory.setEnabled(false)}
                if mode=="replace" {
                    let new="改成硬摇滚，纯音乐"
                    deck.update(deck.flashRevision(new),note:new)
                }
                if mode=="new" {
                    FlashClient.deliveries=[12041]
                    try await until {deck.currentKeyForCheck==ListeningMemory.recordingKey(FlashClient.silent(12041))}
                }
                if mode=="preview",let feed=FlashClient.receive {
                    await feed(0,Data(count:5*48000*8),true)
                    try await until {deck.previewing}
                }
                gate.unlock()
                try await Task.sleep(for:.milliseconds(230))
                if mode=="pause" {
                    verify(deck.waiting && !deck.playbackRequested && !deck.playing)
                    deck.toggle()
                }
                try await Task.sleep(for:.milliseconds(50))
                deck.tick()
                let old = deck.currentKeyForCheck==key && deck.playing && !deck.waiting
                let expected = ["late","behindShort","ontime","exact","pause"].contains(mode) || (!live && mode=="short")
                print("LATE",live,mode,"waited",waited,"got",old,"expected",expected,"remainingWait",deck.waiting,"gaps",deck.gapCount,"posts",FlashClient.calls-n,"resumed",starts)
                fflush(stdout)
                verify(waited == (mode != "ontime") && old==expected)
                verify(starts.allSatisfy{$0>=5})
                if mode=="preview" {verify(deck.previewing && !deck.waiting)}
                if old {
                    verify(deck.playingEditBuffer && deck.pendingChange && !deck.ready && deck.bufferedSeconds==0)
                    verify(!memory.recentlyHeardKeys.contains(key) && FlashClient.calls==n+1)
                    verify(!live || !waited || starts.count==1)
                    FlashClient.deliveries=[12041]
                    try await until {deck.ready}
                    deck.seek(0.999)
                    let final=ListeningMemory.recordingKey(FlashClient.silent(12041))
                    try await until {deck.tick();return deck.playing && deck.currentKeyForCheck==final}
                    verify(!deck.pendingChange && !deck.playingEditBuffer)
                }
            }
        }
    }

    @MainActor static func checkBandHistory(_ root: URL) async throws {
        for live in [false,true] {
            for disk in [false,true] {
                for mode in ["plain","liked","replayed","private","undo","strict","skip","banned","mismatch"] {
                    try await until { FlashClient.active == 0 }
                    let dir = root.appending(path: "band-history-\(live)-\(disk)-\(mode)")
                    precondition(!FileManager.default.fileExists(atPath: dir.path))
                    defer { try? FileManager.default.removeItem(at: dir) }
                    let store = GeneratorStore(root:dir)
                    let deck = Deck(shelf:FlashShelf(root:dir,minimumFreeBytes:.max),
                                    historyAudioLimit:disk ? 0 : 400_000_000)
                    FlashClient.deliveries = []
                    defer {deck.close(); FlashClient.deliveries = nil}
                    let first = FlashClient.silent(12347)
                    var second = first
                    second[44] = 1
                    let keys = [first,second].map(ListeningMemory.recordingKey)
                    let old = Direction().adjustFlash("硬摇滚，纯音乐，140 BPM")
                    let song = Piece(id: 0,direction:old,viaFlash:true)
                    let prompt = song.flashPrompt()
                    let traits = MusicTrait.fromPiece(song,submitted:prompt)
                    for key in keys {
                        store.memory.rememberCached(key, traits:traits,direction:old,recording:.init(old,prompt:prompt))
                    }
                    @MainActor func step() async throws {
                        let before = deck.piece
                        deck.seek(0.999)
                        try await until {deck.tick();return deck.piece != before || deck.waiting}
                    }
                    @MainActor func edit(_ text:String) async throws {
                        let n = FlashClient.calls
                        deck.update(deck.flashRevision(text),note:text)
                        try await until { FlashClient.calls>n && FlashClient.active==1 }
                    }
                    deck.start(store,live:live,saved:[first,second])
                    try await until {deck.playing && FlashClient.active==1}
                    verify(deck.currentKeyForCheck==keys[0])
                    try await step()
                    verify(deck.currentKeyForCheck==keys[1] && deck.playing)
                    if ["liked","private","banned","undo"].contains(mode) {deck.like()}
                    if mode=="undo" {deck.like()}
                    if mode=="replayed" { store.memory.record(.replay,key:keys[1],traits:traits) }
                    try await edit("民谣，纯音乐，140 BPM")
                    FlashClient.deliveries=[14119]
                    try await until {deck.ready}
                    try await step()
                    verify(deck.currentKeyForCheck==ListeningMemory.recordingKey(FlashClient.silent(14119)))
                    let player = deck.recordingForCheck
                    if mode=="strict" {
                        try await edit("不要57秒")
                        verify(deck.direction.excluded != .init())
                    }
                    let prefix = mode=="strict" ? "恢复自动时长，" : mode=="private" ? "今晚" : ""
                    let tempo = mode=="mismatch" ? 86 : 140
                    try await edit(prefix+"硬摇滚，纯音乐，\(tempo) BPM")
                    if mode=="banned" {store.memory.excludeRecording(key:keys[1], title:"跳过这首")}
                    let picked = deck.automaticPicksForCheck
                    let likes = store.memory.likedCount
                    let seen = store.memory.recentlyHeardKeys
                    let n = FlashClient.calls
                    try await Task.sleep(for:.milliseconds(180))
                    verify(deck.recordingForCheck === player && deck.playing && !deck.ready && deck.bufferedSeconds == 0)
                    if mode=="skip" { deck.advance() } else {try await step()}
                    let used = deck.playingEditBuffer && !deck.waiting && deck.playing
                    let idx = keys.firstIndex(of:deck.currentKeyForCheck ?? "") ?? -1
                    print("RETURN",live,disk,mode,"used",used,"index",idx,"private",deck.direction.sessionOnly)
                    fflush(stdout)
                    if mode=="skip" || mode=="mismatch" {
                        verify(!used && deck.waiting)
                    } else {
                        verify(used && deck.pendingChange && !deck.ready && deck.bufferedSeconds==0)
                        verify(idx == (["liked","replayed"].contains(mode) ? 1 : 0))
                        verify(deck.gapCount==0 && deck.fallbackCount==1 && deck.automaticPicksForCheck==picked)
                        verify(store.memory.likedCount==likes && store.memory.recentlyHeardKeys==seen && FlashClient.calls==n)
                    }
                    FlashClient.deliveries=[16599]
                    try await until {deck.ready || !deck.pendingChange}
                    if deck.ready && deck.playingEditBuffer {try await step()}
                    try await until {deck.currentKeyForCheck==ListeningMemory.recordingKey(FlashClient.silent(16599))}
                }
            }
        }
    }

    @MainActor static func checkRollingShelf(_ root: URL) async throws {
        for live in [false,true] {
            for mode in ["sustain", "ready", "veto", "revised", "skip", "paused", "private"] {
                try await until {FlashClient.active == 0}
                let dir = root.appending(path: "rolling-\(mode)-\(live)")
                precondition(!FileManager.default.fileExists(atPath: dir.path))
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = GeneratorStore(root: dir)
                let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
                let deck = Deck(shelf: shelf)
                FlashClient.deliveries = []
                defer {deck.close(); FlashClient.deliveries = nil}
                let opening = FlashClient.silent(10951)
                let startKey = ListeningMemory.recordingKey(opening)
                let soft = Direction().adjustFlash("软摇滚，纯音乐，116 BPM")
                store.memory.rememberCached(startKey, traits: [.rock,.instrumental], direction: soft)
                verify(store.memory.addNote("记住我喜欢软摇滚") != nil)
                await shelf.save(opening)
                await deck.open(store, live: live)
                try await until { deck.playing && deck.currentKeyForCheck == startKey && FlashClient.active == 1 }
                // Only the shelf sees these WAVs. Two are newer but have the
                // wrong tempo or intensity and must never occupy a slot.
                var keys = [String]()
                for (i,note) in (Array(repeating:"硬摇滚，纯音乐，140 BPM", count:4) +
                    ["硬摇滚，纯音乐，84 BPM", "硬摇滚，纯音乐，140 BPM，力度收一点"]).enumerated() {
                    let audio = FlashClient.silent(11210+i)
                    let key = ListeningMemory.recordingKey(audio)
                    let d = Direction().adjustFlash(note)
                    let song = Piece(id:i, direction:d, viaFlash:true)
                    let plan = song.flashPrompt()
                    store.memory.rememberCached(key,traits:MusicTrait.fromPiece(song,submitted:plan),direction:d,
                                                recording:.init(d,prompt:plan))
                    await shelf.save(audio)
                    let date = Date(timeIntervalSince1970: 1_600_000_000+Double(i))
                    try FileManager.default.setAttributes([.modificationDate:date],
                        ofItemAtPath:dir.appending(path:"Live/flash-\(key).wav").path)
                    keys.append(key)
                }
                let calls = FlashClient.calls
                let text = "今晚硬摇滚，纯音乐，140 BPM"
                deck.update(deck.flashRevision(text), note:text)
                try await until {FlashClient.calls > calls && FlashClient.active == 1}
                let submitted = FlashClient.calls
                var heard = [Int]()
                let desired = mode == "sustain" ? 4 : mode == "veto" ? 3 : mode == "paused" ? 3 : 1
                for i in 0..<desired {
                    try await Task.sleep(for:.milliseconds(150))
                    verify(!deck.ready && deck.bufferedSeconds == 0 && deck.playing)
                    let old = deck.piece
                    if mode == "veto" && i == 1 {
                        store.memory.excludeRecording(key:keys[2], title:"停用未听录音")
                        try await Task.sleep(for:.milliseconds(100))
                    }
                    if mode == "paused" && i == 1 {
                        let current = deck.recordingForCheck
                        deck.toggle()
                        try await Task.sleep(for:.milliseconds(80))
                        verify(!deck.playing && current === deck.recordingForCheck && !deck.playbackRequested)
                        deck.toggle()
                    }
                    deck.seek(0.999)
                    try await until { deck.tick();return deck.waiting || deck.piece != old }
                    if deck.waiting {break}
                    let id = keys.firstIndex(of: deck.currentKeyForCheck ?? "") ?? -1
                    verify((0...3).contains(id) && !heard.contains(id) && deck.playingEditBuffer &&
                           deck.pendingChange && !deck.repeating && FlashClient.calls == submitted)
                    heard.append(id)
                }
                print("RELAY",live,mode,heard,"wait",deck.waiting,"gaps",deck.gapCount,"calls",FlashClient.calls-submitted)
                fflush(stdout)
                verify(heard.count == desired && deck.gapCount == 0 && !deck.waiting && deck.fallbackCount == 0)
                if mode == "veto" {verify(!heard.contains(2))}
                verify(heard.allSatisfy { !store.memory.recentlyHeardKeys.contains(keys[$0]) })
                let last = deck.piece
                if mode == "revised" || mode == "skip" || mode == "private" {
                    if mode == "revised" {
                        let edit = "改成重金属，纯音乐"
                        deck.update(deck.flashRevision(edit),note:edit)
                        try await until { FlashClient.calls > submitted }
                    } else if mode == "private" { store.memory.setEnabled(false) }
                    if mode == "skip" { deck.advance() } else { deck.seek(0.999) }
                    try await until { deck.waiting || deck.piece != last }
                    verify(!keys.contains(deck.currentKeyForCheck ?? "") || deck.waiting)
                    continue
                }
                let delivery = ListeningMemory.recordingKey(FlashClient.silent(12719))
                FlashClient.deliveries = [12719]
                try await until { deck.ready }
                deck.seek(0.999)
                try await until { deck.playing && deck.currentKeyForCheck == delivery }
                verify(!deck.pendingChange && !deck.playingEditBuffer && deck.gapCount == 0)
            }
        }
        print("PASS rolling shelf, tempo, performance, blocked, pause, new take, privacy and superseded edit.")
    }

    @MainActor static func checkStyleBridges(_ root: URL) async throws {
        let delay = FlashClient.delay
        FlashClient.delay = 6
        defer { FlashClient.delay = delay }
        for live in [false, true] {
            let styles = ["爵士", "电子乐", "氛围音乐", "民谣", "古典"]
            for scenario in styles + ["tempo", "duration", "unknown", "drums", "subject", "seed", "ready",
                                      "female", "instrumental", "maleMismatch"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(scenario)")
                precondition(!FileManager.default.fileExists(atPath: dir.path))
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = GeneratorStore(root: dir)
                let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
                let deck = Deck(shelf: shelf)
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                let genre = styles.contains(scenario) ? scenario : "爵士"
                let previous = genre == "民谣" ? "爵士" : "民谣"
                let spec = "，纯音乐，120 BPM，4/4拍，E小调，24秒"
                func add(_ ms: Int, _ request: String) async -> String {
                    let audio = FlashClient.silent(ms)
                    let key = ListeningMemory.recordingKey(audio)
                    let d = Direction().adjustFlash(request)
                    let item = Piece(id: 0, direction: d, viaFlash: true)
                    let p = item.flashPrompt()
                    store.memory.rememberCached(key, traits: MusicTrait.fromPiece(item, submitted: p),
                                                direction: d, recording: .init(d, prompt: p))
                    await shelf.save(audio, source: .flash)
                    return key
                }
                let singing = scenario == "female" || scenario == "maleMismatch"
                let target = genre + (singing ? spec.replacingOccurrences(of: "纯音乐", with: "女声") : spec)
                let candidate = scenario == "maleMismatch" ? target.replacingOccurrences(of: "女声", with: "男声") :
                    scenario == "tempo" ? target.replacingOccurrences(of: "120", with: "84") :
                    scenario == "unknown" ? "纯音乐" : target
                let match = await add(scenario == "duration" ? 19960 : 24000, candidate)
                let priorVoice = scenario == "instrumental" ? "英文女声" : "纯音乐"
                let prior = previous + spec.replacingOccurrences(of: "纯音乐", with: priorVoice)
                _ = await add(24101, prior)
                let first = await add(24277, prior)
                guard let note = store.memory.addNote("记住我喜欢" + previous + "，" + priorVoice) else { verify(false); return }
                await deck.open(store, live: live)
                try await until { deck.currentKeyForCheck == first && deck.playing && FlashClient.active == 1 }
                let original = deck.recordingForCheck
                let suffix = ["drums":"，不要鼓", "seed":"，固定种子 37157", "subject":"，主题是星空"][scenario] ?? ""
                let edit = "今晚" + target + suffix
                let calls = FlashClient.calls
                deck.update(deck.flashRevision(edit), note: edit)
                try await until { FlashClient.calls > calls && FlashClient.active == 1 }
                let submitted = FlashClient.calls
                if scenario == "ready" {
                    FlashClient.deliveries = [24666]
                    try await until { deck.ready }
                }
                try await Task.sleep(for: .milliseconds(125))
                verify(deck.recordingForCheck === original && deck.playing && original?.isPlaying == true)
                verify(deck.currentKeyForCheck == first && deck.pendingChange)
                if scenario != "ready" { verify(!deck.ready && deck.bufferedSeconds == 0) }
                deck.seek(0.999)
                try await until { deck.waiting || deck.currentKeyForCheck != first }
                if styles.contains(scenario) || scenario == "female" || scenario == "instrumental" {
                    verify(deck.currentKeyForCheck == match && deck.playingEditBuffer && !deck.waiting)
                } else if scenario == "ready" {
                    verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(24666)))
                    verify(!deck.playingEditBuffer && !deck.pendingChange)
                } else {
                    verify(deck.waiting && !deck.playingEditBuffer)
                }
                if scenario != "ready" { verify(FlashClient.calls == submitted) }
                verify(store.memory.notes.map(\.id) == [note])
            }
        }
        print("PASS style bridges match current genre and recording controls, with private edits and new takes first.")
    }

    @MainActor static func checkShortFade(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let delay = FlashClient.delay
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.delay = 5
        FlashClient.deliveries = []
        defer { deck.close(); FlashClient.deliveries = nil; FlashClient.delay = delay }
        deck.start(GeneratorStore(root: root), live: true, saved: [FlashClient.silent(10000)])
        try await until { deck.playing && FlashClient.active == 1 }
        deck.advance()
        FlashClient.deliveries = [2000]
        try await until { deck.waiting && deck.resumeBuffer == 2 && FlashClient.active == 1 }
        FlashClient.deliveries = [3000]
        let key = ListeningMemory.recordingKey(FlashClient.silent(2000))
        try await until { deck.currentKeyForCheck == key && deck.playing && deck.buffered == 1 }
        let waits = deck.timing.waitCount, gaps = deck.gapCount
        let first = deck.recordingForCheck
        // Exercise the actual overlap window, well before the end delegate.
        deck.seek(0.83)
        deck.tick()
        verify(deck.recordingForCheck === first && deck.currentKeyForCheck == key)
        let second = ListeningMemory.recordingKey(FlashClient.silent(3000))
        try await until { deck.tick(); return deck.currentKeyForCheck == second && deck.playing }
        verify(deck.timing.waitCount == waits && deck.gapCount == gaps)
        // With ample coverage the normal fade must still happen.
        FlashClient.deliveries = [11000]
        try await until { deck.ready }
        let outgoing = deck.recordingForCheck
        deck.seek(0.84)
        deck.tick()
        verify(deck.recordingForCheck !== outgoing && deck.playing && !deck.waiting)
        print("PASS short LIVE WAVs preserve the five-second runway and ample stock still fades.")
    }

    @MainActor static func checkParkedBand(_ root: URL) async throws {
        // The opening scan keeps soft rock only. The hard recording must
        // become a bridge on demand, never declared as the new result.
        for live in [false, true] {
            for kind in ["recover", "veto", "model", "wrong", "late", "ready", "skip", "bpm", "once", "disabled",
                         "texture", "override", "low", "lowConnect", "lowBPM", "lowChange", "lowUnknown"] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "parked-\(live)-\(kind)")
                precondition(!FileManager.default.fileExists(atPath: folder.path))
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = GeneratorStore(root: folder)
                let shelf = FlashShelf(root: folder, minimumFreeBytes: 0)
                let deck = Deck(shelf: shelf)
                let old = FlashClient.silent(11173), hard = FlashClient.silent(12073)
                let extra = FlashClient.silent(12179)
                let hardKey = ListeningMemory.recordingKey(hard)
                let startKey = ListeningMemory.recordingKey(old)
                for (clip, name) in [(old, "软摇滚"),(hard, "硬摇滚"),(extra, "民谣摇滚")] {
                    let tempo = kind == "override" && clip == old ? 80 : 140
                    let d = Direction().adjustFlash(name + "，纯音乐，\(tempo) BPM")
                    let song = Piece(id: 0, direction: d, viaFlash: true)
                    store.memory.rememberCached(ListeningMemory.recordingKey(clip), traits: MusicTrait.fromPiece(song), direction: d)
                    await shelf.save(clip, source: clip == hard && kind == "model" ? .turbo : .flash)
                }
                verify(store.memory.addNote("记住我喜欢软摇滚") != nil)
                if kind == "override" {
                    verify(store.memory.addNote("记住 80 BPM") != nil)
                    verify(store.memory.declaredSettings.bpm == 80)
                }
                verify(store.memory.preferredOpeningKeys == [startKey])
                let low = kind.hasPrefix("low")
                if low { store.freeBytes = 800_000_000 }
                if kind == "lowConnect" { store.client = nil }
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                await deck.open(store, live: live)
                try await until { deck.playing && deck.currentKeyForCheck == startKey }
                let original = deck.piece
                let before = FlashClient.calls
                let text: String
                switch kind {
                case "veto": text = "今晚硬摇滚，纯音乐，不要鼓"
                case "bpm", "lowBPM": text = "今晚硬摇滚，纯音乐，84 BPM"
                case "texture": text = "今晚硬摇滚，纯音乐，不要失真"
                case "override": text = "今晚硬摇滚，纯音乐，140 BPM"
                case "wrong": text = "今晚重金属，纯音乐"
                case "once": text = "只改下一首，硬摇滚，纯音乐，之后照旧"
                default: text = "今晚硬摇滚，纯音乐"
                }
                deck.update(deck.flashRevision(text), note: text)
                if low {
                    if kind == "lowConnect" { store.client = FlashClient() }
                    try await until { deck.storageDeficitMB == 700 }
                    if kind == "lowUnknown" { store.volumeReadable = false; deck.recheckStorage() }
                    if kind == "lowChange" {
                        let change = "改成重金属，纯音乐"
                        deck.update(deck.flashRevision(change), note: change)
                    }
                    verify(!deck.generating && FlashClient.calls == before)
                } else {
                    try await until { FlashClient.calls > before && FlashClient.active == 1 }
                }
                if kind == "late" {
                    let line = "改成重金属，纯音乐"
                    deck.update(deck.flashRevision(line), note: line)
                    try await until { FlashClient.lastCaption.contains("Heavy metal.") && FlashClient.active == 1 }
                } else if kind == "disabled" {
                    store.memory.setEnabled(false)
                }
                let calls = FlashClient.calls
                let newKey = ListeningMemory.recordingKey(FlashClient.silent(13037))
                if kind == "ready" {
                    FlashClient.deliveries = [13037]
                    try await until { deck.ready }
                }
                try await Task.sleep(for: .milliseconds(280))
                verify(deck.piece == original && deck.playing && deck.currentKeyForCheck == startKey)
                if kind != "ready" { verify(!deck.ready && deck.bufferedSeconds == 0) }
                if kind == "skip" { deck.advance() } else { deck.seek(0.999) }
                try await until { deck.waiting || deck.piece != original }
                let got = deck.currentKeyForCheck == hardKey
                print("SHELF",live,kind,"hard",got,"bridge",deck.playingEditBuffer,"waiting",deck.waiting)
                if kind == "ready" {
                    verify(deck.currentKeyForCheck == newKey && !deck.pendingChange && !deck.playingEditBuffer)
                    continue
                }
                if !["recover", "override", "low", "lowConnect"].contains(kind) {
                    verify(!got && !deck.playingEditBuffer && deck.fallbackCount == 0)
                    if low { verify(deck.waiting && FlashClient.calls == before) }
                    continue
                }
                if CommandLine.arguments.contains("--trace-previous") { continue }
                verify(got && deck.playing && deck.playingEditBuffer && deck.pendingChange && !deck.ready)
                verify(!deck.repeating && deck.gapCount == 0 && deck.bufferedSeconds == 0)
                verify(FlashClient.calls == calls && !store.memory.recentlyHeardKeys.contains(hardKey))
                if low {
                    store.freeBytes = 1_500_000_000
                    deck.recheckStorage()
                    try await until { FlashClient.active == 1 }
                    verify(FlashClient.calls == before + 1 && deck.storageHold == nil && deck.currentKeyForCheck == hardKey)
                }
                FlashClient.deliveries = [13037]
                try await until { deck.ready }
                deck.seek(0.999)
                try await until { deck.playing && !deck.pendingChange && deck.currentKeyForCheck == newKey }
                verify(!deck.playingEditBuffer && store.memory.notes.count == (kind == "override" ? 2 : 1) &&
                       store.memory.declaredSettings.bandColor == .soft)
                verify(!store.memory.recentlyHeardKeys.contains(hardKey))
            }
        }
        print("PASS shelf recovery for explicit band edit, masked by original style at opening, controlled delivery and exclusions.")
    }

    @MainActor static func checkRestoredBand(_ root: URL) async throws {
        // The recent list and opening catalog rotate independently. The
        // next request must still match the recorded song, not its title.
        for live in [false, true] {
            for mode in ["moderate", "soft", "folk", "hard", "stored", "banned", "wrong", "compatible", "samekey", "erase"] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "\(live)-\(mode)")
                let sample = FlashClient.silent(7397)
                let key = ListeningMemory.recordingKey(sample)
                let style = mode == "hard" ? "硬摇滚" : mode == "folk" ? "民谣摇滚" : "软摇滚"
                let general = ["moderate", "stored", "wrong", "erase"].contains(mode)
                FlashClient.deliveries = []
                defer { FlashClient.deliveries = nil }
                do {
                    let store = GeneratorStore(root: folder)
                    let controls = "116 BPM，3/4拍，E小调"
                    var d = Direction().adjustFlash(style + "，纯音乐，" + controls)
                    if general {
                        let history = ListeningMemory(root: folder.appending(path: "seed"))
                        history.rememberCached("liked", traits: [.rock, .instrumental], direction: d)
                        history.setLiked(true, key: "liked", traits: [.rock, .instrumental])
                        guard let suggested = history.personalized(Direction().adjustFlash(controls), index: 0, flash: true)
                        else { verify(false); return }
                        d = suggested
                        verify(d.suggestedBand == .rock)
                    }
                    let song = Piece(id: 0, direction: d, viaFlash: true)
                    let prompt = song.flashPrompt()
                    let tags = MusicTrait.fromPiece(song, submitted: prompt)
                    store.memory.rememberCached(key, traits: tags, direction: d, recording: .init(d, prompt: prompt))
                    let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                    deck.start(store, live: live, saved: [sample])
                    try await until { deck.playing && deck.hasOutput }
                    verify(deck.currentKeyForCheck == key && store.recent.items.contains(where: { $0.key == key }))
                    deck.close()
                    if mode != "stored" {
                        for i in 0..<33 { store.memory.rememberCached("other-\(i)", traits: [.piano]) }
                        verify(store.memory.cachedControls(for: key) == nil)
                    }
                    if mode == "samekey" { store.memory.rememberCached(key, traits: tags) }
                }
                try await until { FlashClient.active == 0 }
                let store = GeneratorStore(root: folder)
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close() }
                let notes = ["wrong": "记住我喜欢硬摇滚", "samekey": "记住我喜欢硬摇滚",
                             "banned": "以后不要软摇滚", "compatible": "记住我喜欢软摇滚"]
                if let note = notes[mode] { verify(store.memory.addNote(note) != nil) }
                deck.start(store, live: live, saved: [sample])
                try await until { deck.hasOutput || FlashClient.active == 1 }
                if notes[mode] != nil {
                    verify((deck.currentKeyForCheck == key) == (mode == "compatible"))
                    continue
                }
                verify(deck.currentKeyForCheck == key)
                if mode == "erase" {
                    store.memory.clear()
                    verify(store.recent.items.isEmpty && store.memory.knownBandStyle(for: key) == nil && !deck.canFollow(deck.piece))
                    continue
                }
                deck.follow(deck.piece)
                let prompt = deck.nextPiece.flashPrompt()
                let expected = general ? "Rock ensemble." : mode == "hard" ? "High-energy hard rock." :
                    mode == "folk" ? "Folk rock." : "Soft rock."
                verify(prompt.caption.contains(expected) && prompt.bpm == 116 && deck.currentKeyForCheck == key && deck.playing)
                verify(deck.direction.renderedMeter == "3/4" && deck.direction.renderedKey == "E minor")
            }
        }
        print("PASS restored band after catalog turnover, exact meter, key and tempo, cold-start vetoes, clear, regular and LIVE.")
    }

    @MainActor static func checkBandVariants(_ root: URL) async throws {
        for live in [false, true] {
            for phase in ["open", "open-hard", "open-rejected", "open-ballad", "open-metal", "hard", "soft", "match", "unknown",
                          "folk", "symphonic", "narrow", "different", "veto", "tempo", "texture", "key"] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "\(live)-\(phase)")
                let store = GeneratorStore(root: folder)
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                let clips = [8543, 9821].map(FlashClient.silent)
                let keys = clips.map(ListeningMemory.recordingKey)
                let tags: Set<MusicTrait> = [.rock, .instrumental]
                let soft = Direction().adjustFlash("软摇滚，纯音乐")
                let hard = Direction().adjustFlash("硬摇滚，纯音乐")
                store.memory.rememberCached(keys[0], traits: tags, direction: hard)
                var other: Direction? = phase == "unknown" ? nil : phase == "soft" ? hard : soft
                var otherTags = tags
                var line = "想听软摇滚，纯音乐"
                var expected = "Soft rock."
                switch phase {
                case "open-ballad", "open-metal":
                    other = Direction().adjustFlash(phase == "open-metal" ? "硬摇滚，纯音乐" : "民谣，钢琴，纯音乐")
                    otherTags = MusicTrait.fromPiece(Piece(id: 0, direction: other!, viaFlash: true))
                case "hard", "narrow":
                    if phase == "narrow" { other = hard }
                    line = phase == "hard" ? "给我来点摇滚，纯音乐" : "硬摇滚，纯音乐，不要软摇滚"
                    expected = "High-energy hard rock."
                case "tempo", "texture", "key":
                    other = Direction().adjustFlash("硬摇滚，纯音乐，140 BPM，E小调")
                    line = "硬摇滚，纯音乐，" + (phase == "tempo" ? "84 BPM" : phase == "key" ? "F小调" : "不要失真")
                    expected = "High-energy hard rock."
                case "folk", "symphonic", "different":
                    line = phase == "symphonic" ? "古典与重金属融合，纯音乐" : "民谣摇滚，纯音乐"
                    expected = phase == "symphonic" ? "Symphonic metal." : "Folk rock."
                    other = Direction().adjustFlash(phase == "different" ? "爵士摇滚，纯音乐" : line)
                    otherTags = MusicTrait.fromPiece(Piece(id: 0, direction: other!, viaFlash: true))
                    verify(otherTags.contains(phase == "symphonic" ? .classical : phase == "different" ? .jazz : .folk))
                case "veto":
                    line = "纯音乐，不要软摇滚"
                    expected = "不要软摇滚"
                default: break
                }
                store.memory.rememberCached(keys[1], traits: otherTags, direction: other)
                if phase == "open" { store.memory.addNote("记住我喜欢软摇滚") }
                let conflict = ["open-rejected", "open-ballad", "open-metal"].contains(phase)
                if phase == "open-hard" || conflict {
                    store.memory.addNote(phase == "open-metal" ? "记住我喜欢重金属" : "记住我喜欢硬摇滚")
                }
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.start(store, live: live, saved: conflict ? [clips[1]] : clips)
                if conflict {
                    try await until { FlashClient.active == 1 }
                    verify(!deck.hasOutput && deck.currentKeyForCheck != keys[1] && !deck.ready)
                    verify(FlashClient.lastCaption.contains(phase == "open-metal" ? "Heavy metal." : "hard rock."))
                    FlashClient.deliveries = [13007]
                    try await until { deck.playing && deck.hasOutput }
                    verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(13007)))
                    continue
                }
                try await until { deck.playing && deck.hasOutput }
                if phase == "open" || phase == "open-hard" {
                    verify(deck.currentKeyForCheck == keys[phase == "open" ? 1 : 0] && !deck.ready && deck.bufferedSeconds == 0)
                    continue
                }
                let current = deck.piece
                verify(deck.currentKeyForCheck == keys[0])
                let count = FlashClient.calls
                deck.update(deck.flashRevision(line), note: line)
                try await until { FlashClient.calls > count && FlashClient.active == 1 }
                verify(deck.piece == current && deck.playing && !deck.ready)
                verify(FlashClient.lastCaption.contains(expected))
                deck.seek(0.999)
                try await until { deck.waiting || deck.piece != current }
                if ["match", "folk", "symphonic", "narrow"].contains(phase) {
                    verify(deck.currentKeyForCheck == keys[1] && deck.playingEditBuffer && deck.pendingChange)
                } else {
                    verify(deck.waiting && !deck.playingEditBuffer)
                }
                FlashClient.deliveries = [12991]
                try await until { deck.ready || !deck.pendingChange }
                if deck.playingEditBuffer { deck.seek(0.999) }
                try await until { deck.playing && !deck.pendingChange }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(12991)))
            }
        }
        print("PASS typed rock variants in ordinary and LIVE, cold start, same-style bridge and incompatible stock.")
    }

    @MainActor static func checkBandChange(_ root: URL) async throws {
        for live in [false, true] {
            for text in ["躁一点", "来点摇滚", "重金属"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(text)-\(live)")
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                let songs = [8803, 9411, 10888].map(FlashClient.silent)
                for data in songs {
                    store.memory.rememberCached(ListeningMemory.recordingKey(data),
                        traits: [.folk, .calm, .guitar, .instrumental], direction: Direction(targetBPM: 72))
                }
                deck.start(store, live: live, saved: songs)
                try await until { deck.playing && deck.ready }
                let old = deck.piece
                deck.update(deck.flashRevision(text), note: text)
                try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("electric guitar") }
                verify(deck.piece == old && deck.playing && !deck.ready && deck.pendingChange)
                deck.seek(0.999)
                try await until { deck.waiting || deck.piece != old }
                verify(deck.waiting && !deck.playingEditBuffer && deck.fallbackCount == 0)
                FlashClient.deliveries = [12813]
                try await until { deck.playing && !deck.pendingChange }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(12813)))
                let prompt = deck.piece.flashPrompt()
                verify(prompt.bpm >= 128 && prompt.caption.contains(text == "重金属" ? "Heavy metal." : "hard rock."))
            }
        }
        print("PASS explicit switch to hard rock or metal cannot bridge with folk, regular and LIVE.")
    }

    @MainActor static func checkBandRefinement(_ root: URL) async throws {
        for live in [false, true] {
            for phase in ["rendering", "ready", "audible", "automatic", "return"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(phase)-\(live)")
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                FlashClient.deliveries = []
                func submit(_ note: String, line: Int = #line) async throws {
                    let playing = deck.piece
                    let count = FlashClient.calls
                    let previous = deck.nextPiece
                    guard let d = deck.editorRevision(note, useGenerator: true, temporary: false,
                        sessionOnly: MusicInstruction(note).scope == .session || deck.direction.sessionOnly) else {
                        verify(false, line: line); return
                    }
                    verify(deck.nextPiece == previous && deck.piece == playing, line: line)
                    deck.update(d, note: note)
                    try await until({ FlashClient.active == 1 && FlashClient.calls > count }, line: line)
                    verify(deck.piece == playing && deck.playing && deck.direction == d, line: line)
                }
                let wav = [8341, 8392].map(FlashClient.silent)
                for data in wav {
                    store.memory.rememberCached(ListeningMemory.recordingKey(data), traits: [.metal, .drums, .instrumental],
                        direction: Direction().adjustFlash("重金属，纯音乐，146 BPM"))
                }
                deck.setFirstTakeForCheck(2)
                deck.start(store, live: live, saved: phase == "rendering" || phase == "ready"
                    ? [FlashClient.silent(8533)] : wav)
                if phase == "return" {
                    try await submit("换回民谣")
                } else if phase == "automatic" {
                    try await submit("别这么躁")
                    verify(deck.nextPiece.flashPrompt().bpm == 146 && FlashClient.lastLyrics.isEmpty)
                    verify(FlashClient.lastCaption.contains("Melodic heavy metal"))
                    verify(!FlashClient.lastCaption.contains("Prominent acoustic drum"))
                } else {
                    try await submit("重金属")
                    let first = deck.nextPiece
                    let tempo = first.flashPrompt().bpm
                    verify(tempo >= 146 && first.flashPrompt().lyrics.isEmpty)
                    if phase != "rendering" {
                        FlashClient.deliveries = [9621]
                        try await until { deck.ready }
                    }
                    if phase == "audible" { deck.advance(); verify(deck.piece == first) }
                    try await submit("别这么躁，速度别变")
                    verify(deck.direction.targetBPM == tempo && !deck.ready && deck.pendingChange)
                    verify(FlashClient.lastCaption.contains("Melodic heavy metal") && !FlashClient.lastCaption.contains("double-kick"))
                    if phase != "audible" { verify(FlashClient.lastLyrics.isEmpty) }
                    try await submit("慢一点，但保留重金属")
                    verify(deck.nextPiece.flashPrompt().bpm == tempo - 6 && deck.direction.intensity == .contained)
                    try await submit("再躁一点")
                    verify(FlashClient.lastCaption.contains("Intensify the energy") && deck.nextPiece.flashPrompt().bpm == tempo - 6)
                }
                let current = deck.piece
                deck.seek(0.999)
                try await until { deck.waiting || deck.piece != current }
                verify(deck.waiting && !deck.playingEditBuffer && deck.fallbackCount == 0)
                let prepared = deck.nextPiece
                FlashClient.deliveries = [11437]
                try await until { deck.playing && !deck.pendingChange }
                verify(deck.piece == prepared && store.memory.likedCount == 0)
                verify(!store.memory.notes.contains(where: { $0.text.contains("躁") }))
            }
        }
        print("PASS pending, prepared and audible metal refinements, held BPM, automatic listening and reverse bridge vetoes.")
    }

    @MainActor static func checkStyleChanges(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "normal")
            let store = GeneratorStore(root: dir)
            let memory = store.memory
            let opening = FlashClient.silent(16800)
            memory.rememberCached(ListeningMemory.recordingKey(opening), traits: [.jazz, .instrumental])
            memory.setLiked(true, key: "other", traits: [.electronic])
            memory.addNote("记住我喜欢爵士")
            let veto = memory.addNote("以后不要鼓")!
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = [12100]
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: live, saved: [opening])
            let current = deck.piece
            try await until { deck.ready }
            verify(deck.bufferedSeconds == 12)
            func preview(_ text: String) -> Direction? {
                deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: false)
            }
            let first = "换个风格，72 BPM，3/4拍，纯音乐"
            guard let one = preview(first) else { verify(false); return }
            verify(one == preview(first) && deck.bufferedSeconds == 12)
            verify(one.request.contains("电子乐风格") && !one.request.contains("爵士"))
            verify(!one.sessionOnly && MusicTrait.parse(one.request).excluded.contains(.drums))
            deck.update(one, note: first)
            for keep in ["换个风格，别换风格", "换个曲风，别换了"] {
                verify(preview(keep) == one)
                deck.update(deck.flashRevision(keep), note: keep)
                verify(deck.direction == one)
            }
            verify(preview("换个风格，恢复默认") == Direction())
            verify(preview("民谣，换个风格")?.request.contains("民谣") == false)
            verify(deck.piece == current && deck.playing && !deck.ready && deck.bufferedSeconds == 0)
            try await until { FlashClient.lastCaption.contains("电子乐风格") }
            let second = "换换口味"
            let two = deck.flashRevision(second)
            verify(two == preview(second) && two.request.contains("古典风格"))
            verify(!two.request.contains("电子乐") && two.targetBPM == 72 && two.renderedMeter == "3/4")
            deck.update(two, note: second)
            try await until { FlashClient.lastCaption.contains("古典风格") }
            verify(FlashClient.lastLyrics.isEmpty && FlashClient.lastCaption.contains("72 BPM, 3/4"))
            verify(deck.piece == current && !deck.ready && memory.notes.count == 2)
            // Forgetting a veto rebuilds the context. It must not roll the
            // style again, restore the previous stock or lose the meter.
            memory.forget(veto)
            verify(deck.direction.request.contains("古典风格") && !deck.direction.request.contains("鼓"))
            verify(deck.direction.bpm == 72 && deck.direction.renderedMeter == "3/4")
            verify(deck.piece == current && deck.playing && memory.notes.count == 1)
            FlashClient.deliveries = [13400]
            try await until { deck.ready }
            verify(deck.bufferedSeconds == 13 && deck.nextPiece.direction == deck.direction)
            deck.advance()
            verify(deck.piece != current && deck.playing && deck.piece.direction == deck.direction)
            verify(deck.gapCount == 0 && deck.fallbackCount == 0 && memory.likedCount == 1)
            deck.update(Direction())
            let named = "换个风格，改成爵士"
            let explicit = deck.flashRevision(named)
            verify(explicit.request.contains("爵士") && !explicit.request.contains("换个风格"))
            for genre in MusicTrait.allCases where genre.group == "style" {
                memory.addNote("以后不要" + genre.title)
            }
            verify(preview(second) == nil && deck.revisionIssue(second) != nil)
            let count = memory.notes.count
            deck.update(deck.flashRevision(second), note: second)
            verify(deck.direction == Direction() && memory.notes.count == count && deck.playing)
        }
        print("PASS ordinary and LIVE genre changes, personalized first pick, stale supply, exact handoff and no eligible genre.")
    }

    @MainActor static func checkStyleTurns(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "normal")
            let store = GeneratorStore(root: dir)
            let memory = store.memory
            let opening = FlashClient.silent(21500)
            memory.rememberCached(ListeningMemory.recordingKey(opening), traits: [.jazz, .instrumental])
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: live, saved: [opening])
            let intro = deck.piece
            let again = "再换一个", back = "还是刚才那个好"
            func preview(_ text: String) -> Direction? {
                deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: deck.direction.sessionOnly)
            }
            @discardableResult func send(_ text: String, line: Int = #line) -> Direction {
                guard let value = preview(text), value == preview(text) else { verify(false, line: line); return Direction() }
                deck.update(value, note: text)
                verify(deck.direction == value, line: line)
                return value
            }
            func blocked(_ text: String, line: Int = #line) {
                let before = deck.direction, seconds = deck.bufferedSeconds, count = memory.notes.count
                verify(preview(text) == nil && deck.revisionIssue(text) != nil, line: line)
                deck.update(deck.flashRevision(text), note: text)
                verify(deck.direction == before && deck.bufferedSeconds == seconds && memory.notes.count == count, line: line)
            }
            blocked(again)
            blocked(back)
            let a = send("换个风格，72 BPM，纯音乐，不要鼓")
            verify(a.request.contains("古典风格"))
            FlashClient.deliveries = [11100]
            try await until { deck.ready }
            let first = deck.nextPiece
            let before = FlashClient.completed
            let b = send(again)
            verify(b.request.contains("民谣风格") && !deck.ready)
            verify(preview(back) == a && preview(back) == a && !deck.ready)
            verify(send(back) == a)
            verify(deck.nextPiece == first && deck.bufferedSeconds == 11 && FlashClient.completed == before)
            verify(send("别再换了") == a && deck.nextPiece == first)
            verify(send("这次不要换回去") == a && deck.nextPiece == first)
            verify(send("换回上一个，别换回上一个") == a && deck.nextPiece == first)
            let c = send(again)
            verify(c != a && c != b && !deck.ready)
            let slower = send("这次再慢一点")
            verify(slower.bpm == 66 && slower.sessionOnly)
            let restored = send("换回上一个曲风")
            verify(restored.bpm == 66 && restored.sessionOnly && restored.request == a.request)
            verify(!deck.ready && deck.bufferedSeconds == 0 && deck.piece == intro && deck.playing)
            verify(send(back).request.contains("爵士") && memory.notes.isEmpty)
            blocked(back)
            deck.update(Direction())
            blocked(again)
            let explicit = send("换个风格，改成摇滚，纯音乐")
            FlashClient.deliveries = [12300]
            try await until { deck.ready }
            let rock = deck.nextPiece
            send(again)
            verify(!deck.ready && send("换回上一个风格") == explicit)
            verify(deck.bufferedSeconds == 12 && deck.nextPiece == rock)
            deck.update(Direction())
            send("换个风格，改成民谣")
            send("换个风格，改成古典")
            send("这次不要民谣")
            blocked(back)
            verify(deck.revisionIssue(back)?.contains("民谣") == true && memory.notes.isEmpty)
            deck.update(Direction())
            send("换个风格")
            send(again)
            memory.setEnabled(false)
            blocked(back)
            memory.setEnabled(true)
            blocked(again)
            send("换个风格")
            send(again)
            memory.clear()
            blocked(back)
            verify(deck.piece == intro && deck.playing && deck.gapCount == 0)
        }
        print("PASS style replies and two returns, exact unused stock, no bounce, later tempo, veto and privacy boundaries.")
    }

    @MainActor static func checkStyleHandoff(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "normal")
            let store = GeneratorStore(root: dir)
            let intro = FlashClient.silent(13500)
            store.memory.rememberCached(ListeningMemory.recordingKey(intro), traits: [.jazz, .instrumental])
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: live, saved: [intro])
            func send(_ text: String) {
                deck.update(deck.flashRevision(text), note: text)
            }
            send("换个风格")
            let a = deck.direction
            verify(a.request == "民谣风格")
            FlashClient.deliveries = [7200]
            try await until { deck.ready }
            deck.advance()
            verify(deck.piece.direction == a && deck.playing)
            let first = deck.piece
            send("再换一个")
            let b = deck.direction
            verify(b.request == "古典风格")
            FlashClient.deliveries = [7900]
            try await until { deck.ready }
            deck.advance()
            let second = deck.piece
            verify(second.direction == b && deck.playing && second != first)
            send("还是刚才那个好")
            verify(deck.direction == a && !deck.ready && deck.piece == second && deck.playing)
            // A return to the folk style is not a replay of the consumed
            // first recording. Reach a real automatic end with no new stock.
            deck.seek(0.97)
            try await until { deck.tick(); return deck.waiting || deck.repeating || deck.piece != second }
            verify(deck.waiting && !deck.repeating && deck.piece == second && deck.fallbackCount == 0)
            FlashClient.deliveries = [8200]
            try await until { deck.tick(); return deck.playing && deck.piece != second }
            verify(deck.piece.direction == a && deck.piece != first && !deck.repeating)
            verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(8200)))
            verify(store.memory.notes.isEmpty && store.memory.likedCount == 0)
        }
        print("PASS jazz to folk to classical across two handoffs; automatic end waits for fresh folk without replay.")
    }

    @MainActor static func checkLocalContext(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let duo = "吉他主奏，钢琴伴奏"
        let pairID = store.memory.addNote("记住我喜欢" + duo)!
        store.memory.addNote("记住我喜欢舒缓的爵士")
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = [14000]
        defer { deck.close(); FlashClient.deliveries = nil }
        deck.start(store, live: true)
        try await until { deck.playing && deck.hasOutput }
        let original = deck.piece
        func edit(_ text: String, privateMode: Bool = false) {
            let preview = deck.flashRevision(text, temporary: privateMode)
            deck.update(preview, note: text, temporary: privateMode)
            verify(deck.piece == original && deck.playing)
        }
        edit("再慢一点")
        verify(deck.direction.bpm == 54 && deck.nextPiece.effectiveDirection.request.contains(duo))
        edit("再慢一点")
        verify(deck.direction.bpm == 48)
        deck.update(Direction())
        let count = store.memory.notes.count
        edit("主次互换")
        verify(deck.nextPiece.effectiveDirection.request.contains("钢琴主奏，吉他伴奏"))
        verify(store.memory.notes.count == count)
        deck.update(Direction())
        edit("今天不要鼓，别的照旧")
        edit("钢琴轻一点")
        verify(deck.direction.sessionOnly && deck.direction.request.contains("钢琴伴奏轻一点"))
        FlashClient.deliveries = [7500]
        try await until { deck.ready }
        verify(deck.bufferedSeconds == 7)
        store.memory.setEnabled(false)
        verify(!deck.ready && deck.bufferedSeconds == 0 && !deck.direction.request.contains("吉他"))
        verify(deck.direction.sessionOnly && deck.direction.request.contains("不要鼓"))
        store.memory.setEnabled(true)
        verify(deck.direction.request.contains("钢琴伴奏轻一点") && deck.direction.request.contains("爵士"))
        store.memory.forget(pairID)
        verify(!deck.direction.request.contains("吉他") && deck.direction.request.contains("爵士"))
        verify(store.memory.notes.count == count - 1)
        store.memory.clear()
        verify(deck.direction == Direction() && deck.piece == original && deck.playing)
        print("PASS editor context, two relative steps, swap, private request, pause, resume, forget and clear.")
    }

    @MainActor static func checkPendingKit(_ root: URL) async throws {
        for live in [false, true] {
            for empty in [false, true] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "\(live)-\(empty)")
                let store = GeneratorStore(root: folder)
                let a = FlashClient.silent(15179)
                let key = ListeningMemory.recordingKey(a)
                store.memory.rememberCached(key, traits: [.folk, .calm, .instrumental])
                guard let note = store.memory.addNote("记住我喜欢民谣") else { verify(false); return }
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                FlashClient.deliveries = []
                if empty { store.freeBytes = 800_000_000 }
                let start = FlashClient.calls
                deck.start(store, live: live, saved: empty ? [] : [a])
                let old = deck.recordingForCheck
                verify(deck.waiting == empty && (old == nil) == empty)
                func submit(_ words: String, line: Int = #line) async throws {
                    let prior = deck.direction
                    let calls = FlashClient.calls
                    let local = MusicInstruction(words).scope == .session || prior.sessionOnly
                    guard let next = deck.editorRevision(words, useGenerator: true, temporary: false, sessionOnly: local)
                        else { verify(false, line: line); return }
                    verify(prior == deck.direction && deck.recordingForCheck === old, line: line)
                    deck.update(next, note: words, temporary: false)
                    if empty {
                        verify(deck.waiting && !deck.hasOutput && FlashClient.calls == start, line: line)
                    } else {
                        try await until({ FlashClient.active == 1 && FlashClient.calls > calls }, line: line)
                        verify(deck.recordingForCheck === old && deck.playing, line: line)
                    }
                    verify(deck.direction.targetBPM == 136 && deck.direction.vocalLanguage == .english, line: line)
                    verify(deck.direction.renderedMeter == "3/4" && deck.direction.renderedKey == "G major", line: line)
                    verify(deck.direction.targetSeconds == 24 && deck.pendingChange && !deck.ready, line: line)
                    verify(store.memory.notes.map(\.id) == [note], line: line)
                }
                try await submit("今晚听重金属，英文女声，鼓点轻一点，136 BPM，3/4拍，G大调，24秒")
                if !empty {
                    FlashClient.deliveries = [23511]
                    try await until { deck.ready }
                }
                try await submit("鼓点还不够重")
                verify(deck.direction.drumPart == .clear)
                try await submit("还有点像民谣")
                verify(deck.direction.drumPart == .clear)
                if !empty {
                    verify(FlashClient.lastPlan?.contains("Heavy metal.") == true)
                    verify(FlashClient.lastCaption.contains("Prominent acoustic drum kit"))
                }
                try await submit("鼓点太猛了，换成男声")
                verify(deck.direction.drumPart == .soft)
                if empty {
                    store.freeBytes = 1_500_000_000
                    for _ in 0..<3 { deck.recheckStorage() }
                    try await until { FlashClient.active == 1 }
                    verify(FlashClient.calls == start + 1)
                }
                verify(FlashClient.lastPlan?.contains("male vocal in English") == true &&
                       FlashClient.lastPlan?.contains("female vocal") == false)
                verify(FlashClient.lastPlan?.contains("Heavy metal.") == true &&
                       FlashClient.lastPlan?.contains("Very soft brushed drums") == true)
                verify(FlashClient.lastCaption.contains("136 BPM") && FlashClient.controls?.beats == 3)
                verify(FlashClient.controls?.key == "G major" && FlashClient.controls?.language == "en")
                let target = deck.direction
                FlashClient.deliveries = [23461]
                if !empty {
                    try await until { deck.ready }
                    verify(deck.recordingForCheck === old)
                    deck.advance()
                }
                try await until { deck.playing && deck.piece.direction == target }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(23461)))
                verify(!deck.pendingChange && deck.gapCount == 0 && deck.fallbackCount == 0)
                let restored = ListeningMemory(root: folder)
                verify(restored.notes.map(\.id) == [note] && restored.declaredTraits.contains(.folk))
                print("PASS pending kit and singer, current folk untouched, new metal take and private edits", live, empty)
            }
        }
        try await until { FlashClient.active == 0 }
    }

    @MainActor static func checkMixFeedback(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "normal")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            let line = "喜欢这首的钢琴，但鼓太抢了"
            deck.start(store, live: live, saved: [FlashClient.silent(14500)])
            verify(deck.revisionIssue(line) != nil)
            let original = Direction().adjustFlash("吉他主奏，钢琴伴奏，突出鼓点，普通话女声，68 BPM，3/4拍，G大调，36秒，主题是春雨")
            deck.update(original)
            FlashClient.deliveries = [16300]
            try await until { deck.ready }
            deck.advance()
            let playing = deck.piece
            verify(playing.direction == original)
            let pending = "只改下一首，英文男声，92 BPM，4/4拍，55秒，之后照旧"
            deck.update(deck.flashRevision(pending), note: pending)
            FlashClient.deliveries = [16700]
            try await until { deck.ready }
            let reserved = deck.nextPiece
            let proposed = deck.editorRevision(line, useGenerator: true, temporary: false, sessionOnly: true)
            guard let mix = proposed else { verify(false); return }
            verify(deck.nextPiece == reserved && deck.piece == playing && deck.playing && deck.onlyNextTrack)
            verify(mix.drumPart == .soft && mix.targetBPM == 92 && mix.targetSeconds == 55)
            verify(mix.renderedMeter == "4/4" && mix.renderedKey == "G major" && mix.vocalLanguage == .english)
            verify(mix.request.contains("吉他主奏") && mix.request.contains("钢琴伴奏") && !mix.request.contains("春雨"))
            deck.update(mix, note: line)
            verify(deck.piece == playing && deck.playing && deck.onlyNextTrack && !deck.ready)
            try await until { FlashClient.lastCaption.contains("Very soft brushed drums") }
            verify(FlashClient.lastCaption.contains("male vocal in English") && FlashClient.lastCaption.contains("92 BPM"))
            FlashClient.deliveries = [18600]
            try await until { deck.ready }
            verify(deck.nextPiece != reserved && deck.nextPiece.direction == mix)
            deck.advance()
            verify(deck.direction == original && !deck.onlyNextTrack && deck.piece.direction == mix)
            verify(deck.gapCount == 0 && !deck.isFavorite && store.memory.notes.isEmpty)
            print("PASS audible mix, pending voice, meter, length, tempo, invalidation and return", live)
            let choice = "只改下一首，重金属，英文女声，132 BPM，4/4拍，E小调，24秒，之后照旧"
            deck.update(deck.flashRevision(choice), note: choice)
            let feedback = "这首鼓太抢了，慢一点"
            let oldPlayer = deck.recordingForCheck
            guard let next = deck.editorRevision(feedback, useGenerator: true, temporary: false, sessionOnly: true)
            else { verify(false); return }
            verify(next.targetBPM == 126 && next.drumPart == .soft && next.vocalLanguage == .english)
            verify(next.renderedKey == "E minor" && next.targetSeconds == 24)
            deck.update(next, note: feedback)
            try await until { FlashClient.lastCaption.contains("126 BPM") }
            verify(FlashClient.lastCaption.contains("Heavy metal.") && FlashClient.lastCaption.contains("female vocal in English"))
            verify(deck.playing && deck.recordingForCheck === oldPlayer && deck.gapCount == 0)
            verify(deck.onlyNextTrack && store.memory.notes.isEmpty)
            deck.cancelSingleTrack()
            verify(deck.direction == original && !deck.onlyNextTrack)
            print("PASS drum and tempo follow-up keeps the pending single's band and singer", live)
        }
    }

    @MainActor static func checkCurrentMix(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "normal")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            let cached = FlashClient.silent(12500)
            store.memory.rememberCached(ListeningMemory.recordingKey(cached), traits: [.jazz, .instrumental])
            deck.start(store, live: live, saved: [cached])
            let slower = "这首挺好，再慢一点"
            verify(deck.revisionIssue(slower)?.contains("BPM") == true)
            deck.update(deck.flashRevision(slower), note: slower)
            verify(deck.direction == Direction() && store.memory.notes.isEmpty)
            let source = Direction().adjustFlash("吉他主奏，钢琴伴奏，72 BPM，3/4拍，D小调，57秒，纯音乐，主题是校园")
            deck.update(source)
            FlashClient.deliveries = [14220]
            try await until { deck.ready }
            deck.advance()
            let playing = deck.piece
            verify(playing.direction == source && playing.flashPrompt().bpm == 72)
            let pending = Direction().adjustFlash("钢琴主奏，吉他伴奏，120 BPM，男声")
            deck.update(pending)
            FlashClient.deliveries = [15440]
            try await until { deck.ready }
            let old = deck.nextPiece
            let note = "像这首一样，保留主旋律，伴奏再轻些"
            let mix = deck.flashRevision(note)
            verify(deck.direction == pending && old.direction == pending)
            verify(mix.request.contains("吉他主奏，钢琴伴奏") && !mix.request.contains("校园"))
            verify(mix.backingLevel == .soft && mix.targetBPM == 72 && mix.meter == "3/4")
            verify(mix.keyscale == "D minor" && mix.targetSeconds == 57)
            deck.update(mix, note: note)
            verify(deck.piece == playing && deck.playing && deck.bufferedSeconds == 0 && !deck.ready)
            verify(deck.isFollowing && deck.nextPiece != old && deck.direction == mix && store.memory.notes.isEmpty)
            try await until { FlashClient.lastCaption.contains("single soft, low chord") }
            verify(FlashClient.lastLyrics.isEmpty && FlashClient.controls?.beats == 3 && FlashClient.controls?.key == "D minor")
            verify(FlashClient.lastPlan == deck.nextPiece.flashPrompt().planCaption)
            verify(FlashClient.lastPlan?.contains("single soft, low chord") == true)
            FlashClient.deliveries = [16880]
            try await until { deck.ready }
            let louder = "伴奏再明显一点"
            deck.update(deck.flashRevision(louder), note: louder)
            verify(deck.direction.backingLevel == .firm && deck.bufferedSeconds == 0 && store.memory.notes.isEmpty)
            try await until { FlashClient.lastCaption.contains("fuller, distinctly audible") }
            func apply(_ text: String, _ bpm: Int) {
                deck.update(deck.flashRevision(text), note: text)
                verify(deck.direction.targetBPM == bpm && deck.nextPiece.flashPrompt().bpm == bpm)
                verify(deck.piece == playing && deck.playing && deck.gapCount == 0)
            }
            apply("吉他轻一点，钢琴明显一些", 72)
            verify(deck.direction.leadLevel == .soft && store.memory.notes.isEmpty)
            verify(deck.nextPiece.flashPrompt().lyrics.isEmpty)
            apply("钢琴再柔和一点", 72)
            verify(deck.nextPiece.flashPrompt().caption.contains("single soft, low chord"))
            verify(store.memory.notes.isEmpty)
            apply("再慢一点", 66)
            apply("a little slower", 60)
            let count = store.memory.notes.count
            apply(slower, 66)
            verify(store.memory.notes.count == count && deck.direction.backingLevel == nil)
            apply("like this one, softer accompaniment", 72)
            verify(deck.direction == mix && !deck.nextPiece.flashPrompt().caption.contains("校园"))
            try await until { deck.ready }
            verify(deck.bufferedSeconds == 16 && deck.nextPiece.direction == mix)
            let next = deck.nextPiece
            deck.advance()
            verify(deck.piece == next && deck.playing && deck.gapCount == 0)
            store.memory.clear()
            verify(deck.direction == Direction() && deck.revisionIssue(note) != nil && !deck.isFollowing)
            verify(deck.piece == next && deck.playing && !store.memory.hasMemory)
            print("PASS playing reference, private history boundary, pending request, real caption controls, softer, louder and exact queue reuse; LIVE", live)
        }
    }

    @MainActor static func checkPerformanceChoices(_ root: URL) async throws {
        let tags: Set<MusicTrait> = [.metal, .instrumental, .brisk]
        let mild = Direction().adjustFlash("记住重金属，纯音乐，力度收一点，140 BPM")
        let bold = Direction().adjustFlash("记住重金属，纯音乐，力度更强，140 BPM")
        let now = Calendar.current.date(from: DateComponents(year:2026,month:9,day:8,hour:14))!
        for live in [false,true] {
            for scenario in ["learned", "declared", "ignored", "only", "override"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "dynamics-\(scenario)-\(live)")
                if ["learned","ignored"].contains(scenario) {
                    for i in 0..<3 {
                        let day = now.addingTimeInterval(-Double(3-i)*86400)
                        let m = ListeningMemory(root: dir, now: { day })
                        let id = "choice-\(i)"
                        m.rememberCached(id, traits: tags, direction: mild)
                        if i == 1 { m.record(.replay, key:id, traits:tags) }
                        else { m.setLiked(true, key:id, traits:tags) }
                    }
                } else {
                    let m = ListeningMemory(root: dir, now: { now })
                    verify(m.addNote("记住重金属，纯音乐，力度收一点，140 BPM") != nil)
                }
                let store = GeneratorStore(root:dir, now:{now})
                if scenario == "ignored" {
                    guard let hint = store.memory.learnedPerformance else {verify(false);return}
                    store.memory.setCorrected(true,performance:hint.style)
                }
                let shelf = FlashShelf(root:dir,minimumFreeBytes:.max)
                let deck = Deck(shelf:shelf)
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                let samples = [FlashClient.silent(13231), FlashClient.silent(12641)]
                let keys = samples.map(ListeningMemory.recordingKey)
                for (i, d) in [bold,mild].enumerated() {
                    store.memory.rememberCached(keys[i],traits:tags,direction:d)
                }
                let stock = scenario == "only" ? [samples[0]] : samples
                deck.start(store, live:live, saved:stock)
                if scenario == "only" {
                    try await until { FlashClient.active == 1 }
                    verify(deck.waiting && !deck.ready && deck.bufferedSeconds == 0)
                    verify(FlashClient.lastCaption.contains("Melodic heavy metal with restrained dynamics"))
                    continue
                }
                let expected = scenario == "ignored" ? 0 : 1
                verify(deck.currentKeyForCheck == keys[expected] && deck.playing)
                if scenario == "declared" || scenario == "override" {
                    verify(!deck.ready && deck.bufferedSeconds == 0)
                } else {
                    // An inference changes order only, never eligibility.
                    verify(deck.ready && deck.bufferedSeconds == (expected == 0 ? 12 : 13))
                }
                if scenario == "override" {
                    let current = deck.recordingForCheck
                    let count = FlashClient.calls
                    let text = "今晚重金属，力度更强，纯音乐，140 BPM"
                    deck.update(deck.flashRevision(text),note:text)
                    try await until { FlashClient.active == 1 && FlashClient.calls > count }
                    verify(FlashClient.lastCaption.contains("Intensify the energy"))
                    verify(deck.recordingForCheck === current && deck.playing && deck.pendingChange)
                    verify(store.memory.declaredSettings.intensity == .contained && store.memory.notes.count == 1)
                } else {
                    deck.follow(deck.piece)
                    verify(deck.direction.intensity == (expected == 0 ? .pushed : .contained))
                    verify(deck.nextPiece.flashPrompt().bpm == 140)
                }
            }
        }
        print("PASS learned performance only ranks, declared performance gates, correction, follow and private override.")
    }

    // A soft correction can change a pending arrangement without banning the
    // old stock. Exercise a live ticket, a borrowed edit and its one-song return.
    @MainActor static func checkSpokenBand(_ root: URL) async throws {
        for live in [false, true] {
            for (name, words) in [("rock","我说的是摇滚，不是民谣"), ("drive","再猛一点"),
                                  ("metal","不是摇滚，是重金属"), ("hold","还不够躁，再猛一点")] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "speech-\(live)-\(name)")
                let store = GeneratorStore(root: dir)
                guard let pref = store.memory.addNote("记住我喜欢民谣，舒缓一点，钢琴多一点，纯音乐")
                    else { verify(false); return }
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                let opening = FlashClient.silent(18733)
                let key = ListeningMemory.recordingKey(opening)
                store.memory.rememberCached(key, traits: [.folk,.calm,.piano,.instrumental])
                deck.start(store, live: live, saved: [opening])
                try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("民谣") }
                FlashClient.deliveries = [13827]
                try await until { deck.ready }
                let player = deck.recordingForCheck
                let current = deck.piece
                if name == "hold" {
                    let setup = "今晚重金属，纯音乐，力度收一点，118 BPM"
                    deck.update(deck.flashRevision(setup), note: setup)
                    try await until { FlashClient.lastCaption.contains("restrained dynamics") }
                }
                let count = FlashClient.calls
                guard let edit = deck.editorRevision(words, useGenerator: true, temporary: false, sessionOnly: true)
                    else { verify(false); return }
                verify(deck.playing && deck.piece == current && deck.recordingForCheck === player)
                deck.update(edit, note: words)
                try await until { FlashClient.calls > count && FlashClient.active == 1 }
                let prompt = FlashClient.lastCaption
                verify(prompt.contains(name == "metal" || name == "hold" ? "Heavy metal." : "hard rock."))
                verify(!prompt.contains("民谣") && !prompt.contains("gentle variation") && !prompt.contains("restrained"))
                if name == "hold" { verify(prompt.contains("Intensify") && deck.direction.targetBPM == 118) }
                verify(deck.pendingChange && !deck.ready && deck.bufferedSeconds == 0 && deck.playing)
                verify(deck.recordingForCheck === player && deck.direction.sessionOnly && store.memory.notes.map(\.id) == [pref])
                let delivery = FlashClient.silent(14091)
                FlashClient.deliveries = [14091]
                try await until { deck.ready }
                deck.seek(0.999)
                try await until { deck.tick(); return deck.piece != current }
                verify(deck.playing && !deck.pendingChange && !deck.playingEditBuffer && deck.gapCount == 0)
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(delivery))
                verify(store.memory.notes.map(\.id) == [pref] && store.memory.declaredTraits.contains(.folk))
            }
        }
        print("PASS spoken corrections keep current WAV, displace stale folk, honor queued metal tempo and preserve prior notes.")
    }

    @MainActor static func checkWithdrawnBandChoice(_ root: URL) async throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        for live in [false, true] {
            for kind in ["soft", "metal", "extraVote", "replay", "explicit"] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "withdraw-\(live)-\(kind)")
                let metal = kind != "soft"
                let cue = metal ? "重金属，力度收一点，纯音乐，140 BPM" : "软摇滚，纯音乐，116 BPM"
                let tags: Set<MusicTrait> = metal ? [.metal, .brisk, .instrumental] : [.rock, .instrumental]
                let recipe = Direction().adjustFlash("记住" + cue)
                let count = kind == "extraVote" ? 4 : 3
                for i in 0..<count {
                    let date = now.addingTimeInterval(-Double(count - i) * 86400)
                    let memory = ListeningMemory(root: folder, now: { date })
                    let key = "choice-\(i)"
                    memory.rememberCached(key, traits: tags, direction: recipe)
                    if i != 1 { memory.setLiked(true, key: key, traits: tags) }
                    if i == 1 || (i == 2 && kind == "replay") { memory.record(.replay, key: key, traits: tags) }
                }
                let store = GeneratorStore(root: folder, now: { now })
                let m = store.memory
                let opening = FlashClient.silent(23417)
                m.rememberCached(ListeningMemory.recordingKey(opening), traits: tags, direction: recipe)
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.setFirstTakeForCheck(2)
                deck.start(store, live: live, saved: [opening])
                try await until { FlashClient.active == 1 }
                let before = deck.recordingForCheck
                let n = FlashClient.calls
                let edit = kind == "explicit" ? cue : "再慢一点"
                deck.update(deck.flashRevision(edit), note: edit)
                try await until { FlashClient.calls > n && FlashClient.active == 1 }
                let call = FlashClient.calls
                let tap = FlashClient.lastCaption
                let bpm = kind == "explicit" ? 140 : metal ? 134 : 110
                let old = metal ? "Melodic heavy metal" : "Soft rock."
                verify(tap.contains(old) && tap.contains("\(bpm) BPM"))
                m.setLiked(false, key: "choice-2", traits: [])
                let stillSupported = kind == "extraVote" || kind == "replay"
                verify((metal ? m.learnedPerformance != nil : m.learnedBand != nil) == stillSupported)
                if stillSupported || kind == "explicit" {
                    try await Task.sleep(for: .milliseconds(90))
                    verify(FlashClient.calls == call && FlashClient.lastCaption == tap)
                } else {
                    try await until { FlashClient.calls > call && FlashClient.active == 1 }
                    verify(FlashClient.calls == call + 1 && !FlashClient.lastCaption.contains(old))
                }
                verify(deck.recordingForCheck === before && deck.playing && !deck.waiting)
                verify(FlashClient.lastCaption.contains("\(bpm) BPM"))
            }
        }
        print("PASS withdrawn band votes re-evaluate only unsupported guesses, preserving tempo and deliberate choices.")
    }

    @MainActor static func checkDrainedMaster(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = []
        FlashClient.receive = nil
        defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
        deck.start(store, live: true)
        try await until { FlashClient.active == 1 && FlashClient.receive != nil }
        guard let feed = FlashClient.receive else { verify(false); return }
        await feed(0, Data(count: 240000 * 8), true)
        try await until { deck.previewing && deck.playing }
        let first = deck.piece
        let key = ListeningMemory.recordingKey(FlashClient.silent(5000))
        try await until { deck.tick(); return deck.waiting && !deck.playing }
        let gaps = deck.gapCount, waits = deck.timing.waitCount
        verify(!store.memory.recentlyHeardKeys.contains(key) && store.recent.items.isEmpty)
        FlashClient.deliveries = [5000]
        try await until { !deck.previewing && deck.currentKeyForCheck == key }
        verify(deck.waiting && deck.gapCount == gaps && deck.timing.waitCount == waits)
        verify(store.memory.recentlyHeardKeys.contains(key))
        verify(store.recent.items.map(\.key) == [key] && deck.history == [first])
        FlashClient.deliveries = [16000]
        try await until { deck.playing && deck.piece != first }
        let playing = deck.recordingForCheck
        verify(deck.canCorrectPrevious)
        deck.reportAudioIssue(for: deck.piece.id, previous: true)
        verify(!deck.canCorrectPrevious && deck.recordingForCheck === playing && deck.playing)
        verify(!ListeningMemory(root: root).recentlyHeardKeys.contains(key))
        print("PASS late master after full preview drain: one completion, one wait, a recent track and reversible feedback.")
    }

    @MainActor static func checkPendingBandCorrection(_ root: URL) async throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        for live in [false, true] {
            for metal in [false, true] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "pending-\(live)-\(metal)")
                let cue = metal ? "记住重金属，力度收一点，纯音乐，140 BPM" : "记住软摇滚，纯音乐，116 BPM"
                let tags: Set<MusicTrait> = metal ? [.metal, .instrumental, .brisk] : [.rock, .instrumental]
                let recipe = Direction().adjustFlash(cue)
                for i in 0..<3 {
                    let date = now.addingTimeInterval(-Double(3 - i) * 86400)
                    let m = ListeningMemory(root: folder, now: { date })
                    let key = "prior-\(i)"
                    m.rememberCached(key, traits: tags, direction: recipe)
                    if i == 1 { m.record(.replay, key: key, traits: tags) }
                    else { m.setLiked(true, key: key, traits: tags) }
                }
                let store = GeneratorStore(root: folder, now: { now })
                let memory = store.memory
                let style = memory.learnedPerformance?.style
                verify(metal ? style?.intensity == .contained : memory.learnedBand?.color == .soft)
                @MainActor func ignore(_ value: Bool) {
                    if let style { memory.setCorrected(value, performance: style) }
                    else { memory.setCorrected(value, bandColor: .soft) }
                }
                @MainActor func inferred() -> Bool {
                    FlashClient.lastCaption.contains(metal ? "Melodic heavy metal" : "Soft rock.")
                }
                FlashClient.deliveries = []
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.setFirstTakeForCheck(2)
                let opening = FlashClient.silent(23417)
                memory.rememberCached(ListeningMemory.recordingKey(opening), traits: tags, direction: recipe)
                deck.start(store, live: live, saved: [opening])
                if live && !metal {
                    // A 3s prefix has already allowed a 2s WAV to start.
                    // Deliver the whole file before the adjoining WAV ends.
                    try await until { FlashClient.active == 1 }
                    let slow = "再慢一点"
                    let prior = FlashClient.calls
                    deck.update(deck.flashRevision(slow), note: slow)
                    try await until { FlashClient.calls > prior && inferred() }
                    deck.advance()
                    verify(deck.buffering)
                    FlashClient.receive = nil
                    FlashClient.deliveries = [2000]
                    try await until { deck.buffered == 1 && FlashClient.active == 1 && FlashClient.receive != nil }
                    guard let feed = FlashClient.receive else { verify(false); return }
                    await feed(0, Data(count: 3 * 48_000 * 8), true)
                    verify(deck.playing && !deck.previewing && deck.buffered == 0)
                    let short = deck.piece
                    let waits = deck.timing.waitCount
                    let calls = FlashClient.calls
                    ignore(true)
                    FlashClient.deliveries = [12101]
                    try await until { deck.ready }
                    verify(deck.piece == short && deck.playing && FlashClient.calls == calls)
                    try await until { deck.tick(); return deck.piece != short && FlashClient.active == 1 }
                    verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(12101)))
                    verify(deck.playing && !deck.waiting && deck.timing.waitCount == waits)
                    verify(deck.direction.targetBPM == 110 && !inferred())
                    print("PASS correction at admitted PCM + early master handoff, no second wait.")
                    continue
                }
                let player = deck.recordingForCheck
                let first = deck.piece
                try await until { FlashClient.active == 1 && inferred() }
                let calls = FlashClient.calls
                guard let old = FlashClient.receive else { verify(false); return }
                verify(deck.resumeBuffer == 0)
                if live {
                    await old(0, Data(count: 5 * 48_000 * 8), true)
                    verify(deck.resumeBuffer == 5)
                }
                ignore(true)
                try await until { FlashClient.calls > calls && FlashClient.active == 1 && !inferred() }
                verify(deck.resumeBuffer == 0 && FlashClient.calls == calls + 1)
                await old(0, Data(count: 5 * 48_000 * 8), true)
                await old(240000, Data(count: 5 * 48_000 * 8), true)
                verify(deck.resumeBuffer == 0 && !deck.previewing)
                let slow = "再慢一点"
                let bpm = metal ? 134 : 110
                deck.update(deck.flashRevision(slow), note: slow)
                try await until { FlashClient.lastCaption.contains("\(bpm) BPM") && FlashClient.active == 1 }
                verify(!inferred() && deck.direction.targetBPM == bpm)
                ignore(false)
                try await until { inferred() && FlashClient.active == 1 }
                verify(deck.direction.targetBPM == bpm && deck.nextPiece.flashPrompt().bpm == bpm)
                let once = "只改下一首，爵士，90 BPM，之后照旧"
                guard let edit = deck.editorRevision(once, useGenerator: true, temporary: false, sessionOnly: false)
                    else { verify(false); return }
                deck.update(edit, note: once)
                try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("90 BPM") }
                let count = FlashClient.calls
                ignore(true)
                verify(deck.playing && !deck.waiting && deck.piece == first && deck.recordingForCheck === player)
                verify(deck.onlyNextTrack && deck.direction.targetBPM == 90)
                FlashClient.deliveries = [12707]
                try await until { deck.ready }
                verify(deck.nextPiece.flashPrompt().bpm == 90 && FlashClient.calls <= count + (live ? 1 : 0))
                deck.seek(0.999)
                try await until { deck.tick(); return deck.piece != first && FlashClient.active == 1 }
                verify(deck.playing && deck.piece.direction.sessionOnly && deck.piece.flashPrompt().bpm == 90)
                verify(!deck.onlyNextTrack && !inferred() && deck.direction.targetBPM == bpm)
                verify(deck.nextPiece.flashPrompt().bpm == bpm && deck.gapCount == 0 && memory.likedCount == 2)
            }
        }
        print("PASS pending band correction, stale preview, anchored tempo, temporary take and return in ordinary and LIVE.")
    }

    @MainActor static func checkLearnedBand(_ root: URL) async throws {
        let tags: Set<MusicTrait> = [.rock, .instrumental]
        let soft = Direction().adjustFlash("软摇滚，纯音乐，116 BPM")
        let hard = Direction().adjustFlash("硬摇滚，纯音乐，116 BPM")
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 12))!
        func seed(_ folder: URL) {
            // Three different takes on two listening days. Neither a
            // catalog row nor the replay of a liked take is an extra song.
            for i in 0..<3 {
                let date = now.addingTimeInterval(i < 2 ? -172_800 : -86_400)
                let memory = ListeningMemory(root: folder, now: { date })
                let key = ListeningMemory.recordingKey(Data("soft-choice-\(i)".utf8))
                memory.rememberCached(key, traits: tags, direction: soft)
                memory.setLiked(true, key: key, traits: tags)
                if i == 0 { memory.record(.replay, key: key, traits: tags) }
                if i < 2 { verify(memory.learnedBand == nil) }
            }
        }
        for live in [false, true] {
            for corrected in [false, true] {
                let folder = root.appending(path: "stock-\(live)-\(corrected)")
                seed(folder)
                let choices = ListeningMemory(root: folder, now: { now })
                verify(choices.learnedBand?.color == .soft && choices.notes.isEmpty)
                if corrected { choices.setCorrected(true, bandColor: .soft) }
                let store = GeneratorStore(root: folder, now: { now })
                store.client = nil
                store.warming = true
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close() }
                let clips = [8101, 8123, 8149, 8177].map(FlashClient.silent)
                let keys = clips.map(ListeningMemory.recordingKey)
                for i in clips.indices {
                    store.memory.rememberCached(keys[i], traits: tags, direction: i.isMultiple(of: 2) ? hard : soft)
                }
                verify((store.memory.learnedBand?.color == .soft) == !corrected)
                verify(store.memory.likedCount == 3 && store.memory.declaredSettings.bandColor == nil)
                deck.start(store, live: live, saved: clips)
                // Identical broad tags and tempo. Prefer soft rock only
                // while the inference stands, without rejecting hard stock.
                let path = corrected ? [0, 1] : [1, 3, 0]
                for (step, i) in path.enumerated() {
                    if step > 0 {
                        verify(deck.ready)
                        let previous = deck.piece
                        deck.seek(0.999)
                        try await until { deck.tick(); return deck.piece != previous || deck.waiting }
                    }
                    verify(deck.playing && !deck.waiting && deck.currentKeyForCheck == keys[i])
                }
                if corrected {
                    // Rejecting a guess must not prevent following an
                    // actual soft-rock recording, or create a declaration.
                    let current = deck.piece
                    deck.follow(current)
                    verify(deck.piece == current && deck.playing && deck.isFollowing)
                    verify(Piece.namedBandColor(in: deck.direction.request) == .soft)
                    verify(deck.nextPiece.flashPrompt().caption.contains("Soft rock."))
                    verify(store.memory.notes.isEmpty && store.memory.learnedBand == nil)
                }
            }
            for (folk, pushFirst) in [(false, false), (false, true), (true, false)] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "render-\(live)-\(folk)-\(pushFirst)")
                if !folk { seed(folder) }
                let store = GeneratorStore(root: folder, now: { now })
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.setFirstTakeForCheck(6)
                if folk {
                    let data = FlashClient.silent(9187)
                    store.memory.rememberCached(ListeningMemory.recordingKey(data), traits: tags.union([.folk]),
                        direction: Direction().adjustFlash("民谣摇滚，纯音乐，116 BPM"))
                    deck.start(store, live: live, saved: [data])
                } else {
                    deck.start(store, live: live)
                    try await until { FlashClient.active == 1 }
                    verify(FlashClient.lastCaption.contains("Soft rock.") && !FlashClient.lastCaption.contains("High-energy hard rock."))
                    FlashClient.deliveries = [9143]
                }
                try await until { deck.playing && deck.hasOutput }
                let current = deck.piece
                if pushFirst {
                    let before = FlashClient.calls
                    let player = deck.recordingForCheck
                    let push = "躁一点"
                    deck.update(deck.flashRevision(push), note: push)
                    try await until { FlashClient.calls > before && FlashClient.active == 1 }
                    verify(deck.recordingForCheck === player && deck.piece == current && deck.playing)
                    verify(FlashClient.lastCaption.contains("Soft rock.") && FlashClient.lastCaption.contains("Intensify"))
                    verify(!FlashClient.lastCaption.contains("restrained") && deck.pendingChange)
                    verify(store.memory.learnedBand?.color == .soft && store.memory.notes.isEmpty)
                }
                let line = folk ? "别那么躁，速度别变" : "今晚硬摇滚，纯音乐"
                let count = FlashClient.calls
                let edit = deck.flashRevision(line)
                verify(deck.piece == current && deck.playing)
                deck.update(edit, note: line)
                try await until { FlashClient.calls > count && FlashClient.active == 1 }
                verify(deck.piece == current && deck.playing && deck.pendingChange)
                if folk {
                    verify(Piece.namedBandColor(in: deck.direction.request) == .folk)
                    verify(deck.direction.intensity == .contained && deck.nextPiece.flashPrompt().bpm == 116)
                    verify(FlashClient.lastCaption.contains("Folk rock.") && FlashClient.lastCaption.contains("restrained attacks"))
                } else {
                    verify(FlashClient.lastCaption.contains("High-energy hard rock.") && !FlashClient.lastCaption.contains("Soft rock."))
                    verify(deck.direction.sessionOnly && store.memory.learnedBand?.color == .soft)
                }
                verify(store.memory.notes.isEmpty)
            }
        }
        print("PASS ordinary and LIVE learned band openings, warm stock, fallback, correction, follow, temporary override and folk dynamics.")
        // A user-directed local take never enters the automatic opening
        // catalog. A third vote must come from the actual audio playing.
        for temporary in [false, true] {
            try await until { FlashClient.active == 0 }
            let folder = root.appending(path: "direct-band-\(temporary)")
            let prior = ListeningMemory(root: folder, now: { now.addingTimeInterval(-86_400) })
            for key in ["earlier-a", "earlier-b"] {
                prior.rememberCached(key, traits: tags, direction: soft)
                prior.setLiked(true, key: key, traits: tags)
            }
            let store = GeneratorStore(root: folder, now: { now })
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: true)
            let request = temporary ? "今晚软摇滚，纯音乐" : "软摇滚，纯音乐"
            deck.update(deck.flashRevision(request), note: request)
            try await until { FlashClient.lastCaption.contains("Soft rock.") && FlashClient.active == 1 }
            FlashClient.deliveries = [15793]
            try await until { deck.playing && deck.hasOutput && !deck.pendingChange }
            let current = deck.piece
            let key = ListeningMemory.recordingKey(FlashClient.silent(15793))
            verify(deck.currentKeyForCheck == key && store.memory.cachedControls(for: key) == nil)
            verify(current.direction.sessionOnly == temporary && store.memory.learnedBand == nil)
            // Queue the opposite style, then heart the song still audible.
            let edit = "今晚硬摇滚，纯音乐"
            deck.update(deck.flashRevision(edit), note: edit)
            try await until { deck.pendingChange && FlashClient.lastCaption.contains("hard rock.") }
            deck.like(current)
            verify(deck.isFavorite(current) && deck.piece == current && deck.playing)
            let cold = ListeningMemory(root: folder, now: { now })
            if temporary {
                verify(cold.learnedBand == nil && cold.likedCount == 2 && cold.knownBandStyle(for: key) == nil)
                verify(store.recent.items.allSatisfy { $0.key != key })
            } else {
                verify(cold.learnedBand?.color == .soft && cold.likedCount == 3)
                verify(store.recent.items.first(where: { $0.key == key })?.bandStyle?.color == .soft)
                store.memory.setCorrected(true, bandColor: .soft)
                verify(deck.playing && deck.piece == current && deck.pendingChange)
                store.memory.setCorrected(false, bandColor: .soft)
                deck.like(current)
                verify(store.memory.learnedBand == nil && store.memory.likedCount == 2)
            }
        }
        print("PASS band feedback stays attached to the audible custom take and never follows a queued or private request.")
    }

    @MainActor static func checkLearnedRoleStock(_ root: URL) async throws {
        let tags: Set<MusicTrait> = [.guitar, .instrumental]
        let lead = Direction().adjustFlash("吉他主奏，纯音乐")
        let backing = Direction().adjustFlash("吉他伴奏，纯音乐")
        let role = InstrumentPart.Role(lead)!
        // With no producer available, a soft preference must never empty the queue.
        let cases = [([backing, lead], [1, 0]), ([lead, backing, lead], [0, 2, 1]),
                     ([lead, lead, lead, lead, backing, lead], [0, 1, 2, 3, 4])]
        for live in [false, true] {
            for (stock, path) in cases {
                let folder = root.appending(path: "roles-\(live)-\(stock.count)")
                for i in 0..<3 {
                    let date = Date().addingTimeInterval(Double(i - 3) * 86_400)
                    let memory = ListeningMemory(root: folder, now: { date })
                    memory.setLiked(true, key: "role-vote-\(i)", traits: tags, instrumentRole: role)
                }
                let store = GeneratorStore(root: folder)
                store.client = nil
                store.warming = true
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close() }
                let saved = stock.indices.map { FlashClient.silent(12_512 + $0 * 163) }
                let keys = saved.map(ListeningMemory.recordingKey)
                for i in stock.indices {
                    store.memory.rememberCached(keys[i], traits: tags, direction: stock[i])
                }
                verify(store.memory.learnedInstrumentRole?.role == role)
                deck.setFirstTakeForCheck(6)
                deck.start(store, live: live, saved: saved)
                for (step, index) in path.enumerated() {
                    if step > 0 {
                        verify(deck.ready)
                        let next = deck.nextPiece
                        deck.seek(1)
                        try await until { deck.tick(); return deck.piece == next || deck.waiting }
                    }
                    verify(deck.playing && !deck.waiting && deck.currentKeyForCheck == keys[index])
                }
            }
        }
        print("PASS regular and LIVE learned roles, cold start, warm handoff, fallback and fifth-track exploration.")
    }

    @MainActor static func checkTempoStock(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let folder = root.appending(path: "tempo-stock-\(live)")
            let tags: Set<MusicTrait> = [.instrumental, .piano]
            for (index, tempo) in [86, 88, 90].enumerated() {
                let date = Date().addingTimeInterval(Double(index - 3) * 86_400)
                let memory = ListeningMemory(root: folder, now: { date })
                memory.setLiked(true, key: "tempo-vote-\(index)", traits: tags, bpm: tempo)
            }
            let store = GeneratorStore(root: folder)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            let saved = [9831, 9977, 9984].map(FlashClient.silent)
            let keys = saved.map(ListeningMemory.recordingKey)
            for (i, bpm) in [74, 87, 81].enumerated() {
                store.memory.rememberCached(keys[i], traits: tags, direction: Direction(targetBPM: bpm))
            }
            verify(store.memory.inferredTempo?.bpm == 88)
            verify(store.memory.preferredOpeningKeys.contains(keys[1]))
            verify(!store.memory.preferredOpeningKeys.contains(keys[0]))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: live, saved: saved)
            try await until { FlashClient.active == 1 }
            verify(deck.currentKeyForCheck == keys[1] && deck.playing)
            let calls = FlashClient.calls
            let first = deck.piece
            verify(deck.flashRevision("再慢一点").targetBPM == 81)
            verify(deck.flashRevision("像这首一样，再快一点").targetBPM == 93)
            store.memory.setLearnsTempo(false)
            store.memory.resetTempoEvidence()
            verify(FlashClient.calls == calls && deck.piece == first && deck.playing)
            verify(deck.flashRevision("再慢一点").targetBPM == 81)
        }
        try await until { FlashClient.active == 0 }
        print("PASS learned tempo shortlist, actual cached BPM anchor, independent reset and uninterrupted playback.")
    }

    @MainActor static func checkTempoAnchor(_ root: URL) async throws {
        try await checkTempoStock(root)
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let preference = store.memory.addNote("记住我喜欢纯音乐")!
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = [14000, 16000]
        defer { deck.close(); FlashClient.deliveries = nil }
        deck.start(store, live: true)
        try await until { deck.playing && deck.ready }
        deck.advance()
        let playing = deck.piece
        let bpm = playing.flashPrompt().bpm
        // The second automatic take is slower than even one step down from
        // the fallback tempo. Losing this anchor would reverse the request.
        verify(bpm < Direction().bpm - 6)
        func verifyTempo(_ target: Int) {
            verify(deck.playing && deck.piece == playing)
            verify(deck.direction.targetBPM == target && deck.nextPiece.flashPrompt().bpm == target)
        }
        let slower = "再慢一点"
        let change = "换个风格，慢一点"
        for text in ["记住我喜欢男声，今晚再慢一点", "下一首慢一点但记住我喜欢男声"] {
            let preview = deck.flashRevision(text)
            verify(preview.targetBPM == bpm - 6 && preview.request.contains("男声"))
            deck.update(preview, note: text)
            verifyTempo(bpm - 6)
            guard let saved = store.memory.notes.first, saved.text == "记住我喜欢男声" else {
                verify(false); return
            }
            store.memory.forget(saved.id)
            verifyTempo(bpm - 6)
            verify(deck.direction.sessionOnly && !deck.direction.request.contains("男声"))
            deck.update(Direction())
        }
        deck.update(deck.flashRevision(change), note: change)
        verifyTempo(bpm - 6)
        store.memory.setEnabled(false)
        verifyTempo(bpm - 6)
        store.memory.setEnabled(true)
        verifyTempo(bpm - 6)
        deck.update(Direction())
        deck.update(deck.flashRevision(slower), note: slower)
        verifyTempo(bpm - 6)
        store.memory.setEnabled(false)
        verifyTempo(bpm - 6)
        verify(!deck.direction.request.contains("纯音乐"))
        store.memory.setEnabled(true)
        verifyTempo(bpm - 6)
        deck.update(deck.flashRevision(slower), note: slower)
        store.memory.forget(preference)
        verifyTempo(bpm - 12)
        verify(!deck.direction.request.contains("纯音乐"))

        deck.update(Direction())
        let count = store.memory.notes.count
        let faster = "再快一点"
        deck.update(deck.flashRevision(faster, temporary: true), note: faster, temporary: true)
        store.memory.setEnabled(false)
        verifyTempo(bpm + 6)
        verify(deck.direction.sessionOnly && store.memory.notes.count == count)
        print("PASS relative tempo keeps the original take across memory pause, resume, forget and private edits.")
    }

    @MainActor static func checkReplayStock(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let folder = root.appending(path: live ? "reserve" : "queue")
            let store = GeneratorStore(root: folder)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            let audio = FlashClient.silent(7000)
            let key = ListeningMemory.recordingKey(audio)
            try store.memory.library.add(key: key, title: "收藏原曲", viaFlash: true, data: audio)
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: true, saved: [FlashClient.silent(9000), audio])
            // Leaving LIVE promotes the cached copy to the regular queue.
            if !live { deck.setLive(false) }
            verify(live ? deck.backupCount == 1 : deck.buffered == 1)
            let favorite = deck.favorites[0]
            verify(!deck.isCurrent(favorite) && deck.bufferedSeconds == 7)
            deck.replay(favorite)
            verify(deck.isCurrent(favorite) && deck.playing && deck.isFavorite)
            verify(!deck.ready && deck.backupCount == 0 && deck.bufferedSeconds == 0)
            deck.advance()
            verify(deck.waiting && deck.buffering == live && !deck.repeating && deck.fallbackCount == 0)
            FlashClient.deliveries = [6000]
            try await until { deck.playing && !deck.waiting && !deck.isCurrent(favorite) }
            verify(deck.isFavorite(favorite) && deck.fallbackCount == 0)
        }
        try await until { FlashClient.active == 0 }
        print("PASS local replay consumes the pending queue or reserve copy and skip waits for a fresh song.")
    }

    @MainActor static func checkSlowProducer(_ root: URL) async throws {
        let store = GeneratorStore(root: root)
        var clock = 0.0
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max), uptime: { clock })
        FlashClient.deliveries = []
        defer { deck.close(); FlashClient.deliveries = nil }
        let before = FlashClient.calls
        deck.start(store, live: true, saved: [FlashClient.silent(6000)])
        try await until { FlashClient.calls == before + 1 }
        let first = deck.piece
        deck.seek(0.84)
        deck.tick()
        try await Task.sleep(for: .milliseconds(220))
        deck.tick()
        verify(deck.progress > 0.85 && deck.piece == first && !deck.waiting && deck.playing)
        try await until { deck.buffering }
        verify(deck.playbackRequested && !deck.playing && !deck.hasOutput && deck.progress == 1)
        verify(deck.gapCount == 1 && deck.fallbackCount == 0 && !deck.canPrepareAhead)
        clock += 3
        verify(deck.liveWaits.total == 3 && deck.liveWaits.longest == 3)
        for _ in 0..<8 { deck.tick(); deck.advance(); deck.seek(0.3) }
        verify(deck.gapCount == 1 && deck.history == [first] && FlashClient.calls == before + 1)
        // Neither the finished song nor the same 3 s recording twice counts.
        FlashClient.deliveries = [6000, 3000, 3000]
        try await until { deck.bufferedSeconds == 3 && FlashClient.calls >= before + 4 }
        verify(deck.buffering && !deck.playing && deck.history == [first])
        FlashClient.deliveries = [1000]
        try await until { deck.bufferedSeconds == 4 }
        verify(deck.buffering && !deck.hasOutput)
        FlashClient.deliveries = [-1000]
        try await until { deck.playing && deck.hasOutput && deck.piece != first }
        verify(!deck.waiting && !deck.repeating && deck.bufferedSeconds == 2)
        try await until { FlashClient.active == 1 && FlashClient.calls == before + 6 }
        deck.advance()
        deck.advance()
        deck.advance()
        verify(deck.buffering && deck.bufferedSeconds == 0)
        let attempts = FlashClient.calls
        FlashClient.deliveries = [4999]
        try await until { FlashClient.calls == attempts + 1 }
        verify(deck.buffering && deck.bufferedSeconds == 4 && !deck.playing)
        clock += 5
        deck.toggle()
        clock += 30
        verify(deck.liveWaits.total == 8 && deck.liveWaits.longest == 5)
        FlashClient.deliveries = [5500]
        try await until { deck.bufferedSeconds == 10 }
        verify(!deck.playbackRequested && !deck.hasOutput && !deck.playing)
        deck.toggle()
        verify(deck.hasOutput && deck.playing && !deck.buffering)
        verify(deck.liveWaits.total == 8)
        deck.advance()
        deck.advance()
        verify(deck.buffering && !deck.hasOutput)
        FlashClient.deliveries = [2400]
        try await until { deck.bufferedSeconds == 2 && FlashClient.active == 1 }
        let inFlight = FlashClient.calls
        deck.setLive(false)
        verify(deck.hasOutput && deck.playing && !deck.waiting && !deck.repeating)
        try await Task.sleep(for: .milliseconds(100))
        verify(FlashClient.calls == inFlight && FlashClient.active == 1)
        deck.advance()
        verify(deck.waiting)
        deck.setLive(true)
        verify(deck.buffering && !deck.hasOutput)
        FlashClient.deliveries = [5700]
        try await until { deck.hasOutput && deck.playing && !deck.waiting }
        deck.advance()
        verify(deck.buffering && !deck.hasOutput)
        deck.replay(first)
        verify(deck.playing && !deck.waiting && deck.piece == first)
        deck.advance()
        verify(deck.buffering)
        deck.close()
        try await until { FlashClient.active == 0 }
        verify(!deck.waiting && !deck.hasOutput && !deck.generating)
        verify(deck.liveWaits.total == 0 && deck.timing.waitCount == 0)
        print("PASS real end, one producer, distinct 5 s supply, 4.999 s hold, manual pause, LIVE exit, replay and close")
    }

    @MainActor static func checkLocalStock(_ root: URL) async throws {
        var testTiming = LiveTiming()
        testTiming.generated(seconds: 24, elapsed: 54.67)
        verify(testTiming.secondsPerMinute == nil)
        testTiming.generated(seconds: 24, elapsed: 50.55)
        verify(testTiming.secondsPerMinute == 27)
        for _ in 0..<5 { testTiming.generated(seconds: 60, elapsed: 90) }
        verify(testTiming.secondsPerMinute == 40)
        let store = GeneratorStore(root: root)
        let shelf = FlashShelf(root: root, minimumFreeBytes: 0)
        let deck = Deck(shelf: shelf)
        defer { deck.close(); FlashClient.deliveries = nil }
        let first = "这次只要钢琴"
        let a = Direction().adjustFlash(first)
        let b = Direction().adjustFlash("今天只想听吉他")
        FlashClient.delay = 15
        FlashClient.deliveries = []
        deck.start(store, live: true, saved: [FlashClient.silent(30000)])
        let intro = deck.piece
        deck.update(a, note: first)
        let completed = FlashClient.completed
        FlashClient.deliveries = Array(6001...6008)
        try await until { FlashClient.completed == completed + 8 && FlashClient.active == 1 }
        store.client = nil
        try await until { !deck.generating && FlashClient.active == 0 }
        verify(deck.buffered == 5 && deck.bufferedSeconds == 48 && deck.backupCount == 3)
        let next = deck.nextPiece
        deck.setLive(false)
        verify(deck.buffered == 1 && deck.bufferedSeconds == 48 && deck.nextPiece == next)
        deck.setLive(true)
        deck.update(b)
        verify(deck.bufferedSeconds == 0 && !deck.ready)
        deck.update(a)
        verify(deck.bufferedSeconds == 48 && deck.nextPiece == next && deck.piece == intro)
        var played = Set<Int>()
        for _ in 0..<8 {
            deck.advance()
            verify(deck.playing && !deck.repeating && deck.piece.direction == a && played.insert(deck.piece.id).inserted)
        }
        deck.advance()
        verify(deck.buffering && deck.bufferedSeconds == 0 && store.memory.notes.isEmpty)
        let persisted = await shelf.recordings()
        verify(persisted.isEmpty)
        deck.close()
        // A known intro loses to an unheard track. Exercise the short reserve
        // separately, with a fresh opener so cooldown cannot swap their order.
        let short = FlashClient.silent(3000)
        deck.start(store, live: true, saved: [FlashClient.silent(30000), short])
        verify(store.recent.items.first?.key == ListeningMemory.recordingKey(short))
        deck.close()
        let fresh = FlashClient.silent(21000)
        deck.start(store, live: true, saved: [fresh, FlashClient.silent(3001)])
        verify(store.recent.items.first?.key == ListeningMemory.recordingKey(fresh))
        deck.update(b)
        deck.advance()
        deck.update(Direction())
        verify(deck.buffering && !deck.hasOutput && deck.bufferedSeconds == 3)
        deck.setLive(false)
        verify(deck.hasOutput && deck.playing && !deck.waiting)
        deck.close()
        try await until { FlashClient.active == 0 }
        FlashClient.delay = 55
        print("PASS local 8/8 distinct takes after reconnect loss, LIVE toggle and direction return, no temporary disk cache, 3 s release, pause-excluded waits and rolling rate.")
    }

    @MainActor static func checkConsumedStock(_ root: URL) async throws {
        for change in ["pause", "clear", "resume"] {
            let dir = root.appending(path: change)
            let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
            let store = GeneratorStore(root: dir)
            store.client = nil
            if change == "resume" { store.memory.setEnabled(false) }
            for i in 0..<4 { await shelf.save(FlashClient.silent(7100 + i)) }
            let deck = Deck(shelf: shelf)
            defer { deck.close() }
            await deck.open(store, live: true)
            for n in 1...2 {
                let before = deck.piece
                deck.seek(0.88)
                try await until { deck.tick(); return deck.piece != before }
                verify(deck.bufferedSeconds == (3 - n) * 7)
            }
            let current = deck.piece
            if change == "clear" { store.memory.clear() }
            else { store.memory.setEnabled(change == "resume") }
            try await until { deck.backupCount > 0 }
            verify(current == deck.piece && deck.playing)
            verify(deck.bufferedSeconds == 7 && deck.unheardSeconds == 7)
            deck.advance()
            verify(deck.bufferedSeconds == 0 && deck.playing)
            if change == "pause" { verify(deck.history.count == 1 && !deck.remembersHistory) }
        }
        print("PASS two automatic transitions before pause, clear or resume never replenish heard audio.")
    }

    @MainActor static func checkCacheCorrection(_ root: URL) async throws {
        for change in ["pause", "clear", "forget"] {
            let dir = root.appending(path: change)
            let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: shelf)
            defer { deck.close() }
            let id = store.memory.addNote("记住我喜欢吉他")!
            for ms in [6100, 6200, 9200] {
                let data = FlashClient.silent(ms)
                store.memory.rememberCached(ListeningMemory.recordingKey(data),
                                            traits: ms == 9200 ? [.piano] : [.guitar])
                await shelf.save(data)
                try await Task.sleep(for: .milliseconds(10))
            }
            await deck.open(store, live: true)
            let first = deck.piece
            verify(deck.bufferedSeconds == 6 && deck.playing)
            switch change {
            case "pause": store.memory.setEnabled(false)
            case "clear": store.memory.clear()
            default: store.memory.forget(id)
            }
            verify(deck.piece == first && deck.playing && deck.bufferedSeconds == 0)
            try await until { deck.backupCount == 2 }
            verify(deck.bufferedSeconds == 15 && deck.piece == first)
            deck.advance()
            verify(deck.playing && deck.piece != first && deck.bufferedSeconds == 6)
            if change == "pause" { verify(deck.history.count == 1 && !deck.remembersHistory) }
            else {
                let expectedKey = ListeningMemory.recordingKey(FlashClient.silent(9200))
                let newest = store.recent.items.first
                verify(newest?.key == expectedKey)
                if change == "clear" { verify(newest?.traits.isEmpty == true) }
            }
        }
        print("PASS pause, clear and forget keep current audio, drop old ranking and rebuild from neutral recordings.")
    }

    @MainActor static func checkReleasedPreference(_ root: URL) async throws {
        let calls = FlashClient.calls
        for live in [false, true] {
            let dir = root.appending(path: live ? "live" : "regular")
            let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
            let store = GeneratorStore(root: dir)
            store.client = nil
            store.warming = true
            let deck = Deck(shelf: shelf)
            defer { deck.close() }
            let intro = FlashClient.silent(8100), next = FlashClient.silent(9100)
            let old = ListeningMemory.recordingKey(intro), key = ListeningMemory.recordingKey(next)
            verify(store.memory.addNote("以后不要女声") != nil)
            store.memory.rememberCached(old, traits: [.instrumental])
            store.memory.rememberCached(key, traits: [.femaleVoice])
            await shelf.save(intro)
            await shelf.save(next)
            await deck.open(store, live: live)
            verify(deck.playing && deck.currentKeyForCheck == old && deck.bufferedSeconds == 0)
            deck.advance()
            verify(deck.waiting && !deck.hasOutput)
            deck.toggle()
            let text = "以后允许女声"
            deck.update(deck.flashRevision(text), note: text)
            try await until { deck.bufferedSeconds == 9 }
            verify(!deck.playbackRequested && !deck.hasOutput && deck.currentKeyForCheck == old)
            verify(store.memory.excludedTraits.isEmpty && store.memory.declaredTraits.isEmpty)
            deck.toggle()
            try await until { deck.tick(); return deck.currentKeyForCheck == key && deck.progress > 0 }
            verify(deck.playing && !deck.waiting && !deck.repeating && deck.bufferedSeconds == 0)
            verify(FlashClient.calls == calls && deck.gapCount == 0)
        }
        print("PASS releasing a veto recovers matching audio without consuming it while paused or replaying a skip")
    }

    // FlashShelf intentionally keeps playback alive if a disk write fails.
    // Distinguish a missing fixture from a wrong playback decision.
    @MainActor static func verifyShelf(_ shelf: FlashShelf, expected: Set<String>, line: Int = #line) async {
        let actual = Set(await shelf.recordings().map(\.key))
        if actual != expected {
            print("Opening fixture mismatch: expected \(expected.count), read \(actual.count), missing \(expected.subtracting(actual).count)")
            verify(false, line: line)
        }
    }

    @MainActor static func checkColdArrangements(_ root: URL) async throws {
        let music = Direction().adjustFlash("小提琴主奏，大提琴伴奏")
        let reverse = Direction().adjustFlash("大提琴主奏，小提琴伴奏")
        let role = ListeningMemory.arrangement(in: music)!
        let bad = FlashClient.silent(6100), good = FlashClient.silent(6500)
        let badKey = ListeningMemory.recordingKey(bad), goodKey = ListeningMemory.recordingKey(good)
        for live in [false, true] {
            let dir = root.appending(path: live ? "live" : "ordinary")
            let store = GeneratorStore(root: dir)
            store.client = nil
            store.warming = true
            let memory = store.memory
            memory.rememberCached(badKey, traits: role.traits, direction: music)
            memory.rememberCached(goodKey, traits: role.traits, direction: reverse)
            memory.setCorrected(true, arrangement: role)
            verify(memory.saveError == nil && memory.preferredOpeningKeys == [goodKey])
            func open(_ takes: [Data]) -> Deck {
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                deck.start(store, live: live, saved: takes)
                return deck
            }
            let rejected = open([bad])
            verify(!rejected.hasOutput && rejected.waiting && rejected.bufferedSeconds == 0)
            rejected.close()
            let allowed = open([bad, good])
            verify(allowed.currentKeyForCheck == goodKey && allowed.playing && !allowed.ready)
            allowed.close()
            guard let id = memory.addNote("记住我喜欢" + role.cue) else { verify(false); return }
            verify(memory.preferredOpeningKeys == [badKey])
            let explicit = open([good, bad])
            verify(explicit.currentKeyForCheck == badKey && explicit.playing && !explicit.ready)
            explicit.close()
            memory.forget(id)
            let forgotten = open([bad])
            verify(!forgotten.hasOutput && forgotten.waiting && memory.correctedArrangements.contains(role))
            forgotten.close()
        }
        print("PASS cold opening rejects corrected pair, preserves reverse, honors explicit declaration and forget.")
    }

    @MainActor static func checkVoiceSelection(_ root: URL) async throws {
        let calls = FlashClient.calls
        for live in [false, true] {
            let dir = root.appending(path: live ? "live" : "regular")
            let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
            let store = GeneratorStore(root: dir)
            store.client = nil
            store.warming = true
            let deck = Deck(shelf: shelf)
            defer { deck.close() }
            let setup: [(Int, Set<MusicTrait>)] = [
                (8000,[.instrumental]), (9200,[.femaleVoice,.jazz]),
                (10200,[.femaleVoice,.rock]), (11100,[.vocal]),
                (12400,[.femaleVoice,.maleVoice]), (13300,[.femaleVoice,.drums])
            ]
            func key(_ ms: Int) -> String { ListeningMemory.recordingKey(FlashClient.silent(ms)) }
            store.memory.addNote("以后不要女声")
            store.memory.addNote("以后不要鼓")
            for (ms, tags) in setup {
                store.memory.rememberCached(key(ms), traits: tags)
                await shelf.save(FlashClient.silent(ms))
            }
            await verifyShelf(shelf, expected: Set(setup.map { key($0.0) }))
            verify(store.memory.saveError == nil)
            await deck.open(store, live: live)
            let opening = deck.piece
            verify(deck.currentKeyForCheck == key(8000) && deck.bufferedSeconds == 0)
            let count = deck.automaticPicksForCheck
            let edit = "这次换成女声"
            deck.update(deck.flashRevision(edit), note: edit)
            try await until { deck.ready && deck.bufferedSeconds == 19 }
            verify(deck.playing && deck.piece == opening && deck.pendingChange)
            verify(deck.nextPiece.direction.sessionOnly && deck.nextPiece.direction == deck.direction)
            // The new singer overrides the standing veto for these takes.
            // A new like should still change their playback order.
            store.memory.setLiked(true, key: key(9200), traits: [.femaleVoice,.jazz])
            let jazz = deck.nextPiece
            store.memory.setLiked(false, key: key(9200), traits: [])
            store.memory.setLiked(true, key: key(10200), traits: [.femaleVoice,.rock])
            let rock = deck.nextPiece
            verify(jazz != rock && deck.currentKeyForCheck == key(8000))
            deck.advance()
            verify(deck.piece == rock && deck.currentKeyForCheck == key(10200) && deck.playing && !deck.pendingChange)
            verify(deck.automaticPicksForCheck == count && deck.bufferedSeconds == 9)
            verify(!store.recent.items.contains { $0.key == key(10200) })
            deck.update(Direction())
            verify(deck.bufferedSeconds == 0 && deck.piece == rock && deck.playing)
            verify(store.memory.excludedTraits.isSuperset(of: [.femaleVoice,.drums]))
            verify(FlashClient.calls == calls)
        }
        print("PASS private singer change ranks compatible takes, rejects mixed voices and banned drums, and keeps standing vetoes")
    }

    // Recover a take that the listener had excluded at startup. Overriding
    // the singer does not release a standing ban on a backing instrument.
    @MainActor static func checkPrivateBacking(_ root: URL) async throws {
        let calls = FlashClient.calls
        for mode in ["regular", "live", "waiting"] {
            let dir = root.appending(path: mode)
            let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
            let store = GeneratorStore(root: dir)
            store.client = nil
            store.warming = true
            let deck = Deck(shelf: shelf)
            defer { deck.close() }
            store.memory.addNote("以后不要女声")
            store.memory.addNote("以后不要吉他")
            let start = FlashClient.silent(8800), piano = FlashClient.silent(4000)
            let guitar = FlashClient.silent(12300)
            let voice: Set<MusicTrait> = [.femaleVoice]
            let pianoKey = ListeningMemory.recordingKey(piano)
            store.memory.rememberCached(ListeningMemory.recordingKey(start), traits: [.instrumental])
            store.memory.rememberCached(pianoKey, traits: voice, plannedBacking: [.piano])
            store.memory.rememberCached(ListeningMemory.recordingKey(guitar), traits: voice,
                                        plannedBacking: [.cello, .guitar])
            for take in [start, piano, guitar] { await shelf.save(take) }
            await verifyShelf(shelf, expected: Set([start, piano, guitar].map { ListeningMemory.recordingKey($0) }))
            verify(store.memory.saveError == nil)
            await deck.open(store, live: mode != "regular")
            verify(deck.playing && deck.currentKeyForCheck == ListeningMemory.recordingKey(start))
            // The 5s rule applies only on restart. Enter a genuine empty
            // queue before allowing the singer, and also test direct skips.
            if mode == "waiting" {
                deck.advance()
                verify(deck.waiting && !deck.playing && deck.resumeBuffer == 0)
            }
            let edit = "这次换成女声"
            deck.update(deck.flashRevision(edit), note: edit, temporary: true)
            try await until { deck.ready && deck.bufferedSeconds == 4 }
            let next = deck.nextPiece
            verify(next.direction.sessionOnly)
            if mode == "waiting" {
                verify(deck.waiting && !deck.playing && deck.resumeBuffer == 4 && deck.bufferedSeconds == 4)
                deck.setLive(false)
            } else {
                verify(deck.playing && deck.currentKeyForCheck == ListeningMemory.recordingKey(start))
                deck.advance()
            }
            try await until { deck.tick(); return deck.playing && deck.progress > 0 }
            verify(deck.currentKeyForCheck == pianoKey && deck.piece == next && deck.bufferedSeconds == 0)
            verify(store.memory.excludedTraits.isSuperset(of: [.femaleVoice, .guitar]))
            verify(!store.recent.items.contains { $0.key == pianoKey } && calls == FlashClient.calls)
        }
        print("PASS temporary vocals preserve the backing veto, four eligible seconds cannot restart LIVE, regular mode plays the original.")
    }

    // Keep the user's genre and vary the instrumentation. A featureless
    // recording, an excluded genre or a corrected trait must not earn a turn.
    @MainActor static func checkRecentChoiceAgainstHearts(_ root: URL) async throws {
        let old: Set<MusicTrait> = [.rock, .brisk, .femaleVoice, .guitar]
        let new: Set<MusicTrait> = [.jazz, .calm, .instrumental, .piano]
        let pair: Set<MusicTrait> = [.jazz, .brisk, .femaleVoice, .guitar]
        let clips = (0..<9).map { FlashClient.silent(8110 + $0 * 75) }
        let keys = clips.map(ListeningMemory.recordingKey)
        for live in [false,true] {
            for scenario in ["replay", "two", "withdraw", "one", "dismiss", "expired", "correct",
                             "rejected", "replaced", "manual", "only", "unknown", "cold", "rotation"] {
                let folder = root.appending(path: "\(live)-\(scenario)")
                var now = Date(timeIntervalSince1970: 1_810_000_000)
                let store = GeneratorStore(root: folder, now: { now })
                store.client = nil
                let m = store.memory
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close() }
                try m.library.add(key: keys[0], title: "早先的收藏", viaFlash: true, data: clips[0])
                for i in 0..<8 where scenario != "unknown" || i < 4 {
                    m.rememberCached(keys[i], traits: i < 4 ? old : new)
                }
                let cold = scenario == "cold" || scenario == "rotation"
                if !cold {
                    deck.start(store, live: live, saved: scenario == "only" ? [clips[8],clips[0]] : [clips[8],clips[0],clips[4]])
                    verify(deck.currentKeyForCheck == keys[8])
                }
                let player = deck.recordingForCheck
                let buffered = deck.bufferedSeconds
                for i in 0..<6 {
                    m.setLiked(true, key: i < 4 ? keys[i] : "past-\(i)", traits: old)
                    now.addTimeInterval(86400)
                }
                now.addTimeInterval(30 * 86400)
                let original = deck.nextPiece
                if ["two","one","withdraw"].contains(scenario) {
                    m.setLiked(true, key: "first", traits: pair)
                    verify(deck.nextPiece == original && m.recentFocusTraits.isEmpty)
                    if scenario != "one" { m.setLiked(true, key: "second", traits: new) }
                } else {
                    m.record(.replay, key: "recent", traits: [.jazz])
                }
                if cold {
                    let reopened = GeneratorStore(root: folder, now: { now })
                    reopened.client = nil
                    verify(reopened.memory.recentFocusTraits == [.jazz])
                    deck.start(reopened, live: live, saved: Array(clips.prefix(8)))
                    verify(keys[4...7].contains(deck.currentKeyForCheck ?? ""))
                    if scenario == "rotation" {
                        for slot in 1..<5 {
                            let forecast = deck.nextPiece
                            deck.advance()
                            verify(deck.piece == forecast && deck.playing && deck.gapCount == 0)
                            if slot < 4 {
                                verify(keys[4...7].contains(deck.currentKeyForCheck ?? "") == (slot != 2))
                            }
                        }
                    }
                    print("PASS current preference ahead of older hearts", live, scenario)
                    continue
                }
                if !["one","only","unknown"].contains(scenario) {
                    verify(m.recentFocusTraits == [.jazz] && deck.nextPiece != original)
                    let ranks = m.recordingRanks([(keys[0],old,nil),(keys[4],new,nil)], input: Direction(),
                                                index: 1, currentExclusions: nil)
                    verify(ranks[0].score > ranks[1].score && ranks[0].focusMatches < ranks[1].focusMatches)
                }
                switch scenario {
                case "withdraw": m.setLiked(false, key: "second", traits: [])
                case "dismiss": m.dismissRecentFocus()
                case "expired":
                    now.addTimeInterval(21599)
                    verify(deck.nextPiece != original)
                    now.addTimeInterval(1)
                case "correct": m.setCorrected(true, trait: .jazz)
                case "rejected": m.record(.skipped, key: "recent", traits: [.jazz])
                case "replaced": m.record(.replay, key: "change", traits: old)
                default: break
                }
                verify(deck.recordingForCheck === player && deck.playing && deck.bufferedSeconds == buffered)
                let forecast = deck.nextPiece
                let current = ["replay","two","manual"].contains(scenario)
                verify((forecast != original) == current)
                if scenario == "manual" {
                    guard let favorite = deck.offlineFavorites.first else { verify(false); return }
                    deck.playFavorites(startingAt: favorite)
                    verify(deck.playingFavorites && deck.currentKeyForCheck == keys[0])
                } else {
                    deck.advance()
                    verify(deck.piece == forecast && deck.currentKeyForCheck == keys[current ? 4 : 0])
                }
                verify(deck.playing && deck.gapCount == 0 && m.library.audio(for: keys[0]) == clips[0])
                print("PASS current preference ahead of older hearts", live, scenario)
            }
        }
    }

    @MainActor static func checkStyleBreak(_ root: URL) async throws {
        let band: Set<MusicTrait> = [.rock, .guitar, .brisk, .femaleVoice]
        let jazz: Set<MusicTrait> = [.jazz, .guitar, .brisk, .femaleVoice]
        let different: Set<MusicTrait> = [.jazz, .instrumental, .calm, .piano]
        let songs = (0..<7).map { FlashClient.silent(7101 + 120 * $0) }
        let keys = songs.map(ListeningMemory.recordingKey)
        let start = Date(timeIntervalSince1970: 1_810_000_000)
        for live in [false, true] {
            for name in ["replay", "likes", "preview", "noVote", "undo", "only", "unknown", "veto", "expired", "heard"] {
                let folder = root.appending(path: "\(live)-\(name)")
                var now = start
                let store = GeneratorStore(root: folder, now: { now })
                store.client = nil
                let memory = store.memory
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close() }
                for i in 0..<5 {
                    memory.setLiked(true, key: "heart-\(i)", traits: band)
                    now.addTimeInterval(86400)
                }
                memory.rememberCached(keys[1], traits: band)
                if name != "unknown" { memory.rememberCached(keys[2], traits: different) }
                if name == "veto" { verify(memory.addNote("以后不要爵士") != nil) }
                let saved = name == "only" ? Array(songs.prefix(2)) : Array(songs.prefix(3))
                store.flashSelected = true
                // Load the first song before supplying feedback. The active
                // player must never be replaced by a change of ranking.
                let opener = FlashClient.silent(8899)
                memory.setLiked(true, key: ListeningMemory.recordingKey(opener), traits: band)
                memory.rememberCached(ListeningMemory.recordingKey(opener), traits: band)
                deck.start(store, live: live, saved: [opener] + Array(saved.dropFirst()))
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(opener))
                let player = deck.recordingForCheck
                let count = deck.bufferedSeconds
                now.addTimeInterval(86400)
                if name == "likes" {
                    memory.setLiked(true, key: "jazz-one", traits: jazz)
                    memory.setLiked(true, key: "jazz-two", traits: jazz)
                } else if name != "noVote" { memory.record(.replay, key: "fresh", traits: jazz) }
                memory.record(.finished, key: "other", traits: jazz)
                let prior = deck.nextPiece
                memory.record(.skipped, key: "one", traits: band)
                memory.record(.skipped, key: "one", traits: band)
                verify(deck.nextPiece == prior)
                let second = name == "preview" ? memory.skipPreview(traits: band) :
                    memory.record(.skipped, key: "two", traits: band)
                guard let second else { verify(false); return }
                if name == "undo" { verify(memory.correctVisit(second)) }
                if name == "expired" { now.addTimeInterval(259_200) }
                if name == "heard" { memory.record(.replay, key: "back", traits: band) }
                let switchStyle = ["replay","likes","preview","noVote"].contains(name)
                let next = deck.nextPiece
                verify((next != prior) == switchStyle)
                verify(deck.recordingForCheck === player && deck.bufferedSeconds == count && deck.playing)
                deck.advance()
                let expected = switchStyle ? 2 : 1
                verify(deck.currentKeyForCheck == keys[expected] && deck.recordingForCheck?.data == songs[expected])
                verify(deck.piece == next && deck.gapCount == 0 && deck.playing)
                if switchStyle {
                    // The deferred song is still there if it is all that is left.
                    deck.advance()
                    verify(deck.currentKeyForCheck == keys[1] && !deck.waiting && deck.gapCount == 0)
                }
                print("PASS reversible style break in loaded stock", live, name)
            }

            // The alternative is physically older than the four-file
            // opening window. Re-rank both the shortlist and decoded audio.
            for declared in [false,true] {
                let folder = root.appending(path: "cold-\(live)-\(declared)")
                let shelf = FlashShelf(root: folder, minimumFreeBytes: 0)
                let store = GeneratorStore(root: folder)
                store.client = nil
                let m = store.memory
                if declared { verify(m.addNote("记住我喜欢女声") != nil) }
                for i in 0..<songs.count {
                    var tags = i == 0 ? different : band
                    if declared && i == 0 { tags = [.jazz,.femaleVoice,.piano,.calm] }
                    m.rememberCached(keys[i], traits: tags)
                    await shelf.save(songs[i])
                    let file = folder.appending(path: "Live/flash-\(keys[i]).wav")
                    try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(Double(i))],
                                                         ofItemAtPath: file.path)
                }
                m.record(.replay, key: "jazz", traits: jazz)
                m.record(.finished, key: "other", traits: jazz)
                m.record(.skipped, key: "skip-a", traits: band)
                m.record(.skipped, key: "skip-b", traits: band)
                let cold = GeneratorStore(root: folder)
                cold.client = nil
                verify(cold.memory.preferredOpeningKeys == [keys[0]])
                let deck = Deck(shelf: shelf)
                defer { deck.close() }
                await deck.open(cold, live: live)
                verify(deck.currentKeyForCheck == keys[0] && deck.playing && deck.gapCount == 0)
                try await until { deck.ready }
                deck.advance()
                verify(keys.dropFirst().contains(deck.currentKeyForCheck ?? "") && deck.gapCount == 0)
                print("PASS style break in two-pass shelf opening", live, declared)
            }
        }
    }

    @MainActor static func checkVoiceWithHistory(_ root: URL) async throws {
        let controls = "96 BPM，3/4拍，G大调，24秒"
        let request = "英文女声，" + controls
        let rock: Set<MusicTrait> = [.rock, .femaleVoice, .guitar, .brisk]
        let jazz: Set<MusicTrait> = [.jazz, .femaleVoice, .piano]
        let shared: Set<MusicTrait> = [.jazz, .femaleVoice, .guitar, .brisk]
        let clips = [8210, 23450, 23650, 23750, 23850, 23950].map(FlashClient.silent)
        let keys = clips.map(ListeningMemory.recordingKey)
        let settings = Direction().adjustFlash(request)
        func teach(_ memory: ListeningMemory) {
            for i in 0..<5 {
                memory.setLiked(true, key: i == 0 ? keys[1] : "early-\(i)", traits: rock)
            }
        }
        func submit(_ deck: Deck, _ text: String, line: Int = #line) {
            let current = deck.recordingForCheck
            guard let choice = deck.editorRevision(text, useGenerator: true, temporary: false,
                                                  sessionOnly: MusicInstruction(text).scope == .session)
            else { verify(false, line: line); return }
            deck.update(choice, note: text)
            verify(deck.recordingForCheck === current, line: line)
        }
        for live in [false,true] {
            for kind in ["female", "prior", "later", "replay", "undo", "veto", "private", "switch", "layers",
                         "strict", "topic", "section", "explicit", "seed"] {
                let root = root.appending(path: "\(live)-\(kind)")
                precondition(!FileManager.default.fileExists(atPath: root.path))
                defer { try? FileManager.default.removeItem(at: root) }
                var clock = Date(timeIntervalSince1970: 1_810_000_000)
                let store = GeneratorStore(root: root, now: { clock })
                store.client = nil
                let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
                defer { deck.close() }
                let m = store.memory
                if kind == "veto" { verify(m.addNote("以后不要鼓") != nil) }
                // An untagged opener is ineligible under a standing veto.
                m.rememberCached(keys[0], traits: [.instrumental,.flute])
                m.rememberCached(keys[1], traits: rock, direction: settings)
                m.rememberCached(keys[2], traits: jazz, direction: settings)
                m.rememberCached(keys[3], traits: [.maleVoice,.jazz], direction: settings.adjustFlash("换成男声"))
                m.rememberCached(keys[4], traits: jazz, direction: settings.adjustFlash("换成普通话唱"))
                m.rememberCached(keys[5], traits: [.femaleVoice,.jazz,.drums], direction: settings)
                deck.start(store, live: live, saved: kind == "veto" ? clips : Array(clips.prefix(5)))
                verify(deck.currentKeyForCheck == keys[0])
                teach(m)
                clock.addTimeInterval(86400 * 7)
                func skipPair() {
                    m.record(.finished, key: "similar", traits: shared)
                    m.record(.skipped, key: "one", traits: rock)
                    guard let vote = m.record(.skipped, key: "two", traits: rock) else { verify(false); return }
                    if kind == "undo" { verify(m.correctVisit(vote)) }
                }
                if kind == "prior" { skipPair() }
                var text = request
                switch kind {
                case "private": text = "今晚，" + request
                case "topic": text += "，主题是小岛"
                case "section": text += "，副歌男声"
                case "explicit": text += "，硬摇滚"
                case "strict": text += "，改成108 BPM"
                case "seed": text += "，固定种子 42"
                default: break
                }
                if kind == "layers" {
                    submit(deck, "换成女声")
                    submit(deck, "换成英文唱")
                    verify(deck.bufferedSeconds == 47)
                    submit(deck, controls)
                } else { submit(deck, text) }
                if ["topic", "section", "explicit", "strict", "seed"].contains(kind) {
                    verify(!deck.ready && deck.bufferedSeconds == 0 && deck.playing && deck.pendingChange)
                    print("PASS voice history leaves a specific request intact", live, kind)
                    continue
                }
                verify(deck.ready && deck.bufferedSeconds == 47)
                let initial = deck.nextPiece
                if ["later", "undo", "private", "veto"].contains(kind) { skipPair() }
                if kind == "replay" || kind == "layers" { m.record(.replay, key: "fresh", traits: [.jazz]) }
                if kind == "switch" { submit(deck, "换成男声") }
                let next = deck.nextPiece
                let changed = ["later", "replay", "switch", "layers", "veto"].contains(kind)
                verify((next != initial) == changed && deck.currentKeyForCheck == keys[0])
                verify(deck.bufferedSeconds == (kind == "switch" ? 23 : 47))
                let expected = kind == "switch" ? 3 : (changed || kind == "prior") ? 2 : 1
                deck.advance()
                verify(deck.piece == next && deck.currentKeyForCheck == keys[expected])
                verify(deck.recordingForCheck?.data == clips[expected] && deck.playing && deck.gapCount == 0)
                verify(deck.direction.targetBPM == 96 && deck.direction.vocalLanguage == .english)
                verify(m.likedCount == 5 && !m.notes.contains { $0.text.contains("摇滚") })
                if kind == "private" { verify(m.notes.isEmpty && deck.direction.sessionOnly) }
                print("PASS voice selection after prior listening", live, kind)
            }
            try await until { FlashClient.active == 0 }
            let folder = root.appending(path: "new-\(live)")
            let store = GeneratorStore(root: folder)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            teach(store.memory)
            store.memory.record(.replay, key: "new-jazz", traits: [.jazz, .piano, .instrumental])
            deck.setFirstTakeForCheck(4)
            deck.start(store, live: live)
            submit(deck, request)
            let calls = FlashClient.calls
            FlashClient.deliveries = []
            store.client = FlashClient()
            for i in 0..<5 {
                try await until { FlashClient.calls == calls + i + 1 && FlashClient.active == 1 }
                let caption = FlashClient.lastCaption
                verify(caption.contains("female vocal in English") && !FlashClient.lastLyrics.isEmpty)
                verify(caption.contains("96 BPM, 3/4, G major"))
                if i == 0 || i == 1 || i == 3 { verify(caption.contains("爵士")) }
                if i == 4 { verify(!caption.contains("爵士") && !caption.lowercased().contains("rock")) }
                let ms = 23480 + i * 21
                let key = ListeningMemory.recordingKey(FlashClient.silent(ms))
                FlashClient.deliveries = [ms]
                if i > 0 { try await until { deck.ready }; deck.advance() }
                try await until { deck.currentKeyForCheck == key && deck.playing }
                verify(deck.piece.id == 4 + i && deck.controlledPicksForCheck == i + 1)
                verify(deck.direction.voiceWithControls == .femaleVoice && deck.gapCount == 0)
            }
            print("PASS explicit singer survives recent, usual and discovery slots", live)
        }
    }

    @MainActor static func checkFixedBreak(_ root: URL) async throws {
        let controls = "96 BPM，3/4拍，G大调，24秒"
        let recipe = Direction().adjustFlash(controls)
        let band: Set<MusicTrait> = [.rock, .guitar, .femaleVoice, .brisk]
        let shared: Set<MusicTrait> = [.jazz, .guitar, .femaleVoice, .brisk]
        let clips = [9180, 23510, 23660].map(FlashClient.silent)
        let keys = clips.map(ListeningMemory.recordingKey)
        for live in [false, true] {
            for kind in ["tempo", "all", "repeat", "private", "singer", "voiceTempo", "preview",
                         "undo", "like", "expired", "wrongTempo", "noTag", "wrongVoice", "only"] {
                var now = Date(timeIntervalSince1970: 1_810_000_000)
                let folder = root.appending(path: "\(live)-\(kind)")
                precondition(!FileManager.default.fileExists(atPath: folder.path))
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = GeneratorStore(root: folder, now: { now })
                store.client = nil
                let memory = store.memory
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close() }
                let withVoice = ["singer", "voiceTempo", "wrongVoice"].contains(kind)
                var jazz: Set<MusicTrait> = [.jazz, .calm, .piano]
                jazz.insert(withVoice && kind != "wrongVoice" ? .femaleVoice : .instrumental)
                if kind == "noTag" { jazz.remove(.jazz) }
                memory.rememberCached(keys[1], traits: band, direction: recipe)
                memory.rememberCached(keys[2], traits: jazz,
                    direction: kind == "wrongTempo" ? recipe.adjustFlash("108 BPM") : recipe)
                deck.start(store, live: live, saved: Array(clips.prefix(kind == "only" ? 2 : 3)))
                let opening = deck.recordingForCheck
                let text: String
                switch kind {
                case "tempo": text = "96 BPM"
                case "private": text = "今晚，" + controls
                case "singer": text = "女声"
                case "voiceTempo", "wrongVoice": text = "女声，96 BPM"
                default: text = controls
                }
                func likeOlderSongs() {
                    for i in 0..<5 {
                        memory.setLiked(true, key: i == 3 ? keys[1] : "usual-\(i)", traits: band)
                        now.addTimeInterval(86400)
                    }
                }
                if !withVoice { likeOlderSongs() }
                for _ in 0..<(kind == "repeat" ? 2 : 1) {
                    guard let request = deck.editorRevision(text, useGenerator: true, temporary: false,
                                                            sessionOnly: kind == "private") else { verify(false); return }
                    deck.update(request, note: text)
                }
                if withVoice { likeOlderSongs() }
                let d = deck.direction
                verify(d.sessionOnly == (kind == "private") && (withVoice || d.onlyFixedControls))
                verify(kind == "singer" || d.targetBPM == 96)
                // A replay can itself promote the jazz recording. Exercise
                // the skip decision both with and without that other signal.
                if kind == "preview" || kind == "repeat" {
                    memory.record(.replay, key: "fresh", traits: shared)
                }
                memory.record(.finished, key: "complete", traits: shared)
                let first = deck.nextPiece
                let buffer = deck.bufferedSeconds
                let only = ["wrongTempo", "wrongVoice", "only"].contains(kind)
                verify(deck.ready && buffer == (only ? 23 : 47))
                memory.record(.skipped, key: "one", traits: band)
                memory.record(.skipped, key: "one", traits: band)
                verify(deck.nextPiece == first)
                let receipt = kind == "preview" ? memory.skipPreview(traits: band) :
                    memory.record(.skipped, key: "two", traits: band)
                guard let receipt else { verify(false); return }
                if kind == "undo" { verify(memory.correctVisit(receipt)) }
                if kind == "like" { memory.setLiked(true, key: "back", traits: band) }
                if kind == "expired" { now.addTimeInterval(259200) }
                let rotate = ["tempo", "all", "repeat", "singer", "voiceTempo", "preview"].contains(kind)
                let next = deck.nextPiece
                verify((next != first) == rotate)
                verify(deck.recordingForCheck === opening && deck.playing && deck.bufferedSeconds == buffer)
                deck.advance()
                let i = rotate ? 2 : 1
                verify(deck.currentKeyForCheck == keys[i] && deck.recordingForCheck?.data == clips[i])
                verify(deck.piece == next && deck.direction == d && deck.playing && deck.gapCount == 0)
                if rotate {
                    deck.advance()
                    verify(deck.currentKeyForCheck == keys[1] && deck.playing && deck.gapCount == 0)
                }
                verify(memory.likedCount == (kind == "like" ? 6 : 5))
                print("PASS compatible stock after early skips", live, kind)
            }
        }
    }

    @MainActor static func checkDiscoveryDetails(_ root: URL) {
        for live in [false, true] {
            for mode in ["instrument", "roles", "corrected", "unknown", "explicit"] {
                let dir = root.appending(path: "\(live)-\(mode)")
                let store = GeneratorStore(root: dir)
                store.client = nil
                store.warming = true
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                defer { deck.close() }
                verify(store.memory.addNote("记住我喜欢爵士") != nil)
                verify(store.memory.declaredTraits.contains(.jazz))
                if mode == "corrected" { store.memory.setCorrected(true, trait: .strings) }
                let saved = (0..<8).map { FlashClient.silent(8000 + $0) }
                let keys = saved.map(ListeningMemory.recordingKey)
                for i in saved.indices {
                    var tags: Set<MusicTrait> = [.jazz, .instrumental, .strings]
                    var recipe = Direction(request: "小提琴主奏，大提琴伴奏")
                    if i == 6 {
                        tags = [.folk, .instrumental, .guitar]
                        recipe = Direction()
                    }
                    if i == 7 {
                        switch mode {
                        case "instrument", "explicit":
                            tags = [.jazz, .instrumental, .piano]
                            recipe = Direction()
                        case "unknown":
                            tags = [.jazz, .instrumental, .noPiano]
                            recipe = Direction()
                        default:
                            recipe = Direction(request: "大提琴主奏，小提琴伴奏")
                        }
                    }
                    store.memory.rememberCached(keys[i], traits: tags, direction: recipe)
                }
                deck.start(store, live: live, saved: saved)
                verify(deck.candidateIndexForCheck == 7)
                for i in 0..<4 {
                    if i != 0 { deck.advance() }
                    verify(deck.currentKeyForCheck == keys[i] && deck.playing)
                }
                let forecast = deck.nextPiece
                if mode == "explicit" {
                    let request = Direction().adjustFlash("女声唱英文，72 BPM")
                    deck.update(request)
                    verify(deck.playing && deck.currentKeyForCheck == keys[3])
                    verify(!deck.ready && deck.bufferedSeconds == 0 && deck.nextPiece != forecast)
                    continue
                }
                deck.advance()
                let expected = mode == "instrument" || mode == "roles" ? 7 : 4
                verify(deck.currentKeyForCheck == keys[expected] && deck.piece == forecast && deck.playing)
                verify(deck.automaticPicksForCheck == 5 && deck.candidateIndexForCheck == 7)
                deck.advance()
                verify(deck.currentKeyForCheck == keys[expected == 7 ? 4 : 5])
            }
        }
        print("PASS 10 discovery cases with fixed style, instrument, lead roles, corrections, unknowns and new instructions.")
    }

    // Inspect what was submitted to the generator, not just the predicted title.
    @MainActor static func checkFixedRotation(_ root: URL) async throws {
        let recent: Set<MusicTrait> = [.jazz, .brisk, .femaleVoice, .guitar]
        let usual: Set<MusicTrait> = [.classical, .calm, .instrumental, .piano]
        let control = "96 BPM，3/4拍，G大调，24秒"
        func teach(_ memory: ListeningMemory) {
            for i in 0..<6 { memory.setLiked(true, key: "old-\(i)", traits: usual) }
            memory.record(.replay, key: "listen", traits: recent)
        }
        func edit(_ deck: Deck, _ words: String, line: Int = #line) {
            let before = deck.recordingForCheck
            guard let next = deck.editorRevision(words, useGenerator: true, temporary: false,
                                                  sessionOnly: MusicInstruction(words).scope == .session)
            else { verify(false, line: line); return }
            deck.update(next, note: words)
            verify(deck.recordingForCheck === before, line: line)
        }
        func inspect(_ caption: String, position: Int, line: Int = #line) {
            let slot = position % 5
            verify(caption.contains("96 BPM, 3/4, G major"), line: line)
            let jazz = slot == 0 || slot == 1 || slot == 3
            verify(caption.contains("爵士风格") == jazz && caption.contains("古典风格") == (slot == 2), line: line)
            if jazz { verify(caption.contains("女声演唱") && caption.contains("加入吉他"), line: line) }
            if slot == 2 { verify(caption.contains("纯音乐") && !caption.contains("加入吉他"), line: line) }
        }
        for live in [false, true] {
            for first in [2, 4, 9] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "takes-\(live)-\(first)")
                // No subsequent case reads this private ten-song history.
                precondition(!FileManager.default.fileExists(atPath: folder.path))
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = GeneratorStore(root: folder)
                store.client = nil
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                deck.setFirstTakeForCheck(first)
                teach(store.memory)
                FlashClient.deliveries = []
                let previous = FlashClient.calls
                deck.start(store, live: live)
                edit(deck, control)
                let initial = deck.nextPiece
                verify(initial.id == first && deck.candidateIndexForCheck == 0)
                store.client = FlashClient()
                var seeds = Set<Int>()
                for position in 0..<10 {
                    try await until { FlashClient.calls == previous + position + 1 && FlashClient.active == 1 }
                    inspect(FlashClient.lastCaption, position: position)
                    verify(FlashClient.controls?.beats == 3 && FlashClient.controls?.key == "G major")
                    verify(seeds.insert(FlashClient.lastSeed).inserted)
                    let ms = 23103 + position * 17
                    let key = ListeningMemory.recordingKey(FlashClient.silent(ms))
                    FlashClient.deliveries = [ms]
                    if position > 0 {
                        try await until { deck.ready }
                        let preview = deck.nextPiece
                        deck.advance()
                        verify(deck.piece == preview)
                    }
                    try await until { deck.currentKeyForCheck == key && deck.playing }
                    verify(deck.piece.id == first + position && deck.piece.direction.targetSeconds == 24)
                    verify(deck.controlledPicksForCheck == position + 1 && deck.automaticPicksForCheck == 0)
                    verify(!deck.playingEditBuffer && !deck.repeating && deck.gapCount == 0)
                }
                verify(deck.candidateIndexForCheck == 10)
                print("PASS fixed controls, two rotations with distinct seeds", live, first)
            }
            for kind in ["take", "dismiss", "single", "cancel", "private", "seed", "newTempo", "reset"] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "stock-\(live)-\(kind)")
                precondition(!FileManager.default.fileExists(atPath: folder.path))
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = GeneratorStore(root: folder)
                store.client = nil
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                let clips = (0..<8).map { FlashClient.silent(23455 + 26 * $0) }
                let keys = clips.map(ListeningMemory.recordingKey)
                let fixed = Direction().adjustFlash(control)
                for i in keys.indices {
                    store.memory.rememberCached(keys[i], traits: i < 4 ? usual : recent, direction: fixed)
                }
                deck.setFirstTakeForCheck(9)
                deck.start(store, live: live, saved: [FlashClient.silent(11876)] + clips)
                teach(store.memory)
                edit(deck, kind == "private" ? "今晚，" + control : control)
                if kind == "private" {
                    verify(deck.direction.sessionOnly && deck.candidateIndexForCheck == 9)
                    deck.advance()
                    verify(deck.controlledPicksForCheck == 0)
                    print("PASS fixed stock order and independent default programme", live, kind)
                    continue
                }
                verify(deck.candidateIndexForCheck == 8 && deck.automaticPicksForCheck == 1)
                for i in 0..<5 {
                    if i == 1 {
                        switch kind {
                        case "dismiss":
                            store.memory.dismissRecentFocus()
                            verify(deck.controlledPicksForCheck == 0)
                        case "single", "cancel":
                            let earlier = deck.direction
                            edit(deck, "只改下一首，纯音乐，硬摇滚，之后照旧")
                            verify(deck.onlyNextTrack && deck.controlledPicksForCheck == 1)
                            if kind == "cancel" { deck.cancelSingleTrack() }
                            else {
                                FlashClient.deliveries = [23657]
                                store.client = FlashClient()
                                try await until { deck.ready }
                                let choice = deck.nextPiece
                                deck.advance()
                                verify(deck.piece == choice)
                                store.client = nil
                                try await until { FlashClient.active == 0 }
                            }
                            verify(!deck.onlyNextTrack && deck.direction == earlier && deck.controlledPicksForCheck == 1)
                        case "seed":
                            edit(deck, "固定种子 37157")
                            verify(!deck.ready && deck.nextPiece.effectiveDirection.ace.seed == 37157)
                        case "newTempo":
                            edit(deck, "改成 111 BPM")
                            verify(!deck.ready && deck.candidateIndexForCheck == 0 && deck.direction.targetBPM == 111)
                        case "reset":
                            deck.update(Direction())
                            verify(deck.controlledPicksForCheck == 0 && deck.automaticPicksForCheck == 1)
                        default: break
                        }
                    }
                    if i == 1 && ["seed","newTempo","reset"].contains(kind) { break }
                    let preview = deck.nextPiece
                    deck.advance()
                    verify(deck.piece == preview && deck.playing && !deck.repeating && deck.gapCount == 0)
                    let picked = keys.firstIndex(of: deck.currentKeyForCheck ?? "-")
                    verify(picked != nil && deck.piece.direction == fixed)
                    if i<4 {
                        let jazz = kind == "dismiss" ? i == 0 : i != 2
                        verify((picked! >= 4) == jazz)
                    }
                    if kind != "dismiss" {
                        verify(deck.controlledPicksForCheck == i + 1 && deck.automaticPicksForCheck == 1)
                    }
                }
                print("PASS fixed stock order and independent default programme", live, kind)
            }
        }
        try await until { FlashClient.active == 0 }
        let shelf = root.appending(path: "beyond-cap")
        let store = GeneratorStore(root: shelf)
        store.client = nil
        teach(store.memory)
        let deck = Deck(shelf: FlashShelf(root: shelf, minimumFreeBytes: .max))
        let delay = FlashClient.delay
        defer {
            deck.close()
            FlashClient.delay = delay
            FlashClient.deliveries = nil
            FlashClient.completedCaptions = nil
            FlashClient.receive = nil
        }
        deck.setFirstTakeForCheck(9)
        deck.start(store, live: true)
        edit(deck, control)
        FlashClient.delay = 8
        FlashClient.completedCaptions = []
        FlashClient.deliveries = (0..<40).map { 23210 + 7 * $0 }
        store.client = FlashClient()
        try await until { FlashClient.completedCaptions?.count == 40 && FlashClient.active == 1 }
        let plans = FlashClient.completedCaptions ?? []
        for (i, caption) in plans.enumerated() { inspect(caption, position: i) }
        verify(deck.controlledPicksForCheck == 1 && deck.automaticPicksForCheck == 0)
        verify(deck.buffered == 5 && deck.backupCount == 24 && deck.candidateIndexForCheck == 40)
        verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(23210)))
        store.memory.setEnabled(false)
        verify(deck.controlledPicksForCheck == 0 && deck.candidateIndexForCheck < 40)
        print("PASS fixed controls: 40 distinct LIVE renders, bounded inventory and privacy reset.")
    }

    @MainActor static func checkPreparedRotation(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let delay = FlashClient.delay, duration = FlashClient.duration
        FlashClient.delay = 8
        FlashClient.duration = 2200
        FlashClient.completedCaptions = []
        let store = GeneratorStore(root: root)
        store.memory.setLiked(true, key: "style", traits: [.jazz])
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer {
            deck.close()
            FlashClient.completedCaptions = nil
            FlashClient.delay = delay
            FlashClient.duration = duration
        }
        deck.toggle()
        deck.start(store, live: true, saved: [FlashClient.silent(3200)])
        try await until { deck.buffered == 5 && !deck.generating }
        let opening = deck.piece
        for _ in 0..<2 {
            deck.togglePreparation()
            try await until { !deck.preparingAhead && !deck.generating }
        }
        let plans = FlashClient.completedCaptions ?? []
        let discovery = plans.indices.filter { !plans[$0].contains("爵士风格") }.map { $0 + 2 }
        print("LIVE prepared", plans.count, "plans; discovery positions including opening", discovery)
        verify(plans.count == 53 && deck.piece == opening && !deck.playing)
        verify(deck.buffered == 5 && deck.backupCount == 24 && deck.automaticPicksForCheck == 1)
        verify(discovery == Array(stride(from: 5, through: 54, by: 5)))
        verify(deck.candidateIndexForCheck == 54)
        // A privacy reset must invalidate the producer cursor as well as the listening window.
        store.memory.setEnabled(false)
        verify(deck.automaticPicksForCheck == 0 && deck.candidateIndexForCheck < 54)
        print("PASS preparation rotates beyond five songs and the in-memory limit, and resets on privacy change.")
    }

    @MainActor static func checkDurationSupply(_ root: URL) async throws {
        for live in [false, true] {
            for kind in ["cold", "coldDisk", "coldOnly", "bandDisk", "bandRAM", "short", "under", "over", "exactMinus", "exactPlus",
                         "automatic", "override", "rank", "alone"] {
                try await until { FlashClient.active == 0 }
                FlashClient.deliveries = []
                let dir = root.appending(path: "duration-\(live)-\(kind)")
                precondition(!FileManager.default.fileExists(atPath: dir.path))
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = GeneratorStore(root: dir)
                let shelf = FlashShelf(root: dir, minimumFreeBytes: 0)
                let deck = Deck(shelf: shelf)
                defer { deck.close(); FlashClient.deliveries = nil }
                let cold = kind.hasPrefix("cold")
                let fresh = kind == "rank" || kind == "alone"
                let disk = !fresh && !["bandRAM","cold","coldOnly"].contains(kind)
                let target = Direction().adjustFlash("重金属，纯音乐，24秒，168 BPM")
                var takes = [Data]()
                var keys = [String]()
                func add(_ ms: Int, _ d: Direction) async throws {
                    let data = FlashClient.silent(ms)
                    let key = ListeningMemory.recordingKey(data)
                    takes.append(data); keys.append(key)
                    let song = Piece(id: 1, direction: d, viaFlash: true)
                    let p = song.flashPrompt()
                    store.memory.rememberCached(key, traits: MusicTrait.fromPiece(song, submitted: p),
                                                direction: d, recording: .init(d, prompt: p))
                    if disk {
                        await shelf.save(data)
                        let path = dir.appending(path: "Live/flash-\(key).wav")
                        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1600000000 - Double(takes.count))],
                                                             ofItemAtPath: path.path)
                    }
                }
                if !cold { try await add(10323, Direction().adjustFlash("软摇滚，纯音乐，116 BPM，10秒")) }
                if !fresh {
                    let lengths: [Int]
                    switch kind {
                    case "under": lengths = [23001]
                    case "over": lengths = [24999]
                    case "exactMinus": lengths = [23000]
                    case "exactPlus": lengths = [25000]
                    case "coldDisk": lengths = [16840, 18032, 18053, 18181, 24000]
                    case "short", "automatic", "coldOnly": lengths = [16840]
                    default: lengths = [16840, 19520, 24000]
                    }
                    for length in lengths { try await add(length, target) }
                }
                if cold {
                    verify(store.memory.addNote("记住我喜欢重金属，纯音乐，24秒") != nil)
                    verify(store.memory.declaredSettings.seconds == 24)
                } else if disk {
                    verify(store.memory.addNote(kind == "override" ? "记住我喜欢软摇滚，10秒" : "记住我喜欢软摇滚") != nil)
                }
                if disk { await deck.open(store, live: live) }
                else { deck.start(store, live: live, saved: takes) }
                if kind == "coldOnly" {
                    try await until { FlashClient.active == 1 }
                    let ok = deck.waiting && !deck.hasOutput && deck.bufferedSeconds == 0
                    print("LENGTH", live, kind, ok, "wait", deck.waiting)
                    verify(ok)
                    continue
                }
                try await until { deck.playing && deck.hasOutput }
                var ok: Bool
                if cold {
                    ok = deck.currentKeyForCheck == keys.last && deck.bufferedSeconds == 0
                } else {
                    verify(deck.currentKeyForCheck == keys.first)
                    let original = deck.piece
                    let line = kind == "automatic" ? "今晚重金属，纯音乐" : "今晚重金属，纯音乐，24秒"
                    let count = FlashClient.calls
                    deck.update(deck.flashRevision(line), note: line)
                    try await until { FlashClient.active == 1 && FlashClient.calls > count }
                    verify(deck.pendingChange && deck.piece == original && deck.playing)
                    if fresh {
                        FlashClient.deliveries = [16840]
                        try await until { deck.bufferedSeconds == 16 }
                        if kind == "rank" {
                            // Fill two slots in LIVE. A subsequent switch to ordinary
                            // playback must honour the same next-song preview.
                            if !live { deck.setLive(true) }
                            FlashClient.deliveries = [24000]
                            try await until { deck.bufferedSeconds == 40 }
                            if !live { deck.setLive(false) }
                        }
                    }
                    try await Task.sleep(for: .milliseconds(130))
                    deck.seek(0.999)
                    try await until { deck.waiting || deck.piece != original }
                    if fresh {
                        let full = kind == "rank"
                        let expected = ListeningMemory.recordingKey(FlashClient.silent(full ? 24000 : 16840))
                        ok = deck.currentKeyForCheck == expected && !deck.playingEditBuffer && !deck.pendingChange
                        if full { ok = ok && deck.bufferedSeconds == 16 }
                    } else if ["short","exactMinus","exactPlus"].contains(kind) {
                        ok = deck.waiting && !deck.playingEditBuffer && deck.bufferedSeconds == 0
                    } else {
                        ok = deck.playingEditBuffer && deck.currentKeyForCheck == keys.last && !deck.ready &&
                            deck.bufferedSeconds == 0 && deck.pendingChange
                    }
                }
                let selected = keys.firstIndex(of: deck.currentKeyForCheck ?? "") ?? -1
                print("LENGTH", live, kind, ok, "slot", selected, "wait", deck.waiting, "seconds", deck.bufferedSeconds)
                fflush(stdout)
                verify(ok)
            }
        }
    }

    @MainActor static func checkShortTakePrefix(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        FlashClient.deliveries = []
        store.client = nil
        deck.start(store, live: true, saved: [FlashClient.silent(31000)])
        deck.update(Direction().adjustFlash("硬摇滚，纯音乐，132 BPM，24秒"))
        let count = FlashClient.calls
        store.client = FlashClient()
        try await until { FlashClient.calls == count + 1 }
        FlashClient.deliveries = [15440]
        try await until { deck.ready && FlashClient.calls == count + 2 }
        guard let feed = FlashClient.receive else { verify(false); return }
        await feed(0, Data(count: 239952 * 8), true)
        deck.setLive(false)
        await feed(239952, Data(count: 48 * 8), true)
        verify(!deck.previewing && deck.bufferedSeconds == 15)
        deck.setLive(true)
        deck.advance()
        verify(!deck.previewing && deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(15440)))
        deck.advance()
        try await until { deck.previewing && deck.playing }
        verify(FlashClient.calls == count + 2 && !deck.waiting)
        FlashClient.deliveries = [6271]
        try await until { !deck.previewing && deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(6271)) }
        print("PASS retained LIVE prefix across the 4.999 + 0.001 second mode boundary.")
    }

    @MainActor static func checkShortTakeReturn(_ root: URL) async throws {
        try await checkShortTakePrefix(root.appending(path: "crossing"))
        for live in [false, true] {
            for scenario in ["resubmit", "keep", "overlay", "fill", "miss", "single", "seed", "pause"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "retake-\(live)-\(scenario)")
                precondition(!FileManager.default.fileExists(atPath: dir.path))
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil }
                store.client = nil
                FlashClient.deliveries = []
                deck.start(store, live: live, saved: [FlashClient.silent(33000)])
                let original = deck.piece
                let first = FlashClient.calls
                let genre = "硬摇滚，纯音乐，132 BPM，24秒"
                let text = scenario == "single" ? "只改下一首，" + genre + "，之后照旧" : genre
                var edit = deck.flashRevision(text)
                if scenario == "seed" {
                    edit.ace.seed = 37157
                    deck.update(edit)
                } else { deck.update(edit, note: text) }
                let request = deck.direction
                verify(request.targetSeconds == 24 && deck.onlyNextTrack == (scenario == "single"))
                store.client = FlashClient()
                try await until { FlashClient.active == 1 && FlashClient.calls == first + 1 }
                if scenario == "pause" { deck.toggle() }
                let length = scenario == "keep" ? 23001 : 15440
                let shortKey = ListeningMemory.recordingKey(FlashClient.silent(length))
                FlashClient.deliveries = [length]
                try await until { deck.ready && deck.bufferedSeconds == length / 1000 }
                if scenario == "pause" {
                    verify(!deck.playing && deck.piece == original)
                    if !live { verify(FlashClient.calls == first + 1 && !deck.generating) }
                    deck.toggle()
                }
                if scenario == "single" || scenario == "seed" || scenario == "keep" {
                    if !live { verify(FlashClient.calls == first + 1 && !deck.generating) }
                } else {
                    try await until { FlashClient.calls == first + 2 && FlashClient.active == 1 }
                }
                var expected = shortKey
                if scenario == "resubmit" || scenario == "keep" || scenario == "overlay" {
                    let overlay = scenario == "overlay"
                    let other = overlay ? "只改下一首，30秒，之后照旧" : "30秒"
                    let initial = FlashClient.calls
                    deck.update(deck.flashRevision(other), note: other)
                    try await until { FlashClient.calls > initial && FlashClient.active == 1 }
                    verify(deck.direction.targetSeconds == 30)
                    let count = FlashClient.calls
                    if overlay { deck.cancelSingleTrack() }
                    else { deck.update(deck.flashRevision("24秒"), note: "24秒") }
                    verify(deck.direction == request)
                    if scenario == "resubmit" {
                        try await until { FlashClient.calls == count + 1 && FlashClient.active == 1 }
                        verify(!deck.ready && deck.bufferedSeconds == 0 && deck.pendingChange)
                        FlashClient.deliveries = [24000]
                        try await until { deck.bufferedSeconds == 24 }
                        expected = ListeningMemory.recordingKey(FlashClient.silent(24000))
                    } else { verify(deck.ready && deck.bufferedSeconds == length / 1000) }
                } else if scenario == "fill" || scenario == "miss" {
                    if live {
                        // Ordinary mode needs the same second take. Do not
                        // discard a partial job on either mode change.
                        let count = FlashClient.calls
                        let completed = FlashClient.completed
                        deck.setLive(false)
                        try await Task.sleep(for: .milliseconds(80))
                        verify(FlashClient.active == 1 && FlashClient.calls == count && deck.generating)
                        deck.setLive(true)
                        try await Task.sleep(for: .milliseconds(80))
                        verify(FlashClient.calls == count && FlashClient.completed == completed)
                    }
                    let second = scenario == "fill" ? 24000 : 18400
                    FlashClient.deliveries = [second]
                    try await until { deck.buffered == 2 }
                    if !live { verify(!deck.generating && FlashClient.calls == first + 2) }
                    if second == 24000 { expected = ListeningMemory.recordingKey(FlashClient.silent(24000)) }
                }
                verify(deck.piece == original && deck.playing)
                let advertised = deck.nextPiece.id
                deck.advance()
                try await until { deck.hasOutput && deck.piece.id == advertised }
                verify(deck.currentKeyForCheck == expected && !deck.waiting && !deck.playingEditBuffer)
            }
        }
        print("PASS short take reuse, overlay return, fresh reserve, mode switch, playback fallback and explicit limits.")
    }

    @MainActor static func checkStructuredPicks(_ root: URL) async throws {
        try await checkShortTakeReturn(root)
        try await checkDurationSupply(root)
        for live in [false,true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: "verified-stock-\(live)")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            let music = [8700,24000,23600,24100,12500,24020].map(FlashClient.silent)
            let keys = music.map(ListeningMemory.recordingKey)
            let input = "80 BPM，3/4拍，D大调，24秒，英文"
            let recipe = Direction().adjustFlash(input)
            for i in 1..<5 {
                let value = i == 3 ? recipe.adjustFlash("3/8拍") : recipe
                store.memory.rememberCached(keys[i], traits: [.femaleVoice], recording: .init(value))
            }
            store.memory.rememberCached(keys[5], traits: [.femaleVoice])
            deck.start(store, live: live, saved: music)
            try await until { deck.playing && deck.currentKeyForCheck == keys[0] }
            deck.toggle()
            deck.update(deck.flashRevision(input), note: input)
            verify(deck.ready && deck.bufferedSeconds == 47 && !deck.playbackRequested)
            verify(deck.nextPiece.direction == recipe && deck.currentKeyForCheck == keys[0])
            try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("80 BPM") }
            FlashClient.deliveries = [8950]
            try await until { deck.bufferedSeconds == 56 }
            verify(!deck.playing)
            deck.toggle()
            deck.advance()
            try await until { deck.playing && deck.currentKeyForCheck == keys[1] }
            verify(!deck.pendingChange && !deck.playingEditBuffer && deck.bufferedSeconds == 32)
            deck.advance()
            try await until { deck.currentKeyForCheck == keys[2] }
            verify(deck.bufferedSeconds == 8 && deck.gapCount == 0)
        }
        print("PASS verified neutral stock, complete duration before short results, correct metre and caption.")
        let cases = [("72 BPM，3/4拍，D小调，57秒", true), ("今晚72 BPM", false), ("主题是海边，72 BPM", false)]
        for live in [false, true] {
            for (text, rank) in cases {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: UUID().uuidString)
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                let intro = FlashClient.silent(11500)
                let key = ListeningMemory.recordingKey(intro)
                store.memory.rememberCached(key, traits: [.femaleVoice])
                // Takes 2 and 3 share all requested controls. Only 3 has a female vocal.
                deck.setFirstTakeForCheck(2)
                deck.start(store, live: true, saved: [intro])
                let request = Direction().adjustFlash(text)
                verify(request.requiresExactMatch)
                deck.update(request, note: text)
                FlashClient.deliveries = [7200, 8900]
                try await until { deck.buffered == 2 && FlashClient.active == 1 }
                if !live { deck.setLive(false) }
                let first = deck.nextPiece
                let calls = FlashClient.calls
                verify(first.id == 2 && deck.bufferedSeconds == 16)
                store.memory.setLiked(true, key: key, traits: [.femaleVoice])
                let next = deck.nextPiece
                verify(next.id == (rank ? 3 : 2) && next.direction == request)
                store.memory.setLiked(false, key: key, traits: [.femaleVoice])
                verify(deck.nextPiece == first)
                store.memory.setLiked(true, key: key, traits: [.femaleVoice])
                verify(deck.currentKeyForCheck == key && deck.playing && deck.bufferedSeconds == 16)
                verify(FlashClient.calls == calls)
                deck.advance()
                try await until { deck.tick(); return deck.progress > 0 }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(rank ? 8900 : 7200)))
                verify(deck.piece == next && deck.gapCount == 0)
            }
        }
        print("PASS ordinary and LIVE feedback among exact controls, undo, private and narrative order.")
    }

    @MainActor static func checkAdaptivePicks(_ root: URL) async throws {
        let calls = FlashClient.calls
        for mode in ["like", "regular", "undo", "private", "steer", "explore", "skips"] {
            let dir = root.appending(path: mode)
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close() }
            let tags: [MusicTrait] = mode == "skips" ? [.rock, .rock, .rock, .rock, .guitar] :
                [.guitar, .piano, .guitar, .guitar, .guitar, .guitar, .guitar]
            let saved = tags.indices.map { FlashClient.silent(10000 + $0) }
            for (index, data) in saved.enumerated() {
                store.memory.rememberCached(ListeningMemory.recordingKey(data), traits: [tags[index]])
            }
            if mode == "skips" {
                for i in 0..<2 { store.memory.setLiked(true, key: "before-\(i)", traits: [.rock]) }
            }
            if mode == "private" { store.memory.setEnabled(false) }
            deck.start(store, live: mode != "regular", saved: saved)
            let first = deck.piece
            let inOrder = deck.nextPiece
            if mode != "skips" {
                deck.like()
                verify(deck.isFavorite && deck.piece == first && deck.playing)
            }
            if mode == "undo" { deck.like() }
            if mode == "steer" { deck.update(Direction(piano: .more)) }
            if mode == "skips" {
                for _ in 0..<2 {
                    try await until { deck.tick(); return deck.progress >= 0.11 }
                    verify(deck.progress < 0.25)
                    deck.advance()
                }
                verify(deck.subtitle(for: deck.piece).contains("吉他"))
                verify(store.memory.insights.contains { $0.trait == .rock })
                verify(store.memory.personalized(Direction(), index: 0, flash: true) == nil)
            } else {
                let preferred = !["private", "steer", "undo"].contains(mode)
                let announced = deck.nextPiece
                verify((announced != inOrder) == preferred)
                deck.advance()
                verify(deck.piece == announced && !deck.repeating && deck.playing)
                if mode == "explore" {
                    var picked = [first, deck.piece]
                    for _ in 0..<5 {
                        deck.advance()
                        verify(!picked.contains(deck.piece) && !deck.repeating && deck.playing)
                        picked.append(deck.piece)
                    }
                    verify(picked[4] == inOrder)
                }
            }
        }
        verify(FlashClient.calls == calls)
        print("PASS queued music responds to likes, withdrawal, skips, privacy, direction and discovery without generation.")
    }

    @MainActor static func checkOpeningModel(_ root: URL) async throws {
        let shelf = FlashShelf(root: root, minimumFreeBytes: 0)
        let store = GeneratorStore(root: root)
        store.client = nil
        store.starting = true
        let requested = FlashClient.silent(7600)
        let key = ListeningMemory.recordingKey(requested)
        await shelf.save(requested)
        store.memory.rememberCached(key, traits: [.guitar, .instrumental])
        store.recent.remember(key: key, title: "昨天的吉他", viaFlash: true, artwork: 0,
                              traits: [.guitar, .instrumental], data: requested)
        verify(store.recent.items.first?.key == key)
        for ms in 8000...8005 {
            let wav = FlashClient.silent(ms)
            store.memory.rememberCached(ListeningMemory.recordingKey(wav), traits: [.piano])
            await shelf.save(wav)
        }
        let turbo = FlashClient.silent(12000)
        let sft = FlashClient.silent(18000)
        for (model, wave) in [(FlashShelf.Source.turbo, turbo), (.sft, sft)] {
            await shelf.save(wave, source: model)
            store.memory.rememberCached(ListeningMemory.recordingKey(wave), traits: [.guitar, .instrumental])
        }
        store.memory.addNote("记住我喜欢吉他纯音乐")
        let calls = FlashClient.calls
        let deck = Deck(shelf: shelf)
        defer { deck.close() }
        await deck.open(store, live: true)
        verify(deck.piece.title == "昨天的吉他" && deck.repeating && deck.playing)
        let first = deck.piece
        store.selected = .turbo
        try await until { deck.bufferedSeconds == 12 }
        verify(deck.piece == first && deck.playing && deck.backupCount == 1)
        deck.advance()
        verify(store.recent.items.first?.key == ListeningMemory.recordingKey(turbo))
        deck.advance()
        verify(deck.buffering && !deck.hasOutput)
        store.selected = .sft
        try await until { deck.hasOutput && deck.playing }
        verify(store.recent.items.first?.key == ListeningMemory.recordingKey(sft))
        verify(deck.bufferedSeconds == 0 && FlashClient.calls == calls)
        print("PASS explicit opening beats six unheard mismatches, model-specific caches keep current and resume LIVE")
    }

    // A completed page can follow a qualified running prefix while a prior
    // song is still playing. It cannot independently admit a new preview.
    @MainActor static func checkPendingPreviewTail(_ root: URL) async throws {
        func silence(_ ms: Int) -> Data { Data(count: ms * 48 * 8) }
        var failures = 0
        let cases = ["bridge", "no-stock", "exact", "split", "paused", "complete-only",
                     "short", "gap", "repeat-zero", "superseded", "master-first", "closed"]
        for name in cases {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: name)
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            FlashClient.receive = nil
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            let opening = FlashClient.silent(8111)
            let spare = FlashClient.silent(7355)
            deck.start(store, live: true, saved: name == "no-stock" ? [opening] : [opening, spare])
            let initial = deck.piece
            let command = "多加点钢琴，80 BPM"
            deck.update(deck.flashRevision(command), note: command)
            try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("80 BPM") && FlashClient.receive != nil }
            guard let feed = FlashClient.receive else { verify(false); return }
            let eligible = ["bridge", "no-stock", "exact", "split", "paused"].contains(name)
            let prefix = name == "short" ? 4999 : name == "exact" ? 5000 : 10000
            if name == "split" {
                await feed(0, silence(4480), true)
                await feed(4480 * 48, silence(5520), true)
            } else if name != "complete-only" {
                await feed(0, silence(prefix), true)
            }
            verify(!deck.previewing && deck.playing && deck.piece == initial && deck.pendingChange)
            let before = deck.resumeBuffer
            verify(before == (name == "complete-only" ? 0 : prefix / 1000))
            if name == "closed" {
                deck.close()
                await feed(prefix * 48, silence(1000), false)
                verify(!deck.hasOutput && deck.history.isEmpty)
                print("PCM-tail", name, "PASS")
                continue
            }
            if name == "superseded" {
                let replacement = "改成 86 BPM"
                deck.update(deck.flashRevision(replacement), note: replacement)
                try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("86 BPM") }
                verify(deck.resumeBuffer == 0)
            }
            if name == "paused" { deck.toggle() }
            let calls = FlashClient.calls
            switch name {
            case "gap": await feed(prefix * 48 + 1, silence(1000), false)
            case "complete-only", "repeat-zero": await feed(0, silence(10000), false)
            default:
                await feed(prefix * 48, silence(10000), false)
                await feed((prefix + 10000) * 48, silence(4000), false)
            }
            let after = deck.resumeBuffer
            verify(deck.piece == initial && deck.pendingChange && !deck.previewing && !deck.ready)
            if name == "paused" {
                verify(!deck.playbackRequested && !deck.playing)
                deck.toggle()
            }
            verify(deck.playing && FlashClient.calls == calls)
            let master = prefix + 14000
            if name == "master-first" {
                FlashClient.deliveries = [master]
                try await until { deck.ready }
            }
            deck.seek(0.97)
            try await until { deck.tick(); return deck.waiting || deck.piece != initial }
            let pcm = deck.previewing, bridge = deck.playingEditBuffer, wait = deck.waiting
            var ok: Bool
            if eligible {
                ok = after == master / 1000 && pcm && !bridge && !wait && deck.playing &&
                    !deck.pendingChange && deck.piece.direction == deck.direction &&
                    deck.gapCount == 0 && FlashClient.calls == calls
                if pcm {
                    try await until { deck.tick(); return deck.progress > 0 }
                    let started = deck.piece
                    verify(!deck.history.contains(started))
                    FlashClient.deliveries = [master]
                    try await until { !deck.previewing && deck.currentKeyForCheck != nil }
                    deck.tick()
                    verify(deck.piece == started && deck.playing && deck.progress > 0 &&
                           deck.history.filter { $0.id == started.id }.count == 1 &&
                           deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(master)))
                }
            } else if name == "master-first" {
                ok = !pcm && !bridge && !wait && !deck.pendingChange &&
                    deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(master))
            } else {
                ok = !pcm && bridge && !wait && deck.pendingChange &&
                    deck.currentKeyForCheck == ListeningMemory.recordingKey(spare)
            }
            print("PCM-tail", name, ok ? "PASS" : "FAIL", "before", before, "after", after,
                  "preview", pcm, "bridge", bridge, "wait", wait, "gaps", deck.gapCount)
            if !ok { failures += 1 }
        }
        try await until { FlashClient.active == 0 }
        print("PCM-tail failures", failures, "of", cases.count)
        verify(failures == 0)
    }

    /// Simulate the transport, not the audio clock. The first prefix is one
    /// millisecond short; the final preview is deliberately missing its tail.
    @MainActor static func checkPreviewPlayback(_ root: URL) async throws {
        func zeros(_ ms: Int) -> Data { Data(count: ms * 48 * 8) }
        FlashClient.deliveries = []
        FlashClient.receive = nil
        defer { FlashClient.deliveries = nil; FlashClient.receive = nil }
        let shelf = FlashShelf(root: root.appending(path: "shelf"), minimumFreeBytes: .max)
        let store = GeneratorStore(root: root.appending(path: "first"))
        let deck = Deck(shelf: shelf)
        defer { deck.close() }
        deck.start(store, live: true)
        try await until { FlashClient.receive != nil }
        let feed = FlashClient.receive!
        await feed(0, zeros(4999), true)
        verify(deck.buffering && deck.resumeBuffer == 4 && !deck.hasOutput)
        deck.toggle()
        await feed(4999 * 48, zeros(1), true)
        verify(!deck.hasOutput && !deck.playbackRequested && deck.resumeBuffer == 5)
        deck.toggle()
        try await until { deck.tick(); return deck.previewing && deck.progress > 0 }
        let original = deck.piece
        verify(deck.history.isEmpty && deck.playing)
        try await until { deck.tick(); return deck.buffering && !deck.playing }
        verify(deck.gapCount == 1 && deck.resumeBuffer == 0)
        FlashClient.deliveries = [7000]
        try await until { !deck.previewing && deck.history == [original] }
        verify(deck.buffering && deck.resumeBuffer == 2 && !deck.playing)
        FlashClient.deliveries = [2999]
        try await until { deck.buffered == 1 }
        verify(deck.buffering && deck.resumeBuffer == 4 && !deck.playing)
        FlashClient.deliveries = [1100]
        try await until { deck.tick(); return deck.playing && deck.progress > 0.72 }
        verify(deck.piece == original && deck.history == [original] && deck.gapCount == 1)
        deck.close()
        await feed(5000 * 48, zeros(3000), false)
        verify(!deck.hasOutput && deck.history.isEmpty)

        // Prepare while another track plays. The prefix may not take over
        // until the old player is detached. A stale callback cannot restart it.
        try await until { FlashClient.active == 0 }
        FlashClient.receive = nil
        let next = GeneratorStore(root: root.appending(path: "second"))
        let other = Deck(shelf: shelf)
        defer { other.close() }
        other.start(next, live: true, saved: [FlashClient.silent(11000)])
        try await until { FlashClient.receive != nil }
        let old = other.piece
        let superseded = FlashClient.receive!
        FlashClient.receive = nil
        other.update(Direction(feel: .calm))
        try await until { FlashClient.receive != nil }
        await superseded(0, zeros(5000), true)
        verify(other.playing && other.piece == old && !other.previewing)
        let current = FlashClient.receive!
        await current(0, zeros(5000), true)
        verify(other.playing && other.piece == old && !other.previewing)
        other.advance()
        try await until { other.tick(); return other.previewing && other.progress > 0 }
        let heard = other.piece
        other.like()
        verify(other.isFavorite && other.favorites.isEmpty)
        other.toggle()
        let position = other.progress
        next.memory.clear()
        verify(!other.isFavorite && !other.playbackRequested && other.piece == heard)
        verify(next.recent.items.isEmpty)
        FlashClient.deliveries = [5000]
        try await until { !other.previewing }
        other.tick()
        verify(!other.playing && other.hasOutput && other.history.isEmpty && other.favorites.isEmpty)
        verify(other.progress == position)
        verify(next.recent.items.isEmpty && !next.memory.hasMemory)
        other.toggle()
        try await until { other.tick(); return other.progress > position + 0.02 }
        verify(other.piece == heard && other.history.isEmpty && !other.isFavorite)
        print("PASS PCM 4.999/5.000 s, pause, real underrun, two-second WAV tail, hold through 4.999 s, exact resume, stale preview, skip, clear and late completion.")
    }

    /// A completed WAV can still have a short tail after the preview
    /// ran dry. The next job can stream before that tail has resumed.
    @MainActor static func checkJoinedPreview(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        func zeros(_ ms: Int) -> Data { Data(count: ms * 48 * 8) }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = []
        FlashClient.receive = nil
        defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
        deck.start(store, live: true)
        try await until { FlashClient.receive != nil }
        let first = FlashClient.receive!
        FlashClient.receive = nil
        await first(0, zeros(5000), true)
        let original = deck.piece
        try await until { deck.tick(); return deck.buffering }
        FlashClient.deliveries = [7000]
        try await until { !deck.previewing && FlashClient.receive != nil }
        verify(deck.resumeBuffer == 2 && deck.buffering && !deck.playing)
        let superseded = FlashClient.receive!
        FlashClient.receive = nil
        await superseded(0, zeros(2999), true)
        verify(deck.buffering && deck.resumeBuffer == 4)
        let revised = Direction().adjustFlash("吉他主奏，钢琴伴奏，纯音乐")
        deck.update(revised)
        try await until { FlashClient.receive != nil }
        let next = FlashClient.receive!
        await superseded(2999 * 48, zeros(5000), true)
        await first(5000 * 48, zeros(5000), false)
        await next(48, zeros(5000), true) // discontinuous prefix
        verify(deck.buffering && deck.resumeBuffer == 2 && !deck.playing)
        await next(0, zeros(2999), true)
        verify(deck.buffering && deck.resumeBuffer == 4 && !deck.playing)
        let gaps = deck.gapCount
        deck.toggle()
        verify(!deck.playbackRequested && deck.buffering && deck.resumeBuffer == 4)
        let calls = FlashClient.calls
        deck.toggle()
        verify(deck.playbackRequested && deck.buffering && !deck.playing)
        await next(2999 * 48, zeros(1), true)
        try await until { deck.tick(); return deck.playing && deck.progress > 0.71 }
        verify(deck.piece == original && deck.history == [original] && !deck.previewing)
        let waits = deck.timing.waitCount
        try await until { deck.tick(); return deck.previewing && deck.progress > 0 }
        verify(deck.piece != original && deck.piece.direction == revised && deck.playing)
        verify(deck.timing.waitCount == waits && deck.gapCount == gaps && FlashClient.calls == calls)
        verify(deck.history == [original] && !deck.repeating && deck.fallbackCount == 0)
        // A waiting short WAV in the queue can use the same prefix rule.
        // Reaching the threshold while paused must not start either track.
        deck.close()
        try await until { FlashClient.active == 0 }
        FlashClient.receive = nil
        let spare = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { spare.close() }
        spare.start(GeneratorStore(root: root.appending(path: "queue")), live: true,
                    saved: [FlashClient.silent(9000)])
        let opening = spare.piece
        spare.advance()
        FlashClient.deliveries = [2000]
        try await until { spare.buffered == 1 && FlashClient.active == 1 && FlashClient.receive != nil }
        let pending = FlashClient.receive!
        spare.toggle()
        await pending(0, zeros(3000), true)
        verify(spare.resumeBuffer == 5 && spare.buffering && !spare.hasOutput && !spare.playbackRequested)
        spare.toggle()
        verify(spare.piece != opening && spare.playing && !spare.previewing && spare.buffered == 0)
        try await until { spare.tick(); return spare.previewing && spare.progress > 0 }
        verify(spare.gapCount == 0 && !spare.buffering && !spare.repeating)
        spare.close()
        try await until { FlashClient.active == 0 }
        FlashClient.receive = nil
        // A short song may expose only 4.48 seconds before completion.
        // A late page alone cannot turn that into a new preview start.
        let short = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { short.close() }
        short.start(GeneratorStore(root: root.appending(path: "short")), live: true)
        try await until { FlashClient.receive != nil }
        let last = FlashClient.receive!
        await last(0, zeros(4480), true)
        await last(4480 * 48, zeros(10000), false)
        verify(!short.hasOutput && short.buffering && !short.previewing)
        FlashClient.deliveries = [24000]
        try await until { short.playing && short.hasOutput }
        verify(!short.previewing && short.history.count == 1)
        print("PASS 2 s WAV tail + 2.999/3 s prefetched PCM, pause, superseded ticket, discontinuity and ordered handoff without a second wait.")
    }

    @MainActor static func checkTrackRules(_ root: URL) async throws {
        let avoid = "这首不喜欢", remember = "以后别再放这首", allow = "这首可以再放了"
        let otherStyle = "今天先别放这种"
        for live in [false, true] {
            let dir = root.appending(path: live ? "live" : "normal")
            let store = GeneratorStore(root: dir)
            store.client = nil
            let memory = store.memory
            let one = FlashClient.silent(18100), two = FlashClient.silent(19100)
            let key = ListeningMemory.recordingKey(one), other = ListeningMemory.recordingKey(two)
            for k in [key, other] { memory.rememberCached(k, traits: [.jazz, .instrumental]) }
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close() }
            deck.start(store, live: live, saved: [one, two])
            let opening = deck.piece
            let before = deck.nextPiece
            verify(deck.currentKeyForCheck == key && deck.bufferedSeconds == 19)
            func submit(_ text: String, temporary: Bool = false, line: Int = #line) {
                guard let edit = deck.editorRevision(text, useGenerator: true, temporary: temporary,
                                                     sessionOnly: temporary) else { verify(false, line: line); return }
                deck.update(edit, note: text, temporary: temporary)
            }
            submit(avoid)
            verify(deck.nextPiece == before && deck.bufferedSeconds == 19 && deck.playing)
            verify(deck.revisionIssue(allow) == nil && memory.excludedRecordings.isEmpty)
            submit(allow)
            verify(deck.revisionIssue(allow) != nil)
            submit(remember, temporary: true)
            verify(memory.excludedRecordings.isEmpty && deck.revisionIssue(allow) == nil)
            submit(remember)
            verify(memory.excludedRecordingKeys == [key] && memory.notes.isEmpty)
            verify(deck.piece == opening && deck.nextPiece == before && deck.direction == Direction())
            deck.advance()
            verify(deck.currentKeyForCheck == other && memory.recentlyHeardKeys.isEmpty)
            deck.replay(opening)
            verify(deck.currentKeyForCheck == key && deck.playing)
            submit(allow)
            verify(memory.excludedRecordings.isEmpty && deck.revisionIssue(allow) != nil)
            submit(otherStyle)
            let request = MusicTrait.parse(deck.direction.request)
            verify(request.excluded.contains(.jazz) && request.traits.contains(.folk))
            verify(deck.direction.sessionOnly && memory.notes.isEmpty && memory.excludedTraits.isEmpty)
            verify(deck.piece == opening && !deck.ready && deck.gapCount == 0)
            deck.update(Direction())
            submit(remember)
            verify(memory.excludedRecordingKeys == [key])
            memory.setEnabled(false)
            submit(avoid)
            submit(allow)
            memory.setEnabled(true)
            verify(memory.excludedRecordingKeys == [key])
            verify(deck.revisionIssue(allow) != nil)
            memory.allowRecording(key)
            memory.setEnabled(false)
            submit(remember)
            verify(deck.revisionIssue(allow) == nil && ListeningMemory(root: dir).excludedRecordings.isEmpty)
            memory.setEnabled(true)
            verify(memory.excludedRecordings.isEmpty)
            deck.close()
            deck.start(store, live: live, saved: [one])
            verify(deck.currentKeyForCheck == key && deck.revisionIssue(allow) != nil)
            deck.close()
            deck.start(store, live: live, saved: [FlashClient.silent(14200)])
            verify(deck.revisionIssue(otherStyle) != nil) // no known genre
        }
        print("PASS recording-only feedback, upgrade, release, manual replay, session genre, no skip votes, paused memory.")
    }

    @MainActor static func checkRejectedDeliveries(_ root: URL) async throws {
        for live in [false, true] {
            for repeated in [false, true] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(repeated)")
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                let rejected = ListeningMemory.recordingKey(FlashClient.silent(7000))
                let accepted = ListeningMemory.recordingKey(FlashClient.silent(8100))
                store.memory.excludeRecording(key: rejected, title: "旧录音")
                let calls = FlashClient.calls
                FlashClient.deliveries = repeated ? [7000, 7000, 8100] : [7000, 8100]
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                deck.start(store, live: live)
                try await until {
                    verify(deck.currentKeyForCheck != rejected && deck.bufferedSeconds == 0)
                    return repeated ? store.generationError != nil : deck.currentKeyForCheck == accepted
                }
                if repeated {
                    try await Task.sleep(for: .milliseconds(160))
                    verify(FlashClient.calls == calls + 2 && !deck.hasOutput && !deck.playing)
                    verify(store.generationError?.contains("已排除") == true)
                } else {
                    verify(deck.playing && !deck.waiting && deck.currentKeyForCheck == accepted)
                }
                verify(store.memory.excludedRecordingKeys == [rejected] && store.memory.notes.isEmpty)
            }
        }
        print("PASS excluded WAV replacement and bounded retry in regular playback and LIVE.")
    }

    @MainActor static func checkPendingDeliveries(_ root: URL) async throws {
        for live in [false, true] {
            for scenario in ["correct", "explicit", "duplicate", "stuck"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(scenario)")
                let recipe = "小提琴主奏，大提琴伴奏"
                let source = Direction().adjustFlash(recipe)
                let roles = ListeningMemory.arrangement(in: source)!
                let traits = MusicTrait.fromPiece(Piece(id: 0, direction: source, viaFlash: true))
                for offset in [2, 1] {
                    let time = Date().addingTimeInterval(-86_400 * Double(offset))
                    let memory = ListeningMemory(root: dir, now: { time })
                    memory.setLiked(true, key: "vote-\(offset)", traits: traits, arrangement: roles)
                }
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                let opening = FlashClient.silent(10200)
                deck.start(store, live: live, saved: [opening])
                if scenario == "explicit" {
                    deck.update(deck.flashRevision(recipe), note: recipe)
                }
                try await until { FlashClient.active == 1 && deck.playing }
                verify(ListeningMemory.arrangement(in: deck.nextPiece.effectiveDirection) == roles)
                let count = FlashClient.calls
                if scenario == "correct" || scenario == "explicit" {
                    store.memory.setCorrected(true, arrangement: roles)
                    FlashClient.deliveries = [7400]
                } else {
                    FlashClient.deliveries = scenario == "stuck" ? [10200, 10200] : [10200]
                }
                if scenario == "stuck" {
                    try await until { store.generationError?.contains("重复录音") == true }
                    try await Task.sleep(for: .milliseconds(160))
                    verify(FlashClient.calls == count + 1 && deck.buffered == 0 && !deck.ready && deck.playing)
                    continue
                }
                let replace = scenario != "explicit"
                if replace {
                    try await until { FlashClient.calls > count }
                    verify(!deck.ready && deck.buffered == 0 && deck.backupCount == 0)
                    verify(store.memory.arrangement(for: ListeningMemory.recordingKey(FlashClient.silent(7400))) == nil)
                    FlashClient.deliveries = [8300]
                }
                try await until { deck.ready }
                verify(deck.playing && deck.currentKeyForCheck == ListeningMemory.recordingKey(opening))
                deck.advance()
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(replace ? 8300 : 7400)))
                verify((ListeningMemory.arrangement(in: deck.piece.effectiveDirection) == roles) == (scenario != "correct"))
                verify(deck.playing && deck.gapCount == 0)
            }
        }
        print("PASS ordinary and LIVE in-flight corrections, explicit arrangements, duplicate replacement and retry bound.")
    }

    // Hold the main actor just across a real end so a listener action can
    // precede the queued callback. No injected successful end in this test.
    @MainActor static func checkRecordingActions(_ root: URL) async throws {
        let songs = [FlashClient.silent(8300), FlashClient.silent(9400)]
        let calls = FlashClient.calls
        for live in [false, true] {
            for action in ["drag", "pause-drag-resume", "replay-drag", "retry"] {
                let dir = root.appending(path: "\(live)-\(action)")
                let store = GeneratorStore(root: dir)
                store.client = nil
                store.warming = true
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                defer { deck.close() }
                deck.start(store, live: live, saved: songs)
                let first = deck.piece
                if action == "replay-drag" { deck.replay(first) }
                let count = deck.automaticPicksForCheck
                guard let player = deck.recordingForCheck, let original = player.delegate else {
                    verify(false); return
                }
                if action == "retry" {
                    original.audioPlayerDidFinishPlaying?(player, successfully: false)
                    deck.seek(0.07)
                    try await Task.sleep(for: .milliseconds(100))
                    verify(deck.error == nil && player.isPlaying)
                    guard let active = player.delegate else { verify(false); return }
                    active.audioPlayerDidFinishPlaying?(player, successfully: false)
                    try await until { deck.error != nil }
                    verify(!deck.playbackRequested && !player.isPlaying)
                    deck.toggle()
                } else {
                    deck.seek(0.947)
                    let deadline = ProcessInfo.processInfo.systemUptime + 2
                    while player.isPlaying && ProcessInfo.processInfo.systemUptime < deadline { usleep(2000) }
                    verify(!player.isPlaying && deck.piece == first && deck.playbackRequested)
                    if action == "pause-drag-resume" { deck.toggle() }
                    deck.seek(0.07)
                    if action == "pause-drag-resume" {
                        verify(!deck.playbackRequested && deck.recordingForCheck?.isPlaying == false)
                        deck.toggle()
                    }
                }
                try await Task.sleep(for: .milliseconds(160))
                deck.tick()
                verify(deck.playing && deck.piece == first && deck.recordingForCheck?.isPlaying == true)
                verify(deck.error == nil && deck.ready && deck.history.count == 1 && deck.gapCount == 0)
                verify(deck.automaticPicksForCheck == count && deck.fallbackCount == 0)
                let start = action == "retry" ? 0.0 : 0.07
                verify(deck.progress > start && deck.progress < start + 0.2)
                verify(store.memory.recentlyHeardKeys.isEmpty && ListeningMemory(root: dir).recentlyHeardKeys.isEmpty)
                deck.seek(0.96)
                try await until { deck.piece != first }
                verify(deck.playing && deck.history.count == 2 && deck.automaticPicksForCheck == count + 1)
                verify(store.memory.recentlyHeardKeys.isEmpty && FlashClient.calls == calls)
                print("PASS recording action", live ? "LIVE" : "ordinary", action)
            }
        }
    }

    // A delivery just after the actual last frame used to be treated as
    // pre-buffered during the lag before AVAudioPlayer's end notification.
    @MainActor static func checkLiveRecordingEnd(_ root: URL) async throws {
        for prepared in [true, false] {
            try await until { FlashClient.active == 0 }
            FlashClient.deliveries = []
            FlashClient.receive = nil
            let dir = root.appending(path: prepared ? "ready" : "late")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            let opening = FlashClient.silent(7600)
            let next = FlashClient.silent(4999)
            var restart: [Double] = []
            deck.onLiveResumeForCheck = { seconds, _ in restart.append(seconds) }
            deck.start(store, live: true, saved: prepared ? [opening, next] : [opening])
            try await until { FlashClient.active == 1 }
            let first = deck.piece
            guard let player = deck.recordingForCheck else { verify(false); return }
            verify(deck.ready == prepared && deck.playing && deck.timing.waitCount == 0)
            if prepared {
                // One isolated refresh inside the minimum fade window
                // must leave the pause action on the original song.
                deck.seek(0.994)
                deck.tick()
                verify(deck.piece == first && player.isPlaying)
                deck.toggle()
                try await Task.sleep(for: .milliseconds(150))
                verify(deck.piece == first && !deck.playbackRequested && !player.isPlaying)
                deck.toggle()
            } else {
                deck.seek(0.96)
            }
            // No further UI ticks. Wait for the media clock itself.
            try await until { !player.isPlaying || player.currentTime >= player.duration }
            try await Task.sleep(for: .milliseconds(80))
            if prepared {
                verify(deck.piece != first && deck.gapCount == 0 && restart.isEmpty)
            } else {
                verify(deck.buffering && deck.gapCount == 1 && deck.timing.waitCount == 1)
                FlashClient.deliveries = [4999]
                try await until { deck.bufferedSeconds == 4 }
                verify(deck.buffering && !deck.hasOutput && restart.isEmpty)
                FlashClient.deliveries = [1]
                try await until { deck.playing && deck.hasOutput }
                verify(restart == [5] && deck.gapCount == 1 && deck.timing.waitCount == 1)
            }
            try await until { (deck.recordingForCheck?.currentTime ?? 0) > 0.4 }
            verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(next))
            verify(deck.playing && deck.history.count == 2 && deck.fallbackCount == 0)
            verify(store.memory.recentlyHeardKeys.isEmpty)
            print("PASS LIVE no-tick recording end", prepared ? "short ready, pause in last 46 ms" : "late 4.999 + 0.001 s")
        }
    }

    // Exercise AVAudioPlayer itself. No UI ticks are required to advance
    // from a completed local recording, and a stale timer is not an end.
    @MainActor static func checkRecordedBoundary(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let calls = FlashClient.calls
        let store = GeneratorStore(root: root)
        store.client = nil
        store.warming = true
        let songs = [FlashClient.silent(7300), FlashClient.silent(7900)]
        let keys = songs.map { ListeningMemory.recordingKey($0) }
        for key in keys {
            store.memory.rememberCached(key, traits: [.guitar, .jazz, .bass], plannedBacking: [.bass])
        }
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close() }
        deck.start(store, live: false, saved: songs)
        let first = deck.piece
        verify(deck.playing && deck.ready && deck.history.count == 1)
        deck.seek(0.96)
        deck.toggle()
        try await Task.sleep(for: .milliseconds(680))
        verify(!deck.playbackRequested && deck.piece == first && deck.history.count == 1)
        deck.toggle()
        let resumed = ProcessInfo.processInfo.systemUptime
        deck.seek(0.42)
        try await Task.sleep(for: .milliseconds(680))
        deck.tick()
        let player = deck.recordingForCheck
        print("Recorded rewind", "elapsed", ProcessInfo.processInfo.systemUptime - resumed,
              "expected", first.id, "current", deck.piece.id, "playing", deck.playing,
              "audio", player?.isPlaying == true, "seconds", player?.currentTime ?? -1,
              "duration", player?.duration ?? -1, "progress", deck.progress, "waiting", deck.waiting,
              "history", deck.history.count, "ready", deck.ready, "error", deck.error ?? "-")
        verify(deck.playing && deck.piece == first && (0.42..<0.8).contains(deck.progress))
        verify(player?.isPlaying == true)
        deck.seek(0.96)
        try await until { deck.piece != first }
        let second = deck.piece
        try await Task.sleep(for: .milliseconds(450))
        deck.tick()
        verify(deck.playing && deck.piece == second && deck.progress > 0 && deck.history.count == 2)
        verify(deck.fallbackCount == 0 && deck.gapCount == 0)
        guard let key = deck.currentKeyForCheck else { verify(false); return }
        deck.like()
        let canFollow = deck.canFollow(second)
        print("Recorded boundary favorite", deck.isFavorite, "follow", canFollow,
              "pending", deck.waitingForFavoriteSpace(second), deck.favoriteIssue ?? "-")
        verify(deck.isFavorite)
        verify(canFollow)
        deck.seek(0.96)
        store.memory.clear()
        verify(deck.piece == second && deck.playing && deck.history.isEmpty && deck.isFavorite)
        verify(!deck.canFollow(second) && !deck.canFollow(deck.favorites[0]))
        try await until { deck.waiting && !deck.hasOutput }
        verify(deck.playbackRequested && deck.fallbackCount == 0 && deck.history.isEmpty)
        verify(store.recent.items.isEmpty && !store.memory.hasMemory)
        deck.replay(deck.favorites[0])
        try await until { deck.tick(); return deck.playing && deck.progress > 0.01 }
        verify(deck.currentKeyForCheck == key && deck.isFavorite && !deck.canFollow(deck.piece))
        let row = store.recent.items.first
        verify(row?.key == key && row?.traits.isEmpty == true && (row?.plannedBacking ?? []).isEmpty)
        verify(store.memory.tags(for: key).isEmpty && FlashClient.calls == calls)
        let dir = root.appending(path: "detached")
        let waiting = GeneratorStore(root: dir)
        waiting.client = nil
        waiting.warming = true
        waiting.memory.rememberCached(keys[0], traits: [.guitar, .jazz, .bass], plannedBacking: [.bass])
        let live = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
        defer { live.close() }
        live.start(waiting, live: true, saved: [songs[0]])
        live.like()
        let saved = live.favorites[0]
        verify(live.canFollow(saved))
        live.advance()
        try await until { live.waiting && !live.hasOutput }
        verify(live.isFavorite && live.currentKeyForCheck == keys[0])
        waiting.memory.clear()
        verify(!live.canFollow(saved) && !live.canFollow(live.favorites[0]) && live.history.isEmpty)
        live.replay(live.favorites[0])
        try await until { live.tick(); return live.playing && live.progress > 0.01 }
        let replayed = waiting.recent.items.first
        verify(replayed?.key == keys[0] && replayed?.traits.isEmpty == true && (replayed?.plannedBacking ?? []).isEmpty)
        verify(FlashClient.calls == calls)
        print("PASS clear while LIVE waits after a skip removes stale tags from an explicitly replayed favorite")
        print("PASS natural handoff without UI ticks, pause, seek, no repeat after clear, favorite replay without erased traits")
        try await checkRecordingActions(root.appending(path: "actions"))
        try await checkLiveRecordingEnd(root.appending(path: "live-end"))
    }

    @MainActor static func checkSpokenScope(_ root: URL) async throws {
        for live in [false, true] {
            let declaration = "记住我喜欢男声"
            for (index, raw) in [declaration + "今晚试试女声", "今晚请换女声，但" + declaration,
                                 "Tonight play female vocals but Remember I like male vocals"].enumerated() {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(index)")
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                let first = FlashClient.silent(18000), earlier = FlashClient.silent(12000)
                store.memory.rememberCached(ListeningMemory.recordingKey(earlier), traits: [.maleVoice])
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                deck.start(store, live: live, saved: [first,earlier])
                let original = deck.piece
                let preloaded = deck.nextPiece
                verify(deck.ready && deck.playing)
                for _ in 0..<2 {
                    let preview = deck.editorRevision(raw, useGenerator: true, temporary: false, sessionOnly: true)
                    verify(preview?.sessionOnly == true && deck.nextPiece == preloaded && store.memory.notes.isEmpty)
                }
                guard let edit = deck.editorRevision(raw, useGenerator: true, temporary: false, sessionOnly: true)
                else { verify(false); return }
                deck.update(edit, note: raw)
                verify(deck.piece == original && deck.playing && !deck.onlyNextTrack && !deck.ready)
                verify(deck.bufferedSeconds == 0 && store.memory.declaredTraits == [.maleVoice])
                try await until { FlashClient.active == 1 && FlashClient.lastCaption.hasPrefix("Soft intimate female vocal") }
                verify(!FlashClient.lastCaption.contains("今晚") && !FlashClient.lastLyrics.isEmpty)
                FlashClient.deliveries = [10900]
                try await until { deck.ready }
                let promised = deck.nextPiece
                verify(promised.direction.sessionOnly && deck.piece == original)
                deck.advance()
                verify(deck.playing && deck.piece == promised && deck.gapCount == 0)
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(10900)))
                let reopened = ListeningMemory(root: dir)
                verify(reopened.declaredTraits == [.maleVoice] && reopened.notes.count == 1)
                let next = reopened.personalized(Direction(vocalLanguage: .mandarin), index: 0, flash: true)
                verify(next?.request.contains("男声") == true && !reopened.notes[0].text.contains("今晚"))
            }
        }
        print("PASS spoken mixed time scope: previews leave the queue alone, female next, declared male on reload")
    }

    @MainActor static func checkScopeCorrection(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "regular")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            store.memory.setLiked(true, key: "source", traits: [.calm, .jazz])
            deck.start(store, live: live, saved: [FlashClient.silent(18200)])
            let opening = deck.piece
            func submit(_ text: String, line: Int = #line) {
                let instruction = MusicInstruction(text)
                guard let value = deck.editorRevision(text, useGenerator: true, temporary: false,
                    sessionOnly: instruction.scope == .session ||
                        (instruction.scope == .automatic && deck.direction.sessionOnly)) else {
                    verify(false, line: line)
                    return
                }
                deck.update(value, note: text)
                verify(deck.direction == value, line: line)
            }
            submit("再慢一点")
            let base = deck.direction
            verify(base.targetBPM == 54 && base.request.contains("爵士"))
            FlashClient.deliveries = [13100]
            try await until { deck.ready }
            let initial = deck.nextPiece
            let once = "只改下一首，女声，90 BPM，之后照旧"
            submit(once)
            let target = deck.direction
            verify(deck.onlyNextTrack && target.targetBPM == 90 && target.request.contains("爵士"))
            for line in ["仅这次多加钢琴", "就这次多加钢琴", "今天通勤想听吉他", "别记录，今晚多加钢琴",
                         "这趟通勤先不要鼓", "just for now, more piano"] {
                let edit = deck.flashRevision(line)
                verify(!deck.targetsSingleTrack(line) && edit.sessionOnly && edit.targetBPM == 54)
                verify(!edit.request.contains("女声") && deck.direction == target && deck.onlyNextTrack)
            }
            for line in ["再慢一点", "别记录，钢琴少一点", "下一首只要钢琴"] {
                verify(deck.targetsSingleTrack(line))
            }
            FlashClient.deliveries = [10400]
            try await until { deck.ready }
            let overlay = deck.nextPiece
            let stock = deck.bufferedSeconds
            verify(overlay.direction == target && stock == 23)
            store.memory.setCorrected(true, trait: .flute)
            store.memory.setUsesTimeOfDay(false)
            verify(deck.onlyNextTrack && deck.nextPiece == overlay && deck.bufferedSeconds == stock)
            store.memory.setCorrected(true, trait: .jazz)
            verify(deck.onlyNextTrack && deck.direction.targetBPM == 90 && deck.direction.request.contains("女声"))
            verify(!deck.direction.request.contains("爵士") && !deck.ready && deck.bufferedSeconds == 0)
            verify(deck.piece == opening && deck.playing && deck.history == [opening])
            // Releasing the correction should recover both prepared WAVs.
            store.memory.setCorrected(false, trait: .jazz)
            verify(deck.nextPiece == overlay && deck.bufferedSeconds == stock)
            store.memory.setCorrected(true, trait: .jazz)
            try await until { FlashClient.lastCaption.contains("90 BPM") && !FlashClient.lastCaption.contains("爵士") }
            FlashClient.deliveries = [10100]
            try await until { deck.ready }
            let corrected = deck.nextPiece
            verify(corrected != overlay && corrected.direction == deck.direction)
            deck.advance()
            verify(!deck.onlyNextTrack && deck.piece == corrected && deck.playing && deck.gapCount == 0)
            verify(deck.direction.targetBPM == 54 && !deck.direction.request.contains("爵士"))
            verify(deck.nextPiece != initial && !deck.ready && deck.bufferedSeconds == 0)
            submit(once)
            store.memory.setEnabled(false)
            verify(!deck.onlyNextTrack && deck.piece == corrected && deck.playing)
        }
        try await until { FlashClient.active == 0 }
        print("PASS single-song scope, corrected borrowed style and return, eligible queue reuse, paused memory and preview.")
    }

    // Widening a request changes the song after it, even when the editor
    // previews exactly the same plan. Keep a matching render or prepared WAV.
    @MainActor static func checkWiderScope(_ root: URL) async throws {
        for live in [false, true] {
            for staged in [false, true] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(staged)")
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                deck.start(store, live: live, saved: [FlashClient.silent(12500)])
                let intro = deck.piece
                verify(deck.editorRevision("只改下一首，速度不变", useGenerator: true, temporary: false,
                                           sessionOnly: true) == nil)
                func submit(_ text: String, line: Int = #line) {
                    guard let plan = deck.editorRevision(text, useGenerator: true, temporary: false,
                                                         sessionOnly: MusicInstruction(text).scope == .session)
                    else { verify(false, line: line); return }
                    deck.update(plan, note: text)
                    verify(plan == deck.direction, line: line)
                }
                submit("吉他主奏，钢琴伴奏，72 BPM，纯音乐")
                let notes = store.memory.notes.map(\.text)
                FlashClient.deliveries = [7200]
                try await until { deck.ready }
                let old = deck.nextPiece
                let edit = staged ? "换个风格，改成爵士，88 BPM" : "伴奏轻一点"
                let before = FlashClient.calls
                submit("只改下一首，" + edit)
                let target = deck.direction
                verify(deck.onlyNextTrack && !deck.ready && target.sessionOnly)
                try await until { FlashClient.calls > before && FlashClient.active == 1 }
                if staged {
                    let sent = FlashClient.calls
                    FlashClient.deliveries = [8900]
                    try await until { deck.ready }
                    if live { try await until { FlashClient.calls > sent && FlashClient.active == 1 } }
                    verify(deck.bufferedSeconds == 16 && deck.nextPiece.direction == target)
                }
                let calls = FlashClient.calls
                submit((staged ? "今晚" : "仅这次") + edit)
                verify(!deck.onlyNextTrack && deck.direction == target && deck.piece == intro && deck.playing)
                verify(deck.bufferedSeconds == (staged ? 8 : 0))
                if !staged { FlashClient.deliveries = [8900] }
                try await until { deck.ready }
                deck.advance()
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(8900)))
                verify(deck.piece.direction == target && deck.direction == target && !deck.ready)
                try await until { FlashClient.calls > calls && FlashClient.active == 1 }
                verify(FlashClient.calls == calls + 1)
                verify(FlashClient.lastCaption.contains(staged ? "88 BPM" : "single soft, low chord"))
                FlashClient.deliveries = [9100]
                try await until { deck.ready }
                deck.advance()
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(9100)))
                verify(deck.piece != old && deck.piece.direction == target && deck.playing && deck.gapCount == 0)
                verify(store.memory.notes.map(\.text) == notes)
            }
        }
        print("PASS one-song to session scope, retained mix render and style WAV, no old return or extra submission.")
    }

    @MainActor static func checkNamedReturn(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "regular")
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            let original = Direction().adjustFlash("英文男声，爵士，96 BPM，3/4拍，G大调，36秒")
            deck.start(store, live: live)
            deck.update(original)
            let before = FlashClient.calls
            store.client = FlashClient()
            try await until { FlashClient.calls == before + 1 }
            FlashClient.deliveries = [36010]
            try await until { deck.playing && FlashClient.calls == before + 2 }
            let playing = deck.recordingForCheck
            let instruction = "先听一首纯音乐，之后女声照旧"
            func request() {
                guard let preview = deck.editorRevision(instruction, useGenerator: true, temporary: false,
                                                        sessionOnly: true) else { verify(false); return }
                deck.update(preview, note: instruction)
                verify(deck.onlyNextTrack && deck.plannedAfterSingle == "女声")
            }
            request()
            deck.cancelSingleTrack()
            verify(!deck.onlyNextTrack && deck.plannedAfterSingle == nil && deck.direction == original)
            try await until { FlashClient.active == 1 && FlashClient.controls?.language == "en" }
            let start = FlashClient.calls
            request()
            try await until { FlashClient.calls == start + 1 && FlashClient.lastLyrics.isEmpty }
            FlashClient.deliveries = [36020]
            try await until { deck.ready }
            if !live { deck.setLive(true) }
            try await until { FlashClient.calls == start + 2 && FlashClient.active == 1 }
            let seed = FlashClient.lastSeed
            verify(FlashClient.controls?.language == "en" && FlashClient.lastCaption.contains("female"))
            verify(FlashClient.controls?.key == "G major" && FlashClient.controls?.beats == 3)
            deck.setLive(false)
            if live { deck.setLive(true) }
            verify(deck.playing && deck.recordingForCheck === playing)
            deck.advance()
            try await until { deck.playing && !deck.onlyNextTrack && deck.piece.flashPrompt().lyrics.isEmpty }
            verify(deck.direction.vocalLanguage == .english && deck.direction.bpm == 96)
            verify(deck.direction.targetSeconds == 36 && deck.plannedAfterSingle == nil)
            FlashClient.deliveries = [36030]
            try await until { deck.ready }
            let next = deck.nextPiece.flashPrompt()
            verify(next.seed == seed && next.language == "en" && next.caption.contains("female"))
            verify(next.bpm == 96 && next.duration == 36 && deck.gapCount == 0)
            deck.advance()
            verify(deck.playing && deck.piece.flashPrompt() == next)
            verify(store.memory.notes.isEmpty && ListeningMemory(root: dir).notes.isEmpty)
        }
        print("PASS named return survives mode change, cancel restores original singer and language; no learned note.")
    }

    @MainActor static func checkSingleTrack(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "regular")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            deck.start(store, live: live, saved: [FlashClient.silent(17200)])
            let intro = deck.piece
            func preview(_ text: String) -> Direction? {
                deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: false)
            }
            func submit(_ text: String, line: Int = #line) {
                guard let value = preview(text) else { verify(false, line: line); return }
                deck.update(value, note: text)
                verify(deck.direction == value, line: line)
            }
            for invalid in ["只改下一首，之后照旧", "这首不喜欢，只改下一首，清空记忆", "取消下一首调整",
                            "还是换回来", "别再这样", "这首例外，记住女声", "还是换回来，80 BPM",
                            "只改下一首，记住我喜欢钢琴", "清空记忆，只改下一首女声"] {
                verify(preview(invalid) == nil && deck.revisionIssue(invalid) != nil)
                deck.update(deck.flashRevision(invalid), note: invalid)
                verify(!deck.onlyNextTrack && deck.direction == Direction() && store.memory.notes.isEmpty)
                verify(deck.revisionIssue("这首可以再放了") != nil && store.memory.enabled)
            }
            submit("吉他主奏，钢琴伴奏，72 BPM，3/4拍，纯音乐")
            let base = deck.direction
            let notes = store.memory.notes.map(\.text)
            verify(base.bpm == 72 && !notes.isEmpty)
            FlashClient.deliveries = [11500]
            try await until { deck.ready }
            let original = deck.nextPiece
            let change = "只改下一首，女声，90 BPM，之后照旧"
            let exception = "就这一首，女声，90 BPM"
            verify(preview(exception) == preview(change))
            submit(exception)
            verify(deck.onlyNextTrack && deck.piece == intro && deck.playing)
            verify(preview("别再这样") == nil && preview("还是换回来，钢琴多一点") == nil)
            submit("还是换回来")
            verify(deck.direction == base && !deck.onlyNextTrack && deck.nextPiece == original)
            verify(store.memory.notes.map(\.text) == notes && deck.piece == intro)
            print("PASS natural one-song exception cancellation restores original stock", live)
            verify(preview(change)?.sessionOnly == true && deck.nextPiece == original && !deck.onlyNextTrack)
            submit(change)
            verify(deck.onlyNextTrack && deck.bufferedSeconds == 0 && !deck.ready)
            submit("下一首照旧")
            verify(!deck.onlyNextTrack && deck.direction == base && deck.nextPiece == original)
            submit(change)
            submit("再慢一点")
            let target = deck.direction
            verify(target.bpm == 84 && target.sessionOnly && deck.onlyNextTrack && deck.piece == intro)
            verify(target.renderedMeter == "3/4" && store.memory.notes.map(\.text) == notes)
            try await until { FlashClient.lastCaption.contains("84 BPM") }
            let submitted = FlashClient.calls
            FlashClient.deliveries = [9200]
            try await until { deck.ready }
            let promised = deck.nextPiece
            verify(promised.direction == target && deck.bufferedSeconds == 20 && deck.piece == intro && deck.playing)
            if live {
                try await until { FlashClient.calls > submitted }
                verify(FlashClient.lastCaption.contains("72 BPM") && FlashClient.lastLyrics.isEmpty)
                FlashClient.deliveries = [10200]
                try await until { deck.bufferedSeconds == 30 }
                verify(deck.nextPiece == promised)
            }
            deck.replay(intro)
            verify(deck.onlyNextTrack && deck.nextPiece == promised && deck.piece == intro)
            deck.toggle()
            deck.advance()
            verify(deck.onlyNextTrack && !deck.playbackRequested && deck.nextPiece == promised)
            deck.toggle()
            try await until { deck.piece == promised && deck.playing }
            verify(!deck.onlyNextTrack && deck.direction == base && deck.nextPiece == original)
            deck.advance()
            verify(deck.piece == original && deck.playing && deck.direction == base && deck.gapCount == 0)
            verify(store.memory.notes.map(\.text) == notes)
            submit(change)
            submit("今晚多加钢琴")
            verify(!deck.onlyNextTrack && deck.direction.bpm == 72 && !deck.direction.request.contains("女声"))
            submit("仅下一首女声")
            submit("记住我喜欢爵士")
            verify(!deck.onlyNextTrack && !deck.direction.request.contains("女声"))
            submit("只改下一首，换个风格，88 BPM")
            verify(deck.onlyNextTrack && deck.direction.bpm == 88)
            store.memory.forget(store.memory.notes.first!.id)
            verify(!deck.onlyNextTrack && deck.direction.targetBPM != 88 && deck.piece == original && deck.playing)
            submit("这首不喜欢，只改下一首，96 BPM")
            verify(deck.onlyNextTrack && deck.direction.bpm == 96 && deck.revisionIssue("这首可以再放了") == nil)
            deck.cancelSingleTrack()
            verify(!deck.onlyNextTrack && deck.direction.targetBPM != 96 && deck.revisionIssue("这首可以再放了") == nil)
            submit("下一首 70 BPM，之后照旧")
            store.memory.clear()
            verify(!deck.onlyNextTrack && deck.direction == Direction() && store.memory.notes.isEmpty)
            verify(deck.piece == original && deck.playing)
        }
        print("PASS one-song previews, cancellation, multi-turn edits, replay and pause, LIVE return renders, scope replacements, forget and clear.")
    }

    @MainActor static func checkSingleTrackStream(_ root: URL) async throws {
        for mode in ["target", "return", "short", "duplicate"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: mode)
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            FlashClient.receive = nil
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            let intro = FlashClient.silent(18000)
            deck.start(store, live: mode != "duplicate", saved: [intro])
            let change = "只改下一首，88 BPM，女声"
            deck.update(deck.flashRevision(change), note: change)
            let target = deck.direction
            try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("88 BPM") }
            if mode == "duplicate" {
                let calls = FlashClient.calls
                FlashClient.deliveries = [18000,18000]
                try await until { store.generationError?.contains("重复录音") == true }
                verify(deck.onlyNextTrack && deck.playing && !deck.ready && FlashClient.calls == calls + 1)
                continue
            }
            guard let feed = FlashClient.receive else { verify(false); return }
            FlashClient.receive = nil
            deck.advance()
            verify(deck.onlyNextTrack && deck.buffering && !deck.playing)
            if mode == "target" {
                await feed(0, Data(count: 4 * 48000 * 8), true)
                verify(deck.buffering && deck.onlyNextTrack && deck.resumeBuffer == 4)
                await feed(4 * 48000, Data(count: 48000 * 8), true)
                try await until { deck.previewing && deck.playing }
                verify(!deck.onlyNextTrack && deck.piece.direction == target && deck.direction == Direction())
                let next = "仅下一首纯音乐，72 BPM"
                deck.update(deck.flashRevision(next), note: next)
                await feed(5 * 48000, Data(count: 48000 * 8), true)
                FlashClient.deliveries = [6000]
                try await until { !deck.previewing && FlashClient.lastCaption.contains("72 BPM") }
                verify(deck.onlyNextTrack && deck.direction.bpm == 72 && deck.piece.direction == target && deck.playing)
            } else {
                FlashClient.deliveries = [4000]
                try await until { deck.ready && FlashClient.receive != nil }
                verify(deck.buffering && deck.resumeBuffer == 4 && deck.onlyNextTrack)
                let successor = FlashClient.receive!
                if mode == "short" {
                    FlashClient.deliveries = [1000]
                } else {
                    await successor(0, Data(count: 48000 * 8), true)
                }
                try await until { deck.playing && deck.piece.direction == target }
                verify(deck.direction == Direction() && !deck.onlyNextTrack && deck.resumeBuffer == 1)
                if mode == "return" {
                    await successor(48000, Data(count: 4 * 48000 * 8), true)
                    verify(deck.resumeBuffer == 5)
                }
                deck.advance()
                verify(deck.playing && deck.piece.direction == Direction() && deck.previewing == (mode == "return"))
            }
            verify(store.memory.notes.isEmpty && deck.gapCount == 0)
        }
        print("PASS one-song PCM to WAV, newer pending change, 4+1 s WAV or PCM restart, duplicate retry bound.")
    }

    @MainActor static func checkTrackEdits(_ root: URL) async throws {
        for live in [false, true] {
            for mode in ["spoken", "toggle", "private", "paused", "preference", "style", "reverse", "undo"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(mode)")
                let store = GeneratorStore(root: dir)
                let memory = store.memory
                if mode == "paused" { memory.setEnabled(false) }
                let intro = FlashClient.silent(14000), stock = FlashClient.silent(16400)
                let key = ListeningMemory.recordingKey(intro)
                memory.rememberCached(key, traits: [.jazz, .instrumental])
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.start(store, live: live, saved: [intro,stock])
                try await until { FlashClient.active == 1 }
                let submitted = FlashClient.calls
                let early = deck.nextPiece
                let temporary = mode == "toggle"
                func preview(_ text: String) -> Direction? {
                    deck.editorRevision(text, useGenerator: true, temporary: temporary, sessionOnly: false)
                }
                for bad in ["以后别放这首，下一首", "这首不喜欢，下一首清空记忆",
                            "这首不喜欢，暂停记忆", "以后别放这首，下一首还是刚才那个好"] {
                    verify(preview(bad) == nil && deck.revisionIssue(bad) != nil)
                    deck.update(deck.flashRevision(bad), note: bad)
                    verify(deck.direction == Direction() && deck.nextPiece == early && deck.bufferedSeconds == 16)
                    verify(memory.enabled == (mode != "paused") && memory.notes.isEmpty && memory.excludedRecordings.isEmpty)
                    verify(deck.revisionIssue("这首可以再放了") != nil && FlashClient.calls == submitted)
                }
                let edit: String
                switch mode {
                case "preference": edit = "这首不喜欢，记住我喜欢民谣"
                case "style": edit = "这首不喜欢，下一首换个风格，72 BPM，纯音乐"
                case "private": edit = "以后别放这首，下一首钢琴多一点，72 BPM，别记录"
                case "reverse": edit = "下一首钢琴多一点，72 BPM，这首我不喜欢"
                default: edit = "以后别放这首歌下一首钢琴多一点，72 BPM"
                }
                guard let target = preview(edit) else { verify(false); return }
                verify(target == preview(edit) && deck.direction == Direction() && memory.notes.isEmpty)
                verify(deck.currentKeyForCheck == key && memory.excludedRecordings.isEmpty && deck.bufferedSeconds == 16)
                verify(deck.recordingFeedback(edit, temporary: temporary)?.canLimitToSession ==
                    ["spoken", "preference", "toggle", "undo"].contains(mode))
                deck.update(target, note: edit, temporary: temporary)
                verify(deck.currentKeyForCheck == key && deck.playing && !deck.waiting && deck.direction == target)
                verify(!deck.ready && deck.bufferedSeconds == 0 && deck.direction.sessionOnly == (mode != "preference"))
                verify(memory.excludedRecordingKeys == (["spoken", "undo"].contains(mode) ? [key] : []))
                if mode == "undo" {
                    let undo = "这首可以再放了"
                    verify(deck.revisionIssue("这次允许再放这首") != nil)
                    verify(deck.editorRevision(undo, useGenerator: true, temporary: true, sessionOnly: true) == nil)
                    verify(deck.revisionIssue(undo) == nil)
                    deck.update(deck.flashRevision(undo), note: undo)
                    verify(memory.excludedRecordings.isEmpty && deck.direction == target && deck.currentKeyForCheck == key)
                }
                let notes = mode == "preference" ? ["记住我喜欢民谣"] : []
                verify(memory.notes.map(\.text) == notes && memory.likedCount == 0)
                if mode == "preference" {
                    verify(memory.declaredTraits.contains(.folk))
                } else {
                    verify(target.targetBPM == 72)
                    if mode == "style" {
                        let tags = MusicTrait.learnable(from: target.request)
                        // 72 BPM selects the slow alternative list.
                        verify(!tags.contains(.jazz) && tags.contains(.classical) && tags.contains(.instrumental))
                    } else { verify(target.piano == .more) }
                }
                try await until { FlashClient.calls > submitted }
                verify(!FlashClient.lastCaption.contains("这首") && !FlashClient.lastCaption.contains("下一首"))
                if mode != "preference" { verify(FlashClient.lastCaption.contains("72 BPM")) }
                FlashClient.deliveries = [9200]
                try await until { deck.ready }
                verify(deck.nextPiece.direction == target && deck.bufferedSeconds == 9)
                deck.advance()
                verify(deck.piece.direction == target && deck.playing && deck.gapCount == 0)
                let disk = ListeningMemory(root: dir)
                if !disk.enabled { disk.setEnabled(true) }
                verify(disk.excludedRecordingKeys == (mode == "spoken" ? [key] : []))
                verify(disk.notes.map(\.text) == notes && disk.recentlyHeardKeys.isEmpty)
            }
        }
        print("PASS 16 combined feedback turns, invalid submissions, privacy, explicit preference, undo and real queue handoffs.")
    }

    @MainActor static func checkTrackRulePreview(_ root: URL, combined: Bool = false) async throws {
        for mode in ["save", "skip", "cancel", "pause"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: mode)
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            FlashClient.receive = nil
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            deck.start(store, live: true)
            try await until { FlashClient.receive != nil }
            let feed = FlashClient.receive!
            FlashClient.receive = nil
            await feed(0, Data(count: 5 * 48000 * 8), true)
            try await until { deck.tick(); return deck.previewing && deck.playing }
            let started = deck.piece
            let block = combined ? "以后别再放这首，下一首民谣，72 BPM，纯音乐" : "以后别再放这首"
            verify(deck.recordingFeedback(block, temporary: false)?.hint.contains("生成后") == true)
            let calls = FlashClient.calls
            deck.update(deck.flashRevision(block), note: block)
            verify(store.memory.excludedRecordings.isEmpty && deck.piece == started && deck.playing)
            if combined {
                verify(deck.direction.sessionOnly && deck.direction.targetBPM == 72)
                await feed(5 * 48000, Data(count: 48000 * 8), false)
                verify(deck.previewing && deck.playing && deck.piece == started && FlashClient.calls == calls)
            }
            if mode == "skip" {
                deck.advance()
                try await until { FlashClient.receive != nil }
                await feed(5 * 48000, Data(count: 48000 * 8), false)
            } else if mode == "pause" {
                store.memory.setEnabled(false)
            } else if mode == "cancel" {
                let allow = "恢复自动播放这首"
                deck.update(deck.flashRevision(allow), note: allow)
            }
            FlashClient.deliveries = [7200]
            let key = ListeningMemory.recordingKey(FlashClient.silent(7200))
            try await until { deck.tick(); return deck.currentKeyForCheck == key && deck.playing }
            let memory = ListeningMemory(root: dir)
            if !memory.enabled { memory.setEnabled(true) }
            verify(memory.excludedRecordingKeys == (mode == "save" ? [key] : []))
            verify(memory.notes.isEmpty && memory.likedCount == 0)
            if combined {
                try await until { FlashClient.calls > calls }
                verify(deck.direction.sessionOnly && deck.direction.targetBPM == 72)
                verify(FlashClient.lastCaption.contains("72 BPM") && FlashClient.lastCaption.contains("民谣"))
                verify(FlashClient.lastLyrics.isEmpty && !FlashClient.lastCaption.contains("这首"))
            }
        }
        print("PASS LIVE exact WAV identity on completion, discard on skip, cancellation and pause. Combined", combined)
    }

    @MainActor static func checkReplayBoundary(_ root: URL) async throws {
        // Deliberately do not call tick(). A user action between ticks must
        // close the last interval of actual audio without inventing an end.
        for action in ["pause", "close", "web", "replace", "quick", "seek", "private"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: action)
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            let audio = FlashClient.silent(2500)
            let key = ListeningMemory.recordingKey(audio)
            store.memory.rememberCached(key, traits: [.jazz])
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, saved: [FlashClient.silent(9200), audio])
            let first = deck.piece
            deck.advance()
            let song = deck.piece
            verify(deck.currentKeyForCheck == key && deck.playing)
            if action == "private" { store.memory.setEnabled(false) }
            deck.replay(song)
            if action == "seek" { deck.seek(0.6) }
            let qualifies = !["seek", "quick", "private"].contains(action)
            try await Task.sleep(for: .milliseconds(action == "quick" || action == "seek" ? 350 : 2170))
            verify(deck.piece == song && deck.playing && store.memory.recentlyHeardKeys.isEmpty)
            switch action {
            case "pause":
                let text = "只改下一首，吉他主奏，72 BPM"
                deck.update(deck.flashRevision(text), note: text)
                deck.toggle()
                verify(deck.onlyNextTrack && !deck.playbackRequested)
            case "web": deck.pauseForWebPlayer()
            case "replace": deck.replay(first)
            case "close": deck.close()
            default: deck.toggle()
            }
            if action == "private" { store.memory.setEnabled(true) }
            let loaded = ListeningMemory(root: dir)
            verify(loaded.recentlyHeardKeys == (qualifies ? [key] : []))
            verify(loaded.insights.first?.evidence == (qualifies ? "重听 1 次" : nil))
            verify(loaded.affinity(for: key, traits: [.jazz]) >= 0)
        }
        print("PASS replay boundary before pause, close, Web playback and library replacement, plus short, scrub and privacy controls.")
    }

    @MainActor static func checkPreviewIntent(_ root: URL) async throws {
        // One earlier skip alone is insufficient. Only a real second skip,
        // not advancing to hear a committed edit, can cool this style.
        for action in ["submit", "cancel", "preview", "ordinary"] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: action)
            let store = GeneratorStore(root: dir)
            let memory = store.memory
            memory.setLiked(true, key: "prior", traits: [.rock, .instrumental])
            memory.skipPreview(traits: [.rock, .instrumental])
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            FlashClient.receive = nil
            defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
            deck.start(store, live: true)
            try await until { FlashClient.receive != nil }
            let feed = FlashClient.receive!
            await feed(0, Data(count: 5 * 48000 * 8), true)
            try await until { deck.tick(); return deck.previewing && deck.progress >= 0.032 }
            let item = deck.piece
            verify(MusicTrait.fromPiece(item).contains(.rock))
            let text = "只改下一首，72 BPM，纯音乐"
            if action != "ordinary" {
                let value = deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: false)
                verify(value != nil)
                if action != "preview" { deck.update(value!, note: text) }
                if action == "cancel" { deck.cancelSingleTrack() }
            }
            verify(deck.piece == item && deck.previewing && deck.playing)
            deck.advance()
            let affinity = memory.affinity(for: "another", traits: [.rock])
            verify(action == "submit" ? affinity > 0 : affinity < 0)
            verify(memory.recentlyHeardKeys.isEmpty && memory.notes.isEmpty)
            verify(ListeningMemory(root: dir).affinity(for: "another", traits: [.rock]) > 0)
        }
        print("PASS LIVE unfinished PCM, one prior skip, directed transition neutral, cancelled or preview-only edits preserve real skip.")
    }

    @MainActor static func checkPreviewFeedback(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let memory = store.memory
        memory.setLiked(true, key: "prior", traits: [.rock, .instrumental])
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = []
        FlashClient.receive = nil
        defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
        deck.start(store, live: true)
        let prior = memory.insights.map(\.evidence)
        func affinity() -> Double { memory.affinity(for: "another", traits: [.rock]) }
        for attempt in 1...2 {
            try await until { FlashClient.receive != nil }
            let feed = FlashClient.receive!
            FlashClient.receive = nil
            await feed(0, Data(count: 5 * 48000 * 8), true)
            try await until { deck.tick(); return deck.previewing && deck.progress >= 0.032 }
            let item = deck.piece
            verify(MusicTrait.fromPiece(item).contains(.rock))
            deck.advance()
            verify(affinity() * (attempt == 1 ? 1 : -1) > 0)
            await feed(5 * 48000, Data(count: 48000 * 8), false)
            verify(deck.history.isEmpty && store.recent.items.isEmpty && memory.insights.map(\.evidence) == prior)
        }
        verify(memory.personalized(Direction(), index: 0, flash: true) == nil)
        verify(ListeningMemory(root: root).affinity(for: "another", traits: [.rock]) > 0)
        deck.close()
        verify(affinity() > 0)
        print("PASS two audible preview skips steer only this session. No fake history, persistent votes or stale audio.")
    }

    @MainActor static func checkConstrainedQueue(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        for live in [false, true] {
            let dir = root.appending(path: String(live))
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close() }
            let tags: [Set<MusicTrait>] = [[.brisk], [.calm, .guitar], [.brisk, .strings], [.calm, .strings]]
            let saved = tags.indices.map { FlashClient.silent(12000 + $0) }
            for (index, data) in saved.enumerated() {
                store.memory.rememberCached(ListeningMemory.recordingKey(data), traits: tags[index])
            }
            deck.start(store, live: live, saved: saved)
            let original = deck.piece
            deck.update(Direction(feel: .calm))
            let first = deck.nextPiece
            verify(first != original)
            store.memory.setLiked(true, key: "other", traits: [.strings, .brisk])
            let next = deck.nextPiece
            verify(deck.piece == original && next != first && deck.playing)
            store.memory.setCorrected(true, trait: .strings)
            verify(deck.nextPiece == first && deck.direction == Direction(feel: .calm))
            store.memory.setCorrected(false, trait: .strings)
            verify(deck.nextPiece == next && deck.piece == original && deck.playing)
            deck.advance()
            verify(deck.piece == next && deck.playing)
            verify(deck.subtitle(for: next).contains("弦乐") && deck.subtitle(for: next).contains("舒缓"))
            // The subtitle uses the registered recording. Check the prior
            // candidate after it really plays, not while it is still in stock.
            verify(deck.nextPiece == first)
            deck.advance()
            verify(deck.piece == first && deck.subtitle(for: first).contains("吉他"))
        }
        print("PASS regular and LIVE prioritize taste within a tempo constraint. Preview and playback agree.")
    }

    @MainActor static func checkProfileCorrection(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let calls = FlashClient.calls
        let saved = (0..<3).map { FlashClient.silent(12300 + $0) }
        let keys = saved.map(ListeningMemory.recordingKey)
        for live in [false, true] {
            let dir = root.appending(path: String(live))
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close() }
            for i in saved.indices {
                store.memory.rememberCached(keys[i], traits: [i == 1 ? .guitar : .piano])
            }
            // A is a favorite. Its inferred piano puts C ahead of B before
            // the player even opens. Correcting must break that stale tie.
            store.memory.setLiked(true, key: keys[0], traits: [.piano])
            deck.start(store, live: live, saved: saved)
            let opening = deck.piece
            let preferred = deck.nextPiece
            let buffer = deck.bufferedSeconds
            store.memory.setCorrected(true, trait: .piano)
            let neutral = deck.nextPiece
            verify(neutral != preferred && deck.piece == opening && deck.playing)
            store.memory.setCorrected(false, trait: .piano)
            verify(deck.nextPiece == preferred && deck.bufferedSeconds == buffer)
            store.memory.setCorrected(true, trait: .piano)
            verify(deck.nextPiece == neutral && deck.history == [opening])
            deck.advance()
            verify(deck.piece == neutral && deck.subtitle(for: neutral).contains("吉他"))
            verify(deck.nextPiece == preferred && deck.playing && deck.gapCount == 0)
            verify(store.memory.likedCount == 1 && FlashClient.calls == calls)
        }

        // A complete arrangement correction must invalidate an already
        // prepared matching take without interrupting the current song.
        let correctedStore = GeneratorStore(root: root.appending(path: "corrected-arrangement"))
        correctedStore.client = nil
        let correctedDeck = Deck(shelf: FlashShelf(root: root.appending(path: "corrected-arrangement"), minimumFreeBytes: .max))
        defer { correctedDeck.close() }
        let lead = Direction().adjustFlash("小提琴主奏，大提琴伴奏")
        let reverse = Direction().adjustFlash("大提琴主奏，小提琴伴奏")
        let first = FlashClient.silent(12401)
        let second = FlashClient.silent(12402)
        correctedStore.memory.rememberCached(ListeningMemory.recordingKey(first), traits: [.strings, .instrumental], direction: lead)
        correctedStore.memory.rememberCached(ListeningMemory.recordingKey(second), traits: [.strings, .instrumental], direction: reverse)
        correctedDeck.start(correctedStore, live: true, saved: [first, second])
        correctedStore.memory.setCorrected(true, arrangement: ListeningMemory.arrangement(in: lead)!)
        verify(correctedDeck.playing)
        verify(ListeningMemory.arrangement(in: correctedDeck.nextPiece.effectiveDirection) != ListeningMemory.arrangement(in: lead))

        let dir = root.appending(path: "borrowed")
        let store = GeneratorStore(root: dir)
        let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
        FlashClient.deliveries = []
        defer { deck.close(); FlashClient.deliveries = nil }
        store.memory.setLiked(true, key: "other", traits: [.calm, .jazz])
        deck.start(store, live: true, saved: [saved[0]])
        let opening = deck.piece
        let slower = "再慢一点"
        for target in [54, 48] {
            deck.update(deck.flashRevision(slower), note: slower)
            verify(deck.direction.targetBPM == target && deck.direction.request.contains("爵士"))
        }
        FlashClient.deliveries = [11000]
        try await until { deck.bufferedSeconds == 11 }
        let old = deck.nextPiece
        store.memory.setCorrected(true, trait: .calm)
        verify(deck.nextPiece == old && deck.direction.targetBPM == 48)
        store.memory.setCorrected(true, trait: .jazz)
        verify(!deck.direction.request.contains("爵士") && deck.direction.targetBPM == 48)
        verify(deck.bufferedSeconds == 0 && deck.nextPiece != old && deck.piece == opening && deck.playing)
        store.memory.setCorrected(false, trait: .jazz)
        verify(deck.nextPiece == old && deck.direction.targetBPM == 48 && deck.bufferedSeconds == 11)
        store.memory.setCorrected(false, trait: .calm)
        verify(deck.piece == opening && deck.playing && deck.direction.targetBPM == 48)
        print("PASS correcting a pre-ranked shelf, ordinary and LIVE playback, retained buffer, borrowed style and two tempo steps.")
    }

    @MainActor static func checkAutoChorus(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: live ? "live" : "regular")
            let store = GeneratorStore(root: dir)
            verify(store.memory.addNote("记住我喜欢爵士，英文，女声，96 BPM，3/4 拍，G 大调，24 秒") != nil)
            let deck = Deck(shelf: FlashShelf(root: dir.appending(path: "cache"), minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil }
            let count = FlashClient.calls
            deck.setFirstTakeForCheck(1)
            FlashClient.deliveries = [23320]
            deck.start(store, live: live)
            try await until { deck.playing && deck.hasOutput && FlashClient.calls >= count + 2 }
            let playing = deck.recordingForCheck
            let stale = FlashClient.receive
            let text = "只在副歌换个男的唱"
            let cmd = MusicInstruction(text)
            verify(deck.direction == Direction() && deck.referencesAutomaticSinger(cmd))
            verify(!deck.referencesAutomaticSinger(MusicInstruction("歌名叫《只在副歌换个男的唱》")))
            guard let revision = deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: true)
            else { verify(false); return }
            deck.update(revision, note: text)
            try await until { FlashClient.calls == count + 3 && FlashClient.active == 1 }
            await stale?(0, Data(count: 240000 * 8), true)
            verify(deck.recordingForCheck === playing && deck.playing && deck.pendingChange && !deck.ready)
            verify(!deck.referencesAutomaticSinger(cmd) && deck.direction.sessionOnly)
            verify(FlashClient.lastLyrics.hasPrefix("[Verse - Female Vocal, English]"))
            verify(FlashClient.lastLyrics.contains("[Chorus - Male Vocal, English]"))
            verify(FlashClient.lastCaption.contains("爵士") && FlashClient.controls?.language == "en")
            verify(FlashClient.controls?.beats == 3 && FlashClient.controls?.key == "G major")
            verify(deck.direction.targetBPM == 96 && deck.direction.targetSeconds == 24)
            FlashClient.deliveries = [23500]
            try await until { deck.ready }
            deck.advance()
            verify(deck.recordingForCheck?.data == FlashClient.silent(23500))
            verify(deck.gapCount == 0 && store.memory.notes.count == 1)
        }
        try await until { FlashClient.active == 0 }
        print("PASS automatic chorus edit uses the audible singer and controls without an explicit follow.")
    }

    @MainActor static func checkSelectedRecent(_ root: URL, extended: Bool) async throws {
        let basic = ["natural", "early", "skip", "replace", "singer", "chorus"]
        let edge = ["pause", "overrule", "sameEdit", "disabled", "clear", "missing",
                    "changed", "short", "blocked", "model", "during", "favorite", "cancelNext", "vocalLevel"]
        let cases = extended ? basic + edge : basic
        let old = FlashClient.silent(16201), fresh = FlashClient.silent(23320)
        let freshKey = ListeningMemory.recordingKey(fresh)
        for live in [false, true] {
            for scenario in cases {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "\(live)-\(scenario)")
                let initial = GeneratorStore(root: folder)
                let first = FlashClient.silent(scenario == "short" ? 4999 : 22880)
                let other = FlashClient.silent(22120)
                let keys = [first, other].map(ListeningMemory.recordingKey)
                // Two files with the same title, traits and generation recipe.
                for (i, wav) in [first, other].enumerated() {
                    verify(initial.recent.remember(key: keys[i], title: "旧作", viaFlash: true,
                        artwork: i, traits: [.femaleVoice, .jazz, .brisk], data: wav,
                        vocalLanguage: .english, bpm: 96, meter: "3/4", keyscale: "G major",
                        requestedSeconds: 24) == .saved)
                }
                let store = GeneratorStore(root: folder)
                store.client = nil
                let deck = Deck(shelf: FlashShelf(root: folder.appending(path: "cache"), minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil }
                FlashClient.deliveries = []
                let start = FlashClient.calls
                deck.start(store, live: live, saved: [old])
                let rows = deck.history.filter { $0.title == "旧作" }
                verify(rows.count == 2 && deck.playing && !deck.canRelayRecent(deck.piece))
                let target = rows[1], replace = scenario == "replace"
                let expected = replace ? other : first, key = keys[replace ? 1 : 0]
                let original = deck.recordingForCheck
                let order = deck.history.map(\.id), index = store.recent.items
                let picks = deck.automaticPicksForCheck
                verify(deck.canRelayRecent(target))
                if scenario == "favorite" {
                    // A newly liked recent has the same ID in both tabs.
                    deck.follow(target, replayIfNeeded: false)
                } else {
                    deck.follow(target)
                    if replace { deck.follow(rows[0]) }
                }
                store.client = FlashClient()
                try await until { FlashClient.calls > start }
                verify(deck.recordingForCheck === original && deck.pendingChange && !deck.ready)
                verify(deck.direction.targetSeconds == 24 && deck.direction.vocalLanguage == .english)
                verify(FlashClient.calls == start + 1 && FlashClient.controls?.language == "en")
                switch scenario {
                case "singer", "vocalLevel", "chorus":
                    let replaceSinger = scenario == "singer"
                    let chorus = scenario == "chorus"
                    let stale = FlashClient.receive
                    if replaceSinger || chorus {
                        FlashClient.deliveries = [24108]
                        try await until { deck.ready }
                    }
                    let before = FlashClient.calls
                    let text = chorus ? "只在副歌换个男的唱" : replaceSinger ? "再躁一点换个男的唱" : "别让女声抢了吉他的风头"
                    guard let edit = deck.editorRevision(text, useGenerator: true, temporary: false,
                                                         sessionOnly: MusicInstruction(text).scope == .session)
                    else { verify(false); return }
                    deck.update(edit, note: text)
                    try await until { FlashClient.calls > before && FlashClient.active == 1 }
                    await stale?(0, Data(count: 240000 * 8), true)
                    verify(deck.recordingForCheck === original && !deck.previewing && !deck.ready && deck.pendingChange)
                    verify(deck.direction.targetSeconds == 24 && deck.direction.targetBPM == 96 && deck.direction.sessionOnly)
                    verify(FlashClient.controls?.language == "en" && FlashClient.controls?.beats == 3)
                    let submitted = FlashClient.lastCaption
                    if chorus {
                        verify(FlashClient.lastLyrics.hasPrefix("[Verse - Female Vocal, English]"))
                        verify(FlashClient.lastLyrics.contains("[Chorus - Male Vocal, English]"))
                        verify(submitted.contains("Verse sung by the female lead") && submitted.contains("Chorus sung by the male lead"))
                    } else {
                        verify(submitted.contains(replaceSinger ? " male vocal in English" : " female vocal in English"))
                        verify(submitted.contains(replaceSinger ? "High-energy hard rock" : "vocal low in the mix"))
                    }
                    FlashClient.deliveries = [23320]
                    try await until { deck.ready }
                case "early":
                    FlashClient.deliveries = [23320]
                    try await until { deck.ready }
                case "pause":
                    deck.toggle()
                    try await Task.sleep(for: .milliseconds(80))
                    verify(!deck.playing && deck.recordingForCheck === original && !deck.playingEditBuffer)
                    deck.toggle()
                case "overrule":
                    let note = "改成纯音乐，重金属"
                    deck.update(deck.flashRevision(note), note: note)
                    verify(deck.direction.vocalLanguage != .english)
                case "sameEdit": deck.update(deck.direction, note: "96 BPM")
                case "disabled": store.memory.setEnabled(false)
                case "clear": store.memory.clear()
                case "missing": store.recent.clear()
                case "changed":
                    let url = store.memory.recentRoot.appending(path: "Originals/favorite-\(key).wav")
                    verify(try Data(contentsOf: url) == expected)
                    try other.write(to: url, options: .atomic)
                case "blocked": store.memory.excludeRecording(key: key, title: "旧作")
                case "model":
                    store.selected = .turbo
                    try await until { !deck.canRelayRecent(target) }
                default: break
                }
                verify(deck.recordingForCheck === original && deck.playing)
                if scenario == "skip" { deck.advance() } else { deck.seek(0.989) }
                try await until { deck.tick(); return deck.waiting || deck.recordingForCheck !== original }
                if ["early", "singer", "vocalLevel", "chorus"].contains(scenario) {
                    verify(deck.currentKeyForCheck == freshKey && !deck.pendingChange && deck.fallbackCount == 0)
                    if scenario != "early" {
                        verify(store.memory.notes.isEmpty && !store.recent.items.contains { $0.key == freshKey })
                    }
                } else if ["natural", "pause", "replace", "during", "cancelNext"].contains(scenario) {
                    verify(deck.currentKeyForCheck == key && deck.recordingForCheck?.data == expected)
                    verify(deck.playing && deck.pendingChange && deck.playingEditBuffer && deck.repeating)
                    verify(!deck.ready && deck.bufferedSeconds == 0 && deck.fallbackCount == 1)
                    verify(deck.automaticPicksForCheck == picks && store.recent.items == index)
                    verify(deck.history.map(\.id) == order && !store.memory.recentlyHeardKeys.contains(key))
                    verify(FlashClient.calls == start + 1 && FlashClient.active == 1)
                    if scenario == "during" {
                        FlashClient.deliveries = [23320]
                        try await until { deck.ready }
                        verify(deck.currentKeyForCheck == key && deck.pendingChange)
                    }
                    if scenario == "cancelNext" { deck.advance() } else { deck.seek(0.991) }
                    try await until { deck.tick(); return deck.waiting || deck.currentKeyForCheck == freshKey }
                    if scenario != "during" {
                        verify(deck.waiting && deck.pendingChange && deck.fallbackCount == 1)
                        FlashClient.deliveries = [23320]
                    }
                    try await until { deck.currentKeyForCheck == freshKey && deck.playing }
                    verify(!deck.repeating && !deck.playingEditBuffer && !deck.pendingChange)
                    verify(store.recent.items.first { $0.key == key } == index.first { $0.key == key })
                    verify(!store.memory.recentlyHeardKeys.contains(key) && store.memory.notes.isEmpty)
                } else {
                    verify(!deck.playingEditBuffer && !keys.contains(deck.currentKeyForCheck ?? "-"))
                    verify(deck.fallbackCount == 0 && deck.waiting)
                }
                print("Selected recent", live ? "LIVE" : "regular", scenario, "PASS")
            }
        }
        try await until { FlashClient.active == 0 }
        print("PASS selected recording follow transitions", cases.count * 2)
    }

    @MainActor static func checkFollowRoles(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        for live in [false,true] {
            let dir = root.appending(path: live ? "cold-live" : "cold-normal")
            let a = FlashClient.silent(9435), b = FlashClient.silent(12345)
            let key = ListeningMemory.recordingKey(a)
            let source = GeneratorStore(root: dir)
            verify(source.recent.remember(key: key, title: "粤语男声 150 BPM", viaFlash: true, artwork: 2,
                traits: [.femaleVoice, .jazz, .restrainedRhythm], data: a, vocalLanguage: .english,
                bpm: 96, meter: "3/4", keyscale: "G major", drumPart: .soft, requestedSeconds: 24) == .saved)
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil }
            FlashClient.deliveries = []
            deck.start(store, live: live, saved: [b])
            guard let pick = deck.history.first(where: { $0.title == "粤语男声 150 BPM" }) else { verify(false); return }
            let player = deck.recordingForCheck, calls = FlashClient.calls
            deck.follow(pick)
            verify(deck.direction.targetBPM == 96 && deck.direction.vocalLanguage == .english)
            verify(deck.direction.targetSeconds == 24 && deck.direction.drumPart == .soft)
            verify(deck.direction.renderedMeter == "3/4" && deck.direction.renderedKey == "G major")
            store.client = FlashClient()
            try await until { FlashClient.calls > calls }
            verify(FlashClient.lastCaption.contains("female vocal in English") && FlashClient.controls?.language == "en")
            verify(FlashClient.lastCaption.contains("Very soft brushed drums"))
            verify(deck.recordingForCheck === player && deck.playing && deck.gapCount == 0)
            deck.replay(pick)
            let slower = deck.flashRevision("这首再慢一点")
            verify(slower.targetBPM == 90 && slower.drumPart == .soft && slower.vocalLanguage == .english)
            verify(slower.renderedMeter == "3/4" && slower.renderedKey == "G major")
            verify(store.memory.notes.isEmpty)
            deck.close()
            try await until { FlashClient.active == 0 }
        }
        print("PASS cold follow and spoken tempo on the same recording preserve the original voice and drum mix.")
        for (index, parts) in ["小提琴主奏，大提琴伴奏", "大提琴主奏，小提琴伴奏", "只听钢琴", ""].enumerated() {
            let dir = root.appending(path: String(index))
            let store = GeneratorStore(root: dir)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close() }
            let audio = FlashClient.silent(12400 + index)
            let tags: Set<MusicTrait> = [index == 2 ? .piano : .strings, .instrumental, .calm, .jazz]
            let source = Direction().adjustFlash(parts)
            store.memory.rememberCached(ListeningMemory.recordingKey(audio), traits: tags, direction: source)
            deck.start(store, live: true, saved: [audio])
            let current = deck.piece
            deck.follow(current)
            let roles = ListeningMemory.arrangement(in: deck.direction)
            verify(roles == ListeningMemory.arrangement(in: source) && (roles == nil) == parts.isEmpty)
            verify(deck.direction.feel == .calm && deck.direction.request.contains("爵士"))
            verify(deck.nextPiece.flashPrompt().lyrics.isEmpty && store.memory.notes.isEmpty)
            verify(deck.isFollowing && deck.piece == current && deck.playing)
            store.memory.setEnabled(false)
            deck.follow(current)
            verify(deck.direction.sessionOnly && !deck.direction.request.contains("主奏"))
            store.memory.setEnabled(true)
            store.memory.clear()
            deck.follow(current)
            verify(ListeningMemory.arrangement(in: deck.direction) == nil && !store.memory.hasMemory)
        }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = []
        defer { deck.close(); FlashClient.deliveries = nil }
        deck.start(store, saved: [FlashClient.silent(12600)])
        let request = Direction().adjustFlash("吉他主奏，钢琴伴奏，72 BPM，3/4，夜晚的校园")
        deck.update(request)
        FlashClient.deliveries = [12800]
        try await until { deck.ready }
        deck.advance()
        let current = deck.piece
        deck.follow(current)
        verify(deck.direction.request.contains("吉他主奏，钢琴伴奏") && !deck.direction.request.contains("校园"))
        verify(deck.direction.piano == .less && deck.direction.targetBPM == 72 && deck.direction.meter == "3/4")
        verify(deck.flashRevision("主次互换").request.contains("钢琴主奏，吉他伴奏"))
        verify(deck.piece == current && deck.playing && store.memory.notes.isEmpty)
        let violin = Direction().adjustFlash("纯音乐，吉他，72 BPM，3/4，歌名叫《春天，电吉他，长笛》")
            .adjustFlash("把吉他换成小提琴")
        deck.update(violin)
        FlashClient.deliveries = [13400]
        try await until { deck.ready }
        deck.advance()
        let edited = deck.piece
        deck.follow(edited)
        verify(deck.direction.targetBPM == 72 && deck.direction.meter == "3/4")
        verify(deck.direction.request.contains("小提琴") && !deck.direction.request.contains("吉他"))
        verify(!deck.direction.request.contains("春天") && !deck.direction.request.contains("长笛"))
        verify(deck.piece == edited && deck.playing && store.memory.notes.isEmpty)
        print("PASS follow a local named violin, preserve exact tempo and metre without importing title words.")
        print("PASS follow recording roles, solo, missing metadata, paused and cleared memory, tempo, meter and role swap.")
    }

    @MainActor static func checkVocalOpenings(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let folder = root.appending(path: live ? "live" : "ordinary")
            let store = GeneratorStore(root: folder)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: live, saved: [FlashClient.silent(24000)])
            let playing = deck.piece
            try await until { FlashClient.active == 1 }
            func change(_ text: String) async throws {
                let n = FlashClient.calls
                let edit = deck.flashRevision(text)
                deck.update(edit, note: text)
                verify(deck.piece == playing && deck.playing && !deck.ready && deck.bufferedSeconds == 0)
                try await until { FlashClient.calls > n }
            }
            try await change("女声，前奏不要人声，78 BPM")
            verify(FlashClient.lastLyrics.hasPrefix("[Intro - Instrumental]"))
            FlashClient.deliveries = [12600]
            try await until { deck.ready }
            let previously = deck.nextPiece
            try await change("开头就唱")
            verify(deck.direction.vocalOpening == .singFirst && deck.direction.targetBPM == 78)
            verify(FlashClient.lastPlan?.contains("female vocal") == true &&
                   FlashClient.lastPlan?.contains("first lyric on beat one") == true)
            verify(FlashClient.lastLyrics.hasPrefix("[Verse]\n") && !FlashClient.lastLyrics.contains("[Intro"))
            FlashClient.deliveries = [13100]
            try await until { deck.ready }
            let revised = deck.nextPiece
            verify(previously != revised && deck.piece == playing && deck.playing)
            deck.advance()
            verify(deck.piece == revised && deck.playing && deck.gapCount == 0)
            verify(deck.piece.direction.vocalOpening == .singFirst)
            print("PASS opening change removes prepared intro, maintains vocal, tempo and uninterrupted handoff. LIVE", live)
        }
    }

    @MainActor static func checkSectionChanges(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        FlashClient.deliveries = []
        defer { deck.close(); FlashClient.deliveries = nil }
        deck.start(store, live: true, saved: [FlashClient.silent(24000)])
        let original = deck.piece
        try await until { FlashClient.active == 1 }
        func edit(_ words: String) async throws {
            let calls = FlashClient.calls
            let revised = deck.flashRevision(words)
            deck.update(revised, note: words)
            verify(deck.piece == original && deck.playing && !deck.ready && deck.bufferedSeconds == 0)
            try await until { FlashClient.calls > calls }
        }
        try await edit("主歌普通话男声副歌英文女声")
        verify(FlashClient.controls?.language == nil)
        verify(FlashClient.lastLyrics.contains("Male Vocal, Mandarin Chinese"))
        verify(FlashClient.lastLyrics.contains("Female Vocal, English"))
        FlashClient.deliveries = [11000]
        try await until { deck.bufferedSeconds == 11 }
        let old = deck.nextPiece
        try await edit("副歌不要人声")
        verify(FlashClient.controls?.language == "zh")
        verify(FlashClient.lastLyrics.hasSuffix("[Chorus - Instrumental]"))
        verify(FlashClient.lastLyrics.contains("Male Vocal, Mandarin Chinese"))
        FlashClient.deliveries = [13000]
        try await until { deck.bufferedSeconds == 13 }
        let fresh = deck.nextPiece
        verify(fresh != old && deck.piece == original && deck.playing)
        deck.advance()
        verify(deck.piece == fresh && deck.playing && deck.gapCount == 0)
        verify(store.memory.insights.isEmpty)
        print("PASS bilingual section payload, section-only edit, stale take removed, unchanged current audio and matching next recording.")
    }

    // A known shortage blocks renders, not already verified audio. Never
    // promote a bridge to the result or vote for a replay the user didn't start.
    @MainActor static func checkStorageBridges(_ root: URL) async throws {
        let original = FlashClient.silent(8247), spare = FlashClient.silent(7738)
        let spareKey = ListeningMemory.recordingKey(spare)
        let delivered = 23320, freshKey = ListeningMemory.recordingKey(FlashClient.silent(delivered))
        for live in [false, true] {
            for scenario in ["selected", "pause", "ready", "resume", "revise", "skip", "blocked",
                             "private", "unreadable", "stock", "history", "single",
                             "empty", "emptyPaused", "emptyWarm", "emptyRevise", "emptyDisconnected",
                             "emptyShort", "emptyRendering", "emptyReady"] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "\(live)-\(scenario)")
                let store = GeneratorStore(root: folder)
                store.freeBytes = 800_000_000
                let useRecent = !["stock", "history", "single"].contains(scenario)
                let empty = scenario.hasPrefix("empty")
                let selected = scenario == "emptyShort" ? FlashClient.silent(4999) : spare
                if useRecent {
                    verify(store.recent.remember(key: ListeningMemory.recordingKey(selected), title: "选中的旧作",
                        viaFlash: true, artwork: 1, traits: [.femaleVoice, .jazz, .brisk], data: selected,
                        vocalLanguage: .english, bpm: 96, meter: "3/4", requestedSeconds: 24) == .saved)
                }
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                FlashClient.deliveries = []
                let start = FlashClient.calls
                if scenario == "emptyWarm" || scenario == "emptyDisconnected" {
                    store.client = nil
                    store.warming = scenario == "emptyWarm"
                }
                if scenario == "emptyRendering" { store.freeBytes = 1_500_000_000 }
                deck.start(store, live: live, saved: empty ? [] : useRecent ? [original] : [original, spare])
                func boundary() async throws {
                    let before = deck.recordingForCheck
                    deck.seek(0.986)
                    try await until { deck.tick(); return deck.waiting || deck.recordingForCheck !== before }
                }
                if scenario == "history" { try await boundary() }
                let player = deck.recordingForCheck
                let saved = store.recent.items
                let order = deck.history.map(\.id)
                let picks = deck.automaticPicksForCheck
                if empty {
                    verify(deck.waiting && !deck.hasOutput && deck.history.count == 1)
                    if scenario == "emptyPaused" || scenario == "emptyReady" { deck.toggle() }
                }
                if useRecent {
                    guard let song = deck.history.first(where: { $0.title == "选中的旧作" }) else {
                        verify(false); return
                    }
                    deck.follow(song)
                    verify(deck.direction.vocalLanguage == .english && deck.direction.targetBPM == 96)
                } else {
                    let note = scenario == "single" ? "只改下一首，80 BPM，之后照旧" : "多加点钢琴，80 BPM"
                    deck.update(deck.flashRevision(note), note: note)
                }
                if empty {
                    if scenario == "emptyRevise" {
                        let next = "改成纯音乐，重金属，140 BPM"
                        deck.update(deck.flashRevision(next), note: next)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                    if ["emptyShort", "emptyRevise", "emptyDisconnected"].contains(scenario) {
                        verify(deck.waiting && !deck.hasOutput && deck.fallbackCount == 0 && FlashClient.calls == start)
                        print("PASS waiting recent veto", live, scenario)
                        continue
                    }
                    if scenario == "emptyPaused" || scenario == "emptyReady" {
                        verify(deck.waiting && !deck.hasOutput && !deck.playbackRequested)
                        if scenario == "emptyReady" {
                            store.freeBytes = 1_500_000_000
                            FlashClient.deliveries = [delivered]
                            deck.recheckStorage()
                            try await until { deck.ready }
                            verify(!deck.playing && !deck.hasOutput)
                            deck.toggle()
                            try await until { deck.currentKeyForCheck == freshKey && deck.playing }
                            verify(!deck.pendingChange && deck.fallbackCount == 0)
                            print("PASS waiting recent priority", live, scenario)
                            continue
                        }
                        deck.toggle()
                    }
                    try await until { deck.playing && deck.playingEditBuffer }
                    verify(deck.currentKeyForCheck == spareKey && deck.recordingForCheck?.data == spare)
                    verify(deck.pendingChange && deck.repeating && deck.fallbackCount == 1 && !deck.ready)
                    verify(deck.bufferedSeconds == 0 && saved == store.recent.items && deck.history.map(\.id) == order)
                    verify(!store.memory.recentlyHeardKeys.contains(spareKey))
                    if scenario == "emptyRendering" { verify(FlashClient.active == 1) }
                    else { verify(FlashClient.calls == start) }
                    print("PASS waiting recent", live, scenario)
                    continue
                }
                verify(deck.recordingForCheck === player && deck.playing && deck.pendingChange)
                verify(deck.storageDeficitMB == 700 && !deck.generating && !deck.ready)
                if scenario == "pause" { deck.toggle() }
                if scenario == "blocked" { store.memory.excludeRecording(key: spareKey, title: "选中的旧作") }
                if scenario == "private" { store.memory.setEnabled(false) }
                if scenario == "unreadable" { store.volumeReadable = false; deck.recheckStorage() }
                if scenario == "revise" {
                    let edit = "改成纯音乐，重金属，140 BPM"
                    deck.update(deck.flashRevision(edit), note: edit)
                }
                try await Task.sleep(for: .milliseconds(80))
                verify(FlashClient.calls == start && deck.recordingForCheck === player)
                if scenario == "pause" {
                    verify(!deck.playing && !deck.playbackRequested)
                    deck.toggle()
                }
                let request = deck.direction
                func resumeGeneration() async throws {
                    store.freeBytes = 1_499_999_999
                    deck.recheckStorage()
                    verify(deck.storageDeficitMB == 1 && FlashClient.calls == start)
                    store.freeBytes += 1
                    for _ in 0..<3 { deck.recheckStorage() }
                    try await until { FlashClient.active == 1 }
                    verify(deck.storageHold == nil && FlashClient.calls == start + 1 && deck.direction == request)
                    if scenario == "revise" {
                        verify(FlashClient.lastLyrics.isEmpty && FlashClient.lastCaption.contains("140 BPM"))
                        verify(FlashClient.lastCaption.contains("Heavy metal."))
                    } else if useRecent {
                        verify(FlashClient.controls?.language == "en" && FlashClient.controls?.beats == 3)
                        verify(FlashClient.lastCaption.contains("96 BPM"))
                    }
                    FlashClient.deliveries = [delivered]
                    try await until { deck.ready || deck.currentKeyForCheck == freshKey }
                }
                if scenario == "ready" { try await resumeGeneration() }
                if scenario == "skip" { deck.advance() } else { try await boundary() }
                if ["selected", "pause", "stock", "resume"].contains(scenario) {
                    verify(deck.playingEditBuffer && deck.playing && deck.repeating == useRecent)
                    verify(deck.pendingChange && !deck.ready && deck.bufferedSeconds == 0 && deck.gapCount == 0)
                    verify(deck.automaticPicksForCheck == picks && FlashClient.calls == start)
                    if useRecent {
                        verify(deck.currentKeyForCheck == spareKey && deck.recordingForCheck?.data == spare)
                        verify(deck.history.map(\.id) == order && saved == store.recent.items)
                        verify(deck.fallbackCount == 1 && !store.memory.recentlyHeardKeys.contains(spareKey))
                    }
                    let bridge = deck.recordingForCheck
                    if scenario == "resume" {
                        try await boundary()
                        verify(deck.waiting && !deck.hasOutput && deck.pendingChange && deck.fallbackCount == 1)
                    }
                    try await resumeGeneration()
                    if scenario != "resume" {
                        verify(deck.recordingForCheck === bridge && deck.playingEditBuffer && deck.pendingChange)
                        try await boundary()
                    }
                } else if scenario != "ready" {
                    verify(deck.waiting && !deck.hasOutput && !deck.playingEditBuffer && deck.fallbackCount == 0)
                    verify(FlashClient.calls == start)
                    if scenario == "single" { verify(deck.onlyNextTrack) }
                    if scenario != "revise" {
                        print("PASS storage bridge veto", live, scenario)
                        continue
                    }
                    try await resumeGeneration()
                }
                try await until { deck.playing && deck.currentKeyForCheck == freshKey }
                verify(deck.piece.direction == request && !deck.pendingChange && !deck.playingEditBuffer && !deck.repeating)
                if useRecent { verify(!store.memory.recentlyHeardKeys.contains(spareKey)) }
                print("PASS storage bridge", live, scenario, "gaps", deck.gapCount)
            }
        }
        try await until { FlashClient.active == 0 }
        print("PASS storage bridge state and recovery in regular and LIVE playback.")
    }

    @MainActor static func checkStorageRecovery(_ root: URL) async throws {
        for live in [false, true] {
            for paused in [false, true] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(paused)")
                let store = GeneratorStore(root: dir)
                var clock = 0.0
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max), uptime: { clock })
                let calls = FlashClient.calls
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                store.freeBytes = 800_000_000
                let audio = [16000, 17000].map(FlashClient.silent)
                deck.start(store, live: live, saved: paused ? audio : [])
                verify(deck.storageDeficitMB == 700 && deck.error == nil && !deck.generating)
                verify(store.generationError?.contains("歌曲所在磁盘可立即写入约 800 MB") == true)
                if paused {
                    verify(deck.playing && deck.hasOutput)
                    let first = deck.piece
                    deck.advance()
                    verify(deck.piece != first && deck.playing && !deck.repeating)
                    deck.advance()
                    verify(!deck.repeating && deck.history.count == 2)
                }
                verify(deck.waiting && !deck.hasOutput && deck.playbackRequested && !deck.playing)
                deck.update(Direction().adjustFlash("吉他主奏，90 BPM"))
                let latest = Direction().adjustFlash("钢琴主奏，纯音乐，72 BPM，3/4 拍")
                deck.update(latest)
                if paused { deck.toggle() }
                store.freeBytes = 1_499_999_999
                clock = 4.99
                deck.tick()
                verify(deck.storageDeficitMB == 700)
                clock = 5
                deck.tick()
                verify(deck.storageDeficitMB == 1 && !deck.generating && FlashClient.calls == calls)
                store.volumeReadable = false
                deck.recheckStorage()
                verify(deck.storageHold == .unavailable && deck.storageDeficitMB == nil)
                verify(store.generationError?.contains("无法读取") == true && FlashClient.calls == calls)
                store.volumeReadable = true
                store.freeBytes += 1
                if paused { deck.recheckStorage() }
                else { clock = 10; deck.tick() }
                for _ in 0..<4 { deck.recheckStorage(); deck.tick() }
                try await until { FlashClient.active == 1 }
                verify(store.generationError == nil && deck.storageDeficitMB == nil && deck.error == nil)
                verify(FlashClient.calls == calls + 1 && FlashClient.lastLyrics.isEmpty)
                verify(FlashClient.lastCaption.contains("72 BPM") && FlashClient.controls?.beats == 3)
                verify(FlashClient.supply.low == (live && !paused))
                FlashClient.deliveries = [4999]
                if live {
                    try await until { deck.resumeBuffer == 4 }
                    verify(!deck.hasOutput && deck.buffering)
                    FlashClient.deliveries = [1001]
                }
                if paused {
                    try await until { deck.resumeBuffer >= (live ? 6 : 4) }
                    verify(!deck.playbackRequested && !deck.hasOutput && !deck.playing)
                    deck.toggle()
                }
                try await until { deck.hasOutput && deck.playing }
                verify(deck.piece.direction == latest && !deck.repeating && !deck.waiting)
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(4999)))
            }
        }
        try await until { FlashClient.active == 0 }
        print("PASS storage recovery, 1-byte boundary, latest request, pause, existing stock, 4.999 s LIVE gate and single producer.")
    }

    @MainActor static func checkAutomaticHistory(_ root: URL) async throws {
        let audio = [17000, 18000].map(FlashClient.silent)
        let keys = audio.map(ListeningMemory.recordingKey)
        let calls = FlashClient.calls
        for action in ["keep", "clear", "forget", "pause", "close"] {
            let dir = root.appending(path: action)
            let store = GeneratorStore(root: dir)
            store.client = nil
            store.starting = true
            let note = store.memory.addNote("舒缓一点")!
            let folder = store.memory.recentRoot
            store.recent = RecentLibrary(root: folder, minimumFreeBytes: .max)
            var clock = 0.0
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max), uptime: { clock })
            defer { deck.close() }
            deck.start(store, live: true, saved: audio)
            deck.advance()
            let history = deck.history
            let played = Date()
            let evidence = store.memory.insights.map(\.evidence)
            clock = 5
            deck.tick()
            verify(deck.historyRetryTitle != nil && !deck.retryingHistory && store.recent.items.isEmpty)
            store.recent = RecentLibrary(root: folder, minimumFreeBytes: 0)
            clock = 10
            deck.tick()
            verify(deck.retryingHistory)
            switch action {
            case "clear": store.memory.clear()
            case "forget": store.memory.forget(note)
            case "pause": store.memory.setEnabled(false); store.memory.setEnabled(true)
            case "close": deck.close()
            default: break
            }
            try await until { !deck.retryingHistory }
            clock = 15
            deck.tick()
            try await Task.sleep(for: .milliseconds(30))
            let loaded = RecentLibrary(root: folder)
            verify(deck.historyRetryTitle == nil && FlashClient.calls == calls)
            if action == "keep" {
                verify(deck.playing && deck.history == history && deck.piece == history.first)
                verify(store.memory.insights.map(\.evidence) == evidence && store.memory.recentlyHeardKeys.isEmpty)
                verify(loaded.items.map(\.key) == Array(keys.reversed()) && loaded.items.first!.date <= played)
                verify(keys.indices.allSatisfy { loaded.audio(for: keys[$0]) == audio[$0] })
            } else { verify(loaded.items.isEmpty) }
        }
        print("PASS storage recovery restores original history times and bytes without a new vote, privacy actions cancel pending writes.")
    }

    @MainActor static func checkHistoryRecovery(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let audio = [9000, 8000, 7000, 6000].map(FlashClient.silent)
        let keys = audio.map(ListeningMemory.recordingKey)
        for live in [false, true] {
            let folder = root.appending(path: live ? "live" : "ordinary")
            let store = GeneratorStore(root: folder)
            store.client = nil
            store.starting = true
            let recent = store.memory.recentRoot
            store.recent = RecentLibrary(root: recent, minimumFreeBytes: .max)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            defer { deck.close() }
            deck.start(store, live: live, saved: audio)
            let first = deck.piece
            verify(deck.history == [first] && deck.playing && deck.subtitle(for: first).contains("本次可回听"))
            verify(store.recent.items.isEmpty && deck.historyRetryTitle?.contains("空间不足") == true)
            deck.like(first)
            if let issue = deck.favoriteIssue { print("History recovery favorite failed:", issue) }
            verify(deck.isFavorite && deck.subtitle(for: first).contains("记录未更新"))
            verify(store.memory.library.audio(for: keys[0]) == audio[0])
            deck.advance()
            let second = deck.piece
            verify(deck.history == [second, first] && !deck.isCurrent(first))
            deck.retryHistory()
            try await until { !deck.retryingHistory }
            verify(deck.piece == second && store.recent.items.isEmpty && deck.historyRetryTitle != nil)
            let before = Date()
            store.recent = RecentLibrary(root: recent, minimumFreeBytes: 0)
            deck.advance()
            let third = deck.piece
            verify(store.recent.items.map(\.key) == [keys[2]])
            let evidence = store.memory.insights.map(\.evidence)
            deck.retryHistory()
            deck.retryHistory()
            try await until { !deck.retryingHistory }
            verify(deck.playing && deck.hasOutput && deck.piece == third && deck.gapCount == 0)
            verify(deck.historyRetryTitle == nil && deck.history == [third, second, first])
            verify(!deck.subtitle(for: first).contains("记录未更新") && !deck.subtitle(for: second).contains("本次可回听"))
            verify(store.memory.insights.map(\.evidence) == evidence && store.memory.recentlyHeardKeys.isEmpty)
            let loaded = RecentLibrary(root: recent)
            verify(loaded.items.map(\.key) == [keys[2], keys[1], keys[0]])
            verify(loaded.items[1].date <= before && loaded.items[2].date <= loaded.items[1].date)
            verify((0...2).allSatisfy { loaded.audio(for: keys[$0]) == audio[$0] })
            deck.replay(first)
            verify(deck.isCurrent(first) && deck.isFavorite && deck.history.count == 3)
            verify(store.recent.items.first?.key == keys[0] && deck.playing)
            store.memory.clear()
            verify(deck.history.isEmpty && deck.historyRetryTitle == nil && store.recent.items.isEmpty)
            verify(deck.isFavorite && store.memory.library.audio(for: keys[0]) == audio[0])
        }
        for action in ["pause", "clear", "forget", "close"] {
            let folder = root.appending(path: action)
            let store = GeneratorStore(root: folder)
            store.client = nil
            store.starting = true
            let note = store.memory.addNote("舒缓一点")!
            store.recent = RecentLibrary(root: store.memory.recentRoot, minimumFreeBytes: .max)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            defer { deck.close() }
            deck.start(store, live: true, saved: audio)
            verify(deck.historyRetryTitle != nil)
            store.recent = RecentLibrary(root: store.memory.recentRoot, minimumFreeBytes: 0)
            deck.retryHistory()
            switch action {
            case "pause": store.memory.setEnabled(false); store.memory.setEnabled(true)
            case "clear": store.memory.clear()
            case "forget": store.memory.forget(note)
            default: deck.close()
            }
            try await Task.sleep(for: .milliseconds(120))
            verify(deck.historyRetryTitle == nil && !deck.retryingHistory && store.recent.items.isEmpty)
            verify(RecentLibrary(root: store.memory.recentRoot).items.isEmpty)
        }
        print("PASS unsaved history, replay and independent likes, ordered retry without playback or votes, privacy cancellation.")
    }

    @MainActor static func checkHistoryBounds(_ root: URL) async throws {
        let audio = (0..<9).map { FlashClient.silent(9000 + $0) }
        let keys = audio.map(ListeningMemory.recordingKey)
        for scarce in [false, true] {
            let folder = root.appending(path: scarce ? "scarce" : "limited")
            let store = GeneratorStore(root: folder)
            store.client = nil
            store.starting = true
            store.recent = RecentLibrary(root: store.memory.recentRoot, minimumFreeBytes: scarce ? .max : 0,
                                         maximumBytes: audio.last!.count * 7)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max),
                            historyAudioLimit: audio.last!.count * 3)
            defer { deck.close() }
            deck.start(store, live: true, saved: audio)
            for _ in 1..<audio.count { deck.advance() }
            verify(deck.playing && deck.history.count == (scarce ? 3 : 7))
            verify(store.recent.items.count == (scarce ? 0 : 7))
            let last = deck.history.last!
            deck.replay(last)
            verify(deck.isCurrent(last) && deck.playing && deck.favoriteIssue == nil)
            verify(store.memory.recentlyHeardKeys.isEmpty)
        }
        let folder = root.appending(path: "restart")
        let store = GeneratorStore(root: folder)
        store.memory.record(.replay, key: keys[0], traits: [.piano])
        store.memory.rememberCached(keys[1], traits: [.guitar])
        let reopened = GeneratorStore(root: folder)
        reopened.client = nil
        reopened.starting = true
        reopened.recent = RecentLibrary(root: reopened.memory.recentRoot, minimumFreeBytes: .max)
        let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
        defer { deck.close() }
        deck.start(reopened, live: true, saved: Array(audio.prefix(2)))
        verify(deck.history == [deck.piece] && !deck.repeating && deck.bufferedSeconds == 0)
        verify(deck.subtitle(for: deck.piece).contains("吉他") && reopened.recent.items.isEmpty)
        verify(reopened.memory.recentlyHeardKeys == [keys[0]])
        print("PASS bounded session audio, disk eviction, no unavailable rows, heard opening cooldown without fake history.")
    }

    @MainActor static func checkMemoryEditor(_ root: URL) {
        for live in [false, true] {
            let folder = root.appending(path: "editor-\(live)")
            let store = GeneratorStore(root: folder)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            defer { deck.close() }
            deck.start(store, live: live, saved: [FlashClient.silent(16000)])
            let playing = deck.piece
            func submit(_ text: String, preview: Bool = false) {
                guard let revision = deck.editorRevision(text, useGenerator: !preview,
                    temporary: false, sessionOnly: !deck.remembersHistory) else {
                    verify(false); return
                }
                if MusicInstruction.memoryCommandStatus(text) != nil { verify(revision == deck.direction) }
                deck.update(revision, note: text)
                verify(deck.playing && deck.hasOutput && deck.piece == playing)
            }
            submit("钢琴多一点")
            submit("72 BPM")
            verify(store.memory.notes.count == 2 && deck.direction.targetBPM == 72)
            submit("暂停记忆", preview: true)
            verify(!store.memory.enabled && deck.direction.targetBPM == 72)
            submit("继续学习", preview: true)
            verify(store.memory.enabled && store.memory.notes.count == 2)
            submit("忘记这条养料")
            verify(store.memory.notes.count == 1 && deck.direction.targetBPM == nil && deck.direction.piano == .more)
            submit("forget this preference", preview: true)
            verify(store.memory.notes.isEmpty && deck.direction == Direction())
            submit("记住我喜欢舒缓的钢琴")
            submit("清空听歌记忆", preview: true)
            verify(!store.memory.hasMemory && deck.direction == Direction())
            submit("以后不要女声，72 BPM")
            verify(store.memory.excludedTraits == [.femaleVoice] && deck.direction.targetBPM == 72)
            submit("以后允许女声")
            verify(store.memory.excludedTraits.isEmpty && store.memory.declaredTraits.isEmpty)
            verify(deck.direction.request.isEmpty && deck.direction.targetBPM == 72)
            submit("忘记这条养料")
            verify(store.memory.excludedTraits == [.femaleVoice] && deck.direction.request.contains("不要女声"))
            submit("不要保存我的偏好，来点摇滚")
            verify(deck.direction.sessionOnly && store.memory.notes.count == 1)
            submit("清空听歌记忆")
            submit("以后不要软摇滚，116 BPM")
            submit("以后不要独立摇滚")
            verify(store.memory.declaredSettings.excludedColors == [.soft, .indie])
            submit("以后允许软摇滚")
            verify(store.memory.declaredSettings.excludedColors == [.indie])
            verify(Piece.BandColor.vetoes(in: deck.direction.request) == [.indie])
            verify(deck.direction.targetBPM == 116 && store.memory.declaredTraits.isEmpty)
            submit("忘记这条养料")
            verify(Piece.BandColor.vetoes(in: deck.direction.request) == [.soft, .indie])
            submit("清空听歌记忆")
            submit("记住我喜欢男声，这首只听钢琴")
            verify(deck.direction.sessionOnly && store.memory.notes.map(\.text) == ["记住我喜欢男声"])
            submit("清空听歌记忆")
            verify(deck.editorRevision("主歌加一段长笛", useGenerator: false, temporary: false,
                                       sessionOnly: false) == nil)
        }
        print("PASS regular and LIVE editor memory commands with or without a model, two successive forgets, uninterrupted audio.")
    }

    // Each independent scenario owns its files only until the last
    // assertion in that scenario. Keep restart and cache checks together.
    @MainActor private struct Fixtures {
        let root: URL
        func run(_ name: String, _ check: @MainActor (URL) async throws -> Void) async throws {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let fm = FileManager.default
            precondition(folder.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
            precondition(!fm.fileExists(atPath: folder.path))
            let started = ProcessInfo.processInfo.systemUptime
            try await check(folder)
            if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            print("LIVE CASE", name, Int(elapsed * 1000), "ms")
            fflush(stdout)
        }
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        // The runner owns this parent, so a timeout can still reclaim the
        // fixtures when a killed Swift process cannot run its defer blocks.
        let parent = env["SUITING_LIVE_SCRATCH"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fm.temporaryDirectory
        let root = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let fixtures = Fixtures(root: root)
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--suite-playback"] {
            try await playbackChecks(fixtures)
            print("LIVE COMPLETE playback")
            return
        }
        let transitions = arguments == ["--suite-transitions"]
        let full = arguments.isEmpty || transitions
        if full || arguments == ["--fixed-rotation-only"] {
            try await fixtures.run("fixed-rotation", checkFixedRotation)
            if arguments == ["--fixed-rotation-only"] { return }
        }
        if full || arguments == ["--focus-match-only"] {
            try await fixtures.run("recent-choice", checkRecentChoiceAgainstHearts)
            if arguments == ["--focus-match-only"] { return }
        }
        if full || arguments == ["--style-break-only"] {
            try await fixtures.run("style-break", checkStyleBreak)
            if arguments == ["--style-break-only"] { return }
        }
        if full || arguments == ["--fixed-break-only"] {
            try await fixtures.run("fixed-break", checkFixedBreak)
            if arguments == ["--fixed-break-only"] { return }
        }
        if full || arguments == ["--voice-history-only"] {
            try await fixtures.run("voice-history", checkVoiceWithHistory)
            if arguments == ["--voice-history-only"] { return }
        }
        if full || arguments == ["--storage-bridge-only"] || arguments == ["--storage-only"] {
            try await fixtures.run("storage-bridge", checkStorageBridges)
            if arguments == ["--storage-bridge-only"] { return }
        }
        let followBridge = CommandLine.arguments.contains("--follow-bridge-only")
        if full || followBridge {
            try await fixtures.run("auto-chorus", checkAutoChorus)
            try await fixtures.run("selected-recent") { try await checkSelectedRecent($0, extended: followBridge) }
            if followBridge { return }
        }
        if full || CommandLine.arguments.contains("--pending-preview-only") {
            try await fixtures.run("pending-preview-tail", checkPendingPreviewTail)
            if CommandLine.arguments.contains("--pending-preview-only") { return }
        }
        if CommandLine.arguments.contains("--style-permission-only") {
            try await fixtures.run("memoryEditor", checkMemoryEditor)
            return
        }
        if full || CommandLine.arguments.contains("--auto-band-plan-only") {
            try await fixtures.run("auto-band", checkAutomaticBandPlan)
            if CommandLine.arguments.contains("--auto-band-plan-only") { return }
        }
        if full || CommandLine.arguments.contains("--tempo-correction-only") {
            try await fixtures.run("tempo-correction", checkAudibleTempoCorrection)
            if CommandLine.arguments.contains("--tempo-correction-only") { return }
        }
        if full || CommandLine.arguments.contains("--preview-level-only") {
            checkPreviewLevel()
            if CommandLine.arguments.contains("--preview-level-only") { return }
        }
        if full || CommandLine.arguments.contains("--favorite-storage-only") {
            try await fixtures.run("favorite-recovery", checkFavoriteRecovery)
            try await fixtures.run("favorite-relink", checkFavoriteRelink)
            try await fixtures.run("favorite-storage", checkFavoriteStorage)
            try await fixtures.run("collection-resume", checkCollectionResume)
            try await fixtures.run("favorite-retries", checkFavoriteRetryQueue)
            if CommandLine.arguments.contains("--favorite-storage-only") { return }
        }
        if full || CommandLine.arguments.contains("--offline-favorites-only") {
            try await fixtures.run("offline-favorites", checkOfflineFavorites)
            try await fixtures.run("last-favorite-vote", checkLastFavoriteVote)
            if CommandLine.arguments.contains("--offline-favorites-only") { return }
        }
        if full || CommandLine.arguments.contains("--named-return-only") {
            try await fixtures.run("named-return", checkNamedReturn)
            if CommandLine.arguments.contains("--named-return-only") { return }
        }
        if full || CommandLine.arguments.contains("--voice-repair-only") {
            try await fixtures.run("voice-repair", checkUnexpectedVoice)
            if CommandLine.arguments.contains("--voice-repair-only") { return }
        }
        if full || CommandLine.arguments.contains("--rapid-transitions-only") {
            try await fixtures.run("rapid-transitions", checkRapidTransitions)
            if CommandLine.arguments.contains("--rapid-transitions-only") { return }
        }
        if full || CommandLine.arguments.contains("--session-replay-only") {
            try await fixtures.run("session-replay", checkSessionReplay)
            if CommandLine.arguments.contains("--session-replay-only") { return }
        }
        if full || CommandLine.arguments.contains("--loop-exit-only") {
            try await fixtures.run("auto-loop", checkAutomaticLoop)
            if CommandLine.arguments.contains("--loop-exit-only") { return }
        }
        if full || CommandLine.arguments.contains("--regular-preview-only") {
            try await fixtures.run("regular-preview", checkRegularPreview)
            try await fixtures.run("vocal-preview", checkVocalPreview)
            if CommandLine.arguments.contains("--regular-preview-only") { return }
        }
        if full || CommandLine.arguments.contains("--visit-feedback-only") {
            try await fixtures.run("withdraw", checkWithdrawnBandChoice)
            try await fixtures.run("after-drain", checkDrainedMaster)
            if CommandLine.arguments.contains("--visit-feedback-only") { return }
        }
        if full || CommandLine.arguments.contains("--style-buffer-only") {
            try await fixtures.run("short-fade", checkShortFade)
            try await fixtures.run("style-bridges", checkStyleBridges)
            if CommandLine.arguments.contains("--style-buffer-only") { return }
        }
        if full || CommandLine.arguments.contains("--band-relay-only") {
            try await fixtures.run("band-players", checkBandPlayers)
            try await fixtures.run("late-band", checkLateBridge)
            try await fixtures.run("band-returns", checkBandHistory)
            print("PASS late local handoff, five-second resume, same-session verified return and equal-length feedback.")
            if CommandLine.arguments.contains("--band-relay-only") { return }
        }
        if full || CommandLine.arguments.contains("--shelf-bridge-only") {
            try await fixtures.run("parkedBand", checkParkedBand)
            try await fixtures.run("rollingShelf", checkRollingShelf)
            try await fixtures.run("revisedBridge", checkRevisedBridge)
            try await fixtures.run("bridgeSupply", checkBridgeSupply)
            if CommandLine.arguments.contains("--shelf-bridge-only") { return }
        }
        if full || CommandLine.arguments.contains("--restored-band-only") {
            try await fixtures.run("restored-band", checkRestoredBand)
            if CommandLine.arguments.contains("--restored-band-only") { return }
        }
        if full || CommandLine.arguments.contains("--band-stock-only") {
            try await fixtures.run("band-stock", checkBandVariants)
            if CommandLine.arguments.contains("--band-stock-only") { return }
        }
        if full || CommandLine.arguments.contains("--band-edit-only") {
            try await fixtures.run("band-refine", checkBandRefinement)
            if CommandLine.arguments.contains("--band-edit-only") { return }
        }
        if CommandLine.arguments.contains("--edit-relay-only") {
            try await fixtures.run("slowEditRelay", checkSlowEditRelay)
            try await fixtures.run("returnToTempo", checkReturnToTempo)
            return
        }
        if full || CommandLine.arguments.contains("--band-learning-only") {
            try await fixtures.run("performance", checkPerformanceChoices)
            try await fixtures.run("band-learning", checkLearnedBand)
            try await fixtures.run("pending-band", checkPendingBandCorrection)
            try await fixtures.run("spoken-band", checkSpokenBand)
            if CommandLine.arguments.contains("--band-learning-only") { return }
        }
        if full || CommandLine.arguments.contains("--role-learning-only") {
            try await fixtures.run("learnedRoleStock", checkLearnedRoleStock)
            if CommandLine.arguments.contains("--role-learning-only") { return }
        }
        if full || CommandLine.arguments.contains("--mix-feedback-only") {
            try await fixtures.run("pending-kit", checkPendingKit)
            try await fixtures.run("mix-feedback", checkMixFeedback)
            if CommandLine.arguments.contains("--mix-feedback-only") { return }
        }
        if full || CommandLine.arguments.contains("--lyric-only") {
            try await fixtures.run("lyricReprise", checkLyricReprise)
            try await fixtures.run("lyricDelivery", checkLyricDelivery)
            if CommandLine.arguments.contains("--lyric-only") { return }
        }
        if full || CommandLine.arguments.contains("--quality-only") {
            try await fixtures.run("qualityFeedback", checkQualityFeedback)
            if CommandLine.arguments.contains("--quality-only") { return }
        }
        if CommandLine.arguments.contains("--edit-buffer-only") {
            try await fixtures.run("regular-reserve", checkRegularReserve)
            try await fixtures.run("lengthAnchor", checkLengthAnchor)
            try await fixtures.run("inferredQueue", checkInferredQueue)
            try await fixtures.run("generationSettings", checkGenerationSettings)
            try await fixtures.run("editBuffer", checkEditBuffer)
            return
        }
        if CommandLine.arguments.contains("--follow-roles-only") {
            try await fixtures.run("follow-roles", checkFollowRoles)
            return
        }
        if CommandLine.arguments.contains("--recorded-boundary-only") {
            try await fixtures.run("recorded-boundary", checkRecordedBoundary)
            return
        }
        if CommandLine.arguments.contains("--preview-switch-only") {
            try await fixtures.run("empty-startup", checkEmptyStartup)
            try await fixtures.run("preview-switch", checkPreviewSwitch)
            return
        }
        if CommandLine.arguments.contains("--replay-boundary-only") {
            try await fixtures.run("replay-boundary", checkReplayBoundary)
            return
        }
        if CommandLine.arguments.contains("--short-take-only") {
            try await fixtures.run("short-take", checkShortTakeReturn)
            try await fixtures.run("current-mix", checkCurrentMix)
            return
        }
        if CommandLine.arguments.contains("--structured-only") {
            try await fixtures.run("structured", checkStructuredPicks)
            return
        }
        if transitions {
            print("LIVE COMPLETE transitions")
            return
        }
        // Running the binary without arguments retains the original order
        // and shared mock state. Existing --*-only selectors work as before.
        try await playbackChecks(fixtures)
    }

    @MainActor private static func playbackChecks(_ fixtures: Fixtures) async throws {
        try await fixtures.run("cold-pair", checkColdArrangements)
        if CommandLine.arguments.contains("--opening-only") {
            try await fixtures.run("voice-choice", checkVoiceSelection)
            try await fixtures.run("voice-backing", checkPrivateBacking)
            return
        }
        try await fixtures.run("recorded-boundary", checkRecordedBoundary)
        try await fixtures.run("pending-deliveries", checkPendingDeliveries)
        try await fixtures.run("spoken-scope", checkSpokenScope)
        try await fixtures.run("scope-correction", checkScopeCorrection)
        try await fixtures.run("wider-scope", checkWiderScope)
        if CommandLine.arguments.contains("--scope-only") {
            try await fixtures.run("tempo-anchor", checkTempoAnchor)
            try await fixtures.run("profile-correction", checkProfileCorrection)
            try await fixtures.run("single", checkSingleTrack)
            try await fixtures.run("single-stream", checkSingleTrackStream)
            return
        }
        try await fixtures.run("storage", checkStorageRecovery)
        try await fixtures.run("auto-history", checkAutomaticHistory)
        if CommandLine.arguments.contains("--storage-only") { return }
        try await fixtures.run("replay-boundary", checkReplayBoundary)
        try await fixtures.run("intent-pcm", checkPreviewIntent)
        if CommandLine.arguments.contains("--intent-only") { return }
        try await fixtures.run("single", checkSingleTrack)
        try await fixtures.run("single-stream", checkSingleTrackStream)
        if CommandLine.arguments.contains("--single-only") { return }
        try await fixtures.run("track-rules", checkTrackRules)
        try await fixtures.run("track-edits", checkTrackEdits)
        try await fixtures.run("track-preview") { try await checkTrackRulePreview($0) }
        try await fixtures.run("track-edits-preview") { try await checkTrackRulePreview($0, combined: true) }
        try await fixtures.run("rejected-deliveries", checkRejectedDeliveries)
        if CommandLine.arguments.contains("--recording-only") { return }
        try await fixtures.run("band-changes", checkBandChange)
        try await fixtures.run("style-changes", checkStyleChanges)
        try await fixtures.run("style-turns", checkStyleTurns)
        try await fixtures.run("style-handoff", checkStyleHandoff)
        if CommandLine.arguments.contains("--style-only") { return }
        if CommandLine.arguments.contains("--rotation-only") {
            try await fixtures.run("preparedRotation", checkPreparedRotation)
            try await fixtures.run("details", checkDiscoveryDetails)
            return
        }
        if CommandLine.arguments.contains("--joined-preview-only") {
            try await fixtures.run("joined-preview", checkJoinedPreview)
            return
        }
        try await fixtures.run("memoryEditor", checkMemoryEditor)
        if CommandLine.arguments.contains("--forget-only") { return }
        try await fixtures.run("current-mix", checkCurrentMix)
        if CommandLine.arguments.contains("--mix-only") { return }
        try await fixtures.run("history-recovery", checkHistoryRecovery)
        try await fixtures.run("history-bounds", checkHistoryBounds)
        if CommandLine.arguments.contains("--history-only") { return }
        try await fixtures.run("pcm", checkPreviewPlayback)
        try await fixtures.run("joined-preview", checkJoinedPreview)
        try await fixtures.run("preview-feedback", checkPreviewFeedback)
        try await fixtures.run("tempo-anchor", checkTempoAnchor)
        try await fixtures.run("tempo-queue", checkConstrainedQueue)
        try await fixtures.run("correction", checkProfileCorrection)
        try await fixtures.run("follow-roles", checkFollowRoles)
        try await fixtures.run("section-changes", checkSectionChanges)
        try await fixtures.run("vocal-openings", checkVocalOpenings)
        if CommandLine.arguments.contains("--pcm-only") { return }
        try await fixtures.run("voice-choice", checkVoiceSelection)
        try await fixtures.run("voice-backing", checkPrivateBacking)
        try await fixtures.run("empty-startup", checkEmptyStartup)
        try await fixtures.run("preview-switch", checkPreviewSwitch)
        try await fixtures.run("supply", checkLowSupply)
        try await fixtures.run("regular-reserve", checkRegularReserve)
        try await fixtures.run("context", checkLocalContext)
        try await fixtures.run("replay-stock", checkReplayStock)
        try await fixtures.run("underflow", checkSlowProducer)
        try await fixtures.run("adaptive", checkAdaptivePicks)
        try await fixtures.run("structured", checkStructuredPicks)
        try await fixtures.run("prepared-rotation", checkPreparedRotation)
        try await fixtures.run("discovery-details", checkDiscoveryDetails)
        try await fixtures.run("stock", checkLocalStock)
        try await fixtures.run("consumed", checkConsumedStock)
        try await fixtures.run("correct", checkCacheCorrection)
        try await fixtures.run("released", checkReleasedPreference)
        try await fixtures.run("opening-model", checkOpeningModel)
        try await fixtures.run("programme", programmeChecks)
        try await fixtures.run("switchWithOverflow", checkSwitchWithOverflow)
        try await fixtures.run("steering", checkSteering)
        try await fixtures.run("regularFallback", checkRegularFallback)
        try await fixtures.run("lengthAnchor", checkLengthAnchor)
        try await fixtures.run("inferredQueue", checkInferredQueue)
        try await fixtures.run("generationSettings", checkGenerationSettings)
        try await fixtures.run("editBuffer", checkEditBuffer)
        try await fixtures.run("session-steer", checkSessionSteering)
        try await fixtures.run("declared-steer", checkDeclaredSteering)
        try await fixtures.run("scoped-corrections", checkScopedCorrections)
        try await fixtures.run("profiled", checkProfiledQueue)
        try await fixtures.run("arrangement", checkArrangementQueue)
        try await fixtures.run("role-veto", checkRoleVetoQueue)
    }

    @MainActor private static func programmeChecks(_ root: URL) async throws {
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        deck.toggle()
        deck.start(store, saved: [FlashClient.silent(1600), FlashClient.silent(1800)])
        try await until { deck.buffered == 1 && !deck.generating }
        verify(!deck.live && !deck.playing && deck.backupCount == 1)
        deck.setLive(true)
        try await until { deck.buffered == 5 && !deck.generating }
        let total = FlashClient.calls
        let completed = FlashClient.completed
        let pausedStock = deck.buffered + deck.backupCount
        try await Task.sleep(for: .milliseconds(120))
        verify(FlashClient.calls == total && !deck.playing)
        let next = deck.nextPiece
        deck.toggle()
        // The saved spare now occupies a front slot on entry to LIVE. Wait for
        // four further takes, then account for every delivered recording.
        try await until { FlashClient.active == 1 && FlashClient.calls >= total + 4 }
        verify(deck.buffered == 5 && deck.nextPiece == next)
        FlashClient.delay = 8000
        try await until { FlashClient.completed >= completed + 4 }
        try await until { FlashClient.active == 1 }
        let busy = FlashClient.calls
        let available = deck.buffered + deck.backupCount
        verify(available == pausedStock + FlashClient.completed - completed)
        print("Ready:", deck.buffered, "backup:", deck.backupCount, "seconds:", deck.bufferedSeconds, "completed:",FlashClient.completed, "playing:",deck.piece.id)
        verify(available >= 9 && deck.bufferedSeconds >= available)
        var heard: Set<Int> = [deck.piece.id]
        for _ in 0..<available {
            deck.advance()
            verify(!deck.waiting && deck.hasOutput && deck.playing)
            verify(!deck.repeating && heard.insert(deck.piece.id).inserted)
        }
        verify(deck.buffered == 0 && deck.backupCount == 0 && deck.fallbackCount == 0)
        deck.advance()
        verify(deck.buffering && !deck.playing && !deck.repeating && FlashClient.calls == busy)
        verify(deck.fallbackCount == 0 && deck.gapCount == 0)
        print("Continuous production, pause, bounded prefetch,", available, "distinct skips and wait passed")
        let now = deck.piece
        let wanted = Direction().adjustFlash("舒缓一些，多些钢琴")
        deck.update(wanted)
        verify(deck.piece == now && deck.pendingChange)
        try await until { FlashClient.calls > busy }
        let owned = FlashClient.calls
        deck.seek(0.85)
        deck.tick()
        verify(deck.piece == now && !deck.repeating && deck.buffering && deck.pendingChange)
        verify(FlashClient.calls == owned)
        deck.setRecording(true)
        deck.setRecording(false)
        deck.toggle()
        FlashClient.delay = 60
        store.client = nil
        try await until { !deck.generating && store.generationError != nil }
        store.client = FlashClient()
        try await until { deck.buffered == 5 }
        verify(deck.buffering && !deck.playbackRequested && !deck.playing)
        deck.toggle()
        verify(deck.piece.direction == wanted && !deck.repeating && deck.playing)
        deck.toggle()
        deck.setLive(false)
        verify(deck.buffered == 1)
        store.client = nil
        try await until { store.generationError != nil }
        verify(deck.ready)
        let preparedOffline = deck.nextPiece
        deck.advance()
        // The front queue is exhausted, yet the previous LIVE batch still
        // contains usable takes of the requested direction.
        verify(deck.hasOutput && deck.piece == preparedOffline && deck.buffered == 0)
        verify(deck.ready && deck.bufferedSeconds > 0 && deck.nextPiece.direction == wanted)
        print("Direction, overlap, reconnect, switching mode, and playing while offline passed")
        FlashClient.failOnce = true
        deck.setLive(true)
        store.client = FlashClient()
        try await until { store.generationError != nil && !FlashClient.failOnce }
        try await until { deck.buffered == 5 && store.generationError == nil }
        store.freeBytes = 800_000_000
        deck.advance()
        verify(store.generationError?.contains("磁盘") == true)
        for _ in 0..<7 { deck.advance() }
        verify(!deck.repeating && deck.buffering && !deck.playbackRequested)
        // The mock normally uses base duration + global completion count
        // to distinguish WAVs. A four-second clock assertion must not depend
        // on how many unrelated cases ran first. Supply five distinct,
        // fixed-length fixtures, separate from ordinary silent recordings.
        verify(FlashClient.deliveries == nil)
        let priorCompletions = FlashClient.completed
        FlashClient.deliveries = [-1401, -1402, -1403, -1404, -1405]
        store.freeBytes = 4_000_000_000
        store.retryID += 1
        try await until { deck.buffered == 5 && !deck.generating }
        verify(FlashClient.deliveries?.isEmpty == true && FlashClient.completed == priorCompletions + 5)
        FlashClient.deliveries = nil
        print("Timed automatic retry, disk protection and recovery passed")
        print("Cadence fixtures: 1401...1405 ms, prior completions", priorCompletions)
        deck.toggle()
        FlashClient.delay = 8000
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        var transitions = 0
        var previous = deck.piece
        while ContinuousClock.now < deadline {
            deck.tick()
            if deck.piece != previous { transitions += 1; previous = deck.piece }
            verify(deck.playing && !deck.waiting && deck.error == nil)
            try await Task.sleep(for: .milliseconds(50))
        }
        verify(transitions >= 3)
        deck.close()
        try await until { FlashClient.active == 0 }
        verify(!deck.hasOutput && !deck.generating)
        print("Silent AVAudioPlayer transitions:", transitions, "with no waits. Closed cleanly.")

        let intro = root.appending(path: "opening")
        let shelf = FlashShelf(root: intro, minimumFreeBytes: 0)
        let old = FlashClient.silent(1999), fresh = FlashClient.silent(2024)
        await shelf.save(fresh)
        await shelf.save(old)
        let slow = GeneratorStore(root: intro)
        slow.bootstrapDelay = 900
        slow.flashSelected = false
        slow.recent.remember(key: ListeningMemory.recordingKey(old), title: "昨天",
                             viaFlash: true, artwork: 0, traits: [.piano], data: old)
        let morning = Deck(shelf: shelf)
        morning.toggle()
        let open = Task { await morning.open(slow, live: true) }
        try await until { morning.hasOutput }
        verify(!slow.bootComplete && !morning.repeating && morning.piece.title != "昨天")
        verify(morning.history.count == 2 && morning.history.last?.title == "昨天")
        slow.flashSelected = true
        await open.value
        verify(slow.bootComplete && !morning.playing && morning.backupCount == 1)
        morning.close()
        try await until { FlashClient.active == 0 }
        print("Cached, unheard first track prepared ahead of a delayed service probe.")
        FlashClient.delay = 12
        let offline = GeneratorStore(root: root.appending(path: "prepare"))
        let preparing = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        preparing.toggle()
        preparing.start(offline, live: true, saved: [FlashClient.silent(2300)])
        try await until { preparing.buffered == 5 && !preparing.generating }
        let normal = FlashClient.calls
        verify(preparing.canPrepareAhead && !preparing.preparingAhead)
        preparing.togglePreparation()
        try await until { preparing.backupCount > 1 }
        verify(preparing.preparingAhead && !preparing.playing)
        preparing.togglePreparation()
        try await until { !preparing.generating && FlashClient.active == 0 }
        let stopped = FlashClient.calls
        try await Task.sleep(for: .milliseconds(80))
        verify(stopped == FlashClient.calls && stopped > normal)
        preparing.togglePreparation()
        try await until { !preparing.preparingAhead && !preparing.generating }
        verify(FlashClient.calls == stopped + 24 && !preparing.playing && preparing.backupCount == 24)
        preparing.close()
        print("Opt-in local preparation, cancellation and one-shot production cap passed.")

        FlashClient.duration = 57000
        let dayRoot = root.appending(path: "day")
        let morningStore = GeneratorStore(root: dayRoot)
        let dayShelf = FlashShelf(root: dayRoot, minimumFreeBytes: 0)
        let bank = Deck(shelf: dayShelf)
        bank.toggle()
        let before = FlashClient.completed
        bank.start(morningStore, live: true, saved: [FlashClient.silent(24000)])
        try await until { bank.buffered == 5 && !bank.generating }
        bank.togglePreparation()
        try await until { !bank.preparingAhead && !bank.generating }
        let count = FlashClient.completed - before
        verify((21...22).contains(count) && bank.unheardSeconds >= 1200 && bank.unheardSeconds <= 1260)
        verify(!bank.playing && bank.buffered == 5 && bank.backupCount == count - 5)
        print("Prepared", bank.unheardSeconds, "seconds of distinct silent audio in", count, "tracks.")
        let prepared = bank.unheardSeconds
        bank.close()
        try await Task.sleep(for: .milliseconds(200))
        let reloaded = await dayShelf.recordings()
        verify(reloaded.count == count && Int(reloaded.reduce(0.0) { $0 + $1.seconds }) == prepared)
        FlashClient.delay = 8000
        let tomorrow = Deck(shelf: dayShelf)
        tomorrow.toggle()
        await tomorrow.open(morningStore, live: true)
        try await until { tomorrow.hasOutput && tomorrow.backupCount == count - 1 }
        verify(!tomorrow.piece.title.contains(" · ") && !tomorrow.repeating)
        var titles = Set([tomorrow.piece.id])
        for _ in 1..<count {
            tomorrow.advance()
            verify(!tomorrow.repeating && !tomorrow.waiting && titles.insert(tomorrow.piece.id).inserted)
        }
        verify(tomorrow.gapCount == 0 && tomorrow.fallbackCount == 0)
        tomorrow.close()
        try await until { FlashClient.active == 0 }
        print("All prepared recordings restored and available after restarting.")

        FlashClient.delay = 50
        let switching = GeneratorStore(root: root.appending(path: "switch"))
        let player = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        player.toggle()
        player.start(switching, saved: [FlashClient.silent(4100)])
        try await until { player.ready && !player.generating }
        let original = player.piece.id, previousCount = FlashClient.completed
        switching.starting = true
        switching.client = nil
        switching.selected = .turbo
        try await until { !player.ready }
        verify(player.hasOutput && player.piece.id == original && !player.playing)
        switching.starting = false
        switching.client = FlashClient()
        try await until { player.ready && !player.generating }
        verify(FlashClient.completed > previousCount && player.piece.id == original && !player.playing)
        player.close()
        print("Model change kept the current recording and rebuilt the next track.")
    }

    @MainActor static func checkProfiledQueue(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        store.memory.addNote("记住我喜欢吉他")
        let opening = FlashClient.silent(16100)
        store.memory.rememberCached(ListeningMemory.recordingKey(opening), traits: [.guitar])
        FlashClient.deliveries = []
        deck.start(store, live: true, saved: [opening])
        let original = deck.piece
        let calm = Direction(feel: .calm)
        deck.update(calm, note: "舒缓一点")
        FlashClient.deliveries = [6600]
        try await until { deck.ready }
        verify(deck.nextPiece.direction == calm && deck.nextPiece.effectiveDirection.request.contains("加入吉他"))
        // The old take is already in reserves when the correction arrives.
        deck.update(Direction())
        verify(deck.backupCount == 1 && !deck.ready)
        let correction = "以后不要吉他"
        deck.update(deck.direction.adjustFlash(correction), note: correction)
        deck.update(Direction())
        deck.update(calm)
        verify(!deck.ready && deck.bufferedSeconds == 0 && deck.piece == original && deck.playing)
        verify(deck.nextPiece.effectiveDirection.request.contains("不要吉他"))
        deck.advance()
        verify(deck.buffering && !deck.hasOutput)
        deck.replay(original)
        verify(deck.playing && deck.piece == original && deck.pendingChange)
        deck.advance()
        FlashClient.deliveries = [4999]
        try await until { deck.bufferedSeconds == 4 }
        verify(deck.buffering && !deck.hasOutput)
        FlashClient.deliveries = [6500]
        try await until { deck.playing && deck.hasOutput }
        verify(deck.piece.direction == calm && deck.piece.effectiveDirection.request.contains("不要吉他"))
        let once = "今天只听吉他"
        deck.update(deck.direction.adjustFlash(once), note: once)
        FlashClient.deliveries = [9100]
        try await until { deck.ready }
        deck.advance()
        verify(deck.piece.direction.sessionOnly && deck.piece.effectiveDirection.request.contains("只听吉他"))
        verify(store.memory.excludedTraits == [.guitar])
        print("PASS same tempo after profile correction rejects old guitar, counts only matching seconds and allows replay and temporary override.")
    }

    @MainActor static func checkArrangementQueue(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        let a = "小提琴主奏，大提琴伴奏，纯音乐", b = "大提琴主奏，小提琴伴奏，纯音乐"
        let violin = Direction().adjustFlash(a), cello = Direction().adjustFlash(b)
        let expected = ListeningMemory.arrangement(in: violin)
        verify(expected != nil && expected != ListeningMemory.arrangement(in: cello))
        let correct = FlashClient.silent(15200), wrong = FlashClient.silent(15300), legacy = FlashClient.silent(15400)
        let correctKey = ListeningMemory.recordingKey(correct)
        let tags: Set<MusicTrait> = [.strings, .instrumental]
        store.memory.rememberCached(correctKey, traits: tags, direction: violin)
        store.memory.rememberCached(ListeningMemory.recordingKey(wrong), traits: tags, direction: cello)
        store.memory.rememberCached(ListeningMemory.recordingKey(legacy), traits: tags)
        store.memory.addNote("记住我喜欢" + a)
        FlashClient.deliveries = []
        deck.start(store, live: true, saved: [wrong, legacy, correct])
        verify(deck.playing && store.recent.items.first?.key == correctKey && deck.bufferedSeconds == 0)
        deck.close()
        try await until { FlashClient.active == 0 }
        let restored = GeneratorStore(root: root)
        deck.start(restored, live: true, saved: [legacy, wrong])
        verify(deck.buffering && !deck.hasOutput)
        FlashClient.deliveries = [15500, 15600]
        try await until { deck.playing && deck.ready }
        let playing = deck.piece
        verify(restored.memory.arrangement(for: ListeningMemory.recordingKey(FlashClient.silent(15600))) == expected)
        let swap = "记住我喜欢" + b
        deck.update(deck.direction.adjustFlash(swap), note: swap)
        deck.update(Direction())
        verify(deck.playing && deck.piece == playing && deck.bufferedSeconds == 0 && !deck.ready)
        verify(restored.memory.declaredTraits == tags)
        verify(ListeningMemory.arrangement(in: deck.nextPiece.effectiveDirection) == ListeningMemory.arrangement(in: cello))
        print("PASS identical string tags with opposite or missing roles reject stale openings, persist new roles and invalidate prepared tracks.")
    }

    @MainActor static func checkRoleVetoQueue(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        let a = "小提琴主奏，大提琴伴奏，纯音乐"
        let b = "大提琴主奏，小提琴伴奏，纯音乐"
        let violin = Direction().adjustFlash(a)
        let cello = Direction().adjustFlash(b)
        let av = FlashClient.silent(12500), bv = FlashClient.silent(12600), legacy = FlashClient.silent(12700)
        let ak = ListeningMemory.recordingKey(av), bk = ListeningMemory.recordingKey(bv), lk = ListeningMemory.recordingKey(legacy)
        let tags: Set<MusicTrait> = [.strings, .instrumental]
        store.memory.rememberCached(ak, traits: tags, direction: violin)
        store.memory.rememberCached(bk, traits: tags, direction: cello)
        store.memory.rememberCached(lk, traits: tags)
        verify(store.memory.addNote("以后不要小提琴主奏") != nil)
        deck.start(store, live: true, saved: [av, bv, legacy])
        func title(_ key: String) -> String {
            let index = key.utf8.reduce(0) { ($0 * 31 + Int($1)) % Piece.names.count }
            return Piece.names[index]
        }
        verify(deck.playing && deck.piece.title != title(ak))
        verify(deck.piece.title == title(bk) || deck.piece.title == title(lk))
        verify(deck.nextPiece.title != title(ak))
        deck.update(Direction().adjustFlash(b), note: b)
        verify(deck.playing)
        deck.update(Direction())
        verify(deck.playing && deck.nextPiece.title != title(ak))
        try await until { deck.bufferedSeconds >= 6 }
        verify(deck.fallbackCount == 0)
        print("PASS role veto excludes known lead from opening, queue and recovery while reverse accompaniment and explicit override remain playable.")
    }

    @MainActor static func checkScopedCorrections(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        let first = FlashClient.silent(18100), rejected = FlashClient.silent(18200)
        let safe = FlashClient.silent(18300), unknown = FlashClient.silent(18400)
        let rejectedKey = ListeningMemory.recordingKey(rejected)
        let safeKey = ListeningMemory.recordingKey(safe)
        store.memory.rememberCached(rejectedKey, traits: [.instrumental, .guitar])
        store.memory.rememberCached(safeKey, traits: [.instrumental, .strings])
        FlashClient.deliveries = []
        deck.start(store, live: true, saved: [first, rejected])
        try await until { FlashClient.active == 1 }
        let playing = deck.piece
        verify(deck.bufferedSeconds == 18)
        let correction = "以后不要吉他"
        deck.update(deck.direction.adjustFlash(correction), note: correction)
        verify(deck.playing && deck.piece == playing && store.memory.excludedTraits == [.guitar])
        deck.update(Direction())
        verify(deck.bufferedSeconds == 0 && deck.backupCount == 0 && !deck.ready)
        verify(deck.nextPiece.effectiveDirection.request.contains("不要吉他"))
        let once = "今天只听吉他"
        deck.update(deck.direction.adjustFlash(once), note: once)
        verify(deck.nextPiece.direction.sessionOnly && !deck.nextPiece.effectiveDirection.request.contains("不要吉他"))
        deck.update(Direction())
        verify(deck.nextPiece.effectiveDirection.request.contains("不要吉他"))
        deck.close()
        try await until { FlashClient.active == 0 }

        let reopened = GeneratorStore(root: root)
        deck.start(reopened, live: true, saved: [rejected, unknown])
        verify(!deck.hasOutput && !deck.playing && deck.buffering && deck.bufferedSeconds == 0)
        deck.toggle()
        FlashClient.deliveries = [13000]
        try await until { deck.bufferedSeconds >= 13 }
        verify(!deck.hasOutput && !deck.playbackRequested)
        deck.toggle()
        try await until { deck.hasOutput }
        verify(deck.piece.effectiveDirection.request.contains("不要吉他"))
        deck.close()
        try await until { FlashClient.active == 0 }
        deck.start(reopened, live: true, saved: [rejected, unknown, safe])
        verify(deck.playing && reopened.recent.items.first?.key == safeKey && deck.backupCount == 0)
        let uninterrupted = deck.piece
        let mixed = "记住我喜欢钢琴，今天不要钢琴"
        deck.update(deck.direction.adjustFlash(mixed), note: mixed)
        let stored = reopened.memory.notes
        verify(stored.count == 2 && stored[0].text == "记住我喜欢钢琴")
        verify(reopened.memory.declaredTraits.contains(.piano))
        verify(deck.direction.sessionOnly && deck.direction.piano == .off)
        reopened.memory.forget(stored[0].id)
        verify(deck.direction.sessionOnly && deck.direction.piano == .off && !reopened.memory.declaredTraits.contains(.piano))
        deck.update(Direction())
        deck.update(deck.direction.adjustFlash(mixed), note: mixed, temporary: true)
        verify(deck.direction.sessionOnly && deck.direction.piano == .off && reopened.memory.notes.count == 1)
        deck.update(Direction())
        reopened.memory.setEnabled(false)
        deck.update(deck.direction.adjustFlash(mixed), note: mixed)
        reopened.memory.setEnabled(true)
        verify(reopened.memory.notes.count == 1 && deck.piece == uninterrupted && deck.playing)
        print("PASS excluded cache, current override, cold start without a match, mixed scopes, forget, private and paused memory")
    }

    @MainActor static func checkDeclaredSteering(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        let old = FlashClient.silent(8400)
        let match = FlashClient.silent(8900)
        let oldKey = ListeningMemory.recordingKey(old)
        let matchKey = ListeningMemory.recordingKey(match)
        let tags: Set<MusicTrait> = [.brisk, .guitar, .instrumental, .noPiano]
        store.memory.rememberCached(oldKey, traits: [.femaleVoice, .calm, .piano])
        store.memory.rememberCached(matchKey, traits: tags)
        FlashClient.deliveries = [6600, 6700]
        deck.start(store, live: true, saved: [old, FlashClient.silent(8200)])
        try await until { deck.buffered == 2 && deck.backupCount == 1 }
        let original = deck.piece
        let stated = "记住我喜欢轻快的吉他纯音乐，不要钢琴"
        deck.update(deck.direction.adjustFlash(stated), note: stated)
        verify(store.memory.declaredTraits == tags && deck.piece == original && deck.playing)
        deck.update(deck.direction.adjustFlash("这次只想听钢琴"), note: "这次只想听钢琴")
        verify(deck.direction.sessionOnly && deck.piece == original)
        deck.update(Direction())
        verify(!deck.ready && deck.bufferedSeconds == 0 && !deck.nextPiece.effectiveDirection.sessionOnly)
        verify(deck.nextPiece.effectiveDirection.piano == .off)
        verify(deck.nextPiece.effectiveDirection.request.contains("吉他"))
        deck.advance()
        verify(deck.buffering && !deck.playing)
        FlashClient.deliveries = [9500]
        try await until { deck.playing && !deck.buffering }
        verify(deck.piece.effectiveDirection.piano == .off && deck.piece.effectiveDirection.feel == .brisk)
        deck.close()
        try await until { FlashClient.active == 0 }
        // Prefer a matching cache at launch even with a prior exact like on the other recording.
        store.memory.setLiked(true, key: oldKey, traits: [.femaleVoice, .calm, .piano])
        deck.start(store, live: true, saved: [old, match])
        verify(deck.playing && store.recent.items.first?.key == matchKey && deck.backupCount == 0)
        print("PASS declared taste rejects stale automatic queue after temporary edits and prefers matching opening.")
    }

    @MainActor static func checkSessionSteering(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        let first = "今天只想听钢琴，舒缓一点"
        let temporary = Direction().adjustFlash(first)
        verify(temporary.sessionOnly && temporary.piano == .more && temporary.feel == .calm)
        let opening = FlashClient.silent(8100)
        FlashClient.deliveries = [6200]
        deck.start(store, live: true, saved: [opening])
        let original = deck.piece
        let recent = store.recent.items
        verify(recent.map(\.key) == [ListeningMemory.recordingKey(opening)])
        deck.update(temporary, note: first)
        try await until { deck.ready }
        verify(deck.nextPiece.direction == temporary && deck.piece == original && deck.playing)

        let change = "再慢一点"
        let slower = deck.direction.adjustFlash(change)
        verify(slower.sessionOnly && slower.bpm < temporary.bpm)
        deck.update(slower, note: change)
        verify(!deck.ready && deck.piece == original && deck.pendingChange && !store.memory.hasMemory)
        FlashClient.deliveries = [20000]
        try await until { deck.ready }
        deck.advance()
        let track = deck.piece
        let audio = FlashClient.silent(20000), key = ListeningMemory.recordingKey(audio)
        verify(track.direction == slower && deck.playing && !deck.pendingChange)
        verify(deck.history.first == track && store.recent.items == recent)

        // Resetting the next request must not make this take eligible to learn.
        deck.update(Direction())
        verify(deck.piece == track && deck.playing && deck.pendingChange && !deck.ready)
        deck.like()
        let savedOriginal = store.memory.library.audio(for: key) == audio
        if !deck.isFavorite || !savedOriginal {
            var space = statfs()
            let free = statfs(root.path, &space) == 0 ? Int64(space.f_bavail) * Int64(space.f_bsize) : -1
            print("Session favorite", deck.isFavorite, "original", savedOriginal, "free after attempt", free,
                  "audio bytes", audio.count, "issue", deck.favoriteIssue ?? "none")
        }
        verify(deck.isFavorite && savedOriginal)
        verify(!store.memory.hasMemory && store.memory.tags(for: key).isEmpty)
        FlashClient.deliveries = [6400]
        try await until { deck.ready }
        try await until { deck.tick(); return deck.progress >= 0.055 }
        deck.advance()
        let normal = deck.piece
        verify(normal.direction == Direction() && deck.playing && !deck.pendingChange)
        verify(store.recent.items.first?.key == ListeningMemory.recordingKey(FlashClient.silent(6400)))
        verify(!store.memory.hasMemory && store.memory.affinity(for: key, traits: []) == 0)
        let after = store.recent.items
        deck.replay(track)
        verify(deck.piece == track && deck.playing && deck.isFavorite && store.recent.items == after)
        deck.close()
        try await until { FlashClient.active == 0 }

        // Ordinary favorites still use the original three-field index. Keep an
        // offline Suno original separate from its bookmark, as in the app.
        let short = FlashClient.silent(2400), ordinaryKey = ListeningMemory.recordingKey(short)
        let bookmarkID = "temporary-song"
        try store.memory.library.add(key: ordinaryKey, title: "普通收藏", viaFlash: true, data: short)
        try store.memory.library.bookmark(id: "ordinary-song", title: "普通书签")
        try store.memory.library.bookmark(id: bookmarkID, title: "临时书签", sessionOnly: true)
        try store.suno.files.save(id: bookmarkID, title: "临时书签", data: short)
        let reopened = GeneratorStore(root: root)
        reopened.client = nil
        verify(!reopened.memory.hasMemory && reopened.memory.library.audio(for: key) == audio)
        verify(reopened.recent.items == after && reopened.recent.audio(for: key) == nil)
        let player = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
        defer { player.close() }
        player.start(reopened)
        guard let local = player.favorites.first(where: { $0.title == track.title }),
              let bookmark = player.favorites.first(where: { $0.sunoID == bookmarkID }),
              let ordinary = player.favorites.first(where: { $0.title == "普通收藏" }),
              let oldBookmark = player.favorites.first(where: { $0.sunoID == "ordinary-song" })
        else { fatalError("Missing restored favorites") }
        verify(ordinary.direction == Direction() && oldBookmark.direction == Direction())
        for saved in [local, bookmark] {
            verify(saved.direction == Direction(sessionOnly: true) && saved.personalization == nil)
            player.replay(saved)
            verify(player.piece == saved && player.playing && player.isFavorite)
            player.like()
            verify(!player.isFavorite)
            player.like()
            verify(player.isFavorite && player.favoriteIssue == nil)
        }
        // Cross the replay threshold. The same audio under an ordinary local
        // key below must still count, even when the recording has no traits.
        try await until { player.tick(); return player.progress >= 0.81 }
        verify(!reopened.memory.hasMemory && reopened.recent.items == after)
        let restored = GeneratorStore(root: root)
        verify(!restored.memory.hasMemory && restored.recent.items == after)
        let items = restored.memory.library.items
        verify(items.count == 4)
        verify(Set(items.filter { $0.sessionOnly == true }.map(\.key)) == [key, "suno:" + bookmarkID])
        for item in items {
            let encoded = try JSONEncoder().encode(item)
            let fields = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
            let expected = ["key", "title", "viaFlash"] + (item.sessionOnly == true ? ["sessionOnly"] : [])
            verify(Set(fields.keys) == Set(expected))
        }
        player.replay(ordinary)
        verify(player.playing && player.piece == ordinary && reopened.recent.items.first?.key == ordinaryKey)
        try await until { player.tick(); return player.progress >= 0.81 }
        verify(reopened.memory.affinity(for: ordinaryKey, traits: []) > 0)
        verify(reopened.memory.affinity(for: key, traits: []) == 0)
        verify(reopened.memory.affinity(for: "suno:" + bookmarkID, traits: []) == 0)
        print("PASS temporary edits, LIVE replacement, reset, skip and replay. Restored local and offline Suno favorites retain only the opt-out. Ordinary replays still learn.")
    }

    @MainActor static func checkSwitchWithOverflow(_ root: URL) async throws {
        for (auto, live) in [(false, true), (true, true), (true, false)] {
            try await until { FlashClient.active == 0 }
            let test = root.appending(path: "overflow-\(auto)-\(live)")
            let store = GeneratorStore(root: test)
            let deck = Deck(shelf: FlashShelf(root: test, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil }
            FlashClient.delay = 10
            FlashClient.deliveries = Array(8001...8006)
            deck.start(store, live: true, saved: [FlashClient.silent(8000)])
            try await until { deck.buffered == 5 && deck.backupCount == 1 && FlashClient.active == 1 }
            let original = deck.piece
            store.client = nil
            try await until { FlashClient.active == 0 }
            verify(deck.buffered == 5 && deck.backupCount == 1)
            store.starting = true
            store.selected = .turbo
            try await until { deck.buffered == 0 }
            if !live { deck.setLive(false) }
            verify(deck.backupCount == 0 && deck.hasOutput && deck.piece == original)
            if auto { deck.seek(0.97) } else { deck.advance() }
            try await until { deck.tick(); return deck.waiting }
            verify(deck.buffering == live && deck.fallbackCount == 0)
            verify(!deck.hasOutput && !deck.playing && deck.history == [original])
            FlashClient.deliveries = [9010]
            store.starting = false
            store.client = FlashClient()
            try await until { deck.playing && deck.piece != original }
            verify(store.recent.items.first?.key == ListeningMemory.recordingKey(FlashClient.silent(9010)))
            if !live {
                deck.replay(original)
                verify(deck.piece == original && deck.playing && !deck.waiting)
            }
        }
        print("PASS model change discarded overflow on manual and natural transitions; reconnect preserved supply.")
    }

    @MainActor static func checkSteering(_ root: URL) async throws {
        let edits = [
            ("爵士加鼓", "无鼓的爵士"),
            ("钢琴和吉他合奏，纯音乐", "钢琴独奏"),
            ("普通话女声爵士", "粤语女声爵士"),
            ("舒缓一点", "舒缓一点，再慢一点"),
            ("舒缓一点", "今天想听舒缓一点"),
            ("雨夜的钢琴爵士", "海边的钢琴爵士")
        ]
        for (index, edit) in edits.enumerated() {
            try await until { FlashClient.active == 0 }
            let test = root.appending(path: "steer-\(index)")
            let store = GeneratorStore(root: test)
            let deck = Deck(shelf: FlashShelf(root: test, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil }
            let first = Direction().adjustFlash(edit.0)
            let next = Direction().adjustFlash(edit.1)
            verify(first != next && next.requiresExactMatch)
            let cached = FlashClient.silent(7200)
            let tags = MusicTrait.fromPiece(Piece(id: 0, direction: first, viaFlash: true))
            store.memory.rememberCached(ListeningMemory.recordingKey(cached), traits: tags)
            FlashClient.deliveries = [7100]
            deck.start(store, live: true, saved: [FlashClient.silent(8100), cached])
            deck.update(first)
            try await until { deck.buffered > 0 && FlashClient.deliveries?.isEmpty == true && FlashClient.active == 1 }
            let current = deck.piece
            deck.update(next)
            verify(deck.piece == current && deck.playing && deck.pendingChange)
            verify(!deck.ready && deck.bufferedSeconds == 0)
            deck.advance()
            verify(deck.buffering && !deck.hasOutput && deck.fallbackCount == 0)
            // An explicit replay is allowed, but it must not clear the pending edit.
            deck.replay(current)
            verify(deck.playing && deck.piece == current && deck.pendingChange)
            deck.advance()
            FlashClient.deliveries = [3000]
            try await until { deck.bufferedSeconds == 3 }
            verify(deck.buffering && !deck.hasOutput)
            FlashClient.deliveries = [2000]
            try await until { deck.playing && deck.piece.direction == next }
            verify(!deck.pendingChange && deck.fallbackCount == 0)
            // Returning to an identical direction can reuse its held recording.
            deck.update(first)
            verify(deck.ready && deck.bufferedSeconds >= 7)
        }
        print("PASS edited instruments, language, tempo and scenes reject stale queue and reserve, retain replay and 5 s resume.")
    }

    @MainActor static func checkInferredQueue(_ root: URL) async throws {
        for live in [false,true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: "language-\(live)")
            let tags: Set<MusicTrait> = [.femaleVoice]
            for i in 1...2 {
                let date = Date().addingTimeInterval(-Double(i)*86400)
                let m = ListeningMemory(root: dir, now: { date })
                m.setLiked(true, key: "previous-\(i)", traits: tags, language: .english)
            }
            let s = GeneratorStore(root: dir)
            let audio = FlashClient.silent(16123)
            let key = ListeningMemory.recordingKey(audio)
            s.memory.rememberCached(key, traits: tags, recording: .init(Direction(vocalLanguage: .english)))
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil }
            FlashClient.deliveries = []
            deck.setFirstTakeForCheck(3)
            deck.start(s, live: live, saved: [audio])
            try await until { FlashClient.active == 1 }
            let announced = deck.nextPiece, calls = FlashClient.calls
            verify(FlashClient.lastCaption.contains("Mandarin") && deck.currentKeyForCheck == key)
            deck.like()
            verify(s.memory.inferredLanguage?.language == .english && deck.nextPiece == announced)
            verify(deck.playing && deck.currentKeyForCheck == key && FlashClient.calls == calls)
            FlashClient.deliveries = [10212]
            try await until { deck.ready }
            deck.advance()
            try await until { deck.playing && deck.piece == announced && FlashClient.active == 1 }
            verify(deck.nextPiece.flashPrompt().language == "en" && FlashClient.controls?.language == "en")
        }
        print("PASS committed language preview survives new likes, following song uses learned language.")
        for live in [false, true] {
            for enabled in [true, false] {
                try await until { FlashClient.active == 0 }
                let test = root.appending(path:"inferred-\(live)-\(enabled)")
                let tags: Set<MusicTrait> = [.jazz, .instrumental, .guitar]
                let clips = [8431, 7233, 7045].map(FlashClient.silent)
                let keys = clips.map(ListeningMemory.recordingKey)
                for day in 1...2 {
                    let date = Date().addingTimeInterval(-86400 * Double(day))
                    let memory = ListeningMemory(root:test, now:{ date })
                    memory.setLiked(true, key:"like-\(day)", traits:tags, preset:.steady)
                    memory.record(.skipped, key:"skip-\(day)", traits:tags, preset:.standard)
                }
                let store = GeneratorStore(root:test)
                verify(store.memory.inferredPreset == .steady)
                for i in keys.indices {
                    store.memory.rememberCached(keys[i], traits:tags, preset:i==2 ? .steady : .standard)
                }
                let deck = Deck(shelf: FlashShelf(root:test, minimumFreeBytes:.max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                deck.start(store,live:live,saved:clips)
                verify(deck.currentKeyForCheck == keys[0] && deck.bufferedSeconds == 14)
                if !enabled {store.memory.setLearnsPresets(false)}
                let expected = deck.nextPiece
                let id = deck.piece.id
                verify(expected.id == deck.nextPiece.id && deck.piece.id == id && deck.playing)
                deck.advance()
                verify(deck.piece == expected && deck.currentKeyForCheck == keys[enabled ? 2 : 1])
                verify(deck.playing && !deck.waiting && deck.gapCount == 0)
            }
        }
        print("PASS equal-ranked WAV preference, opt-out at playback boundary and current song continuity.")
    }

    @MainActor static func checkQualityFeedback(_ root: URL) async throws {
        for live in [false, true] {
            let folder = root.appending(path: "quality-\(live)")
            let store = GeneratorStore(root: folder)
            store.client = nil
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            defer { deck.close() }
            let stock = [10500, 11500, 12500, 13500].map(FlashClient.silent)
            for audio in stock {
                store.memory.rememberCached(ListeningMemory.recordingKey(audio), traits: [.rock])
            }
            deck.start(store, live: live, saved: stock)
            try await Task.sleep(for: .milliseconds(1150))
            let a = deck.piece, key = deck.currentKeyForCheck!
            deck.advance()
            let b = deck.piece
            verify(b != a && deck.canCorrectPrevious && store.memory.recentlyHeardKeys.contains(key))
            let planned = deck.nextPiece
            deck.reportAudioIssue(for: a.id, previous: false)
            verify(deck.piece == b && deck.canCorrectPrevious)
            let correction = "上一首有杂音"
            verify(deck.recordingFeedback(correction, temporary: false)?.issue == nil)
            deck.update(deck.direction, note: correction)
            verify(deck.piece == b && deck.playing && deck.nextPiece == planned && !deck.canCorrectPrevious)
            verify(!ListeningMemory(root: folder).recentlyHeardKeys.contains(key))
            verify(deck.revisionIssue(correction) != nil)
            let second = deck.currentKeyForCheck!
            try await Task.sleep(for: .milliseconds(1150))
            deck.reportAudioIssue(for: b.id, previous: false)
            verify(deck.piece != b && deck.playing && !store.memory.recentlyHeardKeys.contains(second))
            let last = deck.piece
            let issue = "这首太短了"
            guard let feedback = deck.editorRevision(issue, useGenerator: true, temporary: false,
                                                     sessionOnly: false) else { verify(false); return }
            deck.update(feedback, note: issue)
            verify(deck.piece == last && deck.playing && deck.direction == Direction())
            verify(store.memory.excludedRecordingKeys.isEmpty && store.memory.notes.isEmpty)
            verify(deck.revisionIssue("这首可以再放了") == nil)
        }
        print("PASS recording problems, previous skip correction, stale menu guards, session-only scope and continued audio.")
    }

    @MainActor static func checkLyricReprise(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: "lyrics-\(live)")
            let store = GeneratorStore(root: dir)
            let note = "记住我喜欢英文女声，80 BPM，4/4拍，D大调，24秒"
            store.memory.addNote(note)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            defer { deck.close(); FlashClient.deliveries = nil }
            FlashClient.deliveries = [18320]
            deck.start(store, live: live, saved: [])
            try await until { deck.playing && deck.hasOutput && !deck.waiting && FlashClient.active == 1 }
            let first = deck.piece, source = first.flashPrompt()
            verify(!source.lyrics.isEmpty && source.language == "en" && source.bpm == 80)
            func preview(_ text: String) -> Direction? {
                deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: false)
            }
            if let style = preview("歌词不变，换个风格") {
                verify(style.lyricSheet?.words == source.lyrics && !style.request.contains("换个风格"))
                verify(MusicTrait.learnable(from: style.request).contains { $0.group == "style" })
            } else { verify(false) }
            if let reprise = preview("保留歌词，只唱一遍，唱完留给乐器") {
                let text = Piece(id: 1, direction: reprise, viaFlash: true).flashPrompt().lyrics
                verify(text == source.lyrics + "\n[Outro - Instrumental]")
                verify(reprise.lyricSheet?.words == source.lyrics && reprise.sessionOnly)
                verify(deck.playing && deck.piece == first && store.memory.notes.map(\.text) == [note])
            } else { verify(false) }
            verify(deck.revisionIssue("唱完留十秒纯音乐") != nil)
            for bad in ["保留歌词，改成纯音乐", "歌词不变，粤语男声", "keep lyrics, rewrite the lyrics",
                        "保留歌词，歌词改成快乐", "记住保留歌词，换成男声"] {
                verify(preview(bad) == nil && deck.revisionIssue(bad) != nil)
            }
            for (edit,bpm) in [("歌词不变，换成男声",80), ("100 BPM",100)] {
                let calls = FlashClient.calls
                guard let planned = preview(edit) else { verify(false); return }
                verify(planned == preview(edit) && FlashClient.calls == calls)
                deck.update(planned, note: edit)
                try await until { FlashClient.calls > calls && FlashClient.active == 1 }
                verify(deck.playing && deck.piece == first && deck.onlyNextTrack && deck.direction.sessionOnly)
                verify(FlashClient.lastLyrics == source.lyrics && FlashClient.lastSeed != source.seed)
                verify(FlashClient.lastPlan?.hasPrefix("Soft intimate male vocal in English") == true)
                verify(deck.nextPiece.flashPrompt().bpm == bpm && store.memory.notes.map(\.text) == [note])
            }
            verify(preview("重新写词") == nil)
            FlashClient.deliveries = [22800]
            try await until { deck.ready }
            let target = deck.nextPiece
            deck.advance()
            try await until { deck.piece == target && deck.playing && !deck.onlyNextTrack }
            verify(deck.direction == Direction() && deck.nextPiece.effectiveDirection.lyricSheet == nil)
            verify(deck.piece.flashPrompt().lyrics == source.lyrics && deck.nextPiece.flashPrompt().bpm == 80)
            verify(preview("保留歌词，再慢一点") != nil)
            store.memory.clear()
            verify(preview("保留歌词，再慢一点") == nil && store.memory.notes.isEmpty)
        }
        try await until { FlashClient.active == 0 }
        print("PASS single lyric reprise, singer and tempo edits, scope, privacy and original programme return.")
    }

    @MainActor static func checkLyricDelivery(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: "lyric-delivery-\(live)")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            let base = Direction().adjustFlash("英文女声，爵士，96 BPM，3/4拍，G大调，24秒")
            store.client = nil
            deck.setFirstTakeForCheck(2)
            deck.start(store, live: live)
            deck.update(base)
            store.client = FlashClient()
            try await until { FlashClient.active == 1 }
            let first = FlashClient.lastLyrics
            let joined = first.replacingOccurrences(of: "[Chorus]\n", with: "")
            verify(first != joined && first.split(separator: "\n").count == 6)
            FlashClient.deliveries = [22880]
            try await until { deck.playing && deck.hasOutput && !deck.waiting && FlashClient.active == 1 }
            let original = deck.piece, player = deck.recordingForCheck
            deck.like()
            let key = deck.currentKeyForCheck!
            func preview(_ text: String) -> Direction? {
                deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: false)
            }
            let report = "这首副歌没唱，把歌词连起来唱"
            let calls = FlashClient.calls
            verify(preview("取消重唱") == nil && deck.revisionIssue("不用重唱了") != nil)
            verify(deck.recordingFeedback("这首漏唱了，不用重唱", temporary: false)?.edit == nil)
            verify(deck.recordingFeedback("这首没唱完", temporary: false)?.edit == nil)
            verify(preview("把歌词连起来唱，改成纯音乐") == nil)
            verify(preview("把歌词连起来唱，翻译成中文") == nil)
            verify(preview("把歌词连起来唱，副歌唱两遍") == nil)
            guard let together = preview(report) else { verify(false); return }
            verify(together == preview(report) && together.lyricDelivery == .continuous)
            verify(FlashClient.calls == calls && together.lyricSheet?.words == first && together.sessionOnly)
            deck.update(together, note: report)
            try await until { FlashClient.calls == calls + 1 && FlashClient.active == 1 }
            verify(deck.onlyNextTrack && FlashClient.lastLyrics == joined && FlashClient.controls?.language == "en")
            verify(deck.piece == original && deck.recordingForCheck === player && deck.playing && deck.isFavorite)
            verify(deck.direction.bpm == 96 && deck.direction.targetSeconds == 24)
            verify(FlashClient.controls?.key == "G major" && FlashClient.controls?.beats == 3)
            verify(FlashClient.lastPlan == nil && !FlashClient.lastCaption.contains("漏唱"))
            deck.update(together, note: report)
            try await Task.sleep(for: .milliseconds(60))
            verify(FlashClient.calls == calls + 1)
            guard let corrected = preview("再慢一点") else { verify(false); return }
            deck.update(corrected, note: "再慢一点")
            try await until { FlashClient.calls == calls + 2 && FlashClient.active == 1 }
            verify(FlashClient.lastLyrics == joined && deck.direction.bpm == 90)
            guard let cancel = preview("不要重唱了") else { verify(false); return }
            deck.update(cancel, note: "不要重唱了")
            verify(deck.direction == base && deck.piece == original && deck.playing)
            let fresh = FlashClient.calls
            guard let reprise = preview("按原词重唱") else { verify(false); return }
            deck.update(reprise, note: "按原词重唱")
            try await until { FlashClient.calls > fresh && FlashClient.active == 1 && FlashClient.lastLyrics == first }
            verify(FlashClient.lastPlan?.contains("restrained jazz accompaniment") == true)
            verify(deck.piece == original && deck.isFavorite && deck.gapCount == 0)
            FlashClient.deliveries = [18700]
            try await until { deck.ready }
            deck.advance()
            verify(deck.playing && !deck.onlyNextTrack && deck.direction == base && deck.piece != original)
            let cold = ListeningMemory(root: dir)
            verify(cold.notes.isEmpty && cold.excludedRecordingKeys.isEmpty)
            verify(cold.library.audio(for: key) == FlashClient.silent(22880))
            store.memory.clear()
            verify(preview("按原词重唱") == nil && preview("把歌词连起来唱") == nil)
        }
        print("PASS original lyrics and connected delivery, jazz retake, mode, duplicate, cancel, handoff and privacy.")
    }

    @MainActor static func checkLengthAnchor(_ root: URL) async throws {
        for live in [false,true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: "paused-bridge-\(live)")
            let store = GeneratorStore(root:dir)
            let deck = Deck(shelf:FlashShelf(root:dir,minimumFreeBytes:.max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            let audio = [8500,9600].map(FlashClient.silent)
            deck.start(store,live:live,saved:audio)
            try await until { deck.tick(); return deck.playing && deck.progress > 0.01 }
            let original = deck.piece
            deck.toggle()
            let command = "多加一点钢琴，78 BPM"
            deck.update(deck.flashRevision(command),note:command)
            try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("78 BPM") }
            verify(!deck.playing && !deck.ready && deck.bufferedSeconds == 0 && deck.piece == original)
            deck.toggle()
            deck.seek(0.97)
            try await until { deck.tick(); return deck.playingEditBuffer }
            verify(deck.playing && deck.pendingChange && deck.currentKeyForCheck == ListeningMemory.recordingKey(audio[1]))
            FlashClient.deliveries = [7300]
            try await until { deck.ready }
            deck.seek(0.97)
            try await until { deck.tick(); return !deck.pendingChange }
            verify(deck.playing && deck.piece.effectiveDirection.targetBPM == 78 && deck.gapCount == 0)
        }
        print("PASS paused edits preserve eligible bridges without counting them as requested stock.")
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path: "length-cold-\(live)")
            let first = ListeningMemory(root: dir)
            first.addNote("记住我喜欢英文女声，87 BPM，3/4拍，降B大调，1:30")
            let store = GeneratorStore(root: dir)
            let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
            FlashClient.deliveries = [16271]
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store, live: live, saved: [])
            try await until { deck.playing && deck.hasOutput && !deck.waiting }
            let playing = deck.piece
            verify(playing.effectiveDirection.targetSeconds == 90 && playing.flashPrompt().bpm == 87)
            for (text, seconds) in [("再长10秒",100), ("今晚再长10秒",100),
                                    ("像这首一样，再长10秒",26), ("恢复自动时长，再长10秒",26),
                                    ("取消90秒，再长15秒",31), ("不要40秒，再长10秒",100)] {
                verify(deck.editorRevision(text, useGenerator: true, temporary: false,
                                           sessionOnly: false)?.targetSeconds == seconds)
            }
            let edit = "今晚改用粤语"
            let next = deck.flashRevision(edit)
            verify(next.vocalLanguage == .cantonese && next.targetSeconds == 90 && next.targetBPM == 87)
            deck.update(next, note: edit)
            verify(deck.playing && deck.piece == playing && store.memory.notes.count == 1)
            verify(deck.nextPiece.effectiveDirection.renderedKey == "B♭ major" &&
                   deck.nextPiece.effectiveDirection.renderedMeter == "3/4")
        }
        print("PASS cold settings, target and actual anchors, live language changes without interruption.")
        for live in [false,true] {
            try await until { FlashClient.active == 0 }
            let dir = root.appending(path:"length-edit-\(live)")
            let store = GeneratorStore(root:dir)
            let deck = Deck(shelf:FlashShelf(root:dir,minimumFreeBytes:.max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.start(store,live:live,saved:[FlashClient.silent(21000)])
            let first = "钢琴主奏，大提琴伴奏，80 BPM，4/4拍，48秒"
            deck.update(deck.flashRevision(first),note:first)
            FlashClient.deliveries = [43120]
            try await until { deck.ready }
            deck.advance()
            try await until { deck.playing && deck.piece.direction.targetSeconds == 48 }
            try await until { FlashClient.active == 1 }
            verify(deck.progressDescription.contains("/ 0:43") && deck.progressDescription.contains("目标 0:48"))
            let current = deck.piece, calls = FlashClient.calls
            for (words,total) in [("再长15秒",63), ("像这首一样，再长15秒",58),
                                  ("恢复自动时长，再长15秒",58), ("像这首一样，时长一样",43),
                                  ("时长 1:30",90), ("1 minute and 30 seconds",90)] {
                verify(deck.editorRevision(words,useGenerator:true,temporary:false,sessionOnly:false)?.targetSeconds == total)
            }
            for invalid in ["1:75","0:09","11分钟","时长减去45秒","再长600秒"] {
                verify(deck.revisionIssue(invalid) != nil)
                verify(deck.editorRevision(invalid,useGenerator:true,temporary:false,sessionOnly:false) == nil)
                deck.update(deck.flashRevision(invalid),note:invalid)
            }
            verify(deck.piece == current && deck.playing && !deck.waiting && FlashClient.calls == calls)
            let request = "只改下一首，01:30，之后照旧"
            deck.update(deck.flashRevision(request),note:request)
            verify(deck.onlyNextTrack && deck.direction.targetSeconds == 90 && deck.nextPiece.flashPrompt().duration == 90)
            deck.cancelSingleTrack()
            verify(deck.direction.targetSeconds == 48 && deck.piece == current && deck.playing)
        }
        print("PASS submitted target versus actual recording length, invalid edits and one-track duration restore.")
    }

    @MainActor static func checkGenerationSettings(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let test = root.appending(path: "settings-\(live)")
            let store = GeneratorStore(root: test)
            let deck = Deck(shelf: FlashShelf(root: test, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            deck.setFirstTakeForCheck(183)
            deck.start(store, live: live, saved: [FlashClient.silent(11572)])
            let now = deck.piece
            func revision(_ text: String) -> Direction? {
                deck.editorRevision(text, useGenerator: true, temporary: false, sessionOnly: false)
            }
            let text = "今晚钢琴主奏，大提琴伴奏，80 BPM，4/4拍，D大调，24秒，固定种子 72343，变化丰富一点，少重复，先写谱，采样器 midpoint，步数16，CFG 1"
            guard let d = revision(text) else { verify(false); return }
            verify(d.sessionOnly && d.ace.sampling["music"]?["temperature"] == 1.09 && d.ace.valid)
            deck.update(d, note: text)
            try await until { FlashClient.active == 1 && FlashClient.lastSeed == 72343 }
            let controls = FlashClient.lastControls
            verify(controls == d.ace && deck.nextPiece.flashPrompt().seed == 72343)
            verify(controls.sampler == "midpoint" && controls.steps == 16 && controls.cfg == 1 && controls.score == true)
            verify(controls.sampling["music"]?["penalty"] == 1.28 && store.memory.notes.isEmpty)
            let calls = FlashClient.calls
            for invalid in ["步数 110", "80 BPM，音乐温度 2.1", "重复窗口 9.5", "seed -1", "cfg 0.01"] {
                verify(revision(invalid) == nil && deck.revisionIssue(invalid) != nil)
                deck.update(deck.flashRevision(invalid), note: invalid)
                verify(deck.piece == now && deck.direction == d && FlashClient.calls == calls)
            }
            FlashClient.deliveries = [8267]
            try await until { deck.ready }
            verify(deck.nextPiece.flashPrompt().seed == 72343 && deck.piece == now)
            deck.advance()
            try await until { FlashClient.lastSeed == 72344 && FlashClient.active == 1 }
            verify(deck.playing && deck.piece.flashPrompt().seed == 72343 && !deck.pendingChange)
            verify(deck.nextPiece.flashPrompt().seed == 72344)
            store.selected = .turbo
            try await until { !deck.direction.ace.needsFlash }
            verify(revision("温度 0.9") == nil && deck.revisionIssue("温度 0.9") != nil)
            verify(revision("种子 28")?.ace.seed == 28 && deck.playing)
        }
        print("PASS edit parameters, original seed, LIVE seed advance, invalid commands and Step switch.")
    }

    @MainActor static func checkDrumHandoff(_ root: URL) async throws {
        for live in [false, true] {
            for banned in ["鼓点轻一点", "鼓点清楚但别抢拍", "主歌不要鼓点，副歌加鼓点"] {
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "drum-\(live)-\(banned)")
                let store = GeneratorStore(root: folder)
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                let audio = [9901, 7782, 8063].map(FlashClient.silent)
                let keys = audio.map(ListeningMemory.recordingKey)
                store.memory.rememberCached(keys[0], traits: [.instrumental])
                for (i, command) in [(1, banned), (2, "不要鼓点")] {
                    let recipe = Direction().adjustFlash("纯音乐，钢琴多一点，" + command)
                    let item = Piece(id: i, direction: recipe, viaFlash: true)
                    let prompt = item.flashPrompt()
                    store.memory.rememberCached(keys[i], traits: MusicTrait.fromPiece(item, submitted: prompt),
                        direction: recipe, recording: .init(recipe, prompt: prompt))
                }
                deck.start(store, live: live, saved: audio)
                try await until { FlashClient.active == 1 }
                verify(deck.currentKeyForCheck == keys[0])
                let calls = FlashClient.calls
                let edit = "不要鼓点，86 BPM"
                deck.update(deck.flashRevision(edit), note: edit)
                try await until { FlashClient.calls == calls + 1 && FlashClient.active == 1 }
                verify(FlashClient.lastCaption.contains("No drums or percussion"))
                deck.seek(0.99)
                try await until { deck.tick(); return deck.playingEditBuffer || deck.waiting }
                verify(deck.currentKeyForCheck == keys[2] && deck.playing && !deck.repeating)
                verify(deck.gapCount == 0 && deck.pendingChange && !deck.ready && deck.bufferedSeconds == 0)
                FlashClient.deliveries = [12215]
                try await until { deck.ready }
                deck.seek(0.99)
                try await until { deck.tick(); return !deck.pendingChange }
                verify(deck.playing && deck.gapCount == 0 && !deck.playingEditBuffer)
            }
        }
        print("PASS regular and LIVE drum vetoes reject quiet and sectional kits before handoff.")
    }

    // Keep only the audible WAV in memory. The other two still have
    // verified originals in Recent. Never substitute an unverified role.
    @MainActor static func checkArchivedEdit(_ root: URL) async throws {
        let clips = [7281, 7312, 7463].map(FlashClient.silent)
        let keys = clips.map(ListeningMemory.recordingKey)
        for live in [false, true] {
            for scenario in ["positive", "negative", "exclude", "ready", "skip", "clear"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "\(live)-\(scenario)")
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max), historyAudioLimit: 0)
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil; FlashClient.receive = nil }
                for (i, key) in keys.enumerated() {
                    let role = i == 0 && scenario != "exclude" ? "吉他主奏" : "吉他伴奏"
                    store.memory.rememberCached(key, traits: [.guitar, .instrumental],
                        direction: Direction().adjustFlash(role + "，纯音乐"))
                }
                func end() async throws {
                    let first = deck.piece
                    deck.seek(0.994)
                    try await until { deck.waiting || deck.piece != first }
                }
                deck.start(store, live: live, saved: clips)
                try await until { FlashClient.active == 1 }
                try await end()
                try await end()
                verify(deck.currentKeyForCheck == keys[2] && !deck.ready)
                verify(store.recent.audio(for: keys[0]) == clips[0] && store.recent.audio(for: keys[1]) == clips[1])
                let action = scenario == "negative" ? "不要吉他主奏，84 BPM" : "吉他伴奏，84 BPM"
                let calls = FlashClient.calls
                deck.update(deck.flashRevision(action), note: action)
                try await until { FlashClient.calls == calls + 1 && FlashClient.active == 1 }
                // Leave time for the background read, then change the
                // candidate set before reaching the actual audio boundary.
                try await Task.sleep(for: .milliseconds(100))
                verify(deck.currentKeyForCheck == keys[2] && deck.playing && deck.pendingChange && !deck.ready)
                if scenario == "exclude" {
                    store.memory.excludeRecording(key: keys[0], title: "暂时不放")
                    try await Task.sleep(for: .milliseconds(100))
                }
                if scenario == "clear" {
                    store.memory.clear()
                    verify(deck.playing && !deck.pendingChange && deck.history.isEmpty)
                    continue
                }
                if scenario == "skip" {
                    deck.advance()
                    verify(deck.waiting && !deck.playingEditBuffer && deck.fallbackCount == 0)
                    continue
                }
                let result = FlashClient.silent(9331)
                if scenario == "ready" {
                    FlashClient.deliveries = [9331]
                    try await until { deck.ready }
                    try await end()
                    verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(result) && deck.fallbackCount == 0)
                    continue
                }
                try await end()
                verify(deck.currentKeyForCheck == keys[1] && deck.playingEditBuffer && deck.repeating)
                verify(!deck.ready && deck.bufferedSeconds == 0 && deck.gapCount == 0)
                verify(FlashClient.calls == calls + 1 && store.memory.recentlyHeardKeys.isEmpty)
                try await end()
                verify(deck.waiting && deck.fallbackCount == 1 && deck.gapCount == 1)
                FlashClient.deliveries = [9331]
                try await until { deck.playing && !deck.pendingChange && !deck.waiting }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(result))
            }
        }
        print("PASS archived edit bridges, verified roles, reselect, no replay vote and ready/skip/clear priority.")
    }

    @MainActor static func checkEditHistory(_ root: URL) async throws {
        for live in [false, true] {
            try await until { FlashClient.active == 0 }
            let folder = root.appending(path: "edit-history-\(live)")
            let store = GeneratorStore(root: folder)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            let audio = [8101, 13402, 9781].map(FlashClient.silent)
            let keys = audio.map(ListeningMemory.recordingKey)
            for (index, language) in ["粤语", "英文", "普通话"].enumerated() {
                let recipe = Direction().adjustFlash(language + "女声")
                store.memory.rememberCached(keys[index], traits: [.femaleVoice], direction: recipe)
            }
            var boundaryNumber = 0
            func boundary() async throws {
                boundaryNumber += 1
                let current = deck.piece
                deck.seek(0.995)
                var ticks = 0
                try await until {
                    deck.tick()
                    ticks += 1
                    if ticks == 500 {
                        let player = deck.recordingForCheck
                        print("History boundary", live, boundaryNumber, current.id, deck.piece.id,
                              player?.currentTime ?? -1, player?.duration ?? -1, player?.isPlaying == true,
                              deck.playbackRequested, deck.waiting, deck.error ?? "ok")
                    }
                    return deck.waiting || deck.piece != current
                }
            }
            deck.start(store, live: live, saved: audio)
            try await until { FlashClient.active == 1 }
            verify(deck.currentKeyForCheck == keys[0])
            try await boundary()
            try await boundary()
            verify(deck.currentKeyForCheck == keys[2])
            let text = "英文女声，86 BPM"
            let calls = FlashClient.calls
            deck.update(deck.flashRevision(text), note: text)
            try await until { FlashClient.calls == calls + 1 && FlashClient.active == 1 }
            try await boundary()
            verify(deck.currentKeyForCheck == keys[1] && deck.playingEditBuffer && deck.repeating)
            verify(deck.pendingChange && deck.bufferedSeconds == 0 && deck.fallbackCount == 1)
            try await boundary()
            verify(deck.waiting && !deck.hasOutput && deck.gapCount == 1 && deck.fallbackCount == 1)
            FlashClient.deliveries = [10123]
            try await until { !deck.waiting && deck.playing && !deck.pendingChange }
            verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(10123)))
        }
        print("PASS eligible edit history, language recheck, bounded replay and resume in ordinary and LIVE.")
    }

    @MainActor static func checkBridgeTies(_ root: URL) async throws {
        for live in [false, true] {
            for scenario in ["neutral", "like", "undo", "skip", "private", "replay", "instrument", "ban", "available"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "ties-\(live)-\(scenario)")
                let store = GeneratorStore(root: dir)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max))
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                var second = FlashClient.silent(24000)
                second[44] = 1
                let clips = [FlashClient.silent(10315), FlashClient.silent(24000), second]
                let ids = clips.map(ListeningMemory.recordingKey)
                let tags: [Set<MusicTrait>] = [[.instrumental], [.instrumental,.piano], [.instrumental,.guitar]]
                for i in clips.indices { store.memory.rememberCached(ids[i], traits: tags[i]) }
                deck.start(store, live: live, saved: clips)
                try await until { deck.playing && deck.hasOutput }
                verify(deck.currentKeyForCheck == ids[0])
                let before = FlashClient.calls
                let change = scenario == "private" ? "今晚90 BPM" : "90 BPM"
                deck.update(deck.flashRevision(change), note: change)
                try await until { FlashClient.active == 1 && FlashClient.calls > before }
                verify(deck.pendingChange && deck.bufferedSeconds == 0 && deck.playing)
                let memory = store.memory
                // Feedback after the edit must be observed at handoff, without
                // counting the eventual bridge as another like or replay.
                switch scenario {
                case "like", "private", "undo", "ban", "available":
                    memory.setLiked(true, key: ids[2], traits: tags[2])
                    if scenario == "undo" { memory.setLiked(false, key: ids[2], traits: []) }
                    if scenario == "ban" { memory.excludeRecording(key: ids[2], title:"跳过这首") }
                case "skip": memory.record(.skipped, key: ids[1], traits: tags[1])
                case "replay": memory.record(.replay, key: ids[2], traits: tags[2])
                case "instrument":
                    for i in 0..<3 { memory.setLiked(true, key: "taste-\(i)", traits: tags[2]) }
                default: break
                }
                let likes = memory.likedCount
                let remembered = memory.recentlyHeardKeys
                let picks = deck.automaticPicksForCheck
                if scenario == "available" {
                    FlashClient.deliveries = [15361]
                    try await until { deck.ready }
                }
                let player = deck.recordingForCheck
                deck.seek(0.999)
                try await until { deck.waiting || deck.recordingForCheck !== player }
                if scenario == "available" {
                    verify(!deck.playingEditBuffer && !deck.pendingChange && deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(15361)))
                    print("TIE", live, scenario, true, "fresh")
                    continue
                }
                let slot = ["like","skip","replay","instrument"].contains(scenario) ? 2 : 1
                let ok = deck.currentKeyForCheck == ids[slot] && deck.playingEditBuffer && deck.pendingChange &&
                    deck.automaticPicksForCheck == picks && memory.likedCount == likes && memory.recentlyHeardKeys == remembered
                print("TIE", live, scenario, ok, "expected", slot, "actual", ids.firstIndex(of: deck.currentKeyForCheck ?? "") ?? -1)
                fflush(stdout)
                verify(ok)
            }
        }
    }

    @MainActor static func checkRelayChoices(_ root: URL) async throws {
        // Changing only the addition order must not break equal-sum
        // ties. This is a three-song cover with the longest take last.
        let tied = [101.210, 50.704, 112.334].map { EditRelay.Option(seconds: $0, playable: true) }
        verify(EditRelay.first(tied, needed: 239.541, live: false, historySlots: 3) == 2)
        let partial = [69.868, 65.558, 42.901].enumerated().map {
            EditRelay.Option(seconds: $0.element, playable: $0.offset != 2)
        }
        verify(EditRelay.first(partial, needed: 149.248, live: false, historySlots: nil) == 0)
        let initialDelay = FlashClient.delay
        defer { FlashClient.delay = initialDelay }
        FlashClient.delay = 5
        for live in [false, true] {
            for route in ["two", "disk", "mixed", "triple", "early", "private", "ahead", "single", "veto"] {
                try await until { FlashClient.active == 0 }
                let dir = root.appending(path: "lookahead-\(live)-\(route)")
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = GeneratorStore(root: dir)
                var clock = 1_000.0
                // A mixed queue has only the newest past recording in RAM.
                let limit = route == "disk" || route == "triple" ? 0 : (route == "mixed" ? 3_000_000 : 400_000_000)
                let deck = Deck(shelf: FlashShelf(root: dir, minimumFreeBytes: .max),
                                historyAudioLimit: limit, uptime: { clock })
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                func end() async throws {
                    let player = deck.recordingForCheck
                    deck.seek(0.999)
                    try await until { deck.waiting || deck.recordingForCheck !== player }
                }
                func deliver(_ ms: Int) async throws {
                    try await until { FlashClient.active == 1 }
                    let completed = FlashClient.completed
                    FlashClient.deliveries = [ms]
                    try await until { FlashClient.completed > completed && (deck.ready || deck.playing && !deck.pendingChange) }
                }
                let prior = route == "triple" ? [25000, 37000, 41000, 49000] :
                    route == "single" ? [47000, 61000, 105000, 118000] : [47000, 61000, 86000]
                let lengths = prior + [5450]
                let ids = lengths.map { ListeningMemory.recordingKey(FlashClient.silent($0)) }
                deck.start(store, live: live)
                for (i, duration) in lengths.enumerated() {
                    try await until { FlashClient.active == 1 }
                    clock += Double(duration) * 0.0025
                    try await deliver(duration)
                    if i > 0 {
                        try await until { deck.ready }
                        try await end()
                    }
                    verify(deck.currentKeyForCheck == ids[i])
                }
                verify(deck.timing.secondsPerMinute == 24)
                let history = store.memory.recentlyHeardKeys
                let picks = deck.automaticPicksForCheck
                let phrase = route == "private" ? "今晚86 BPM，40秒" : "86 BPM，40秒"
                let calls = FlashClient.calls
                let start = clock
                deck.update(deck.flashRevision(phrase), note: phrase)
                try await until { FlashClient.active == 1 && FlashClient.calls == calls + 1 }
                try await Task.sleep(for: .milliseconds(160))
                if route == "veto" {
                    store.memory.excludeRecording(key: ids[1], title: "跳过这首")
                    try await Task.sleep(for: .milliseconds(120))
                }
                if route == "early" { try await deliver(40000) }
                var chosen = [Int]()
                var elapsed = 5.0
                let arrival = route == "ahead" ? 92.0 : 100.0
                for _ in 0..<4 {
                    clock = start + elapsed
                    if elapsed >= arrival && !deck.ready { try await deliver(40000) }
                    try await end()
                    if deck.waiting || !deck.pendingChange { break }
                    guard let i = ids.firstIndex(of: deck.currentKeyForCheck ?? "") else { verify(false); return }
                    verify(!chosen.contains(prior[i]) && deck.playingEditBuffer && deck.repeating && deck.playing)
                    verify(deck.bufferedSeconds == 0 && deck.automaticPicksForCheck == picks && !deck.ready)
                    verify(store.memory.recentlyHeardKeys == history && FlashClient.calls == calls + 1)
                    chosen.append(prior[i])
                    try await Task.sleep(for: .milliseconds(170))
                    elapsed += Double(prior[i]) / 1_000
                }
                let expected: [Int]
                switch route {
                case "early": expected = []
                case "private", "veto": expected = [86000]
                case "single": expected = [105000]
                case "triple": expected = [41000, 37000, 25000]
                default: expected = [61000, 47000]
                }
                let shouldWait = route == "private" || route == "veto"
                let ok = chosen == expected && deck.waiting == shouldWait &&
                    deck.gapCount == (shouldWait ? 1 : 0) && deck.fallbackCount == expected.count
                let wait = deck.waiting ? max(0, arrival - elapsed) : 0
                print("PLAN", live, route, ok, "wait", wait, "gaps", deck.gapCount, "chain", chosen)
                fflush(stdout)
                verify(ok)
                if deck.waiting {
                    clock = start + arrival
                    try await deliver(40000)
                    try await until { !deck.waiting && !deck.pendingChange }
                }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(40000)))
                verify(deck.playing && !deck.playingEditBuffer)
            }
        }
    }

    @MainActor static func checkSlowEditRelay(_ root: URL) async throws {
        try await checkBridgeTies(root)
        try await checkRelayChoices(root)
        let delay = FlashClient.delay
        defer { FlashClient.delay = delay }
        FlashClient.delay = 5
        for live in [false, true] {
            for kind in ["three", "disk", "ready", "late", "five-full", "five-short", "five-ready", "five-late"] {
                let slow = kind.hasPrefix("five-")
                try await until { FlashClient.active == 0 }
                let folder = root.appending(path: "slow-relay-\(live)-\(kind)")
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = GeneratorStore(root: folder)
                var clock = 1_000.0
                let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max),
                                historyAudioLimit: 0, uptime: { clock })
                FlashClient.deliveries = []
                defer { deck.close(); FlashClient.deliveries = nil }
                func end() async throws {
                    let current = deck.recordingForCheck
                    deck.seek(0.999)
                    try await until { deck.waiting || deck.recordingForCheck !== current }
                }
                func deliver(_ ms: Int) async throws {
                    try await until { FlashClient.active == 1 }
                    let completed = FlashClient.completed
                    FlashClient.deliveries = [ms]
                    try await until { FlashClient.completed > completed && (deck.ready || !deck.pendingChange && deck.hasOutput) }
                }
                // Four eligible recordings, then the one currently playing.
                // The shortest remains available even after three distinct replays.
                let durations = slow ? [68000, 73200, 73800, 74400, 65000] :
                    kind == "disk" ? [35000, 64000, 74000, 10123] : [8100, 9400, 10600, 11800, 12400]
                let ids = durations.map { ListeningMemory.recordingKey(FlashClient.silent($0)) }
                deck.start(store, live: live)
                for (i, ms) in durations.enumerated() {
                    try await until { FlashClient.active == 1 }
                    clock += Double(ms) * (slow ? 0.005 : 0.0025)
                    try await deliver(ms)
                    if i > 0 {
                        try await until { deck.ready }
                        try await end()
                    }
                    verify(deck.currentKeyForCheck == ids[i])
                }
                verify(deck.timing.secondsPerMinute == (slow ? 12 : 24))
                if slow { verify(deck.timing.supplyHorizon(requestedSeconds: 56) == 150) }
                let history = store.memory.recentlyHeardKeys
                let picks = deck.automaticPicksForCheck
                let edit = slow ? "86 BPM，56秒" : "86 BPM，36秒"
                let calls = FlashClient.calls
                let began = clock
                deck.update(deck.flashRevision(edit), note: edit)
                try await until { FlashClient.active == 1 && FlashClient.calls > calls }
                // At 5x, 56 s of music needs 280 s. A 150 s stock budget
                // must not prematurely end the relay for an outstanding take.
                let chain: [Int]
                switch kind {
                case "three", "five-full", "five-short": chain = [3, 2, 1]
                case "five-ready", "five-late": chain = [3, 2]
                case "disk":
                    // 64 + 35 covers the same delay as 74 + 35 with
                    // ten seconds less between the edit and its result.
                    chain = [1, 0]
                default: chain = [3]
                }
                for (i, index) in chain.enumerated() {
                    // Let disk prefetch observe the current playhead and clock
                    // together before advancing both by a full track.
                    if slow { try await Task.sleep(for: .milliseconds(200)) }
                    clock += i == 0 ? (kind == "five-full" ? 64 : 1.2) : Double(durations[chain[i - 1]]) / 1_000
                    if !slow { try await Task.sleep(for: .milliseconds(110)) }
                    try await end()
                    if slow {
                        print("5x edit", live ? "LIVE" : "ordinary", kind, "elapsed", clock - began,
                              "replays", deck.fallbackCount, "waiting", deck.waiting, "selected", ids.firstIndex(of:deck.currentKeyForCheck ?? "") ?? -1)
                    }
                    verify(deck.currentKeyForCheck == ids[index] && deck.playingEditBuffer && deck.repeating)
                    verify(deck.pendingChange && !deck.ready && deck.bufferedSeconds == 0 && deck.gapCount == 0)
                    verify(deck.fallbackCount == i + 1 && deck.automaticPicksForCheck == picks)
                    verify(store.memory.recentlyHeardKeys == history && FlashClient.calls == calls + 1)
                }
                if slow {
                    switch kind {
                    case "five-short", "five-late":
                        // Near the end of the original, three bridges only
                        // cover 222.6 s. Never spend the fourth. Conversely,
                        // once overdue, do not even start the third replay.
                        clock = began + (kind == "five-short" ? 222.6 : 280.1)
                        try await end()
                        verify(deck.waiting && deck.pendingChange && !deck.hasOutput && deck.gapCount == 1)
                        clock = began + (kind == "five-short" ? 280 : 281)
                    case "five-full":
                        // 64 + 74.4 + 73.8 + 73.2 covers the full job.
                        clock = began + 280
                    default:
                        // The new recording arrives just before the third
                        // replay decision and must take priority over it.
                        clock = began + 149
                    }
                    verify(deck.fallbackCount == chain.count && FlashClient.calls == calls + 1)
                    verify(deck.automaticPicksForCheck == picks && store.memory.recentlyHeardKeys == history)
                    try await deliver(56000)
                    if deck.ready { try await end() }
                    try await until { deck.playing && !deck.pendingChange && !deck.playingEditBuffer }
                    verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(56000)))
                    verify(deck.fallbackCount == chain.count && deck.gapCount == (kind == "five-short" || kind == "five-late" ? 1 : 0))
                    continue
                }
                if kind == "late" || kind == "three" {
                    clock += kind == "late" ? 95 : 10
                    try await Task.sleep(for: .milliseconds(110))
                    try await end()
                    verify(deck.waiting && !deck.hasOutput && deck.fallbackCount == chain.count)
                }
                try await deliver(13117)
                if deck.ready { try await end() }
                try await until { deck.playing && !deck.pendingChange && !deck.playingEditBuffer }
                verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(13117)))
            }
        }
        print("PASS slow edit relay, three distinct replays at most, disk forecast, late guard and ready priority.")
        print("PASS ordinary and LIVE 5x edit relay, 56 s requested, 280 s forecast, 150 s supply cap, near-end limit, expiry and early delivery.")
    }

    @MainActor static func checkReturnToTempo(_ root: URL) async throws {
        for skipped in [false, true] {
            try await until { FlashClient.active == 0 }
            let folder = root.appending(path: "tempo-return-\(skipped)")
            let store = GeneratorStore(root: folder)
            let deck = Deck(shelf: FlashShelf(root: folder, minimumFreeBytes: .max))
            FlashClient.deliveries = []
            defer { deck.close(); FlashClient.deliveries = nil }
            func edit(_ bpm: Int) async throws {
                let text = "\(bpm) BPM"
                let calls = FlashClient.calls
                deck.update(deck.flashRevision(text), note: text)
                try await until { FlashClient.active == 1 && FlashClient.calls > calls }
            }
            deck.start(store, live: false)
            try await edit(80)
            FlashClient.deliveries = [8311]
            try await until { deck.playing && deck.hasOutput }
            try await edit(96)
            FlashClient.deliveries = [9439]
            try await until { deck.ready }
            if skipped { deck.advance() } else { deck.seek(0.999) }
            try await until { deck.piece.direction.targetBPM == 96 }
            try await edit(80)
            deck.seek(0.999)
            try await until { deck.waiting || deck.repeating }
            verify(deck.waiting && deck.pendingChange && !deck.hasOutput && deck.fallbackCount == 0)
            FlashClient.deliveries = [10823]
            try await until { deck.playing && !deck.pendingChange }
            verify(deck.currentKeyForCheck == ListeningMemory.recordingKey(FlashClient.silent(10823)))
        }
        print("PASS return to prior tempo waits for a fresh render, including a previously skipped recording.")
    }

    @MainActor static func checkEditBuffer(_ root: URL) async throws {
        try await checkSlowEditRelay(root)
        try await checkReturnToTempo(root)
        try await checkArchivedEdit(root.appending(path: "archived-edit"))
        try await checkDrumHandoff(root)
        try await checkEditHistory(root)
        let delay = FlashClient.delay
        defer { FlashClient.delay = delay; FlashClient.deliveries = nil; FlashClient.receive = nil }
        FlashClient.delay = 10
        for live in [false, true] {
            let cases = ["chain", "ready", "skip", "private", "veto", "once", "cancel", "clear",
                         "exhaust", "replay", "switch", "block", "second-edit"]
                + (live ? ["pcm", "short-prefix"] : [])
            for scenario in cases {
                try await until { FlashClient.active == 0 }
                let test = root.appending(path: "edit-\(live)-\(scenario)")
                let store = GeneratorStore(root: test)
                let deck = Deck(shelf: FlashShelf(root: test, minimumFreeBytes: .max))
                defer { deck.close() }
                FlashClient.deliveries = []
                FlashClient.receive = nil
                let clips = [8111, 7355, 6555].map(FlashClient.silent)
                let keys = clips.map(ListeningMemory.recordingKey)
                if scenario == "veto" {
                    for key in keys { store.memory.rememberCached(key, traits: [.drums, .instrumental]) }
                }
                deck.start(store, live: live, saved: Array(clips.prefix(scenario == "chain" ? 3 : 2)))
                func boundary() async throws {
                    let old = deck.piece
                    deck.seek(0.97)
                    try await until { deck.tick(); return deck.waiting || deck.piece != old }
                }
                let opening = deck.currentKeyForCheck
                if scenario == "replay" { try await boundary() }
                if scenario == "second-edit" {
                    let first = "94 BPM"
                    deck.update(deck.flashRevision(first), note: first)
                    FlashClient.deliveries = [6556]
                    try await until { deck.ready }
                    try await boundary()
                    verify(deck.piece.direction.targetBPM == 94 && !deck.pendingChange && !deck.playingEditBuffer)
                }
                let old = deck.piece
                let picks = deck.automaticPicksForCheck
                let command = scenario == "veto" ? "不要鼓点，80 BPM" :
                    scenario == "once" ? "只改下一首，80 BPM，之后照旧" :
                    scenario == "private" ? "今晚多加点钢琴，80 BPM" : "多加点钢琴，80 BPM"
                deck.update(deck.flashRevision(command), note: command)
                try await until { FlashClient.active == 1 && FlashClient.lastCaption.contains("80 BPM") && FlashClient.receive != nil }
                verify(deck.piece == old && deck.playing && deck.pendingChange && !deck.ready)
                verify(deck.bufferedSeconds == 0 && deck.nextPiece.direction == deck.direction)
                let feed = FlashClient.receive!
                if scenario == "skip" {
                    deck.advance()
                    verify(deck.waiting && !deck.hasOutput && !deck.playingEditBuffer)
                    print("PASS edit buffer", live ? "LIVE" : "regular", scenario)
                    continue
                }
                if scenario == "clear" { store.memory.clear() }
                if scenario == "switch" {
                    store.selected = .turbo
                    try await until { deck.backupCount == 0 }
                }
                if scenario == "block" {
                    for key in keys where key != opening { store.memory.excludeRecording(key: key, title: "旧录音") }
                }
                if scenario == "cancel" { deck.update(Direction()) }
                if scenario == "ready" {
                    FlashClient.deliveries = [6100]
                    try await until { deck.ready }
                }
                if scenario == "pcm" || scenario == "short-prefix" {
                    let ms = scenario == "pcm" ? 5000 : 4999
                    await feed(0, Data(count: ms * 48 * 8), true)
                }
                if scenario == "chain" {
                    deck.toggle()
                    verify(!deck.playing && deck.piece == old && !deck.playingEditBuffer)
                    deck.toggle()
                    let latest = "换成 86 BPM"
                    deck.update(deck.flashRevision(latest), note: latest)
                    try await until { FlashClient.lastCaption.contains("86 BPM") && FlashClient.active == 1 }
                    await feed(0, Data(count: 6000 * 48 * 8), true)
                }
                let calls = FlashClient.calls
                try await boundary()
                switch scenario {
                case "once", "veto", "clear", "switch", "block":
                    verify(deck.waiting && !deck.hasOutput && !deck.playingEditBuffer)
                    if scenario == "once" { verify(deck.onlyNextTrack) }
                case "ready", "pcm":
                    verify(deck.playing && !deck.waiting && !deck.pendingChange && !deck.playingEditBuffer)
                    verify(deck.piece.direction == deck.direction && deck.previewing == (scenario == "pcm"))
                case "cancel":
                    verify(deck.playing && !deck.playingEditBuffer && !deck.pendingChange && deck.direction == Direction())
                default:
                    verify(deck.playingEditBuffer && deck.playing && !deck.waiting && deck.gapCount == 0)
                    verify(deck.pendingChange && !deck.ready && deck.bufferedSeconds == 0 && !deck.previewing)
                    verify(deck.nextPiece.direction == deck.direction && deck.direction != deck.piece.direction)
                    verify(deck.automaticPicksForCheck == picks && deck.repeating == (scenario == "replay"))
                    verify((deck.currentKeyForCheck == opening) == (scenario == "replay"))
                    if scenario == "private" {
                        verify(deck.direction.sessionOnly && store.memory.notes.isEmpty)
                        verify(!store.recent.items.contains { $0.key == deck.currentKeyForCheck })
                    }
                    if scenario == "chain" {
                        let first = deck.currentKeyForCheck
                        try await boundary()
                        verify(deck.playingEditBuffer && deck.pendingChange && deck.currentKeyForCheck != first &&
                               deck.currentKeyForCheck != opening && deck.direction.targetBPM == 86)
                    }
                    verify(FlashClient.calls == calls && FlashClient.active == 1)
                    if scenario == "exhaust" || scenario == "replay" {
                        try await boundary()
                        verify(deck.waiting && !deck.hasOutput && deck.gapCount == 1)
                        if live {
                            FlashClient.deliveries = [4999]
                            try await until { deck.resumeBuffer == 4 }
                            verify(deck.buffering && !deck.hasOutput)
                            FlashClient.deliveries = [1001]
                        } else { FlashClient.deliveries = [6100] }
                        try await until { deck.playing && !deck.waiting }
                    } else {
                        let now = deck.piece
                        FlashClient.deliveries = [6100]
                        try await until { deck.ready }
                        verify(deck.piece == now && deck.pendingChange && deck.playingEditBuffer)
                        try await boundary()
                        verify(deck.gapCount == 0 && deck.timing.waitCount == 0 && deck.fallbackCount == 0)
                    }
                    verify(deck.playing && !deck.playingEditBuffer && !deck.pendingChange && deck.piece.direction == deck.direction)
                }
                print("PASS edit buffer", live ? "LIVE" : "regular", scenario)
            }
        }
    }

    @MainActor static func checkRegularFallback(_ root: URL) async throws {
        try await until { FlashClient.active == 0 }
        let test = root.appending(path: "regular-steer")
        let store = GeneratorStore(root: test)
        let deck = Deck(shelf: FlashShelf(root: test, minimumFreeBytes: .max))
        defer { deck.close(); FlashClient.deliveries = nil }
        let old = Direction().adjustFlash("爵士加鼓")
        let next = Direction(request: "无鼓的爵士，女声", meter: "3/4", keyscale: "D minor", vocalLanguage: .english)
        FlashClient.deliveries = [7400, 6900]
        deck.start(store, saved: [FlashClient.silent(8100)])
        deck.update(old)
        try await until { deck.ready }
        deck.advance()
        try await until { deck.ready && !deck.generating }
        let song = deck.piece
        deck.update(next)
        verify(song.direction == old && deck.piece == song && deck.pendingChange && !deck.ready)
        try await until { FlashClient.active == 1 }
        verify(FlashClient.controls?.key == "D minor" && FlashClient.controls?.beats == 3 && FlashClient.controls?.language == "en")
        deck.seek(0.96)
        try await until { deck.waiting }
        verify(!deck.hasOutput && !deck.playing && deck.pendingChange && deck.fallbackCount == 0)
        deck.toggle()
        deck.toggle()
        verify(!deck.hasOutput && deck.playbackRequested)
        FlashClient.deliveries = [5100]
        try await until { deck.playing && deck.piece.direction == next }
        verify(!deck.pendingChange && !deck.repeating)
        print("PASS regular mode rejected stale held take, history and old player, then resumed with new ACE controls.")
    }
}
