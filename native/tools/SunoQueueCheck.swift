// swiftc -O native/{ACEControls,Deck,FlashPlayback,Direction,FavoriteLibrary,RecentLibrary,FlashClient,FlashPrompt,FlashShelf,GeneratorStore,ListeningMemory,ModelDownload,LocalModels,StepAssets,ACERuntime,MusicPreview,MusicTraits,SunoSession,SunoFiles,tools/SunoQueueCheck}.swift -o /tmp/SunoQueueCheck
// No network, browser grant or local service. Keep the real preview paused.
// Where advancing a running deck is necessary, only silent generated PCM is used.
import Foundation
import Combine

@MainActor final class SunoAuth: ObservableObject {
    enum Stage { case connecting, waiting }
    @Published var stage = Stage.connecting
    func reopenBrowser() {}
    func copyLoginLink() -> Bool { false }
    static weak var latest: SunoAuth?
    init() { Self.latest = self }
    @Published private(set) var signedIn = false
    var canDownload = false
    var playbackScopeGranted = false
    var holdUpgrade = false
    var upgradeRequests = 0
    func signIn(requestDownload: Bool = false) async throws {
        if requestDownload {
            upgradeRequests += 1
            while holdUpgrade { try await Task.sleep(for: .milliseconds(10)) }
        }
        try Task.checkCancellation()
        canDownload = requestDownload
        signedIn = true
    }
    func signOut() { signedIn = false; canDownload = false }
    func cancel() {}
    func accessToken() async throws -> String {
        guard signedIn else { throw URLError(.userAuthenticationRequired) }
        return "simulation"
    }
}

struct SunoClip: Sendable {
    let id: String
    let data: Data
}

struct SunoPlaybackIssue: LocalizedError, Sendable {
    let ids: [String]
    let statusCode: Int?
    var errorDescription: String? { "播放受阻（HTTP 403）" }
}

@MainActor struct SunoClient {
    enum Mode { case normal, failure, late, playbackDenied }
    static var balance = 50
    static var mode = Mode.normal
    static var jobs: [String] = []
    static var replays: [String] = []
    static var styles: [String] = []
    static var active = 0
    static var count: Int { jobs.count }

    fileprivate static let silence: Data = {
        var data = Data()
        func word(_ value: Int, _ count: Int = 4) {
            for i in 0..<count { data.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
        }
        let size = 16_000 * 2 * 30
        data.append(contentsOf: "RIFF".utf8); word(36 + size)
        data.append(contentsOf: "WAVEfmt ".utf8); word(16); word(1, 2); word(1, 2)
        word(16000); word(32000); word(2, 2); word(16, 2)
        data.append(contentsOf: "data".utf8); word(size); data.append(Data(count: size))
        return data
    }()

    init(token: String) { precondition(token == "simulation") }
    func usage() async throws -> String { "剩余 " + String(Self.balance) + " 积分" }
    func stream(id: String) async throws -> Data {
        Self.replays.append(id)
        if Self.mode == .playbackDenied { throw URLError(.noPermissionsToReadFile) }
        if Self.mode == .late {
            await Task.detached { try? await Task.sleep(for: .milliseconds(200)) }.value
        }
        return Self.silence
    }
    func generate(style: String, lyrics: String, title: String, duration: Int, idempotencyKey: String,
                  progress: @escaping @Sendable (String) -> Void) async throws -> [SunoClip] {
        precondition(!style.isEmpty && !title.isEmpty && (15...360).contains(duration))
        precondition(UUID(uuidString: idempotencyKey) != nil && !Self.jobs.contains(idempotencyKey))
        Self.jobs.append(idempotencyKey)
        Self.styles.append(style)
        let number = Self.count
        Self.active += 1
        defer { Self.active -= 1 }
        progress("生成中")
        switch Self.mode {
        case .normal: try await Task.sleep(for: .milliseconds(35))
        case .failure: throw URLError(.timedOut)
        case .playbackDenied:
            Self.balance -= 10
            throw SunoPlaybackIssue(ids: ["take-a", "take-b"], statusCode: 403)
        case .late:
            // Service has accepted a charge and nevertheless replies after cancellation.
            await Task.detached { try? await Task.sleep(for: .milliseconds(300)) }.value
            progress("过期响应")
        }
        return ["a", "b"].map { SunoClip(id: "take-\(number)-\($0)", data: Self.silence) }
    }
}

@main struct SunoQueueCheck {
    static func check(_ value: Bool, line: Int = #line) {
        if !value { print("Suno queue check failed at", line); exit(1) }
    }

