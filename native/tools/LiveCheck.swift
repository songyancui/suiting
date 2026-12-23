// swiftc -O native/{Deck,ModelDownload,FlashShelf,FlashPrompt,Direction,MusicPreview,MusicTraits,ListeningMemory,FavoriteLibrary,RecentLibrary,SunoAuth,SunoClient,SunoSession,SunoFiles,tools/LiveCheck}.swift -o /tmp/LiveCheck
// Drive the production queue and AVAudioPlayers with silent PCM and an isolated producer.
import AVFoundation
import Combine

@MainActor final class GeneratorStore: ObservableObject {
    let memory: ListeningMemory
    lazy var recent = RecentLibrary(root: memory.recentRoot)
    var useFlashOnOpen = true
    lazy var suno = SunoSession(downloadFolder: memory.recentRoot.appending(path: "TestSongs"))
    init(root: URL) { memory = ListeningMemory(root: root) }
    @Published var client: FlashClient? = FlashClient()
    @Published var flashSelected = true
    @Published var selected = 0
    @Published var retryID = 0
    var starting = false
    var generation = ""
    var generationError: String?
    var freeBytes: Int64 = 4_000_000_000
    var bootstrapDelay = 0
    var bootComplete = false
    func bootstrap() async {
        try? await Task.sleep(for: .milliseconds(bootstrapDelay))
        bootComplete = true
    }
}

struct FlashClient: Equatable {
    @MainActor static var calls = 0
    @MainActor static var completed = 0
    @MainActor static var delay = 55
    @MainActor static var duration = 1200
    @MainActor static var failOnce = false
    @MainActor static var active = 0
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
                             progress: @escaping @Sendable (String) -> Void) async throws -> Data {
        Self.calls += 1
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
        if let ms = Self.deliveries?.removeFirst() {
            // A negative duration requests a distinct recording of the same length.
            var wav = Self.silent(abs(ms))
            if ms < 0 { wav[44] = 1 }
            return wav
        }
        return Self.silent(Self.duration + Self.completed)
    }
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

    @MainActor static func checkSlowProducer(_ root: URL) async throws {
        let store = GeneratorStore(root: root)
        let deck = Deck(shelf: FlashShelf(root: root, minimumFreeBytes: .max))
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
        deck.toggle()
        FlashClient.deliveries = [5500]
        try await until { deck.bufferedSeconds == 10 }
        verify(!deck.playbackRequested && !deck.hasOutput && !deck.playing)
        deck.toggle()
        verify(deck.hasOutput && deck.playing && !deck.buffering)
        deck.advance()
        deck.advance()
        verify(deck.buffering && !deck.hasOutput)
        FlashClient.deliveries = [2400]
        try await until { deck.bufferedSeconds == 2 }
        deck.setLive(false)
        verify(deck.hasOutput && deck.playing && !deck.waiting && !deck.repeating)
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
        print("PASS real end, one producer, distinct 5 s supply, 4.999 s hold, manual pause, LIVE exit, replay and close")
    }

    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkSlowProducer(root.appending(path: "underflow"))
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
        try await Task.sleep(for: .milliseconds(120))
        verify(FlashClient.calls == total && !deck.playing)
        let next = deck.nextPiece
        deck.toggle()
        try await until { FlashClient.active == 1 && FlashClient.calls >= total + 3 }
        verify(deck.buffered == 5 && deck.nextPiece == next)
        FlashClient.delay = 8000
        try await until { FlashClient.completed > completed + 2 }
        try await until { FlashClient.active == 1 }
        let busy = FlashClient.calls
        let available = deck.buffered + deck.backupCount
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
        deck.advance()
        verify(deck.hasOutput && !deck.ready)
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
        store.freeBytes = 4_000_000_000
        store.retryID += 1
        try await until { deck.buffered == 5 && !deck.generating }
        print("Timed automatic retry, disk protection and recovery passed")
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
        switching.selected = 1
        try await until { !player.ready }
        verify(player.hasOutput && player.piece.id == original && !player.playing)
        switching.starting = false
        switching.client = FlashClient()
        try await until { player.ready && !player.generating }
        verify(FlashClient.completed > previousCount && player.piece.id == original && !player.playing)
        player.close()
        print("Model change kept the current recording and rebuilt the next track.")
    }
}
