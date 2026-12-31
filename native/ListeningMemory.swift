import Foundation
import Combine
import CryptoKit

/// A single local listener. Facts are the source of truth so a correction or
/// deletion changes the profile without retraining, replaying text or a network call.
@MainActor final class ListeningMemory: ObservableObject {
    // The same instrument labels can describe opposite arrangements. Keep
    // only known roles here, never a caption or an excerpt of the user's note.
    struct Arrangement: Codable, Hashable, Sendable {
        typealias Part = InstrumentPart

        let lead: Part
        // Absent only for a positively identified solo, never a lone lead cue.
        let backing: Part?
        var traits: Set<MusicTrait> {
            guard let backing else { return [lead.trait, .instrumental] }
            return [lead.trait, backing == .piano ? .sparsePiano : backing.trait]
        }
        var cue: String {
            guard let backing else { return "只听" + lead.rawValue }
            return lead.rawValue + "主奏，" + backing.rawValue + "伴奏"
        }

        func replacing(_ edit: InstrumentReplacement) -> Arrangement? {
            if lead == edit.source, backing != edit.target,
               edit.role == nil || edit.role == (backing == nil ? "独奏" : "主奏") {
                return Arrangement(lead: edit.target, backing: backing)
            }
            if backing == edit.source, lead != edit.target, edit.role == nil || edit.role == "伴奏" {
                return Arrangement(lead: lead, backing: edit.target)
            }
            return nil
        }
    }

    nonisolated static func arrangement(in direction: Direction) -> Arrangement? {
        guard !direction.request.isEmpty, !direction.sessionOnly else { return nil }
        var solo, lead, backing: Arrangement.Part?
        for text in MusicTrait.globalClauses(in: direction.request).components(separatedBy: "，") {
            if MusicTrait.isSolo(text) {
                guard solo == nil, let name = text.range(of: #"电吉他|钢琴|吉他|吉它|小提琴|大提琴|长笛|(?i:piano|guitar)"#,
                                                         options: .regularExpression) else { return nil }
                solo = Arrangement.Part(String(text[name]))
            } else if text == MusicTrait.melodic.cue || text == MusicTrait.restrainedRhythm.cue {
                // These refer to the melody and pulse, not instrument roles.
                continue
            } else if let name = Direction.roleInstrument(in: text, lead: true) {
                guard lead == nil, let part = Arrangement.Part(name) else { return nil }
                lead = part
            } else if let name = Direction.roleInstrument(in: text, lead: false) {
                guard backing == nil, let part = Arrangement.Part(name) else { return nil }
                backing = part
            }
        }
        if let solo, lead == nil, backing == nil { return Arrangement(lead: solo, backing: nil) }
        guard solo == nil, let lead, let backing, lead != backing else { return nil }
        return Arrangement(lead: lead, backing: backing)
    }

    typealias InstrumentRole = InstrumentPart.Role

    /// Only confirmed global music controls. Do not copy lyrics, titles,
    /// sampler experiments or relative steps into a subsequent session.
    struct SongSettings: Equatable, Sendable {
        var bpm: Int?
        var meter: String?
        var key: String?
        var seconds: Int?
        var fullEnding = false
        var language: Direction.VocalLanguage?
        var vocalForm = Direction.VocalForm()
        var drums: Direction.DrumPart?
        var bandColor: Piece.BandColor?
        var intensity: Direction.Intensity?
        var excludedColors = Set<Piece.BandColor>()
        var excluded = Direction.Exclusions()

        // This describes the submitted recipe, not an acoustic measurement.
        // Keep only typed controls on the bounded cache, never free text,
        // lyrics, or the original instruction used to arrive at a setting.
        struct Recording: Codable, Equatable, Sendable {
            private(set) var bpm: Int?
            private(set) var meter, key: String?
            let seconds: Int?
            // Keep an explicit duration request distinct from the runtime's
            // automatic window and the length the model actually delivered.
            private(set) var requestedSeconds: Int?
            let fullEnding: Bool
            private(set) var language: Direction.VocalLanguage?
            let chorusCount: Int?
            let instrumentalOutro: Bool?
            // A drum in one passage is relevant to a later veto, even
            // though it must not teach a preference for prominent drums.
            private(set) var drumPart: Direction.DrumPart?
            let sectionDrums: Bool?
            let instrumentRole: InstrumentRole?
            private(set) var bandColor: Piece.BandColor?
            private var bandFamily: MusicTrait?
            private(set) var suggestedBand: MusicTrait?
            private(set) var performance: Piece.BandStyle.Performance?
            var bandStyle: Piece.BandStyle? {
                .init(family: bandFamily, color: bandColor, performance: performance)
            }

            // Recover only positive evidence for the same recording.
            // Do not synthesize text, approximate a BPM or infer other
            // controls from a title or the filename of a cached WAV.
            static func restoring(_ saved: Self?, traits: Set<MusicTrait>, style: Piece.BandStyle?,
                                  suggestedBand: MusicTrait?, bpm: Int?, meter: String?, key: String?,
                                  language: Direction.VocalLanguage? = nil,
                                  drumPart: Direction.DrumPart? = nil, requestedSeconds: Int? = nil) -> Self? {
                var result = saved ?? Self(Direction())
                if result.bandStyle == nil, result.suggestedBand == nil, let family = MusicTrait.band(in: traits) {
                    if let suggestedBand, suggestedBand == family {
                        result.suggestedBand = suggestedBand
                    } else if let style, style.matches(traits) {
                        result.bandFamily = style.family
                        result.bandColor = style.color
                        result.performance = style.performance
                    }
                }
                if result.language == nil, ListeningMemory.singleSinger(traits) {
                    result.language = language
                }
                if result.sectionDrums != true, result.drumPart == nil,
                   let drumPart, drumPart.isConsistent(with: traits) { result.drumPart = drumPart }
                result.requestedSeconds = Direction.recordedDurationTarget(result.requestedSeconds) ??
                    Direction.recordedDurationTarget(requestedSeconds)
                // Preserve the old fallback for unlabelled stock. A tempo
                // alone does not make a complete submission.
                guard saved != nil || result.suggestedBand != nil || result.bandStyle != nil ||
                      result.language != nil || result.drumPart != nil || result.requestedSeconds != nil ||
                      Direction.recordedMeter(meter) != nil || Direction.recordedKey(key) != nil else { return nil }
                result.bpm = Direction.recordedTempo(result.bpm) ?? Direction.recordedTempo(bpm)
                result.meter = Direction.recordedMeter(result.meter) ?? Direction.recordedMeter(meter)
                result.key = Direction.recordedKey(result.key) ?? Direction.recordedKey(key)
                return result
            }

            init(_ value: Direction, prompt: Piece.FlashPrompt? = nil, duration: Int? = nil) {
                bandColor = Piece.namedBandColor(in: value.request)
                suggestedBand = value.suggestedBand
                // An inferred arrangement with unspecified intensity is not
                // evidence for hard rock if the user likes this recording.
                bandFamily = value.suggestedBand == nil && Direction.requestsBand(value.request)
                    ? MusicTrait.band(in: MusicTrait.learnable(from: value.request)) : nil
                if bandFamily != nil && !Direction.hasSections(value.request) {
                    performance = .init(value.intensity)
                }
                bpm = prompt?.bpm ?? value.targetBPM
                meter = value.renderedMeter
                key = value.renderedKey
                seconds = duration ?? value.targetSeconds
                requestedSeconds = Direction.recordedDurationTarget(value.targetSeconds)
                fullEnding = value.fullEnding
                drumPart = value.drumPart
                sectionDrums = value.hasSectionDrums ? true : nil
                instrumentRole = InstrumentRole(value)
                if let prompt, !prompt.lyrics.isEmpty, !value.isHumming {
                    // A generic zh cannot distinguish Cantonese from Mandarin.
                    language = value.sectionVocals.isEmpty ? value.lyricLanguage : nil
                    // Keep what was submitted, never assume that a requested
                    // arrangement made it into a take or was sung to completion.
                    let lines = prompt.lyrics.split(whereSeparator: \.isNewline)
                    chorusCount = zip(lines, lines.dropFirst()).filter { tag, next in
                        (tag == "[Chorus]" || tag.hasPrefix("[Chorus - ")) &&
                            !tag.hasPrefix("[Chorus - Instrumental") && !next.hasPrefix("[")
                    }.count
                    instrumentalOutro = lines.last == "[Outro - Instrumental]" ||
                        lines.last?.hasPrefix("[Outro - Instrumental, ") == true
                } else {
                    language = prompt == nil && !value.isHumming && value.sectionVocals.isEmpty ? value.vocalLanguage : nil
                    chorusCount = nil
                    instrumentalOutro = nil
                }
            }
        }

        func accepts(_ recording: Recording?, traits: Set<MusicTrait>, requiring required: Set<MusicTrait> = []) -> Bool {
            // Generic rock can use a legacy rock tag, but a known soft or
            // fusion take must not stand in for a requested full rock band.
            if let intensity, recording?.bandStyle?.intensity != intensity { return false }
            if intensity == nil, let style = recording?.bandStyle, style.intensity != nil,
               required.contains(style.family) { return false }
            if let actual = recording?.bandColor {
                if excludedColors.contains(actual) { return false }
                if bandColor == nil && required.contains(actual.family) { return false }
            }
            if let general = recording?.suggestedBand, required.contains(general) { return false }
            guard self != Self() else { return true }
            if let bandColor, recording?.bandColor != bandColor { return false }
            if let drums, !Self.permits(drums, on: recording, traits: traits) { return false }
            let form = vocalForm.resolved
            // A known instrumental does not need lyric metadata, including
            // on older shelves. Keep every unrelated requirement in force.
            let instrumental = traits.contains(.instrumental) &&
                (form == .init() || traits.isDisjoint(with: [.vocal, .maleVoice, .femaleVoice]))
            if (instrumental || form == .init()) &&
                self == Self(vocalForm: vocalForm, drums: drums, excludedColors: excludedColors) { return true }
            guard let recording else { return false }
            func matches<T: Hashable>(_ required: T?, _ excluded: Set<T>, _ actual: T?) -> Bool {
                guard required != nil || !excluded.isEmpty else { return true }
                guard let actual else { return false }
                return (required == nil || required == actual) && !excluded.contains(actual)
            }
            guard matches(bpm, excluded.tempos, recording.bpm),
                  matches(seconds, excluded.lengths, recording.seconds),
                  matches(meter, excluded.meters, recording.meter),
                  matches(key, excluded.keys, recording.key),
                  !fullEnding || recording.fullEnding else { return false }
            if instrumental { return language == nil }
            if form != .init() {
                if let count = form.chorus, recording.chorusCount != (count == .once ? 1 : 2) { return false }
                if form.instrumentalTail, recording.instrumentalOutro != true { return false }
                if form.outro == .omit, recording.instrumentalOutro != false { return false }
            }
            return matches(language, excluded.languages, recording.language)
        }

        static func permits(_ requested: Direction.DrumPart, on recording: Recording?,
                            traits: Set<MusicTrait>) -> Bool {
            switch requested {
            case .off:
                guard recording?.sectionDrums != true, !traits.contains(.drums) else { return false }
                return recording?.drumPart == nil || recording?.drumPart == .off
            case .soft, .steady:
                return recording?.drumPart == requested
            case .clear:
                if let actual = recording?.drumPart { return actual == .clear }
                return traits.contains(.drums) && !traits.contains(.restrainedRhythm)
            }
        }

        mutating func overlay(_ d: Direction, instrumental: Bool = false) {
            func merge<T: Hashable>(_ old: inout T?, _ denied: inout Set<T>, _ value: T?, _ veto: Set<T>) {
                denied.formUnion(veto)
                if let oldValue = old, denied.contains(oldValue) { old = nil }
                if let value { old = value; denied.remove(value) }
            }
            if d.feel != nil { bpm = nil }
            if let seconds, d.excluded.lengths.contains(seconds) { fullEnding = false }
            merge(&bpm, &excluded.tempos, d.targetBPM, d.excluded.tempos)
            merge(&meter, &excluded.meters, d.meter, d.excluded.meters)
            merge(&key, &excluded.keys, d.keyscale, d.excluded.keys)
            merge(&seconds, &excluded.lengths, d.targetSeconds, d.excluded.lengths)
            merge(&language, &excluded.languages, d.vocalLanguage, d.excluded.languages)
            vocalForm.overlay(d.vocalForm)
            if d.fullEnding { fullEnding = true }
            if Direction.requestsBand(d.request) { intensity = d.intensity }
            else if let value = d.intensity { intensity = value }
            if instrumental { language = nil }
        }

        func applying(to input: Direction) -> Direction {
            var merged = self
            merged.overlay(input)
            var result = input
            result.targetBPM = merged.bpm
            result.meter = merged.meter
            result.keyscale = merged.key
            result.targetSeconds = merged.seconds
            result.fullEnding = merged.fullEnding
            if input.intensity == nil && input.request.isEmpty { result.intensity = merged.intensity }
            result.vocalLanguage = merged.language
            result.vocalForm = merged.vocalForm
            result.excluded = merged.excluded
            return result
        }
    }

    struct Note: Identifiable, Codable {
        let id: UUID
        let date: Date
        let text: String
        let traits: Set<MusicTrait>
        // Optional for older version 1 journals. Recomputed from the original
        // words on load, never inferred from a play count.
        let declared: Bool?
        // Derived in memory from the same confirmed words as the positive tags.
        // No journal migration or second copy of the user's instruction.
        private(set) var excluded = Set<MusicTrait>()
        private(set) var permitted = Set<MusicTrait>()
        private(set) var permittedColor: Piece.BandColor?
        private(set) var retained = Set<MusicTrait>()
        private var explicitArrangement: Arrangement?
        fileprivate var instrumentRole: InstrumentRole?
        fileprivate var inheritedArrangement: Arrangement?
        var arrangement: Arrangement? { inheritedArrangement ?? explicitArrangement }
        var rankedTraits: Set<MusicTrait> {
            guard let inheritedArrangement else { return traits }
            // A pianist taking over accompaniment stays in the background.
            let other = traits.filter { $0.group != "piano" && $0.group != "instrument" }
            return other.union(inheritedArrangement.traits)
        }
        // Rebuilt from confirmed, permanent instructions. Never invent a
        // permanent veto from a request to replace one particular player.
        private(set) var replacements = [InstrumentReplacement]()
        private(set) var sectionChanges = [Direction.SectionReplacement]()
        private(set) var musicalEdits = [ACEControls.Edit]()
        private(set) var drums: Direction.DrumPart?
        private(set) var drumPaceOnly = false
        private(set) var bandColor: Piece.BandColor?
        private(set) var excludedColors = Set<Piece.BandColor>()
        fileprivate var settings = Direction()
        fileprivate var resetLength = false
        fileprivate var resetTempo = false
        fileprivate var resetIntensity = false
        // "Don't let the guitar lead" leaves it available as accompaniment.
        private(set) var excludedLeads = Set<Arrangement.Part>()
        private(set) var excludedBackings = Set<Arrangement.Part>()
        private enum CodingKeys: String, CodingKey { case id, date, text, traits, declared }

