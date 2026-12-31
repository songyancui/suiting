import AVFoundation

// Run without opening input devices or playing audio from the computer.
@main struct Check {
    static func checkDraft() {
        var draft = MusicDraft()
        draft.edit("  ")
        precondition(draft.submission == nil)
        draft.edit("轻柔钢琴")
        let denied = draft.begin()
        precondition(draft.text == "轻柔钢琴" && draft.submission == nil)
        draft.end(failed: true)
        precondition(draft.submission == "轻柔钢琴")
        let retry = draft.begin()
        precondition(!draft.receive("迟到的旧结果", id: denied))
        precondition(draft.receive("加鼓", id: retry) && draft.submission == nil)
        draft.end(failed: true)
        precondition(draft.submission == "轻柔钢琴")
        let active = draft.begin()
        precondition(draft.receive("加鼓", id: active))
        draft.edit("不要鼓")
        precondition(!draft.receive("加鼓点", id: active) && draft.submission == "不要鼓")

        let limit = String(repeating: "琴", count: 99) + "👩‍🎤"
        draft.edit(limit)
        precondition(!draft.tooLong && draft.submission == limit)
        draft.edit(limit + "。")
        precondition(draft.tooLong && draft.submission == nil && draft.text == limit + "。")
        let long = limit + "，不要记住这次"
        let newTake = draft.begin()
        precondition(draft.receive(long, id: newTake))
        draft.end()
        precondition(draft.tooLong && draft.submission == nil && draft.text == long)
        draft.edit("钢琴，别记住这次")
        precondition(MusicInstruction(draft.submission!).scope == .session)
        let last = draft.begin()
        precondition(draft.receive("轻快", id: last) && draft.submission == nil)
        precondition(draft.receive("轻快，不要鼓", id: last) && draft.submission == nil)
        draft.end()
        precondition(draft.submission == "轻快，不要鼓")
        print("PASS typed and voice draft, interrupted recognition, late callback, partial submit and 100-character boundary")

        let stopped = draft.begin()
        precondition(draft.receive("加鼓", id: stopped))
        precondition(draft.stopInput(id: stopped) && draft.awaitingFinal && draft.submission == nil)
        precondition(!draft.stopInput(id: stopped))
        precondition(draft.receive("不要加鼓", id: stopped) && draft.submission == nil)
        draft.end()
        precondition(draft.submission == "不要加鼓" && !draft.awaitingFinal)
        precondition(!draft.receive("加鼓", id: stopped))

        let corrected = draft.begin()
        precondition(draft.stopInput(id: corrected))
        draft.edit("多加钢琴")
        precondition(!draft.receive("女声", id: corrected))
        precondition(draft.submission == "多加钢琴" && !draft.awaitingFinal)
        draft.edit("")
        let interrupted = draft.begin()
        precondition(!draft.stopInput(id: corrected))
        precondition(draft.receive("加鼓", id: interrupted) && draft.stopInput(id: interrupted))
        draft.end(failed: true)
        precondition(draft.text == "加鼓" && draft.needsReview && draft.submission == nil)
        precondition(!draft.receive("加鼓点", id: interrupted))
        draft.edit(draft.text)
        precondition(!draft.needsReview && draft.submission == "加鼓")
        var verse = MusicDraft()
        let capture = verse.begin(referenceID: 15)
        precondition(verse.receive("歌词不变", id: capture))
        precondition(verse.stopInput(id: capture) && verse.submission == nil)
        precondition(verse.receive("歌词不变换成男声", id: capture))
        verse.end()
        precondition(verse.referenceID == 15 && MusicInstruction(verse.submission!).lyricEdit == "换成男声")
        verse.edit("保留这首的歌词，100 BPM", referenceID: 16)
        precondition(verse.referenceID == 15 && MusicInstruction(verse.submission!).lyricEdit == "100 BPM")
        print("PASS lyric dictation draft, source identity and late typed correction.")
        print("PASS final negation after stopping, typed correction, interrupted partial review and explicit confirmation")
        let session = draft.begin()
        precondition(draft.receive("记住我喜欢男声", id: session))
        precondition(draft.stopInput(id: session) && draft.submission == nil)
        precondition(draft.receive("记住我喜欢男声今天爵士", id: session))
        draft.end()
        let spoken = MusicInstruction(draft.submission!)
        precondition(spoken.mixed?.preference == "记住我喜欢男声" && spoken.mixed?.temporary == "今天爵士")
        draft.edit("记住我喜欢男声，今天爵士")
        precondition(Direction().adjustFlash(draft.submission!) == Direction().adjustFlash("记住我喜欢男声今天爵士"))
        print("PASS final dictated session qualifier after stop and equivalent typed scope.")

        var target = MusicDraft()
        let prior = "以后别再放这首，下一首换成民谣"
        target.edit(prior, referenceID: 10)
        let deniedAgain = target.begin(referenceID: 20)
        precondition(target.text == prior && target.referenceID == 10 && target.submission == nil)
        target.end(failed: true)
        precondition(target.submission == prior && target.referenceID == 10)
        let second = target.begin(referenceID: 20)
        precondition(!target.receive("已过期", id: deniedAgain))
        precondition(!target.receive("  ", id: second) && target.referenceID == 10)
        precondition(target.receive("这首不喜欢", id: second) && target.referenceID == 20)
        target.end(failed: true)
        precondition(target.submission == prior && target.referenceID == 10)
        target.edit(prior + "，纯音乐", referenceID: 20)
        precondition(target.referenceID == 10)
        let replacement = target.begin(referenceID: 20)
        precondition(target.receive(prior, id: replacement))
        target.end()
        precondition(target.submission == prior && target.referenceID == 20)

        target.edit("  ", referenceID: 30)
        precondition(target.referenceID == nil)
        let partial = target.begin(referenceID: 30)
        precondition(target.receive("这首不喜欢", id: partial))
        target.end(failed: true)
        precondition(target.needsReview && target.submission == nil && target.referenceID == 30)
        target.edit(target.text, referenceID: 40)
        precondition(target.submission == "这首不喜欢" && target.referenceID == 30)
        let correctedLive = target.begin(referenceID: 40)
        precondition(target.receive("这首不喜欢", id: correctedLive))
        target.edit("这首我不喜欢", referenceID: 50)
        precondition(target.referenceID == 40 && !target.receive(prior, id: correctedLive))
        target.edit("")
        target.edit(prior, referenceID: 50)
        precondition(target.submission == prior && target.referenceID == 50)
        print("PASS song references follow saved text, retries, partial confirmation, live corrections and fresh input")
    }

