import Foundation
import Combine
import CryptoKit

/// A single local listener. Facts are the source of truth so a correction or
/// deletion changes the profile without retraining, replaying text or a network call.
@MainActor final class ListeningMemory: ObservableObject {
    struct Note: Identifiable, Codable {
        let id: UUID
        let date: Date
        let text: String
        let traits: Set<MusicTrait>
    }
    struct Insight: Identifiable {
        let trait: MusicTrait
        let evidence: String
        let established: Bool
        var title: String { trait.title }
        var id: String { trait.rawValue }
    }
    enum Signal: String, Codable { case replay, finished, skipped }
    enum Change { case enabled, clear, forget(UUID) }
    private struct Fact: Codable {
        let key: String
        let traits: Set<MusicTrait>
        let date: Date
        var signal: Signal?
    }
    private struct Journal: Codable {
        var version = 1
        var enabled = true
        var notes: [Note] = []
        var likes: [String: Fact] = [:]
        var behavior: [Fact] = []
        // Only structured metadata for the opening cache. Preparing a recording
        // has no preference weight, even if it survives several sessions.
        var catalog: [Fact] = []
    }
    private struct Evidence {
        var score = 0.0
        var days = Set<Date>()
        var noteDays = Set<Date>()
        var likes = 0, replays = 0, skips = 0, completions = 0
        var last = Date.distantPast
        var inferred = false
        var skipDiscount = 0.0
        var deliberate: Bool { likes + replays > 0 || !noteDays.isEmpty }
        var usable: Bool { score >= 0.9 && (inferred || likes + replays > 0 || noteDays.count >= 2) }
        func insight(_ trait: MusicTrait) -> Insight {
            var parts = [String]()
            if likes > 0 { parts.append("喜欢 " + String(likes) + " 首") }
            if !noteDays.isEmpty { parts.append("养料 " + String(noteDays.count) + " 天") }
            if replays > 0 { parts.append("重听 " + String(replays) + " 次") }
            if completions > 0 { parts.append("听完 " + String(completions) + " 次") }
            if skips > 0 { parts.append("跳过 " + String(skips) + " 次") }
            return Insight(trait: trait, evidence: parts.joined(separator: " · "),
                           established: usable && days.count >= 2 && score >= 1.6)
        }
    }

    // Compare the share of a trait in finished and skipped recordings.
    // A feature common to everything tells us nothing about taste.
    private struct ListeningSample {
        var finished = 0.0, skipped = 0.0
        var finishedDays = Set<Date>(), skippedDays = Set<Date>()
        var latestFinish = Date.distantPast
        var recentSkipCount = 0
        var recentFinished = 0.0, recentSkipped = 0.0

        mutating func add(_ signal: Signal, date: Date, day: Date, weight: Double, recent: Double) {
            if signal == .finished {
                finished += weight
                finishedDays.insert(day)
                latestFinish = max(latestFinish, date)
                recentFinished += recent
            } else if signal == .skipped {
                skipped += weight
                skippedDays.insert(day)
                if recent > 0 { recentSkipCount += 1 }
                recentSkipped += recent
            }
        }

        func apply(to entry: inout Evidence, relativeTo all: ListeningSample) {
            let contrast = (all.finished > 0 ? finished / all.finished : 0)
                         - (all.skipped > 0 ? skipped / all.skipped : 0)
            // Require at least four distinct completions and two days of
            // actual choices. Pure autoplay never establishes a taste.
            if finished > 3, all.skipped > 1, finished > skipped, contrast >= 0.20,
               finishedDays.intersection(all.skippedDays).count >= 2 {
                entry.inferred = true
                entry.last = max(entry.last, latestFinish)
                // Less than an intentional replay. Only deliberate actions
                // count towards the long-term label.
                entry.score += 0.9 + 0.35 * contrast
            }
            // Only a repeated pattern gets a short-lived style discount.
            // Finishing other tracks of that style offsets the skips.
            let recentShare = all.recentFinished > 0 ? recentFinished / all.recentFinished : 0
            if recentSkipCount >= 2, recentSkipped > recentFinished,
               recentSkipped / all.recentSkipped > recentShare {
                entry.skipDiscount = min(1.0, (recentSkipped - recentFinished) * 0.35)
                entry.score -= entry.skipDiscount
            }
        }
    }