        init(id: UUID, date: Date, text: String, instruction: MusicInstruction) {
            self.id = id
            self.date = date
            self.text = text
            // Reopening a legacy journal must not turn a defective take
            // (or its associated edit) into a vote for any instrument.
            if MusicInstruction.recordingTurn(text) != nil {
                traits = []
                declared = nil
                return
            }
            permitted = MusicInstruction.permissions(text)
            permittedColor = MusicInstruction.bandPermission(text)
            if !permitted.isEmpty || permittedColor != nil {
                // Lifting a veto neither votes for the part nor replaces an
                // earlier preference. Keep the event so it can be undone.
                traits = []
                declared = true
                return
            }
            // An unqualified reset releases just this control. Other ordinary
            // edits and statements limited to this session make no declaration.
            if instruction.scope == .automatic, let reset = Direction.VocalForm.parse(instruction.preferenceText),
               reset.resolved == .init() {
                settings.vocalForm = reset
                traits = []
                declared = true
                return
            }
            var parsed = MusicTrait.preferences(instruction)
            if instruction.scope == .preference {
                var leads = Set<Arrangement.Part>()
                var backings = Set<Arrangement.Part>()
                let clauses = InstrumentReplacement.joined(MusicInstruction.clauses(instruction.preferenceText,
                    separatedBy: CharacterSet(charactersIn: "，,。;；！!\n")).flatMap(Direction.splitSingerForm))
                sectionChanges = clauses.compactMap(Direction.SectionReplacement.init).filter { !$0.cancelled }
                musicalEdits = clauses.compactMap(ACEControls.parse).filter(\.musical)
                let parts = MusicTrait.globalClauses(in: clauses.joined(separator: "，"))
                    .components(separatedBy: CharacterSet(charactersIn: "，,。;；！!\n"))
                var kept = [String]()
                for fragment in parts {
                    let line = fragment.trimmingCharacters(in: .whitespaces).lowercased()
                    if let edit = InstrumentReplacement(line), !edit.cancelled { replacements.append(edit) }
                    if let part = MusicTrait.keptPart(line) {
                        retained.formUnion(MusicTrait.fromNote(part))
                        kept.append(fragment)
                        continue
                    }
                    if let prefix = ["不要", "别", "不用", "去掉", "取消", "不想听", "no ", "avoid "].first(where: line.hasPrefix) {
                        let subject = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                        if let name = Direction.roleInstrument(in: subject, lead: true), let part = Arrangement.Part(name) {
                            leads.insert(part)
                            continue
                        }
                        if let name = Direction.roleInstrument(in: subject, lead: false), let part = Arrangement.Part(name) {
                            backings.insert(part)
                            continue
                        }
                    }
                    if !leads.isEmpty, let name = Direction.roleInstrument(in: line, lead: true),
                       let part = Arrangement.Part(name) { leads.remove(part) }
                    if !backings.isEmpty, let name = Direction.roleInstrument(in: line, lead: false),
                       let part = Arrangement.Part(name) { backings.remove(part) }
                    kept.append(fragment)
                }
                excludedLeads = leads
                excludedBackings = backings
                let global = kept.joined(separator: "，")
                if kept.count != parts.count { parsed = MusicTrait.preferences(MusicInstruction("记住" + global)) }
                let direction = Direction().adjustFlash(global)
                let lengths = Direction.lengthEdits(in: global)
                resetLength = lengths.contains(.automatic)
                resetTempo = kept.contains { ["恢复默认速度", "恢复速度", "正常速度", "速度恢复默认", "reset tempo"].contains($0.lowercased()) }
                settings = direction
                resetIntensity = direction.intensity == nil && kept.contains(Direction.normalIntensity)
                bandColor = Piece.namedBandColor(in: direction.request)
                excludedColors = Piece.BandColor.vetoes(in: direction.request)
                // A declared fusion is one choice. The caption can still
                // describe each constituent style to the composer.
                if let bandColor, let companion = bandColor.companion, parsed.traits.contains(bandColor.family) {
                    parsed.traits.remove(companion)
                }
                drums = direction.drumPart
                drumPaceOnly = clauses.contains(where: Direction.DrumPart.paceOnly)
                if let drums {
                    parsed.traits.subtract([.drums, .restrainedRhythm])
                    parsed.traits.formUnion(drums.traits)
                    if drums == .off { parsed.excluded.insert(.drums) }
                    else { parsed.excluded.remove(.drums) }
                }
                // "Chorus" and "outro" are normally local passage markers.
                // Parse only complete form edits before the global cue filter.
                for clause in clauses {
                    if let edit = Direction.VocalForm.parse(clause) { settings.vocalForm.overlay(edit) }
                }
                settings.request = ""
                settings.ace = ACEControls()
                if Direction.relativeTempo(global) { settings.targetBPM = nil; settings.feel = nil }
                if lengths.contains(where: { if case .offset = $0 { return true }; return false }) {
                    settings.targetSeconds = nil
                }
                if let roles = ListeningMemory.arrangement(in: direction), roles.traits.isSubset(of: parsed.traits) {
                    explicitArrangement = roles
                } else if let role = InstrumentRole(direction), parsed.traits.contains(role.trait) {
                    instrumentRole = role
                }
            }
            traits = parsed.traits
            excluded = parsed.excluded
            declared = instruction.scope == .preference ? true : nil
        }
    }
    struct Insight: Identifiable {
        let trait: MusicTrait
        let evidence: String
        let established: Bool
        var declared = false
        var title: String { trait.title }
        var id: String { trait.rawValue }
    }
    enum Signal: String, Codable { case replay, finished, skipped }
    // Match the 23:00–05:00 night period in timePattern. Use local calendar
    // arithmetic so the boundary stays at 05:00 on short and long DST days.
    static func listeningDay(_ date: Date, calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: date)
        guard calendar.component(.hour, from: date) < 5 else { return day }
        return calendar.date(byAdding: .day, value: -1, to: day) ?? day
    }
    private struct DailySignal: Hashable {
        let day: Date
        let key: String
        let signal: Signal
    }
    enum BandCorrection: Hashable {
        case color(Piece.BandColor)
        case performance(Piece.BandStyle)

        // Re-evaluating a recipe can also pick up unrelated listening history.
        // Only act on a transition into or out of the guess the user touched.
        func affects(_ before: Direction, _ after: Direction) -> Bool {
            func matches(_ value: Direction) -> Bool {
                let color = Piece.namedBandColor(in: value.request)
                switch self {
                case .color(let expected): return color == expected
                case .performance(let style):
                    return value.intensity == style.intensity && color == style.color &&
                        MusicTrait.band(in: MusicTrait.learnable(from: value.request)) == style.family
                }
            }
            return before != after && matches(before) != matches(after)
        }
    }
    enum Change {
        case enabled, clear, forget(UUID), correction, recordingRules, languageLearning, tempoLearning
        case bandLearning(BandCorrection)
    }

    struct ExcludedRecording: Identifiable, Codable {
        let key: String
        let title: String
        let date: Date
        var id: String { key }
    }
    fileprivate struct PriorTempo: Codable {
        let bpm: Int
        let date: Date
        let order: Int?
    }

    fileprivate struct Fact: Codable {
        let key: String
        let traits: Set<MusicTrait>
        let date: Date
        var signal: Signal?
        // Break ties between a like and a play stamped at the same instant.
        // Existing journals have dates only.
        var order: Int?
        // Snapshot the known recipe when feedback occurs. The opening
        // catalog rotates independently and does not include custom takes.
        var arrangement: Arrangement?
        // Optional for v1 journals. This does not participate in learning.
        var plannedBacking: Set<InstrumentPart>?
        // Absent on legacy audio and whenever the actual sampling choice is
        // unknown. Never reconstruct a value from a title or the next prompt.
        var preset: ACEControls.Preset?
        var recording: SongSettings.Recording?
        // Snapshot the language at the time of a deliberate choice. Never
        // backfill a historic vote from a newer entry in the rolling cache.
        var chosenLanguage: Direction.VocalLanguage?
        // BPM of this specific local request, captured when the action
        // happens. A new catalog entry must not rewrite past evidence.
        var chosenBPM: Int?
        // Store only the submitted, unambiguous part at the time of
        // the action. Never reclassify an old vote from a newer catalog.
        var chosenRole: InstrumentRole?
        // A named fusion is one choice. Keep both actual tags for filters
        // without also casting an independent vote for folk, jazz etc.
        var chosenBand: Piece.BandStyle?
        var feedbackTraits: Set<MusicTrait> {
            guard let companion = chosenBand?.color?.companion else { return traits }
            return traits.subtracting([companion])
        }
        // Same-day visits share a row. Updating another dimension during
        // a pause must not erase a tempo vote or move its expiry forward.
        var priorTempo: PriorTempo?

        func newer(than other: Fact?) -> Bool {
            guard let other else { return true }
            return date == other.date ? (order ?? 0) > (other.order ?? 0) : date > other.date
        }
    }
    private struct Journal: Codable {
        var version = 1
        var enabled = true
        var notes: [Note] = []
        var likes: [String: Fact] = [:]
        var behavior: [Fact] = []
        // Optional for existing v1 files. A correction changes how we use
        // evidence, never the facts attached to an actual recording.
        var correctedTraits: Set<MusicTrait>?
        var correctedArrangements: [Arrangement]?
        var correctedInstrumentRoles: [InstrumentRole]?
        var correctedBandColors: [Piece.BandColor]?
        var correctedPerformances: [Piece.BandStyle]?
        // Independent of listening evidence and the rotating audio catalog.
        var excludedRecordings: [ExcludedRecording]?
        var ignoreTimeOfDay: Bool?
        var ignorePresets: Bool?
        var ignoreLanguage: Bool?
        var ignoreTempo: Bool?
        // A listener may dismiss today's extra emphasis without retracting
        // any heart or replay. Old journals have no dismissal boundary.
        var focusThroughOrder: Int?
        // Only structured metadata for the opening cache. Preparing a recording
        // has no preference weight, even if it survives several sessions.
        var catalog: [Fact] = []

        // Confirmed words are the authority for an instruction. Reinterpret the
        // bounded list when learning is active, without rewriting the file on
        // launch or changing the tags attached to an actual past recording.
        mutating func refreshNoteTraits() {
            notes = notes.map { note in
                // Older players sometimes stored "记住我喜欢男声，今天爵士"
                // verbatim. Retain the original ID and date for forgetting,
                // but never replay or vote for the temporary half.
                let parsed = MusicInstruction(note.text)
                if let saved = parsed.mixed?.preference {
                    return Note(id: note.id, date: note.date, text: saved, instruction: MusicInstruction(saved))
                }
                // An old, wholly temporary entry stays removable by the
                // listener. Its reinterpreted traits carry no evidence.
                return Note(id: note.id, date: note.date, text: note.text, instruction: parsed)
            }
            resolveReplacements()
        }

        // Rebuild only from surviving declarations, oldest first. Never
        // promote a transient/learned duet to a permanent one. Forgetting
        // either the original or the correction must remove its influence.
        mutating func resolveReplacements() {
            guard notes.contains(where: { !$0.replacements.isEmpty }) else { return }
            var prior: Arrangement?
            for index in notes.indices.reversed() where notes[index].declared == true {
                let note = notes[index]
                if !note.replacements.isEmpty {
                    var pair = prior
                    for change in note.replacements { pair = pair?.replacing(change) }
                    notes[index].inheritedArrangement = pair
                }
                if let roles = notes[index].arrangement { prior = roles }
                else if note.traits.union(note.excluded).contains(where: { $0.group == "piano" ||
                    ($0.group == "instrument" && $0 != .drums) })
                    || !note.excludedLeads.isEmpty || !note.excludedBackings.isEmpty {
                    prior = nil
                }
            }
        }
    }
    private struct Evidence {
        var score = 0.0
        var days = Set<Date>()
        var noteDays = Set<Date>()
        var likes = 0, replays = 0, skips = 0, completions = 0
        var last = Date.distantPast
        var inferred = false
        var declaration: Int?
        var skipDiscount = 0.0
        var latestLike: Fact?
        var latestChoice: Fact?
        var latestRole: Fact?
        var inCurrentFocus = false
        var deliberate: Bool { likes + replays > 0 || !noteDays.isEmpty }
        var usable: Bool { declaration != nil || (score >= 0.9 && (inferred || likes + replays > 0 || noteDays.count >= 2)) }
        func insight(_ trait: MusicTrait) -> Insight {
            if declaration != nil {
                return Insight(trait: trait, evidence: "你明确说过", established: true, declared: true)
            }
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
        var skipsSincePositive = 0
        var skipWeight = 0.0
        var reachedPositive = false
        var recentFinished = 0.0, recentSkipped = 0.0
        var commonToSkips: Set<MusicTrait>?

        mutating func countSkip(_ traits: Set<MusicTrait>, weight: Double) {
            skipsSincePositive += 1
            skipWeight += weight
            commonToSkips = commonToSkips?.intersection(traits) ?? traits
        }

        mutating func add(_ signal: Signal, date: Date, day: Date, weight: Double, recent: Double,
                          afterLike: Bool = true, traits: Set<MusicTrait> = []) {
            // The pass is newest first. Only distinct skipped recordings after
            // the last matching like, completion or intentional replay count.
            if recent > 0 && !reachedPositive {
                if signal != .skipped || !afterLike { reachedPositive = true }
                else { countSkip(traits, weight: recent) }
            }
            if signal == .finished {
                finished += weight
                finishedDays.insert(day)
                latestFinish = max(latestFinish, date)
                recentFinished += recent
            } else if signal == .skipped {
                skipped += weight
                skippedDays.insert(day)
                recentSkipped += recent
            }
        }

        func distinguishesSkips(relativeTo all: ListeningSample) -> Bool {
            guard all.recentSkipped > 0 else { return false }
            let positiveShare = all.recentFinished > 0 ? recentFinished / all.recentFinished : 0
            return recentSkipped / all.recentSkipped > positiveShare + 0.000001
        }

        func apply(to entry: inout Evidence, relativeTo all: ListeningSample, explainedBy: Set<MusicTrait>,
                   allowSkipDiscount: Bool) {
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
            // Change the current recommendation, never the durable profile.
            // Shared traits are ambiguous. If the current rotation only offers
            // a usual favorite, require a third skip before taking a break.
            // If all three skipped songs also have a distinguishing feature,
            // spare the traits they share with songs the listener finished.
            let ambiguous = commonToSkips?.isDisjoint(with: explainedBy) == true
            if allowSkipDiscount, entry.declaration == nil, skipsSincePositive >= 2,
               distinguishesSkips(relativeTo: all) || (entry.usable && skipsSincePositive >= 3 && ambiguous) {
                entry.skipDiscount = min(1.0, skipWeight * 0.35)
            }
        }
    }

    @Published private var journal = Journal() {
        didSet { languageCache = nil; tempoCache = nil; roleCache = nil; bandCache = nil; performanceCache = nil }
    }
    @Published private(set) var saveError: String?
    let changes = PassthroughSubject<Change, Never>()
    let library: FavoriteLibrary
    let recentRoot: URL
    private let file: URL
    private let now: () -> Date
    private var readFailed = false
    // An unfinished live take has no recording identity. Keep only transient
    // structured tags, never fabricate a history key or a durable skip vote.
    private struct PreviewSkip {
        let id: UUID
        let date: Date
        let traits: Set<MusicTrait>
        let afterOrder: Int
    }
    private var previewSkips: [PreviewSkip] = []
    // Only Deck holds the immediately preceding visit. No undo handles,
    // raw comments or private recordings enter the on-disk journal.
    struct VisitReceipt {
        fileprivate let epoch: UUID
        fileprivate let preview: UUID?
        fileprivate let vote: Fact?
        fileprivate let displaced: (index: Int, fact: Fact)?
        fileprivate let presetEpoch: UUID
        fileprivate let languageEpoch: UUID
        fileprivate let tempoEpoch: UUID
    }
    private var visitEpoch = UUID()
    private var presetEpoch = UUID()
    private var languageEpoch = UUID()
    private var tempoEpoch = UUID()

    @discardableResult func skipPreview(traits: Set<MusicTrait>) -> VisitReceipt? {
        guard enabled, !traits.isEmpty else { return nil }
        let id = UUID()
        let skip = PreviewSkip(id: id, date: now(), traits: traits, afterOrder: lastFeedbackOrder)
        previewSkips = [skip] + previewSkips.prefix(7)
        return VisitReceipt(epoch: visitEpoch, preview: id, vote: nil, displaced: nil, presetEpoch: presetEpoch,
                            languageEpoch: languageEpoch, tempoEpoch: tempoEpoch)
    }

    func clearPreviewSkips() { previewSkips.removeAll() }

    var enabled: Bool { journal.enabled }
    var notes: [Note] { journal.notes }
    var excludedRecordings: [ExcludedRecording] { enabled ? journal.excludedRecordings ?? [] : [] }
    var excludedRecordingKeys: Set<String> { Set(excludedRecordings.map(\.key)) }

    func excludeRecording(key: String, title: String) {
        guard enabled, !readFailed, key.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              !excludedRecordingKeys.contains(key) else { return }
        journal.excludedRecordings = [ExcludedRecording(key: key, title: String(title.prefix(100)), date: now())] +
            excludedRecordings
        save()
        changes.send(.recordingRules)
    }

    func allowRecording(_ key: String) {
        guard enabled, !readFailed, journal.excludedRecordings?.contains(where: { $0.key == key }) == true else { return }
        journal.excludedRecordings?.removeAll { $0.key == key }
        if journal.excludedRecordings?.isEmpty == true { journal.excludedRecordings = nil }
        save()
        changes.send(.recordingRules)
    }
    var likedCount: Int { journal.likes.count }
    // A full recording may not fit in RecentLibrary. Use only actual listening
    // events to avoid an immediate repeat, never a prepared take or a heart.
    var recentlyHeardKeys: Set<String> {
        guard enabled else { return [] }
        return heardKeys(at: now())
    }

    private func heardKeys(at instant: Date) -> Set<String> {
        let cutoff = instant.addingTimeInterval(-7 * 86400)
        return Set(journal.behavior.compactMap { fact in
            guard fact.signal != nil, fact.date > cutoff, fact.date <= instant else { return nil }
            return fact.key
        })
    }
    var correctedTraits: Set<MusicTrait> { journal.correctedTraits ?? [] }
    var usesTimeOfDay: Bool { journal.ignoreTimeOfDay != true }

    func setUsesTimeOfDay(_ flag: Bool) {
        guard enabled, !readFailed, flag != usesTimeOfDay else { return }
        journal.ignoreTimeOfDay = flag ? nil : true
        save()
        changes.send(.correction)
    }
    var correctedArrangements: [Arrangement] { journal.correctedArrangements ?? [] }
    var correctedInstrumentRoles: [InstrumentRole] { journal.correctedInstrumentRoles ?? [] }
    var correctedBandColors: [Piece.BandColor] { journal.correctedBandColors ?? [] }
    var correctedPerformances: [Piece.BandStyle] { journal.correctedPerformances ?? [] }

    // Correcting a pairing rejects an inference. An explicit declaration can
    // still ask for that exact arrangement. Forgetting the declaration should
    // reinstate the correction, so leave the journal unchanged.
    func rejectedArrangements(unlessDeclared declared: Arrangement?) -> Set<Arrangement> {
        var rejected = Set(correctedArrangements)
        if let declared { rejected.remove(declared) }
        return rejected
    }
    var hasMemory: Bool {
        !notes.isEmpty || !journal.likes.isEmpty || !journal.behavior.isEmpty ||
            !correctedTraits.isEmpty || !correctedArrangements.isEmpty || !correctedInstrumentRoles.isEmpty ||
            !correctedBandColors.isEmpty || !correctedPerformances.isEmpty || journal.excludedRecordings?.isEmpty == false
    }

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Suiting"), now: @escaping () -> Date = Date.init) {
        file = root.appending(path: "Listening/memory.json")
        recentRoot = root.appending(path: "Recent", directoryHint: .isDirectory)
        library = FavoriteLibrary(root: root.appending(path: "Favorites", directoryHint: .isDirectory))
        self.now = now
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            var loaded = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
            guard loaded.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            if loaded.enabled { loaded.refreshNoteTraits() }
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
        visitEpoch = UUID()
        clearPreviewSkips()
        journal.enabled = flag
        if flag { journal.refreshNoteTraits() }
        save()
        changes.send(.enabled)
    }

    func setCorrected(_ corrected: Bool, trait: MusicTrait) {
        var traits = correctedTraits
        guard !readFailed, traits.contains(trait) != corrected else { return }
        if corrected { traits.insert(trait) } else { traits.remove(trait) }
        journal.correctedTraits = traits.isEmpty ? nil : traits
        save()
        changes.send(.correction)
    }

    func setCorrected(_ corrected: Bool, arrangement: Arrangement) {
        var pairs = correctedArrangements
        guard !readFailed, pairs.contains(arrangement) != corrected else { return }
        if corrected { pairs.append(arrangement) } else { pairs.removeAll { $0 == arrangement } }
        journal.correctedArrangements = pairs.isEmpty ? nil : pairs
        save()
        changes.send(.correction)
    }

    func setCorrected(_ corrected: Bool, instrumentRole: InstrumentRole) {
        var roles = correctedInstrumentRoles
        guard enabled, !readFailed, roles.contains(instrumentRole) != corrected else { return }
        if corrected { roles.append(instrumentRole) } else { roles.removeAll { $0 == instrumentRole } }
        journal.correctedInstrumentRoles = roles.isEmpty ? nil : roles
        save()
        changes.send(.correction)
    }

    func setCorrected(_ corrected: Bool, performance style: Piece.BandStyle) {
        var ignored = correctedPerformances
        guard enabled, !readFailed, style.intensity != nil, ignored.contains(style) != corrected else { return }
        if corrected { ignored.append(style) } else { ignored.removeAll { $0 == style } }
        journal.correctedPerformances = ignored.isEmpty ? nil : ignored
        save()
        changes.send(.bandLearning(.performance(style)))
    }

    func setCorrected(_ corrected: Bool, bandColor: Piece.BandColor) {
        var colors = correctedBandColors
        guard enabled, !readFailed, bandColor != .blend, colors.contains(bandColor) != corrected else { return }
        if corrected { colors.append(bandColor) } else { colors.removeAll { $0 == bandColor } }
        journal.correctedBandColors = colors.isEmpty ? nil : colors
        save()
        changes.send(.bandLearning(.color(bandColor)))
    }

    func clear() {
        guard !readFailed else { return }
        visitEpoch = UUID()
        clearPreviewSkips()
        let choice = enabled
        journal = Journal(enabled: choice, ignoreTimeOfDay: journal.ignoreTimeOfDay,
                          ignorePresets: journal.ignorePresets, ignoreLanguage: journal.ignoreLanguage,
                          ignoreTempo: journal.ignoreTempo)
        save()
        changes.send(.clear)
    }

    func forget(_ id: UUID) {
        guard notes.contains(where: { $0.id == id }) else { return }
        clearPreviewSkips()
        journal.notes.removeAll { $0.id == id }
        journal.resolveReplacements()
        save()
        changes.send(.forget(id))
    }

    @discardableResult func addNote(_ input: String) -> UUID? {
        guard input.count <= MusicInstruction.limit, !MusicInstruction.cancelsSingleTrack(input),
              MusicInstruction.singleTrack(input) == nil, MusicInstruction.recordingTurn(input) == nil else { return nil }
        if MusicInstruction.pausesMemory(input) {
            setEnabled(false)
            return nil
        }
        if MusicInstruction.resumesMemory(input) {
            setEnabled(true)
            return nil
        }
        if MusicInstruction.clearsMemory(input) {
            clear()
            return nil
        }
        if MusicInstruction.forgetsLatest(input) {
            guard let latest = journal.notes.first else { return nil }
            forget(latest.id)
            return nil
        }
        if let split = MusicInstruction(input).mixed { return addNote(split.preference) }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = MusicInstruction(text)
        guard enabled, instruction.scope != .session, !instruction.text.isEmpty, instruction.lyricEdit == nil,
              instruction.recordingRule == nil, instruction.styleChange?.action != .avoidPlaying else { return nil }
        let value = Note(id: UUID(), date: now(), text: text, instruction: instruction)
        if let color = value.permittedColor {
            guard excludedBandColors.contains(color) else { return nil }
        } else if value.permitted.isEmpty {
            guard value.resetLength || value.resetTempo || value.resetIntensity || !value.musicalEdits.isEmpty ||
                Direction().adjustFlash(text) != Direction() else { return nil }
        } else if value.permitted.isDisjoint(with: excludedTraits) { return nil }
        journal.notes = [value] + journal.notes.prefix(79)
        journal.resolveReplacements()
        save()
        if !value.permitted.isEmpty || value.permittedColor != nil { changes.send(.correction) }
        return value.id
    }

    // Keep a high-water mark in this player even when correcting a visit
    // removes the newest journal row. Two taps can share one clock instant.
    private var issuedFeedbackOrder = 0
    private var lastFeedbackOrder: Int {
        max(issuedFeedbackOrder, journal.focusThroughOrder ?? 0,
            journal.behavior.first?.order ?? 0, journal.likes.values.compactMap(\.order).max() ?? 0)
    }

    private func nextFeedbackOrder() -> Int {
        issuedFeedbackOrder = lastFeedbackOrder &+ 1
        return issuedFeedbackOrder
    }

    // A clock rollback never removes a heart or its audio. Only use the
    // heart as recommendation evidence once its timestamp has arrived.
    private func activeLike(for key: String, at instant: Date) -> Fact? {
        guard let like = journal.likes[key], like.date <= instant else { return nil }
        return like
    }

    private func isRecentChoice(_ fact: Fact, at instant: Date) -> Bool {
        if let boundary = journal.focusThroughOrder, (fact.order ?? 0) <= boundary { return false }
        return fact.date <= instant && instant.timeIntervalSince(fact.date) < 6 * 3600
    }

    private func knownRoles(_ roles: Arrangement?, key: String, traits: Set<MusicTrait>) -> Arrangement? {
        guard let pair = roles ?? arrangement(for: key), pair.traits.isSubset(of: traits) else { return nil }
        return pair
    }

    func knownInstrumentRole(for key: String) -> InstrumentRole? {
        guard enabled, !key.hasPrefix("suno:") else { return nil }
        if let entry = journal.catalog.first(where: { $0.key == key }) { return entry.recording?.instrumentRole }
        return journal.likes[key]?.chosenRole ?? journal.behavior.first { $0.key == key && $0.chosenRole != nil }?.chosenRole
    }

    private func roleForVote(_ supplied: InstrumentRole?, key: String, traits: Set<MusicTrait>,
                             arrangement: Arrangement?) -> InstrumentRole? {
        guard !key.hasPrefix("suno:"), arrangement == nil,
              let role = supplied ?? cachedControls(for: key)?.instrumentRole,
              traits.contains(role.trait) else { return nil }
        return role
    }

    func plannedBacking(for key: String) -> Set<InstrumentPart> {
        guard enabled else { return [] }
        if let entry = journal.catalog.first(where: { $0.key == key }) { return entry.plannedBacking ?? [] }
        if let entry = journal.likes[key] { return entry.plannedBacking ?? [] }
        return journal.behavior.first(where: { $0.key == key })?.plannedBacking ?? []
    }

    private func backingSnapshot(_ parts: Set<InstrumentPart>?, key: String) -> Set<InstrumentPart>? {
        let snapshot = parts ?? plannedBacking(for: key)
        return snapshot.isEmpty ? nil : snapshot
    }

    var learnsPresets: Bool { enabled && journal.ignorePresets != true }

    struct TempoInsight: Equatable {
        let bpm: Int
        let recordings: Int
        let days: Int

        static func distance(_ bpm: Int?, from center: Int) -> Int {
            guard let bpm, (40...200).contains(bpm) else { return 5 }
            return min(5, abs(bpm - center))
        }

        // Leave the discovery slot untouched. Vary the neighbouring
        // tempos without drifting further away on successive rotations.
        func suggestion(at index: Int) -> Int? {
            guard index >= 0, index % 5 != 4 else { return nil }
            let step = [0, -2, 2, 1][index % 5] * ((index / 5).isMultiple(of: 2) ? 1 : -1)
            return min(200, max(40, bpm + step))
        }
    }
    private var tempoCache: (date: Date, expires: Date, value: TempoInsight?, resting: Bool)?
    var restingTempo: Bool {
        guard learnsTempo else { return false }
        _ = inferredTempo
        return tempoCache?.resting == true
    }
    var learnsTempo: Bool { enabled && journal.ignoreTempo != true }
    var hasTempoEvidence: Bool {
        enabled && (journal.likes.values.contains { $0.chosenBPM != nil } ||
                    journal.behavior.contains { $0.chosenBPM != nil || $0.priorTempo != nil })
    }
    func setLearnsTempo(_ flag: Bool) {
        guard enabled, !readFailed, flag != learnsTempo else { return }
        journal.ignoreTempo = flag ? nil : true
        save()
        changes.send(.tempoLearning)
    }
    func resetTempoEvidence() {
        guard enabled, !readFailed else { return }
        tempoEpoch = UUID()
        var copy = journal
        for key in copy.likes.keys { copy.likes[key]?.chosenBPM = nil }
        for i in copy.behavior.indices {
            copy.behavior[i].chosenBPM = nil
            copy.behavior[i].priorTempo = nil
        }
        journal = copy
        save()
        changes.send(.tempoLearning)
    }

    private func tempoForVote(_ value: Int?, key: String) -> Int? {
        guard learnsTempo, !key.hasPrefix("suno:"),
              let bpm = value ?? cachedControls(for: key)?.bpm, (40...200).contains(bpm) else { return nil }
        return bpm
    }

    func knownBPM(for key: String) -> Int? {
        guard enabled, !key.hasPrefix("suno:") else { return nil }
        if let bpm = cachedControls(for: key)?.bpm ?? journal.likes[key]?.chosenBPM { return bpm }
        let event = journal.behavior.first { $0.key == key && ($0.chosenBPM != nil || $0.priorTempo != nil) }
        return event?.chosenBPM ?? event?.priorTempo?.bpm
    }

    var inferredTempo: TempoInsight? {
        guard learnsTempo else { return nil }
        let instant = now()
        if let cache = tempoCache, cache.date <= instant, instant < cache.expires { return cache.value }
        var expires = Date.distantFuture
        var votes = [String: Fact]()
        var skips = [Fact]()
        let blocked = excludedRecordingKeys
        func consider(_ original: Fact) {
            let fact = original.priorTempo.map { prior in
                Fact(key: original.key, traits: original.traits, date: prior.date,
                     signal: original.signal, order: prior.order, chosenBPM: prior.bpm)
            } ?? original
            guard let bpm = fact.chosenBPM, (40...200).contains(bpm), !fact.key.hasPrefix("suno:"),
                  !blocked.contains(fact.key), fact.signal != .finished else { return }
            if fact.date > instant { expires = min(expires, fact.date); return }
            let end = fact.date.addingTimeInterval(fact.signal == .skipped ? 86_400 : 30 * 86_400)
            guard end > instant else { return }
            expires = min(expires, end)
            if fact.signal == .skipped { skips.append(fact) }
            else if fact.newer(than: votes[fact.key]) { votes[fact.key] = fact }
        }
        for fact in journal.likes.values { consider(fact) }
        for fact in journal.behavior where fact.signal == .replay || fact.signal == .skipped { consider(fact) }
        // An average of two unrelated speeds can describe a tempo that
        // nobody picked. Require a clear cluster around the median itself.
        var result: TempoInsight?
        var resting = false
        let values = votes.values.compactMap(\.chosenBPM).sorted()
        if values.count >= 3 {
            let center = (values[(values.count - 1) / 2] + values[values.count / 2] + 1) / 2
            let cluster = votes.values.filter { abs(($0.chosenBPM ?? 0) - center) <= 4 }
            let days = Set(cluster.map { Self.listeningDay($0.date, calendar: .current) })
            let latest = cluster.max { $1.newer(than: $0) }
            let interrupted = Set(skips.compactMap { fact -> String? in
                guard abs((fact.chosenBPM ?? 0) - center) <= 4, fact.newer(than: latest) else { return nil }
                return fact.key
            })
            let tempoTrait: MusicTrait? = center <= 72 ? .calm : center >= 96 ? .brisk : nil
            if cluster.count >= 3, cluster.count * 3 >= values.count * 2, days.count >= 2,
               !correctedTraits.contains(where: { $0 == tempoTrait }) {
                resting = interrupted.count >= 2
                if !resting { result = TempoInsight(bpm: center, recordings: cluster.count, days: days.count) }
            }
        }
        tempoCache = (instant, expires, result, resting)
        return result
    }

    struct LanguageInsight: Equatable {
        let language: Direction.VocalLanguage
        let recordings: Int
        let days: Int
    }
    private var languageCache: (date: Date, expires: Date, value: LanguageInsight?)?
    var learnsLanguage: Bool { enabled && journal.ignoreLanguage != true }
    var hasLanguageEvidence: Bool {
        enabled && (journal.likes.values.contains { $0.chosenLanguage != nil } ||
                    journal.behavior.contains { $0.chosenLanguage != nil })
    }

    func setLearnsLanguage(_ flag: Bool) {
        guard enabled, !readFailed, flag != learnsLanguage else { return }
        journal.ignoreLanguage = flag ? nil : true
        save()
        changes.send(.languageLearning)
    }

    func resetLanguageEvidence() {
        guard enabled, !readFailed else { return }
        languageEpoch = UUID()
        var copy = journal
        for key in copy.likes.keys { copy.likes[key]?.chosenLanguage = nil }
        for i in copy.behavior.indices { copy.behavior[i].chosenLanguage = nil }
        journal = copy
        save()
        changes.send(.languageLearning)
    }

    nonisolated private static func singleSinger(_ traits: Set<MusicTrait>) -> Bool {
        let voices = traits.filter { $0.group == "voice" }
        return voices.count == 1 && !voices.contains(.instrumental)
    }

    private func languageForVote(_ value: Direction.VocalLanguage?, key: String,
                                 traits: Set<MusicTrait>) -> Direction.VocalLanguage? {
        guard learnsLanguage, !key.hasPrefix("suno:"), Self.singleSinger(traits) else { return nil }
        return value ?? cachedControls(for: key)?.language
    }

    func knownLanguage(for key: String) -> Direction.VocalLanguage? {
        guard enabled, !key.hasPrefix("suno:") else { return nil }
        return cachedControls(for: key)?.language ?? journal.likes[key]?.chosenLanguage ??
            journal.behavior.first(where: { $0.key == key && $0.chosenLanguage != nil })?.chosenLanguage
    }

    // Likes and deliberate replays give each recording at most one vote.
    // Autoplay, a short preview or leaving before the singer enters gives
    // no reliable information about the preferred language.
    var inferredLanguage: LanguageInsight? {
        guard learnsLanguage else { return nil }
        let instant = now()
        if let cache = languageCache, cache.date <= instant, instant < cache.expires { return cache.value }
        let span: TimeInterval = 30 * 86_400
        var expires = Date.distantFuture
        let blocked = excludedRecordingKeys
        var votes = [String: Fact]()
        func consider(_ fact: Fact) {
            guard fact.chosenLanguage != nil, !blocked.contains(fact.key) else { return }
            if fact.date > instant { expires = min(expires, fact.date); return }
            let end = fact.date.addingTimeInterval(span)
            guard end > instant, fact.newer(than: votes[fact.key]) else { return }
            expires = min(expires, end)
            votes[fact.key] = fact
        }
        for fact in journal.likes.values { consider(fact) }
        for fact in journal.behavior where fact.signal == .replay { consider(fact) }
        let groups = Dictionary(grouping: votes.values, by: { $0.chosenLanguage! }).sorted {
            $0.value.count > $1.value.count
        }
        var result: LanguageInsight?
        if let best = groups.first, best.value.count >= 3, best.value.count * 3 >= votes.count * 2,
           best.value.count >= (groups.dropFirst().first?.value.count ?? 0) + 2 {
            let calendar = Calendar.current
            let days = Set(best.value.map { Self.listeningDay($0.date, calendar: calendar) })
            if days.count >= 2 {
                result = LanguageInsight(language: best.key, recordings: best.value.count, days: days.count)
            }
        }
        languageCache = (instant, expires, result)
        return result
    }

    func setLearnsPresets(_ flag: Bool) {
        guard enabled, !readFailed, flag != learnsPresets else { return }
        journal.ignorePresets = flag ? nil : true
        save()
        changes.send(.correction)
    }

    // Remove the association with past decisions, without undoing a heart,
    // erasing a recording or changing the musical instruction on that take.
    func resetPresetEvidence() {
        guard enabled, !readFailed else { return }
        presetEpoch = UUID()
        var copy = journal
        for key in journal.likes.keys { copy.likes[key]?.preset = nil }
        for i in copy.behavior.indices { copy.behavior[i].preset = nil }
        journal = copy
        save()
        changes.send(.correction)
    }

    func preset(for key: String) -> ACEControls.Preset? {
        guard learnsPresets else { return nil }
        return journal.catalog.first(where: { $0.key == key })?.preset ?? journal.likes[key]?.preset
            ?? journal.behavior.first(where: { $0.key == key && $0.preset != nil })?.preset
    }

    private func savedPreset(_ value: ACEControls.Preset?, key: String) -> ACEControls.Preset? {
        guard learnsPresets else { return nil }
        return value ?? preset(for: key)
    }

    /// Compare choices within the same known cast. A preference for a
    /// singer, instrument or role must not be attributed to sampling.
    private struct ListeningContext: Hashable {
        let traits: Set<MusicTrait>
        let arrangement: Arrangement?
        let backing: Set<InstrumentPart>
        init(_ fact: Fact) {
            traits = fact.traits
            arrangement = fact.arrangement
            backing = fact.plannedBacking ?? []
        }
    }

    private struct PresetSample {
        var chosen = 0
        var completed = 0
        var skipped = 0
        var positiveDays = Set<Date>()
        var negativeDays = Set<Date>()

        func preferred(to other: PresetSample) -> Bool {
            guard positiveDays.count >= 2, other.negativeDays.count >= 2,
                  skipped == 0, other.chosen == 0, other.skipped > other.completed else { return false }
            return (chosen >= 2 && other.skipped >= 2) || (completed >= 4 && other.skipped >= 3)
        }
    }

    // A skip is evidence only in contrast. It cannot identify the musical
    // reason for leaving a song, especially before the first refrain.
    private func presetEvidence() -> [ListeningContext: [ACEControls.Preset: PresetSample]] {
        guard learnsPresets else { return [:] }
        let now = now(), calendar = Calendar.current
        let oldest = now.addingTimeInterval(-14 * 86400)
        let blocked = excludedRecordingKeys
        func recent(_ fact: Fact) -> Bool {
            fact.preset != nil && !fact.traits.isEmpty && fact.date > oldest && fact.date <= now &&
                !blocked.contains(fact.key)
        }
        var latest = [String: Fact]()
        var replays = [String: Fact]()
        for event in journal.behavior where recent(event) {
            if event.newer(than: latest[event.key]) { latest[event.key] = event }
            if event.signal != .finished && event.newer(than: replays[event.key]) {
                replays[event.key] = event
            }
        }
        // A later automatic finish rescinds a skip, but must not renew or
        // erase an intentional replay. A heart counts once per recording.
        for (key, event) in replays where event.signal == .replay { latest[key] = event }
        for (key, like) in journal.likes where recent(like) {
            if latest[key]?.signal == .skipped, latest[key]?.newer(than: like) == true {
                latest[key] = nil
            } else { latest[key] = like }
        }
        var groups = [ListeningContext: [ACEControls.Preset: PresetSample]]()
        for event in latest.values {
            guard let preset = event.preset else { continue }
            let group = ListeningContext(event)
            let day = Self.listeningDay(event.date, calendar: calendar)
            var sample = groups[group]?[preset] ?? PresetSample()
            if event.signal == .skipped {
                sample.skipped += 1
                sample.negativeDays.insert(day)
            } else {
                if event.signal == .finished { sample.completed += 1 } else { sample.chosen += 1 }
                sample.positiveDays.insert(day)
            }
            groups[group, default: [:]][preset] = sample
        }
        return groups
    }

    private func inference(from groups: [ListeningContext: [ACEControls.Preset: PresetSample]]) -> ACEControls.Preset? {
        var choices = Set<ACEControls.Preset>()
        for group in groups.values where group.count >= 2 {
            for (preset, evidence) in group {
                for (alternative, other) in group where alternative != preset {
                    let sameDimension = preset == .standard || alternative == .standard ||
                        ([.steady, .varied].contains(preset) == [.steady, .varied].contains(alternative))
                    if sameDimension && evidence.preferred(to: other) { choices.insert(preset) }
                }
            }
        }
        return choices.count == 1 ? choices.first : nil
    }

    var inferredPreset: ACEControls.Preset? { inference(from: presetEvidence()) }

    var declaredSampling: Bool {
        enabled && journal.notes.contains { $0.declared == true && !$0.musicalEdits.isEmpty }
    }

    // Introduce a single, known change occasionally. Otherwise listeners
    // who never type a request would hear only the default sampler forever.
    // Selection is read-only: opening the editor cannot advance this choice.
    func presetToTry(index: Int) -> ACEControls.Preset? {
        guard index >= 0, index % 5 == 2, learnsPresets, !declaredSampling else { return nil }
        let groups = presetEvidence()
        var known = 0
        var trials = [ACEControls.Preset: Int]()
        var skips = [ACEControls.Preset: Int]()
        let options: [ACEControls.Preset] = [.varied, .steady, .lessRepetition]
        for group in groups.values {
            for (preset, sample) in group {
                if preset == .standard { known += sample.chosen + sample.completed + sample.skipped }
                else {
                    trials[preset, default: 0] += sample.chosen + sample.completed + sample.skipped
                    skips[preset, default: 0] += sample.skipped
                }
            }
        }
        guard known >= 2, inference(from: groups) == nil else { return nil }
        let available = options.filter { skips[$0, default: 0] < 2 }
        guard let minimum = available.map({ trials[$0, default: 0] }).min() else { return nil }
        let leastHeard = available.filter { trials[$0, default: 0] == minimum }
        return leastHeard[(index / 5) % leastHeard.count]
    }

    func knownBandStyle(for key: String) -> Piece.BandStyle? {
        guard enabled, !key.hasPrefix("suno:") else { return nil }
        return cachedControls(for: key)?.bandStyle ?? journal.likes[key]?.chosenBand ??
            journal.behavior.first(where: { $0.key == key && $0.chosenBand != nil })?.chosenBand
    }

    private func bandForVote(_ style: Piece.BandStyle?, key: String, traits: Set<MusicTrait>) -> Piece.BandStyle? {
        guard !key.hasPrefix("suno:"), let value = style ?? cachedControls(for: key)?.bandStyle,
              value.matches(traits) else { return nil }
        return value
    }

    // A delayed disk write must not make an earlier heart the latest
    // choice. Reserve its position in RAM only. There is still no like,
    // on disk or in recommendations, until the recording was saved.
    struct LikeMoment {
        fileprivate let date: Date
        fileprivate let order: Int
        fileprivate let visit: UUID
        fileprivate let language, tempo, preset: UUID?
    }

    func pendingLikeMoment() -> LikeMoment? {
        guard enabled else { return nil }
        return LikeMoment(date: now(), order: nextFeedbackOrder(), visit: visitEpoch,
                          language: learnsLanguage ? languageEpoch : nil,
                          tempo: learnsTempo ? tempoEpoch : nil,
                          preset: learnsPresets ? presetEpoch : nil)
    }

    func setLiked(_ liked: Bool, key: String, traits: Set<MusicTrait>, arrangement: Arrangement? = nil,
                  plannedBacking: Set<InstrumentPart>? = nil, preset: ACEControls.Preset? = nil,
                  language: Direction.VocalLanguage? = nil, bpm: Int? = nil, instrumentRole: InstrumentRole? = nil,
                  bandStyle: Piece.BandStyle? = nil, moment: LikeMoment? = nil) {
        if liked {
            guard enabled, journal.likes[key] == nil else { return }
            // Recheck each opt-in at both ends of a delayed save. Neither a
            // reset nor re-enabling learning should backfill old evidence,
            // even if the opening catalog still has matching controls.
            if let moment, moment.visit != visitEpoch { return }
            let pair = knownRoles(arrangement, key: key, traits: traits)
            journal.likes[key] = Fact(key: key, traits: traits, date: moment?.date ?? now(), order: moment?.order ?? nextFeedbackOrder(),
                                      arrangement: pair,
                                      plannedBacking: backingSnapshot(plannedBacking, key: key),
                                      preset: moment == nil || moment?.preset == presetEpoch ? savedPreset(preset, key: key) : nil,
                                      chosenLanguage: moment == nil || moment?.language == languageEpoch ? languageForVote(language, key: key, traits: traits) : nil,
                                      chosenBPM: moment == nil || moment?.tempo == tempoEpoch ? tempoForVote(bpm, key: key) : nil,
                                      chosenRole: roleForVote(instrumentRole, key: key, traits: traits, arrangement: pair),
                                      chosenBand: bandForVote(bandStyle, key: key, traits: traits))
        } else {
            // A deliberate unlike retracts its previous vote, even while paused.
            guard let removed = journal.likes[key] else { return }
            let instant = now()
            let family = removed.chosenBand?.family
            let previous = inferredBandDetails(for: family, at: instant)
            journal.likes.removeValue(forKey: key)
            save()
            // Removing a heart does not retract an independent replay.
            // Notify the player only about guesses that actually lost support.
            if !previous.isEmpty {
                let remaining = inferredBandDetails(for: family, at: instant)
                for detail in previous where !remaining.contains(detail) {
                    changes.send(.bandLearning(detail))
                }
            }
            return
        }
        save()
    }

    private func inferredBandDetails(for family: MusicTrait?, at instant: Date) -> [BandCorrection] {
        guard enabled, let family, !correctedTraits.contains(family), !excludedTraits.contains(family) else { return [] }
        var details = [BandCorrection]()
        let color = bandPreferences(at: instant)[family]?.color
        if let color { details.append(.color(color)) }
        if let style = performanceEvidence(for: family, at: instant)?.style,
           style.intensity != nil, style.color == color {
            details.append(.performance(style))
        }
        return details
    }

    func rememberCached(_ key: String, traits: Set<MusicTrait>, direction: Direction? = nil,
                        plannedBacking: Set<InstrumentPart> = [], preset: ACEControls.Preset? = nil,
                        recording: SongSettings.Recording? = nil) {
        guard enabled, !traits.isEmpty, direction?.sessionOnly != true else { return }
        let entry = Fact(key: key, traits: traits, date: now(), arrangement: direction.flatMap { Self.arrangement(in: $0) },
                         plannedBacking: plannedBacking.isEmpty ? nil : plannedBacking,
                         preset: learnsPresets ? preset : nil,
                         recording: recording ?? direction.map { SongSettings.Recording($0) })
        journal.catalog = [entry] + journal.catalog.lazy.filter { $0.key != key }.prefix(31)
        save()
    }

    func cachedControls(for key: String) -> SongSettings.Recording? {
        guard enabled else { return nil }
        return journal.catalog.first { $0.key == key }?.recording
    }

    // This index only narrows the shelf read. The player still checks the
    // exact request, bans and actual WAV duration before using a bridge.
    func submittedKeys(forGenre genre: MusicTrait) -> Set<String> {
        guard enabled, genre.group == "style" else { return [] }
        return Set(journal.catalog.compactMap { fact in
            guard fact.recording != nil, fact.traits.filter({ $0.group == "style" }) == [genre] else { return nil }
            return fact.key
        })
    }

    // Only submitted, typed recordings can return from the disk pool for
    // a band change. Likes and inferred taste alone are insufficient.
    func bandRecordingKeys(for request: Direction) -> Set<String> {
        guard enabled, !Direction.hasSections(request.request),
              Direction.requestsBand(request.request) else { return [] }
        let parsed = MusicTrait.parse(MusicTrait.globalClauses(in: request.request))
        guard let family = MusicTrait.band(in: parsed.traits) else { return [] }
        let color = Piece.namedBandColor(in: request.request)
        let banned = parsed.excluded.union(parsed.rejectedSingers)
        guard Piece.verifiableBandEdit(request) else { return [] }
        var required = Piece.bandPlayers(request.request)
        required.insert(family)
        if let voice = Direction.voice(in: parsed.traits) { required.insert(voice) }
        var settings = SongSettings()
        settings.overlay(request)
        settings.drums = request.drumPart
        return Set(journal.catalog.compactMap { fact in
            guard let recording = fact.recording, recording.bandColor == color,
                  recording.bandStyle?.intensity == request.intensity,
                  recording.suggestedBand == request.suggestedBand,
                  Self.matches(fact.traits, requiring: required, excluding: banned),
                  settings.accepts(recording, traits: fact.traits) else { return nil }
            return fact.key
        })
    }

    func arrangement(for key: String) -> Arrangement? {
        guard enabled else { return nil }
        return journal.catalog.first(where: { $0.key == key })?.arrangement ?? journal.likes[key]?.arrangement
            ?? journal.behavior.first(where: { $0.key == key && $0.arrangement != nil })?.arrangement
    }

    func tags(for key: String) -> Set<MusicTrait> {
        guard enabled else { return [] }
        return journal.catalog.first(where: { $0.key == key })?.traits ?? journal.likes[key]?.traits
            ?? journal.behavior.first(where: { $0.key == key })?.traits ?? []
    }

    @discardableResult func record(_ signal: Signal, key: String, traits: Set<MusicTrait>, arrangement: Arrangement? = nil,
                plannedBacking: Set<InstrumentPart>? = nil, preset: ACEControls.Preset? = nil,
                language: Direction.VocalLanguage? = nil, bpm: Int? = nil,
                instrumentRole: InstrumentRole? = nil, bandStyle: Piece.BandStyle? = nil) -> VisitReceipt? {
        guard enabled else { return nil }
        let instant = now()
        let calendar = Calendar.current
        // The same song cannot earn unlimited votes through rapid skips or loops.
        let pair = knownRoles(arrangement, key: key, traits: traits)
        var event = Fact(key: key, traits: traits, date: instant, signal: signal, order: nextFeedbackOrder(),
                         arrangement: pair,
                         plannedBacking: backingSnapshot(plannedBacking, key: key),
                         preset: savedPreset(preset, key: key),
                         chosenLanguage: signal == .replay ? languageForVote(language, key: key, traits: traits) : nil,
                         chosenBPM: signal == .finished ? nil : tempoForVote(bpm, key: key),
                         chosenRole: signal == .finished ? nil :
                            roleForVote(instrumentRole, key: key, traits: traits, arrangement: pair),
                         chosenBand: bandForVote(bandStyle, key: key, traits: traits))
        let day = Self.listeningDay(instant, calendar: calendar)
        // Refresh recency without counting a loop across midnight twice.
        var displaced: (index: Int, fact: Fact)?
        var position = 0
        journal.behavior.removeAll {
            defer { position += 1 }
            let sameVisit = $0.key == key && $0.signal == signal &&
                Self.listeningDay($0.date, calendar: calendar) == day
            if sameVisit && displaced == nil { displaced = (position, $0) }
            return sameVisit
        }
        if event.chosenBPM == nil, let earlier = displaced?.fact {
            event.priorTempo = earlier.priorTempo ?? earlier.chosenBPM.map {
                PriorTempo(bpm: $0, date: earlier.date, order: earlier.order)
            }
        }
        if journal.behavior.count == 512 { displaced = (511, journal.behavior[511]) }
        journal.behavior = [event] + journal.behavior.prefix(511)
        save()
        guard signal != .replay else { return nil }
        return VisitReceipt(epoch: visitEpoch, preview: nil, vote: event, displaced: displaced,
                            presetEpoch: presetEpoch, languageEpoch: languageEpoch, tempoEpoch: tempoEpoch)
    }

    // A correction is about one listen, not the latest fact for a key.
    // A repeated same-day vote refreshed an older one. Put that evidence
    // back without overwriting a subsequent heart, replay or other track.
    @discardableResult func correctVisit(_ receipt: VisitReceipt) -> Bool {
        guard enabled, !readFailed, visitEpoch == receipt.epoch else { return false }
        if let id = receipt.preview {
            guard let i = previewSkips.firstIndex(where: { $0.id == id }) else { return false }
            previewSkips.remove(at: i)
            return true
        }
        guard let vote = receipt.vote, vote.signal == .skipped || vote.signal == .finished,
              let index = journal.behavior.firstIndex(where: {
                  $0.key == vote.key && $0.signal == vote.signal && $0.order == vote.order && $0.date == vote.date
              }) else { return false }
        var events = journal.behavior
        events.remove(at: index)
        if let old = receipt.displaced {
            var restored = old.fact
            if receipt.presetEpoch != presetEpoch { restored.preset = nil }
            if receipt.languageEpoch != languageEpoch { restored.chosenLanguage = nil }
            if receipt.tempoEpoch != tempoEpoch {
                restored.chosenBPM = nil
                restored.priorTempo = nil
            }
            let slot = min(old.index + index, events.count)
            events.insert(restored, at: slot)
        }
        journal.behavior = events
        save()
        return true
    }

    private static let singers: Set<MusicTrait> = [.femaleVoice, .maleVoice]
    // ListeningVisit only reports an unseeked skip in the first 15 seconds
    // or the first quarter of the song, whichever is shorter. The singer may
    // not have entered. A recipe supplies no verified vocal onset. Keep the
    // full recording tags and completion baseline, but don't use early exits
    // as a reason to suppress a voice on other recordings.
    private static let uncertainAtStart = singers.union([.vocal])

    // Apply explicit reversals per instrument, style or singer. A later like, replay
    // or ordinary request must not override the listener's standing choice.
    // Deriving this from the notes makes forgetting a correction reversible.
    var excludedTraits: Set<MusicTrait> {
        guard enabled else { return [] }
        var result = Set<MusicTrait>()
        for note in journal.notes.reversed() where note.declared == true {
            // A request for singing can coexist with one earlier veto. If
            // neither singer is available, the newer request reopens both.
            if note.traits.contains(.vocal), Self.singers.isSubset(of: result) {
                result.subtract(Self.singers)
            }
            result.subtract(note.traits)
            if let companion = note.bandColor?.companion { result.remove(companion) }
            result.subtract(note.permitted)
            if let drums = note.drums, drums != .off { result.remove(.drums) }
            result.formUnion(note.excluded)
        }
        // An older generic vocal preference would otherwise require the
        // queue to find a singer even though both have been ruled out.
        if Self.singers.isSubset(of: result) { result.insert(.vocal) }
        return result
    }

    private var excludedBandColors: Set<Piece.BandColor> {
        var vetoes = Set<Piece.BandColor>()
        guard enabled else { return vetoes }
        for note in journal.notes.reversed() where note.declared == true {
            if let color = note.bandColor { vetoes.remove(color) }
            if let color = note.permittedColor { vetoes.remove(color) }
            vetoes.formUnion(note.excludedColors)
        }
        return vetoes
    }

    // "Keep the vocals" should not replace a named singer. Likewise a
    // pianist already accompanying a guitar need not become the lead.
    // Re-evaluate from surviving declarations when an older note is removed.
    private func alreadyPresent(_ trait: MusicTrait, before index: Int, excluding vetoes: Set<MusicTrait>) -> Bool {
        for prior in journal.notes.dropFirst(index + 1) where prior.declared == true {
            let values = prior.traits.filter { $0.group == trait.group && !vetoes.contains($0) }
            if !values.isEmpty {
                return Self.matches(values, trait: trait) || (trait == .piano && values.contains(.sparsePiano))
            }
            if prior.arrangement != nil && (trait.group == "instrument" || trait.group == "piano") { break }
        }
        return false
    }

    private func ranked(at date: Date? = nil, exploringStyles: Bool = false) -> [(MusicTrait, Evidence)] {
        let calendar = Calendar.current
        let instant = date ?? now()
        func factor(_ date: Date, halfLife: Double) -> Double {
            pow(0.5, max(0, instant.timeIntervalSince(date)) / (86400 * halfLife))
        }
        var buckets = [MusicTrait: Evidence]()
        var recentLikes = [Fact]()
        // Derive which preview skips are superseded from still-valid votes.
        // Destructively removing tags on completion made "that take was
        // broken" unable to restore the earlier listening context.
        var resumed = [MusicTrait: Int]()
        func resume(_ fact: Fact) {
            guard let first = previewSkips.last, let order = fact.order, order > first.afterOrder else { return }
            for trait in fact.traits { resumed[trait] = max(resumed[trait] ?? 0, order) }
        }
        for like in journal.likes.values.sorted(by: { $0.key < $1.key }) where like.date <= instant {
            resume(like)
            if isRecentChoice(like, at: instant) { recentLikes.append(like) }
            for trait in like.feedbackTraits {
                var entry = buckets[trait, default: Evidence()]
                entry.likes += 1
                if like.newer(than: entry.latestLike) { entry.latestLike = like }
                if like.newer(than: entry.latestChoice) { entry.latestChoice = like }
                entry.score += 3.5 * factor(like.date, halfLife: 100)
                entry.days.insert(Self.listeningDay(like.date, calendar: calendar))
                entry.last = max(entry.last, like.date)
                buckets[trait] = entry
            }
        }
        // Newest declaration wins its own dimension. Keep the older facts
        // intact so forgetting the correction restores the previous ranking.
        let excluded = excludedTraits
        let blockedColors = excludedBandColors
        var declaredGroups = [String: Int]()
        var replaced = Set<MusicTrait>()
        for (index, note) in journal.notes.enumerated() {
            let day = Self.listeningDay(note.date, calendar: calendar)
            for trait in note.rankedTraits where !excluded.contains(trait) && !replaced.contains(trait) {
                if let color = note.bandColor, trait == color.family, blockedColors.contains(color) { continue }
                if note.arrangement == nil, note.retained.contains(trait),
                   alreadyPresent(trait, before: index, excluding: excluded) { continue }
                var entry = buckets[trait, default: Evidence()]
                if note.declared == true && (declaredGroups[trait.group] ?? index) == index {
                    // A partial edit can leave other members of an older
                    // ensemble in place. Full declarations still replace it.
                    if (trait.group != "instrument" || note.replacements.isEmpty) &&
                        !(trait == .drums && note.drums != nil) {
                        declaredGroups[trait.group] = index
                    }
                    if entry.declaration == nil { entry.declaration = index }
                    buckets[trait] = entry
                }
                guard entry.noteDays.insert(day).inserted else { continue }
                entry.score += factor(note.date, halfLife: 45)
                entry.days.insert(day)
                entry.last = max(entry.last, note.date)
                buckets[trait] = entry
            }
            for edit in note.replacements {
                replaced.insert(edit.source.trait)
                if edit.source == .piano { replaced.insert(.sparsePiano) }
            }
            if note.arrangement != nil {
                // A named solo or pair replaces both instrument dimensions.
                // In particular a piano solo must not resurrect an old guitar.
                for group in ["instrument", "piano"] where declaredGroups[group] == nil {
                    declaredGroups[group] = index
                }
            }
        }
        var latest = [String: Signal]()
        let corrected = correctedTraits
        var sample = ListeningSample()
        var samples = [MusicTrait: ListeningSample]()
        var recentReplays = [Fact]()
        var decided = Set<String>()
        var resting = Set<String>()
        var counted = Set<DailySignal>()
        for fact in journal.behavior where fact.date <= instant {
            // Older journals can have one vote on each side of midnight.
            // Deduplicate on read, without migrating the user's file.
            let day = Self.listeningDay(fact.date, calendar: calendar)
            if let signal = fact.signal,
               !counted.insert(DailySignal(day: day, key: fact.key, signal: signal)).inserted { continue }
            if fact.signal == .finished || fact.signal == .replay { resume(fact) }
            // A later autoplay finish is not a new choice. Preserve the
            // replay's original six-hour window, but never look through
            // a subsequent skip, even if that skip was later forgiven.
            if let signal = fact.signal, signal != .finished, isRecentChoice(fact, at: instant),
               decided.insert(fact.key).inserted, signal == .replay, !fact.feedbackTraits.isEmpty {
                recentReplays.append(fact)
            }
            // Newest first. A later finish or active replay of the same
            // recording retracts an earlier skip from the comparison.
            let age = max(0, instant.timeIntervalSince(fact.date) / 86_400)
            if age < 14, !fact.feedbackTraits.isEmpty, let signal = fact.signal,
               latest[fact.key] == nil || latest[fact.key] == signal {
                // Repeated outcomes on later days show consistency but do
                // not increase the number of independent recordings.
                let first = latest[fact.key] == nil
                if first, takingBreak(from: fact, at: instant) { resting.insert(fact.key) }
                latest[fact.key] = signal
                let weight = first ? pow(0.5, age / 7) : 0
                let recent = first ? max(0, 1 - age / 3) : 0
                sample.add(signal, date: fact.date, day: day, weight: weight, recent: recent)
                for trait in fact.feedbackTraits {
                    let afterLike = fact.newer(than: buckets[trait]?.latestLike)
                    samples[trait, default: ListeningSample()].add(signal, date: fact.date, day: day,
                                                                  weight: weight, recent: recent, afterLike: afterLike,
                                                                  traits: fact.feedbackTraits)
                }
            }
            for trait in fact.feedbackTraits {
                var entry = buckets[trait, default: Evidence()]
                if fact.arrangement != nil && fact.newer(than: entry.latestRole) {
                    entry.latestRole = fact
                }
                switch fact.signal {
                case .replay:
                    entry.replays += 1
                    if fact.newer(than: entry.latestChoice) { entry.latestChoice = fact }
                    entry.score += 1.8 * factor(fact.date, halfLife: 45)
                    entry.days.insert(day)
                    entry.last = max(entry.last, fact.date)
                case .skipped:
                    if !Self.uncertainAtStart.contains(trait) { entry.skips += 1 }
                case .finished:
                    entry.completions += 1
                case nil: break
                }
                buckets[trait] = entry
            }
        }
        // Preview feedback affects only the short break, never the evidence
        // counts or the two-day test for learning from completions.
        for skip in previewSkips where skip.date <= instant && instant.timeIntervalSince(skip.date) < 1800 {
            let active = skip.traits.filter { (resumed[$0] ?? 0) <= skip.afterOrder }
            guard !active.isEmpty else { continue }
            sample.recentSkipped += 1
            for trait in active where !Self.uncertainAtStart.contains(trait) {
                samples[trait, default: ListeningSample()].recentSkipped += 1
                samples[trait, default: ListeningSample()].countSkip(active, weight: 1)
            }
        }
        let explanations = Set(samples.compactMap { trait, responses -> MusicTrait? in
            guard !Self.uncertainAtStart.contains(trait), responses.skipsSincePositive >= 2,
                  responses.distinguishesSkips(relativeTo: sample)
            else { return nil }
            return trait
        })
        for (trait, responses) in samples {
            responses.apply(to: &buckets[trait, default: Evidence()], relativeTo: sample, explainedBy: explanations,
                            allowSkipDiscount: !Self.uncertainAtStart.contains(trait))
        }
        // Opt out of extrapolation, not the music. Ignore the learned boost
        // and any skip penalty alike. A direct preference remains in force.
        var ranked = buckets.filter { trait, evidence in
            guard !excluded.contains(trait) else { return false }
            if evidence.declaration == nil && replaced.contains(trait) { return false }
            if evidence.declaration == nil && corrected.contains(trait) { return false }
            // A newly named ensemble takes precedence over a habitual piano
            // lead. Retain an explicit omission or a piano in the same turn.
            if trait == .piano, let ensemble = declaredGroups["instrument"],
               ensemble < (evidence.declaration ?? Int.max) {
                // Keeping a guitar in the mix does not displace a piano
                // the listener explicitly asked to keep, too.
                let note = journal.notes[ensemble]
                if evidence.declaration == nil || note.arrangement != nil ||
                    note.traits.contains(where: { $0.group == "instrument" && !note.retained.contains($0) }) {
                    return false
                }
            }
            return declaredGroups[trait.group] == nil || evidence.declaration != nil ||
                (exploringStyles && trait.group == "style")
        }.map { ($0.key, $0.value) }.sorted {
            if $0.1.declaration != $1.1.declaration {
                return ($0.1.declaration ?? Int.max) < ($1.1.declaration ?? Int.max)
            }
            if $0.1.declaration != nil { return $0.0.rawValue < $1.0.rawValue }
            if $0.1.score != $1.1.score { return $0.1.score > $1.1.score }
            if $0.1.last != $1.1.last { return $0.1.last > $1.1.last }
            return $0.0.rawValue < $1.0.rawValue
        }
        guard !recentReplays.isEmpty || recentLikes.count >= 2 else { return ranked }
        // An unknown recording or a trait ruled out by the listener is
        // still eligible for an exact heart/replay. It cannot replace the
        // current musical focus. Evaluate both actions after corrections,
        // vetoes, explicit choices and temporary breaks have taken effect.
        let steerable = Set(ranked.compactMap { trait, evidence in
            evidence.declaration == nil && evidence.usable && evidence.skipDiscount == 0 ? trait : nil
        })
        let replay = recentReplays.first { !$0.feedbackTraits.isDisjoint(with: steerable) }
        var latestLike: Fact?, previousLike: Fact?
        for like in recentLikes where !resting.contains(like.key) && !like.feedbackTraits.isDisjoint(with: steerable) {
            if like.newer(than: latestLike) {
                previousLike = latestLike
                latestLike = like
            } else if like.newer(than: previousLike) {
                previousLike = like
            }
        }
        let focus: Set<MusicTrait>
        if let replay, latestLike?.key == replay.key || latestLike?.newer(than: replay) != true {
            focus = replay.feedbackTraits
        } else if let like = latestLike {
            // One new heart can end a different replay's focus. Two distinct
            // choices can affirm it or start a new one. Use only shared cues,
            // without promoting either song's incidental details or the same
            // recording twice. Removing a heart recomputes this on the spot.
            let prior = replay?.newer(than: previousLike) == true ? replay : previousLike
            guard let prior, prior.key != like.key, like.newer(than: prior) else { return ranked }
            focus = like.feedbackTraits.intersection(prior.feedbackTraits)
        } else {
            return ranked
        }
        for i in ranked.indices where steerable.contains(ranked[i].0) && focus.contains(ranked[i].0) {
            ranked[i].1.inCurrentFocus = true
        }
        return ranked
    }

    struct TimePattern {
        let period: String
        let traits: [MusicTrait]
        let days: Int
    }

    // Compute a contrast, never a fixed mapping from clock time to mood.
    // One vote per recording. A change of taste over several weeks is not
    // evidence of a daily pattern, so compare choices on the very same days.
    private func timePattern(_ learned: [(MusicTrait, Evidence)], at instant: Date) -> TimePattern? {
        guard enabled, journal.likes.count + journal.behavior.count >= 6 else { return nil }
        let axes = Dictionary(grouping: learned.map(\.0), by: {
            $0.group == "piano" ? "instrument" : $0.group
        }).values.filter { $0.count > 1 }
        guard !axes.isEmpty else { return nil }
        let calendar = Calendar.current
        func period(_ hour: Int) -> Int { (hour + 19) % 24 / 6 } // 05, 11, 17, 23
        let current = period(calendar.component(.hour, from: instant))
        let cutoff = instant.addingTimeInterval(-30 * 86400)
        var votes = [String: Fact]()
        func consider(_ fact: Fact) {
            guard fact.date > cutoff, fact.date <= instant, !fact.feedbackTraits.isEmpty,
                  fact.newer(than: votes[fact.key]) else { return }
            votes[fact.key] = fact
        }
        for fact in journal.likes.values { consider(fact) }
        for fact in journal.behavior where fact.signal != .finished { consider(fact) }
        guard votes.count >= 6 else { return nil }
        var here = [Date: Set<MusicTrait>](), other = here
        for fact in votes.values where fact.signal != .skipped {
            let hour = calendar.component(.hour, from: fact.date)
            // Keep a late night on one listening day across midnight and DST.
            let date = Self.listeningDay(fact.date, calendar: calendar)
            if period(hour) == current { here[date, default: []].formUnion(fact.feedbackTraits) }
            else { other[date, default: []].formUnion(fact.feedbackTraits) }
        }
        let paired = Set(here.keys).intersection(other.keys)
        guard paired.count >= 3 else { return nil }
        var support = [MusicTrait: Set<Date>]()
        for axis in axes {
            var shared = 0
            var wins = [MusicTrait: Set<Date>]()
            for day in paired {
                let local = here[day, default: []].intersection(axis)
                let outside = other[day, default: []].intersection(axis)
                guard !local.isEmpty, !outside.isEmpty else { continue }
                shared += 1
                guard local.count == 1, let trait = local.first, !outside.contains(trait) else { continue }
                wins[trait, default: []].insert(day)
            }
            for (trait, days) in wins where days.count >= 3 && days.count * 4 >= shared * 3 {
                // Unpaired days can't establish a contrast, but two newer
                // choices against it should retire it without waiting a month.
                let recent = here.keys.sorted(by: >).compactMap { day -> Set<MusicTrait>? in
                    let values = here[day, default: []].intersection(axis)
                    return values.isEmpty ? nil : values
                }
                guard recent.prefix(2).contains(where: { $0.contains(trait) }),
                      recent.filter({ $0.contains(trait) }).count * 4 >= recent.count * 3 else { continue }
                support[trait] = days
            }
        }
        // Don't splice unrelated trends from different sets of days.
        var days = paired
        var traits = [MusicTrait]()
        for (trait, _) in learned {
            guard let matches = support[trait] else { continue }
            let shared = days.intersection(matches)
            if shared.count >= 3 {
                traits.append(trait)
                days = shared
            }
        }
        guard !traits.isEmpty else { return nil }
        return TimePattern(period: ["早间", "白天", "傍晚和晚上", "深夜"][current], traits: traits, days: days.count)
    }

    var currentTimePattern: TimePattern? {
        guard enabled, usesTimeOfDay else { return nil }
        let instant = now()
        let learned = ranked(at: instant).filter { $0.1.usable && $0.1.skipDiscount == 0 && $0.1.declaration == nil }
        return timePattern(learned, at: instant)
    }

    /// Show only the usable cues for an ordinary automatic pick. A song's
    /// title, private edits and raw history never belong in this summary.
    var recentFocusTraits: [MusicTrait] {
        guard enabled else { return [] }
        let instant = now()
        return selection(from: ranked(at: instant), at: instant).compactMap { trait, evidence in
            evidence.inCurrentFocus && !suppressedRoleTrait(trait) ? trait : nil
        }
    }

    func dismissRecentFocus() {
        guard enabled, !readFailed, !recentFocusTraits.isEmpty else { return }
        journal.focusThroughOrder = nextFeedbackOrder()
        save()
        changes.send(.correction)
    }

    // Select once by musical dimension, before limiting suggestions. Two
    // opposing tempos must not take two slots or tie for first in the cache.
    private func selection(from scores: [(MusicTrait, Evidence)], input: Direction = Direction(),
                           flash: Bool = true, includeLearned: Bool = true,
                           index: Int? = nil, at instant: Date? = nil) -> [(MusicTrait, Evidence)] {
        var selected = Set<String>()
        if input.piano != nil { selected.insert("piano") }
        if input.piano == .more { selected.insert("instrument") }
        if input.feel != nil || input.targetBPM != nil { selected.insert("tempo") }
        var result = [(MusicTrait, Evidence)]()
        let position = max(0, index ?? 0)
        let slot = position % 5
        let available = scores.filter { trait, evidence in
            guard evidence.usable && evidence.skipDiscount == 0 && !suppressedRoleTrait(trait) else { return false }
            // A requested language implies singing, but does not choose the
            // singer. Keep a named, explicitly declared voice without adding
            // an instrumental veto or turning an inferred singer into a rule.
            if input.vocalLanguage != nil && trait.group == "voice" {
                return evidence.declaration != nil && Self.singers.contains(trait)
            }
            return true
        }
        var ordered = available.filter { $0.1.declaration != nil }
        if includeLearned {
            let learned = available.filter { $0.1.declaration == nil }
            // Use the current preference for three of four personalized
            // slots. Leave room for the longer pattern and discovery.
            let focus = learned.filter { $0.1.inCurrentFocus }
            let styles = learned.filter { $0.0.group == "style" }
            var featured = [(MusicTrait, Evidence)]()
            if !focus.isEmpty && slot != 2 {
                featured = focus
            } else if usesTimeOfDay, let instant, slot != 2 && slot != 4, input.request.isEmpty,
                      !input.sessionOnly, let pattern = timePattern(learned, at: instant) {
                // A new deliberate choice wins over a recurring habit.
                if let recent = learned.compactMap({ $0.1.latestLike })
                    .filter({ isRecentChoice($0, at: instant) })
                    .max(by: { $1.newer(than: $0) }) {
                    featured = learned.filter { recent.feedbackTraits.contains($0.0) }
                } else {
                    featured = learned.filter { pattern.traits.contains($0.0) }
                }
            } else if styles.count > 1, let first = styles.first {
                // Keep a style with its own instruments even when the other
                // style is too weak to rotate in. A fixed tempo leaves a spare
                // suggestion slot that could otherwise revive a dismissed lead.
                let peers = styles.dropFirst().filter { $0.1.score >= first.1.score * 0.65 }
                let alternate = focus.isEmpty ? (slot == 1 || slot == 3) : first.1.inCurrentFocus
                var choice = first
                if alternate && !peers.isEmpty {
                    let offset = (position / 5 * 2 + slot / 2) % peers.count
                    choice = peers[peers.startIndex + offset]
                }
                featured.append(choice)
                if let supporting = choice.1.latestChoice?.traits {
                    featured += learned.filter { $0.0 != choice.0 && supporting.contains($0.0) }
                }
            }
            // Piano and the other instruments occupy separate dimensions.
            // Filling a spare slot with an old lead can make a piano-only
            // replay tie with the guitar duet it was meant to displace.
            let fixed = Set(featured.map(\.0))
            let hasLead = fixed.contains(.piano) || fixed.contains { $0.group == "instrument" }
            ordered += featured
            ordered += learned.filter { trait, _ in
                !fixed.contains(trait) && !(hasLead && (trait.group == "instrument" || trait.group == "piano"))
            }
        }
        // A specific drum instruction belongs to one choice. Preserve both
        // audibility and restraint together instead of having them cancel.
        if flash, let (index, part) = statedDrums {
            ordered.removeAll { $0.0 == .drums || $0.0 == .restrainedRhythm }
            for trait in MusicTrait.allCases where part.traits.contains(trait) {
                result.append((trait, Evidence(declaration: index)))
            }
        }
        for (trait, evidence) in ordered {
            // Declarations precede learned suggestions and can name an ensemble.
            if evidence.declaration == nil && result.count >= 4 { break }
            if !flash && trait.group != "piano" && trait.group != "tempo" { continue }
            guard !selected.contains(trait.group) else { continue }
            // Emphasized drums and a restrained pulse share one decision.
            if trait == .drums && selected.contains("rhythm") { continue }
            if trait.group != "instrument" || evidence.declaration == nil { selected.insert(trait.group) }
            if trait == .drums { selected.insert("rhythm") }
            result.append((trait, evidence))
        }
        // Preserve a four-part signature (e.g. tempo, piano, style, voice)
        // without locking every arrangement to all four axes. Never drop
        // singing mode or an explicit requirement for variation.
        if result.count == 4, slot == 1 || slot == 3,
           result.allSatisfy({ $0.1.declaration == nil }) {
            let group = slot == 1 ? "tempo" : "style"
            if let position = result.firstIndex(where: { $0.0.group == group }),
               group != "style" || available.filter({ $0.0.group == "style" }).count == 1 {
                result.remove(at: position)
            }
        }
        return result
    }

    var declaredTraits: Set<MusicTrait> {
        declaredConstraints(for: Direction()).traits
    }

    var declaredArrangement: Arrangement? {
        guard enabled, journal.notes.contains(where: { $0.arrangement != nil }) else { return nil }
        return declaredConstraints(for: Direction()).arrangement
    }

    // A veto on a role is narrower than a veto on an instrument. A later
    // explicit pair can release that exact role, never the opposite one.
    struct RoleLimits: Equatable {
        var leads = Set<Arrangement.Part>()
        var backings = Set<Arrangement.Part>()
        var isEmpty: Bool { leads.isEmpty && backings.isEmpty }
        func permits(_ roles: Arrangement?) -> Bool {
            guard let roles else { return true }
            return !leads.contains(roles.lead) && !(roles.backing.map(backings.contains) ?? false)
        }

        func permits(single: InstrumentRole?) -> Bool {
            guard let single else { return true }
            return !(single.lead ? leads : backings).contains(single.part)
        }

        // A cached take can carry a strong piano-role tag while its original
        // arrangement metadata is unavailable. Apply only the unambiguous
        // piano vetoes here. Broad labels such as `strings` stay eligible
        // because they cannot tell a violin lead from a cello backing.
        func permits(_ roles: Arrangement?, traits: Set<MusicTrait>) -> Bool {
            guard permits(roles) else { return false }
            guard roles == nil else { return true }
            if leads.contains(.piano) && traits.contains(.piano) { return false }
            if backings.contains(.piano) && traits.contains(.sparsePiano) { return false }
            return true
        }

        // The generator specified these instruments as accompaniment only.
        // They cannot prove a requested lead, solo, or even an absence.
        func permits(backing parts: Set<InstrumentPart>, requiring required: Set<MusicTrait>,
                     excluding excluded: Set<MusicTrait>) -> Bool {
            for part in parts {
                if backings.contains(part) || excluded.contains(part.trait) { return false }
                if part == .piano && (required.contains(.noPiano) || excluded.contains(.sparsePiano)) { return false }
                if part.trait == .strings && backings.contains(.strings) { return false }
            }
            return true
        }
    }

    var roleLimits: RoleLimits {
        var result = RoleLimits()
        guard enabled else { return result }
        for note in journal.notes.reversed() where note.declared == true {
            if let role = note.instrumentRole {
                if role.lead { result.leads.remove(role.part) }
                else { result.backings.remove(role.part) }
            }
            if let roles = note.arrangement {
                result.leads.remove(roles.lead)
                if let backing = roles.backing { result.backings.remove(backing) }
            }
            result.leads.formUnion(note.excludedLeads)
            result.backings.formUnion(note.excludedBackings)
        }
        return result
    }

    var learnedArrangement: (roles: Arrangement, recordings: Int)? {
        guard enabled else { return nil }
        let instant = now()
        let scores = ranked(at: instant)
        return suggestedPair(scores, chosen: selection(from: scores, at: instant), at: instant)
    }

    struct RoleInsight {
        let role: InstrumentRole
        let recordings: Int
        let days: Int
    }

    private var roleCache: (date: Date, expires: Date, values: [RoleInsight])?

    // A recording counts once even when it has both a like and replays.
    // Match within a family so an unrelated choice cannot dilute a pattern.
    private func detailVotes<Value: Hashable>(at instant: Date, expires: inout Date,
                                             choice: (Fact) -> Value?, family: (Value) -> MusicTrait)
        -> [(value: Value, count: Int, days: Int, latest: Fact)] {
        var choices = [String: Fact]()
        var skips = [Fact]()
        let blocked = excludedRecordingKeys
        func consider(_ fact: Fact) {
            guard fact.signal != .finished, !fact.key.hasPrefix("suno:"), !blocked.contains(fact.key),
                  choice(fact) != nil else { return }
            guard fact.date <= instant else { expires = min(expires, fact.date); return }
            let end = fact.date.addingTimeInterval(fact.signal == .skipped ? 86_400 : 30 * 86_400)
            guard end > instant else { return }
            expires = min(expires, end)
            if fact.signal == .skipped { skips.append(fact) }
            else if fact.newer(than: choices[fact.key]) { choices[fact.key] = fact }
        }
        for fact in journal.likes.values { consider(fact) }
        for fact in journal.behavior { consider(fact) }
        let groups = Dictionary(grouping: choices.values, by: { family(choice($0)!) })
        var results = [(Value, Int, Int, Fact)]()
        for votes in groups.values where votes.count >= 3 {
            let perChoice = Dictionary(grouping: votes, by: { choice($0)! })
            guard let (winner, support) = perChoice.first(where: { $0.value.count * 3 >= votes.count * 2 }),
                  support.count >= 3, let latest = support.max(by: { $1.newer(than: $0) }) else { continue }
            let days = Set(support.map { Self.listeningDay($0.date, calendar: .current) })
            guard days.count >= 2 else { continue }
            if let recent = votes.max(by: { $1.newer(than: $0) }),
               choice(recent) != winner, isRecentChoice(recent, at: instant) {
                expires = min(expires, recent.date.addingTimeInterval(6 * 3600))
                continue
            }
            let cooled = Set(skips.compactMap { event in
                choice(event) == winner && event.newer(than: latest) ? event.key : nil
            })
            guard cooled.count < 2 else { continue }
            results.append((winner, support.count, days.count, latest))
        }
        return results
    }

    private func rolePreferences(at instant: Date) -> [RoleInsight] {
        if let cache = roleCache, cache.date <= instant, instant < cache.expires { return cache.values }
        var expires = Date.distantFuture
        let choices = detailVotes(at: instant, expires: &expires, choice: { fact -> InstrumentRole? in
            guard let role = fact.chosenRole, fact.traits.contains(role.trait), fact.arrangement == nil else { return nil }
            return role
        }, family: { $0.part.trait })
        let values = choices.filter { !correctedInstrumentRoles.contains($0.value) }.sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            if a.latest.newer(than: b.latest) { return true }
            if b.latest.newer(than: a.latest) { return false }
            return a.value.cue < b.value.cue
        }.map { RoleInsight(role: $0.value, recordings: $0.count, days: $0.days) }
        roleCache = (instant, expires, values)
        return values
    }

    struct BandInsight {
        let color: Piece.BandColor
        let recordings: Int
        let days: Int
    }
    private var bandCache: (date: Date, expires: Date, values: [MusicTrait: BandInsight])?

    private func bandPreferences(at instant: Date) -> [MusicTrait: BandInsight] {
        if let cache = bandCache, cache.date <= instant, instant < cache.expires { return cache.values }
        var expires = Date.distantFuture
        let choices = detailVotes(at: instant, expires: &expires, choice: { fact -> Piece.BandStyle? in
            guard let style = fact.chosenBand, style.matches(fact.traits) else { return nil }
            // Performance changes must not split one subgenre's votes.
            return Piece.BandStyle(family: style.family, color: style.color)
        }, family: { $0.family })
        var results = [MusicTrait: BandInsight]()
        let vetoes = excludedTraits.union(correctedTraits)
        for vote in choices {
            guard let color = vote.value.color, !correctedBandColors.contains(color),
                  !excludedBandColors.contains(color), !vetoes.contains(color.family),
                  color.companion.map(vetoes.contains) != true else { continue }
            results[color.family] = BandInsight(color: color, recordings: vote.count, days: vote.days)
        }
        bandCache = (instant, expires, results)
        return results
    }

    // Never introduce a new genre or turn a guess into a mandatory gate.
    private func suggestedBand(_ chosen: [(MusicTrait, Evidence)], input: Direction,
                               index: Int?, at instant: Date) -> BandInsight? {
        guard enabled, !input.sessionOnly, input.request.isEmpty, !input.retainsInstrumental,
              input.ace.seed == nil, (index ?? 0) % 5 != 4,
              let (family, evidence) = chosen.first(where: { $0.0.group == "style" }),
              family == .rock || family == .metal, evidence.declaration == nil, evidence.skipDiscount == 0
        else { return nil }
        return bandPreferences(at: instant)[family]
    }

    var learnedBand: BandInsight? {
        guard enabled else { return nil }
        let instant = now()
        let input = declaredSettings.applying(to: Direction())
        let chosen = selection(from: ranked(at: instant), input: input, at: instant)
        return suggestedBand(chosen, input: input, index: nil, at: instant)
    }

    struct PerformanceInsight {
        let style: Piece.BandStyle
        let recordings: Int
        let days: Int
    }
    private var performanceCache: (date: Date, expires: Date, values: [MusicTrait: PerformanceInsight])?

    // Use the same recency, distinct-recording, two-day and skip rules
    // as subgenre inference. The calculation is scoped to each band family.
    private func suggestedPerformance(_ chosen: [(MusicTrait, Evidence)], input: Direction, index: Int?,
                                      at instant: Date, color: Piece.BandColor?) -> PerformanceInsight? {
        guard enabled, input.request.isEmpty, !input.sessionOnly, !input.retainsInstrumental,
              input.intensity == nil, input.ace.seed == nil, (index ?? 0) % 5 != 4,
              let (family, evidence) = chosen.first(where: { $0.0.group == "style" }),
              family == .rock || family == .metal, evidence.declaration == nil, evidence.skipDiscount == 0,
              !correctedTraits.contains(family), !excludedTraits.contains(family) else { return nil }
        guard let result = performanceEvidence(for: family, at: instant),
              result.style.intensity != nil, result.style.color == color else { return nil }
        return result
    }

    // Standard performances confirm a familiar arrangement, but are not
    // an intensity suggestion. Share the same deduplicated, expiring vote.
    private func performanceEvidence(for family: MusicTrait, at instant: Date) -> PerformanceInsight? {
        if performanceCache.map({ $0.date <= instant && instant < $0.expires }) != true {
            var expires = Date.distantFuture
            let votes = detailVotes(at: instant, expires: &expires, choice: { fact -> Piece.BandStyle? in
                guard let style = fact.chosenBand, style.matches(fact.traits), style.performance != nil else { return nil }
                return style
            }, family: { $0.family })
            var values = [MusicTrait: PerformanceInsight]()
            for vote in votes where !correctedPerformances.contains(vote.value) {
                values[vote.value.family] = PerformanceInsight(style: vote.value, recordings: vote.count, days: vote.days)
            }
            performanceCache = (instant, expires, values)
        }
        return performanceCache?.values[family]
    }

    var learnedPerformance: PerformanceInsight? {
        guard enabled else { return nil }
        let instant = now()
        let input = declaredSettings.applying(to: Direction())
        let chosen = selection(from: ranked(at: instant), input: input, at: instant)
        let color = suggestedBand(chosen, input: input, index: nil, at: instant)?.color
        return suggestedPerformance(chosen, input: input, index: nil, at: instant, color: color)
    }

    private func suggestedRole(_ chosen: [(MusicTrait, Evidence)], input: Direction,
                               index: Int?, at instant: Date) -> RoleInsight? {
        guard enabled, !input.sessionOnly, input.request.isEmpty, !input.retainsInstrumental,
              input.piano == nil, input.ace.seed == nil, (index ?? 0) % 5 != 4 else { return nil }
        let players = chosen.filter { $0.0.group == "instrument" || $0.0.group == "piano" }
        guard !players.isEmpty, players.allSatisfy({ $0.1.declaration == nil }) else { return nil }
        let picked = Set(players.map(\.0))
        return rolePreferences(at: instant).first {
            picked.contains($0.role.trait) && !correctedTraits.contains($0.role.trait) && roleLimits.permits(single: $0.role)
        }
    }

    var learnedInstrumentRole: RoleInsight? {
        guard enabled else { return nil }
        let instant = now()
        let scores = ranked(at: instant)
        let chosen = selection(from: scores, at: instant)
        guard suggestedPair(scores, chosen: chosen, at: instant) == nil else { return nil }
        return suggestedRole(chosen, input: Direction(), index: nil, at: instant)
    }

    // Only preferences for *whole* arrangements count. One recording has one
    // vote, even if both liked and replayed. Passive plays and cache entries
    // are never votes. Keep this out of declaredConstraints and LIVE capacity.
    private func suggestedPair(_ scores: [(MusicTrait, Evidence)], chosen: [(MusicTrait, Evidence)],
                               input: Direction = Direction(), index: Int? = nil,
                               at instant: Date) -> (roles: Arrangement, recordings: Int)? {
        guard !input.sessionOnly, input.request.isEmpty, input.piano == nil,
              !input.retainsInstrumental, (index ?? 0) % 5 != 4 else { return nil }
        let parts = chosen.filter { $0.0.group == "instrument" || $0.0.group == "piano" }
        guard !parts.isEmpty, parts.allSatisfy({ $0.1.declaration == nil }) else { return nil }
        let selected = Set(parts.map(\.0))
        let available = Set(scores.compactMap { trait, evidence in
            evidence.usable && evidence.skipDiscount == 0 && evidence.declaration == nil ? trait : nil
        })
        let limits = roleLimits
        let cutoff = instant.addingTimeInterval(-90 * 86_400)
        var votes = [String: Fact]()
        var latest = [String: Fact]()
        var recent: Fact?
        func consider(_ fact: Fact) {
            guard let pair = fact.arrangement, pair.backing != nil,
                  fact.date >= cutoff, fact.date <= instant,
                  fact.newer(than: votes[fact.key]), pair.traits.isSubset(of: fact.traits) else { return }
            votes[fact.key] = fact
            if fact.newer(than: recent) { recent = fact }
        }
        for like in journal.likes.values { consider(like) }
        for fact in journal.behavior where fact.date >= cutoff && fact.date <= instant {
            if latest[fact.key] == nil { latest[fact.key] = fact }
            if fact.signal == .replay { consider(fact) }
        }
        guard votes.count >= 2 else { return nil }
        var groups = [Arrangement: [Fact]]()
        for (key, vote) in votes {
            guard let pair = vote.arrangement, selected.isSubset(of: pair.traits),
                  pair.traits.isSubset(of: available), limits.permits(pair),
                  !correctedArrangements.contains(pair) else { continue }
            if let last = latest[key], takingBreak(from: last, at: instant) { continue }
            groups[pair, default: []].append(vote)
        }
        // Avoid an arbitrary choice between equally well-supported directions.
        guard let (pair, support) = groups.max(by: { $0.value.count < $1.value.count }),
              support.count >= 2, groups.allSatisfy({ $0.key == pair || $0.value.count < support.count }),
              let first = support.map(\.date).min(), let last = support.map(\.date).max(),
              Self.listeningDay(first, calendar: .current) != Self.listeningDay(last, calendar: .current) else { return nil }
        // A different pair deliberately picked just now takes precedence over
        // an old habit. Two distinct new skips put the habit on a short break.
        if let recent, isRecentChoice(recent, at: instant), recent.arrangement != pair { return nil }
        let skips = latest.values.filter {
            $0.arrangement == pair && $0.date >= last && takingBreak(from: $0, at: instant)
        }
        guard skips.count < 2 else { return nil }
        return (pair, support.count)
    }

    // Roles are inseparable. Never fabricate a duet from two unrelated notes,
    // or let an older arrangement reverse a correction to either instrument.
    private func arrangement(from chosen: [(MusicTrait, Evidence)], input: Direction) -> Arrangement? {
        for (_, value) in chosen {
            guard let source = value.declaration, let roles = journal.notes[source].arrangement else { continue }
            if roles.backing == nil {
                if input.vocalLanguage != nil { return nil }
                if let (index, drum) = statedDrums, index < source && drum != .off { return nil }
            }
            for newer in journal.notes.prefix(source + 1) {
                if newer.excludedLeads.contains(roles.lead) { return nil }
                if let backing = roles.backing, newer.excludedBackings.contains(backing) { return nil }
            }
            if roles.traits.allSatisfy({ part in
                chosen.contains { trait, evidence in trait == part && evidence.declaration == source }
            }) { return roles }
        }
        return nil
    }

    // These tags become positive performance instructions in Flash. A
    // newer role veto suppresses them in both prompts and stock selection,
    // whether they came from a pair, a single declaration or a learned tag.
    private func suppressedRoleTrait(_ trait: MusicTrait) -> Bool {
        switch trait {
        case .piano: return roleLimits.leads.contains(.piano)
        case .sparsePiano: return roleLimits.backings.contains(.piano)
        default: return false
        }
    }

    private var statedDrums: (Int, Direction.DrumPart)? {
        guard enabled else { return nil }
        var keepSteady = false
        for (index, note) in journal.notes.enumerated() where note.declared == true {
            if let drums = note.drums { return (index, keepSteady && drums == .clear ? .steady : drums) }
            if note.excluded.contains(.drums) { return (index, .off) }
            if note.drumPaceOnly { keepSteady = true; continue }
            if note.permitted.contains(.drums) || !note.traits.isDisjoint(with: [.drums, .restrainedRhythm]) ||
                note.arrangement.map({ $0.backing == nil }) == true { return nil }
        }
        return nil
    }

    var declaredSettings: SongSettings {
        var settings = SongSettings()
        guard enabled else { return settings }
        for note in journal.notes.reversed() where note.declared == true {
            if note.resetLength {
                settings.seconds = nil
                settings.excluded.lengths.removeAll()
                settings.fullEnding = false
            }
            if note.resetTempo {
                settings.bpm = nil
                settings.excluded.tempos.removeAll()
            }
            settings.overlay(note.settings, instrumental: note.traits.contains(.instrumental))
        }
        // Bind the performance to the surviving explicit band. A newer
        // standalone intensity edit may refine it, but never leak to folk
        // or to a later declaration of another genre.
        settings.intensity = nil
        var latestIntensity: Direction.Intensity?
        var resolvedIntensity = false
        let excluded = excludedTraits
        settings.excludedColors = excludedBandColors
        // Use the newest surviving style, just as ranked() does. If only
        // the companion was vetoed, keep the rock or metal parent.
        for note in journal.notes where note.declared == true {
            if let color = note.bandColor, settings.excludedColors.contains(color) { continue }
            let styles = note.traits.filter { $0.group == "style" }
            if styles.isEmpty {
                if !resolvedIntensity, note.resetIntensity || note.settings.intensity != nil {
                    latestIntensity = note.settings.intensity
                    resolvedIntensity = true
                }
                continue
            }
            guard styles.contains(where: { !excluded.contains($0) }) else { continue }
            if let family = MusicTrait.band(in: styles), !excluded.contains(family) {
                settings.intensity = resolvedIntensity ? latestIntensity : note.settings.intensity
            }
            if let color = note.bandColor, !excluded.contains(color.family),
               color.companion.map(excluded.contains) != true {
                settings.bandColor = color
            }
            break
        }
        settings.vocalForm = settings.vocalForm.resolved
        settings.drums = statedDrums?.1
        return settings
    }

    // Only a surviving explicit instruction can require an individual
    // role. Never derive it from an instrument tag or a pair of past plays.
    private func namedRole(from chosen: [(MusicTrait, Evidence)]) -> InstrumentRole? {
        let sources = chosen.compactMap { trait, evidence -> Int? in
            guard let source = evidence.declaration, journal.notes[source].instrumentRole?.trait == trait else { return nil }
            return source
        }
        guard let source = sources.min(), let role = journal.notes[source].instrumentRole,
              roleLimits.permits(single: role) else { return nil }
        return role
    }

    func declaredConstraints(for input: Direction) -> (traits: Set<MusicTrait>, arrangement: Arrangement?, instrumentRole: InstrumentRole?) {
        guard enabled, !input.sessionOnly, input.request.isEmpty else { return ([], nil, nil) }
        let adjusted = declaredSettings.applying(to: input)
        let chosen = selection(from: ranked(), input: adjusted, includeLearned: false)
        let pair = arrangement(from: chosen, input: adjusted)
        return (Set(chosen.map(\.0)), pair, pair == nil ? namedRole(from: chosen) : nil)
    }

    private static func matches(_ traits: Set<MusicTrait>, trait: MusicTrait) -> Bool {
        traits.contains(trait) || (trait == .vocal && !traits.isDisjoint(with: [.femaleVoice, .maleVoice]))
    }

    static func matches(_ traits: Set<MusicTrait>, requiring required: Set<MusicTrait>,
                        excluding excluded: Set<MusicTrait> = []) -> Bool {
        if !excluded.isEmpty && (traits.isEmpty || !traits.isDisjoint(with: excluded)) { return false }
        // A generic vocal label can represent a duet. Legacy recordings
        // without a voice tag also cannot guarantee a named singer is absent.
        if !singers.isDisjoint(with: excluded),
           traits.contains(.vocal) || (!traits.contains(.instrumental) && traits.isDisjoint(with: singers)) {
            return false
        }
        return required.allSatisfy { matches(traits, trait: $0) }
    }

    private func takingBreak(from event: Fact, at instant: Date) -> Bool {
        event.signal == .skipped && event.date <= instant && instant.timeIntervalSince(event.date) < 3 * 86400 &&
            event.newer(than: activeLike(for: event.key, at: instant))
    }

    // Distinguish a genre that has just been skipped repeatedly from a
    // recording with a lower score for another reason. Unknown labels
    // aren't proof of an alternative. Keep the numeric affinities intact.
    enum StyleRotation {
        case neutral, resting, alternative
    }

    private static func rotation(_ traits: Set<MusicTrait>, cooled: Set<MusicTrait>) -> StyleRotation {
        guard !cooled.isEmpty else { return .neutral }
        let styles = traits.filter { $0.group == "style" }
        guard !styles.isEmpty else { return .neutral }
        if !styles.isDisjoint(with: cooled) { return .resting }
        return cooled.contains(where: { matches(traits, trait: $0) }) ? .neutral : .alternative
    }

    private static func prefersRecentChoice(at index: Int?) -> Bool {
        let slot = (index ?? 0) % 5
        return slot != 2 && slot != 4
    }

    // Let one currently supported cue beat all the incidental historical
    // tags on a different song. Keep those tags as tie-breakers. Explicit
    // constraints and exclusions are handled before this comparison.
    private static func focusWeight(_ chosen: [(MusicTrait, Evidence)], index: Int? = nil) -> Int {
        guard prefersRecentChoice(at: index) else { return 1 }
        return 1 + chosen.filter { $0.1.declaration == nil && !$0.1.inCurrentFocus }.count
    }

    // The current choice is already scoped to six hours and excludes
    // corrected or withdrawn signals. Count only cues actually selected
    // for this turn, never all metadata from a liked song.
    private static func currentCues(_ chosen: [(MusicTrait, Evidence)], index: Int? = nil) -> [MusicTrait] {
        guard prefersRecentChoice(at: index) else { return [] }
        return chosen.compactMap { $0.1.inCurrentFocus ? $0.0 : nil }
    }

    private static func focusMatches(_ cues: [MusicTrait], in traits: Set<MusicTrait>) -> Int {
        cues.reduce(0) { $0 + (matches(traits, trait: $1) ? 1 : 0) }
    }

    /// Shortlist by the bounded catalog before opening WAV files. A learned
    /// taste only changes the order, never the eligibility of a new recording.
    var preferredOpeningKeys: Set<String> {
        guard enabled, !journal.catalog.isEmpty else { return [] }
        let instant = now()
        let scores = ranked(at: instant)
        let settings = declaredSettings
        let input = settings.applying(to: Direction())
        let chosen = selection(from: scores, input: input, at: instant)
        let stated = Set(chosen.compactMap { $0.1.declaration == nil ? nil : $0.0 })
        let excluded = excludedTraits
        let roles = arrangement(from: chosen, input: input)
        let single = roles == nil ? namedRole(from: chosen) : nil
        let rejected = rejectedArrangements(unlessDeclared: roles)
        let limits = roleLimits
        let suggestion = suggestedPair(scores, chosen: chosen, at: instant)?.roles
        let preferredRole = suggestion == nil ? suggestedRole(chosen, input: input, index: 0, at: instant)?.role : nil
        let preferredBand = suggestedBand(chosen, input: input, index: 0, at: instant)?.color
        let performance = suggestedPerformance(chosen, input: input, index: 0, at: instant, color: preferredBand)?.style
        var eligible = journal.catalog.filter { entry in
            settings.accepts(entry.recording, traits: entry.traits, requiring: stated) &&
                limits.permits(single: entry.recording?.instrumentRole) &&
                single?.matches(entry.arrangement, submitted: entry.recording?.instrumentRole) != false &&
                limits.permits(entry.arrangement, traits: entry.traits) &&
                limits.permits(backing: entry.plannedBacking ?? [], requiring: stated, excluding: excluded) &&
                entry.arrangement.map { !rejected.contains($0) } != false &&
                (roles == nil || entry.arrangement == roles) &&
                Self.matches(entry.traits, requiring: stated, excluding: excluded)
        }
        var unchecked = Set(eligible.map(\.key))
        for event in journal.behavior where event.date <= instant && unchecked.remove(event.key) != nil {
            if takingBreak(from: event, at: instant) { eligible.removeAll { $0.key == event.key } }
            if unchecked.isEmpty { break }
        }
        // This is the four-file opening shortlist, not a ban. Let a
        // contrasting take through even if it lacks incidental preferences.
        let heard = heardKeys(at: instant)
        let cooled = scores.filter { $0.1.skipDiscount > 0 }
        let discouraged = Set(cooled.map(\.0))
        var rotating = false
        if discouraged.contains(where: { $0.group == "style" }),
           eligible.contains(where: { !heard.contains($0.key) && Self.rotation($0.traits, cooled: discouraged) == .alternative }) {
            let count = eligible.count
            eligible.removeAll { Self.rotation($0.traits, cooled: discouraged) == .resting }
            rotating = eligible.count != count
        }
        // An exact setting (for example 96 BPM) still leaves a choice
        // between recordings that satisfy it. Bring the closest current
        // match through the four-file shortlist before breaking ties.
        let focus = Self.currentCues(chosen)
        if !focus.isEmpty {
            func overlap(_ item: Fact) -> Int {
                guard !heard.contains(item.key),
                      !discouraged.contains(where: { Self.matches(item.traits, trait: $0) }) else { return 0 }
                return Self.focusMatches(focus, in: item.traits)
            }
            if let best = eligible.map(overlap).max(), best > 0 {
                eligible.removeAll { overlap($0) < best }
            }
        }
        // Keep the set of otherwise preferred programmes intact. Only
        // prioritise within an equivalent vocal group; never put a singer
        // ahead of instrumental material just to match a language.
        func opening(_ keys: Set<String>) -> Set<String> {
            guard !keys.isEmpty else { return keys }
            var preferred = keys
            let tied = eligible.filter { keys.contains($0.key) &&
                !heard.contains($0.key) && activeLike(for: $0.key, at: instant) == nil }
            if let preferredRole {
                // Bring an older matching WAV through the first shelf scan
                // without dropping other musical palettes from the shortlist.
                let matches = tied.filter { preferredRole.matches($0.arrangement, submitted: $0.recording?.instrumentRole) }
                for peer in tied where !preferredRole.matches(peer.arrangement, submitted: peer.recording?.instrumentRole) {
                    if matches.contains(where: { $0.traits == peer.traits }) { preferred.remove(peer.key) }
                }
            }
            if let preferredBand {
                let peers = tied.filter { preferred.contains($0.key) && $0.traits.contains(preferredBand.family) }
                let matching = peers.filter { $0.recording?.bandColor == preferredBand }
                if !matching.isEmpty {
                    preferred.subtract(peers.filter { $0.recording?.bandColor != preferredBand }.map(\.key))
                }
            }
            if let performance {
                let peers = tied.filter { preferred.contains($0.key) && $0.traits.contains(performance.family) }
                if peers.contains(where: { $0.recording?.bandStyle == performance }) {
                    preferred.subtract(peers.filter { $0.recording?.bandStyle != performance }.map(\.key))
                }
            }
            if settings.language == nil, settings.excluded.languages.isEmpty, let language = inferredLanguage?.language {
                let voices = tied.filter { preferred.contains($0.key) && Self.singleSinger($0.traits) }
                let matching = voices.filter { $0.recording?.language == language }
                let groups = Set(matching.map(ListeningContext.init))
                preferred.subtract(voices.compactMap {
                    $0.recording?.language != language && groups.contains(ListeningContext($0)) ? $0.key : nil
                })
            }
            // The first shelf pass only sees four files. Make sure a
            // genuinely equivalent older match can reach the player.
            if let center = tempoPreference(for: input)?.bpm {
                struct Group: Hashable {
                    let context: ListeningContext
                    let language: Direction.VocalLanguage?
                    let preset: ACEControls.Preset?
                }
                let options = tied.filter { preferred.contains($0.key) && !$0.traits.isEmpty }
                let groups = Dictionary(grouping: options) {
                    Group(context: ListeningContext($0), language: $0.recording?.language, preset: $0.preset)
                }
                for peers in groups.values where peers.count > 1 {
                    let distance = { (fact: Fact) in TempoInsight.distance(fact.recording?.bpm, from: center) }
                    guard let nearest = peers.map(distance).min(), nearest <= 4 else { continue }
                    preferred.subtract(peers.filter { distance($0) > nearest }.map(\.key))
                }
            }
            return preferred
        }
        if settings != SongSettings() || (!stated.isEmpty && suggestion == nil && !chosen.contains(where: { $0.1.inCurrentFocus })) {
            return opening(Set(eligible.map(\.key)))
        }
        // The first pass opens at most four files. A corrected arrangement
        // alone is enough to prioritize eligible older takes in this pass.
        let fallback: Set<String> = !rotating && excluded.isEmpty && limits.isEmpty && rejected.isEmpty ? [] : Set(eligible.map(\.key))
        guard !chosen.isEmpty || !cooled.isEmpty else { return fallback }
        let priority = Self.focusWeight(chosen)
        let candidates = eligible.map { item in
            var matches = 0
            for (trait, evidence) in chosen where Self.matches(item.traits, trait: trait) {
                matches += evidence.inCurrentFocus ? priority : 1
            }
            let skips = cooled.filter { Self.matches(item.traits, trait: $0.0) }.count
            let exact = suggestion != nil && item.arrangement == suggestion
            return (item.key, (matches - skips) * 2 + (exact ? 1 : 0))
        }
        guard let best = candidates.map(\.1).max(), best > 0 || candidates.contains(where: { $0.1 < best })
            else { return fallback }
        return opening(Set(candidates.filter { $0.1 == best }.map(\.0)))
    }

    var insights: [Insight] {
        var seen = Set<String>()
        let scores = ranked()
        let declared = Set(selection(from: scores, includeLearned: false).map(\.0))
        return scores.compactMap { trait, value in
            if value.declaration != nil && !declared.contains(trait) { return nil }
            guard value.declaration != nil || ((value.deliberate || value.inferred) && value.score >= 0.25) else { return nil }
            if ["piano", "voice", "tempo"].contains(trait.group),
               !seen.insert(trait.group).inserted { return nil }
            return value.insight(trait)
        }
    }

    // Only an explicit request for variety may look beyond the usual genre.
    // Reuse the same evidence, corrections and recent skips as normal listening.
    // Previewing never consumes an option. Earlier choices are most recent first.
    func differentStyle(for base: Direction, avoiding current: Set<MusicTrait>,
                        recent: [MusicTrait]) -> MusicTrait? {
        let parsed = MusicTrait.parse(MusicTrait.globalClauses(in: base.request))
        let scores = enabled && !base.sessionOnly ? ranked(exploringStyles: true) : []
        let styles = scores.filter { $0.0.group == "style" }
        let cooling = Set(styles.filter { $0.1.skipDiscount > 0 }.map(\.0))
        let excluded = current.union(parsed.excluded).union(excludedTraits).union(cooling)
        let preferred = styles.filter { $0.1.usable }.map(\.0)
        let alternatives: [MusicTrait]
        if base.bpm <= 72 || parsed.traits.contains(.restrainedRhythm) {
            alternatives = [.classical, .folk, .ambient, .jazz, .electronic, .rock]
        } else if base.bpm >= 96 {
            alternatives = [.jazz, .electronic, .folk, .rock, .classical, .ambient]
        } else {
            alternatives = [.folk, .jazz, .classical, .ambient, .electronic, .rock]
        }
        let eligible = (preferred + alternatives).filter { !excluded.contains($0) }
        if let fresh = eligible.first(where: { !recent.contains($0) }) { return fresh }
        // With a narrow set of permitted styles, recycle the least recent
        // choice only after exhausting the set. Never relax a ban.
        return eligible.max { (recent.firstIndex(of: $0) ?? 0) < (recent.firstIndex(of: $1) ?? 0) }
    }

    // A free-text edit can already contain a story or a private arrangement.
    // Carry over hard exclusions without adding learned players to that edit.
    func styleContext(from current: Direction, adjustments: String, playingBPM: Int? = nil) -> Direction {
        var base = personalized(current, index: 0, flash: true) ?? current
        if enabled, base == current, !journal.notes.isEmpty {
            let parts = MusicTrait.globalClauses(in: current.request)
            let heard = MusicTrait.parse(parts)
            let required = declaredTraits
            if required.contains(.noPiano), current.piano == nil { base.piano = .off }
            var missing = [String]()
            let sectionVoices = current.sectionVocals
            let singing = current.vocalLanguage != nil || current.vocalOpening == .singFirst ||
                !sectionVoices.isEmpty || !heard.traits.isDisjoint(with: [.femaleVoice, .maleVoice, .vocal])
            if required.contains(.instrumental), !singing, !heard.traits.contains(.instrumental) {
                missing.append("纯音乐")
            }
            let vetoes = excludedTraits.subtracting(heard.excluded).subtracting(heard.traits)
                .subtracting(heard.rejectedSingers).subtracting(sectionVoices)
            for trait in MusicTrait.allCases where vetoes.contains(trait) {
                if trait == .vocal && singing { continue }
                missing.append("不要" + trait.title)
            }
            let limits = roleLimits
            for lead in [true, false] {
                let names = parts.components(separatedBy: "，").compactMap {
                    Direction.roleInstrument(in: $0, lead: lead).flatMap { InstrumentPart($0) }
                }
                let banned = lead ? limits.leads : limits.backings
                for part in banned.subtracting(names).map(\.rawValue).sorted() {
                    missing.append("不要" + part + (lead ? "主奏" : "伴奏"))
                }
            }
            let existing = Set(parts.components(separatedBy: "，"))
            base.request = (missing.filter { !existing.contains($0) } + [current.request])
                .filter { !$0.isEmpty }.joined(separator: "，")
        }
        guard !adjustments.isEmpty else { return base }
        if let playingBPM {
            base.targetBPM = playingBPM
            return refineFlash(adjustments, from: base, playingBPM: playingBPM).value
        }
        return base.adjustFlash(adjustments)
    }

    // Resolve only local refinements against an existing recipe. This value is
    // for playback, not for addNote: never turn an inherited part into a vote.
    func refineFlash(_ text: String, from current: Direction, temporary: Bool = false,
                     playingBPM: Int? = nil, playingSeconds: Int? = nil) -> (value: Direction, borrowed: Bool, tempoAnchor: Int?) {
        let instruction = MusicInstruction(text)
        if instruction.bandChoice {
            guard let choice = instruction.bandSelection(from: current, preferred: declaredTraits, excluding: excludedTraits)
            else { return (current, false, nil) }
            if choice != instruction.text {
                let result = refineFlash("这次，" + choice, from: current, temporary: true,
                                         playingBPM: playingBPM, playingSeconds: playingSeconds)
                return (result.value, true, result.tempoAnchor)
            }
        }
        // Use the same starting point for a direct band request and the
        // transient half of “remember folk, but play metal tonight”.
        // Recover declared controls and the singer, not the old piano
        // arrangement or its tempo. Explicit controls in this turn follow.
        func bandBase(_ value: Direction) -> Direction {
            guard enabled, current.request.isEmpty, !current.sessionOnly else { return value }
            var settings = declaredSettings
            settings.bpm = nil
            var base = settings.applying(to: value)
            if let voice = Direction.voice(in: declaredTraits) { base.request = voice.cue }
            return base
        }
        if let split = instruction.mixed {
            let local = MusicInstruction(split.temporary)
            let changesBand = Direction.requestsBand(local.text)
            let base: Direction
            if changesBand { base = bandBase(current) }
            else if declaredSettings != .init() && current.request.isEmpty && !current.sessionOnly {
                base = personalized(current, index: 0, flash: true, declarationsOnly: true) ?? current
            } else { base = current }
            let declared = base.adjustFlash(split.preference, playingSeconds: playingSeconds)
            if changesBand {
                let result = refineFlash(split.temporary, from: declared, temporary: true,
                                         playingBPM: playingBPM, playingSeconds: playingSeconds)
                return (result.value, base != current || result.borrowed, result.tempoAnchor)
            }
            // Treat the temporary clause as an edit on the declared music.
            // A relative tempo still starts at the playing take unless the
            // listener supplied a new tempo. Keep the anchor out of the note.
            if let playingBPM, Direction.relativeTempo(split.temporary) ||
                Direction.holdsTempo(MusicInstruction(split.temporary).text) {
                return refineFlash(split.temporary, from: declared, temporary: true, playingBPM: playingBPM,
                                   playingSeconds: playingSeconds)
            }
            return (declared.adjustFlash(split.temporary, playingSeconds: playingSeconds), base != current, nil)
        }
        let edit = Direction.currentEdit(instruction.text) ?? instruction.text
        if let playingBPM, Direction.holdsTempo(edit),
           current.targetBPM == nil || (Direction.correctsTempo(edit) && current.targetBPM != playingBPM) {
            var fixed = current
            fixed.targetBPM = playingBPM
            fixed.feel = nil
            fixed.intensityTempo = nil
            let result = refineFlash(text, from: fixed, temporary: temporary, playingSeconds: playingSeconds)
            return (result.value, result.borrowed, playingBPM)
        }
        var direct = current.adjustFlash(text, playingSeconds: playingSeconds)
        if let playingBPM, current.targetBPM == nil, direct.targetBPM == nil,
           direct.intensity != nil, Direction.changesIntensity(edit), !Direction.relativeTempo(edit),
           current.intensity != nil || Direction.requestsBand(current.request),
           MusicTrait.band(in: MusicTrait.learnable(from: current.request)) ==
            MusicTrait.band(in: MusicTrait.learnable(from: direct.request)) {
            // Do not pin an automatic band tempo to unrelated future styles.
            direct.intensityTempo = playingBPM
            return (direct, false, playingBPM)
        }
        // Relative instructions describe movement, not the resulting
        // tempo. Keep a 60 -> 66 BPM take out of the brisk profile.
        let relative = Direction.relativeTempo(edit)
        func consistentTempo(_ value: Direction) -> Direction {
            var adjusted = value
            if relative, let target = adjusted.targetBPM,
               (target <= 72 && adjusted.feel == .brisk || target >= 96 && adjusted.feel == .calm) {
                adjusted.feel = nil
            }
            return adjusted
        }
        if Direction.requestsBand(edit) {
            // A deliberate genre switch is not a refinement of a guessed
            // acoustic ensemble. Keep the current controls and explicit
            // exclusions, not the listener's usual ballad tempo or piano bed.
            // "Metal, a little faster" needs the old tempo, not the
            // automatically chosen piano solo. Keep explicit session roles.
            var base = current
            let priorTempo = enabled && current.request.isEmpty && !current.sessionOnly ? declaredSettings.bpm : nil
            let anchor = relative && current.targetBPM == nil && current.feel == nil ? (playingBPM ?? priorTempo) : nil
            if let anchor { base.targetBPM = anchor }
            guard enabled, !current.sessionOnly else {
                return (consistentTempo(base.adjustFlash(text, playingSeconds: playingSeconds)), false, anchor)
            }
            base = bandBase(base)
            let present = MusicTrait.parse(MusicTrait.globalClauses(in: current.request))
            let vetoes = excludedTraits.subtracting(present.traits).subtracting(present.excluded)
            let activeColors = excludedBandColors.subtracting(Piece.BandColor.vetoes(in: base.request))
            let exclusions = MusicTrait.allCases.filter(vetoes.contains).map { "不要" + $0.title } +
                Piece.BandColor.allCases.filter(activeColors.contains).map { "不要" + $0.rawValue }
            base.request = (exclusions + [base.request]).filter { !$0.isEmpty }.joined(separator: "，")
            if declaredTraits.contains(.noPiano), current.piano == nil { base.piano = .off }
            let result = base.adjustFlash(text, playingSeconds: playingSeconds)
            return (consistentTempo(result), result != direct, anchor)
        }
        if instruction.scope == .preference, current.request.isEmpty, !current.sessionOnly,
           (declaredSettings != .init() && Direction.refinesMusic(edit)) ||
           InstrumentReplacement.joined(MusicInstruction.clauses(edit, separatedBy: CharacterSet(charactersIn: "，,。;；！!\n")))
                .contains(where: { InstrumentReplacement($0)?.cancelled == false ||
                    Direction.SectionReplacement($0)?.cancelled == false }),
           let declared = personalized(current, index: 0, flash: true, declarationsOnly: true) {
            // Do not borrow a guessed arrangement for a permanent correction.
            let result = declared.adjustFlash(text, playingSeconds: playingSeconds)
            return (result, result != direct, nil)
        }
        guard instruction.scope != .preference,
              Direction.refinesMusic(edit) else { return (direct, false, nil) }
        let piano = Direction.PianoTouch(edit) != nil
        guard relative || piano || Direction.hasRoleEdit(edit) || direct.ace != current.ace ||
                direct.piano == .off || temporary || instruction.scope == .session ||
                !direct.request.isEmpty || direct == current else { return (direct, false, nil) }
        // Repeating a BPM must not freeze today's automatic suggestion
        // into every later take. A private, self-contained numeric edit
        // can inherit standing rules but not a guessed singer or genre.
        let fixed = direct.onlyFixedControls && Direction.setsOnlyFixedControls(edit)
        if fixed && !temporary && instruction.scope != .session { return (direct, false, nil) }
        // Bind the requested singer, not a snapshot of the inferred band.
        // Keep actual declarations here; a voice-only programme can choose
        // a different arrangement at each subsequent playback boundary.
        let voiceOnly = direct.voiceWithControls.map {
            Direction.setsOnlyFixedControls(edit, voice: $0)
        } ?? false
        // Do not revive a different profile in the middle of a private edit.
        // One stable pick also avoids a random exploration slot changing the
        // interpretation between the editor preview and the submitted request.
        let context = personalized(current, index: 0, flash: true, declarationsOnly: fixed || voiceOnly,
                                   useInferredPreset: Direction.controlEdits(in: text).isEmpty)
        var base = context ?? current
        if relative, current.targetBPM == nil, current.feel == nil, let playingBPM {
            base.targetBPM = playingBPM
        }
        // The next relative step can already have all the context it needs.
        // Check its feedback label even when no new profile fields were added.
        if current.request.isEmpty && context != nil {
            base.markBorrowedArrangement()
        }
        let adjusted = consistentTempo(base == current ? direct : base.adjustFlash(text, playingSeconds: playingSeconds))
        // Keep the starting point of a relative edit stable if the profile
        // changes later. Subsequent steps still follow the preceding edit.
        let anchor = relative && current.targetBPM == nil && current.feel == nil ? base.bpm : nil
        return (adjusted, adjusted != direct, anchor)
    }

    // A preference can break a tie but never disqualifies stock. A fixed
    // seed or a free description should produce its own intended performance.
    func tempoPreference(for input: Direction) -> TempoInsight? {
        guard !input.sessionOnly, input.targetBPM == nil, input.feel == nil,
              input.excluded.tempos.isEmpty, input.ace.seed == nil, input.lyricSheet == nil,
              let insight = inferredTempo else { return nil }
        if !input.request.isEmpty, Direction(request: input.request).simpleVoiceChoice == nil {
            // Adjusting only the drum mix does not ask for a new tempo.
            // Do not extend this exception to free-form or sectional music.
            let parts = MusicInstruction.clauses(input.request, separatedBy: CharacterSet(charactersIn: "，"))
            guard input.drumPart != nil, parts.allSatisfy({
                Direction.DrumPart.parse($0) != nil || Direction.DrumPart.restraint($0) ||
                    Direction(request: $0).simpleVoiceChoice != nil
            }) else { return nil }
        }
        let stated = declaredSettings
        guard stated.bpm == nil, stated.excluded.tempos.isEmpty else { return nil }
        // Avoid a second scoring pass during queue display when there
        // has never been a declared tempo or an explicit tempo veto.
        if journal.notes.contains(where: { $0.declared == true &&
            (!$0.traits.isDisjoint(with: [.calm, .brisk]) || !$0.excluded.isDisjoint(with: [.calm, .brisk])) }),
           !declaredTraits.isDisjoint(with: [.calm, .brisk]) || !excludedTraits.isDisjoint(with: [.calm, .brisk]) {
            return nil
        }
        return insight
    }

    // A standing veto is already enforced on the shelf and in the prompt.
    // Ignore its canonical cue only to decide if the genre is still open.
    // Preserve the original request through selection and submission.
    func adaptsAroundVoice(_ input: Direction) -> Bool {
        guard !input.sessionOnly, !input.request.isEmpty else { return false }
        if input.voiceWithControls != nil { return true }
        guard input.request.contains("不要") else { return false }
        let inherited = Set(excludedTraits.map { "不要" + $0.title })
        guard !inherited.isEmpty else { return false }
        var rest = input
        rest.request = MusicInstruction.clauses(input.request, separatedBy: CharacterSet(charactersIn: "，"))
            .filter { !inherited.contains($0) }.joined(separator: "，")
        return rest.voiceWithControls != nil
    }

    /// Use only known musical attributes, never replay a user's historical text.
    /// Leave every fifth slot open to discovery. A free-form instruction controls
    /// the whole prompt; structured instructions reserve their own dimensions.
    func personalized(_ input: Direction, index: Int, flash: Bool, local: Bool = true,
                      declarationsOnly: Bool = false, useInferredPreset: Bool = true) -> Direction? {
        guard enabled, !input.sessionOnly, !input.retainsInstrumental else { return nil }
        if !input.request.isEmpty {
            // A form is conditional on singing. It supplies neither a voice
            // nor lyrics, and a current edit overrides just its own axis.
            guard flash, local else { return nil }
            var value = input
            // Compose the other dimensions at this slot, and apply the
            // user's vocal instruction last. The neutral request is empty,
            // so this takes the automatic path exactly once. Keep inferred
            // choices on the take, out of the editable direction and journal.
            if !declarationsOnly, index % 5 != 4, adaptsAroundVoice(input) {
                var base = input
                base.request = ""
                if var suggestion = personalized(base, index: index, flash: true, useInferredPreset: useInferredPreset) {
                    suggestion.markBorrowedArrangement()
                    value = suggestion.adjustFlash(input.request)
                }
            }
            let stated = declaredSettings
            value.vocalForm = stated.vocalForm
            value.vocalForm.overlay(input.vocalForm)
            if !declarationsOnly, index % 5 != 4 {
                value.suggestedBPM = tempoPreference(for: input)?.suggestion(at: index)
            }
            // Only a plain singer choice may borrow a preferred language.
            guard !declarationsOnly, input.vocalLanguage == nil, input.excluded.languages.isEmpty,
                  let voice = Direction(request: input.request).simpleVoiceChoice, voice != .instrumental
                else { return value == input ? nil : value }
            value.vocalLanguage = stated.language
            value.excluded.languages = stated.excluded.languages
            if index % 5 != 4, value.vocalLanguage == nil, value.excluded.languages.isEmpty {
                value.suggestedLanguage = inferredLanguage?.language
            }
            return value == input ? nil : value
        }
        let defaults = flash && local ? declaredSettings : SongSettings()
        let context = flash && local ? defaults.applying(to: input) : input
        var adjusted = context
        let instant = now()
        let scores = ranked(at: instant)
        var chosen = selection(from: scores, input: context, flash: flash, includeLearned: !declarationsOnly && index % 5 != 4,
                               index: index, at: instant)
        let inferredBand = flash && local && !declarationsOnly
            ? suggestedBand(chosen, input: context, index: index, at: instant)?.color : nil
        let performance = flash && local && !declarationsOnly
            ? suggestedPerformance(chosen, input: context, index: index, at: instant, color: inferredBand) : nil
        let declaredBand = flash && local && chosen.contains { trait, evidence in
            (trait == .rock || trait == .metal) && evidence.declaration != nil
        }
        if declaredBand {
            chosen.removeAll { trait, evidence in
                evidence.declaration == nil && [.calm, .piano, .sparsePiano, .restrainedRhythm].contains(trait)
            }
        }
        let declared = flash ? arrangement(from: chosen, input: context) : nil
        let named = flash && local && declared == nil ? namedRole(from: chosen) : nil
        let roles = declared ?? (flash && local && !declarationsOnly && named == nil ? suggestedPair(scores, chosen: chosen, input: context,
                                                                index: index, at: instant)?.roles : nil)
        let single = named ?? (flash && local && !declarationsOnly && roles == nil
            ? suggestedRole(chosen, input: context, index: index, at: instant)?.role : nil)
        if let roles { adjusted.request = roles.cue }
        if let single {
            adjusted.request = single.cue
            adjusted.suggestedLead = named == nil && single.lead
        }
        let drum = flash ? statedDrums?.1 : nil
        for (trait, evidence) in chosen {
            if let drum, trait == .drums || trait == .restrainedRhythm {
                if trait == .drums || drum == .soft {
                    adjusted.request += (adjusted.request.isEmpty ? "" : "，") + drum.cue
                }
                continue
            }
            if single?.trait == trait && trait.group == "instrument" { continue }
            if let roles {
                if trait.group == "instrument" && roles.traits.contains(trait) { continue }
                if trait.group == "voice" && evidence.declaration == nil &&
                    (declared != nil || trait == .instrumental) { continue }
            }
            switch trait {
            case .piano: adjusted.piano = .more
            case .sparsePiano: adjusted.piano = .less
            case .noPiano: adjusted.piano = .off
            case .calm: adjusted.feel = .calm
            case .brisk: adjusted.feel = .brisk
            default:
                // The broad strings tag is suitable for ranking, but an
                // explicitly requested violin must survive a cold start.
                let named = evidence.declaration.flatMap { index in
                    journal.notes[index].replacements.last { $0.target.trait == trait }?.target
                }
                let style = evidence.declaration == nil ? inferredBand : defaults.bandColor
                let specific = style?.family == trait ? style : nil
                if let performance, performance.style.family == trait {
                    adjusted.intensity = performance.style.intensity
                }
                if local, flash, specific == nil, adjusted.intensity == nil, evidence.declaration == nil,
                   trait == .rock || trait == .metal {
                    // Liking a variant before it reaches the threshold, or
                    // dismissing it, is not an instruction to play harder.
                    // A deliberate choice of a known full-band take can
                    // still bring back the energetic treatment.
                    let choice = evidence.latestChoice?.chosenBand
                    if choice?.family != trait || choice?.color != nil || choice?.performance != .standard {
                        adjusted.suggestedBand = trait
                    }
                }
                let cue = specific?.rawValue ?? named.map { "加入" + $0.rawValue } ?? trait.cue
                adjusted.request += (adjusted.request.isEmpty ? "" : "，") + cue
            }
        }
        if flash {
            let excluded = excludedTraits
            for color in Piece.BandColor.allCases where defaults.excludedColors.contains(color) {
                adjusted.request += (adjusted.request.isEmpty ? "" : "，") + "不要" + color.rawValue
            }
            for trait in MusicTrait.allCases where excluded.contains(trait) {
                if excluded.contains(.vocal), Self.singers.contains(trait) { continue }
                adjusted.request += (adjusted.request.isEmpty ? "" : "，") + "不要" + trait.title
            }
            if declared == nil {
                for part in roleLimits.leads {
                    adjusted.request += (adjusted.request.isEmpty ? "" : "，") + "不要" + part.rawValue + "主奏"
                }
                for part in roleLimits.backings {
                    adjusted.request += (adjusted.request.isEmpty ? "" : "，") + "不要" + part.rawValue + "伴奏"
                }
            }
            // A permanent passage edit is conditional on the stated cast
            // still being in use. It never votes for an instrument or adds
            // one to a different arrangement. Replay only typed values.
            let statedPiano = chosen.contains { trait, evidence in
                evidence.declaration != nil && (trait == .piano || trait == .sparsePiano)
            }
            if local, declared != nil || (roles == nil && statedPiano) {
                let limits = roleLimits
                var active = [Direction.SectionReplacement]()
                for note in journal.notes.reversed() {
                    if note.arrangement != nil { active.removeAll() }
                    for edit in note.sectionChanges {
                        let previous = active.last { $0.section == edit.section &&
                            ($0.target == edit.source || $0.source == edit.source) }
                        let source = previous?.source ?? edit.source
                        let lead = declared?.lead == source
                        let role = declared.map { lead ? ($0.backing == nil ? "独奏" : "主奏") : "伴奏" }
                        guard lead || declared?.backing == source || (declared == nil && source == .piano),
                              edit.role == nil || edit.role == role else { continue }
                        active.removeAll { $0.section == edit.section && $0.source == source }
                        guard edit.target != source, edit.target != (lead ? declared?.backing : declared?.lead),
                              !excluded.contains(edit.target.trait), !(edit.target == .piano && adjusted.piano == .off),
                              !(lead ? limits.leads : limits.backings).contains(edit.target) else { continue }
                        active.append(.init(edit.section, from: source, to: edit.target, role: role))
                    }
                }
                for edit in active { adjusted.request += "，" + edit.text }
            }
        }
        if flash && local {
            if !declaredBand, !declarationsOnly, index % 5 != 4, let insight = tempoPreference(for: input),
               let suggestion = insight.suggestion(at: index) {
                // An isolated outlier can be the only tagged tempo when
                // most choices fall between the slow and fast cutoffs.
                // Prefer the cluster unless a current focus or time-of-day
                // pattern is actively steering this position.
                switch adjusted.feel {
                case .calm where insight.bpm <= 72: adjusted.suggestedBPM = min(suggestion, 72)
                case .brisk where insight.bpm >= 96: adjusted.suggestedBPM = max(suggestion, 96)
                case nil: adjusted.suggestedBPM = suggestion
                case .some(let feel):
                    let trait: MusicTrait = feel == .calm ? .calm : .brisk
                    let current = index % 5 != 2 && (chosen.contains { $0.0 == trait && $0.1.inCurrentFocus } ||
                        currentTimePattern?.traits.contains(trait) == true)
                    if !current {
                        adjusted.feel = nil
                        adjusted.suggestedBPM = suggestion
                    }
                }
            }
            if !declarationsOnly, index % 5 != 4, adjusted.vocalLanguage == nil,
               adjusted.excluded.languages.isEmpty, !Direction.hasSections(adjusted.request),
               !adjusted.retainsInstrumental, !chosen.contains(where: { $0.0 == .instrumental }) {
                adjusted.suggestedLanguage = inferredLanguage?.language
            }
            if useInferredPreset, !declarationsOnly, index % 5 != 4, input.ace == ACEControls(),
               !declaredSampling, let edit = inferredPreset?.edit {
                adjusted.ace.apply(edit)
            }
            // Only automatic, undeclared band and player choices are eligible.
            // A direct request, a declared player or role retains the score.
            if !declarationsOnly, input == Direction(), !declaredBand, roles == nil, single == nil,
               adjusted.intensity == nil, adjusted.suggestedBand == nil, inferredBand == nil,
               let family = chosen.first(where: { $0.0 == .metal || $0.0 == .rock })?.0,
               let established = performanceEvidence(for: family, at: instant),
               established.style.performance == .standard, established.style.color == nil,
               chosen.contains(where: { $0.0 == .guitar || $0.0 == .bass }),
               chosen.allSatisfy({ trait, evidence in
                   guard evidence.declaration == nil else { return false }
                   guard trait.group == "style" || trait.group == "instrument" else { return true }
                   return evidence.noteDays.isEmpty && evidence.likes + evidence.replays > 0 &&
                       evidence.insight(trait).established
               }) {
                adjusted.inferredBandPlayers = true
            }
            // Reconstruct declared variation and repetition separately from
            // musical traits. A numeric experiment is never a taste vote.
            var defaults = ACEControls()
            for note in journal.notes.reversed() where note.declared == true {
                for edit in note.musicalEdits { defaults.apply(edit) }
            }
            if adjusted.ace == ACEControls() {
                adjusted.ace = defaults
            } else {
                for (stage, settings) in defaults.sampling {
                    for (key, value) in settings where adjusted.ace.sampling[stage]?[key] == nil {
                        adjusted.ace.apply(.sample(stage, key, value))
                    }
                }
            }
        }
        return adjusted == input ? nil : adjusted
    }

    // Exact-recording likes also work for legacy WAVs without known musical tags.
    func affinity(for key: String, traits: Set<MusicTrait>) -> Double {
        affinities(for: [(key, traits)])[0]
    }

    /// One profile snapshot and timestamp for the entire queue, in input order.
    func affinities(for tracks: [(key: String, traits: Set<MusicTrait>)], input: Direction = Direction(),
                    index: Int? = nil) -> [Double] {
        affinities(forRecordings: tracks.map { ($0.key, $0.traits, arrangement(for: $0.key)) },
                   input: input, index: index)
    }

    func affinities(forRecordings tracks: [(key: String, traits: Set<MusicTrait>, arrangement: Arrangement?)],
                    input: Direction = Direction(), index: Int? = nil,
                    currentExclusions: Set<MusicTrait>? = nil) -> [Double] {
        recordingRanks(tracks, input: input, index: index, currentExclusions: currentExclusions).map(\.score)
    }

    // The total alone cannot tell whether a take is suitable for discovery.
    // For instance, an explicit instrumental preference can outweigh a run of
    // skips of a particular genre. Keep that signal in the same score snapshot.
    struct RecordingRank {
        let score: Double
        let cooling: Bool
        var rotation: StyleRotation = .neutral
        var focusMatches = 0
        var roleMatch = false
        var bandMatch = false
        var performanceMatch = false
    }

    func recordingRanks(_ tracks: [(key: String, traits: Set<MusicTrait>, arrangement: Arrangement?)],
                        input: Direction, index: Int?, currentExclusions: Set<MusicTrait>?,
                        submittedRoles: [String: InstrumentRole] = [:],
                        submittedBands: [String: Piece.BandStyle] = [:]) -> [RecordingRank] {
        guard enabled, !tracks.isEmpty else {
            return Array(repeating: RecordingRank(score: 0, cooling: false), count: tracks.count)
        }
        let instant = now()
        let scores = ranked(at: instant)
        // An explicit singer can temporarily override a standing veto.
        // Rank the eligible tracks by the rest of the listener's feedback.
        let excluded = currentExclusions ?? excludedTraits
        let chosen = selection(from: scores, input: input, index: index, at: instant)
        let priority = Double(Self.focusWeight(chosen, index: index))
        let suggestion = suggestedPair(scores, chosen: chosen, input: input, index: index, at: instant)?.roles
        let preferredRole = suggestion == nil ? suggestedRole(chosen, input: input, index: index, at: instant)?.role : nil
        let preferredBand = suggestedBand(chosen, input: input, index: index, at: instant)?.color
        let performance = suggestedPerformance(chosen, input: input, index: index, at: instant, color: preferredBand)?.style
        let automaticSelection = input.request.isEmpty && !input.sessionOnly
        let adaptiveVoice = adaptsAroundVoice(input)
        let focus = automaticSelection || adaptiveVoice ? Self.currentCues(chosen, index: index) : []
        let limits = automaticSelection ? roleLimits : RoleLimits()
        let rejected = automaticSelection ? rejectedArrangements(unlessDeclared: arrangement(from: chosen, input: input)) : []
        let cooled = scores.filter { trait, value in
            value.skipDiscount > 0 && (input.feel == nil || trait.group != "tempo") &&
                (input.piano == nil || trait.group != "piano")
        }
        // The deck has already verified the requested parameters and voice
        // on every candidate. Within that set a shared singer or old heart
        // must not undo a style break. Do not infer freedom from free text.
        let rotating = cooled.contains { $0.0.group == "style" } &&
            !input.sessionOnly && !input.retainsInstrumental && input.lyricSheet == nil &&
            (input.request.isEmpty || adaptiveVoice || Direction(request: input.request).simpleVoiceChoice != nil)
        let discouraged = rotating ? Set(cooled.map(\.0)) : []
        var latest = [String: Fact]()
        var missing = Set(tracks.map { $0.key })
        for event in journal.behavior where event.date <= instant && missing.contains(event.key) {
            // Finishing the recording can clear a skip, but cannot erase
            // or renew an intentional replay's exact-recording bonus.
            if event.signal == .finished {
                latest[event.key] = event
                continue
            }
            if latest[event.key] == nil || event.signal == .replay { latest[event.key] = event }
            missing.remove(event.key)
            if missing.isEmpty { break }
        }
        return tracks.map { track in
            // An old exact-recording like must not put a rejected part at
            // the top of the automatic queue. Manual replay remains available.
            if !limits.permits(track.arrangement, traits: track.traits) ||
                track.arrangement.map({ rejected.contains($0) }) == true ||
                !Self.matches(track.traits, requiring: [], excluding: excluded) {
                return RecordingRank(score: -1, cooling: true)
            }
            let like = activeLike(for: track.key, at: instant)
            var value = like == nil ? 0.0 : 3.0
            var cooling = false
            if let event = latest[track.key] {
                let days = max(0, instant.timeIntervalSince(event.date)) / 86400
                // A skip of this exact take outweighs its old heart, but it
                // does not revoke the heart or dismiss an entire genre.
                if takingBreak(from: event, at: instant) {
                    return RecordingRank(score: -2 / (days + 1), cooling: true)
                }
                if days < 14, event.signal == .skipped, event.newer(than: like) {
                    value -= 2 / (days + 1)
                    cooling = true
                }
                if days < 14, event.signal == .replay { value += 1 / (days + 1) }
            }
            for (trait, evidence) in chosen where Self.matches(track.traits, trait: trait) {
                value += evidence.declaration != nil ? 2 : evidence.inCurrentFocus ? priority : min(evidence.score / 3, 1)
            }
            for (trait, evidence) in cooled where Self.matches(track.traits, trait: trait) {
                value -= evidence.skipDiscount
                cooling = true
            }
            if let suggestion, track.arrangement == suggestion, suggestion.traits.isSubset(of: track.traits) {
                value += 0.5
            }
            let roleMatch = !cooling && preferredRole.map { role in
                !track.key.hasPrefix("suno:") && track.traits.contains(role.trait) &&
                    role.matches(track.arrangement, submitted: submittedRoles[track.key] ?? cachedControls(for: track.key)?.instrumentRole)
            } == true
            let bandMatch = !cooling && preferredBand.map { wanted in
                let submitted = submittedBands[track.key] ?? cachedControls(for: track.key)?.bandStyle
                return !track.key.hasPrefix("suno:") && submitted?.color == wanted && submitted?.matches(track.traits) == true
            } == true
            let performanceMatch = !cooling && performance.map { wanted in
                let actual = submittedBands[track.key] ?? cachedControls(for: track.key)?.bandStyle
                return !track.key.hasPrefix("suno:") && actual == wanted && wanted.matches(track.traits)
            } == true
            let rotation = Self.rotation(track.traits, cooled: discouraged)
            return RecordingRank(score: value, cooling: cooling,
                                 rotation: cooling && rotation == .alternative ? .neutral : rotation,
                                 focusMatches: cooling ? 0 : Self.focusMatches(focus, in: track.traits), roleMatch: roleMatch,
                                 bandMatch: bandMatch, performanceMatch: performanceMatch)
        }
    }
}