    @MainActor static func waitForQueue(_ deck: Deck) async throws {
        // Debug builds synthesize two full tracks on the first pass.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            if deck.ready { return }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        fatalError("Timed out while preparing the next track")
    }

    @MainActor static func main() async throws {
        checkDraft()
        let plain = Direction()
        let keys = plain.applying("多加一些钢琴")!
        let gentle = keys.applying("舒缓一点")!
        precondition(keys.piano == .more && keys.feel == nil)
        precondition(gentle == plain.applying("多加一些钢琴，舒缓一点。"))
        precondition(gentle.bpm < keys.bpm && gentle.energy < keys.energy)
        precondition(gentle.applying("轻快些") == Direction(piano: .more, feel: .brisk))
        precondition(gentle.applying("钢琴少一点") == Direction(piano: .less, feel: .calm))
        precondition(keys.applying("少一些钢琴")?.piano == .less)
        precondition(plain.applying("多加钢琴，轻快些") == Direction(piano: .more, feel: .brisk))
        precondition(keys.applying("不要钢琴")?.amount == 0)
        precondition(keys.applying("恢复默认") == plain)
        precondition(plain.applying(" ") == nil && plain.applying("加小提琴") == nil)
        let request = plain.adjustFlash("只要纯音乐，多加一些钢琴，舒缓一点")
        let adapted = Piece(id: 3, direction: request, viaFlash: true).flashPrompt()
        precondition(adapted.lyrics.isEmpty && adapted.bpm == 60 && adapted.caption.contains("piano"))
        precondition(!Piece(id: 3, direction: plain, viaFlash: true).flashPrompt().lyrics.isEmpty)
        precondition(request.adjustFlash("恢复默认") == plain)
        let samples = [plain, keys, gentle].map {
            MusicPreview.render(seed: 11, bpm: $0.bpm, piano: $0.amount, energy: $0.energy, duration: 12)
        }
        precondition(Set(samples).count == 3)
        precondition(samples[0] == MusicPreview.render(seed: 11, bpm: plain.bpm, piano: plain.amount,
                                                     energy: plain.energy, duration: 12))
        for data in samples {
            let player = try AVAudioPlayer(data: data)
            precondition(abs(player.duration - 12) < 0.02)
        }
        if CommandLine.arguments.count > 1 {
            let folder = URL(fileURLWithPath: CommandLine.arguments[1])
            for (i,data) in samples.enumerated() {
                try data.write(to: folder.appendingPathComponent("sample-\(i).wav"))
            }
        }
        let favorites = FileManager.default.temporaryDirectory.appending(path: "standalone-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: favorites) }
        let deck = Deck()
        deck.toggle()
        deck.start(library: FavoriteLibrary(root: favorites, minimumFreeBytes: 0))
        try await waitForQueue(deck)
        let before = deck.piece
        deck.like()
        deck.update(keys)
        deck.update(gentle)
        precondition(deck.piece == before && deck.pendingChange && !deck.playing)
        deck.advance()
        try await waitForQueue(deck)
        precondition(deck.piece.direction == gentle && deck.piece.id == 1 && !deck.playing)
        precondition(deck.favorites == [before] && deck.history == [deck.piece,before])
        let reopened = FavoriteLibrary(root: favorites)
        guard let saved = reopened.items.first, let original = reopened.audio(for: saved.key) else {
            fatalError("Standalone favorite must survive re-opening")
        }
        precondition(saved.title == before.title && ListeningMemory.recordingKey(original) == saved.key)
        precondition(deck.isOfflineFavorite(before) && deck.favoriteFileURL(before) != nil)
        deck.update(plain)
        try await waitForQueue(deck)
        precondition(deck.piece.direction == gentle && deck.nextPiece.direction == plain)
        deck.advance()
        precondition(deck.piece.direction == plain && deck.piece.id == 2)
        print("Speech text interpretation, WAV data, queue replacement, favorites and reset passed")
    }
}