    @MainActor static func until(_ predicate: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<1000 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        check(false, line: line)
    }

    @MainActor static func main() async throws {
        let suite = "local.suiting.queuecheck." + UUID().uuidString
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: suite)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: root)
        }
        // A local-only vocal experiment must be rejected before the
        // provider sees a request, even if a batch was just authorized.
        do {
            let batch = SunoSession(downloadFolder: root.appending(path: "NoCharge"))
            batch.login()
            try await until { batch.signedIn && !batch.usage.isEmpty }
            batch.begin(limit: 1)
            check(batch.canGenerate)
            let hum = Direction().adjustFlash("女声哼唱，不要歌词")
            check(hum.isHumming)
            do {
                _ = try await batch.render(Piece(id: 3, direction: hum, viaFlash: true))
                check(false)
            } catch is CancellationError {}
            check(!batch.active && batch.remaining == 0 && batch.issue != nil && !batch.canGenerate)
            check(SunoClient.count == 0 && batch.canBegin)
            batch.begin(limit: 1)
            check(batch.canGenerate && batch.issue == nil && SunoClient.count == 0)
            batch.logout()
            print("PASS local humming never submits or reserves an online attempt.")
        }
        let shelf = FlashShelf(root: root.appending(path: "Cache"), minimumFreeBytes: 0)
        let models = root.appending(path: "Models")
        let memory = ListeningMemory(root: root)
        let store = GeneratorStore(root: models, preferences: preferences, memory: memory)
        let session = store.suno
        let deck = Deck(shelf: shelf)
        deck.toggle()
        deck.start(store)
        defer { deck.close(); store.shutdown() }
        try await until { deck.ready && deck.hasOutput }
        check(!deck.playing && !store.flashSelected && !session.signedIn)
        let initial = deck.piece
        session.begin(limit: 1)
        check(!session.active)
        session.login()
        try await until { session.signedIn && !session.usage.isEmpty }
        session.begin(limit: 2)
        try await Task.sleep(for: .milliseconds(100))
        check(SunoClient.count == 0 && !session.active && !session.canGenerate)

        session.begin(limit: 1)
        try await until { deck.buffered == 2 && !deck.generating }
        check(session.remaining == 0 && SunoClient.count == 1 && deck.piece == initial)
        check(deck.nextPiece.sunoID == "take-1-a")
        let cursorBeforeOnlineTake = deck.automaticPicksForCheck
        deck.advance()
        check(deck.piece.sunoID == "take-1-a" && deck.nextPiece.sunoID == "take-1-b")
        check(deck.automaticPicksForCheck == cursorBeforeOnlineTake + 1)
        check(deck.candidateIndexForCheck >= deck.automaticPicksForCheck + deck.buffered)
        deck.like()
        check(deck.isFavorite && deck.favoriteIssue == nil && memory.likedCount == 1)
        let favorite = memory.library.items.first!
        check(favorite.key == "suno:take-1-a" && memory.library.audio(for: favorite.key) == nil)
        let files = try fm.contentsOfDirectory(atPath: root.appending(path: "Favorites").path)
        check(files == ["suno-bookmarks.json"])
        deck.advance()
        check(deck.piece.sunoID == "take-1-b" && !deck.ready && !deck.playing)
        deck.advance()
        check(deck.piece.sunoID == "take-1-a" && deck.repeating && !deck.waiting && SunoClient.count == 1)
        deck.setLive(true)
        for _ in 0..<3 { deck.advance() }
        check(deck.repeating && !deck.waiting && SunoClient.count == 1)
        print("Sign-in spent nothing, one request yielded two ordered takes, bookmark stores no audio")

        session.begin(limit: 3)
        try await until { deck.buffered == 2 && !deck.generating }
        try await Task.sleep(for: .milliseconds(150))
        check(SunoClient.count == 2 && session.remaining == 2 && !deck.playing && deck.piece.sunoID != nil)
        deck.toggle() // Current and queued songs are all synthetic silence.
        try await until { deck.buffered == 4 && !deck.generating }
        check(SunoClient.count == 3 && session.remaining == 1)
        deck.advance()
        try await until { deck.buffered == 5 && !deck.generating }
        check(session.remaining == 0 && SunoClient.count == 4)
        for _ in 0..<8 { deck.advance() }
        deck.toggle()
        check(!deck.playing && deck.repeating && !deck.ready && SunoClient.count == 4)
        deck.setLive(false)
        session.stop()
        try await until { !deck.generating && deck.ready && deck.nextPiece.sunoID == nil }
        deck.advance()
        check(!session.active && deck.piece.sunoID == nil && !deck.playing)
        print("Three-request cap, Live pause, replenishment, fallback and return to local preview passed")

        SunoClient.mode = .late
        session.begin(limit: 3)
        try await until { SunoClient.active == 1 }
        session.stop()
        try await until { SunoClient.active == 0 && deck.ready && !deck.generating }
        check(SunoClient.count == 5 && !session.active && session.progress.isEmpty && deck.nextPiece.sunoID == nil)
        SunoClient.mode = .failure
        session.begin(limit: 3)
        try await until { session.issue != nil && !deck.generating }
        deck.setLive(true)
        try await Task.sleep(for: .milliseconds(5200)) // Exceed the first local Live auto-retry window.
        check(!session.canGenerate && session.remaining == 0 && SunoClient.count == 6 && !deck.ready)
        session.logout()
        deck.close()
        check(!session.active && !session.signedIn)
        print("Stop ignored late progress, uncertain charge was not retried")

        let restored = GeneratorStore(root: models, preferences: preferences, memory: ListeningMemory(root: root))
        let other = Deck(shelf: shelf)
        other.toggle()
        other.start(restored)
        defer { other.close(); restored.shutdown() }
        let item = other.favorites.first!
        check(item.sunoID == "take-1-a")
        other.replay(item)
        check(other.favoriteIssue != nil && SunoClient.replays.isEmpty)
        try await until { other.hasOutput && other.ready }
        restored.suno.login()
        try await until { restored.suno.signedIn }
        other.replay(item)
        try await until { other.piece.sunoID == "take-1-a" }
        other.toggle() // Silence only.
        check(SunoClient.replays == ["take-1-a"] && SunoClient.count == 6 && other.isFavorite)
        other.like()
        check(other.favorites.isEmpty && restored.memory.library.items.isEmpty)
        SunoAuth.latest?.signOut()
        try await until { !restored.suno.signedIn }
        check(restored.suno.issue != nil && !restored.suno.active && restored.suno.usage.isEmpty)
        other.favoriteIssue = nil
        other.replay(item)
        check(!other.playing && other.favoriteIssue != nil && SunoClient.replays.count == 1)
        try await until { other.piece.sunoID == nil && other.hasOutput }
        restored.suno.login()
        try await until { restored.suno.signedIn }
        SunoClient.mode = .late
        restored.suno.begin(limit: 3)
        try await until { SunoClient.active == 1 }
        other.update(Direction().adjustFlash("竖琴与遥远的鲸歌"))
        try await until { SunoClient.active == 0 && !other.generating }
        try await Task.sleep(for: .milliseconds(150))
        check(!other.ready && !other.playing && restored.suno.remaining == 2 && SunoClient.count == 7)
        // No local audio is started. The preview remains paused while we load a silent take.
        restored.suno.stop()
        other.update(Direction())
        try await until { other.ready && !other.generating }
        other.replay(item)
        try await until { other.piece.sunoID == item.sunoID && other.playing }
        let second = Piece(id: 900, direction: Direction(), sunoID: "take-1-b")
        other.replay(second)
        try await until { SunoClient.replays.last == "take-1-b" }
        other.toggle()
        try await Task.sleep(for: .milliseconds(320))
        check(!other.playing && other.piece.sunoID == item.sunoID && SunoClient.count == 7)
        print("No paid resubmission while paused. Delayed streams respect pause and sign-out.")
        check(await shelf.load().isEmpty)
        check(!fm.fileExists(atPath: root.appending(path: "Cache/Live").path))
        print("Restored bookmark requires sign-in and streams without creation. Flash cache untouched.")

        SunoClient.mode = .playbackDenied
        let online = restored.suno
        let jobs = SunoClient.count
        let reads = SunoClient.replays.count
        online.begin(limit: 3)
        try await until { online.unplayed != nil && !other.generating && online.usage == "剩余 40 积分" }
        check(online.remaining == 0 && !online.canBegin && !online.canGenerate)
        check(online.unplayed?.ids == ["take-a", "take-b"] && online.issue?.contains("403") == true)
        online.begin(limit: 3)
        check(!online.canBegin && SunoClient.count == jobs + 1)
        online.retryPlayback()
        online.retryPlayback()
        try await until { !online.retrying }
        check(SunoClient.replays.count == reads + 2 && SunoClient.count == jobs + 1)
        check(online.unplayed != nil && !online.canBegin && !other.ready)
        SunoClient.mode = .normal
        online.retryPlayback()
        try await until { !online.retrying && other.buffered == 2 }
        check(!other.playing && other.nextPiece.sunoID == "take-a")
        check(online.canBegin && !online.canGenerate && online.remaining == 0)
        check(online.issue == nil && online.unplayed == nil && SunoClient.count == jobs + 1)
        online.stop()
        try await until { other.ready && other.nextPiece.sunoID == nil }
        SunoClient.mode = .playbackDenied
        online.begin(limit: 1)
        try await until { online.unplayed != nil && !other.generating }
        SunoClient.mode = .late
        online.retryPlayback()
        try await until { SunoClient.replays.count == reads + 5 }
        online.logout()
        try await Task.sleep(for: .milliseconds(320))
        check(!online.signedIn && online.unplayed == nil && !online.retrying && !other.playing)
        check(SunoClient.replays.count == reads + 5 && SunoClient.count == jobs + 2)
        print("Completed clips: balance refresh, no paid retry, explicit playback-only recovery and logout passed.")
        try await checkDownloads()
        try await checkLateBatchCannotBridgeNewDirection()
        try await checkOnlineExplorationCursor()
    }

    @MainActor private static func checkDownloads() async throws {
        let suite = "local.suiting.download-playback." + UUID().uuidString
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: suite)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: root)
        }
        let cache = FlashShelf(root: root.appending(path: "Cache"), minimumFreeBytes: 0)
        func makeStore() -> GeneratorStore {
            GeneratorStore(root: root.appending(path: "Models"), preferences: preferences,
                           memory: ListeningMemory(root: root))
        }
        let first = makeStore()
        let session = first.suno
        let auth = SunoAuth.latest!
        let deck = Deck(shelf: cache)
        deck.toggle()
        deck.start(first)
        try await until { deck.hasOutput && deck.ready }
        session.login()
        try await until { session.signedIn && !session.authorizing && !session.usage.isEmpty }
        check(!session.canDownload && !session.playbackScopeGranted)
        // Prepare a completed, non-playing batch. Additional consent may
        // switch accounts and must not re-use any paid submission authority.
        SunoClient.mode = .normal
        session.begin(limit: 1)
        try await until { deck.buffered == 2 && !deck.generating && session.canUpgrade }
        let jobs = SunoClient.count, streams = SunoClient.replays.count
        let balance = SunoClient.balance, epoch = session.accountEpoch, batch = session.batchID
        check(batch != nil && session.remaining == 0 && !deck.playing)
        auth.holdUpgrade = true
        session.login(requestDownload: true)
        try await until { session.authorizing && auth.upgradeRequests == 1 }
        session.begin(limit: 3)
        check(!session.canBegin && session.batchID == batch && !session.canGenerate)
        session.cancelLogin()
        auth.holdUpgrade = false
        try await Task.sleep(for: .milliseconds(60))
        check(!session.authorizing && session.signedIn && !session.canDownload && session.accountEpoch == epoch)
        check(session.batchID == batch && deck.buffered == 2 && SunoClient.count == jobs && SunoClient.balance == balance)
        session.login(requestDownload: true)
        try await until { !session.authorizing && session.canDownload && !session.active }
        try await until { deck.ready && deck.nextPiece.sunoID == nil }
        check(session.accountEpoch != epoch && session.remaining == 0 && !session.canGenerate)
        check(auth.upgradeRequests == 2 && SunoClient.count == jobs && SunoClient.balance == balance)
        print("Optional download consent can be cancelled. A new grant invalidates the old batch without spending.")

        let favoriteID = "downloaded-1", historyID = "downloaded-2"
        try first.memory.library.bookmark(id: favoriteID, title: "收藏的原曲")
        first.recent.remember(key: "suno:" + historyID, title: "昨天的原曲", viaFlash: false,
                              artwork: 0, traits: [.piano], data: SunoClient.silence)
        for id in [favoriteID, historyID] {
            try first.suno.files.save(id: id, title: "离线版本", data: SunoClient.silence)
        }
        session.logout()
        check(!session.canDownload && !session.signedIn)
        deck.close()
        first.shutdown()

        let restored = makeStore()
        let offline = Deck(shelf: cache)
        offline.toggle()
        offline.start(restored)
        defer { offline.close(); restored.shutdown() }
        try await until { offline.hasOutput && offline.ready }
        check(!restored.suno.signedIn && restored.suno.files.items.count == 2)
        guard let saved = offline.favorites.first(where: { $0.sunoID == favoriteID }),
              let recent = offline.history.first(where: { $0.sunoID == historyID }) else {
            fatalError("Missing offline references")
        }
        SunoClient.mode = .playbackDenied
        for row in [saved, recent] {
            offline.replay(row)
            try await until { offline.playing || offline.favoriteIssue != nil }
            check(offline.hasOutput && offline.playing && offline.piece.sunoID == row.sunoID)
            offline.toggle() // Only the synthetic silence above was started.
            check(offline.error == nil && offline.favoriteIssue == nil && !offline.playing)
            check(!restored.suno.signedIn && !restored.suno.active)
        }
        check(SunoClient.replays.count == streams && SunoClient.count == jobs && SunoClient.balance == balance)
        print("Downloaded originals replay from favorites and history after logout and restart without stream or generation.")
    }

    /// A paid response can arrive after the listener has edited the request.
    /// The old response may remain available for an explicit replay, but it
    /// must never be selected by automatic fallback for the newer direction.
    @MainActor private static func checkLateBatchCannotBridgeNewDirection() async throws {
        let suite = "local.suiting.late-direction." + UUID().uuidString
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: suite)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: root)
        }
        SunoClient.mode = .late
        let shelf = FlashShelf(root: root.appending(path: "Cache"), minimumFreeBytes: 0)
        let store = GeneratorStore(root: root.appending(path: "Models"), preferences: preferences,
                                   memory: ListeningMemory(root: root))
        let deck = Deck(shelf: shelf)
        deck.toggle()
        deck.start(store)
        defer { deck.close(); store.shutdown() }
        try await until { deck.hasOutput && deck.ready }
        store.suno.login()
        try await until { store.suno.signedIn }
        store.suno.begin(limit: 1)
        try await until { SunoClient.active == 1 }
        let oldPiece = deck.piece
        deck.update(Direction().adjustFlash("小提琴主奏"))
        try await until { SunoClient.active == 0 && !deck.generating }
        // The late clip is held because its original direction no longer fits.
        // It must not become the next automatic song after the queue empties.
        check(deck.nextPiece.sunoID == nil)
        deck.advance()
        check(deck.piece.sunoID == nil && deck.waiting)
        check(deck.piece == oldPiece)
        print("Late online batch cannot bridge a newer explicit direction")
    }

    /// Default Suno positions use the same five-slot exploration rhythm as
    /// local Flash. The first two requests inherit an inferred melody taste,
    /// while the third request lands on the fifth slot and deliberately opens
    /// discovery. This observes the serialized style sent to the fake client,
    /// without spending an online generation.
    @MainActor private static func checkOnlineExplorationCursor() async throws {
        let suite = "local.suiting.online-exploration." + UUID().uuidString
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: suite)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: root)
        }
        SunoClient.mode = .normal
        SunoClient.styles.removeAll()
        let store = GeneratorStore(root: root.appending(path: "Models"), preferences: preferences,
                                   memory: ListeningMemory(root: root))
        store.memory.setLiked(true, key: "melody-signal", traits: [.melodic])
        let deck = Deck(shelf: FlashShelf(root: root.appending(path: "Cache"), minimumFreeBytes: 0))
        deck.start(store)
        defer { deck.close(); store.shutdown() }
        try await until { deck.hasOutput && deck.ready }
        store.suno.login()
        try await until { store.suno.signedIn }
        store.suno.begin(limit: 3)
        try await until { SunoClient.styles.count == 1 && deck.buffered == 2 && !deck.generating }
        deck.setLive(true)
        try await until { SunoClient.styles.count == 2 }
        check(SunoClient.styles[0].contains("One clear, hummable main melody."))
        check(SunoClient.styles[1].contains("One clear, hummable main melody."))
        deck.advance()
        try await until { SunoClient.styles.count == 3 }
        check(!SunoClient.styles[2].contains("One clear, hummable main melody."))
        print("Online default exploration keeps the fifth slot open")
    }
}