    @Published private var journal = Journal()
    @Published private(set) var saveError: String?
    let changes = PassthroughSubject<Change, Never>()
    let library: FavoriteLibrary
    let recentRoot: URL
    private let file: URL
    private let now: () -> Date
    private var readFailed = false
    var enabled: Bool { journal.enabled }
    var notes: [Note] { journal.notes }
    var likedCount: Int { journal.likes.count }
    var hasMemory: Bool {
        !notes.isEmpty || !journal.likes.isEmpty || !journal.behavior.isEmpty
    }

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Suiting"), now: @escaping () -> Date = Date.init) {
        file = root.appending(path: "Listening/memory.json")
        recentRoot = root.appending(path: "Recent", directoryHint: .isDirectory)
        library = FavoriteLibrary(root: root.appending(path: "Favorites", directoryHint: .isDirectory))
        self.now = now
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let loaded = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
            guard loaded.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            journal = loaded
        } catch {
            readFailed = true
            journal.enabled = false
            saveError = "记忆文件无法读取，已暂停学习并保留原文件。"
        }
    }

    nonisolated static func recordingKey(_ audio: Data) -> String {
        SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
    }

    // Serialize small, bounded journals at event boundaries, never on the audio
    // callback. No outstanding writes can resurrect data after a clear.
    private func save() {
        guard !readFailed else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(journal).write(to: file, options: .atomic)
            saveError = nil
        } catch { saveError = "记忆未能保存到本机，请检查磁盘空间和目录权限。" }
    }

    func setEnabled(_ flag: Bool) {
        guard !readFailed, enabled != flag else { return }
        journal.enabled = flag
        save()
        changes.send(.enabled)
    }

    func clear() {
        guard !readFailed else { return }
        let choice = enabled
        journal = Journal(enabled: choice)
        save()
        changes.send(.clear)
    }

    func forget(_ id: UUID) {
        guard notes.contains(where: { $0.id == id }) else { return }
        journal.notes.removeAll { $0.id == id }
        save()
        changes.send(.forget(id))
    }

    @discardableResult func addNote(_ input: String) -> UUID? {
        let text = String(input.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        guard enabled, !text.isEmpty, Direction().applying(text) != Direction() else { return nil }
        let value = Note(id: UUID(), date: now(), text: text, traits: MusicTrait.fromNote(text))
        journal.notes = [value] + journal.notes.prefix(79)
        save()
        return value.id
    }

    func setLiked(_ liked: Bool, key: String, traits: Set<MusicTrait>) {
        if liked {
            guard enabled, journal.likes[key] == nil else { return }
            journal.likes[key] = Fact(key: key, traits: traits, date: now())
        } else {
            // A deliberate unlike retracts its previous vote, even while paused.
            guard journal.likes.removeValue(forKey: key) != nil else { return }
        }
        save()
    }

    func rememberCached(_ key: String, traits: Set<MusicTrait>) {
        guard enabled, !traits.isEmpty else { return }
        let entry = Fact(key: key, traits: traits, date: now())
        journal.catalog = [entry] + journal.catalog.lazy.filter { $0.key != key }.prefix(31)
        save()
    }

    func tags(for key: String) -> Set<MusicTrait> {
        guard enabled else { return [] }
        return journal.catalog.first(where: { $0.key == key })?.traits ?? journal.likes[key]?.traits
            ?? journal.behavior.first(where: { $0.key == key })?.traits ?? []
    }

    func record(_ signal: Signal, key: String, traits: Set<MusicTrait>) {
        guard enabled else { return }
        let instant = now()
        let calendar = Calendar.current
        // The same song cannot earn unlimited votes through rapid skips or loops.
        if journal.behavior.contains(where: {
            $0.key == key && $0.signal == signal && calendar.isDate($0.date, inSameDayAs: instant)
        }) { return }
        let event = Fact(key: key, traits: traits, date: instant, signal: signal)
        journal.behavior = [event] + journal.behavior.prefix(511)
        save()
    }

    private func ranked() -> [(MusicTrait, Evidence)] {
        let calendar = Calendar.current
        let instant = now()
        func factor(_ date: Date, halfLife: Double) -> Double {
            pow(0.5, max(0, instant.timeIntervalSince(date)) / (86400 * halfLife))
        }
        var buckets = [MusicTrait: Evidence]()
        for like in journal.likes.values {
            for trait in like.traits {
                var entry = buckets[trait, default: Evidence()]
                entry.likes += 1
                entry.score += 3.5 * factor(like.date, halfLife: 100)
                entry.days.insert(calendar.startOfDay(for: like.date))
                entry.last = max(entry.last, like.date)
                buckets[trait] = entry
            }
        }
        for note in journal.notes {
            let day = calendar.startOfDay(for: note.date)
            for trait in note.traits {
                var entry = buckets[trait, default: Evidence()]
                guard entry.noteDays.insert(day).inserted else { continue }
                entry.score += factor(note.date, halfLife: 45)
                entry.days.insert(day)
                entry.last = max(entry.last, note.date)
                buckets[trait] = entry
            }
        }
        var latest = [String: Signal]()
        var sample = ListeningSample()
        var samples = [MusicTrait: ListeningSample]()
        for fact in journal.behavior {
            // Newest first. A later finish or active replay of the same
            // recording retracts an earlier skip from the comparison.
            let age = max(0, instant.timeIntervalSince(fact.date) / 86_400)
            if age < 14, !fact.traits.isEmpty, let signal = fact.signal,
               latest[fact.key] == nil || latest[fact.key] == signal {
                // Repeated outcomes on later days show consistency but do
                // not increase the number of independent recordings.
                let first = latest[fact.key] == nil
                latest[fact.key] = signal
                let weight = first ? pow(0.5, age / 7) : 0
                let recent = first ? max(0, 1 - age / 3) : 0
                let day = calendar.startOfDay(for: fact.date)
                sample.add(signal, date: fact.date, day: day, weight: weight, recent: recent)
                for trait in fact.traits {
                    samples[trait, default: ListeningSample()].add(signal, date: fact.date, day: day,
                                                                  weight: weight, recent: recent)
                }
            }
            for trait in fact.traits {
                var entry = buckets[trait, default: Evidence()]
                switch fact.signal {
                case .replay:
                    entry.replays += 1
                    entry.score += 1.8 * factor(fact.date, halfLife: 45)
                    entry.days.insert(calendar.startOfDay(for: fact.date))
                    entry.last = max(entry.last, fact.date)
                case .skipped:
                    entry.skips += 1
                case .finished:
                    entry.completions += 1
                case nil: break
                }
                buckets[trait] = entry
            }
        }
        for (trait, responses) in samples {
            responses.apply(to: &buckets[trait, default: Evidence()], relativeTo: sample)
        }
        return buckets.map { ($0.key, $0.value) }.sorted {
            if $0.1.score != $1.1.score { return $0.1.score > $1.1.score }
            if $0.1.last != $1.1.last { return $0.1.last > $1.1.last }
            return $0.0.rawValue < $1.0.rawValue
        }
    }

    var insights: [Insight] {
        var seen = Set<String>()
        return ranked().compactMap { trait, value in
            guard (value.deliberate || value.inferred) && value.score >= 0.25 else { return nil }
            if ["piano", "voice", "tempo"].contains(trait.group),
               !seen.insert(trait.group).inserted { return nil }
            return value.insight(trait)
        }
    }

    /// Use only known musical attributes, never replay a user's historical text.
    /// Leave every fifth slot open to discovery. A free-form instruction controls
    /// the whole prompt; structured instructions reserve their own dimensions.
    func personalized(_ input: Direction, index: Int, flash: Bool) -> Direction? {
        guard enabled, input.request.isEmpty, index % 5 != 4 else { return nil }
        var adjusted = input
        var selected = Set<String>()
        if input.piano != nil { selected.formUnion(["piano", "instrument"]) }
        if input.feel != nil { selected.insert("tempo") }
        var count = 0
        for (trait, evidence) in ranked() where evidence.usable {
            guard !selected.contains(trait.group) else { continue }
            switch trait {
            case .piano: adjusted.piano = .more
            case .sparsePiano: adjusted.piano = .less
            case .noPiano: adjusted.piano = .off
            case .calm: adjusted.feel = .calm
            case .brisk: adjusted.feel = .brisk
            default:
                guard flash else { continue }
                adjusted.request += (adjusted.request.isEmpty ? "" : "，") + trait.cue
            }
            selected.insert(trait.group)
            count += 1
            if count == 3 { break }
        }
        return adjusted == input ? nil : adjusted
    }

    // Exact-recording likes also work for legacy WAVs without known musical tags.
    func affinity(for key: String, traits: Set<MusicTrait>) -> Double {
        guard enabled else { return 0 }
        var value = journal.likes[key] == nil ? 0.0 : 3.0
        if let event = journal.behavior.first(where: { $0.key == key }) {
            let days = max(0, now().timeIntervalSince(event.date)) / 86400
            if days < 14, event.signal == .skipped { value -= 2 / (days + 1) }
            if days < 14, event.signal == .replay { value += 1 / (days + 1) }
        }
        for (trait, evidence) in ranked() where traits.contains(trait) {
            if evidence.usable { value += min(evidence.score / 3, 1) }
            else { value -= evidence.skipDiscount }
        }
        return value
    }
}

/// Use real playback deltas instead of the position of the progress bar.
/// A scrub, unattended fallback loop, or a paused skip cannot cast a vote.
struct ListeningVisit {
    private var eligible: Bool
    private var replay: Bool
    private var previous: Double = 0
    private var heard: Double = 0
    private var sought = false

    init(eligible: Bool = false, replay: Bool = false) {
        self.eligible = eligible
        self.replay = replay
    }

    mutating func sample(_ time: Double, duration: Double) -> ListeningMemory.Signal? {
        guard eligible, duration > 0 else { return nil }
        heard += max(0, time - previous)
        previous = time
        guard replay, heard >= min(8, duration * 0.8) else { return nil }
        eligible = false
        return .replay
    }

    mutating func seek(to position: Double) {
        previous = position
        sought = true
    }

    mutating func end(automatic: Bool, duration: Double) -> ListeningMemory.Signal? {
        defer { eligible = false }
        guard eligible, duration > 0 else { return nil }
        if automatic && heard >= duration * 0.80 { return .finished }
        if !automatic && !sought && heard >= 1 && heard < min(15, duration * 0.25) { return .skipped }
        return nil
    }
}
