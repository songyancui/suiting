import AVFoundation

// Run without opening input devices or playing audio from the computer.
@main struct Check {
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
        let deck = Deck()
        deck.toggle()
        deck.start()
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
        deck.update(plain)
        try await waitForQueue(deck)
        precondition(deck.piece.direction == gentle && deck.nextPiece.direction == plain)
        deck.advance()
        precondition(deck.piece.direction == plain && deck.piece.id == 2)
        print("Speech text interpretation, WAV data, queue replacement, favorites and reset passed")
    }
}
