import Foundation
import AVFoundation
import Combine

@MainActor final class Deck: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var piece = Piece(id: 0, direction: Direction())
    @Published private(set) var direction = Direction()
    // An empty LIVE queue suspends sound without cancelling the listener's intent.
    @Published private(set) var playbackRequested = true
    var playing: Bool { playbackRequested && !buffering }
    @Published private(set) var live = false
    @Published private(set) var history: [Piece] = []
    @Published private(set) var favorites: [Piece] = []
    @Published private(set) var error: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var waiting = false
    @Published private(set) var repeating = false
    @Published private(set) var generating = false
    struct WebSong: Identifiable {
        let id: String
        let title: String
    }
    @Published var webSong: WebSong?
    private var pendingLibrarySong: (WebSong, Data)?
    @Published var favoriteIssue: String?
    @Published private(set) var preparingAhead = false
    private var extraBudget = 0

    private struct Track {
        let piece: Piece
        let data: Data
        let key: String
        let traits: Set<MusicTrait>
        let seconds: Double
        init(piece: Piece, data: Data, key: String, traits: Set<MusicTrait>, seconds: Double? = nil) {
            self.piece = piece
            self.data = data
            self.key = key
            self.traits = traits
            self.seconds = seconds ?? (try? AVAudioPlayer(data: data).duration) ?? 0
        }

        func fits(_ request: Direction) -> Bool {
            if piece.direction == request { return true }
            if request == Direction() { return false }
            let requirements = MusicTrait.fromNote(request.label)
            guard !requirements.isEmpty else { return false }
            if !request.request.isEmpty {
                // A free-form request may contain a specific story or exclusions
                // that can't be verified from a few instrument labels.
                let parts = request.request.split(whereSeparator: { "，。；,!！;".contains($0) })
                if parts.contains(where: { MusicTrait.fromNote(String($0)).isEmpty }) { return false }
            }
            return requirements.allSatisfy { trait in
                if trait == .vocal { return !traits.isDisjoint(with: [.vocal, .femaleVoice, .maleVoice]) }
                return traits.contains(trait)
            }
        }
    }
    @Published private var queue: [Track] = []
    @Published private var reserves: [Track] = []
    private let shelf: FlashShelf
    private var savedAudio: [FlashShelf.Recording] = []
    private var cacheSerial = 900_000_000
    private var reserveLoader: Task<Void, Never>?
    private var checkingStartup = false
    private var skipped: [String] = []
    private var held: [Track] = []
    private var historyKeys: [Int: String] = [:]
    private var historySerial = 1_000_000_000
    private var playedAt: [String: Date] = [:]
    private var shouldLogPlay = false
    private var previousSession: Set<String> = []
    private var followDirection: Direction?
    private var appliedDirection = Direction()
    private(set) var fallbackCount = 0
    private(set) var gapCount = 0
    private var engine: GeneratorStore?
    private var subscriptions: Set<AnyCancellable> = []
    private var server: FlashClient?
    #if SUITING_MAGENTA
    private var magenta: MagentaSession?
    private var stream: MagentaLive?
    private var streamPCM = Data()
    private var streamTraits: Set<MusicTrait> = []
    #endif
    private var replayBeforeStream = false
    @Published private(set) var streaming = false
    @Published private(set) var queuedSeconds = 0
    private var wantsFlash = false
    private var online = false
    private var submittedBatch: UUID?
    private var requestedReplay: Task<Void, Never>?
    private var output: AVAudioPlayer?
    private var outgoing: AVAudioPlayer?
    private var pending: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private var failures = 0
    private var revision = 0
    private var serial = 0
    private var started = false
    private var mutedForInput = false
    private var recordings: [Int: Track] = [:]
    private var favoriteKeys: [Int: String] = [:]
    private var sessionNotes: [UUID] = []
    private var visit = ListeningVisit()
    private var openingKey: String?
    private let liveCapacity = 5
    private let targetSeconds: Double = 21 * 60
    static let resumeSeconds = 5

    private var localLive: Bool {
        #if SUITING_MAGENTA
        if magenta != nil { return false }
        #endif
        return live && !online && (wantsFlash || checkingStartup)
    }
    var buffering: Bool { waiting && localLive }

    // The service publishes complete recordings. Count playable audio, never
    // generation time, a partial download, a duplicate or a previous direction.
    private var unavailableKeys: Set<String> {
        var keys = previousSession.union(historyKeys.values).union(skipped)
        if let current = recordings[piece.id] { keys.insert(current.key) }
        return keys
    }
    private var liveSupply: [Track] {
        var seen = unavailableKeys
        return (queue + reserves).filter {
            $0.seconds.isFinite && $0.seconds > 0 && $0.fits(direction) && seen.insert($0.key).inserted
        }
    }

    init(shelf: FlashShelf = FlashShelf()) {
        self.shelf = shelf
        super.init()
    }

    private var candidate: Piece {
        let recipe = engine?.memory.personalized(direction, index: serial, flash: wantsFlash || online)
        return Piece(id: serial, direction: direction, viaFlash: wantsFlash && !online, personalization: recipe)
    }
    var nextPiece: Piece { queue.first?.piece ?? candidate }
    var ready: Bool { !queue.isEmpty }
    var buffered: Int { queue.count }
    var backupCount: Int { reserves.count }
    var isFavorite: Bool { isFavorite(piece) }
    var bufferedSeconds: Int {
        if localLive { return Int(liveSupply.reduce(0.0) { $0 + $1.seconds }) }
        let backup = wantsFlash && !online ? reserves : []
        return Int((queue + backup).reduce(0.0) { $0 + $1.seconds })
    }
    var remembersHistory: Bool { engine?.memory.enabled == true }
    // Only count unheard default Flash tracks for a one-off local top-up.
    var unheardSeconds: Int {
        let heard = previousSession.union(historyKeys.values)
        var seen = Set<String>()
        return Int((queue + reserves).reduce(0.0) { sum, track in
            guard track.piece.viaFlash, track.piece.direction == Direction(),
                  !heard.contains(track.key), seen.insert(track.key).inserted else { return sum }
            return sum + track.seconds
        })
    }
    var canPrepareAhead: Bool {
        started && live && !playbackRequested && !online && engine?.suno.active == false &&
            wantsFlash && server != nil && direction == Direction() && error == nil &&
            engine?.generationError == nil && (engine?.freeBytes ?? 0) >= 2_000_000_000 && unheardSeconds < 20 * 60
    }
    func togglePreparation() {
        if preparingAhead {
            preparingAhead = false
            if queue.count >= liveCapacity { cancelProducer() }
        } else if canPrepareAhead {
            extraBudget = 24
            preparingAhead = true
            pump()
        }
    }
    var isFollowing: Bool { followDirection != nil }
    var pendingChange: Bool { appliedDirection != direction }
    var hasOutput: Bool { output != nil || streaming }
    private var volume: Float {
        #if SILENT_UI_TEST
        0
        #else
        mutedForInput ? 0.08 : 0.72
        #endif
    }

    /// Play from a short list immediately. Probe the model and validate the rest
    /// of the disk inventory independently of first sound.
    func open(_ store: GeneratorStore, live: Bool) async {
        guard !started else { return }
        async let service: Void = store.bootstrap()
        let preferLocal = store.useFlashOnOpen
        if serial == 0 && preferLocal { serial = Int.random(in: 0..<Piece.names.count) }
        let recent = store.memory.enabled ? Set(store.recent.items.map(\.key)) : []
        var songs = preferLocal ? await shelf.recordings(limit: 4, recent: recent) : []
        guard !Task.isCancelled else { return }
        if preferLocal, let url = Bundle.main.url(forResource: "Opening", withExtension: "wav"),
           let opening = try? Data(contentsOf: url, options: .mappedIfSafe),
           let player = try? AVAudioPlayer(data: opening), player.duration > 0 {
            let key = ListeningMemory.recordingKey(opening)
            openingKey = key
            if !songs.contains(where: { $0.key == key }) {
                songs.append(.init(key: key, data: opening, seconds: player.duration))
            }
        }
        checkingStartup = preferLocal && !songs.isEmpty
        begin(store, live: live, saved: songs)
        if preferLocal && songs.count >= 4 {
            reserveLoader = Task { [weak self, shelf] in
                let library = await shelf.recordings(recent: recent)
                guard let self, self.started, !Task.isCancelled else { return }
                let used = Set((self.reserves + self.queue + Array(self.recordings.values)).map(\.key))
                self.savedAudio = library.filter { !used.contains($0.key) }
                self.seedReserves()
                if self.buffering { self.pump() }
            }
        }
        await service
        guard started, !Task.isCancelled else { return }
        checkingStartup = false
        syncEngine()
        pump()
    }

    func start(_ store: GeneratorStore? = nil, live: Bool = false, saved: [Data] = []) {
        begin(store, live: live, saved: saved.map { audio in
            .init(key: ListeningMemory.recordingKey(audio), data: audio,
                  seconds: (try? AVAudioPlayer(data: audio).duration) ?? 0)
        })
    }

    private func begin(_ store: GeneratorStore?, live: Bool, saved: [FlashShelf.Recording]) {
        guard !started else { return }
        started = true
        self.live = live
        savedAudio = saved
        engine = store
        server = store?.client
        #if SUITING_MAGENTA
        magenta = store?.magenta
        #endif
        wantsFlash = store?.flashSelected ?? false
        online = store?.suno.active ?? false
        if let store {
            restoreHistory(store)
            favoriteKeys.removeAll()
            favorites = store.memory.library.items.enumerated().map { index, saved in
                // Restored versions live outside this session's generation sequence.
                let id = 1_200_000_000 + index
                favoriteKeys[id] = saved.key
                return Piece(id: id, direction: Direction(), viaFlash: saved.viaFlash,
                             savedTitle: saved.title, sunoID: saved.sunoID)
            }
            store.suno.$batchID.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncProvider() }.store(in: &subscriptions)
            store.suno.recovered.sink { [weak self] result in
                guard let self, self.started, self.online, self.engine?.suno.active == true else { return }
                self.enqueueSuno(result.1, for: result.0)
            }.store(in: &subscriptions)
            store.suno.$signedIn.dropFirst().sink { [weak self] connected in
                if !connected { self?.discardSunoAudio() }
            }.store(in: &subscriptions)
            store.memory.changes.sink { [weak self] event in self?.memoryChanged(event) }
                .store(in: &subscriptions)
            store.$selected.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncEngine(switchedModel: true) }.store(in: &subscriptions)
            #if SUITING_MAGENTA
            let outputChanges = store.$client.combineLatest(store.$flashSelected, store.$magenta)
            #else
            let outputChanges = store.$client.combineLatest(store.$flashSelected)
            #endif
            outputChanges.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncEngine() }.store(in: &subscriptions)
            store.$retryID.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.retry() }.store(in: &subscriptions)
        }
        seedReserves()
        if let (song, audio) = pendingLibrarySong {
            pendingLibrarySong = nil
            playFromLibrary(id: song.id, title: song.title, data: audio)
        } else if !reserves.isEmpty { playReserve(0, overlap: false) }
        pump()
    }

    private func seedReserves() {
        guard wantsFlash || checkingStartup else { return }
        var ranked: [(Track, Double)] = []
        for saved in savedAudio {
            let key = saved.key
            let traits: Set<MusicTrait> = key == openingKey ? [.piano, .calm, .instrumental] :
                engine?.memory.tags(for: key) ?? []
            let nameIndex = key.utf8.reduce(0) { ($0 * 31 + Int($1)) % Piece.names.count }
            let savedTitle = engine?.memory.library.items.first { $0.key == key }?.title ??
                history.first(where: { historyKeys[$0.id] == key })?.title ??
                (key == openingKey ? "初见" : Piece.names[nameIndex])
            let song = Piece(id: cacheSerial, direction: Direction(), viaFlash: true, savedTitle: savedTitle)
            let track = Track(piece: song, data: saved.data, key: key, traits: traits, seconds: saved.seconds)
            let recentIndex = history.firstIndex { historyKeys[$0.id] == key }
            let cooldown = recentIndex.map { 100.0 - 2.0 * Double($0) } ?? 0
            let score = engine?.memory.affinity(for: key, traits: traits) ?? 0
            ranked.append((track, score - cooldown - (key == openingKey ? 1 : 0)))
            cacheSerial += 1
        }
        reserves += ranked.sorted { $0.1 > $1.1 }.map(\.0)
        savedAudio.removeAll()
    }

    private func playReserve(_ index: Int, overlap: Bool) {
        let track = reserves.remove(at: index)
        play(track, overlap: overlap, repeatPlay: previousSession.contains(track.key))
    }

    private func restoreHistory(_ store: GeneratorStore) {
        guard store.memory.enabled else { return }
        previousSession = Set(store.recent.items.map(\.key))
        history = store.recent.items.map { item in
            let id = historySerial
            historySerial += 1
            historyKeys[id] = item.key
            playedAt[item.key] = item.date
            return Piece(id: id, direction: Direction(), viaFlash: item.viaFlash,
                         savedTitle: item.title, sunoID: item.sunoID)
        }
    }

    func close() {
        webSong = nil
        pendingLibrarySong = nil
        guard started else { return }
        started = false
        subscriptions.removeAll()
        requestedReplay?.cancel()
        reserveLoader?.cancel()
        reserveLoader = nil
        checkingStartup = false
        engine?.suno.stop()
        cancelProducer()
        #if SUITING_MAGENTA
        magenta = nil
        #endif
        replayBeforeStream = false
        output?.delegate = nil
        output?.stop()
        output = nil
        stopTail()
        queue.removeAll()
        reserves.removeAll()
        savedAudio.removeAll()
        held.removeAll()
        skipped.removeAll()
        previousSession.removeAll()
        history.removeAll()
        historyKeys.removeAll()
        playedAt.removeAll()
        recordings.removeAll()
        followDirection = nil
        sessionNotes.removeAll()
        direction = Direction()
        appliedDirection = Direction()
        playbackRequested = true
        repeating = false
        waiting = false
        progress = 0
        error = nil
        mutedForInput = false
        shouldLogPlay = false
        fallbackCount = 0
        gapCount = 0
        visit = ListeningVisit()
        engine?.generation = ""
        engine = nil
    }

    private func syncEngine(switchedModel: Bool = false) {
        #if SUITING_MAGENTA
        guard started, let engine, switchedModel || server != engine.client ||
                magenta !== engine.magenta || wantsFlash != engine.flashSelected else { return }
        let changedSource = switchedModel || wantsFlash != engine.flashSelected
        server = engine.client
        magenta = engine.magenta
        #else
        guard started, let engine, switchedModel || server != engine.client || wantsFlash != engine.flashSelected else { return }
        let changedSource = switchedModel || wantsFlash != engine.flashSelected
        server = engine.client
        #endif
        wantsFlash = engine.flashSelected
        guard !online else { return }
        let wasStreaming = streaming
        cancelProducer()
        #if SUITING_MAGENTA
        if magenta == nil { replayBeforeStream = false }
        #endif
        // A transient disconnect keeps every buffered Flash song available.
        if changedSource {
            queue.removeAll()
            held.removeAll()
            if !wantsFlash { direction.request = "" }
            seedReserves()
        }
        if wasStreaming { bridgeFromLive() }
        if output == nil && !waiting && wantsFlash && !reserves.isEmpty { playReserve(0, overlap: false) }
        pump()
    }

    private func discardSunoAudio() {
        webSong = nil
        pendingLibrarySong = nil
        requestedReplay?.cancel()
        requestedReplay = nil
        queue.removeAll { $0.piece.sunoID != nil }
        held.removeAll { $0.piece.sunoID != nil }
        recordings = recordings.filter { $0.value.piece.sunoID == nil }
        stopTail()
        guard piece.sunoID != nil else { return }
        replayBeforeStream = false
        output?.delegate = nil
        output?.stop()
        output = nil
        visit = ListeningVisit()
        shouldLogPlay = false
        waiting = true
        repeating = false
        progress = 0
        if !online && !queue.isEmpty { play(queue.removeFirst()) }
        if !online { pump() }
    }

    private func syncProvider() {
        guard started, let engine else { return }
        if online != engine.suno.active {
            let wasStreaming = streaming
            cancelProducer()
            replayBeforeStream = false
            online = engine.suno.active
            queue.removeAll()
            held.removeAll()
            if !online {
                seedReserves()
                if !wantsFlash { direction.request = "" }
            }
            if wasStreaming { bridgeFromLive() }
        }
        pump()
    }

    func setLive(_ enabled: Bool) {
        guard enabled != live else { return }
        live = enabled
        if !enabled { preparingAhead = false }
        #if SUITING_MAGENTA
        if magenta != nil && !online {
            let wasStreaming = streaming
            cancelProducer()
            replayBeforeStream = false
            queue.removeAll()
            held.removeAll()
            if wasStreaming { bridgeFromLive() }
            pump()
            return
        }
        #endif
        if !enabled && !online {
            if ready || recovery != nil { cancelProducer() }
            if queue.count > 1 { queue.removeSubrange(1...) }
        } else if waiting && playing && !localLive {
            transition(automatic: true)
        }
        pump()
    }

    func update(_ newValue: Direction, note: String? = nil) {
        if newValue == Direction() { sessionNotes.removeAll(); followDirection = nil }
        else if let note, let id = engine?.memory.addNote(note) { sessionNotes.append(id) }
        guard newValue != direction else { return }
        direction = newValue
        #if SUITING_MAGENTA
        if let stream {
            // Keep the decoder history and all already-scheduled audio intact.
            stream.steer(candidate)
            return
        }
        #endif
        rebuildQueue(steering: true)
    }

    private func memoryChanged(_ event: ListeningMemory.Change) {
        // Never interpret a partial play across a privacy boundary.
        visit = ListeningVisit()
        #if SUITING_MAGENTA
        if streaming {
            // Never persist a partial recording across a privacy boundary.
            streamPCM.removeAll()
            streaming = false
        }
        #endif
        // Never submit another billable request as a side effect of a privacy control.
        if online { engine?.suno.stop() }
        switch event {
        case .clear:
            direction = Direction()
            followDirection = nil
            sessionNotes.removeAll()
            clearHistory()
            skipped.removeAll()
        case .forget(let id):
            if sessionNotes.contains(id) {
                sessionNotes.removeAll { $0 == id }
                direction = followDirection ?? Direction()
                for remaining in sessionNotes {
                    guard let text = engine?.memory.notes.first(where: { $0.id == remaining })?.text else { continue }
                    direction = wantsFlash ? direction.adjustFlash(text) : direction.applying(text) ?? direction
                }
            }
        case .enabled:
            clearHistory()
            if let engine, engine.memory.enabled { restoreHistory(engine) }
        }
        rebuildQueue()
    }

    private func clearHistory() {
        shouldLogPlay = false
        requestedReplay?.cancel()
        history.removeAll()
        historyKeys.removeAll()
        playedAt.removeAll()
        previousSession.removeAll()
        recordings = recordings.filter { $0.key == piece.id }
    }

    private func rebuildQueue(steering: Bool = false) {
        // A paid submission can finish in its original direction. Keep its
        // takes available, without claiming the new request was fulfilled.
        if !online || !steering { cancelProducer() }
        if steering && (wantsFlash || online) {
            let prepared = queue + held
            queue = Array(prepared.filter { $0.fits(direction) }.prefix(liveCapacity))
            let keep = Set(queue.map(\.key))
            held = Array(prepared.filter { !keep.contains($0.key) }.prefix(10))
            if !online && direction != Direction() && queue.isEmpty,
               let slot = reserves.firstIndex(where: { $0.fits(direction) && !previousSession.contains($0.key) }) {
                queue.append(reserves.remove(at: slot))
            }
        } else {
            // Only reuse IDs when no recording in that range was retained or heard.
            if !wantsFlash && !online, let first = queue.first { serial = first.piece.id }
            queue.removeAll()
            held.removeAll()
        }
        pump()
    }

    func setRecording(_ recording: Bool) {
        mutedForInput = recording
        if recording { stopTail() }
        output?.setVolume(volume, fadeDuration: recording ? 0.08 : 0.30)
        #if SUITING_MAGENTA
        stream?.setVolume(volume)
        #endif
    }

    func tick() {
        if outgoing?.isPlaying == false { outgoing = nil }
        if streaming { return }
        guard let player = output, player.isPlaying else { return }
        let time = player.currentTime
        if let signal = visit.sample(time, duration: player.duration) { learn(signal) }
        progress = time / max(0.1, player.duration)
        #if SUITING_MAGENTA
        if replayBeforeStream, live, playing, magenta != nil, !online, player.duration - time <= 1.6 {
            replayBeforeStream = false
            pump()
        }
        if stream != nil { return }
        #endif
        // Only crossfade to a ready track. Otherwise let the last note play
        // and let the finish delegate enter the waiting state exactly once.
        if live, playing, time > 0.25, player.duration - time <= min(1.5, player.duration * 0.25) {
            if localLive && liveSupply.isEmpty { return }
            transition(automatic: true)
        }
    }

    func seek(_ value: Double) {
        guard let player = output else { return }
        #if SUITING_MAGENTA
        if stream != nil, !streaming, (1 - value) * player.duration > 1.6 {
            stopStream()
            replayBeforeStream = true
        }
        #endif
        stopTail()
        player.volume = volume
        progress = min(0.999, max(0, value))
        player.currentTime = progress * player.duration
        visit.seek(to: player.currentTime)
    }

    func toggle() {
        webSong = nil
        if error != nil { playbackRequested = true; retry(); return }
        playbackRequested.toggle()
        #if SUITING_MAGENTA
        if playing { stream?.resume() } else { stream?.pause() }
        #endif
        if playbackRequested { preparingAhead = false }
        if !playbackRequested {
            requestedReplay?.cancel()
            stopTail()
            output?.pause()
            output?.volume = volume
        } else if let output {
            guard output.play() else { fail(); return }
            notePlayback()
        }
        pump()
    }

    private func retry() {
        cancelProducer()
        if error != nil {
            error = nil
            if let track = recordings[piece.id] { play(track) }
        }
        pump()
    }

    private func identity(_ item: Piece) -> String? {
        recordings[item.id]?.key ?? historyKeys[item.id] ?? favoriteKeys[item.id]
    }

    // In file order, starting at Covers/00.jpg. A LIVE minute has a title
    // before it has recorded audio. Use that same title on saved snapshots.
    static let coverTitles = [
        ["日落之前", "白帆远去", "初见"], ["雨季以后", "透明的伞"],
        ["夜航", "借一点星光"], ["靠窗的位置", "木窗框"],
        ["岛屿来信", "海平面以北"], ["月光停留", "河湾过夜"],
        ["晨间列车", "电车转弯", "旧车票"], ["山外的云", "昨天的天气"],
        ["深海来电", "浮标"], ["星期天的海", "潮汐表", "空白明信片"],
        ["绿荫", "三月小径"], ["风吹过站台", "月台尽头"],
        ["石阶上的猫", "青苔巷口"], ["青梅时节", "初霜"],
        ["风筝线", "起风的屋顶"], ["蓝色邮筒", "一封慢信"],
        ["空椅子", "漫长的午休"], ["小满", "春天的回声"],
        ["橘子汽水", "半杯晚霞"], ["上弦月", "小小天文馆"],
        ["檐下的燕子", "候鸟南飞"], ["旧书摊", "橱窗倒影"],
        ["松针与雪", "雪地脚印"], ["留声机", "黄昏照相馆"],
        ["野草莓", "路过你的花园"], ["夜市散场", "第一盏路灯"],
        ["雾里的桥", "雾散一刻"], ["风铃借宿", "雨滴练习曲"],
        ["落叶圆舞曲", "晚风散步"], ["末班渡轮", "遥远的汽笛"],
        ["玻璃温室", "栀子初开"], ["无人公路"],
        ["午后收音机", "六点零五"], ["桂花落在肩上", "再过一条街"],
        ["岸边来客"], ["铅笔画", "未完的拼图"],
    ]
    private static let coverByTitle = Dictionary(uniqueKeysWithValues:
        coverTitles.enumerated().flatMap { index, titles in titles.map { ($0, index) } }
    )

    func artwork(for item: Piece) -> Int {
        // A Suno clip can later be loaded from the catalog under a different title.
        if item.sunoID == nil {
            let title = item.title
            let base = title.range(of: " · ").map { String(title[..<$0.lowerBound]) } ?? title
            if let index = Self.coverByTitle[base] { return index }
        }
        let key = item.sunoID ?? identity(item) ?? item.title
        return key.utf8.reduce(0) { ($0 * 31 + Int($1)) % Self.coverTitles.count }
    }

    private func traits(for item: Piece) -> Set<MusicTrait> {
        #if SUITING_MAGENTA
        if streaming && item.id == piece.id { return streamTraits }
        #endif
        if let track = recordings[item.id] { return track.traits }
        guard let engine, engine.memory.enabled, let key = identity(item) else { return [] }
        return engine.recent.items.first(where: { $0.key == key })?.traits ?? engine.memory.tags(for: key)
    }

    func subtitle(for item: Piece) -> String {
        var parts: [String] = []
        if let key = identity(item), let date = playedAt[key] {
            let day = Calendar.current
            let stamp = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(Locale(identifier: "zh_CN")))
            if day.isDateInToday(date) { parts.append(stamp) }
            else if day.isDateInYesterday(date) { parts.append("昨天 " + stamp) }
            else { parts.append(date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "zh_CN")))) }
        }
        if item.sunoID != nil { parts.append("Suno") }
        let tags = traits(for: item)
        let order: [MusicTrait] = [.jazz, .rock, .folk, .electronic, .classical, .ambient, .piano, .guitar,
                                 .flute, .strings, .drums, .bass, .femaleVoice, .maleVoice, .vocal,
                                 .calm, .brisk, .instrumental, .sparsePiano, .noPiano]
        parts += order.filter(tags.contains).prefix(2).map(\.title)
        return parts.isEmpty ? (item.viaFlash ? "本机生成" : "内置试听") : parts.joined(separator: " · ")
    }

    private func similarDirection(_ item: Piece) -> Direction? {
        guard var next = Direction.fromTraits(traits(for: item)) else { return nil }
        if !wantsFlash && !online {
            next.request = ""
            if next == Direction() { return nil }
        }
        return next
    }

    func canFollow(_ item: Piece) -> Bool { similarDirection(item) != nil }

    func follow(_ item: Piece) {
        guard let next = similarDirection(item) else { return }
        sessionNotes.removeAll()
        followDirection = next
        update(next)
    }

    func isFavorite(_ item: Piece) -> Bool {
        guard let key = identity(item) else { return false }
        return favoriteKeys.values.contains(key)
    }

    func isCurrent(_ item: Piece) -> Bool {
        guard let key = identity(item) else { return false }
        return key == identity(piece)
    }

    private func localRecording(_ item: Piece, key: String) -> Data? {
        if let data = recordings[item.id]?.data { return data }
        guard let engine else { return nil }
        if let data = engine.memory.library.audio(for: key) { return data }
        return engine.memory.enabled ? engine.recent.audio(for: key) : nil
    }

    func like() { like(piece) }

    func like(_ item: Piece) {
        #if SUITING_MAGENTA
        if streaming && item.id == piece.id && !isFavorite(item) {
            // Save exactly the music heard up to the tap, never a regenerated take.
            let snapshot = streamTrack()
            recordings[item.id] = snapshot
        }
        #endif
        guard let key = identity(item) else { return }
        let adding = !isFavorite(item)
        let tags = traits(for: item)
        do {
            if adding {
                if let id = item.sunoID {
                    try engine?.memory.library.bookmark(id: id, title: item.title)
                } else if let data = localRecording(item, key: key) {
                    try engine?.memory.library.add(key: key, title: item.title, viaFlash: item.viaFlash, data: data)
                } else {
                    favoriteIssue = "无法读取原版录音。"
                    return
                }
                favoriteKeys[item.id] = key
                favorites.insert(item, at: 0)
            } else {
                try engine?.memory.library.remove(key: key)
                favorites.removeAll { favoriteKeys[$0.id] == key }
                favoriteKeys = favoriteKeys.filter { $0.value != key }
            }
            engine?.memory.setLiked(adding, key: key, traits: tags)
        } catch { favoriteIssue = error.localizedDescription }
    }

    func pauseForWebPlayer() {
        requestedReplay?.cancel()
        playbackRequested = false
        #if SUITING_MAGENTA
        stream?.pause()
        #endif
        stopTail()
        output?.pause()
        output?.volume = volume
    }

    // Library playback is always user-initiated. Do not start a paid request.
    func playFromLibrary(id: String, title: String, data: Data) {
        guard started else {
            pendingLibrarySong = (WebSong(id: id, title: title), data)
            return
        }
        webSong = nil
        requestedReplay?.cancel()
        preparingAhead = false
        let song = history.first(where: { $0.sunoID == id }) ?? favorites.first(where: { $0.sunoID == id })
            ?? Piece(id: historySerial, direction: Direction(), savedTitle: title, sunoID: id)
        historySerial += 1
        playbackRequested = true
        play(Track(piece: song, data: data, key: "suno:" + id, traits: traits(for: song)), manualReplay: true)
    }

    func replay(_ item: Piece) {
        requestedReplay?.cancel()
        preparingAhead = false
        webSong = nil
        if let id = item.sunoID, let data = engine?.suno.files.audio(for: id) {
            playFromLibrary(id: id, title: item.title, data: data)
            return
        }
        if item.sunoID != nil && engine?.suno.signedIn != true {
            favoriteIssue = "请先在设置的「线上」页登录 Suno，再回听这首歌。"
            return
        }
        let track: Track
        if let found = recordings[item.id] { track = found }
        else if let id = item.sunoID, let engine {
            requestedReplay = Task { [weak self] in
                do {
                    let data = try await engine.suno.replay(id: id)
                    guard let self, self.started, !Task.isCancelled, engine.suno.signedIn else { return }
                    self.playbackRequested = true
                    self.play(Track(piece: item, data: data, key: "suno:" + id,
                                    traits: self.traits(for: item)), manualReplay: true)
                    self.pump()
                } catch {
                    guard let self, self.started, !Task.isCancelled, engine.suno.signedIn else { return }
                    self.pauseForWebPlayer()
                    self.webSong = WebSong(id: id, title: item.title)
                }
            }
            return
        }
        else if let key = identity(item), let data = localRecording(item, key: key) {
            track = Track(piece: item, data: data, key: key, traits: traits(for: item))
        } else { favoriteIssue = "这首歌的原版录音已不可用。"; return }
        playbackRequested = true
        play(track, manualReplay: true)
        pump()
    }

    func advance() {
        guard !buffering else { return }
        requestedReplay?.cancel()
        #if SUITING_MAGENTA
        if let stream {
            if !playing {
                stopStream()
                pump()
                return
            }
            stream.skip()
            return
        }
        if replayBeforeStream {
            replayBeforeStream = false
            pump()
            if stream != nil { return }
        }
        #endif
        transition(automatic: false)
    }

    private func learn(_ signal: ListeningMemory.Signal) {
        guard let track = recordings[piece.id] else { return }
        engine?.memory.record(signal, key: track.key, traits: track.traits)
    }

    private func playFromSupply(_ track: Track, overlap: Bool) {
        queue.removeAll { $0.key == track.key }
        reserves.removeAll { $0.key == track.key }
        play(track, overlap: overlap)
    }

    private func resumeIfReady() {
        guard waiting, !online else { return }
        if localLive {
            // A skip in regular mode can leave the previous player attached.
            // Detach it on entry to LIVE too, so Play cannot restart that song.
            if let old = output {
                old.delegate = nil
                old.stop()
                output = nil
                stopTail()
                repeating = false
            }
            guard playbackRequested else { return }
            let supply = liveSupply
            guard let next = supply.first,
                  supply.reduce(0.0, { $0 + $1.seconds }) >= Double(Self.resumeSeconds) else { return }
            playFromSupply(next, overlap: false)
        } else if output == nil && !queue.isEmpty {
            // Leaving LIVE releases the minimum, even if the producer is offline.
            play(queue.removeFirst())
        }
    }

    private func transition(automatic: Bool) {
        if replayBeforeStream { replayBeforeStream = false }
        if let player = output, !waiting, playing,
           let signal = visit.end(automatic: automatic, duration: player.duration) {
            learn(signal)
        }
        let current = recordings[piece.id]?.key
        if !automatic, let current {
            skipped = [current] + skipped.filter { $0 != current }.prefix(4)
        }
        let fade = live && automatic
        if localLive {
            if let next = liveSupply.first {
                playFromSupply(next, overlap: fade)
            } else {
                if automatic { gapCount += 1 }
                waiting = true
                progress = automatic ? 1 : 0
            }
        } else if let slot = queue.firstIndex(where: { $0.key != current && !skipped.contains($0.key) }) {
            play(queue.remove(at: slot), overlap: fade)
        } else if !online && (wantsFlash || checkingStartup),
                  let index = reserves.firstIndex(where: { $0.fits(direction) && !skipped.contains($0.key) && $0.key != current }) {
            playReserve(index, overlap: fade)
        } else if let next = fallback(automatic: automatic, current: current) {
            let heard = previousSession.contains(next.key) || historyKeys.values.contains(next.key) || next.key == current
            play(next, overlap: fade, repeatPlay: heard)
        } else if !queue.isEmpty {
            play(queue.removeFirst(), overlap: fade, repeatPlay: true)
        } else {
            if automatic && output?.isPlaying != true { gapCount += 1 }
            waiting = true
        }
        pump()
    }

    private func fallback(automatic: Bool, current: String?) -> Track? {
        let noMore = online && !generating && engine?.suno.remaining == 0
        guard live || noMore || (automatic && (online || wantsFlash || checkingStartup)) else { return nil }
        let instrumentOnly = Direction.voice(in: MusicTrait.fromNote(direction.request)) == .instrumental
        func allowed(_ track: Track) -> Bool {
            !instrumentOnly || track.traits.contains(.instrumental)
        }
        // Do not spend another request just because the user skipped. A ready,
        // unheard bridge is preferable to restarting the song they just left.
        let bridgeIndex = held.firstIndex { allowed($0) && $0.key != current && !skipped.contains($0.key) }
        let prior = history.reversed().compactMap { recordings[$0.id] }.filter { track in
            allowed(track) && (online ? track.piece.sunoID != nil :
                track.piece.sunoID == nil && track.piece.viaFlash == wantsFlash)
        }
        let freshEnough = prior.filter { $0.key != current && !skipped.contains($0.key) }
        if direction != Direction(), let match = freshEnough.first(where: { $0.fits(direction) }) { return match }
        if let bridgeIndex { return held.remove(at: bridgeIndex) }
        if live && !online, let slot = reserves.firstIndex(where: { allowed($0) && $0.key != current && !skipped.contains($0.key) }) {
            return reserves.remove(at: slot)
        }
        // Restore previously played originals lazily. Cloud bookmarks must
        // never trigger network activity simply to fill a gap.
        if live, !online, let engine, engine.memory.enabled {
            for item in history.reversed() where item.sunoID == nil && item.viaFlash == wantsFlash && recordings[item.id] == nil {
                guard let key = historyKeys[item.id], key != current, !skipped.contains(key) else { continue }
                let tags = traits(for: item)
                guard !instrumentOnly || tags.contains(.instrumental),
                      let audio = engine.recent.audio(for: key) else { continue }
                return Track(piece: item, data: audio, key: key, traits: tags)
            }
        }
        if let other = freshEnough.first { return other }
        if let oldest = prior.first(where: { $0.key != current }) { return oldest }
        if let only = prior.first { return only }
        if let track = recordings[piece.id], allowed(track), live || automatic { return track }
        return nil
    }

    // One producer, independent from playback. Only direction/source changes,
    // explicit stops and retries can invalidate the in-flight generation.
    private func cancelProducer() {
        #if SUITING_MAGENTA
        stopStream()
        #endif
        preparingAhead = false
        revision += 1
        pending?.cancel()
        if online { engine?.suno.cancelJob() }
        pending = nil
        recovery?.cancel()
        recovery = nil
        failures = 0
        generating = false
        engine?.generation = ""
        engine?.generationError = nil
    }

    private func pump() {
        guard started, error == nil else { return }
        resumeIfReady()
        guard pending == nil, recovery == nil, error == nil,
              !checkingStartup || (wantsFlash && server != nil) else { return }
        if online || engine?.suno.active == true {
            if online { pumpSuno() }
            return
        }
        #if SUITING_MAGENTA
        let hasStreamSource = magenta != nil
        if live, let magenta {
            if output == nil { replayBeforeStream = false }
            if !replayBeforeStream && stream == nil { startStream(magenta) }
            return
        }
        #else
        let hasStreamSource = false
        #endif
        if wantsFlash && server == nil && !hasStreamSource {
            if engine?.starting != true { engine?.generationError = "本机服务已断开，等待重新连接" }
            return
        }
        // Pausing limits work to the immediate queue unless the listener
        // explicitly asked for one local top-up while paused.
        if preparingAhead && (extraBudget <= 0 || !canPrepareAhead) { preparingAhead = false }
        let continuous = live && wantsFlash && (playbackRequested || preparingAhead)
        guard continuous || queue.count < (live ? liveCapacity : 1) else {
            engine?.generation = live ? "已备好 \(buffered) 首" : "下一首已就绪"
            return
        }
        if preparingAhead { extraBudget -= 1 }
        let item = candidate
        let client = server
        #if SUITING_MAGENTA
        let renderer = magenta
        #endif
        if wantsFlash, let free = engine?.freeBytes, free < 1_500_000_000 {
            generationFailed("磁盘空间不足，请先腾出空间", lowSpace: true)
            return
        }
        revision += 1
        let ticket = revision
        engine?.generationError = nil
        generating = true
        pending = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let onUpdate: @Sendable (String) -> Void = { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self, self.revision == ticket, self.pending != nil else { return }
                        self.engine?.generation = text
                    }
                }
                let data: Data
                #if SUITING_MAGENTA
                if let renderer, item.viaFlash {
                    data = try await renderer.render(item, progress: onUpdate)
                } else {
                    data = try await Self.render(item, client: client, onUpdate: onUpdate)
                }
                #else
                data = try await Self.render(item, client: client, onUpdate: onUpdate)
                #endif
                try Task.checkCancellation()
                let fresh = await Task.detached {
                    #if SUITING_MAGENTA
                    Track(piece: item, data: data, key: ListeningMemory.recordingKey(data),
                          traits: renderer == nil ? MusicTrait.fromPiece(item) : item.magentaTraits)
                    #else
                    Track(piece: item, data: data, key: ListeningMemory.recordingKey(data),
                          traits: MusicTrait.fromPiece(item))
                    #endif
                }.value
                guard let self, self.revision == ticket, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                guard fresh.seconds.isFinite, fresh.seconds > 0 else {
                    self.generationFailed("生成的音频无法播放")
                    return
                }
                self.failures = 0
                self.serial += 1
                if self.localLive && (self.unavailableKeys.contains(fresh.key) ||
                    self.queue.contains(where: { $0.key == fresh.key }) ||
                    self.reserves.contains(where: { $0.key == fresh.key })) {
                    // Never let a duplicate consume a queue slot or become the
                    // first song again when the listener turns LIVE off.
                    self.pump()
                    return
                }
                if item.viaFlash && item.direction == Direction() {
                    self.engine?.memory.rememberCached(fresh.key, traits: fresh.traits)
                    Task(priority: .utility) { [shelf = self.shelf] in await shelf.save(data) }
                }
                if !self.buffering && (self.output == nil || self.waiting) {
                    self.play(fresh)
                } else {
                    // Keep the immediate next song stable and bound memory even
                    // if the engine eventually outruns real time.
                    if self.queue.count >= self.liveCapacity {
                        let spare = self.queue.remove(at: 1)
                        if spare.piece.viaFlash && self.direction == Direction() &&
                            !self.reserves.contains(where: { $0.key == spare.key }) {
                            self.reserves.insert(spare, at: 0)
                            while !self.reserves.isEmpty &&
                                    (self.reserves.count > 24 || Double(self.bufferedSeconds) > self.targetSeconds) {
                                if let index = self.reserves.lastIndex(where: { self.previousSession.contains($0.key) }) {
                                    self.reserves.remove(at: index)
                                } else { self.reserves.removeLast() }
                            }
                        }
                    }
                    self.queue.append(fresh)
                }
                self.pump()
            } catch {
                guard let self, self.revision == ticket, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                self.generationFailed(error.localizedDescription)
            }
        }
    }

    private func enqueueSuno(_ clips: [SunoClip], for item: Piece) {
        var template = item
        template.sunoID = clips.first?.id
        let traits = MusicTrait.fromPiece(template)
        for clip in clips {
            let song = Piece(id: self.serial, direction: item.direction,
                             personalization: item.personalization, sunoID: clip.id)
            let fresh = Track(piece: song, data: clip.data, key: "suno:" + clip.id, traits: traits)
            self.serial += 1
            if !fresh.fits(self.direction) {
                self.held = Array(([fresh] + self.held).prefix(10))
            } else if self.output == nil || self.waiting { self.play(fresh) }
            else { self.queue.append(fresh) }
        }
    }

    private func pumpSuno() {
        guard let session = engine?.suno, let batch = session.batchID, session.canGenerate,
              playing || submittedBatch != batch else { return }
        // Keep both takes from a Suno call. Pausing never starts a second paid request.
        guard queue.isEmpty || (live && playing && queue.count <= liveCapacity - 2) else { return }
        submittedBatch = batch
        let item = candidate
        revision += 1
        let ticket = revision
        generating = true
        pending = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let clips = try await session.render(item)
                guard let self, self.revision == ticket, session.active, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                self.enqueueSuno(clips, for: item)
                self.pump()
            } catch {
                guard let self, self.revision == ticket, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                // The service may already have billed the user. No timed retries.
            }
        }
    }

    private func generationFailed(_ message: String, lowSpace: Bool = false) {
        engine?.generation = ""
        engine?.generationError = message
        preparingAhead = false
        guard live else {
            if output == nil { playbackRequested = false; error = "生成失败，点击播放重试" }
            return
        }
        failures += 1
        let delay = lowSpace ? 60 : [5, 15, 30][min(failures - 1, 2)]
        let ticket = revision
        recovery = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.started, self.revision == ticket else { return }
            self.recovery = nil
            self.pump()
        }
    }

    private func stopTail() {
        outgoing?.stop()
        outgoing = nil
    }

    private func play(_ track: Track, overlap: Bool = false, repeatPlay: Bool = false,
                      manualReplay: Bool = false) {
        #if SUITING_MAGENTA
        if manualReplay, magenta != nil && live && !online {
            stopStream()
            replayBeforeStream = true
        }
        #endif
        do {
            let player = try AVAudioPlayer(data: track.data)
            let old = output
            let remaining = (old?.duration ?? 0) - (old?.currentTime ?? 0)
            let fade = overlap && old?.isPlaying == true && remaining > 0.08
            player.delegate = self
            player.volume = fade ? 0 : volume
            guard player.prepareToPlay(), !playbackRequested || player.play() else { fail(); return }
            old?.delegate = nil
            stopTail()
            if fade {
                outgoing = old
                let duration = min(1.45, remaining)
                old?.setVolume(0, fadeDuration: duration)
                player.setVolume(volume, fadeDuration: duration)
            } else { old?.stop() }
            output = player
            piece = track.piece
            appliedDirection = track.fits(direction) ? direction : piece.direction
            visit = ListeningVisit(eligible: !repeatPlay && engine?.memory.enabled == true, replay: manualReplay)
            repeating = repeatPlay
            waiting = false
            error = nil
            progress = 0
            history = [piece] + history.filter { $0.id != piece.id && historyKeys[$0.id] != track.key }.prefix(29)
            historyKeys[piece.id] = track.key
            recordings[piece.id] = track
            let keep = Set((engine == nil ? history + favorites : history).map(\.id))
            let recent = Set(history.prefix(6).map(\.id))
            let stored = Set(engine?.recent.items.map(\.key) ?? [])
            recordings = recordings.filter { id, value in
                keep.contains(id) && (recent.contains(id) || value.piece.sunoID != nil || !stored.contains(value.key))
            }
            historyKeys = historyKeys.filter { keep.contains($0.key) }
            let heardPreviously = previousSession.remove(track.key) != nil
            shouldLogPlay = (!repeatPlay || heardPreviously) && remembersHistory
            if repeatPlay { fallbackCount += 1 }
            if manualReplay { skipped.removeAll { $0 == track.key } }
            if playing { notePlayback() }
        } catch { fail() }
    }

    private func notePlayback() {
        guard shouldLogPlay, let engine, engine.memory.enabled, let track = recordings[piece.id] else { return }
        shouldLogPlay = false
        playedAt[track.key] = Date()
        let recentKeys = Set(historyKeys.values)
        playedAt = playedAt.filter { recentKeys.contains($0.key) }
        engine.recent.remember(key: track.key, title: piece.title, viaFlash: piece.viaFlash,
            artwork: artwork(for: piece), traits: track.traits, data: track.data)
    }

    private nonisolated static func render(_ item: Piece, client: FlashClient?,
                                           onUpdate: @escaping @Sendable (String) -> Void) async throws -> Data {
        if let client, item.viaFlash {
            let prompt = item.flashPrompt()
            return try await client.generate(caption: prompt.caption, lyrics: prompt.lyrics,
                bpm: prompt.bpm, duration: prompt.duration, seed: prompt.seed, progress: onUpdate)
        }
        return await Task.detached(priority: .userInitiated) { item.audio() }.value
    }

    private func fail() {
        stopTail()
        output?.pause()
        error = "未能播放，按播放键重试"
        playbackRequested = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identifier = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.output, ObjectIdentifier(current) == identifier else { return }
            if flag { self.transition(automatic: true) } else { self.fail() }
        }
    }
}

