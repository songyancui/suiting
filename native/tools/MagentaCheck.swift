// Compile with -DSILENT_UI_TEST, all sources except Player.swift and a sibling Magenta/ resources folder.
// Run only against disposable test folders. No system preference, download or real library is needed
// if the supplied environment and six model files are already installed.
import Foundation
import AVFoundation

@main @MainActor struct MagentaCheck {
    enum Check: Error { case failed(String) }
    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw Check.failed(message) }
    }
    static func main() async {
        do { try await run() } catch { print("FAIL", error); exit(1) }
    }
    static func run() async throws {
        #if !SILENT_UI_TEST
        throw Check.failed("Use -DSILENT_UI_TEST to mute the audio output")
        #endif
        guard CommandLine.arguments.count == 4 else { throw Check.failed("expected weights, runtime base and test directory") }
        let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0, isDirectory: true) }
        let root = paths[2]
        let prefsID = "local.suiting.magenta-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: prefsID)!
        defer { defaults.removePersistentDomain(forName: prefsID) }
        let pack = LocalModel.magenta.package(at: paths[0])
        try await pack.install { _, _ in }
        try require(pack.isInstalled(), "package")
        let stock = ModelInventory(packages: [.magenta: pack])
        func store() -> GeneratorStore {
            GeneratorStore(root: root, preferences: defaults, memory: ListeningMemory(root: root),
                           externalPort: 0, inventory: stock, runtimeBase: paths[1])
        }
        let engine = store()
        defer { engine.shutdown() }
        let deck = Deck(shelf: FlashShelf(root: root.appending(path: "Shelf"), minimumFreeBytes: 0))
        defer { deck.close() }
        func wait(_ label: String, timeout: Double = 15, until: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(timeout))
            var lastGaps = deck.gapCount
            var maximumQueue = deck.queuedSeconds
            while ContinuousClock.now < end {
                maximumQueue = max(maximumQueue, deck.queuedSeconds)
                try require(maximumQueue <= 3, "buffer over 3s")
                if deck.gapCount != lastGaps {
                    lastGaps = deck.gapCount
                    print("LIVE gap", lastGaps, "progress", deck.progress, "stage", label)
                    fflush(stdout)
                }
                if until() { print("PASS",label); fflush(stdout); return }
                if let issue = engine.serviceIssue ?? engine.generationError ?? deck.error ?? deck.favoriteIssue {
                    throw Check.failed(label + " " + issue)
                }
                try await Task.sleep(for: .milliseconds(60))
                deck.tick()
            }
            throw Check.failed("timeout " + label + " buffer \(deck.queuedSeconds) progress \(deck.progress) " + engine.preparingRuntime)
        }
        await engine.bootstrap()
        try require(engine.choosing && engine.selected == .flash && !engine.connected, "Flash preselected before choosing Magenta")
        engine.choose(ModelChoice(.magenta))
        try await wait("Magenta ready", timeout: 90) { engine.magenta != nil && !engine.starting }
        try require(engine.ownsService && engine.client == nil && defaults.bool(forKey: "livePlayback"), "session isolation")
        let began = Date()
        if Bundle.main.url(forResource: "Opening", withExtension: "wav") != nil {
            await deck.open(engine, live: true)
            try require(deck.hasOutput && !deck.streaming, "opening music")
            print("opening music", Date().timeIntervalSince(began), "s")
        } else {
            deck.start(engine, live: true)
        }
        try await wait("LIVE started", timeout: 35) { deck.streaming && deck.hasOutput && deck.queuedSeconds >= 2 }
        print("first playback", Date().timeIntervalSince(began), "s")
        // A bundled opening track is already in Recent when LIVE takes over.
        // Compare against that exact history and verify the newly recorded WAV.
        var previousKeys = engine.recent.items.map(\.key)
        if let url = Bundle.main.url(forResource: "Opening", withExtension: "wav") {
            let data = try Data(contentsOf: url)
            try require(previousKeys == [ListeningMemory.recordingKey(data)], "opening history")
        } else {
            try require(previousKeys.isEmpty, "unexpected startup history")
        }
        func completedMinute(_ title: String) throws -> Data {
            let items = engine.recent.items
            try require(items.count == previousKeys.count + 1 &&
                        items.dropFirst().map(\.key) == previousKeys, "one new LIVE recording")
            guard let latest = items.first, latest.title == title,
                  let data = engine.recent.audio(for: latest.key) else {
                throw Check.failed("missing LIVE minute")
            }
            let audio = try AVAudioPlayer(data: data)
            try require(audio.duration == 60 && audio.numberOfChannels == 2 &&
                        ListeningMemory.recordingKey(data) == latest.key, "invalid LIVE minute")
            previousKeys = items.map(\.key)
            print("PASS 60s stereo recording, previous history retained, total", items.count)
            return data
        }
        let first = deck.piece.id
        let firstTitle = deck.piece.title
        let note = "钢琴多一些，放慢一点"
        let direction = Direction().adjustFlash(note)
        let prompt = Piece(id: first, direction: direction).magentaPrompt
        try require(prompt.contains("piano") && prompt.contains("60 bpm"),prompt)
        deck.update(direction, note: note)
        try require(deck.pendingChange, "queued change")
        try await wait("steer without interrupting") { !deck.pendingChange && deck.progress > 0.08 }
        try require(deck.piece.id == first && deck.gapCount == 0, "continuity")
        deck.toggle()
        try await Task.sleep(for: .milliseconds(300))
        let stopped = deck.progress
        let extended = ProcessInfo.processInfo.environment["SUITING_TEST_LONG"] == "1"
        try await Task.sleep(for: .milliseconds(extended ? 30000 : 1500))
        try require(!deck.playing && deck.progress == stopped && deck.queuedSeconds <= 3, "pause")
        deck.toggle()
        try await wait("resume") { deck.progress > stopped }
        if extended {
            try await wait("60s boundary", timeout: 70) { deck.piece.id != first && deck.progress > 0.1 }
            let data = try completedMinute(firstTitle)
            try require(deck.gapCount == 0, "first boundary gaps \(deck.gapCount)")
            try data.write(to: root.appending(path: "live-minute.wav"), options: .atomic)
            let second = deck.piece.id
            let secondTitle = deck.piece.title
            try await wait("130s across two boundaries", timeout: 80) {
                deck.piece.id != second && deck.progress >= 11.0 / 60
            }
            try require(deck.gapCount == 0 && deck.streaming && deck.queuedSeconds <= 3, "second boundary")
            _ = try completedMinute(secondTitle)
            let position = deck.progress
            deck.seek(0.8)
            try require(deck.progress == position, "live must ignore seek")
        }
        deck.like()
        try require(deck.isFavorite && deck.favoriteIssue == nil, "favorite")
        let key = engine.memory.library.items[0].key
        let saved = engine.memory.library.audio(for: key)!
        let file = try AVAudioPlayer(data: saved)
        try require(file.duration >= 4 && file.numberOfChannels == 2, "favorite audio")
        try saved.write(to: root.appending(path: "liked.wav"), options: .atomic)
        let current = deck.piece.id
        deck.advance()
        try await wait("skip") { deck.piece.id != current && deck.streaming }
        try require(deck.gapCount == 0 && !deck.history.isEmpty, "live progression")
        deck.replay(deck.favorites[0])
        try require(deck.hasOutput && !deck.streaming, "replay original")
        try await wait("return from replay") { deck.streaming }
        deck.playFromLibrary(id: "test-local", title: "离线回听", data: saved)
        try require(deck.piece.sunoID != nil && !deck.streaming, "library playback")
        engine.suno.logout()
        try await wait("resume after library disconnect") { deck.streaming && deck.piece.sunoID == nil }
        deck.setLive(false)
        try require(deck.hasOutput, "bridge while rendering")
        try await wait("ordinary track generated", timeout: 110) { deck.ready && !deck.generating }
        deck.advance()
        try require(!deck.streaming && deck.piece.viaFlash && !deck.live && deck.hasOutput, "track playback")
        deck.like()
        let track = engine.memory.library.audio(for: engine.memory.library.items[0].key)!
        let player = try AVAudioPlayer(data: track)
        try require(player.duration == 60, "standalone duration")
        try track.write(to: root.appending(path: "standalone.wav"), options: .atomic)
        deck.setLive(true)
        try await wait("return to live") { deck.streaming }
        let worker = engine.magenta!
        engine.disable()
        try await wait("stop, keep model") { !worker.isRunning && !deck.streaming && !engine.connected }
        try require(deck.hasOutput, "bridge after disabling")
        try require(pack.isInstalled(), "disabled kept files")
        deck.close()
        defaults.set(true, forKey: "useLocalFlash")
        defaults.set(false, forKey: "livePlayback")
        let reopened = store()
        defer { reopened.shutdown() }
        await reopened.bootstrap()
        try await wait("offline restart", timeout: 30) { reopened.magenta != nil || reopened.serviceIssue != nil }
        try require(reopened.connected && !defaults.bool(forKey: "livePlayback") && !reopened.choosing, "restart")
        print("PASS saved preference, local history, zero LIVE underruns")
    }
}
