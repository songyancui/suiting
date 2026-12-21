// swiftc -O native/{Direction,MusicPreview,FlashPrompt,MusicTraits,FavoriteLibrary,ListeningMemory,tools/MemoryCheck}.swift -o /tmp/MemoryCheck
// Uses only fresh temporary directories and synthetic audio. Never opens an output device.
import Foundation

@main @MainActor struct MemoryCheck {
    private struct Failure: Error { let line: Int }
    private static func check(_ result: Bool, line: Int = #line) throws {
        guard result else { throw Failure(line: line) }
    }

    private final class Clock {
        var date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 12))!
        func advance(_ days: Int) { date = Calendar.current.date(byAdding: .day, value: days, to: date)! }
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try preferences(root.appendingPathComponent("notes"))
        try behavior(root.appendingPathComponent("behavior"))
        try implicitListening(root.appendingPathComponent("listening"))
        try skipDiscount(root.appendingPathComponent("discount"))
        try privacy(root.appendingPathComponent("privacy"))
        try visits()
        print("Listening memory and visit checks passed.")
    }

    private static func implicitListening(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let gentle: Set<MusicTrait> = [.instrumental, .piano, .calm]
        let energetic: Set<MusicTrait> = [.brisk, .vocal]
        let plain = Direction()
        for day in 0..<7 {
            clock.advance(1)
            for i in 0..<4 { memory.record(.finished, key: "finish-\(day)-\(i)", traits: gentle) }
            for i in 0..<2 { memory.record(.skipped, key: "skip-\(day)-\(i)", traits: energetic) }
            if day == 0 {
                try check(memory.insights.isEmpty && memory.personalized(plain, index: 0, flash: true) == nil)
            }
        }
        memory = load()
        try check(memory.notes.isEmpty && memory.likedCount == 0)
        try check(Set(memory.insights.map(\.trait)) == gentle)
        try check(memory.insights.allSatisfy { !$0.established && $0.evidence.contains("听完 28 次") })
        let recipe = memory.personalized(plain, index: 0, flash: true)
        try check(recipe?.piano == .more && recipe?.feel == .calm && recipe?.request == "纯音乐")
        try check(memory.personalized(plain, index: 4, flash: true) == nil)
        let explicit = plain.adjustFlash("轻快些，加入女声")
        try check(memory.personalized(explicit, index: 0, flash: true) == nil)
        let faster = memory.personalized(Direction(feel: .brisk), index: 0, flash: false)
        try check(faster?.piano == .more && faster?.feel == .brisk)
        try check(memory.affinity(for: "fresh", traits: gentle) > 0)
        try check(memory.affinity(for: "fresh", traits: energetic) < 0)
        memory.setEnabled(false)
        try check(memory.personalized(plain, index: 0, flash: true) == nil)
        try check(memory.affinity(for: "fresh", traits: gentle) == 0)
        memory.setEnabled(true)
        memory.setLiked(true, key: "new", traits: energetic)
        let preferred = memory.personalized(plain, index: 0, flash: true)
        try check(preferred?.feel == .brisk && preferred?.request == "加入人声演唱")
        memory.setLiked(false, key: "new", traits: [])
        // A recent change in behavior can soften a previous two-week pattern.
        clock.advance(3)
        memory.record(.finished, key: "different", traits: energetic)
        memory.record(.skipped, key: "break-1", traits: gentle)
        try check(memory.affinity(for: "fresh", traits: gentle) > 0)
        memory.record(.skipped, key: "break-2", traits: gentle)
        try check(memory.affinity(for: "fresh", traits: gentle) < 0)
        try check(memory.personalized(plain, index: 0, flash: true) == nil)
        clock.advance(3)
        try check(memory.affinity(for: "fresh", traits: gentle) > 0)
        clock.advance(15)
        try check(memory.insights.isEmpty && memory.personalized(plain, index: 0, flash: true) == nil)
        try check(memory.affinity(for: "fresh", traits: gentle) == 0)

        memory.clear()
        for day in 0..<5 {
            clock.advance(1)
            for i in 0..<4 { memory.record(.finished, key: "idle-\(day)-\(i)", traits: gentle) }
        }
        try check(memory.insights.isEmpty && memory.personalized(plain, index: 0, flash: true) == nil)
        memory.clear()
        for day in 0..<7 {
            clock.advance(1)
            memory.record(.finished, key: "loop", traits: gentle)
            memory.record(.skipped, key: "skip-\(day)", traits: energetic)
        }
        try check(memory.insights.isEmpty && memory.personalized(plain, index: 0, flash: true) == nil)
        // The same small set of *different* recordings can show consistent
        // choices across days without each loop adding another vote.
        memory.clear()
        for _ in 0..<3 {
            clock.advance(1)
            for i in 0..<4 { memory.record(.finished, key: "same-\(i)", traits: gentle) }
            for i in 0..<2 { memory.record(.skipped, key: "other-\(i)", traits: energetic) }
        }
        try check(memory.personalized(plain, index: 0, flash: true)?.piano == .more)
        // Hearing guitar on every recording is not evidence for or against guitar.
        memory.clear()
        for day in 0..<5 {
            clock.advance(1)
            for i in 0..<4 { memory.record(.finished, key: "g-\(day)-\(i)", traits: [.guitar, .jazz]) }
            memory.record(.skipped, key: "g-\(day)-skip", traits: [.guitar, .rock])
        }
        try check(memory.insights.map(\.trait) == [.jazz])
        try check(memory.affinity(for: "fresh", traits: [.guitar]) == 0)
        memory.clear()
        try check(load().insights.isEmpty && !load().hasMemory)
        print("Seven days of listening, overrides, idle playback, repeated recordings, shared tags and expiry passed.")
    }

    private static func skipDiscount(_ root: URL) throws {
        let clock = Clock()
        let memory = ListeningMemory(root: root, now: { clock.date })
        func otherSong() -> Double { memory.affinity(for: "untouched", traits: [.rock]) }
        memory.record(.skipped, key: "a", traits: [.rock])
        try check(otherSong() == 0)
        clock.advance(1)
        memory.record(.skipped, key: "a", traits: [.rock])
        try check(otherSong() == 0)
        memory.record(.skipped, key: "b", traits: [.rock])
        try check(otherSong() < 0 && memory.insights.isEmpty)
        memory.record(.finished, key: "a", traits: [.rock])
        try check(otherSong() == 0 && memory.affinity(for: "a", traits: [.rock]) == 0)
        memory.record(.skipped, key: "c", traits: [.rock])
        memory.record(.finished, key: "d", traits: [.rock])
        memory.record(.finished, key: "e", traits: [.rock])
        try check(otherSong() == 0)
        memory.clear()
        memory.record(.skipped, key: "a", traits: [.rock])
        memory.record(.skipped, key: "b", traits: [.rock])
        let lowest = otherSong()
        clock.advance(1)
        try check(otherSong() > lowest && otherSong() < 0)
        clock.advance(2)
        try check(otherSong() == 0)
        print("Single skips, repeat skips, short-term style discount, conflicting finishes and recovery passed.")
    }

    private static func preferences(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        let plain = Direction()
        var memory = load()
        try check(memory.enabled && !memory.hasMemory && memory.insights.isEmpty)
        try check(memory.addNote("   ") == nil && memory.addNote("恢复默认") == nil)
        let text = "送给晚归的人，多加一些钢琴，舒缓一点，女声"
        for _ in 0..<3 { try check(memory.addNote(text) != nil) }
        try check(Set(memory.insights.map(\.trait)) == [.piano, .calm, .femaleVoice])
        try check(memory.insights.allSatisfy { !$0.established && $0.evidence.contains("养料 1 天") })
        try check(memory.personalized(plain, index: 0, flash: true) == nil)
        clock.advance(1)
        memory = load()
        guard let latest = memory.addNote(text) else { throw Failure(line: #line) }
        memory = load()
        try check(memory.insights.allSatisfy { $0.established && $0.evidence.contains("养料 2 天") })
        let learned = memory.personalized(plain, index: 0, flash: true)
        try check(learned?.piano == .more && learned?.feel == .calm && learned?.request.contains("女声") == true)
        let fresh = Piece(id: 0, direction: plain, viaFlash: true, personalization: learned)
        let prompt = fresh.flashPrompt()
        try check(fresh.direction == plain && prompt.bpm == 60 && !prompt.lyrics.isEmpty)
        try check(prompt.caption.contains("piano") && !prompt.caption.contains("晚归"))
        try check(memory.personalized(plain, index: 4, flash: true) == nil)
        try check(memory.personalized(plain, index: 0, flash: false) == Direction(piano: .more, feel: .calm))

        // A structured request leaves other dimensions open. A free-form request wins entirely.
        let faster = Direction(feel: .brisk)
        let partial = memory.personalized(faster, index: 1, flash: true)
        try check(partial?.feel == .brisk && partial?.piano == .more)
        let explicit = plain.adjustFlash("不要钢琴，轻快一点，只听纯音乐")
        let override = memory.personalized(explicit, index: 3, flash: true)
        try check(override == nil)
        let specific = Piece(id: 3, direction: explicit, viaFlash: true, personalization: override).flashPrompt()
        try check(specific.lyrics.isEmpty && specific.bpm == 108 && specific.caption.contains("no piano"))
        try check(!specific.caption.contains("女声") && !specific.caption.contains("Prominent acoustic piano"))
        memory.forget(latest)
        memory = load()
        try check(!memory.notes.contains { $0.id == latest })
        try check(memory.insights.allSatisfy { !$0.established })
        try check(memory.personalized(plain, index: 0, flash: true) == nil)
        print("Same-day cap, cross-day learning, exploration, current overrides and forgetting passed.")
    }

    private static func behavior(_ root: URL) throws {
        let clock = Clock()
        var memory = ListeningMemory(root: root, now: { clock.date })
        memory.rememberCached("cached", traits: [.guitar])
        for i in 0..<8 { memory.record(.finished, key: "automatic-\(i)", traits: [.guitar]) }
        try check(memory.tags(for: "cached") == [.guitar] && memory.insights.isEmpty)
        try check(memory.personalized(Direction(), index: 0, flash: true) == nil)
        memory.setLiked(true, key: "song", traits: [.piano])
        memory.setLiked(true, key: "song", traits: [.brisk])
        try check(memory.likedCount == 1 && memory.tags(for: "song") == [.piano])
        try check(memory.personalized(Direction(), index: 0, flash: true)?.piano == .more)
        memory.setLiked(false, key: "song", traits: [])
        memory.setLiked(false, key: "song", traits: [])
        try check(memory.likedCount == 0 && memory.insights.isEmpty)
        try check(memory.personalized(Direction(), index: 0, flash: true) == nil)

        memory.record(.replay, key: "other", traits: [.brisk])
        let first = memory.affinity(for: "other", traits: [.brisk])
        memory.record(.replay, key: "other", traits: [.brisk])
        try check(first > 0 && first == memory.affinity(for: "other", traits: [.brisk]))
        memory.record(.skipped, key: "other", traits: [.brisk])
        let reduced = memory.affinity(for: "other", traits: [.brisk])
        memory.record(.skipped, key: "other", traits: [.brisk])
        try check(reduced < first && reduced == memory.affinity(for: "other", traits: [.brisk]))
        clock.advance(1)
        memory = ListeningMemory(root: root, now: { clock.date })
        memory.record(.replay, key: "other", traits: [.brisk])
        try check(memory.insights.contains { $0.trait == .brisk && $0.established })
        clock.advance(365)
        try check(memory.personalized(Direction(), index: 1, flash: true) == nil)
        print("Passive exposure, like retraction, per-song signal deduplication and decay passed.")
    }

    private static func privacy(_ root: URL) throws {
        let audio = MusicPreview.render(seed: 21, bpm: 80, piano: 0.9, energy: 0.3, duration: 2)
        let key = ListeningMemory.recordingKey(audio)
        var memory = ListeningMemory(root: root)
        try memory.library.add(key: key, title: "测试原版", viaFlash: false, data: audio)
        memory.setLiked(true, key: key, traits: [.calm])
        memory.rememberCached("buffer", traits: [.guitar])
        memory.addNote("多些钢琴")
        memory.setEnabled(false)
        let file = root.appendingPathComponent("Listening/memory.json")
        let saved = try Data(contentsOf: file)
        memory = ListeningMemory(root: root)
        try check(!memory.enabled && memory.likedCount == 1)
        try check(memory.addNote("加入人声") == nil)
        memory.record(.replay, key: "hidden", traits: [.vocal])
        memory.setLiked(true, key: "hidden", traits: [.vocal])
        memory.rememberCached("hidden", traits: [.vocal])
        try check(try Data(contentsOf: file) == saved)
        try check(memory.personalized(Direction(), index: 0, flash: true) == nil)
        try check(memory.affinity(for: key, traits: [.calm]) == 0 && memory.tags(for: "buffer").isEmpty)
        memory.setEnabled(true)
        try check(memory.personalized(Direction(), index: 0, flash: true)?.feel == .calm)
        try check(memory.tags(for: "hidden").isEmpty && memory.tags(for: "buffer") == [.guitar])
        memory.setEnabled(false)
        memory.clear()
        memory = ListeningMemory(root: root)
        try check(!memory.enabled && !memory.hasMemory && memory.likedCount == 0)
        try check(memory.library.items.map(\.key) == [key] && memory.library.audio(for: key) == audio)
        memory.setEnabled(true)
        try check(memory.insights.isEmpty && memory.tags(for: key).isEmpty)
        try check(memory.personalized(Direction(), index: 0, flash: true) == nil)
        try check(memory.saveError == nil)

        // A damaged test journal must not be replaced by a fresh one on the next event.
        let damaged = Data("{bad".utf8)
        try damaged.write(to: file, options: .atomic)
        memory = ListeningMemory(root: root)
        try check(!memory.enabled && memory.saveError != nil)
        memory.setEnabled(true)
        memory.addNote("轻快一点")
        memory.clear()
        try check(try Data(contentsOf: file) == damaged)
        try check(memory.library.audio(for: key) == audio)
        print("Learning pause, disk reload, independent original WAV, reset and corruption protection passed.")
    }

    private static func visits() throws {
        var fallback = ListeningVisit(eligible: false)
        try check(fallback.sample(58, duration: 60) == nil)
        try check(fallback.end(automatic: true, duration: 60) == nil)
        var paused = ListeningVisit(eligible: true)
        try check(paused.end(automatic: false, duration: 60) == nil)
        var scrub = ListeningVisit(eligible: true)
        _ = scrub.sample(2, duration: 60)
        scrub.seek(to: 58)
        try check(scrub.sample(59, duration: 60) == nil)
        try check(scrub.end(automatic: true, duration: 60) == nil)
        var quick = ListeningVisit(eligible: true)
        _ = quick.sample(4, duration: 60)
        try check(quick.end(automatic: false, duration: 60) == .skipped)
        try check(quick.end(automatic: false, duration: 60) == nil)
        var complete = ListeningVisit(eligible: true)
        _ = complete.sample(58.5, duration: 60)
        try check(complete.end(automatic: true, duration: 60) == .finished)
        try check(complete.end(automatic: true, duration: 60) == nil)
        var replay = ListeningVisit(eligible: true, replay: true)
        try check(replay.sample(3, duration: 60) == nil)
        replay.seek(to: 50)
        try check(replay.sample(51, duration: 60) == nil)
        try check(replay.sample(55, duration: 60) == .replay)
        try check(replay.sample(59, duration: 60) == nil)
        try check(replay.end(automatic: true, duration: 60) == nil)
        print("ListeningVisit paused, seek, fallback, early skip, crossfade completion and deliberate replay passed.")
    }
}