/// Use real playback deltas instead of the position of the progress bar.
/// A scrub, unattended fallback loop, or a paused skip cannot cast a vote.
struct ListeningVisit {
    private var eligible: Bool
    private let replay: Bool
    // Scoped to this play. Previewing an edit or starting another recording
    // doesn't carry the listener's intent into an unrelated early exit.
    var advancingToEdit = false
    // A listener leaving during a real underflow may be reacting to
    // silence. Keep counting actual coverage if playback resumes.
    var interrupted = false
    private var previous: Double = 0
    private var heard: Double = 0
    private var sought = false
    private var segmentStart = 0.0
    private var segments = [Range<Double>]()

    init(eligible: Bool = false, replay: Bool = false) {
        self.eligible = eligible
        self.replay = replay
    }

    mutating func sample(_ time: Double, duration: Double) -> ListeningMemory.Signal? {
        guard eligible, duration.isFinite, duration > 0, time.isFinite, time > previous else { return nil }
        heard += time - previous
        previous = time
        guard replay, heard >= min(8, duration * 0.8) else { return nil }
        eligible = false
        return .replay
    }

    mutating func seek(to position: Double) {
        guard eligible, position.isFinite, position >= 0 else { return }
        if previous > segmentStart { segments.append(segmentStart..<previous) }
        segmentStart = position
        previous = position
        sought = true
    }