// MARK: - Real-time local instrumental playback
private extension Deck {
    #if SUITING_MAGENTA
    func startStream(_ session: MagentaSession) {
        revision += 1
        let ticket = revision
        generating = true
        engine?.generationError = nil
        engine?.generation = "Magenta · 正在准备音乐"
        let first = candidate
        let radio = MagentaLive(session: session, first: first, next: { [weak self] in
            guard let self else { return first }
            self.serial += 1
            return self.candidate
        }, onAir: { [weak self] block in
            guard let self, self.revision == ticket else { return }
            self.receive(block)
        }, status: { [weak self] count, gap in
            guard let self, self.revision == ticket else { return }
            self.queuedSeconds = count
            if gap { self.gapCount += 1; self.waiting = true }
        }, failure: { [weak self] error in
            guard let self, self.revision == ticket else { return }
            self.stopStream()
            self.bridgeFromLive()
            self.generationFailed(error.localizedDescription)
        })
        stream = radio
        radio.setVolume(volume)
        if playing { radio.resume() }
    }

    func receive(_ block: MagentaLive.Block) {
        if !streaming {
            output?.delegate = nil
            stopTail()
            outgoing = output
            output = nil
            outgoing?.setVolume(0, fadeDuration: 0.5)
            streaming = true
            failures = 0
            error = nil
            repeating = false
            shouldLogPlay = false
            engine?.generation = "Magenta · 边听边生成"
        }
        if !streamPCM.isEmpty && piece.id != block.piece.id {
            finishStreamTrack()
        }
        if streamPCM.isEmpty {
            piece = block.piece
            streamPCM.reserveCapacity(60 * MagentaSession.bytesPerSecond)
        }
        if appliedDirection != block.piece.direction || streamPCM.isEmpty {
            appliedDirection = block.piece.direction
            streamTraits = block.piece.magentaTraits
        }
        streamPCM.append(block.pcm)
        waiting = false
        progress = Double(streamPCM.count) / Double(60 * MagentaSession.bytesPerSecond)
    }

