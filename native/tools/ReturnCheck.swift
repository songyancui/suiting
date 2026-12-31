// swiftc -O native/{ACEControls,Deck,FlashPlayback,Direction,FavoriteLibrary,FlashPrompt,FlashShelf,ListeningMemory,MusicPreview,MusicTraits,SunoSession,SunoFiles,RecentLibrary,SunoAuth,SunoClient,FlashClient,GeneratorStore,ModelDownload,LocalModels,StepAssets,ACERuntime,tools/ReturnCheck}.swift -o /tmp/ReturnCheck
import Foundation

@main @MainActor struct ReturnCheck {
    private struct Failure: Error { let line: Int }

    private static func check(_ matches: Bool, line: Int = #line) throws {
        if !matches { throw Failure(line: line) }
    }

    // Different lengths give the two silent PCM recordings distinct keys.
    private static func silence(seconds: Int) -> Data {
        let count = 32_000 * seconds
        var data = Data()
        func word(_ n: Int, _ size: Int = 4) {
            for i in 0..<size { data.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        data.append(contentsOf: "RIFF".utf8); word(36 + count)
        data.append(contentsOf: "WAVEfmt ".utf8); word(16); word(1, 2); word(1, 2)
        word(16_000); word(32_000); word(2, 2); word(16, 2)
        data.append(contentsOf: "data".utf8); word(count); data.append(Data(count: count))
        return data
    }

    static func main() {
        do { try run() }
        catch { print("ReturnCheck failed", error); exit(1) }
    }

    private static func run() throws {
        let suite = "local.suiting.returncheck." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        // No bootstrap, login or asynchronous preview playback. Only replay starts audio.
        func visit(_ body: (Deck, GeneratorStore) throws -> Void) throws {
            let store = GeneratorStore(root: root.appending(path: "Models"), preferences: preferences,
                                       memory: ListeningMemory(root: root))
            let deck = Deck(shelf: FlashShelf(root: root.appending(path: "Cache"), minimumFreeBytes: .max))
            deck.toggle()
            deck.start(store)
            defer { deck.close(); store.shutdown() }
            try check(!deck.playing && !store.connected && !store.suno.signedIn)
            try body(deck, store)
            try check(deck.error == nil && deck.favoriteIssue == nil && store.memory.saveError == nil)
        }

        // A live minute, a numbered repeat and its restored favorite should
        // keep the same painting, even though their session IDs differ.
        let covers = Deck.coverTitles.flatMap { $0 }
        try check(Set(covers) == Set(Piece.names + ["初见"]) && Set(covers).count == covers.count)
        let viewer = Deck(shelf: FlashShelf(root: root.appending(path: "Art"), minimumFreeBytes: .max))
        for (id, name) in Piece.names.enumerated() {
            let fresh = Piece(id: id, direction: Direction())
            let repeatTake = Piece(id: id + Piece.names.count, direction: Direction())
            let restored = Piece(id: 90_000 + id, direction: Direction(), savedTitle: repeatTake.title)
            let artwork = viewer.artwork(for: fresh)
            try check(Deck.coverTitles[artwork].contains(name))
            try check(artwork == viewer.artwork(for: repeatTake) && artwork == viewer.artwork(for: restored))
        }
        let clip = Piece(id: 21, direction: Direction(), sunoID: "test-clip")
        let lookup = Piece(id: 99, direction: Direction(), savedTitle: "收藏的歌曲", sunoID: "test-clip")
        try check(viewer.artwork(for: clip) == viewer.artwork(for: lookup))
        print("Artwork mapping, numbered titles, restored favorites and stable clip artwork passed.")

        let quiet = silence(seconds: 5), bright = silence(seconds: 6)
        let first = ListeningMemory.recordingKey(quiet), second = ListeningMemory.recordingKey(bright)
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        let recent = RecentLibrary(root: ListeningMemory(root: root).recentRoot, minimumFreeBytes: 0,
                                   now: { yesterday })
        recent.remember(key: first, title: "雨声", viaFlash: true, artwork: 1,
                        traits: [.piano, .calm], data: quiet)
        recent.remember(key: second, title: "晴天", viaFlash: true, artwork: 2,
                        traits: [.guitar, .brisk], data: bright)

        try visit { deck, store in
            try check(deck.history.map(\.title) == ["晴天", "雨声"] && deck.favorites.isEmpty)
            let sun = deck.history[0], rain = deck.history[1]
            try check(deck.subtitle(for: rain).contains("昨天") && deck.subtitle(for: rain).contains("钢琴"))
            try check(store.recent.audio(for: first) == quiet)
            deck.replay(rain)
            try check(deck.hasOutput && deck.playing && deck.isCurrent(rain) && !deck.isCurrent(sun))
            try check(store.recent.items.map(\.key) == [first, second])
            try check(!deck.subtitle(for: rain).contains("昨天"))
            deck.like(sun)
            try check(deck.isFavorite(sun) && !deck.isFavorite && deck.favorites == [sun])
            try check(store.memory.library.audio(for: second) == bright && store.memory.likedCount == 1)
            try check(deck.canFollow(sun))
            deck.follow(sun)
            try check(deck.playing && deck.piece == rain && deck.isFollowing && deck.pendingChange)
            try check(deck.nextPiece.direction.feel == .brisk && store.memory.notes.isEmpty)
            deck.toggle()
            let note = "多一些钢琴"
            deck.update(deck.direction.applying(note)!, note: note)
            try check(deck.direction.piano == .more && store.memory.notes.count == 1)
            store.memory.forget(store.memory.notes[0].id)
            try check(deck.direction == Direction(feel: .brisk) && deck.isFollowing)
            deck.update(Direction())
            try check(!deck.isFollowing)

            // A temporary turn and its follow-ups survive forgetting a
            // different instruction, including a checkbox-only first turn.
            deck.update(deck.direction.applying(note)!, note: note)
            let oldID = store.memory.notes[0].id
            var short = deck.direction.applying("舒缓一点")!
            short.sessionOnly = true
            deck.update(short, note: "舒缓一点")
            deck.update(deck.direction.applying("轻快一点")!, note: "轻快一点")
            try check(store.memory.notes.count == 1 && deck.direction.sessionOnly)
            store.memory.forget(oldID)
            try check(deck.direction == Direction(feel: .brisk, sessionOnly: true) && store.memory.notes.isEmpty)
            let stated = "记住我喜欢钢琴"
            deck.update(deck.direction.applying(stated)!, note: stated)
            try check(deck.direction == Direction(piano: .more) && store.memory.notes.count == 1)
            store.memory.forget(store.memory.notes[0].id)
            try check(deck.direction == Direction())

            store.memory.setEnabled(false)
            try check(deck.history.isEmpty && deck.favorites.count == 1)
            deck.update(deck.direction.applying(note)!, note: note)
            store.memory.setEnabled(true)
            try check(deck.direction.sessionOnly && store.memory.notes.isEmpty)
            deck.update(Direction())
            // The order changed on replay. A restored row must still refer to its own recording.
            try check(deck.history.map(\.title) == ["雨声", "晴天"])
            try check(deck.history.filter(deck.isCurrent).map(\.title) == ["雨声"])
            try check(deck.history.filter(deck.isFavorite).map(\.title) == ["晴天"])
            try check(deck.isFavorite(deck.favorites[0]) && !deck.isCurrent(deck.favorites[0]))
            deck.follow(deck.history[0])
            try check(deck.direction == Direction(piano: .more, feel: .calm))
            deck.follow(deck.history[1])
            try check(deck.direction == Direction(feel: .brisk) && deck.piece == rain)
            deck.update(Direction())
            store.memory.setEnabled(false)
            let before = store.recent.items
            deck.replay(deck.favorites[0])
            try check(deck.playing && deck.piece.title == "晴天")
            deck.toggle()
            try check(store.recent.items == before && store.memory.addNote(note) == nil)
        }

        try visit { deck, store in
            try check(!store.memory.enabled && deck.history.isEmpty && deck.favorites.count == 1)
            store.memory.setEnabled(true)
            try check(deck.history.map(\.title) == ["雨声", "晴天"])
            let saved = deck.favorites[0], row = deck.history[1]
            try check(deck.isFavorite(row) && deck.artwork(for: row) == deck.artwork(for: saved))
            deck.replay(row)
            try check(deck.playing && deck.isCurrent(saved) && deck.history.count == 2)
            deck.toggle()
            deck.like(saved)
            try check(!deck.isFavorite(row) && deck.favorites.isEmpty && store.memory.likedCount == 0)
            deck.like(row)
            deck.follow(row)
            try check(deck.isFollowing && store.memory.likedCount == 1)
            store.memory.clear()
            try check(deck.history.isEmpty && !deck.isFollowing && deck.direction == Direction())
            try check(!store.memory.hasMemory && store.recent.items.isEmpty)
            try check(store.recent.audio(for: first) == nil && store.recent.audio(for: second) == nil)
            try check(deck.isFavorite && store.memory.library.audio(for: second) == bright)
        }

        try visit { deck, store in
            try check(deck.history.isEmpty && store.recent.items.isEmpty && !store.memory.hasMemory)
            try check(deck.favorites.map(\.title) == ["晴天"] && !deck.canFollow(deck.favorites[0]))
            deck.replay(deck.favorites[0])
            try check(deck.hasOutput && deck.playing && deck.isFavorite)
            deck.toggle()
            try check(store.recent.items.map(\.key) == [second] && store.recent.audio(for: second) == bright)

            // The settings window can outlive the player.
            deck.close()
            store.memory.clear()
            let reopened = RecentLibrary(root: store.memory.recentRoot)
            try check(reopened.items.isEmpty && reopened.audio(for: second) == nil)
            try check(store.memory.library.audio(for: second) == bright)
        }
        print("Cross-day replay, independent likes, following, pause, resume and clear passed.")
    }
}