    // Rehearing a phrase is real time spent on an intentional replay. For
    // natural completion, though, each part of the recording counts once.
    // Keep the normal playback tick allocation-free. Merge only at the end.
    private mutating func coverage(duration: Double) -> Double {
        guard sought else { return heard }
        if previous > segmentStart { segments.append(segmentStart..<previous) }
        segments.sort { $0.lowerBound < $1.lowerBound }
        var covered = 0.0, through = 0.0
        for segment in segments {
            let upper = min(duration, segment.upperBound)
            covered += max(0, upper - max(through, segment.lowerBound))
            through = max(through, upper)
        }
        return covered
    }

    mutating func end(automatic: Bool, duration: Double) -> ListeningMemory.Signal? {
        defer { eligible = false }
        guard eligible, duration.isFinite, duration > 0 else { return nil }
        if automatic && coverage(duration: duration) >= duration * 0.80 { return .finished }
        // Sampling a replay from the library, or jumping to hear a requested
        // change, is ambiguous. Neither should cool a song or its genre.
        if !automatic && !replay && !interrupted && !advancingToEdit && !sought &&
            heard >= 1 && heard < min(15, duration * 0.25) { return .skipped }
        return nil
    }
}

extension InstrumentPart.Role {
    func matches(_ arrangement: ListeningMemory.Arrangement?, submitted: Self?) -> Bool {
        if let arrangement { return (lead ? arrangement.lead : arrangement.backing) == part }
        return submitted == self
    }
}