    private func streamTrack() -> Track {
        let audio = MagentaSession.wav(streamPCM)
        return Track(piece: piece, data: audio, key: ListeningMemory.recordingKey(audio), traits: streamTraits,
                     seconds: Double(streamPCM.count / MagentaSession.bytesPerSecond))
    }

    func finishStreamTrack() {
        guard !streamPCM.isEmpty else { return }
        let length = streamPCM.count / MagentaSession.bytesPerSecond
        defer { streamPCM = Data() }
        // A heart saves a playable snapshot immediately, keeping its key stable.
        let track = (isFavorite(piece) ? recordings[piece.id] : nil) ?? streamTrack()
        history = [piece] + history.filter { $0.id != piece.id && historyKeys[$0.id] != track.key }.prefix(29)
        historyKeys[piece.id] = track.key
        recordings[piece.id] = track
        let recentIDs = Set(history.prefix(6).map(\.id))
        let keep = Set(history.map(\.id))
        let stored = Set(engine?.recent.items.map(\.key) ?? [])
        recordings = recordings.filter { id, track in
            keep.contains(id) && (recentIDs.contains(id) || track.piece.sunoID != nil || !stored.contains(track.key))
        }
        historyKeys = historyKeys.filter { keep.contains($0.key) }
        if length >= 60 { learn(.finished) }
        shouldLogPlay = remembersHistory
        notePlayback()
    }

    func stopStream() {
        guard let stream else { return }
        stream.stop()
        self.stream = nil
        if streaming { finishStreamTrack() }
        serial += 1
        queuedSeconds = 0
        streaming = false
        generating = false
        waiting = false
        stopTail()
        engine?.generation = ""
    }
    #endif

    func bridgeFromLive() {
        guard started, output == nil else { return }
        if !reserves.isEmpty { playReserve(0, overlap: false) }
        else if let previous = history.lazy.compactMap({ self.recordings[$0.id] })
            .first(where: { $0.piece.sunoID == nil && $0.seconds >= 15 }) {
            play(previous, repeatPlay: true)
        }
        else if let song = recordings[piece.id] { play(song, repeatPlay: true) }
    }
}
