// swiftc -O native/{ACEControls,Direction,MusicPreview,FlashPrompt,MusicTraits,FavoriteLibrary,ListeningMemory,tools/MemoryCheck}.swift -o /tmp/MemoryCheck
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

    private static func spokenSingerMemory(_ root: URL) throws {
        let sections = ListeningMemory(root: root.appending(path: "sections"))
        try check(sections.addNote("记住我喜欢女声") != nil && sections.addNote("以后不要男声") != nil)
        let before = sections.notes.map(\.id)
        for word in ["只在副歌换个男的唱", "只改副歌，换个男的唱", "换个男的唱，只改副歌",
                     "主歌还是女声副歌换个男的唱", "副歌女声先不要", "主歌和副歌都换个男的唱"] {
            try check(sections.addNote(word) == nil)
            let base = Direction().adjustFlash("英文，女声，96 BPM，24秒")
            let d = sections.refineFlash(word, from: base).value
            let song = Piece(id: 3, direction: d, viaFlash: true,
                             personalization: sections.personalized(d, index: 3, flash: true))
            try check(song.flashPrompt().lyrics.contains("[Chorus - Male Vocal, English]"))
            try check(d.sessionOnly && sections.notes.map(\.id) == before)
        }
        let reopenedSections = ListeningMemory(root: root.appending(path: "sections"))
        try check(reopenedSections.notes.map(\.id) == before && reopenedSections.excludedTraits == [.maleVoice])
        try check(reopenedSections.declaredTraits == [.femaleVoice])
        print("PASS a local chorus overrides the singer for that passage only, with no new profile votes.")
        for (i, ban) in ["以后女声不要了", "以后别让女生唱", "记住我不要女声"].enumerated() {
            let dir = root.appending(path: String(i))
            let memory = ListeningMemory(root: dir)
            try check(memory.addNote("记住我喜欢女声") != nil)
            let prior = memory.notes.map(\.id)
            for text in ["女声先不要", "换掉女声", "女声暂时拿掉", "换个男的唱", "只改下一首，换个男的唱",
                         "再躁一点换个男的唱", "女声不要盖过钢琴", "别让女声抢了吉他的风头", "女声有点听不清"] {
                try check(memory.addNote(text) == nil)
            }
            try check(memory.notes.map(\.id) == prior && memory.declaredTraits == [.femaleVoice])
            guard let vote = memory.addNote(ban) else { throw Failure(line: #line) }
            let reopened = ListeningMemory(root: dir)
            try check(reopened.excludedTraits == [.femaleVoice] && reopened.declaredTraits.isEmpty)
            try check(reopened.addNote("今天换个女生唱") == nil && reopened.excludedTraits == [.femaleVoice])
            reopened.forget(vote)
            let restored = ListeningMemory(root: dir)
            try check(restored.declaredTraits == [.femaleVoice] && restored.excludedTraits.isEmpty)
            restored.setEnabled(false)
            try check(restored.addNote(ban) == nil)
            restored.setEnabled(true)
            try check(restored.notes.map(\.id) == prior)
        }
        let mixed = ListeningMemory(root: root.appending(path: "mixed"))
        try check(mixed.addNote("记住我喜欢女声，但这次换个男的唱") != nil)
        try check(mixed.declaredTraits == [.femaleVoice] && mixed.notes.count == 1)
        try check(!mixed.notes[0].text.contains("男"))
        print("PASS spoken singer edits stay local, saved veto persists, forget restores the singer, mixed scope is separate.")
    }

    private static func vocalForm(_ root: URL) throws {
        let store = ListeningMemory(root: root)
        let note = store.addNote("记住副歌只唱一次，今晚副歌唱两遍")
        try check(note != nil && store.notes.count == 1)
        try check(store.addNote("当前恢复默认副歌次数") == nil)
        let reopened = ListeningMemory(root: root)
        let once = reopened.declaredSettings
        try check(once.vocalForm.chorus == .once && once.vocalForm.instrumentalTail)
        try check(once.accepts(nil, traits: [.instrumental]) && !once.accepts(nil, traits: [.femaleVoice]))
        let input = Direction().adjustFlash("粤语女声，80 BPM，57秒")
        guard let recipe = reopened.personalized(input, index: 0, flash: true) else {
            try check(false); return
        }
        let submitted = Piece(id: 0, direction: recipe, viaFlash: true).flashPrompt()
        let record = ListeningMemory.SongSettings.Recording(recipe, prompt: submitted)
        try check(record.chorusCount == 1 && record.instrumentalOutro == true)
        try check(once.accepts(record, traits: [.femaleVoice]))
        try check(!once.accepts(.init(recipe), traits: [.femaleVoice]))
        try check(reopened.addNote("记住副歌唱两遍") != nil)
        try check(!reopened.declaredSettings.accepts(record, traits: [.femaleVoice]))
        let id = reopened.addNote("恢复默认副歌次数")
        try check(reopened.declaredSettings.vocalForm == .init())
        if let id { reopened.forget(id) }
        try check(ListeningMemory(root: root).declaredSettings.vocalForm.chorus == .twice)
        print("PASS saved vocal form, session isolation, replayable settings, recordings and undo.")
    }

    private static func learnedTempo(_ root: URL) throws {
        let clock = Clock()
        func key(_ n: Int) -> String { ListeningMemory.recordingKey(Data("tempo-\(n)".utf8)) }
        let memory = ListeningMemory(root: root, now: { clock.date })
        let traits: Set<MusicTrait> = [.instrumental, .piano]
        for (i, bpm) in [86, 88, 90].enumerated() {
            let recipe = Direction(targetBPM: bpm)
            memory.rememberCached(key(i), traits: traits, direction: recipe)
            if i == 1 { memory.record(.replay, key: key(i), traits: traits) }
            else { memory.setLiked(true, key: key(i), traits: traits) }
        }
        try check(memory.inferredTempo == nil)
        clock.advance(1)
        memory.record(.replay, key: key(0), traits: traits)
        memory.setLiked(false, key: key(0), traits: traits)
        let cold = ListeningMemory(root: root, now: { clock.date })
        try check(cold.inferredTempo == .init(bpm: 88, recordings: 3, days: 2))
        try check(cold.declaredSettings.bpm == nil)
        func plan(_ input: Direction, index: Int, local: Bool = true) -> Piece.FlashPrompt {
            let chosen = cold.personalized(input, index: index, flash: true, local: local)
            return Piece(id: index, direction: input, viaFlash: true, personalization: chosen).flashPrompt()
        }
        let speeds = (0..<10).map { plan(Direction(), index: $0).bpm }
        try check(speeds[0] == 88 && speeds[1] == 86 && speeds[2] == 90)
        for i in [4, 9] { try check(speeds[i] == Piece(id: i, direction: Direction(), viaFlash: true).flashPrompt().bpm) }
        let singer = Direction().adjustFlash("换成男声")
        let vocal = plan(singer, index: 0)
        try check(vocal.bpm == 88 && vocal.planCaption != nil && !vocal.lyrics.isEmpty)
        try check(vocal.planCaption?.contains("male vocal") == true &&
                  vocal.planCaption?.contains("first lyric on beat one") == true &&
                  vocal.plannedBacking == [.piano] && !vocal.caption.contains("carries the melody"))
        try check(plan(.init(targetBPM: 125), index: 0).bpm == 125)
        try check(plan(.init(feel: .calm), index: 0).bpm == 60)
        try check(plan(.init(sessionOnly: true), index: 0).bpm == 78)
        try check(plan(.init(), index: 0, local: false).bpm == 78)
        cold.record(.finished, key: key(3), traits: traits, bpm: 122)
        cold.setLiked(true, key: "suno:unknown", traits: traits, bpm: 120)
        try check(cold.inferredTempo?.bpm == 88)
        cold.record(.skipped, key: key(4), traits: traits, bpm: 86)
        try check(cold.inferredTempo?.bpm == 88)
        let skip = cold.record(.skipped, key: key(5), traits: traits, bpm: 90)
        try check(cold.inferredTempo == nil && cold.restingTempo)
        if let skip { try check(cold.correctVisit(skip)) }
        try check(cold.inferredTempo?.bpm == 88)
        cold.record(.skipped, key: key(5), traits: traits, bpm: 90)
        try check(cold.restingTempo)
        clock.advance(1)
        try check(!cold.restingTempo && cold.inferredTempo?.bpm == 88)
        cold.setLearnsTempo(false)
        try check(!cold.learnsTempo && cold.inferredTempo == nil)
        cold.record(.replay, key: key(0), traits: traits, bpm: 140)
        cold.setLearnsTempo(true)
        try check(cold.inferredTempo?.bpm == 88)
        let likes = cold.likedCount
        cold.resetTempoEvidence()
        try check(cold.inferredTempo == nil && !cold.hasTempoEvidence && cold.likedCount == likes)
        try check(ListeningMemory(root: root, now: { clock.date }).inferredTempo == nil)
        let pauseRoot = root.appending(path: "same-day")
        let sameDay = ListeningMemory(root: pauseRoot, now: { clock.date })
        sameDay.record(.replay, key: key(0), traits: traits, bpm: 86)
        sameDay.record(.replay, key: key(1), traits: traits, bpm: 88)
        clock.advance(1)
        sameDay.record(.replay, key: key(2), traits: traits, bpm: 90)
        sameDay.setLearnsTempo(false)
        sameDay.record(.replay, key: key(2), traits: traits, bpm: 135)
        sameDay.setLearnsTempo(true)
        try check(ListeningMemory(root: pauseRoot, now: { clock.date }).inferredTempo?.bpm == 88)
        sameDay.resetTempoEvidence()
        try check(!sameDay.hasTempoEvidence && sameDay.inferredTempo == nil)
        print("PASS deliberate local tempo clustering, exploration, explicit edits, cooldown, reset and replay.")
    }

    private static func drumChoices(_ root: URL) throws {
        let base = Direction()
        func open() -> ListeningMemory { ListeningMemory(root: root) }
        let memory = open()
        let mixed = "记住不要鼓，今晚突出鼓点"
        try check(memory.refineFlash(mixed, from: base).value.drumPart == .clear)
        try check(memory.addNote(mixed) != nil && memory.notes.map(\.text) == ["记住不要鼓"])
        try check(open().excludedTraits.contains(.drums))
        try check(memory.addNote("今晚突出鼓点，纯音乐") == nil)
        let soft = memory.addNote("记住我喜欢鼓点轻一点")
        try check(soft != nil && !open().excludedTraits.contains(.drums))
        let steady = memory.addNote("记住鼓点清楚但别抢拍")
        try check(steady != nil && open().declaredTraits == [.drums, .restrainedRhythm])
        for i in [0, 4] {
            try check(open().personalized(base, index: i, flash: true)?.drumPart == .steady)
        }
        if let steady { memory.forget(steady) }
        try check(open().personalized(base, index: 0, flash: true)?.drumPart == .soft)
        try check(open().declaredTraits == [.restrainedRhythm])
        let softRecipe = base.adjustFlash("纯音乐，鼓点轻一点")
        let local = base.adjustFlash("纯音乐，副歌加入鼓点")
        let quiet = base.adjustFlash("纯音乐，不要鼓点")
        for (k, value) in [("soft", softRecipe), ("section", local), ("quiet", quiet)] {
            let item = Piece(id: 6, direction: value, viaFlash: true)
            let prompt = item.flashPrompt()
            memory.rememberCached(k, traits: MusicTrait.fromPiece(item, submitted: prompt), direction: value,
                                  recording: .init(value, prompt: prompt))
        }
        try check(open().preferredOpeningKeys == ["soft"])
        if let soft { memory.forget(soft) }
        try check(open().preferredOpeningKeys == ["quiet"])
        memory.clear()
        memory.addNote("记住我喜欢吉他主奏，钢琴伴奏")
        memory.addNote("记住突出鼓点")
        let roles = open().personalized(base, index: 0, flash: true)
        try check(roles?.request.contains("吉他主奏") == true && roles?.request.contains("钢琴伴奏") == true)
        try check(roles?.drumPart == .clear)
        memory.addNote("记住鼓点不要抢拍")
        try check(open().personalized(base, index: 0, flash: true)?.drumPart == .steady)
        memory.clear()
        memory.addNote("记住我喜欢主旋律清晰，鼓点不要抢拍")
        try check(open().personalized(base, index: 0, flash: true)?.drumPart == nil)
        try check(open().declaredTraits.contains(.restrainedRhythm))
        print("PASS drum intent, emphasis and restraint, episode boundaries, remembered levels and cold stock.")
    }

    private static func namedPlayer(_ root: URL) throws {
        for instrument in ["钢琴", "吉他", "小提琴", "大提琴"] {
            for lead in [true, false] {
                let cue = instrument + (lead ? "主奏" : "伴奏")
                let reverse = instrument + (lead ? "伴奏" : "主奏")
                let dir = root.appending(path: cue)
                func reopen() -> ListeningMemory { ListeningMemory(root: dir) }
                let memory = reopen()
                guard let tag = InstrumentPart(instrument)?.trait,
                      let liked = memory.addNote("记住我喜欢" + cue) else { throw Failure(line: #line) }
                // Same stored tags on purpose. The role must come from
                // the submitted recipe, never from the broad family.
                let tags: Set<MusicTrait> = instrument == "钢琴" ? [.piano, .sparsePiano] : [tag]
                memory.rememberCached("other", traits: tags, direction: Direction().adjustFlash(reverse))
                memory.rememberCached("match", traits: tags, direction: Direction().adjustFlash(cue))
                memory.rememberCached("unknown", traits: tags)
                let restored = reopen()
                try check(restored.declaredArrangement == nil && restored.preferredOpeningKeys == ["match"])
                try check(restored.personalized(Direction(), index: 4, flash: true)?.request.contains(cue) == true)
                let initial = restored.notes.map(\.id)
                for line in ["这首例外，" + reverse, "就这一首，纯音乐，80 BPM", "吉他主奏，仅此一曲",
                             "别再这样", "还是换回来", "钢琴多一点，还是换回来"] {
                    try check(restored.addNote(line) == nil && restored.notes.map(\.id) == initial)
                }
                guard let ban = restored.addNote("以后不要" + cue) else { throw Failure(line: #line) }
                let denied = reopen()
                try check(!denied.preferredOpeningKeys.contains("match"))
                let result = denied.personalized(Direction(), index: 0, flash: true)
                try check(result?.request.contains("不要" + cue) == true)
                if instrument == "钢琴" {
                    let prompt = Piece(id: 0, direction: Direction(), viaFlash: true, personalization: result).flashPrompt()
                    try check(!prompt.caption.contains(lead ? "Prominent acoustic piano" : "Acoustic piano accompanies"))
                }
                denied.forget(ban)
                try check(reopen().preferredOpeningKeys == ["match"])
                denied.forget(liked)
                try check(reopen().declaredConstraints(for: Direction()).instrumentRole == nil)
            }
        }
        print("PASS individual lead/backing, family collisions, reverse and unknown stock, veto and forgetting.")
    }

    private static func componentFeedback(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        guard let veto = memory.addNote("记住不要鼓") else { throw Failure(line: #line) }
        for raw in ["喜欢这首的钢琴，但鼓太抢了", "这首的鼓太轻了", "这首的钢琴不错，就是鼓点太抢戏",
                    "这首的鼓没有盖过钢琴", "这首唱漏了一句，鼓太抢了", "上一首不喜欢钢琴",
                    "别记录，记住我喜欢这首的钢琴，鼓太重了"] {
            try check(memory.addNote(raw) == nil)
        }
        let restored = ListeningMemory(root: root)
        try check(restored.notes.map(\.id) == [veto] && restored.excludedTraits.contains(.drums))
        guard let positive = restored.addNote("记住我喜欢这首的钢琴，但鼓点太抢了") else { throw Failure(line: #line) }
        let cold = ListeningMemory(root: root)
        try check(cold.notes.first?.text == "记住我喜欢钢琴" && cold.declaredTraits.contains(.piano))
        try check(cold.excludedTraits.contains(.drums) && !cold.declaredTraits.contains(.drums))
        cold.forget(positive)
        try check(cold.notes.map(\.id) == [veto] && !cold.declaredTraits.contains(.piano))
        let playing = Direction().adjustFlash("硬摇滚，英文女声，96 BPM，24秒")
        for line in ["还有点像民谣", "你给的还是偏通俗民谣类", "鼓再猛一点", "鼓点别太轻",
                     "鼓还不够重", "鼓点太猛了", "不是不要鼓，是鼓小一点", "鼓轻一点换个男的唱"] {
            let next = cold.refineFlash(line, from: playing).value
            let song = Piece(id: 2, direction: next, viaFlash: true).flashPrompt()
            try check(song.caption.contains("hard rock.") && song.bpm == 96 && song.language == "en")
            try check(next.sessionOnly && cold.addNote(line) == nil)
        }
        let untouched = ListeningMemory(root: root)
        try check(untouched.notes.map(\.id) == [veto] && untouched.excludedTraits.contains(.drums))
        try check(!untouched.excludedTraits.contains(.folk) && !untouched.declaredTraits.contains(.folk))
        guard let keep = untouched.addNote("记住鼓点收一点") else { throw Failure(line: #line) }
        let again = ListeningMemory(root: root)
        try check(again.declaredSettings.drums == .soft && again.notes.contains { $0.id == keep })
        again.forget(keep)
        try check(ListeningMemory(root: root).excludedTraits.contains(.drums))
        print("PASS session band corrections leave no folk or drum vote, explicit kit preference survives restart and forget.")
        print("PASS mixed piano praise and drum complaint save only the declared preference and preserve the prior veto.")
    }

    private static func singleRoleLearning(_ root: URL) throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for cue in ["吉他主奏", "吉他伴奏", "小提琴主奏", "大提琴伴奏"] {
            let folder = root.appending(path: cue)
            func open() -> ListeningMemory { ListeningMemory(root: folder, now: { now }) }
            let direction = Direction().adjustFlash(cue + "，纯音乐")
            guard let role = InstrumentPart.Role(direction) else { throw Failure(line: #line) }
            let tags: Set<MusicTrait> = [.instrumental, role.trait]
            for index in 0..<3 {
                let date = now.addingTimeInterval(Double(index - 3) * 86_400)
                let m = ListeningMemory(root: folder, now: { date })
                let key = ListeningMemory.recordingKey(Data("take-\(index)".utf8))
                m.rememberCached(key, traits: tags, direction: direction)
                if index != 1 { m.setLiked(true, key: key, traits: tags) }
                // Liking and replaying the same recording still yields one vote.
                if index != 2 { m.record(.replay, key: key, traits: tags) }
                if index < 2 { try check(open().learnedInstrumentRole == nil) }
            }
            let catalog = open()
            for i in 0..<33 { catalog.rememberCached("rotation-\(i)", traits: tags) }
            let m = open()
            guard let hint = m.learnedInstrumentRole else { throw Failure(line: #line) }
            try check(hint.role.cue == cue && hint.recordings == 3 && hint.days == 3)
            try check(m.learnedArrangement == nil && m.declaredConstraints(for: Direction()).instrumentRole == nil)
            try check(m.personalized(Direction(), index: 0, flash: true)?.request.contains(cue) == true)
            try check(m.personalized(Direction(), index: 4, flash: true)?.request.contains(cue) != true)
            m.setCorrected(true, instrumentRole: role)
            let muted = open()
            try check(muted.correctedInstrumentRoles.contains(role) && muted.learnedInstrumentRole == nil)
            guard let note = muted.addNote("记住我喜欢" + cue) else { throw Failure(line: #line) }
            try check(open().personalized(Direction(), index: 4, flash: true)?.request.contains(cue) == true)
            muted.forget(note)
            muted.setCorrected(false, instrumentRole: role)
            try check(open().learnedInstrumentRole?.role == role)
            muted.setEnabled(false)
            try check(open().learnedInstrumentRole == nil)
            muted.setEnabled(true)
            try check(open().learnedInstrumentRole?.role == role)
            muted.clear()
            try check(open().learnedInstrumentRole == nil)
        }
        print("PASS single instrument roles, unique votes, catalog rotation, exploration and reversible correction.")
    }

    private static func neutralBand(_ root: URL) throws {
        for color in [Piece.BandColor.soft, .folk, .pop, .jazz, .indie, .classical] {
            let folder = root.appending(path: color.rawValue)
            let clock = Clock()
            let m = ListeningMemory(root: folder, now: { clock.date })
            let recipe = Direction().adjustFlash(color.rawValue + "，纯音乐")
            let p = Piece(id: 0, direction: recipe, viaFlash: true)
            let tags = MusicTrait.fromPiece(p)
            let generic = color.family == .rock ? "Rock ensemble." : "Metal ensemble."
            let full = color.family == .rock ? "High-energy hard rock." : "Heavy metal."
            func automatic(_ input: Direction = Direction()) -> Piece {
                let cold = ListeningMemory(root: folder, now: { clock.date })
                return Piece(id: 0, direction: input, viaFlash: true,
                             personalization: cold.personalized(input, index: 0, flash: true))
            }
            for i in 0..<3 {
                let key = "take-\(i)"
                m.rememberCached(key, traits: tags, direction: recipe)
                m.setLiked(true, key: key, traits: tags)
                if i == 0 { try check(automatic().flashPrompt().caption.contains(generic)) }
                clock.advance(1)
            }
            let chosen = automatic().flashPrompt()
            try check(chosen.caption.contains(color.description))
            m.setCorrected(true, bandColor: color)
            let after = automatic()
            let prompt = after.flashPrompt()
            try check(prompt.caption.contains(generic) && !prompt.caption.contains(full) && !prompt.caption.contains(color.description))
            try check(!prompt.caption.contains("double-kick") && !prompt.caption.contains("Distorted electric"))
            try check(m.likedCount == 3 && m.declaredTraits.isEmpty && m.excludedTraits.isEmpty)
            let fixed = automatic(Direction(targetBPM: 86)).flashPrompt()
            try check(fixed.bpm == 86 && fixed.caption.contains(generic))
            let record = ListeningMemory.SongSettings.Recording(after.effectiveDirection, prompt: prompt)
            try check(record.bandStyle == nil && record.suggestedBand == color.family)
            let actual = MusicTrait.fromPiece(after)
            try check(!ListeningMemory.SongSettings().accepts(record, traits: actual, requiring: [color.family]))
            m.setLiked(true, key: "moderate", traits: actual, bandStyle: record.bandStyle)
            try check(automatic().flashPrompt().caption.contains(generic))
            let force = color.family == .rock ? "给我来点摇滚" : "想听重金属"
            let manual = after.effectiveDirection.adjustFlash(force)
            try check(manual.suggestedBand == nil && Piece(id: 0, direction: manual, viaFlash: true).flashPrompt().caption.contains(full))
            m.setCorrected(false, bandColor: color)
            try check(automatic().flashPrompt().caption.contains(color.description))
        }
        let dir = root.appending(path: "release")
        let m = ListeningMemory(root: dir)
        try check(m.addNote("以后允许软摇滚") == nil)
        try check(m.addNote("以后别再放软摇滚") != nil && m.addNote("以后不要独立摇滚") != nil)
        try check(m.declaredSettings.excludedColors == [.soft, .indie] && m.excludedTraits.isEmpty)
        guard let key = m.addNote("以后允许软摇滚") else { throw Failure(line: #line) }
        let cold = ListeningMemory(root: dir)
        try check(cold.declaredSettings.excludedColors == [.indie] && cold.declaredTraits.isEmpty)
        try check(cold.addNote("以后可以听软摇滚") == nil)
        cold.forget(key)
        try check(cold.declaredSettings.excludedColors == [.soft, .indie])
        try check(cold.addNote("以后不要摇滚") != nil && cold.addNote("以后允许软摇滚") != nil)
        try check(cold.excludedTraits == [.rock] && cold.declaredTraits.isEmpty)
        print("PASS weak and dismissed variants do not imply intensity, explicit bands and narrow releases still work.")
    }

    private static func learnedBandStyles(_ root: URL) throws {
        for color in [Piece.BandColor.soft, .folk, .jazz, .pop, .indie, .classical] {
            let clock = Clock(), folder = root.appending(path: color.rawValue)
            func open() -> ListeningMemory { ListeningMemory(root: folder, now: { clock.date }) }
            let d = Direction().adjustFlash(color.rawValue + "，纯音乐")
            let tags = MusicTrait.fromPiece(Piece(id: 0, direction: d, viaFlash: true))
            let m = open()
            for key in ["a", "b", "c"] {
                m.rememberCached(key, traits: tags, direction: d)
                m.record(.finished, key: key, traits: tags)
            }
            m.setLiked(true, key: "a", traits: tags)
            m.record(.replay, key: "b", traits: tags)
            m.record(.replay, key: "a", traits: tags)
            try check(m.learnedBand == nil)
            clock.advance(1)
            m.record(.replay, key: "a", traits: tags)
            try check(m.learnedBand == nil)
            m.setLiked(true, key: "c", traits: tags)
            // The shelf rotates independently. It must neither supply votes
            // nor erase the style that was actually chosen.
            for i in 0..<33 { m.rememberCached("other-\(i)", traits: tags) }
            let cold = open()
            try check(cold.cachedControls(for: "a") == nil)
            guard let learned = cold.learnedBand else { throw Failure(line: #line) }
            try check(learned.color == color && learned.recordings == 3 && learned.days == 2)
            try check(cold.declaredSettings.bandColor == nil && cold.declaredTraits.isEmpty)
            func plan(_ index: Int) -> String {
                let recipe = cold.personalized(Direction(), index: index, flash: true)
                return Piece(id: index, direction: Direction(), viaFlash: true, personalization: recipe).flashPrompt().caption
            }
            try check(plan(0).contains(color.description) && !plan(4).contains(color.description))
            let request = color.family == .metal ? "今晚听硬摇滚" : "今晚听重金属"
            let now = cold.refineFlash(request, from: Direction()).value
            try check(now.sessionOnly && Piece.namedBandColor(in: now.request) == nil && cold.addNote(request) == nil)
            try check(open().learnedBand?.color == color)
            guard let veto = cold.addNote("以后不要" + color.rawValue) else { throw Failure(line: #line) }
            try check(!plan(0).contains(color.description))
            cold.forget(veto)
            try check(plan(0).contains(color.description))
            cold.setCorrected(true, bandColor: color)
            let muted = open()
            try check(muted.learnedBand == nil && muted.correctedBandColors.contains(color) && muted.likedCount == 2)
            guard let manual = muted.addNote("记住我喜欢" + color.rawValue) else { throw Failure(line: #line) }
            try check(open().declaredSettings.bandColor == color)
            muted.forget(manual)
            muted.setCorrected(false, bandColor: color)
            muted.setEnabled(false)
            try check(open().learnedBand == nil)
            muted.setEnabled(true)
            try check(open().learnedBand?.color == color)
            muted.clear()
            try check(open().learnedBand == nil)
        }
        let clock = Clock(), dir = root.appending(path: "competition")
        let m = ListeningMemory(root: dir, now: { clock.date })
        let soft = Direction().adjustFlash("软摇滚"), hard = Direction().adjustFlash("硬摇滚")
        let tags: Set<MusicTrait> = [.rock, .instrumental]
        func like(_ key: String, _ value: Direction) {
            m.rememberCached(key, traits: tags, direction: value)
            m.setLiked(true, key: key, traits: tags)
        }
        let first = clock.date
        like("a", soft)
        like("b", soft)
        like("c", soft)
        try check(m.learnedBand == nil)
        clock.advance(1)
        m.record(.replay, key: "c", traits: tags)
        try check(m.learnedBand?.color == .soft)
        like("alternate", hard)
        clock.date.addTimeInterval(21_599)
        try check(m.learnedBand == nil)
        clock.date.addTimeInterval(1)
        try check(m.learnedBand?.color == .soft)
        like("another", hard)
        clock.date.addTimeInterval(21_600)
        try check(m.learnedBand == nil) // 3 of 5 is below the two-thirds threshold.
        like("d", soft)
        try check(m.learnedBand?.recordings == 4)
        m.setLiked(false, key: "d", traits: tags)
        try check(m.learnedBand == nil)
        like("d", soft)
        // Compare two skips to a completed same-family recording. Without
        // this control the separate 72 h broad-style rest is also active.
        m.record(.finished, key: "rock-control", traits: tags)
        for key in ["skip1", "skip2"] { m.rememberCached(key, traits: tags, direction: soft) }
        m.record(.skipped, key: "skip1", traits: tags)
        m.record(.skipped, key: "skip1", traits: tags)
        try check(m.learnedBand?.color == .soft)
        guard let second = m.record(.skipped, key: "skip2", traits: tags) else { throw Failure(line: #line) }
        try check(m.learnedBand == nil && m.correctVisit(second))
        try check(m.learnedBand?.color == .soft)
        m.record(.skipped, key: "skip2", traits: tags)
        clock.date.addTimeInterval(86_399)
        try check(m.learnedBand == nil)
        clock.date.addTimeInterval(1)
        try check(m.learnedBand?.color == .soft)
        clock.date = first.addingTimeInterval(30 * 86_400 - 1)
        try check(m.learnedBand?.recordings == 4)
        clock.date.addTimeInterval(1)
        try check(m.learnedBand == nil)
        let restClock = Clock()
        let resting = ListeningMemory(root: root.appending(path: "broad-rest"), now: { restClock.date })
        for i in 0..<5 {
            let key = "rest-\(i)"
            resting.rememberCached(key, traits: tags, direction: soft)
            if i < 3 {
                restClock.advance(1)
                resting.setLiked(true, key: key, traits: tags)
            } else {
                resting.record(.skipped, key: key, traits: tags)
            }
        }
        restClock.advance(1)
        try check(resting.learnedBand == nil)
        restClock.advance(2)
        try check(resting.learnedBand?.color == .soft)
        let legacy = ListeningMemory(root: root.appending(path: "unknown"), now: { clock.date })
        for i in 0..<3 {
            clock.advance(1)
            let key = "legacy-\(i)"
            legacy.setLiked(true, key: key, traits: tags)
            legacy.rememberCached(key, traits: tags, direction: soft)
            legacy.record(.finished, key: key, traits: tags)
            legacy.rememberCached("suno:" + key, traits: tags, direction: soft)
            legacy.record(.replay, key: "suno:" + key, traits: tags)
        }
        try check(legacy.learnedBand == nil)
        print("PASS six learned band styles, catalog rotation, distinct votes, competing choices, rest, correction and expiry.")
    }

    private static func bandCorrections(_ root: URL) throws {
        for color in [Piece.BandColor.soft, .folk, .jazz, .pop, .indie, .classical] {
            let key = color.rawValue
            let dir = root.appending(path: key)
            let memory = ListeningMemory(root: dir)
            let base = color.family == .metal ? "重金属" : "硬摇滚"
            for name in [key, base] {
                let d = Direction().adjustFlash(name + "，纯音乐")
                let piece = Piece(id: 0, direction: d, viaFlash: true)
                memory.rememberCached(name, traits: MusicTrait.fromPiece(piece), direction: d)
            }
            func reopen(_ expected: String, _ expectedColor: Piece.BandColor?) throws {
                let cold = ListeningMemory(root: dir)
                try check(cold.preferredOpeningKeys == [expected])
                for i in [0, 4] {
                    let next = cold.personalized(Direction(), index: i, flash: true) ?? Direction()
                    let song = Piece(id: i, direction: next, viaFlash: true)
                    let request = song.flashPrompt()
                    let tags = MusicTrait.fromPiece(song, submitted: request)
                    let take = ListeningMemory.SongSettings.Recording(next, prompt: request)
                    try check(take.bandColor == expectedColor)
                    try check(cold.declaredSettings.accepts(take, traits: tags, requiring: cold.declaredTraits))
                    try check(ListeningMemory.matches(tags, requiring: cold.declaredTraits, excluding: cold.excludedTraits))
                }
            }
            try check(memory.addNote("记住我喜欢" + base) != nil)
            try reopen(base, nil)
            guard let avoid = memory.addNote("以后不要" + key) else { throw Failure(line: #line) }
            try check(memory.excludedTraits.isEmpty && memory.declaredSettings.excludedColors == [color])
            try reopen(base, nil)
            let tonight = memory.refineFlash("今晚想听" + key, from: Direction()).value
            try check(tonight.sessionOnly && Piece.namedBandColor(in: tonight.request) == color)
            try check(Piece.BandColor.vetoes(in: tonight.request).isEmpty)
            try reopen(base, nil)
            guard let like = memory.addNote("记住我喜欢" + key) else { throw Failure(line: #line) }
            try reopen(key, color)
            if let companion = color.companion {
                guard let reject = memory.addNote("以后不要" + companion.title) else { throw Failure(line: #line) }
                try reopen(base, nil)
                try check(memory.excludedTraits.contains(companion))
                memory.forget(reject)
                try reopen(key, color)
            }
            memory.forget(like)
            try reopen(base, nil)
            try check(memory.declaredSettings.excludedColors == [color])
            memory.forget(avoid)
            try check(memory.declaredSettings.excludedColors.isEmpty)
        }
        print("PASS named style corrections, parent and companion filters, temporary overrides and replaying saved choices.")
    }

    private static func rememberedBandStyles(_ root: URL) throws {
        for style in [Piece.BandColor.soft, .indie, .pop, .folk, .jazz, .classical] {
            let folder = root.appending(path: style.rawValue)
            let memory = ListeningMemory(root: folder)
            let band: MusicTrait = style == .classical ? .metal : .rock
            let desired = Direction().adjustFlash(style.rawValue)
            let generic = Direction().adjustFlash(band.cue)
            memory.rememberCached("requested", traits: [band, .instrumental], direction: desired)
            memory.rememberCached("generic", traits: [band, .instrumental], direction: generic)
            memory.rememberCached("unknown", traits: [band, .instrumental])
            guard let note = memory.addNote("记住我喜欢" + style.rawValue) else { throw Failure(line: #line) }
            let cold = ListeningMemory(root: folder)
            let settings = cold.declaredSettings
            try check(settings.bandColor == style && cold.declaredTraits.contains(band))
            try check(cold.preferredOpeningKeys == ["requested"])
            try check(!settings.accepts(cold.cachedControls(for: "generic"), traits: [band, .instrumental]))
            try check(!settings.accepts(nil, traits: [band, .instrumental]))
            for i in [0, 4] {
                let next = cold.personalized(Direction(), index: i, flash: true)
                let p = Piece(id: i, direction: Direction(), viaFlash: true, personalization: next).flashPrompt()
                try check(p.caption.contains(style.description) && !p.caption.contains("High-energy hard rock"))
            }
            let live = cold.refineFlash("今晚重金属，纯音乐", from: Direction()).value
            try check(live.sessionOnly && Piece.namedBandColor(in: live.request) == nil)
            try check(cold.addNote("今晚来点摇滚") == nil && cold.notes.map(\.id) == [note])
            guard let change = cold.addNote("记住我喜欢民谣") else { throw Failure(line: #line) }
            try check(cold.declaredSettings.bandColor == nil)
            cold.forget(change)
            try check(cold.declaredSettings.bandColor == style)
            cold.forget(note)
            try check(ListeningMemory(root: folder).declaredSettings.bandColor == nil)
        }
        print("PASS declared band variants, precise cold openings, unknown catalog rows, a private override and undo.")
    }

    private static func bandPerformance(_ root: URL) throws {
        for (name, family, color) in [("重金属", MusicTrait.metal, nil as Piece.BandColor?),
                                      ("摇滚", .rock, nil), ("独立摇滚", .rock, .indie), ("软摇滚", .rock, .soft)] {
            let dir = root.appending(path: name)
            let clock = Clock()
            func open() -> ListeningMemory { ListeningMemory(root: dir, now: { clock.date }) }
            let m = open()
            let tags: Set<MusicTrait> = [family, .instrumental, .brisk]
            let gentle = Direction().adjustFlash("记住" + name + "，力度收一点，纯音乐，140 BPM")
            let force = Direction().adjustFlash("记住" + name + "，力度更强，纯音乐，140 BPM")
            let normal = Direction().adjustFlash(name + "，纯音乐，140 BPM")
            func add(_ key: String, _ d: Direction) {
                m.rememberCached(key, traits: tags, direction: d)
            }
            func plan(_ input: Direction = Direction(), index: Int = 0) -> Direction {
                open().personalized(input, index: index, flash: true) ?? input
            }
            try check(gentle.intensity == .contained && force.intensity == .pushed && !gentle.sessionOnly)
            for key in ["a","b","c"] {
                add(key,gentle)
                m.record(.finished,key:key,traits:tags)
            }
            try check(open().learnedPerformance == nil)
            m.setLiked(true,key:"a",traits:tags)
            m.record(.replay,key:"a",traits:tags)
            try check(open().learnedPerformance == nil && plan().suggestedBand == family)
            m.record(.replay,key:"b",traits:tags)
            m.setLiked(true,key:"c",traits:tags)
            try check(open().learnedPerformance == nil)
            clock.advance(1)
            m.record(.replay,key:"b",traits:tags)
            guard let hint = open().learnedPerformance else { throw Failure(line:#line) }
            try check(hint.style.family == family && hint.style.color == color && hint.style.intensity == .contained)
            try check(hint.recordings == 3 && hint.days == 2 && plan().intensity == .contained)
            try check(plan(index:4).intensity == nil && plan(Direction(targetBPM:86)).intensity == .contained)
            try check(plan(force).intensity == .pushed && plan(normal).intensity == nil)
            try check(plan(Direction(sessionOnly:true)).intensity == nil)
            for (key,d) in [("force",force),("neutral",normal),("gentle",gentle)] { add(key,d) }
            let peers = [("force",tags,nil as ListeningMemory.Arrangement?), ("gentle",tags,nil), ("neutral",tags,nil)]
            let ranks = open().recordingRanks(peers,input:Direction(),index:0,currentExclusions:nil)
            try check(ranks.map(\.performanceMatch) == [false,true,false])
            try check(open().recordingRanks(peers,input:Direction(),index:4,currentExclusions:nil).allSatisfy { !$0.performanceMatch })
            m.setCorrected(true,performance:hint.style)
            let ignored = open()
            try check(ignored.learnedPerformance == nil && ignored.correctedPerformances == [hint.style])
            try check(ignored.likedCount == 2 && plan().intensity == nil)
            try check(ignored.learnedBand?.color == color)
            guard let declared = m.addNote("记住" + name + "，力度收一点，140 BPM") else {throw Failure(line:#line)}
            let fixed = open().declaredSettings
            try check(fixed.intensity == .contained && plan().intensity == .contained && plan(index:4).intensity == .contained)
            try check(fixed.accepts(m.cachedControls(for:"gentle"),traits:tags))
            try check(!fixed.accepts(m.cachedControls(for:"force"),traits:tags))
            try check(!fixed.accepts(nil,traits:tags))
            guard let opposite = m.addNote("记住力度更强") else { throw Failure(line:#line) }
            try check(open().declaredSettings.intensity == .pushed)
            guard let reset = m.addNote("记住恢复正常力度") else {throw Failure(line:#line)}
            try check(open().declaredSettings.intensity == nil)
            m.forget(reset)
            try check(open().declaredSettings.intensity == .pushed)
            m.forget(opposite)
            guard let jazz = m.addNote("记住我喜欢爵士") else {throw Failure(line:#line)}
            try check(open().declaredSettings.intensity == nil && plan().intensity == nil)
            m.forget(jazz)
            try check(plan().intensity == .contained)
            m.forget(declared)
            try check(open().learnedPerformance == nil && plan().intensity == nil)
            m.setCorrected(false,performance:hint.style)
            try check(open().learnedPerformance?.style == hint.style)
            m.setEnabled(false)
            try check(open().learnedPerformance == nil && plan().intensity == nil)
            m.setEnabled(true)
            try check(plan().intensity == .contained)
            m.setLiked(false,key:"c",traits:[])
            try check(open().learnedPerformance == nil)
            m.setLiked(true,key:"c",traits:tags)
            try check(open().learnedPerformance != nil)
            m.setLiked(true,key:"force",traits:tags)
            try check(open().learnedPerformance == nil && open().learnedBand?.color == color)
            clock.date.addTimeInterval(21_600)
            try check(open().learnedPerformance?.style == hint.style)
            for i in 0..<33 {m.rememberCached("evict-\(i)",traits:[.instrumental])}
            try check(m.cachedControls(for:"a") == nil && open().learnedPerformance?.style == hint.style)
            clock.advance(31)
            try check(open().learnedPerformance == nil)
            m.clear()
            try check(!open().hasMemory && open().learnedPerformance == nil)
        }
        for value in [Piece.BandStyle.Performance.contained, .pushed, .standard] {
            let style = Piece.BandStyle(family: .metal, color: nil, performance: value)!
            let matching = ListeningMemory.SongSettings.Recording.restoring(nil,traits:[.metal],style:style,
                suggestedBand:nil,bpm:140,meter:nil,key:nil)
            try check(matching?.bandStyle == style)
            let mismatch = ListeningMemory.SongSettings.Recording.restoring(nil,traits:[.rock],style:style,
                suggestedBand:nil,bpm:140,meter:nil,key:nil)
            try check(mismatch == nil)
        }
        print("PASS band performance by recording, cross-day threshold, styles, duration-independent dynamics, correction, privacy and expiry.")
    }

    private static func spokenBandMemory(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        guard let original = memory.addNote("记住我喜欢重金属，力度收一点，140 BPM") else { throw Failure(line:#line) }
        for text in ["不是摇滚，是重金属", "我说的是摇滚，不是民谣", "还不够躁，再猛一点",
                     "还是太民谣了，我要的是摇滚", "别那么猛了", "我不是不要摇滚"] {
            try check(memory.addNote(text) == nil)
        }
        try check(memory.notes.map(\.id) == [original] && memory.declaredSettings.intensity == .contained)
        guard let boost = memory.addNote("记住再猛一点") else { throw Failure(line:#line) }
        let after = ListeningMemory(root: root)
        try check(after.declaredTraits.contains(.metal) && !after.declaredTraits.contains(.rock))
        try check(after.declaredSettings.intensity == .pushed && after.declaredSettings.bpm == 140)
        after.forget(boost)
        let back = ListeningMemory(root: root)
        try check(back.declaredSettings.intensity == .contained && back.declaredSettings.bpm == 140)
        try check(back.addNote("记住我说的是摇滚，不是民谣") != nil)
        let rock = ListeningMemory(root: root)
        try check(rock.declaredTraits.contains(.rock) && !rock.declaredTraits.contains(.folk))
        try check(rock.excludedTraits.isDisjoint(with: [.folk, .rock]))
        try check(rock.addNote("记住我不是不要摇滚，是不要民谣") != nil)
        let veto = ListeningMemory(root: root)
        try check(veto.excludedTraits.contains(.folk) && !veto.excludedTraits.contains(.rock))
        let mixed = ListeningMemory(root: root.appending(path: "mixed"))
        try check(mixed.addNote("记住我喜欢民谣，今晚不是民谣，是摇滚") != nil)
        try check(mixed.declaredTraits.contains(.folk) && !mixed.declaredTraits.contains(.rock))
        let feedback = ListeningMemory(root: root.appending(path: "plain"))
        try check(feedback.addNote("记住重金属，太民谣了") != nil)
        try check(feedback.declaredTraits.contains(.metal) && !feedback.excludedTraits.contains(.folk))
        print("PASS spoken corrections remain temporary, explicit dynamics bind to prior band, forget/restore and mixed scope.")
    }

    private static func inferredPlayers(_ root: URL) throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        for style in ["重金属","硬摇滚"] {
            for mode in ["full","one","two","duplicate","singleDay","expired","dislike","onlyFinish","declared","player","strong","corrected","paused","clear"] {
                let dir=root.appending(path:"\(style)-\(mode)")
                let recipe=Direction().adjustFlash((mode=="strong" ? "记住"+style+"，力度更强" : style)+"，纯音乐")
                for i in 0..<(mode=="one" ? 1:mode=="two" ? 2:3) {
                    let time=start.addingTimeInterval(-Double(mode=="singleDay" ? 1:3-i)*86400)
                    let m=ListeningMemory(root:dir,now:{time})
                    let song=Piece(id:i,direction:recipe,viaFlash:true)
                    let p=song.flashPrompt()
                    let tags=MusicTrait.fromPiece(song,submitted:p)
                    let key = mode=="duplicate" ? "same" : "take-\(i)"
                    m.rememberCached(key,traits:tags,direction:recipe,recording:.init(recipe,prompt:p))
                    if mode=="onlyFinish" {m.record(.finished,key:key,traits:tags)}
                    else if i==1 {m.record(.replay,key:key,traits:tags)}
                    else {m.setLiked(true,key:key,traits:tags)}
                }
                let m=ListeningMemory(root:dir,now:{start})
                switch mode {
                case "declared":try check(m.addNote("记住"+style) != nil)
                case "player":try check(m.addNote("记住加入贝斯") != nil)
                case "paused":m.setEnabled(false)
                case "clear":m.clear()
                case "dislike":m.setLiked(false,key:"take-0",traits:[])
                case "corrected":m.setCorrected(true,trait:style=="重金属" ? .metal:.rock)
                default:break
                }
                let cold=ListeningMemory(root:dir,now:{mode=="expired" ? start.addingTimeInterval(31*86400) : start})
                let value=cold.personalized(Direction(),index:0,flash:true)
                if mode != "full" {
                    if value?.inferredBandPlayers == true {print("Unexpected direct plan",style,mode);fflush(stdout)}
                    try check(value?.inferredBandPlayers != true)
                    continue
                }
                guard let v=value else {throw Failure(line:#line)}
                let p=Piece(id:0,direction:Direction(),viaFlash:true,personalization:v).flashPrompt()
                try check(v.inferredBandPlayers && p.directBandPlan && p.useScore && p.planCaption != nil)
                try check(!p.scoreForPlayback(shortage:true,accepted:true,controls:v.ace))
                try check(p.scoreForPlayback(shortage:false,accepted:true,controls:v.ace))
                try check(p.scoreForPlayback(shortage:true,accepted:false,controls:v.ace))
                try check(cold.personalized(Direction(),index:4,flash:true)?.inferredBandPlayers != true)
                for edit in ["24秒","不要57秒","完整结尾","先写谱","鼓点轻一点","加入吉他","再猛一点","主旋律清晰","固定种子 543"] {
                    let explicit=v.adjustFlash(edit)
                    try check(!explicit.inferredBandPlayers)
                    let changed=Piece(id:0,direction:explicit,viaFlash:true).flashPrompt()
                    try check(!changed.directBandPlan)
                }
                try check(cold.notes.isEmpty && cold.likedCount==2)
            }
        }
        print("PASS cold band instrumentation, established vs single-day evidence, overrides, exploration and privacy.")
    }

    private static func rememberedBandRotation(_ root: URL) throws {
        for style in ["硬摇滚", "重金属"] {
            let folder = root.appending(path: style)
            let store = ListeningMemory(root: folder)
            let note = "记住我喜欢" + style + "，纯音乐，140 BPM，4/4拍，E小调，24秒"
            guard let saved = store.addNote(note) else { throw Failure(line: #line) }
            let reopened = ListeningMemory(root: folder)
            var plans = Set<String>()
            for index in 0..<18 {
                let base = Direction()
                guard let d = reopened.personalized(base, index: index, flash: true) else { throw Failure(line: #line) }
                let piece = Piece(id: index, direction: base, viaFlash: true, personalization: d)
                let p = piece.flashPrompt()
                guard let plan = p.planCaption else { throw Failure(line: #line) }
                try check(plans.insert(plan).inserted && p.bpm == 140 && p.duration == 24)
                try check(MusicTrait.fromPiece(piece, submitted: p).contains(style == "重金属" ? .metal : .rock))
            }
            try check(reopened.notes.map(\.id) == [saved])
        }
        print("PASS saved genre and timing survive arrangement changes across a sequence of takes.")
    }

    private static func bandTempoContext(_ root: URL) throws {
        for style in ["硬摇滚", "重金属"] {
            for preference in ["只听钢琴", "钢琴主奏，大提琴伴奏"] {
                let dir = root.appending(path: style + preference)
                let m = ListeningMemory(root: dir)
                guard let id = m.addNote("记住我喜欢" + preference) else { throw Failure(line: #line) }
                let cold = ListeningMemory(root: dir)
                for (bpm, step, delta) in [(60,"再快一点",6), (66,"再快一点",6), (108,"再慢一点",-6)] {
                    for force in ["", "再猛一点，", "收一点，"] {
                        let text = "只改下一首，" + style + "，" + force + step + "，之后照旧"
                        let edit = cold.refineFlash(text, from: Direction(), playingBPM: bpm)
                        let piece = Piece(id: 1, direction: edit.value, viaFlash: true)
                        let p = piece.flashPrompt()
                        let tags = MusicTrait.fromPiece(piece, submitted: p)
                        try check(edit.tempoAnchor == bpm && p.bpm == bpm + delta && edit.value.sessionOnly)
                        try check(tags.isSuperset(of: [.guitar, .bass, .drums]))
                        try check(!tags.contains(.piano) && !tags.contains(.strings))
                        try check(!tags.contains(delta > 0 ? .brisk : .calm))
                        try check(!p.caption.contains("Solo acoustic piano") && !p.caption.contains("Piano-led"))
                    }
                }
                let first = cold.refineFlash("再快一点", from: Direction(), playingBPM: 108).value
                try check(first.targetBPM == 114 && first.request.contains("钢琴"))
                for turn in ["再长 5 秒", "加入贝斯", "英文女声", "鼓点轻一点"] {
                    let second = cold.refineFlash(turn, from: first, playingBPM: 108, playingSeconds: 32).value
                    let final = cold.refineFlash(style, from: second, playingBPM: 108).value
                    try check(final.targetBPM == 114 && !final.request.contains("钢琴") && !final.request.contains("大提琴"))
                }
                let restated = cold.refineFlash(preference, from: first, playingBPM: 108).value
                let kept = cold.refineFlash(style, from: restated).value
                try check(kept.request.contains("钢琴") && kept.targetBPM == 114)
                try check(cold.notes.map(\.id) == [id])
            }
        }
        print("PASS relative band tempo drops inherited parts only, protects explicit roles and resulting tempo labels.")
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try spokenSingerMemory(root.appending(path: "spoken-singer"))
        try rememberedBandRotation(root.appending(path: "rotation"))
        try bandTempoContext(root.appending(path: "tempo-role"))
        try bandPerformance(root.appending(path:"performance"))
        try inferredPlayers(root.appending(path:"learned-players"))
        try spokenBandMemory(root.appending(path: "spoken-band"))
        try learnedBandStyles(root.appending(path: "band-learning"))
        try neutralBand(root.appending(path: "band-neutral"))
        try rememberedBandStyles(root.appending(path: "band-variant"))
        try bandCorrections(root.appending(path: "band-corrections"))
        do {
            let dir = root.appending(path: "intensity")
            let memory = ListeningMemory(root: dir)
            guard let preferred = memory.addNote("记住我喜欢重金属") else { throw Failure(line: #line) }
            for cue in ["收一点但还是重金属", "别这么躁", "躁一点", "再燥一点", "太躁了", "只改下一首，躁一点，之后照旧"] {
                try check(memory.addNote(cue) == nil)
            }
            let reopened = ListeningMemory(root: dir)
            try check(reopened.notes.map(\.id) == [preferred] && reopened.declaredTraits == [.metal])
            let d = Direction().adjustFlash("重金属，纯音乐")
            let less = reopened.refineFlash("别那么躁", from: d, playingBPM: 146).value
            try check(less.intensity == .contained && less.bpm == 146 && less.targetBPM == nil)
            let switched = reopened.refineFlash("换回民谣", from: less).value
            try check(switched.intensity == nil && switched.intensityTempo == nil && switched.targetBPM == nil)
            let fixed = reopened.refineFlash("别这么躁，速度别变", from: d, playingBPM: 146)
            try check(fixed.tempoAnchor == 146 && fixed.value.targetBPM == 146 && fixed.value.intensity == .contained)
            print("PASS private band dynamics and independent tempo hold leave the explicit genre untouched.")
        }
        for style in [MusicTrait.rock, .metal] {
            let dir = root.appending(path: "band-\(style.rawValue)")
            let today = Date(timeIntervalSince1970: 1_800_000_000)
            for i in 0..<3 {
                let at = today.addingTimeInterval(Double(i - 3) * 86400)
                let old = ListeningMemory(root: dir, now: { at })
                old.setLiked(true, key: "old-\(i)", traits: [.piano, .instrumental, .folk, .calm], bpm: 66 + i)
            }
            let m = ListeningMemory(root: dir, now: { today })
            try check(m.inferredTempo != nil && m.addNote("躁一点") == nil)
            guard let note = m.addNote("记住我喜欢" + style.title) else { throw Failure(line: #line) }
            let cold = ListeningMemory(root: dir, now: { today })
            try check(cold.declaredTraits.contains(style))
            for index in [0, 3, 4] {
                let plan = cold.personalized(Direction(), index: index, flash: true)
                let piece = Piece(id: index, direction: Direction(), viaFlash: true, personalization: plan)
                let render = piece.flashPrompt()
                try check(render.bpm >= 128 && !render.caption.contains("Quiet dynamics"))
                try check(MusicTrait.fromPiece(piece, submitted: render).contains(style))
            }
            cold.forget(note)
            try check(!cold.declaredTraits.contains(style))
            if style == .rock {
                cold.addNote("记住不要摇滚")
                let energized = cold.refineFlash("躁一点", from: Direction()).value
                try check(!Direction.requestsBand(energized.request))
                try check(Direction.requestsBand(cold.refineFlash("这次来点摇滚", from: Direction()).value.request))
                try check(cold.excludedTraits.contains(.rock))
            }
        }
        print("PASS explicit rock and metal over inferred ballad, session drive, genre veto and deliberate override.")
        try singleRoleLearning(root.appending(path: "role-learning"))
        try componentFeedback(root.appending(path: "component-feedback"))
        try namedPlayer(root.appending(path: "single-role"))
        try intentionalListening(root.appending(path: "intentional"))
        try overnightVisits(root.appending(path: "overnight"))
        try recentChoices(root.appending(path: "recent-choices"))
        try recentMatchPriority(root.appending(path: "recent-match-priority"))
        try replayAfterAutoplay(root.appending(path: "replay-autoplay"))
        if CommandLine.arguments.contains("--intent-only") { return }
        try listeningScopes(root.appending(path: "listening-scopes"))
        try spokenScopes(root.appendingPathComponent("spoken-scopes"))
        if CommandLine.arguments.contains("--scope-only") { return }
        if CommandLine.arguments.contains("--recording-only") {
            try exactTakes(root.appendingPathComponent("exact-takes"))
            return
        }
        let editor = ListeningMemory(root: root.appending(path:"editor"))
        let maximum = "记住我喜欢钢琴".padding(toLength: MusicInstruction.limit, withPad: "呀", startingAt: 0)
        try check(editor.addNote(maximum + "，不要记住这次") == nil && editor.notes.isEmpty)
        try check(editor.addNote(maximum) != nil && editor.notes.first?.text == maximum)
        try preferences(root.appendingPathComponent("notes"))
        try vocalForm(root.appendingPathComponent("vocal-form"))
        do {
            let ask = "来点摇滚或者重金属都可以"
            for (index, pair) in [
                ("记住我喜欢摇滚", MusicTrait.rock), ("以后不要重金属", .rock),
                ("记住我喜欢重金属", .metal), ("以后不要摇滚", .metal)
            ].enumerated() {
                let dir = root.appending(path: "band-choice-\(index)")
                let m = ListeningMemory(root: dir)
                guard let id = m.addNote(pair.0) else { throw Failure(line: #line) }
                func choice(_ text: String) -> MusicTrait? {
                    let d = m.refineFlash(text, from: Direction()).value
                    return MusicTrait.band(in: MusicTrait.learnable(from: d.request))
                }
                try check(choice(ask) == pair.1 && m.addNote(ask) == nil)
                try check(choice("我想听摇滚，结果还是通俗民谣") == .rock)
                try check(choice("说好的重金属呢怎么又是轻音乐") == .metal)
                try check(m.addNote("我想听摇滚，结果还是通俗民谣") == nil)
                try check(ListeningMemory(root: dir).notes.map(\.id) == [id])
                m.setEnabled(false)
                try check(choice(ask) == .metal)
                m.setEnabled(true)
                try check(choice(ask) == pair.1)
                m.forget(id)
                try check(choice(ask) == .metal && m.notes.isEmpty)
            }
            print("PASS two-style choice respects preference and veto, exact correction wins, pause and forget release it.")
            let m = ListeningMemory(root: root.appending(path: "mixed-band-context"))
            try check(m.addNote("记住我喜欢轻音乐，民谣，钢琴主奏，纯音乐，76 BPM") != nil)
            let mixed = "记住我喜欢民谣，今晚给我来点摇滚或者重金属"
            let song = m.refineFlash(mixed, from: Direction(), playingBPM: 96).value
            let prompt = Piece(id: 2, direction: song, viaFlash: true).flashPrompt()
            try check(song.sessionOnly && prompt.bpm >= 146 && prompt.lyrics.isEmpty &&
                prompt.planCaption?.contains("Heavy metal.") == true && !song.request.contains("钢琴"))
            let explicit = m.refineFlash("记住我喜欢民谣，今晚重金属，92 BPM", from: Direction()).value
            try check(explicit.targetBPM == 92 && m.addNote(mixed) != nil && m.notes.first?.text == "记住我喜欢民谣")
        }
        do {
            let dir = root.appendingPathComponent("unexpected-voice")
            let store = ListeningMemory(root: dir)
            try check(store.addNote("记住我喜欢英文女声") != nil)
            let original = store.notes.map(\.id)
            for text in ["说好了纯音乐，怎么还有人声", "明明说了不要人声，怎么还有人声",
                         "不是说好纯音乐了吗？怎么还有人在唱歌呀？", "怎么还有人在哼唱"] {
                let edit = store.refineFlash(text, from: Direction().adjustFlash("英文女声，96 BPM")).value
                try check(Piece(id: 2, direction: edit, viaFlash: true).flashPrompt().lyrics.isEmpty)
                try check(store.addNote(text) == nil)
            }
            let baseline = Direction().adjustFlash("英文女声，96 BPM")
            for text in ["只要哼唱，不要歌词", "Humming only, no lyrics"] {
                let hum = store.refineFlash(text, from: baseline).value
                let prompt = Piece(id: 2, direction: hum, viaFlash: true).flashPrompt()
                let stamp = ListeningMemory.SongSettings.Recording(hum, prompt: prompt)
                try check(hum.isHumming && hum.sessionOnly && prompt.singleSinger == .femaleVoice)
                try check(stamp.language == nil && stamp.chorusCount == nil && stamp.instrumentalOutro == nil)
                try check(store.addNote(text) == nil)
            }
            for text in ["别哼唱", "我没说不要女声，只是别哼", "副歌只要哼唱，主歌正常唱", "这里有人在哼吗"] {
                try check(store.addNote(text) == nil)
            }
            try check(ListeningMemory(root: dir).notes.map(\.id) == original)
            print("PASS unexpected vocals and temporary singing changes never overwrite a saved singer preference.")
        }
        try drumChoices(root.appending(path: "drum-choices"))
        try learnedTempo(root.appendingPathComponent("tempo"))
        try voiceWithPriorChoices(root.appendingPathComponent("voice-with-history"))
        try declaredSongSettings(root.appending(path: "settings"))
        try vocalLanguages(root.appending(path: "vocal-languages"))
        try singerExclusions(root.appendingPathComponent("singer-exclusions"))
        try permissions(root.appendingPathComponent("permissions"))
        try retainedParts(root.appendingPathComponent("retained-parts"))
        try instrumentChanges(root.appendingPathComponent("player-changes"))
        try passagePreferences(root.appendingPathComponent("passage-changes"))
        try variationPreferences(root.appendingPathComponent("variation-changes"))
        try implicitSampling(root.appendingPathComponent("implicit-sampling"))
        try openingPreferences(root.appendingPathComponent("opening"))
        try vocalAccompaniment(root.appendingPathComponent("vocal-backing"))
        try scopes(root.appendingPathComponent("scopes"))
        try arrangements(root.appendingPathComponent("roles"))
        try learnedParts(root.appendingPathComponent("learned-parts"))
        if CommandLine.arguments.contains("--opening-only") { return }
        try localEdits(root.appendingPathComponent("context"))
        try styleChoices(root.appendingPathComponent("styles"))
        try exactTakes(root.appendingPathComponent("exact-takes"))
        try exclusions(root.appendingPathComponent("exclusions"))
        try refinements(root.appendingPathComponent("refinements"))
        try behavior(root.appendingPathComponent("behavior"))
        try repeatedFeedback(root.appendingPathComponent("repeated-feedback"))
        try recentlyHeard(root.appendingPathComponent("recently-heard"))
        try implicitListening(root.appendingPathComponent("listening"))
        try skipDiscount(root.appendingPathComponent("discount"))
        try technicalCorrections(root.appending(path: "technical-corrections"))
        try favoriteBreak(root.appendingPathComponent("favorite-break"))
        try styleBreakWithSharedTraits(root.appendingPathComponent("shared-style-break"))
        try adaptiveMix(root.appendingPathComponent("adaptive-mix"))
        try timeContrast(root.appendingPathComponent("time-contrast"))
        try introSkips(root.appendingPathComponent("intro-skips"))
        try transientBreak(root.appendingPathComponent("preview"))
        try reversibleFeedback(root.appendingPathComponent("reversible-feedback"))
        try corrections(root.appendingPathComponent("corrections"))
        try correctionPairs(root.appendingPathComponent("pairs"))
        do {
            let path = root.appending(path: "delayed-favorite")
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var memory = ListeningMemory(root: path, now: { now })
            let first = memory.pendingLikeMoment(), second = memory.pendingLikeMoment()
            try check(first != nil && second != nil && memory.likedCount == 0 && !memory.hasMemory)
            memory.setLiked(true, key: "newer", traits: [.folk])
            memory.setLiked(true, key: "later", traits: [.folk])
            try check(memory.recentFocusTraits == [.folk])
            memory.dismissRecentFocus()
            memory.setLiked(true, key: "first", traits: [.jazz], moment: first)
            memory.setLiked(true, key: "second", traits: [.jazz], moment: second)
            memory = ListeningMemory(root: path, now: { now })
            try check(memory.likedCount == 4 && memory.recentFocusTraits.isEmpty)
            let a = memory.pendingLikeMoment(), b = memory.pendingLikeMoment()
            now = now.addingTimeInterval(6 * 3600 + 1)
            memory.setLiked(true, key: "expired-a", traits: [.classical], moment: a)
            memory.setLiked(true, key: "expired-b", traits: [.classical], moment: b)
            try check(memory.likedCount == 6 && memory.recentFocusTraits.isEmpty)
            memory.setEnabled(false)
            try check(memory.pendingLikeMoment() == nil)
            print("PASS late saves cannot re-open a dismissed or expired six-hour focus.")
        }
        for mode in ["pausedAtTap","pausedAtSave","reset","normal","forgot"] {
            let path = root.appending(path: "late-dimensions-" + mode)
            let memory = ListeningMemory(root: path)
            func learning(_ flag: Bool) {
                memory.setLearnsLanguage(flag)
                memory.setLearnsTempo(flag)
                memory.setLearnsPresets(flag)
            }
            if mode == "pausedAtTap" { learning(false) }
            let moment = memory.pendingLikeMoment()
            try check(moment != nil && memory.likedCount == 0)
            if mode == "pausedAtTap" { learning(true) }
            if mode == "pausedAtSave" { learning(false) }
            if mode == "reset" {
                memory.resetLanguageEvidence()
                memory.resetTempoEvidence()
                memory.resetPresetEvidence()
            }
            if mode == "forgot" { memory.clear() }
            memory.setLiked(true, key: "delayed", traits: [.femaleVoice, .jazz], preset: .varied,
                            language: .english, bpm: 96, moment: moment)
            learning(true)
            let cold = ListeningMemory(root: path)
            let accepted = mode == "normal"
            try check(cold.likedCount == (mode == "forgot" ? 0 : 1))
            try check(cold.hasLanguageEvidence == accepted && cold.hasTempoEvidence == accepted)
            try check(cold.preset(for: "delayed") == (accepted ? .varied : nil))
        }
        print("PASS pending favorites honor disabled and reset evidence at both tap and save.")
        try privacy(root.appendingPathComponent("privacy"))
        try visits()
        try visitCoverage()
        print("Listening memory and visit checks passed.")
    }

    private static func vocalLanguages(_ root: URL) throws {
        let clock = Clock()
        let memory = ListeningMemory(root: root, now: { clock.date })
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        let tags: Set<MusicTrait> = [.femaleVoice]
        for i in 0..<3 {
            let key = "track-\(i)"
            let d = Direction(vocalLanguage: .cantonese)
            memory.rememberCached(key, traits: tags, recording: .init(d))
            memory.record(.finished, key: key, traits: tags)
            try check(memory.inferredLanguage == nil)
            memory.setLiked(true, key: key, traits: tags)
            memory.record(.replay, key: key, traits: tags)
            if i == 1 { clock.advance(1) }
        }
        let learned = load()
        let wanted = ListeningMemory.LanguageInsight(language: .cantonese, recordings: 3, days: 2)
        try check(learned.inferredLanguage == wanted)
        let singer = Direction().adjustFlash("男声")
        let selected = learned.personalized(singer, index: 0, flash: true)!
        let plan = Piece(id: 0, direction: singer, viaFlash: true, personalization: selected).flashPrompt()
        try check(plan.caption.contains("male vocal in Cantonese") && plan.language == "zh")
        try check(learned.personalized(singer, index: 4, flash: true) == nil)
        try check(learned.personalized(singer, index: 0, flash: true, local: false) == nil)
        try check(learned.personalized(Direction().adjustFlash("今晚英文女声"), index: 0, flash: true) == nil)
        let forbidden = Direction().adjustFlash("不要粤语")
        try check(learned.personalized(forbidden, index: 0, flash: true)?.suggestedLanguage == nil)
        learned.setLearnsLanguage(false)
        try check(load().inferredLanguage == nil && load().likedCount == 3)
        learned.setLearnsLanguage(true)
        try check(load().inferredLanguage == wanted)
        learned.setCorrected(true, trait: .femaleVoice)
        for i in 0..<12 {
            let recipe = learned.personalized(Direction(), index: i, flash: true)
            let prompt = Piece(id: i, direction: Direction(), viaFlash: true, personalization: recipe).flashPrompt()
            try check(prompt.lyrics.isEmpty == ![3,7,10].contains(i))
            if !prompt.lyrics.isEmpty { try check(prompt.caption.contains("Cantonese")) }
        }
        clock.advance(30)
        try check(learned.inferredLanguage == nil)
        clock.advance(-30)
        try check(learned.inferredLanguage == wanted)
        learned.resetLanguageEvidence()
        try check(!load().hasLanguageEvidence && load().inferredLanguage == nil && load().likedCount == 3)
        print("PASS single-language votes, singer-only edits, cache expiry, privacy and instrumental slots.")
    }

    private static func declaredSongSettings(_ root: URL) throws {
        let initial = ListeningMemory(root: root)
        let phrase = "记住我喜欢英文女声，87 BPM，3/4拍，降 B 大调，每首一分半"
        let id = initial.addNote(phrase)!
        let memory = ListeningMemory(root: root)
        let settings = memory.declaredSettings
        try check(settings.bpm == 87 && settings.meter == "3/4" && settings.key == "B♭ major")
        try check(settings.seconds == 90 && settings.language == .english)
        for index in [0, 4, 9] {
            let value = memory.personalized(Direction(), index: index, flash: true)!
            let plan = Piece(id: index, direction: value, viaFlash: true).flashPrompt()
            try check(plan.bpm == 87 && plan.duration == 90 && plan.language == "en")
            try check(value.renderedMeter == "3/4" && value.renderedKey == "B♭ major")
            if index == 0 {
                let exact = ListeningMemory.SongSettings.Recording(value, prompt: plan, duration: plan.duration)
                memory.rememberCached("exact", traits: [.femaleVoice], recording: exact)
                memory.rememberCached("coarse", traits: [.femaleVoice])
                memory.rememberCached("wrong", traits: [.femaleVoice], direction: value.adjustFlash("4/4拍"))
            }
        }
        try check(ListeningMemory(root: root).preferredOpeningKeys == ["exact"])
        let local = memory.personalized(Direction(), index: 4, flash: true, local: false)
        try check(local?.targetBPM == nil && local?.targetSeconds == nil && local?.vocalLanguage == nil)
        for command in ["今晚改用粤语", "记住我喜欢粤语女声", "记住我喜欢纯音乐"] {
            let edit = memory.refineFlash(command, from: Direction()).value
            try check(edit.targetBPM == 87 && edit.targetSeconds == 90 && edit.renderedMeter == "3/4")
            try check(edit.vocalLanguage == (command.contains("粤语") ? .cantonese : nil))
        }
        let faster = memory.addNote("记住 100 BPM，但这首用 72 BPM")!
        try check(memory.declaredSettings.bpm == 100 && memory.preferredOpeningKeys.isEmpty)
        memory.forget(faster)
        try check(memory.declaredSettings == settings)
        memory.setEnabled(false)
        try check(memory.declaredSettings == .init() && memory.cachedControls(for: "exact") == nil)
        memory.setEnabled(true)
        try check(memory.declaredSettings == settings)
        memory.forget(id)
        try check(ListeningMemory(root: root).declaredSettings == .init())
        let mixed = "remember 90 seconds, for this song only 48 seconds"
        try check(memory.refineFlash(mixed, from: Direction()).value.targetSeconds == 48)
        try check(memory.addNote(mixed) != nil && ListeningMemory(root: root).declaredSettings.seconds == 90)
        memory.clear()
        try check(memory.declaredSettings == .init() && memory.cachedControls(for: "exact") == nil)
        print("PASS explicit song settings, exploration, mixed clauses, cache receipts and privacy.")
    }

    private static func vocalAccompaniment(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        let voice: Set<MusicTrait> = [.femaleVoice]
        memory.rememberCached("one", traits: voice, plannedBacking: [.guitar, .cello])
        memory.rememberCached("two", traits: voice, plannedBacking: [.piano])
        memory.rememberCached("old", traits: voice)
        memory.rememberCached("private", traits: voice, direction: Direction(sessionOnly: true), plannedBacking: [.piano])
        try check(memory.plannedBacking(for: "private").isEmpty && memory.insights.isEmpty)
        try check(memory.addNote("记住我喜欢女声") != nil)
        try check(memory.preferredOpeningKeys == ["one", "two", "old"])
        for (veto, ok) in [
            ("以后不要吉他", Set(["two", "old"])),
            ("以后不要弦乐", ["two", "old"]),
            ("以后不要大提琴伴奏", ["two", "old"]),
            ("以后不要小提琴伴奏", ["one", "two", "old"]),
            ("以后不要钢琴伴奏", ["one", "old"]),
            ("以后不要钢琴主奏", ["one", "two", "old"])
        ] {
            guard let id = memory.addNote(veto) else { throw Failure(line: #line) }
            try check(ListeningMemory(root: root).preferredOpeningKeys == ok)
            memory.forget(id)
            try check(memory.preferredOpeningKeys == ["one", "two", "old"])
        }
        memory.setLiked(true, key: "one", traits: voice)
        memory.record(.replay, key: "two", traits: voice)
        for i in 0..<33 { memory.rememberCached("next-\(i)", traits: voice) }
        let reopened = ListeningMemory(root: root)
        try check(reopened.plannedBacking(for: "one") == [.guitar, .cello])
        try check(reopened.plannedBacking(for: "two") == [.piano])
        try check(reopened.tags(for: "one") == voice && reopened.tags(for: "two") == voice)
        try check(reopened.insights.allSatisfy { $0.trait == .femaleVoice } && reopened.learnedArrangement == nil)
        reopened.setEnabled(false)
        try check(reopened.plannedBacking(for: "one").isEmpty && reopened.preferredOpeningKeys.isEmpty)
        reopened.setEnabled(true)
        try check(reopened.plannedBacking(for: "one") == [.guitar, .cello])
        reopened.clear()
        try check(reopened.plannedBacking(for: "one").isEmpty && reopened.plannedBacking(for: "two").isEmpty)
        print("PASS backing-only vetoes, lead differences, legacy tags, no votes, journal rotation, pause and clear.")
    }

    private static func singerExclusions(_ root: URL) throws {
        func load() -> ListeningMemory { ListeningMemory(root: root) }
        let plain = Direction()
        for singer in [MusicTrait.femaleVoice, .maleVoice] {
            let other: MusicTrait = singer == .femaleVoice ? .maleVoice : .femaleVoice
            var memory = load()
            memory.clear()
            memory.rememberCached("original", traits: [singer])
            memory.rememberCached("other", traits: [other])
            memory.rememberCached("quiet", traits: [.instrumental])
            memory.rememberCached("mixed", traits: [.vocal])
            memory.rememberCached("unknown", traits: [.piano])
            let preference = "记住我喜欢" + singer.title
            memory.addNote(preference)
            try check(memory.addNote("今天不要" + singer.title) == nil)
            try check(memory.addNote("记住副歌不要" + singer.title) != nil)
            try check(memory.excludedTraits.isEmpty && memory.preferredOpeningKeys == ["original"])
            guard let veto = memory.addNote("以后不要" + singer.title) else { throw Failure(line: #line) }
            memory.setLiked(true, key: "original", traits: [singer])
            memory.record(.replay, key: "original", traits: [singer])
            memory = load()
            try check(memory.declaredTraits.isEmpty && memory.excludedTraits == [singer])
            try check(!memory.insights.contains { $0.trait.group == "voice" })
            try check(memory.preferredOpeningKeys == ["other", "quiet"])
            try check(memory.affinity(for: "original", traits: [singer]) < 0)
            try check(memory.affinity(for: "mixed", traits: [.vocal]) < 0)
            try check(!ListeningMemory.matches([.piano], requiring: [], excluding: [singer]))
            for index in 0..<12 {
                let plan = memory.personalized(plain, index: index, flash: true)
                let song = Piece(id: index, direction: plain, viaFlash: true, personalization: plan)
                try check(!MusicTrait.fromPiece(song).contains(singer))
            }
            let local = memory.refineFlash("这次换成" + singer.title, from: plain).value
            try check(local.sessionOnly && MusicTrait.fromPiece(Piece(id: 0, direction: local, viaFlash: true)).contains(singer))
            try check(memory.excludedTraits == [singer])
            for line in [preference, "以后允许" + singer.title, "以后别去掉" + singer.title] {
                guard let restore = memory.addNote(line) else { throw Failure(line: #line) }
                try check(load().excludedTraits.isEmpty && load().preferredOpeningKeys == ["original"])
                memory.forget(restore)
                try check(load().excludedTraits == [singer])
            }
            memory.forget(veto)
            try check(load().preferredOpeningKeys == ["original"])
        }

        let memory = load()
        memory.clear()
        memory.rememberCached("male", traits: [.maleVoice])
        memory.rememberCached("female", traits: [.femaleVoice])
        memory.rememberCached("quiet", traits: [.instrumental])
        memory.addNote("记住我喜欢人声")
        memory.addNote("remember I don't like male vocals")
        try check(memory.preferredOpeningKeys == ["female"])
        let plan = memory.personalized(plain, index: 4, flash: true)
        try check(MusicTrait.fromPiece(Piece(id: 7, direction: plain, viaFlash: true, personalization: plan)).contains(.femaleVoice))
        memory.addNote("以后不要女声")
        try check(memory.declaredTraits.isEmpty && load().preferredOpeningKeys == ["quiet"])
        let quiet = memory.personalized(plain, index: 4, flash: true)
        try check(Piece(id: 3, direction: plain, viaFlash: true, personalization: quiet).flashPrompt().lyrics.isEmpty)
        memory.addNote("记住我喜欢人声")
        try check(load().excludedTraits.isEmpty && load().preferredOpeningKeys == ["male", "female"])
        print("Singer vetoes survive restart, override replay, preserve local edits and allow explicit reversal.")
    }

    private static func permissions(_ root: URL) throws {
        func load() -> ListeningMemory { ListeningMemory(root: root) }
        for (trait, release) in [(MusicTrait.maleVoice, "以后允许男声"), (.femaleVoice, "以后可以听女声"),
                                 (.guitar, "以后允许吉他"), (.rock, "以后可以听摇滚")] {
            var memory = load()
            memory.clear()
            try check(memory.addNote(release) == nil && memory.notes.isEmpty)
            memory.addNote("以后不要" + trait.title)
            try check(memory.excludedTraits == [trait])
            memory.setEnabled(false)
            try check(memory.addNote(release) == nil)
            memory.setEnabled(true)
            guard let permission = memory.addNote(release) else { throw Failure(line: #line) }
            memory = load()
            try check(memory.excludedTraits.isEmpty && memory.declaredTraits.isEmpty && memory.insights.isEmpty)
            try check(memory.personalized(Direction(), index: 0, flash: true) == nil)
            try check(memory.addNote(release) == nil)
            memory.forget(permission)
            try check(load().excludedTraits == [trait])
        }
        let memory = load()
        memory.clear()
        memory.addNote("以后只听男声")
        memory.addNote("以后不要女声")
        memory.addNote("以后允许女声")
        try check(load().declaredTraits == [.maleVoice] && load().excludedTraits.isEmpty)
        print("Permissions only revoke existing exclusions, without a positive vote or a new voice requirement.")
    }

    private static func implicitSampling(_ root: URL) throws {
        let stamp = Clock()
        let tags: Set<MusicTrait> = [.jazz, .instrumental, .guitar]
        let manual = Direction().adjustFlash("温度 1.09，top_k 135，top_p 0.97")
        let natural = Direction().adjustFlash("变化丰富一点")
        try check(natural.ace.sampling == manual.ace.sampling && manual.ace.feedbackPreset == nil)
        try check(natural.ace.feedbackPreset == .varied && natural.adjustFlash("少重复").ace.feedbackPreset == nil)
        try check(natural.adjustFlash("种子 42").ace.feedbackPreset == nil)
        var active = ListeningMemory(root: root, now: { stamp.date })
        for i in 0..<8 {
            active.rememberCached("uncounted-\(i)", traits: tags, preset: .varied)
        }
        try check(active.inferredPreset == nil && active.presetToTry(index: 2) == nil)
        for i in 0..<2 {
            active.record(.finished, key: "neutral-\(i)", traits: tags, preset: .standard)
        }
        try check(active.presetToTry(index: 2) == .varied && active.presetToTry(index: 4) == nil)
        active.clear()
        for day in 0..<2 {
            stamp.advance(1)
            active.setLiked(true, key: "yes-\(day)", traits: tags, preset: .varied)
            active.record(.replay, key: "yes-\(day)", traits: tags)
            active.record(.skipped, key: "no-\(day)", traits: tags, preset: .standard)
            if day == 0 { try check(active.inferredPreset == nil) }
        }
        active = ListeningMemory(root: root, now: { stamp.date })
        try check(active.inferredPreset == .varied && active.presetToTry(index: 2) == nil)
        for index in 0..<10 {
            let automatic = active.personalized(Direction(), index: index, flash: true)
            try check((automatic?.ace.feedbackPreset == .varied) == (index % 5 != 4))
        }
        let explicit = active.refineFlash("今晚旋律稳定一点", from: Direction()).value
        try check(explicit.sessionOnly && explicit.ace.feedbackPreset == .steady)
        try check(active.addNote("今晚旋律稳定一点") == nil && active.inferredPreset == .varied)
        let revert = active.addNote("记住恢复默认变化")!
        try check(active.personalized(Direction(), index: 2, flash: true)?.ace.needsFlash != true)
        active.forget(revert)
        try check(active.personalized(Direction(), index: 2, flash: true)?.ace.feedbackPreset == .varied)
        active.setLearnsPresets(false)
        try check(active.inferredPreset == nil && active.presetToTry(index: 2) == nil)
        try check(!ListeningMemory(root: root).learnsPresets && active.likedCount == 2)
        active.setLearnsPresets(true)
        try check(active.inferredPreset == .varied)
        let tagsBefore = active.declaredTraits
        let oldKeys = active.recentlyHeardKeys
        active.record(.replay, key: "no-0", traits: tags)
        try check(active.inferredPreset == nil)
        active.record(.skipped, key: "no-0", traits: tags)
        // Both distinct recordings now have their last skip on the same
        // listening day. Repeating one must not count the old day twice.
        try check(active.inferredPreset == nil)
        stamp.advance(1)
        active.record(.skipped, key: "no-0", traits: tags)
        try check(active.inferredPreset == .varied)
        active.resetPresetEvidence()
        active = ListeningMemory(root: root, now: { stamp.date })
        try check(active.inferredPreset == nil && active.likedCount == 2 && active.learnsPresets)
        try check(active.declaredTraits == tagsBefore && active.recentlyHeardKeys == oldKeys)
        stamp.advance(16)
        try check(active.inferredPreset == nil && active.presetToTry(index: 2) == nil)
        active.clear()
        try check(!active.hasMemory && active.inferredPreset == nil)
        print("PASS matched presets, numeric isolation, evidence deduplication, discovery, controls, expiry and fallback.")
    }

    private static func variationPreferences(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        memory.addNote("记住我喜欢钢琴主奏，大提琴伴奏")
        let before = memory.declaredTraits
        guard let id = memory.addNote("记住我喜欢变化丰富一点，少重复") else { throw Failure(line: #line) }
        let cold = ListeningMemory(root: root)
        guard let baseline = cold.personalized(Direction(), index: 0, flash: true) else { throw Failure(line: #line) }
        try check(baseline.ace.sampling["music"]?["temperature"] == 1.09)
        try check(baseline.ace.sampling["music"]?["penalty"] == 1.28 && before == cold.declaredTraits)
        let edit = "今晚旋律稳定一点，固定种子 42"
        let temporary = cold.refineFlash(edit, from: Direction()).value
        try check(temporary.sessionOnly && cold.addNote(edit) == nil && temporary.ace.seed == 42)
        try check(temporary.request.contains("大提琴伴奏") && temporary.ace.sampling["music"]?["temperature"] == 0.87)
        try check(temporary.ace.sampling["music"]?["penalty"] == 1.28)
        let restored = ListeningMemory(root: root)
        try check(restored.personalized(Direction(), index: 0, flash: true) == baseline)
        try check(restored.personalized(Direction(), index: 0, flash: true, local: false)?.ace == ACEControls())
        let changed = restored.addNote("以后变化小一点")!
        try check(restored.personalized(Direction(), index: 0, flash: true)?.ace.sampling["music"]?["temperature"] == 0.87)
        restored.forget(changed)
        try check(restored.personalized(Direction(), index: 0, flash: true) == baseline)
        restored.setEnabled(false)
        try check(restored.personalized(Direction(), index: 0, flash: true) == nil)
        restored.setEnabled(true)
        restored.forget(id)
        try check(restored.personalized(Direction(), index: 0, flash: true)?.ace == ACEControls())
        print("PASS persistent variation and repetition, private override, unchanged cast, pause, correction and forget.")
    }

    private static func passagePreferences(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        memory.addNote("记住我喜欢纯音乐")
        memory.addNote("记住我喜欢钢琴主奏，大提琴伴奏")
        let phrase = "今晚副歌把钢琴换成吉他"
        let temp = memory.refineFlash(phrase, from: Direction()).value
        try check(temp.sessionOnly && memory.addNote(phrase) == nil && memory.notes.count == 2)
        try check(temp.request.contains("大提琴伴奏") && temp.request.contains("副歌"))
        let saved = memory.addNote("以后只在副歌把钢琴换成吉他")!
        let cold = ListeningMemory(root: root)
        func plan(_ m: ListeningMemory) -> String {
            let d = m.personalized(Direction(), index: 3, flash: true) ?? Direction()
            return Piece(id: 3, direction: d, viaFlash: true).flashPrompt().caption
        }
        try check(plan(cold).contains("Verse: Piano lead. Chorus: Guitar lead.") && !cold.declaredTraits.contains(.guitar))
        cold.setEnabled(false)
        try check(cold.personalized(Direction(), index: 3, flash: true) == nil)
        cold.setEnabled(true)
        let ban = cold.addNote("以后不要吉他")!
        try check(!plan(cold).contains("Chorus: Guitar"))
        cold.forget(ban)
        try check(plan(cold).contains("Chorus: Guitar lead."))
        cold.forget(saved)
        try check(!plan(ListeningMemory(root: root)).contains("Chorus: Guitar"))
        print("PASS conditional chorus preference, temporary scope, pause, exclusion, revocation and reload.")
    }

    private static func instrumentChanges(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        memory.addNote("记住我喜欢爵士和女声")
        let old = memory.addNote("记住我喜欢小提琴主奏，大提琴伴奏")!
        for line in ["今晚把小提琴换成吉他", "tonight replace violin with guitar"] {
            let now = memory.refineFlash(line, from: Direction()).value
            try check(now.sessionOnly && now.request.contains("吉他主奏") && now.request.contains("大提琴伴奏"))
            try check(memory.addNote(line) == nil && memory.notes.count == 2)
        }
        let edit = "以后把小提琴换成吉他"
        let now = memory.refineFlash(edit, from: Direction()).value
        try check(now.request.contains("吉他主奏") && now.request.contains("大提琴伴奏"))
        let id = memory.addNote(edit)!
        let reload = ListeningMemory(root: root)
        try check(reload.notes.first?.traits == [.guitar] && reload.excludedTraits.isEmpty)
        for index in 0..<5 {
            let request = reload.personalized(Direction(), index:index, flash:true)?.request ?? ""
            try check(request.contains("吉他主奏，大提琴伴奏") && request.contains("爵士") &&
                      request.contains("女声") && !request.contains("小提琴"))
        }
        reload.forget(id)
        try check(ListeningMemory(root: root).declaredArrangement?.cue == "小提琴主奏，大提琴伴奏")
        reload.addNote("from now on replace violin with guitar")
        reload.forget(old)
        let forgotten = ListeningMemory(root: root)
        try check(forgotten.declaredArrangement == nil && !forgotten.declaredTraits.contains(.strings))
        forgotten.addNote("以后把吉他换成钢琴，再把钢琴换成小提琴")
        let final = ListeningMemory(root: root)
        try check(final.notes.first?.traits == [.strings] && final.excludedTraits.isEmpty)
        try check(final.personalized(Direction(), index:0, flash:true)?.request.contains("小提琴") == true)
        for (i, suffix) in ["保留长笛伴奏", "长笛伴奏保留", "长笛伴奏不变"].enumerated() {
            let folder = root.appending(path: "retained-\(i)")
            let original = ListeningMemory(root: folder)
            let first = original.addNote("记住我喜欢吉他主奏，长笛伴奏")!
            original.addNote("以后把吉他换成小提琴，" + suffix)
            try check(original.declaredArrangement?.cue == "小提琴主奏，长笛伴奏")
            original.forget(first)
            let reloaded = ListeningMemory(root: folder)
            try check(reloaded.declaredArrangement == nil && reloaded.declaredTraits == [.strings])
        }
        print("PASS replace one declared player, temporary isolation, chained edits, reload and forgetting either note.")
    }

    private static func retainedParts(_ root: URL) throws {
        func load() -> ListeningMemory { ListeningMemory(root: root) }
        let memory = load()
        let pair = "吉他主奏，钢琴伴奏"
        guard let voice = memory.addNote("记住我喜欢女声"),
              let players = memory.addNote("记住我喜欢" + pair) else { throw Failure(line: #line) }
        let roles = memory.declaredArrangement
        memory.addNote("以后不要把人声去掉")
        memory.addNote("以后别去掉钢琴")
        memory.addNote("以后别去掉吉他")
        let restored = load()
        try check(roles != nil && restored.declaredArrangement == roles)
        try check(restored.declaredTraits == [.femaleVoice, .sparsePiano, .guitar])
        let recipe = restored.personalized(Direction(), index: 4, flash: true)
        try check(recipe?.piano == .less && recipe?.request.contains(pair) == true)
        let song = Piece(id: 7, direction: Direction(), viaFlash: true, personalization: recipe)
        try check(MusicTrait.fromPiece(song).contains(.femaleVoice))
        memory.forget(voice)
        memory.forget(players)
        try check(load().declaredTraits == [.vocal, .piano, .guitar] && load().declaredArrangement == nil)
        memory.addNote("以后不要人声")
        memory.addNote("以后别去掉人声")
        try check(load().declaredTraits.contains(.vocal))
        print("Keeping a part preserves the singer and instrumental roles without copying another note.")
    }

    private static func exactTakes(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        let one = ListeningMemory.recordingKey(Data([1])), two = ListeningMemory.recordingKey(Data([2]))
        memory.excludeRecording(key: "not-a-key", title: "忽略")
        try check(!memory.hasMemory)
        memory.excludeRecording(key: one, title: "同名的歌")
        memory.excludeRecording(key: one, title: "仍然只有一首")
        try check(memory.hasMemory && memory.excludedRecordings.count == 1)
        memory.excludeRecording(key: two, title: "同名的歌")
        for command in ["以后别再放这首", "这首不喜欢", "今天先别放这种", "恢复自动播放这首",
                        "以后别放这首，下一首换成民谣，纯音乐", "这首不喜欢，记住我喜欢民谣",
                        "以后别放这首，今天只要钢琴", "下一首换成吉他，以后别放这首",
                        "下一首换成古典，慢一点", "下一首只听钢琴", "next song, no drums",
                        "只改下一首，女声，之后照旧", "下一首纯音乐，之后照旧", "only for the next song, jazz",
                        "取消下一首调整", "下一首照旧", "记住我喜欢爵士，只改下一首女声",
                        "只改下一首，清空记忆", "只改下一首，女声，暂停记忆"] {
            try check(memory.addNote(command) == nil)
        }
        try check(memory.enabled && memory.excludedRecordingKeys == [one, two])
        let loaded = ListeningMemory(root: root)
        try check(loaded.excludedRecordingKeys == [one, two] && loaded.notes.isEmpty && loaded.insights.isEmpty)
        try check(loaded.excludedTraits.isEmpty && loaded.likedCount == 0)
        loaded.allowRecording(one)
        try check(ListeningMemory(root: root).excludedRecordingKeys == [two])
        loaded.setEnabled(false)
        loaded.excludeRecording(key: one, title: "暂停时")
        loaded.allowRecording(two)
        try check(loaded.excludedRecordings.isEmpty)
        loaded.setEnabled(true)
        try check(loaded.excludedRecordingKeys == [two])
        loaded.clear()
        try check(!ListeningMemory(root: root).hasMemory)
        print("PASS exact recording exclusions survive reload, same titles, individual restoration, pause and clear.")
    }

    private static func styleChoices(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        let jazz = Direction().adjustFlash("爵士，吉他主奏，钢琴伴奏，72 BPM，3/4拍，D小调，57秒，纯音乐")
        func next(_ recent: [MusicTrait] = []) -> MusicTrait? {
            memory.differentStyle(for: jazz, avoiding: [.jazz], recent: recent)
        }
        try check(next() == .classical)
        memory.setLiked(true, key: "night", traits: [.electronic])
        memory.addNote("记住我喜欢爵士")
        try check(next() == .electronic && memory.declaredTraits.contains(.jazz))
        try check(next([.electronic]) == .classical)
        memory.setCorrected(true, trait: .electronic)
        try check(next() == .classical)
        memory.setCorrected(false, trait: .electronic)
        memory.setEnabled(false)
        try check(next() == .classical)
        memory.setEnabled(true)
        try check(next() == .electronic)
        memory.addNote("以后不要电子乐")
        memory.addNote("以后不要鼓")
        memory.addNote("以后不要摇滚")
        let pending = memory.styleContext(from: jazz, adjustments: "不要古典")
        let alternative = memory.differentStyle(for: pending, avoiding: [.jazz], recent: [])
        try check(alternative == .folk)
        let different = pending.adjustFlash(alternative!.cue)
        let parsed = MusicTrait.parse(different.request)
        try check(parsed.excluded.isSuperset(of: [.drums, .rock, .electronic, .classical]))
        try check(parsed.traits.contains(.folk) && !parsed.traits.contains(.jazz))
        try check(different.request.contains("吉他主奏，钢琴伴奏") && different.targetBPM == 72)
        try check(different.renderedMeter == "3/4" && different.renderedKey == "D minor")
        let plan = Piece(id: 3, direction: different, viaFlash: true).flashPrompt()
        try check(plan.duration == 57 && plan.lyrics.isEmpty && plan.caption.contains("民谣风格") && plan.planCaption == nil)
        memory.addNote("以后不要古典")
        memory.addNote("以后不要民谣")
        try check(next() == .ambient && next([.ambient]) == .ambient)
        memory.addNote("以后不要氛围音乐")
        try check(next() == nil)
        let singer = ListeningMemory(root: root.appending(path: "singer"))
        singer.addNote("以后不要钢琴")
        singer.addNote("以后不要吉他主奏")
        let song = Direction().adjustFlash("爵士，英文女声，主题是校园，副歌加弦乐")
        let revised = singer.styleContext(from: song, adjustments: "").adjustFlash("古典风格")
        try check(revised.piano == .off && revised.request.contains("不要吉他主奏"))
        try check(revised.request.contains("女声") && revised.vocalLanguage == .english)
        try check(revised.request.contains("主题是校园") && revised.request.contains("副歌加弦乐"))
        for (i, note) in ["记住我喜欢纯音乐", "以后不要人声", "以后不要女声"].enumerated() {
            let local = ListeningMemory(root: root.appending(path: "passages-\(i)"))
            try check(local.addNote(note) != nil)
            let saved = local.notes.map(\.text)
            for command in ["只在副歌唱", "副歌英文", "只在桥段唱", "主歌女声，副歌不要人声", "主歌纯音乐，副歌英文女声"] {
                let d = Direction().adjustFlash(command)
                let moved = local.styleContext(from: d, adjustments: "").adjustFlash("爵士风格")
                let lyric = Piece(id: 0, direction: moved, viaFlash: true).flashPrompt().lyrics
                try check(!lyric.isEmpty && moved.request.contains("爵士"))
                if command.contains("女声") {
                    try check(lyric.contains("Female Vocal") && !moved.request.contains("不要女声"))
                } else if i == 2 {
                    try check(lyric.contains("Male Vocal") && !lyric.contains("Female Vocal"))
                }
            }
            try check(local.notes.map(\.text) == saved)
            let restored = local.personalized(Direction(), index: 3, flash: true) ?? Direction()
            let prompt = Piece(id: 3, direction: restored, viaFlash: true).flashPrompt()
            try check(i == 2 ? !prompt.caption.hasPrefix("Soft intimate female vocal") : prompt.lyrics.isEmpty)
        }
        print("PASS genre changes preserve explicit vocal passages over standing preferences without rewriting the profile.")
        print("PASS genre alternatives follow likes, corrections, pause, exclusions, roles, singing and sections.")
    }

    private static func localEdits(_ root: URL) throws {
        let memory = ListeningMemory(root: root)
        let plain = Direction()
        let original = "吉他主奏，钢琴伴奏"
        memory.addNote("记住我喜欢" + original)
        memory.addNote("记住我喜欢舒缓的爵士")
        memory.addNote("以后不要摇滚")
        let slow = memory.refineFlash("再慢一点", from: plain).value
        try check(slow.bpm == 54 && memory.refineFlash("再慢一点", from: slow).value.bpm == 48)
        let lifted = memory.refineFlash("再快一点", from: plain).value
        try check(lifted.bpm == 66 && lifted.feel != .brisk)
        let stillSlow = memory.refineFlash("再快一点", from: lifted).value
        let stillFast = memory.refineFlash("再慢一点", from: Direction(targetBPM: 102)).value
        for (change, expected, trait) in [(stillSlow, 72, MusicTrait.calm), (stillFast, 96, .brisk)] {
            let piece = Piece(id: 3, direction: change, viaFlash: true)
            let tags = MusicTrait.fromPiece(piece).filter { $0.group == "tempo" }
            try check(piece.flashPrompt().bpm == expected && tags == [trait])
        }
        let realTempo = memory.refineFlash("再慢一点", from: plain, playingBPM: 74).value
        try check(realTempo.bpm == 68)
        for line in ["保留主旋律，伴奏再轻些", "keep the tempo, softer accompaniment"] {
            let mix = memory.refineFlash(line, from: plain)
            try check(mix.borrowed && mix.value.backingLevel == .soft && mix.value.bpm == 60)
            try check(mix.value.request.contains(original) && mix.value.request.contains("爵士"))
            try check(MusicTrait.preferences(MusicInstruction(line)).traits.isEmpty)
            try check(MusicTrait.preferences(MusicInstruction("记住" + line)).traits.isEmpty)
        }
        let title = "theme is softer backing"
        try check(MusicTrait.preferences(MusicInstruction(title)).traits.isEmpty)
        try check(!memory.refineFlash(title, from: plain).borrowed)
        let mixed = MusicTrait.preferences(MusicInstruction("softer accompaniment, jazz"))
        try check(mixed.traits == [.jazz])
        let quiet = memory.refineFlash("今天不要鼓，别的照旧", from: plain).value
        try check(quiet.sessionOnly && quiet.bpm == 60 && quiet.request.contains(original))
        try check(quiet.request.contains("不要鼓") && !quiet.request.contains("照旧"))
        let soft = memory.refineFlash("钢琴轻一点", from: quiet).value
        try check(soft.sessionOnly && soft.request.contains("吉他主奏") && soft.request.contains("钢琴伴奏轻一点"))
        let singer = memory.refineFlash("换成女声", from: plain).value
        let minusLead = memory.refineFlash("不要吉他", from: plain).value
        let minusBacking = memory.refineFlash("不要钢琴", from: plain).value
        let local = memory.refineFlash("今天去掉吉他", from: plain).value
        let localSofter = memory.refineFlash("钢琴轻一点", from: local).value
        try check(localSofter.sessionOnly && localSofter.request.contains("钢琴伴奏轻一点"))
        try check(minusLead.request.contains("钢琴伴奏") && minusBacking.request.contains("吉他主奏"))
        try check(minusBacking.piano == .off && minusLead.piano == .less)
        let flipped = memory.refineFlash("主次互换", from: plain).value
        let reversedDrop = memory.refineFlash("不要钢琴", from: flipped).value
        try check(reversedDrop.piano == .off && reversedDrop.request.contains("吉他伴奏"))
        for change in [minusLead, minusBacking, localSofter, reversedDrop] {
            try check(change.request.contains("爵士") && change.request.contains("不要摇滚"))
            for index in 0..<12 {
                let plan = Piece(id: index, direction: change, viaFlash: true).flashPrompt()
                try check(plan.lyrics.isEmpty)
            }
        }
        let english = memory.refineFlash("去掉吉他，换成英文唱", from: plain).value
        try check(english.request.contains("钢琴伴奏") && english.vocalLanguage == .english)
        try check(english.adjustFlash("换成男声").request.contains("男声"))
        try check(memory.declaredArrangement?.cue == original)
        print("PASS lead and backing removal in both directions, private follow-up and explicit voice replacement.")
        let swap = memory.refineFlash("主次互换", from: plain).value
        try check(swap.request.contains("钢琴主奏，吉他伴奏") && swap.piano == .more)
        for change in [slow, lifted, soft, singer, swap] {
            try check(change.request.contains("爵士") && change.request.contains("不要摇滚"))
            for index in 0..<12 {
                let plan = Piece(id: index, direction: change, viaFlash: true).flashPrompt()
                try check(plan.lyrics.isEmpty == (change != singer))
                if change == singer { try check(plan.caption.contains("female vocal")) }
            }
        }
        for fresh in ["恢复默认", "写一首女声唱海边的歌", "以后不要吉他", "副歌再进鼓"] {
            try check(memory.refineFlash(fresh, from: plain).value == plain.adjustFlash(fresh))
        }
        try check(memory.notes.count == 3)
        memory.addNote("再快一点")
        try check(memory.notes.first?.traits.contains(.brisk) == false)
        memory.setEnabled(false)
        try check(!memory.refineFlash("钢琴轻一点", from: plain).borrowed)
        print("PASS relative edits from profile and actual tempo, roles, local omission, vocals, new subjects and pause.")
    }

    private static func learnedParts(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let plain = Direction()
        let violin = plain.adjustFlash("小提琴主奏，大提琴伴奏")
        let cello = plain.adjustFlash("大提琴主奏，小提琴伴奏")
        guard let a = ListeningMemory.arrangement(in: violin),
              let b = ListeningMemory.arrangement(in: cello) else { throw Failure(line: #line) }
        // Use the same Piece -> MusicTrait path as a real generated Track.
        // The role-specific tags keep violin and cello votes distinct even
        // though both arrangements share the broad strings trait.
        let violinTags = MusicTrait.fromPiece(Piece(id: 0, direction: violin, viaFlash: true))
        let celloTags = MusicTrait.fromPiece(Piece(id: 1, direction: cello, viaFlash: true))
        try check(a.traits.isSubset(of: violinTags) && b.traits.isSubset(of: celloTags))
        func picked(_ index: Int = 0) -> ListeningMemory.Arrangement? {
            memory.personalized(plain, index: index, flash: true).flatMap(ListeningMemory.arrangement)
        }
        func scores() -> [Double] {
            memory.affinities(forRecordings: [("a", violinTags, a), ("b", celloTags, b), ("unknown", celloTags, nil)])
        }
        // Adjusted tracks never have to enter the opening catalog.
        memory.setLiked(true, key: "one", traits: violinTags, arrangement: a)
        clock.advance(1)
        memory.record(.replay, key: "one", traits: violinTags, arrangement: a)
        memory.record(.finished, key: "two", traits: violinTags, arrangement: a)
        try check(memory.learnedArrangement == nil)
        clock.advance(1)
        memory.record(.replay, key: "two", traits: violinTags, arrangement: a)
        memory = load()
        try check(memory.learnedArrangement?.recordings == 2 && memory.learnedArrangement?.roles == a)
        try check(picked() == a && picked(4) == nil && memory.declaredArrangement == nil)
        try check(memory.declaredTraits.isEmpty && scores()[0] > scores()[1] && scores()[1] == scores()[2])
        try check(memory.personalized(plain, index: 0, flash: true, local: false)?.request.contains("主奏") != true)
        try check(memory.personalized(cello, index: 0, flash: true) == nil)
        try check(memory.personalized(Direction(sessionOnly: true), index: 0, flash: true) == nil)
        memory.setCorrected(true, arrangement: a)
        memory = load()
        try check(picked() == nil && memory.correctedArrangements == [a] && scores()[0] < scores()[1] && scores()[1] == scores()[2])
        let correctedMemory = ListeningMemory(root: root.appendingPathComponent("corrected-pair"), now: { clock.date })
        let correctedKey = "corrected-cache"
        correctedMemory.rememberCached(correctedKey, traits: violinTags, direction: violin)
        correctedMemory.setCorrected(true, arrangement: a)
        try check(!correctedMemory.preferredOpeningKeys.contains(correctedKey))
        try check(correctedMemory.affinity(for: correctedKey, traits: violinTags) < 0)
        try check(correctedMemory.affinities(forRecordings: [(correctedKey, violinTags, a)], input: violin)[0] >= 0)
        correctedMemory.rememberCached("reverse", traits: celloTags, direction: cello)
        try check(correctedMemory.preferredOpeningKeys == ["reverse"])
        guard let requested = correctedMemory.addNote("记住我喜欢" + a.cue) else { throw Failure(line: #line) }
        let reopened = ListeningMemory(root: root.appendingPathComponent("corrected-pair"), now: { clock.date })
        try check(reopened.preferredOpeningKeys == [correctedKey] && reopened.correctedArrangements == [a])
        try check(reopened.affinity(for: correctedKey, traits: violinTags) > 0)
        reopened.forget(requested)
        try check(reopened.preferredOpeningKeys == ["reverse"])
        try check(reopened.affinity(for: correctedKey, traits: violinTags) < 0)
        try check(memory.insights.contains { $0.trait == .strings } && memory.likedCount == 1)
        let override = memory.addNote("记住我喜欢" + a.cue)
        guard let override else { throw Failure(line: #line) }
        try check(picked(4) == a && memory.declaredArrangement == a)
        // An explicit long-term note is portable across providers. The
        // `local:false` path suppresses inferred pair suggestions, while a
        // user-authored arrangement remains an intentional request for Suno.
        let onlineMemory = ListeningMemory(root: root.appendingPathComponent("explicit-online"), now: { clock.date })
        try check(onlineMemory.addNote("记住我喜欢" + a.cue) != nil)
        try check(onlineMemory.personalized(plain, index: 0, flash: true, local: false)?.request.contains(a.cue) == true)
        memory.forget(override)
        try check(picked() == nil)
        memory.setCorrected(false, arrangement: a)
        try check(picked() == a)
        memory.setEnabled(false)
        try check(picked() == nil && memory.arrangement(for: "two") == nil && scores() == [0, 0, 0])
        memory.setEnabled(true)
        memory.rememberCached("a", traits: violinTags, direction: violin)
        memory.rememberCached("b", traits: celloTags, direction: cello)
        memory.setLiked(true, key: "a", traits: violinTags)
        for line in ["以后不要小提琴主奏", "以后不要大提琴伴奏"] {
            guard let ban = memory.addNote(line) else { throw Failure(line: #line) }
            memory = load()
            try check(picked() == nil && memory.preferredOpeningKeys == ["b"])
            try check(!memory.roleLimits.permits(a) && memory.roleLimits.permits(b) && scores()[0] < 0)
            guard let allow = memory.addNote("记住我喜欢" + a.cue) else { throw Failure(line: #line) }
            try check(memory.roleLimits.permits(a) && memory.preferredOpeningKeys == ["a"])
            memory.forget(allow)
            try check(!memory.roleLimits.permits(a))
            memory.forget(ban)
            try check(picked() == a && memory.preferredOpeningKeys == ["a"])
        }
        // A backing-piano veto must not be resurrected by the sparse-piano
        // tag of the same learned duet. The generated tags are the same path
        // used by a real Flash Track, rather than a hand-written fixture.
        let pianoRoot = root.appendingPathComponent("piano-veto")
        var pianoMemory = ListeningMemory(root: pianoRoot, now: { clock.date })
        let pianoDirection = plain.adjustFlash("吉他主奏，钢琴伴奏")
        guard let pianoPair = ListeningMemory.arrangement(in: pianoDirection) else { throw Failure(line: #line) }
        let generatedTags = MusicTrait.fromPiece(Piece(id: 0, direction: pianoDirection, viaFlash: true))
        try check(pianoPair.traits.isSubset(of: generatedTags))
        pianoMemory.setLiked(true, key: "piano-1", traits: generatedTags, arrangement: pianoPair)
        clock.advance(1)
        pianoMemory.record(.replay, key: "piano-2", traits: generatedTags, arrangement: pianoPair)
        clock.advance(1)
        pianoMemory.record(.replay, key: "piano-1", traits: generatedTags, arrangement: pianoPair)
        pianoMemory = ListeningMemory(root: pianoRoot, now: { clock.date })
        try check(pianoMemory.learnedArrangement?.roles == pianoPair)
        try check(pianoMemory.roleLimits.permits(nil, traits: generatedTags))
        guard pianoMemory.addNote("以后不要钢琴伴奏") != nil else { throw Failure(line: #line) }
        let pianoRecipe = pianoMemory.personalized(plain, index: 0, flash: true)
        try check(pianoMemory.roleLimits.backings.contains(.piano))
        try check(pianoRecipe?.request.contains("不要钢琴伴奏") == true && pianoRecipe?.piano != .less)
        let tagOnlyKey = "piano-tag-only"
        pianoMemory.rememberCached(tagOnlyKey, traits: generatedTags)
        try check(!pianoMemory.roleLimits.permits(nil, traits: generatedTags))
        try check(!pianoMemory.preferredOpeningKeys.contains(tagOnlyKey))
        try check(pianoMemory.affinity(for: tagOnlyKey, traits: generatedTags) < 0)
        // Two new skips cool only the preferred pair, even if tags coincide.
        clock.advance(1)
        memory.record(.skipped, key: "skip-1", traits: violinTags, arrangement: a)
        memory.record(.skipped, key: "skip-2", traits: violinTags, arrangement: a)
        try check(picked() == nil)
        clock.advance(4)
        try check(picked() == a)
        clock.advance(91)
        try check(picked() == nil)
        memory.setCorrected(true, arrangement: a)
        memory.clear()
        memory = load()
        try check(memory.correctedArrangements.isEmpty && memory.learnedArrangement == nil && !memory.hasMemory)
        try check(memory.arrangement(for: "one") == nil && memory.arrangement(for: "two") == nil)
        print("PASS learned roles, distinct votes, session and local scope, role veto, opt-out, cooling and erasure.")
    }

    private static func arrangements(_ root: URL) throws {
        func load() -> ListeningMemory { ListeningMemory(root: root) }
        var memory = load()
        let plain = Direction()
        let duo = "吉他主奏，钢琴伴奏"
        let correct = plain.adjustFlash(duo)
        let other = plain.adjustFlash("钢琴主奏，吉他伴奏")
        let expected = ListeningMemory.arrangement(in: correct)
        try check(expected != nil && expected != ListeningMemory.arrangement(in: other))
        try check(ListeningMemory.arrangement(in: plain.adjustFlash("吉他主奏")) == nil)
        try check(ListeningMemory.arrangement(in: plain.adjustFlash("副歌吉他主奏，钢琴伴奏")) == nil)
        try check(ListeningMemory.arrangement(in: plain.adjustFlash("吉他主奏，钢琴伴奏，长笛伴奏")) == nil)
        memory.addNote("今天只听钢琴")
        memory.addNote(duo)
        try check(memory.declaredArrangement == nil)
        memory.setLiked(true, key: "voice", traits: [.femaleVoice])
        memory.addNote("记住我喜欢爵士")
        memory.addNote("记住我喜欢" + duo + "，关于城北的那座桥")
        memory = load()
        try check(memory.declaredArrangement == expected && memory.declaredTraits == [.guitar, .sparsePiano, .jazz])
        for index in 0..<12 {
            guard let recipe = memory.personalized(plain, index: index, flash: true) else { throw Failure(line: #line) }
            let song = Piece(id: index, direction: plain, viaFlash: true, personalization: recipe).flashPrompt()
            try check(recipe.request.contains(duo) && recipe.request.contains("爵士"))
            try check(song.lyrics.isEmpty && song.caption.hasPrefix("Fingerstyle acoustic guitar"))
            try check(song.caption.contains("piano accompanies") && !song.caption.contains("distant piano"))
            try check(!song.caption.contains("城北") && !song.caption.contains("记住"))
        }
        let privateEdit = plain.adjustFlash("这次只听钢琴")
        try check(memory.personalized(privateEdit, index: 0, flash: true) == nil)
        try check(memory.declaredConstraints(for: privateEdit).arrangement == nil)
        try check(memory.declaredConstraints(for: Direction(targetBPM: 77)).arrangement == expected)
        try check(memory.declaredConstraints(for: Direction(piano: .off)).arrangement == nil)
        guard let reverse = memory.addNote("以后都钢琴主奏，吉他伴奏") else { throw Failure(line: #line) }
        memory = load()
        try check(memory.declaredArrangement == ListeningMemory.arrangement(in: other))
        memory.forget(reverse)
        try check(memory.declaredArrangement == expected)
        guard let otherLead = memory.addNote("以后不要长笛主奏") else { throw Failure(line: #line) }
        try check(memory.declaredArrangement == expected)
        memory.forget(otherLead)
        for turn in ["以后不要吉他主奏", "以后不要钢琴伴奏"] {
            guard let stop = memory.addNote(turn) else { throw Failure(line: #line) }
            let revised = load()
            try check(revised.declaredArrangement == nil && revised.excludedTraits.isEmpty)
            try check(!revised.declaredTraits.contains(.noPiano))
            try check(revised.personalized(plain, index: 4, flash: true)?.request.contains(duo) == false)
            memory.forget(stop)
            try check(load().declaredArrangement == expected)
        }
        guard let negativePiano = memory.addNote("以后不要钢琴") else { throw Failure(line: #line) }
        let negativeLoaded = load()
        try check(negativeLoaded.declaredTraits.contains(.noPiano))
        try check(!negativeLoaded.declaredTraits.contains(.piano))
        memory.forget(negativePiano)
        guard let exclude = memory.addNote("以后不要吉他") else { throw Failure(line: #line) }
        try check(load().declaredArrangement == nil)
        try check(memory.personalized(plain, index: 4, flash: true)?.request.contains("吉他主奏") == false)
        memory.forget(exclude)
        guard let only = memory.addNote("记住我只听钢琴") else { throw Failure(line: #line) }
        memory = load()
        try check(memory.declaredTraits == [.piano, .instrumental, .jazz])
        guard let solo = memory.personalized(plain, index: 0, flash: true) else { throw Failure(line: #line) }
        try check(!solo.request.contains("吉他") && solo.request.contains("只听钢琴"))
        let soloPrompt = Piece(id: 3, direction: plain, viaFlash: true, personalization: solo).flashPrompt()
        try check(soloPrompt.lyrics.isEmpty && soloPrompt.caption.hasPrefix("Solo acoustic piano"))
        memory.forget(only)
        try check(load().declaredArrangement == expected)

        // The broad string label alone cannot distinguish violin from cello.
        memory.clear()
        let violin = plain.adjustFlash("小提琴主奏，大提琴伴奏")
        let cello = violin.adjustFlash("主次互换")
        memory.rememberCached("legacy", traits: [.strings])
        memory.rememberCached("violin", traits: [.strings], direction: violin)
        memory.rememberCached("cello", traits: [.strings], direction: cello)
        memory.rememberCached("private", traits: [.piano], direction: privateEdit)
        memory.addNote("记住我喜欢小提琴主奏，大提琴伴奏")
        memory = load()
        try check(memory.declaredTraits == [.strings] && memory.preferredOpeningKeys == ["violin"])
        try check(memory.arrangement(for: "violin") != nil && memory.arrangement(for: "cello") != memory.declaredArrangement)
        try check(memory.arrangement(for: "legacy") == nil && memory.tags(for: "private").isEmpty)
        memory.setEnabled(false)
        try check(memory.declaredArrangement == nil && memory.arrangement(for: "violin") == nil)
        memory.setEnabled(true)
        memory.addNote("记住我喜欢大提琴主奏，小提琴伴奏")
        try check(load().preferredOpeningKeys == ["cello"])
        memory.clear()
        try check(load().declaredArrangement == nil && load().arrangement(for: "cello") == nil)
        print("Explicit leads, accompaniment and solos survive reload. Confirmed roles disambiguate identical tags.")
    }

    private static func openingPreferences(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let plain = Direction()
        // Four newer fast recordings must not crowd the stronger slow
        // preference out of the four-take opening shortlist.
        for i in 0..<8 { memory.setLiked(true, key: "calm-\(i)", traits: [.calm]) }
        memory.setLiked(true, key: "brisk", traits: [.brisk])
        memory.rememberCached("slow", traits: [.calm])
        for i in 0..<4 { memory.rememberCached("fast-\(i)", traits: [.brisk]) }
        try check(memory.preferredOpeningKeys == ["slow"])
        try check(memory.affinity(for: "slow", traits: [.calm]) > memory.affinity(for: "fast-0", traits: [.brisk]))
        try check(memory.personalized(plain, index: 0, flash: false) == Direction(feel: .calm))
        try check(memory.personalized(plain, index: 4, flash: true) == nil)
        try check(memory.personalized(Direction(feel: .brisk), index: 1, flash: true) == nil)

        // A generic request for singing can open on either singer. The
        // opposite direction (a named voice) must stay specific.
        memory.clear()
        memory.setLiked(true, key: "singing", traits: [.vocal])
        memory.rememberCached("woman", traits: [.femaleVoice])
        memory.rememberCached("man", traits: [.maleVoice])
        memory.rememberCached("instrumental", traits: [.instrumental])
        try check(memory.preferredOpeningKeys == ["woman", "man"])
        try check(memory.affinity(for: "woman", traits: [.femaleVoice]) > 0)
        try check(memory.affinity(for: "man", traits: [.maleVoice]) > 0)
        try check(memory.affinity(for: "instrumental", traits: [.instrumental]) == 0)
        try check(memory.personalized(plain, index: 0, flash: false) == nil)
        memory.addNote("记住我喜欢女声")
        try check(memory.preferredOpeningKeys == ["woman"])
        try check(!ListeningMemory.matches([.vocal], requiring: [.femaleVoice]))

        memory.clear()
        memory.rememberCached("band", traits: [.guitar, .drums])
        memory.rememberCached("quiet", traits: [.guitar, .restrainedRhythm])
        memory.addNote("记住我喜欢吉他和鼓点")
        guard let quiet = memory.addNote("记住我喜欢伴奏节奏克制") else { throw Failure(line: #line) }
        memory = load()
        try check(memory.declaredTraits == [.guitar, .restrainedRhythm])
        try check(memory.preferredOpeningKeys == ["quiet"])
        try check(!memory.insights.contains { $0.trait == .drums })
        for index in [0, 4] {
            let recipe = memory.personalized(plain, index: index, flash: true)
            try check(MusicTrait.fromNote(recipe?.request ?? "") == memory.declaredTraits)
        }
        try check(memory.personalized(plain, index: 0, flash: false) == nil)
        memory.setEnabled(false)
        try check(memory.preferredOpeningKeys.isEmpty && memory.declaredTraits.isEmpty)
        memory.setEnabled(true)
        guard let band = memory.addNote("记住我喜欢吉他和突出鼓点") else { throw Failure(line: #line) }
        try check(memory.declaredTraits == [.guitar, .drums] && memory.preferredOpeningKeys == ["band"])
        memory.forget(band)
        try check(memory.preferredOpeningKeys == ["quiet"])
        memory.forget(quiet)
        try check(memory.preferredOpeningKeys == ["band"])
        memory.clear()
        try check(load().preferredOpeningKeys.isEmpty)
        print("Opening shortlist, affinity and generation agree on competing tempos, singers and rhythm corrections.")
    }

    private static func listeningScopes(_ root: URL) throws {
        let declaration = "记住我喜欢男声"
        let file = root.appending(path: "Listening/memory.json")
        func load() -> ListeningMemory { ListeningMemory(root: root) }
        let memory = load()
        for marker in ["今晚试试女声", "今天帮我换成女声", "今晚还是听女声", "今晚可不可以换女声"] {
            for raw in [declaration + marker, marker + "但" + declaration] {
                let turn = memory.refineFlash(raw, from: Direction()).value
                try check(turn.sessionOnly && memory.addNote(raw) != nil)
                try check(!String(contentsOf: file, encoding: .utf8).contains("女声"))
                try check(load().notes.map(\.text) == [declaration] && load().declaredTraits == [.maleVoice])
                memory.clear()
            }
        }
        for title in ["关于今晚试试爵士的歌", "a song about tonight play jazz", "《爵士，记住女声》"] {
            try check(memory.addNote(declaration + "，" + title) != nil)
            try check(load().declaredTraits == [.maleVoice])
            memory.clear()
        }
        for (text, trait) in [(declaration, MusicTrait.maleVoice), ("记住我喜欢女声", .femaleVoice)] {
            try check(memory.addNote(text) != nil)
            let saved = load()
            for language in [Direction.VocalLanguage.mandarin, .english, .cantonese] {
                let input = Direction(targetBPM: 80, vocalLanguage: language)
                try check(saved.declaredConstraints(for: input).traits == [trait])
                for index in 0..<5 {
                    guard let picked = saved.personalized(input, index: index, flash: true) else { throw Failure(line: #line) }
                    let take = Piece(id: index, direction: input, viaFlash: true, personalization: picked)
                    let plan = take.flashPrompt()
                    try check(picked.vocalLanguage == language && plan.bpm == 80 && !plan.lyrics.isEmpty)
                    try check(MusicTrait.fromPiece(take, submitted: plan).contains(trait))
                }
            }
            memory.clear()
        }
        try check(memory.addNote("记住我喜欢纯音乐") != nil)
        let sung = Direction(vocalLanguage: .english)
        try check(memory.declaredConstraints(for: sung).traits.isEmpty)
        try check(memory.personalized(sung, index: 0, flash: true) == nil)
        memory.clear()
        print("PASS spoken temporary singer and theme isolation, explicit singer survives language control and reload")
        for turn in ["今天爵士", "今晚轻音乐", "今早民谣", "现在英文女声", "今天粤语女声",
                     "现在长笛伴奏", "今晚小提琴主奏", "今夜电子乐", "今天72 BPM", "今天四分之三拍",
                     "今晚再慢一点", "今天副歌女声", "今晚把钢琴换成吉他", "今晚前奏不要鼓",
                     "今晚主歌普通话男声和钢琴，副歌英文女声和吉他", "今天副歌唱英文", "今夜桥段粤语女声",
                     "今晚，换个风格", "今晚伴奏轻一点", "今晚，伴奏轻一点", "今天把伴奏调轻一点", "今夜主奏更突出",
                     "今晚睡前来点舒缓钢琴", "今天通勤想听摇滚", "这趟通勤先不要鼓"] {
            try check(MusicInstruction(turn).specifiesSession && memory.addNote(turn) == nil)
            for input in [declaration + "，" + turn, declaration + turn, turn + "但" + declaration] {
                try check(MusicInstruction(input).mixed?.preference == declaration)
                try check(Direction().adjustFlash(input).sessionOnly && memory.addNote(input) != nil)
                let restored = load()
                try check(restored.notes.map(\.text) == [declaration] && restored.declaredTraits == [.maleVoice])
                try check(try !String(contentsOf: file, encoding: .utf8).contains(turn))
                memory.clear()
            }
        }
        let pair = Direction().adjustFlash("吉他主奏，钢琴伴奏，72 BPM")
        for prefix in ["今晚", "今晚，", "今晚睡前", "今晚："] {
            let softer = pair.adjustFlash(prefix + "伴奏轻一点")
            try check(softer.sessionOnly && softer.backingLevel == .soft && softer.leadLevel == nil && softer.bpm == 72)
            try check(MusicInstruction(prefix + "换个风格").styleChange?.action == .choose)
        }
        for subject in ["今晚的月亮", "今天主旋律响起时", "今晚伴奏轻一点的月亮", "主题是今晚伴奏轻一点",
                        "今晚主歌英文课", "主题是今晚副歌唱英文", "歌名叫《今晚主歌普通话男声》",
                        "歌词是想让今晚伴奏轻一点", "《今晚，换个风格》", "歌词是「今晚，伴奏轻一点，别记录」"] {
            let i = MusicInstruction(subject)
            try check(i.scope == .automatic && !i.specifiesSession && i.text == subject && i.mixed == nil)
        }
        for turn in ["下一首女声，90 BPM", "下首歌不要鼓", "麻烦下一首女声", "下一首伴奏轻一点"] {
            try check(!MusicInstruction(turn).specifiesSession && memory.addNote(turn) == nil)
            for input in [declaration + "，" + turn, declaration + turn, turn + "但" + declaration] {
                let instruction = MusicInstruction(input)
                try check(instruction.mixed?.preference == declaration && instruction.mixed?.temporary == turn)
                try check(memory.addNote(input) != nil)
                let restored = load()
                try check(restored.notes.map(\.text) == [declaration] && restored.declaredTraits == [.maleVoice])
                try check(try !String(contentsOf: file, encoding: .utf8).contains(turn))
                memory.clear()
            }
        }
        for (temporary, bpm, expected) in [("今晚慢一点", 68, 62), ("下一首再慢一点", 68, 62),
                                          ("今晚稍快一点", 112, 118), ("今晚90 BPM，慢一点", 68, 84),
                                          ("今晚再慢一点", 42, 40), ("今晚快一点", 298, 300)] {
            for raw in [declaration + "，" + temporary, temporary + "但" + declaration] {
                let edit = memory.refineFlash(raw, from: Direction(), playingBPM: bpm)
                let plan = Piece(id: 3, direction: edit.value, viaFlash: true).flashPrompt()
                try check(edit.value.sessionOnly && edit.value.bpm == expected && plan.bpm == expected)
                try check(!plan.lyrics.isEmpty && plan.caption.hasPrefix("Soft intimate male vocal"))
            }
        }
        let english = "remember I like male vocals"
        for input in [english + " but for now jazz", "for now jazz but " + english,
                      english + " but next track, female vocals", "for the next song, no drums but " + english,
                      english + ", just for today, female vocals"] {
            let instruction = MusicInstruction(input)
            try check(instruction.mixed?.preference == english && instruction.scope == .session)
            try check(memory.addNote(input) != nil && load().declaredTraits == [.maleVoice])
            memory.clear()
        }
        for subject in ["《回家，今晚爵士》", "「今天，记住我喜欢摇滚」", "歌名叫“雨，今晚女声”",
                        "歌词是『海边，别记录，今天小提琴主奏』"] {
            let line = declaration + "，" + subject
            let parsed = MusicInstruction(line)
            try check(parsed.scope == .preference && parsed.mixed == nil && parsed.text.contains(subject))
            try check(memory.addNote(line) != nil && load().declaredTraits == [.maleVoice])
            memory.clear()
        }
        for input in ["今天爵士记住我喜欢男声今晚摇滚", "记住我喜欢男声，今天爵士，不要记录",
                      "记住我喜欢男声今晚伴奏轻一点，别记录", "今晚，换个风格但记住我喜欢男声，别保存",
                      "记住我喜欢男声，下一首女声，别记录", "下一首女声但记住我喜欢男声，不要保存",
                      "记住我喜欢男声，下一首摇滚，以后喜欢民谣",
                      "记住我喜欢男声，今天爵士，仅本次"] {
            try check(memory.addNote(input) == nil && !load().hasMemory)
        }
        let vetoes = "以后不要鼓，以后不要吉他，今天轻音乐"
        try check(memory.addNote(vetoes) != nil && load().excludedTraits == [.drums, .guitar])
        try check(!Direction().adjustFlash(vetoes).request.contains("以后"))
        memory.clear()
        // An old mixed journal must preserve the saved half and its identity
        // without changing the file on launch or learning the temporary part.
        guard let id = memory.addNote(declaration) else { throw Failure(line: #line) }
        let date = memory.notes[0].date
        var journal = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var rows = journal["notes"] as! [[String: Any]]
        rows[0]["text"] = declaration + "，今天爵士"
        rows[0]["traits"] = ["jazz", "maleVoice"]
        journal["notes"] = rows
        let legacy = try JSONSerialization.data(withJSONObject: journal)
        try legacy.write(to: file)
        let migrated = load()
        try check(try Data(contentsOf: file) == legacy)
        try check(migrated.notes.map(\.text) == [declaration] && migrated.declaredTraits == [.maleVoice])
        try check(migrated.notes[0].date == date && migrated.notes[0].id == id)
        try check(migrated.personalized(Direction(), index: 0, flash: true)?.request == "男声演唱")
        migrated.setEnabled(false)
        migrated.setEnabled(true)
        try check(try !String(contentsOf: file, encoding: .utf8).contains("今天爵士"))
        migrated.forget(id)
        try check(!load().hasMemory)
        print("PASS spoken periods, English mixed turns, quoted titles, repeated vetoes, legacy reload and forget.")
    }

    private static func spokenScopes(_ root: URL) throws {
        func load() -> ListeningMemory { ListeningMemory(root: root) }
        let memory = load()
        let url = root.appendingPathComponent("Listening/memory.json")
        let plain = Direction()
        do {
            let store = ListeningMemory(root: root.appendingPathComponent("durations"))
            try check(store.addNote("记住我喜欢英文女声，爵士，96 BPM") != nil)
            let prior = store.notes.map(\.id)
            for request in ["平时我爱听女声，这首只要乐器", "先听一首纯音乐，之后女声照旧",
                            "I usually like female vocals, just instruments for this song"] {
                let first = store.refineFlash(request, from: plain).value
                try check(first.sessionOnly && store.addNote(request) == nil)
                for index in [0, 1, 4] {
                    try check(Piece(id: index, direction: first, viaFlash: true).flashPrompt().lyrics.isEmpty)
                }
            }
            let reopened = ListeningMemory(root: root.appendingPathComponent("durations"))
            try check(reopened.notes.map(\.id) == prior && reopened.declaredTraits.contains(.femaleVoice))
            try check(reopened.addNote("我平时喜欢民谣，今晚想听重金属") != nil)
            try check(reopened.declaredTraits.contains(.folk) && !reopened.declaredTraits.contains(.metal))
            print("PASS temporary contrast never records either the background or named return.")
        }
        for line in ["别记录这首，来点摇滚", "这首来点摇滚，不要记录", "不要保存我的偏好，来点摇滚",
                     "来点摇滚，不用记", "请别把这首记到我的偏好里，来点摇滚", "别记这次，来点摇滚",
                     "记住我喜欢男声，但不要记录这次，今晚想摇滚", "来点摇滚，don't save my preferences"] {
            let turn = MusicInstruction(line)
            try check(turn.scope == .session && turn.mixed == nil && turn.text.contains("摇滚"))
            try check(!turn.text.contains("记录") && !turn.text.contains("保存"))
            try check(plain.adjustFlash(line).sessionOnly && memory.addNote(line) == nil)
            try check(!FileManager.default.fileExists(atPath: url.path) && !load().hasMemory)
        }
        for line in ["记住我喜欢男声，这首只听钢琴", "记住我喜欢男声今天仅听钢琴", "这首只听钢琴但记住我喜欢男声"] {
            try check(plain.adjustFlash(line).sessionOnly && memory.addNote(line) != nil)
            try check(load().notes.map(\.text) == ["记住我喜欢男声"] && load().declaredTraits == [.maleVoice])
            try check(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("钢琴"))
            memory.clear()
        }
        do {
            memory.addNote("记住我喜欢男声")
            try check(memory.addNote("以后只听女声") != nil && load().declaredTraits == [.femaleVoice])
            memory.clear()
        }
        for text in ["记住我喜欢钢琴今天不要钢琴", "记住我喜欢钢琴 但今天不要钢琴",
                     "记住我喜欢钢琴，不过这次不要钢琴", "今天不要钢琴记住我喜欢钢琴",
                     "这次不要钢琴但是记住我喜欢钢琴", "今晚不要钢琴不过记住我喜欢钢琴"] {
            let parsed = MusicInstruction(text)
            try check(parsed.scope == .session && parsed.mixed?.preference == "记住我喜欢钢琴")
            try check(parsed.text == "钢琴，不要钢琴")
            let edit = plain.adjustFlash(text)
            try check(edit.sessionOnly && edit.piano == .off && plain.applying(text)?.piano == .off)
            try check(memory.addNote(text) != nil)
            let saved = load()
            try check(saved.notes.map(\.text) == ["记住我喜欢钢琴"] && saved.declaredTraits == [.piano])
            let stored = try String(contentsOf: url, encoding: .utf8)
            try check(!stored.contains("不要钢琴") && !stored.contains("noPiano"))
            memory.clear()
        }
        for text in ["我平时喜欢钢琴不过今晚想听吉他", "今晚想听吉他但我平时喜欢钢琴"] {
            try check(memory.addNote(text) != nil)
            let saved = load()
            try check(saved.notes.map(\.text) == ["我平时喜欢钢琴"] && saved.declaredTraits == [.piano])
            try check(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("吉他"))
            memory.clear()
        }
        for text in ["钢琴今天不要鼓", "钢琴，不过今晚想听爵士", "记住我喜欢钢琴今天不要钢琴别记住这次",
                     "记住我喜欢钢琴但今晚不要钢琴不希望你记住这次", "不希望记忆这次今天只听钢琴",
                     "记住我喜欢吉他今天想听女声以后都喜欢鼓点", "今天想听弦乐以后都喜欢爵士但这次只要钢琴"] {
            let parsed = MusicInstruction(text)
            try check(parsed.scope == .session && parsed.mixed == nil)
            try check(memory.addNote(text) == nil && !load().hasMemory)
        }
        let twice = "今天想听钢琴以后都喜欢爵士不过这次不要钢琴"
        try check(memory.addNote(twice) == nil && plain.adjustFlash(twice).piano == .off)
        try check(MusicInstruction("记住我喜欢女声演唱今天不要人声").mixed?.preference == "记住我喜欢女声演唱")
        for title in ["今天的月亮", "关于今天的歌", "关于今天不要走的歌", "《今天不要说再见》", "「这次想听你说」",
                      "《别记录这首》", "《不要保存我的偏好》", "《这首只听一次》"] {
            let raw = "写一首" + title
            try check(MusicInstruction(raw).scope == .automatic && MusicInstruction(raw).text == raw)
            let track = MusicInstruction("记住我喜欢钢琴，" + title)
            try check(track.scope == .preference && track.mixed == nil && track.text == "钢琴，" + title)
        }
        print("Spoken scope changes, private overrides, persisted preferences and song titles passed.")
    }

    private static func scopes(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let plain = Direction()
        let topic = "今天只想听钢琴，舒缓一点"
        let url = root.appendingPathComponent("Listening/memory.json")
        for _ in 0..<7 {
            clock.advance(1)
            for text in [topic, "不用记住，多加钢琴", "这次来点摇滚", "今晚想听女声", "来点吉他，不记入偏好"] {
                try check(memory.addNote(text) == nil)
            }
        }
        try check(!FileManager.default.fileExists(atPath: url.path) && !load().hasMemory)
        try check(memory.addNote("记住我喜欢钢琴，今天不要钢琴") != nil)
        memory = load()
        try check(memory.notes.map(\.text) == ["记住我喜欢钢琴"])
        try check(memory.declaredTraits == [.piano] && memory.personalized(plain, index: 4, flash: true)?.piano == .more)
        let stored = try Data(contentsOf: url)
        try check(!String(decoding: stored, as: UTF8.self).contains("今天不要钢琴"))
        memory.clear()
        for i in 0..<8 { memory.setLiked(true, key: "old-\(i)", traits: [.piano, .femaleVoice, .calm]) }
        let old = memory.personalized(plain, index: 0, flash: true)
        try check(old?.piano == .more && old?.feel == .calm && old?.request.contains("女声") == true)
        memory.rememberCached("partial", traits: [.piano])
        memory.rememberCached("oldLead", traits: [.piano, .femaleVoice, .calm])
        memory.rememberCached("newLead", traits: [.brisk, .guitar, .instrumental])
        try check(memory.preferredOpeningKeys == ["oldLead"])
        guard let first = memory.addNote("记住我喜欢轻快的吉他纯音乐") else { throw Failure(line: #line) }
        memory = load()
        try check(memory.preferredOpeningKeys == ["newLead"])
        for index in 0..<10 {
            let plan = memory.personalized(plain, index: index, flash: true)
            try check(plan?.feel == .brisk && plan?.piano == nil)
            try check(MusicTrait.fromNote(plan?.request ?? "") == [.guitar, .instrumental])
            let oneOff = plain.adjustFlash("这次慢一点")
            try check(memory.personalized(oneOff, index: index, flash: true) == nil)
        }
        guard let second = memory.addNote("以后更喜欢舒缓一点") else { throw Failure(line: #line) }
        try check(load().personalized(plain, index: 0, flash: true)?.feel == .calm)
        try check(memory.insights.first?.evidence == "你明确说过")
        try check(memory.personalized(Direction(feel: .brisk), index: 1, flash: true)?.feel == .brisk)
        memory.setEnabled(false)
        try check(memory.preferredOpeningKeys.isEmpty)
        try check(memory.addNote("记住我喜欢爵士") == nil && load().personalized(plain, index: 0, flash: true) == nil)
        memory.setEnabled(true)
        memory.forget(second)
        try check(load().personalized(plain, index: 0, flash: true)?.feel == .brisk)
        memory.forget(first)
        try check(load().personalized(plain, index: 0, flash: true) == old)
        try check(load().preferredOpeningKeys == ["oldLead"])
        print("Preferred opening follows known tags, new declarations, pause and undo.")

        // A correction is not limited to the three suggestions used for
        // discovery. Keep exclusions and all requested instruments together.
        let ensemble = "记住我喜欢轻快的吉他和弦乐，纯音乐，不要钢琴，主旋律清晰"
        guard let ensembleID = memory.addNote(ensemble) else { throw Failure(line: #line) }
        let expected: Set<MusicTrait> = [.guitar, .strings, .instrumental, .melodic]
        memory = load()
        for index in 0..<12 {
            guard let settings = memory.personalized(plain, index: index, flash: true) else { throw Failure(line: #line) }
            try check(settings.piano == .off && settings.feel == .brisk)
            try check(MusicTrait.fromNote(settings.request) == expected)
            let song = Piece(id: index, direction: plain, viaFlash: true, personalization: settings).flashPrompt()
            try check(song.bpm == 108 && song.lyrics.isEmpty && song.caption.contains("no piano"))
        }
        memory.forget(ensembleID)
        try check(load().personalized(plain, index: 0, flash: true) == old)
        print("Multi-instrument declaration retains all six requested attributes over 12 slots.")

        // Old journals can still contain transient texts. Allow removal but
        // never count them as cross-day evidence or change a file on open.
        memory.clear()
        for _ in 0..<2 {
            memory.addNote("多加钢琴")
            clock.advance(1)
        }
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var notes = legacy["notes"] as! [[String: Any]]
        for i in notes.indices { notes[i]["text"] = topic }
        legacy["notes"] = notes
        let bytes = try JSONSerialization.data(withJSONObject: legacy)
        try bytes.write(to: url)
        memory = load()
        try check(try Data(contentsOf: url) == bytes)
        try check(memory.notes.count == 2 && memory.insights.isEmpty && memory.personalized(plain, index: 0, flash: true) == nil)
        memory.clear()
        try check(!load().hasMemory)
        print("Session isolation, explicit corrections over eight likes, exploration, withdrawal and legacy journals passed.")
    }

    private static func exclusions(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let plain = Direction()
        let band: Set<MusicTrait> = [.strings, .guitar]
        memory.rememberCached("duo", traits: band)
        memory.rememberCached("strings", traits: [.strings])
        memory.rememberCached("jazz", traits: [.jazz])
        memory.addNote("记住我喜欢吉他和弦乐")
        try check(memory.preferredOpeningKeys == ["duo"])
        try check(memory.addNote("今天不要吉他") == nil && memory.excludedTraits.isEmpty)
        guard let omit = memory.addNote("以后都不要吉他") else { throw Failure(line: #line) }
        for i in 0..<6 {
            memory.setLiked(true, key: "like-\(i)", traits: [.guitar])
            memory.record(.replay, key: "play-\(i)", traits: [.guitar])
        }
        memory.setLiked(true, key: "duo", traits: band)
        memory.addNote("多加吉他")
        clock.advance(1)
        memory.addNote("多加吉他")
        memory = load()
        try check(memory.declaredTraits == [.strings] && memory.excludedTraits == [.guitar])
        try check(memory.preferredOpeningKeys == ["strings"])
        try check(!memory.insights.contains { $0.trait == .guitar })
        try check(memory.affinity(for: "duo", traits: band) < 0)
        try check(!ListeningMemory.matches(band, requiring: [.strings], excluding: [.guitar]))
        try check(!ListeningMemory.matches([], requiring: [], excluding: [.guitar]))
        try check(ListeningMemory.matches([.strings], requiring: [], excluding: [.guitar]))
        for index in 0..<12 {
            guard let recipe = memory.personalized(plain, index: index, flash: true) else { throw Failure(line: #line) }
            try check(recipe.request.contains("不要吉他") && MusicTrait.fromNote(recipe.request) == [.strings])
            let piece = Piece(id: index, direction: plain, viaFlash: true, personalization: recipe)
            let caption = piece.flashPrompt().caption
            try check(caption.contains("不要吉他") && !caption.lowercased().contains("guitar"))
            try check(!MusicTrait.fromPiece(piece).contains(.guitar))
        }
        try check(memory.personalized(plain, index: 0, flash: false) == nil)
        try check(memory.personalized(plain.adjustFlash("这次加入吉他"), index: 0, flash: true) == nil)
        memory.setEnabled(false)
        try check(memory.excludedTraits.isEmpty && memory.preferredOpeningKeys.isEmpty)
        memory = load()
        memory.setEnabled(true)
        try check(memory.excludedTraits == [.guitar])
        guard let restore = memory.addNote("记住我喜欢吉他") else { throw Failure(line: #line) }
        try check(load().excludedTraits.isEmpty && load().declaredTraits.contains(.guitar))
        memory.forget(restore)
        try check(load().excludedTraits == [.guitar] && load().preferredOpeningKeys == ["strings"])
        memory.forget(omit)
        memory = load()
        try check(memory.excludedTraits.isEmpty && memory.declaredTraits == band)
        try check(memory.preferredOpeningKeys == ["duo"] && memory.affinity(for: "duo", traits: band) > 0)

        memory.clear()
        memory.rememberCached("old", traits: [.rock])
        memory.rememberCached("safe", traits: [.jazz])
        memory.addNote("以后都不要摇滚和鼓点")
        try check(memory.declaredTraits.isEmpty && memory.excludedTraits == [.rock, .drums])
        try check(memory.preferredOpeningKeys == ["safe"])
        let request = memory.personalized(plain, index: 4, flash: true)?.request ?? ""
        try check(request.contains("不要摇滚") && request.contains("不要鼓点"))
        memory.addNote("记住我喜欢摇滚")
        try check(load().declaredTraits == [.rock] && load().excludedTraits == [.drums])
        memory.clear()
        try check(load().excludedTraits.isEmpty && load().personalized(plain, index: 4, flash: true) == nil)
        print("Explicit omissions survive feedback, exploration and restart. Cache eligibility, reversal and forgetting passed.")
    }

    private static func refinements(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let text = "有旋律的轻音乐，乐器可以丰富但别抢拍"
        let tags: Set<MusicTrait> = [.melodic, .restrainedRhythm, .instrumental]
        memory.addNote(text)
        memory.addNote(text)
        try check(memory.personalized(Direction(), index: 0, flash: true) == nil)
        clock.advance(1)
        guard let latest = memory.addNote(text) else { throw Failure(line: #line) }
        memory = load()
        try check(Set(memory.insights.map(\.trait)) == tags && memory.insights.allSatisfy(\.established))
        let recipe = memory.personalized(Direction(), index: 0, flash: true)
        try check(MusicTrait.fromNote(recipe?.request ?? "") == tags)
        try check(recipe?.request.contains("乐器可以丰富") == false)
        try check(memory.personalized(Direction(), index: 4, flash: true) == nil)
        try check(memory.personalized(Direction(), index: 0, flash: false) == nil)
        for index in 0..<60 where index % 5 != 4 {
            let value = memory.personalized(Direction(), index: index, flash: true)
            try check(value != nil && Piece(id: index, direction: value!, viaFlash: true).flashPrompt().lyrics.isEmpty)
        }
        memory.forget(latest)
        try check(load().personalized(Direction(), index: 0, flash: true) == nil)

        memory.addNote("记住我喜欢" + text)
        memory = load()
        try check(memory.declaredTraits == tags)
        for index in 0..<60 {
            let value = memory.personalized(Direction(), index: index, flash: true)
            try check(value != nil && Piece(id: index, direction: value!, viaFlash: true).flashPrompt().lyrics.isEmpty)
        }
        let singer = memory.refineFlash("换成女声", from: Direction()).value
        try check(!Piece(id: 0, direction: singer, viaFlash: true).flashPrompt().lyrics.isEmpty)
        try check(!MusicTrait.preferences(MusicInstruction("不要轻音乐")).traits.contains(.instrumental))
        try check(!MusicTrait.preferences(MusicInstruction("轻音乐，副歌女声")).traits.contains(.instrumental))
        try check(MusicTrait.preferences(MusicInstruction("记住我喜欢轻音乐，英文男声")).traits.contains(.maleVoice))
        memory.clear()
        memory.setLiked(true, key: "viola", traits: MusicTrait.fromPiece(Piece(id: 2, direction: Direction(request: text), viaFlash: true)))
        let backing = memory.personalized(Direction(), index: 0, flash: true)
        try check(backing?.piano == .less && !memory.insights.contains { $0.trait == .piano })
        print("PASS light music stays instrumental when remembered. Explicit singers and backing piano retain their roles.")

        // Simulate a version 1 journal with an old, reversed preference.
        memory.clear()
        memory.setLiked(true, key: "saved", traits: [.calm, .femaleVoice])
        let confirmed = "鼓点少一点"
        memory.addNote(confirmed)
        clock.advance(1)
        guard let id = memory.addNote(confirmed) else { throw Failure(line: #line) }
        let url = root.appendingPathComponent("Listening/memory.json")
        var journal = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var notes = journal["notes"] as! [[String: Any]]
        for index in notes.indices { notes[index]["traits"] = ["drums"] }
        journal["notes"] = notes
        let old = try JSONSerialization.data(withJSONObject: journal)
        try old.write(to: url)
        memory = load()
        try check(try Data(contentsOf: url) == old)
        try check(memory.notes.first?.id == id && memory.notes.allSatisfy { $0.traits == [.restrainedRhythm] })
        try check(memory.tags(for: "saved") == [.calm, .femaleVoice])
        try check(!memory.insights.contains { $0.trait == .drums })
        let specific = Direction(targetBPM: 92, vocalLanguage: .english)
        let enriched = memory.personalized(specific, index: 1, flash: true)
        try check(enriched?.bpm == 92 && enriched?.feel == nil && enriched?.vocalLanguage == .english)
        try check(enriched?.request == MusicTrait.restrainedRhythm.cue)
        memory.forget(id)
        try check(load().notes.count == 1 && load().likedCount == 1)
        journal["enabled"] = false
        let disabled = try JSONSerialization.data(withJSONObject: journal)
        try disabled.write(to: url)
        memory = load()
        try check(!memory.enabled && memory.personalized(Direction(), index: 1, flash: true) == nil)
        try check(try Data(contentsOf: url) == disabled)
        memory.setEnabled(true)
        try check(memory.notes.allSatisfy { $0.traits == [.restrainedRhythm] })
        memory.setLiked(true, key: "percussion", traits: [.drums])
        let combined = memory.personalized(Direction(), index: 1, flash: true)?.request ?? ""
        try check(!combined.contains(MusicTrait.drums.cue) || !combined.contains(MusicTrait.restrainedRhythm.cue))
        print("Melody, restrained rhythm, version 1 note correction, explicit tempo and language passed.")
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
        memory.setCorrected(true, trait: .piano)
        try check(Set(load().insights.map(\.trait)) == [.instrumental, .calm])
        try check(memory.personalized(plain, index: 0, flash: true)?.piano == nil)
        memory.setCorrected(false, trait: .piano)
        try check(load().personalized(plain, index: 0, flash: true) == recipe)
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

    private static func introSkips(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        for singer in [MusicTrait.femaleVoice, .maleVoice, .vocal] {
            for previews in 0...2 {
                var memory = load()
                memory.clear()
                memory.setLiked(true, key: "heart", traits: [singer])
                let baseline = memory.affinity(for: "different", traits: [singer])
                let tags: Set<MusicTrait> = [singer, .rock]
                for i in 0..<2 {
                    var visit = ListeningVisit(eligible: true)
                    _ = visit.sample(4, duration: 57.04)
                    guard let signal = visit.end(automatic: false, duration: 57.04), signal == .skipped
                        else { throw Failure(line: #line) }
                    if i < previews { memory.skipPreview(traits: tags) }
                    else { memory.record(signal, key: "early-\(i)", traits: tags) }
                }
                if previews == 0 { memory = load() }
                try check(baseline > 0 && memory.affinity(for: "different", traits: [singer]) == baseline)
                try check(memory.affinity(for: "rock", traits: [.rock]) < 0)
                try check(memory.personalized(Direction(), index: 0, flash: true)?.request == singer.cue)
                try check(memory.insights.first?.evidence == "喜欢 1 首")
                if previews < 2 {
                    try check(memory.tags(for: "early-1") == tags)
                    try check(memory.affinity(for: "early-1", traits: tags) < 0)
                }
                if singer != .vocal {
                    memory.addNote("以后不要" + singer.title)
                    try check(memory.affinity(for: "different", traits: [singer]) < 0)
                }
            }
        }
        print("Intro skips preserve singer affinity on other songs, exact cooldown, style changes and explicit vetoes.")
    }

    private static func timeContrast(_ root: URL) throws {
        let clock = Clock()
        let calendar = Calendar.current
        let base = clock.date
        func choose(_ d: Int, _ hour: Int) {
            let day = calendar.date(byAdding: .day, value: d, to: base)!
            clock.date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
        }
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let piano: Set<MusicTrait> = [.calm, .instrumental, .piano, .classical]
        let guitar: Set<MusicTrait> = [.brisk, .femaleVoice, .guitar, .rock]
        let both = [("p", piano), ("g", guitar)]
        func recipe(_ index: Int = 0) -> Direction? {
            memory.personalized(Direction(), index: index, flash: true)
        }
        func checkRecipe(_ expected: Set<MusicTrait>, _ index: Int, line: Int = #line) throws {
            guard let plan = recipe(index) else { throw Failure(line: line) }
            let acoustic = expected == piano
            try check((plan.piano == .more) == acoustic, line: line)
            try check(MusicTrait.fromNote(plan.request) == expected.subtracting([.brisk, .piano, .calm]), line: line)
            if index % 5 != 1 { try check(plan.feel == (acoustic ? .calm : .brisk), line: line) }
            let scores = memory.affinities(for: both, index: index)
            try check(scores[acoustic ? 0 : 1] > scores[acoustic ? 1 : 0], line: line)
        }
        // Replay-only style rotation must preserve the parts of each take.
        choose(0, 8); memory.record(.replay, key: "p1", traits: piano)
        choose(1, 8); memory.record(.replay, key: "g1", traits: guitar)
        choose(1, 16)
        for i in 0..<10 where i % 5 != 4 {
            try checkRecipe([1,3].contains(i % 5) ? piano : guitar, i)
        }
        for flip in [false, true] {
            memory.clear()
            let am = flip ? guitar : piano, pm = flip ? piano : guitar
            let amKey = flip ? "g" : "p", pmKey = flip ? "p" : "g"
            for (key, tags) in both { memory.rememberCached(key, traits: tags) }
            for i in 0..<4 {
                choose(i, 8); memory.setLiked(true, key: "am\(i)", traits: am)
                choose(i, 21); memory.record(.replay, key: "pm\(i)", traits: pm)
                if i < 2 { try check(memory.currentTimePattern == nil) }
            }
            memory = load()
            choose(4, 8)
            let global = memory.insights.map(\.id)
            try check(memory.currentTimePattern?.days == 4 && memory.preferredOpeningKeys == [amKey])
            try checkRecipe(am, 0)
            choose(4, 14)
            try check(memory.currentTimePattern == nil && memory.preferredOpeningKeys == [amKey])
            choose(4, 21)
            try check(memory.insights.map(\.id) == global && memory.currentTimePattern?.days == 4)
            try check(memory.preferredOpeningKeys == [pmKey])
            for index in [0, 1, 3, 5] { try checkRecipe(pm, index) }
            try checkRecipe(am, 2)
            try check(recipe(4) == nil && memory.declaredTraits.isEmpty)
            let latest = Direction().adjustFlash("这次只听爵士")
            try check(memory.personalized(latest, index: 0, flash: true) == nil)
            let manual = Direction(targetBPM: 78)
            try check(memory.personalized(manual, index: 0, flash: true)?.feel == nil)
            memory.setUsesTimeOfDay(false)
            memory = load()
            try check(!memory.usesTimeOfDay && memory.currentTimePattern == nil && memory.preferredOpeningKeys == [amKey])
            memory.setUsesTimeOfDay(true)
            memory.setEnabled(false)
            try check(memory.currentTimePattern == nil && recipe() == nil && memory.preferredOpeningKeys.isEmpty)
            memory.setEnabled(true)
            try check(memory.preferredOpeningKeys == [pmKey])
            let voice: MusicTrait = flip ? .instrumental : .femaleVoice
            memory.setCorrected(true, trait: voice)
            try check(memory.currentTimePattern?.traits.contains(voice) == false && recipe()?.request.contains(voice.cue) == false)
            memory.setCorrected(false, trait: voice)
            guard let id = memory.addNote("以后只听男声") else { throw Failure(line: #line) }
            try check(recipe()?.request.contains("男声") == true)
            memory.forget(id)
            try checkRecipe(pm, 0)
            memory.record(.replay, key: "now", traits: am)
            try checkRecipe(am, 0)
            memory.setLiked(true, key: "change", traits: pm)
            try checkRecipe(pm, 0)
            choose(36, 21)
            try check(memory.currentTimePattern == nil)
        }
        for caseID in 0...4 {
            memory.clear()
            for i in 0..<5 {
                choose(caseID == 1 ? 0 : i, 8)
                memory.setLiked(true, key: "am\(i)", traits: piano)
                choose(caseID == 1 ? 0 : caseID == 3 ? i+6 : i, 21)
                memory.record(caseID == 0 ? .finished : .replay, key: caseID == 2 ? "same" : "pm\(i)",
                              traits: caseID == 4 && i > 2 ? piano : guitar)
            }
            choose(12, 21)
            try check(memory.currentTimePattern == nil)
        }
        // Three night sessions cross midnight. One listener day per pair.
        memory.clear()
        for i in 0..<3 {
            choose(i, 8); memory.setLiked(true, key: "am\(i)", traits: piano)
            choose(i+1, 1); memory.record(.replay, key: "pm\(i)", traits: guitar)
        }
        choose(4, 23)
        try check(memory.currentTimePattern?.days == 3)
        choose(5, 23); memory.setLiked(true, key: "change-1", traits: piano)
        try check(memory.currentTimePattern?.days == 3)
        choose(6, 23); memory.setLiked(true, key: "change-2", traits: piano)
        try check(memory.currentTimePattern == nil)
        memory.setLiked(false, key: "change-1", traits: piano)
        memory.setLiked(false, key: "change-2", traits: piano)
        try check(memory.currentTimePattern?.days == 3)
        for i in 0..<3 { memory.record(.skipped, key: "skip\(i)", traits: guitar) }
        // Only the singer can survive skipping the intros. The repeated
        // skips still cool down the actual rock, guitar and brisk tempo.
        try check(memory.currentTimePattern?.traits == [.femaleVoice])
        try check(recipe()?.request.contains("摇滚") == false && recipe()?.request.contains("吉他") == false)
        try check(recipe()?.feel != .brisk)
        memory.clear()
        try check(load().currentTimePattern == nil && !load().hasMemory)
        print("Opposite daypart histories, spontaneous choices, paired dates, active-only votes, cool-downs and controls passed.")
    }

    private static func recentMatchPriority(_ root: URL) throws {
        let clock = Clock()
        func open() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        let old: Set<MusicTrait> = [.rock, .brisk, .femaleVoice, .guitar]
        let new: Set<MusicTrait> = [.jazz, .calm, .instrumental, .piano]
        let otherJazz: Set<MusicTrait> = [.jazz, .brisk, .femaleVoice, .guitar]
        let tempo = Direction().adjustFlash("96 BPM，4/4拍，24秒")
        var memory = open()
        for i in 0..<6 {
            memory.setLiked(true, key: i == 0 ? "saved" : "past-\(i)", traits: old)
            clock.advance(1)
        }
        clock.advance(30)
        memory.rememberCached("saved", traits: old, direction: tempo)
        memory.rememberCached("next", traits: new, direction: tempo)
        let choices: [(key: String, traits: Set<MusicTrait>, arrangement: ListeningMemory.Arrangement?)] =
            [("saved",old,nil), ("next",new,nil), ("unknown",[],nil)]
        func inspect(active: Bool, line: Int = #line) throws {
            for index in 0..<10 {
                let ranks = memory.recordingRanks(choices, input: Direction(), index: index, currentExclusions: nil)
                let use = active && [0,1,3].contains(index % 5)
                try check(ranks.map(\.focusMatches) == [0,use ? 1 : 0,0], line: line)
                let mix = memory.personalized(Direction(), index: index, flash: true)
                try check(MusicTrait.learnable(from: mix?.request ?? "").contains(.jazz) == use, line: line)
            }
            let fixed = memory.recordingRanks(choices, input: tempo, index: 0, currentExclusions: nil)
            try check(fixed[1].focusMatches == (active ? 1 : 0), line: line)
            let privateChoice = Direction().adjustFlash("今晚96 BPM")
            try check(memory.recordingRanks(choices, input: privateChoice, index: 0, currentExclusions: nil)
                .allSatisfy { $0.focusMatches == 0 }, line: line)
            try check(memory.likedCount >= 6 && memory.preferredOpeningKeys == [active ? "next" : "saved"], line: line)
        }
        try inspect(active: false)
        memory.setLiked(true, key: "one", traits: otherJazz)
        try inspect(active: false)
        memory.setLiked(true, key: "two", traits: new)
        memory = open()
        try check(memory.recentFocusTraits == [.jazz])
        try inspect(active: true)
        memory.setLiked(false, key: "two", traits: [])
        try inspect(active: false)
        memory.record(.replay, key: "recent", traits: [.jazz])
        try inspect(active: true)
        memory.dismissRecentFocus()
        memory = open()
        try inspect(active: false)
        memory.record(.replay, key: "newer", traits: [.jazz])
        guard let note = memory.addNote("记住96 BPM，4/4拍，24秒") else { throw Failure(line: #line) }
        try check(memory.preferredOpeningKeys == ["next"])
        memory.forget(note)
        memory.setEnabled(false)
        try check(memory.recentFocusTraits.isEmpty && memory.preferredOpeningKeys.isEmpty)
        memory.setEnabled(true)
        clock.date.addTimeInterval(21599)
        try inspect(active: true)
        clock.date.addTimeInterval(1)
        try inspect(active: false)
        print("PASS current matches ahead of old exact hearts in 3/5 slots, fixed controls, cancellation, privacy and expiry.")
    }

    private static func recentChoices(_ root: URL) throws {
        let clock = Clock()
        let classical: Set<MusicTrait> = [.classical, .instrumental, .calm, .piano]
        let jazz: Set<MusicTrait> = [.jazz, .brisk, .femaleVoice, .guitar]
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        for i in 0..<8 {
            memory.setLiked(true, key: "classical-\(i)", traits: classical)
            clock.advance(1)
        }
        clock.advance(30)
        memory.rememberCached("regular", traits: classical)
        memory.rememberCached("change", traits: jazz)
        let established = Set(memory.insights.filter(\.established).map(\.trait))
        let controlled = Direction().adjustFlash("80 BPM，4/4拍，D大调，24秒")
        func verify(_ active: Bool) throws {
            try check(memory.recentFocusTraits.contains(.jazz) == active)
            try check(memory.preferredOpeningKeys == [active ? "change" : "regular"])
            let weights = memory.affinities(for: [("regular", classical), ("change", jazz)], index: 0)
            try check(active ? weights[1] > weights[0] : weights[0] > weights[1])
            try check(Set(memory.insights.filter(\.established).map(\.trait)) == established)
            for i in 0..<5 {
                let pick = memory.personalized(Direction(), index: i, flash: true)
                if i == 4 { try check(pick == nil) }
                let traits = MusicTrait.learnable(from: pick?.request ?? "")
                let prefersJazz = active && i != 2 && i != 4
                try check(traits.contains(.jazz) == prefersJazz)
                // Locking the tempo must not free up a slot for a lead
                // from the wrong genre, including after a dismissal.
                let fixed = memory.personalized(controlled, index: i, flash: true)
                if i == 4 { try check(fixed == nil); continue }
                try check(fixed?.targetBPM == 80 && fixed?.timesignature == 4 &&
                          fixed?.keyscale == "D major" && fixed?.targetSeconds == 24)
                let tags = MusicTrait.fromNote(fixed?.request ?? "")
                try check(tags.contains(prefersJazz ? .jazz : .classical))
                try check(tags.contains(.guitar) == prefersJazz && (fixed?.piano == .more) != prefersJazz)
            }
            let session = Direction().adjustFlash("这次只听钢琴")
            try check(memory.personalized(session, index: 0, flash: true) == nil)
        }
        memory.setLiked(true, key: "first", traits: jazz)
        memory.setLiked(true, key: "first", traits: jazz)
        try verify(false)
        memory.setLiked(true, key: "second", traits: jazz)
        try verify(true)
        memory.setLiked(false, key: "second", traits: [])
        try verify(false)
        memory.record(.replay, key: "replayed", traits: jazz)
        memory.setLiked(true, key: "confirmed", traits: jazz)
        memory = load()
        try verify(true)
        memory.setEnabled(false)
        try check(memory.recentFocusTraits.isEmpty)
        memory.dismissRecentFocus()
        memory.setEnabled(true)
        try verify(true)
        let count = memory.likedCount
        memory.dismissRecentFocus()
        memory = load()
        try verify(false)
        try check(memory.recentFocusTraits.isEmpty && memory.likedCount == count)
        // Identical timestamps. Removing a like must not resurrect a
        // dismissed replay or reuse its ordering boundary.
        memory.setLiked(false, key: "confirmed", traits: [])
        memory.setLiked(true, key: "new", traits: [.jazz, .flute])
        try check(memory.recentFocusTraits.isEmpty)
        memory.setLiked(true, key: "different", traits: [.jazz, .strings])
        try check(memory.recentFocusTraits == [.jazz])
        memory.setCorrected(true, trait: .jazz)
        try check(memory.recentFocusTraits.isEmpty)
        memory.setCorrected(false, trait: .jazz)
        try check(memory.recentFocusTraits == [.jazz])
        memory.record(.skipped, key: "different", traits: [.jazz, .strings])
        try check(memory.recentFocusTraits.isEmpty)
        clock.advance(2)
        memory.record(.replay, key: "later", traits: jazz)
        clock.date.addTimeInterval(21599)
        try check(load().recentFocusTraits.contains(.jazz))
        clock.date.addTimeInterval(1)
        try check(load().recentFocusTraits.isEmpty)
        memory.clear()
        memory = load()
        try check(!memory.hasMemory && memory.recentFocusTraits.isEmpty)
        print("近期选择 · 回听与喜欢、共同特征、纠正、撤销、暂停、取消优先与六小时到期通过")
    }

    private static func replayAfterAutoplay(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let usual: Set<MusicTrait> = [.classical]
        let change: Set<MusicTrait> = [.jazz]
        for i in 0..<8 {
            memory.setLiked(true, key: "old-\(i)", traits: usual)
            clock.advance(1)
        }
        clock.advance(30)
        memory.rememberCached("usual", traits: usual)
        memory.rememberCached("other-jazz", traits: change)
        func verify(_ active: Bool, line: Int = #line) throws {
            memory = load()
            let scores = memory.affinities(for: [("usual", usual), ("other-jazz", change)], index: 0)
            try check(memory.recentFocusTraits.contains(.jazz) == active, line: line)
            try check(memory.preferredOpeningKeys == [active ? "other-jazz" : "usual"], line: line)
            try check(active ? scores[1] > scores[0] : scores[0] > scores[1], line: line)
            let style = memory.personalized(Direction(), index: 0, flash: true)?.request ?? ""
            try check(style.contains(active ? MusicTrait.jazz.cue : MusicTrait.classical.cue), line: line)
        }
        func bonus() -> Double {
            let scores = memory.affinities(for: [("a", change), ("other-jazz", change)], index: 0)
            return scores[0] - scores[1]
        }
        memory.record(.finished, key: "a", traits: change)
        try verify(false)
        memory.record(.skipped, key: "a", traits: change)
        memory.record(.replay, key: "a", traits: change)
        let start = clock.date
        try verify(true)
        clock.date.addTimeInterval(30)
        memory.record(.finished, key: "a", traits: change)
        memory.record(.finished, key: "a", traits: change)
        try verify(true)
        try check(abs(bonus() - 1 / (1 + 30.0 / 86_400)) < 0.000001)
        try check(memory.insights.contains { $0.trait == .jazz && !$0.established &&
            $0.evidence == "重听 1 次 · 听完 1 次 · 跳过 1 次" })
        memory.setLiked(true, key: "b", traits: change)
        try verify(true)
        memory.setLiked(false, key: "b", traits: change)
        try verify(true)
        memory.setLiked(true, key: "different", traits: usual)
        try verify(false)
        memory.setLiked(false, key: "different", traits: usual)
        try verify(true)
        memory.setCorrected(true, trait: .jazz)
        try verify(false)
        memory.setCorrected(false, trait: .jazz)
        clock.date = start.addingTimeInterval(21_599)
        memory.record(.finished, key: "a", traits: change)
        try verify(true)
        clock.date.addTimeInterval(1)
        try verify(false)
        clock.date = start.addingTimeInterval(14 * 86_400 - 1)
        memory.record(.finished, key: "a", traits: change)
        try check(bonus() > 0)
        clock.date.addTimeInterval(1)
        try check(bonus() == 0)
        memory.record(.replay, key: "a", traits: change)
        memory.record(.skipped, key: "a", traits: change)
        try verify(false)
        try check(bonus() < 0)
        memory.record(.finished, key: "a", traits: change)
        try verify(false)
        try check(bonus() == 0)
        memory.record(.replay, key: "a", traits: change)
        try verify(true)
        memory.dismissRecentFocus()
        memory.record(.finished, key: "a", traits: change)
        try verify(false)
        print("PASS later autoplay preserves the original replay window and bonus, never revives skipped or dismissed focus.")
    }

    private static func adaptiveMix(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let usual: Set<MusicTrait> = [.calm, .instrumental, .piano, .classical]
        let jazz: Set<MusicTrait> = [.brisk, .femaleVoice, .guitar, .jazz]
        let rock: Set<MusicTrait> = [.brisk, .femaleVoice, .piano, .rock]
        func recipe(_ index: Int) -> Direction? {
            memory.personalized(Direction(), index: index, flash: true)
        }
        func styles(_ trait: MusicTrait) -> Int {
            (0..<20).filter { recipe($0)?.request.contains(trait.cue) == true }.count
        }
        memory.rememberCached("usual", traits: usual)
        memory.rememberCached("new", traits: jazz)
        for i in 0..<6 {
            memory.setLiked(true, key: "old-\(i)", traits: usual)
            clock.advance(1)
        }
        try check(memory.preferredOpeningKeys == ["usual"])
        try check((0..<20).filter { recipe($0)?.piano == .more }.count == 16)
        let before = memory.insights.filter(\.established).map(\.trait)
        memory.record(.replay, key: "replay", traits: jazz)
        try check(memory.preferredOpeningKeys == ["new"] && styles(.jazz) == 12)
        try check(recipe(0)?.request.contains(MusicTrait.femaleVoice.cue) == true)
        try check(recipe(0)?.piano == nil && recipe(0)?.feel == .brisk)
        try check(memory.insights.filter(\.established).map(\.trait) == before)
        try check(memory.personalized(Direction(feel: .calm), index: 0, flash: true)?.feel == .calm)
        clock.date.addTimeInterval(6 * 3600)
        try check(memory.preferredOpeningKeys == ["usual"])
        memory.clear()
        for i in 0..<4 {
            memory.setLiked(true, key: "j-\(i)", traits: jazz)
            memory.setLiked(true, key: "r-\(i)", traits: rock)
            memory.record(.finished, key: "finished-\(i)", traits: jazz)
            clock.advance(1)
        }
        try check(styles(.rock) == 8 && styles(.jazz) == 8)
        for index in 0..<20 where index % 5 != 4 {
            let plan = recipe(index)!
            let isJazz = plan.request.contains(MusicTrait.jazz.cue)
            try check(plan.request.contains(MusicTrait.guitar.cue) == isJazz && (plan.piano == .more) != isJazz)
        }
        for i in 0..<3 { memory.record(.skipped, key: "avoid-\(i)", traits: rock) }
        memory = load()
        try check(styles(.rock) == 0 && styles(.jazz) > 0)
        try check(recipe(0)?.feel == .brisk && recipe(0)?.request.contains(MusicTrait.femaleVoice.cue) == true)
        try check(memory.affinity(for: "fresh", traits: jazz) > memory.affinity(for: "other", traits: rock))
        memory.clear()
        memory.setLiked(true, key: "heart", traits: jazz)
        memory.rememberCached("heart", traits: jazz)
        memory.rememberCached("other", traits: jazz)
        memory.record(.skipped, key: "heart", traits: jazz)
        try check(memory.likedCount == 1 && memory.affinity(for: "heart", traits: jazz) < 0)
        try check(memory.preferredOpeningKeys == ["other"] && memory.affinity(for: "other", traits: jazz) > 0)
        memory.record(.replay, key: "heart", traits: jazz)
        try check(memory.affinity(for: "heart", traits: jazz) > memory.affinity(for: "other", traits: jazz))
        let solo: Set<MusicTrait> = [.calm, .piano, .instrumental]
        let duo: Set<MusicTrait> = [.calm, .guitar, .sparsePiano, .instrumental]
        for (old, new) in [(duo, solo), (solo, duo)] {
            memory.clear()
            for i in 0..<6 { memory.setLiked(true, key: "usual-\(i)", traits: old) }
            memory.record(.replay, key: "listen-again", traits: new)
            let pair = [("old", old), ("new", new)]
            for index in [0, 1, 3] {
                let scores = memory.affinities(for: pair, index: index)
                try check(scores[1] > scores[0])
                try check(recipe(index)?.request.contains(MusicTrait.guitar.cue) == (new == duo))
                try check(recipe(index)?.piano == (new == solo ? .more : .less))
            }
        }
        print("Replay focus, six-hour expiry, style rotation, shared traits and exact recording cooldown passed.")
    }

    private static func reversibleFeedback(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        let m = load()
        func rock(_ source: ListeningMemory) -> Bool {
            let plan = source.personalized(Direction(), index: 0, flash: true)
            return Piece(id: 0, direction: Direction(), viaFlash: true, personalization: plan)
                .flashPrompt().caption.hasPrefix("Rock ensemble.")
        }
        m.rememberCached("rock", traits: [.rock])
        m.rememberCached("jazz", traits: [.jazz])
        m.record(.replay, key: "chosen", traits: [.rock])
        let preview = m.skipPreview(traits: [.rock])!
        m.skipPreview(traits: [.rock])
        try check(!rock(m) && m.recentFocusTraits.isEmpty && m.preferredOpeningKeys == ["jazz"])
        let mistaken = m.record(.finished, key: "bad", traits: [.rock])!
        try check(rock(m) && m.preferredOpeningKeys == ["rock"])
        try check(m.correctVisit(mistaken) && !m.correctVisit(mistaken))
        try check(!rock(m) && m.recentFocusTraits.isEmpty && m.preferredOpeningKeys == ["jazz"])
        try check(rock(load())) // Unfinished previews never become persistent skip votes.
        try check(m.correctVisit(preview) && rock(m))
        m.skipPreview(traits: [.rock])
        let older = m.record(.finished, key: "old", traits: [.rock])!
        m.record(.replay, key: "deliberate", traits: [.rock])
        try check(m.correctVisit(older) && rock(m))
        m.clear()

        // A retraction must not spend the same receipt on a different
        // event even if both were recorded at the very same clock value.
        let first = m.record(.skipped, key: "a", traits: [.folk])!
        try check(m.correctVisit(first))
        let next = m.record(.skipped, key: "a", traits: [.folk])!
        try check(!m.correctVisit(first) && m.recentlyHeardKeys.contains("a") && m.correctVisit(next))

        m.rememberCached("jazz", traits: [.jazz])
        m.setLiked(true, key: "heart", traits: [.jazz])
        clock.date.addTimeInterval(-3600)
        for source in [m, load()] {
            try check(source.likedCount == 1 && source.insights.isEmpty && source.preferredOpeningKeys.isEmpty)
            try check(source.affinity(for: "heart", traits: [.jazz]) == 0)
            try check(source.personalized(Direction(), index: 0, flash: true) == nil)
        }
        m.record(.skipped, key: "heart", traits: [.jazz])
        try check(m.affinity(for: "heart", traits: [.jazz]) < 0)
        clock.date.addTimeInterval(3600)
        try check(m.affinity(for: "heart", traits: [.jazz]) > 0 && m.preferredOpeningKeys == ["jazz"])
        try check(load().insights.map(\.trait) == [.jazz])
        print("PASS reversible LIVE cooldown, stale receipts, heart eligibility after clock rollback and restart.")
    }

    private static func transientBreak(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        let memory = load()
        func score() -> Double { memory.affinity(for: "other", traits: [.rock]) }
        func skipPair() { for _ in 0..<2 { memory.skipPreview(traits: [.rock]) } }
        memory.skipPreview(traits: [.rock])
        try check(score() == 0)
        memory.skipPreview(traits: [.rock])
        try check(score() < 0 && !memory.hasMemory && memory.insights.isEmpty)
        try check(load().affinity(for: "other", traits: [.rock]) == 0)
        clock.date.addTimeInterval(1800)
        try check(score() == 0)
        skipPair()
        memory.record(.finished, key: "recover", traits: [.rock])
        try check(score() == 0)
        memory.clear()
        memory.record(.skipped, key: "whole", traits: [.rock])
        memory.skipPreview(traits: [.rock])
        try check(score() < 0 && load().affinity(for: "other", traits: [.rock]) == 0)
        memory.setEnabled(false)
        skipPair()
        memory.setEnabled(true)
        try check(score() == 0)
        skipPair()
        let explicit = memory.addNote("记住我喜欢摇滚")!
        try check(score() > 0)
        memory.forget(explicit)
        try check(score() == 0)
        skipPair()
        memory.clear()
        try check(score() == 0)
        print("Ephemeral LIVE feedback, combined skips, positive recovery, expiry and privacy boundaries passed.")
    }

    private static func technicalCorrections(_ root: URL) throws {
        let clock = Clock()
        let memory = ListeningMemory(root: root, now: { clock.date })
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        func other(_ m: ListeningMemory) -> Double { m.affinity(for: "new", traits: [.rock]) }
        for text in ["这首有杂音", "这首没唱完", "刚才那首太短了", "this track cuts off",
                     "这首漏唱了，保留歌词，换成男声", "上一首有杂音，下一首慢一点"] {
            try check(memory.addNote(text) == nil && memory.notes.isEmpty)
        }
        memory.record(.skipped, key: "a", traits: [.rock])
        let accidental = memory.record(.skipped, key: "b", traits: [.rock])!
        try check(other(memory) < 0 && other(load()) < 0)
        memory.record(.replay, key: "chosen", traits: [.piano])
        memory.setLiked(true, key: "chosen", traits: [.piano])
        try check(memory.correctVisit(accidental) && !memory.correctVisit(accidental))
        try check(other(memory) == 0 && other(load()) == 0 && load().likedCount == 1)
        try check(load().recentlyHeardKeys == ["a", "chosen"])
        let prior = memory.skipPreview(traits: [.rock])!
        try check(other(memory) < 0)
        try check(memory.correctVisit(prior) && other(memory) == 0)
        memory.record(.finished, key: "p", traits: [.guitar], preset: .standard)
        let duplicate = memory.record(.finished, key: "p", traits: [.piano], preset: .lessRepetition)!
        memory.resetPresetEvidence()
        try check(memory.correctVisit(duplicate))
        try check(load().tags(for: "p") == [.guitar] && load().preset(for: "p") == nil)
        let old = memory.record(.skipped, key: "old", traits: [.rock])!
        memory.setEnabled(false)
        memory.setEnabled(true)
        try check(!memory.correctVisit(old) && load().recentlyHeardKeys.contains("old"))
        memory.clear()
        try check(!memory.correctVisit(old) && !load().hasMemory)
        for automatic in [false, true] {
            var interrupted = ListeningVisit(eligible: true)
            _ = interrupted.sample(1.5, duration: 24)
            interrupted.interrupted = true
            if automatic { _ = interrupted.sample(24, duration: 24) }
            try check(interrupted.end(automatic: automatic, duration: 24) == (automatic ? .finished : nil))
        }
        print("PASS technical feedback retracts one vote, preserves earlier evidence, recovers ranking and respects privacy.")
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

    private static func voiceWithPriorChoices(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        for i in 0..<5 {
            memory.setLiked(true, key: "band-\(i)", traits: [.rock,.guitar,.brisk,.maleVoice])
            clock.advance(1)
        }
        let fixed = "，96 BPM，3/4拍，G大调，24秒"
        let examples: [(String, MusicTrait)] = [
            ("换成女声", .femaleVoice), ("改为男声", .maleVoice), ("纯音乐", .instrumental),
            ("不要人声", .instrumental), ("switch to female vocals", .femaleVoice), ("英文女声", .femaleVoice)
        ]
        for (name, singer) in examples {
            let words = name + fixed
            let request = memory.refineFlash(words, from: Direction())
            let value = request.value
            try check(!request.borrowed && value.voiceWithControls == singer && value.simpleVoiceChoice == nil)
            try check(!value.request.contains("摇滚") && !value.request.contains("吉他"))
            let fresh = memory.personalized(value, index: 0, flash: true)
            try check(fresh?.request.contains("摇滚") == true)
            memory.record(.replay, key: "jazz", traits: [.jazz,.piano,.calm,.instrumental])
            for slot in 0..<5 {
                let suggestion = memory.personalized(value, index: slot, flash: true)
                let p = Piece(id: slot, direction: value, viaFlash: true, personalization: suggestion)
                let plan = p.flashPrompt()
                try check(plan.bpm == 96 && p.effectiveDirection.renderedMeter == "3/4" &&
                          p.effectiveDirection.renderedKey == "G major" && plan.duration == 24)
                try check(plan.lyrics.isEmpty == (singer == .instrumental))
                if singer != .instrumental { try check(plan.singleSinger == singer) }
                if name == "英文女声" { try check(plan.language == "en") }
                if [0,1,3].contains(slot) {
                    try check(p.effectiveDirection.request.contains("爵士") && !p.effectiveDirection.request.contains("摇滚"))
                    if singer != .instrumental {
                        try check(plan.plannedBacking == [.piano] && plan.planCaption?.contains("jazz voicings") == true)
                    }
                }
                if slot == 4 { try check(p.effectiveDirection == value) }
            }
            memory.dismissRecentFocus()
            try check(memory.personalized(value, index: 0, flash: true)?.request.contains("摇滚") == true)
            let temporary = memory.refineFlash("今晚，" + words, from: Direction()).value
            try check(temporary.sessionOnly && temporary.voiceWithControls == singer)
            try check(memory.personalized(temporary, index: 0, flash: true) == nil)
            try check(memory.personalized(value, index: 0, flash: true, local: false) == nil)
        }
        for text in ["主歌女声，副歌男声", "只在副歌换女声", "女声，硬摇滚", "女声，钢琴独奏",
                     "女声，固定种子 42", "主题是女声", "女声，不要鼓", "女声，主歌不要钢琴"] {
            try check(Direction().adjustFlash(text).voiceWithControls == nil)
        }
        for steps in [["换成女声", "96 BPM", "换成英文唱", "3/4拍", "G大调", "24秒"],
                      ["换成英文唱", "换成女声", "96 BPM，3/4拍，G大调，24秒"],
                      ["英文男声", "96 BPM", "3/4拍", "改成女声", "G大调", "24秒"]] {
            let result = steps.reduce(Direction()) { memory.refineFlash($1, from: $0).value }
            try check(result.voiceWithControls == .femaleVoice && result.vocalLanguage == .english)
            try check(result.targetBPM == 96 && result.renderedMeter == "3/4" &&
                      result.renderedKey == "G major" && result.targetSeconds == 24)
        }
        try check(memory.notes.isEmpty && memory.likedCount == 5)
        guard let id = memory.addNote("记住我喜欢爵士") else { throw Failure(line: #line) }
        memory = load()
        let fixedGenre = memory.refineFlash("换成女声" + fixed, from: Direction()).value
        try check(fixedGenre.request.contains("爵士") && !fixedGenre.request.contains("摇滚"))
        memory.forget(id)
        let unlocked = load().refineFlash("换成女声" + fixed, from: Direction()).value
        try check(unlocked.voiceWithControls == .femaleVoice)
        guard let ban = memory.addNote("以后不要鼓") else { throw Failure(line: #line) }
        let constrained = memory.refineFlash("换成女声" + fixed, from: Direction()).value
        try check(memory.adaptsAroundVoice(constrained))
        memory.record(.replay, key: "recent-without-drums", traits: [.jazz,.piano,.instrumental])
        let fresh = memory.personalized(constrained, index: 0, flash: true)
        let plan = Piece(id: 11, direction: constrained, viaFlash: true, personalization: fresh).flashPrompt()
        try check(fresh?.request.contains("爵士") == true && plan.caption.contains("No drums") &&
                  plan.singleSinger == .femaleVoice && !plan.lyrics.isEmpty)
        try check(!memory.adaptsAroundVoice(constrained.adjustFlash("只要硬摇滚")))
        memory.forget(ban)
        try check(!memory.adaptsAroundVoice(constrained))
        print("PASS voice instructions stay independent of inferred genres across replay, privacy, corrections, and restart.")
    }

    private static func styleBreakWithSharedTraits(_ root: URL) throws {
        let clock = Clock()
        func reopen() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = reopen()
        let rock: Set<MusicTrait> = [.rock, .guitar, .femaleVoice, .brisk]
        let contrast: Set<MusicTrait> = [.jazz, .piano, .instrumental, .calm]
        let shared: Set<MusicTrait> = [.jazz, .guitar, .femaleVoice, .brisk]
        for i in 0..<5 {
            memory.setLiked(true, key: "old-\(i)", traits: rock)
            clock.advance(1)
        }
        memory.rememberCached("band", traits: rock)
        memory.rememberCached("contrast", traits: contrast)
        memory.record(.replay, key: "new", traits: shared)
        memory.record(.finished, key: "heard", traits: shared)
        func inspect(_ resting: Bool, line: Int = #line) throws {
            let ranks = memory.recordingRanks([("band",rock,nil), ("contrast",contrast,nil), ("untagged",[],nil)],
                input: Direction(), index: 0, currentExclusions: nil)
            try check(memory.preferredOpeningKeys == [resting ? "contrast" : "band"], line: line)
            try check((ranks[0].rotation == .resting) == resting && ranks[2].rotation == .neutral, line: line)
            if resting {
                try check(ranks[0].score > ranks[1].score && ranks[1].rotation == .alternative, line: line)
                try check(Set(memory.recentFocusTraits).isSuperset(of: shared), line: line)
                let pick = memory.personalized(Direction(), index: 0, flash: true)
                try check(pick?.request.contains(MusicTrait.jazz.cue) == true, line: line)
                let explicit = memory.recordingRanks([("band", rock, nil), ("contrast", contrast, nil)],
                    input: Direction().adjustFlash("只听摇滚"), index: nil, currentExclusions: nil)
                try check(explicit.allSatisfy { $0.rotation == .neutral }, line: line)
                for command in ["96 BPM", "3/4拍", "G大调", "24秒", "96 BPM，3/4拍，G大调，24秒",
                                "女声", "女声，96 BPM"] {
                    let request = Direction().adjustFlash(command)
                    var alt = contrast
                    if command.hasPrefix("女声") { alt.remove(.instrumental); alt.insert(.femaleVoice) }
                    let scoped = memory.recordingRanks([("band", rock, nil), ("contrast", alt, nil), ("?", [], nil)],
                        input: request, index: 0, currentExclusions: nil)
                    try check(scoped.map(\.rotation) == [.resting, .alternative, .neutral], line: line)
                }
                for command in ["女声摇滚，96 BPM", "今晚96 BPM", "主题是大海，96 BPM"] {
                    let locked = memory.recordingRanks([("band", rock, nil), ("contrast", contrast, nil)],
                        input: Direction().adjustFlash(command), index: 0, currentExclusions: nil)
                    try check(locked.allSatisfy { $0.rotation == .neutral }, line: line)
                }
            }
        }
        try inspect(false)
        // A complete, fixed control must be idempotent. Resolve a private
        // timing request without turning a guess into an explicit genre.
        let controls = "96 BPM，3/4拍，G大调，24秒"
        for text in ["96 BPM", "3/4拍", "G大调", "24秒", controls] {
            let fixed = Direction().adjustFlash(text)
            try check(fixed.onlyFixedControls && Direction.setsOnlyFixedControls(text))
            let same = memory.refineFlash(text, from: fixed)
            try check(same.value == fixed && !same.borrowed)
            let once = memory.refineFlash("今晚，" + text, from: Direction())
            try check(once.value.sessionOnly && once.value.onlyFixedControls && !once.borrowed)
            let button = memory.refineFlash(text, from: Direction(), temporary: true)
            try check(button.value == fixed && !button.borrowed)
        }
        for text in ["96 BPM，别的照旧", "再慢一点", "延长10秒", "女声，96 BPM", "固定种子 12，96 BPM",
                     "主题是96 BPM", "只在副歌用钢琴", "96 BPM，硬摇滚"] {
            try check(!Direction.setsOnlyFixedControls(text))
        }
        let chosen = Direction().adjustFlash("爵士，男声")
        try check(memory.refineFlash("今晚，" + controls, from: chosen).value == chosen.adjustFlash("今晚，" + controls))
        for _ in 0..<2 { memory.record(.skipped, key: "one", traits: rock) }
        try inspect(false)
        guard let second = memory.record(.skipped, key: "two", traits: rock) else { throw Failure(line: #line) }
        try inspect(true)
        try check(memory.correctVisit(second))
        try inspect(false)
        memory.record(.skipped, key: "two", traits: rock)
        memory = reopen()
        try inspect(true)
        memory.setLiked(true, key: "reconsidered", traits: rock)
        try inspect(false)
        memory.setLiked(false, key: "reconsidered", traits: [])
        try inspect(true)
        memory.setCorrected(true, trait: .rock)
        try inspect(false)
        memory.setCorrected(false, trait: .rock)
        try inspect(true)
        guard let note = memory.addNote("记住我喜欢摇滚") else { throw Failure(line: #line) }
        try inspect(false)
        let declared = memory.refineFlash("今晚，" + controls, from: Direction()).value
        try check(declared.sessionOnly && declared.request.contains(MusicTrait.rock.cue) &&
                  !declared.request.contains(MusicTrait.guitar.cue) && declared.targetBPM == 96)
        memory.forget(note)
        try inspect(true)
        try check(memory.refineFlash("今晚，" + controls, from: Direction()).value.onlyFixedControls)
        memory.setEnabled(false)
        try check(memory.preferredOpeningKeys.isEmpty)
        memory.setEnabled(true)
        try inspect(true)
        clock.advance(3)
        try inspect(false)
        try check(memory.likedCount == 5 && memory.insights.contains { $0.trait == .rock && $0.established })
        print("PASS repeated style skips outrank shared guitar, tempo and singer for opening but preserve votes, undo and expiry.")
    }

    private static func favoriteBreak(_ root: URL) throws {
        let clock = Clock()
        var reads = 0
        func load() -> ListeningMemory {
            ListeningMemory(root: root, now: { reads += 1; return clock.date })
        }
        var memory = load()
        let tracks: [(key: String, traits: Set<MusicTrait>)] = [
            ("fresh", [.rock]), ("other", [.jazz]), ("old", [.rock]), ("a", [.rock]), ("fresh", [.rock])
        ]
        func recipe(_ index: Int = 0) -> String? {
            memory.personalized(Direction(), index: index, flash: true)?.request
        }
        func fresh() -> Double { memory.affinity(for: "fresh", traits: [.rock]) }
        memory.rememberCached("other", traits: [.jazz])
        memory.rememberCached("fresh", traits: [.rock])
        memory.setLiked(true, key: "old", traits: [.rock])
        clock.advance(1)
        memory.setLiked(true, key: "today", traits: [.rock])
        try check(fresh() == 1 && recipe() == MusicTrait.rock.cue && memory.preferredOpeningKeys == ["fresh"])
        memory.record(.skipped, key: "a", traits: [.rock])
        memory.record(.skipped, key: "a", traits: [.rock])
        try check(fresh() == 1 && recipe() == MusicTrait.rock.cue)
        memory.record(.skipped, key: "b", traits: [.rock])
        memory.record(.skipped, key: "c", traits: [.rock])
        memory = load()
        let lowest = fresh()
        try check(lowest < 0 && recipe() == nil && memory.preferredOpeningKeys == ["other"])
        try check(memory.insights.contains { $0.trait == .rock && $0.established })
        try check(memory.likedCount == 2 && memory.affinity(for: "old", traits: [.rock]) > 0)
        reads = 0
        let scores = memory.affinities(for: tracks)
        try check(reads == 1 && scores.count == tracks.count && scores[0] == scores[4])
        try check(scores == tracks.map { memory.affinity(for: $0.key, traits: $0.traits) })
        try check(scores[3] < scores[0] && scores[0] < scores[1] && scores[1] < scores[2])
        try check(memory.affinities(for: []).isEmpty)
        memory.setEnabled(false)
        try check(memory.affinities(for: tracks) == Array(repeating: 0, count: tracks.count))
        memory.setEnabled(true)
        // A direct correction even on an exploration slot beats a temporary
        // discount. Undoing either positive action restores the prior state.
        guard let id = memory.addNote("记住我喜欢摇滚") else { throw Failure(line: #line) }
        try check(recipe(4) == MusicTrait.rock.cue && fresh() > 0 && memory.preferredOpeningKeys == ["fresh"])
        memory.forget(id)
        try check(fresh() == lowest && recipe() == nil)
        memory.setLiked(true, key: "changed-mind", traits: [.rock])
        memory = load()
        try check(recipe() == MusicTrait.rock.cue && fresh() == 1)
        memory.setLiked(false, key: "changed-mind", traits: [])
        try check(fresh() == lowest && recipe() == nil)
        clock.advance(1)
        try check(fresh() > lowest && fresh() < 0)
        clock.advance(2)
        try check(fresh() == 1 && recipe() == MusicTrait.rock.cue && recipe(4) == nil)
        // Even if every recent song had this style, a run of three different
        // skips can interrupt the rotation. A new finish or replay restores it.
        memory.record(.finished, key: "heard", traits: [.rock])
        for signal in [ListeningMemory.Signal.finished, .replay] {
            for i in 0..<3 { memory.record(.skipped, key: "\(signal)-\(i)", traits: [.rock]) }
            try check(fresh() < 0 && recipe() == nil)
            memory.record(signal, key: "heard", traits: [.rock])
            try check(fresh() == 1 && recipe() == MusicTrait.rock.cue)
        }
        print("Recent distinct skips soften a favorite without erasing it. Batch scoring, undo, expiry, positive actions and explicit requests passed.")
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

        // English long-term exclusions must survive a disk reload, steer the
        // next automatic recipe, and disappear when the user forgets the note.
        let englishRoot = root.appendingPathComponent("english-negative")
        var english = ListeningMemory(root: englishRoot)
        guard let avoidDrums = english.addNote("remember that I don't like drums") else {
            throw Failure(line: #line)
        }
        english = ListeningMemory(root: englishRoot)
        try check(english.excludedTraits.contains(.drums))
        try check(!english.declaredTraits.contains(.drums))
        try check(english.personalized(plain, index: 0, flash: true)?.request.contains("不要鼓") == true)
        english.forget(avoidDrums)
        try check(!ListeningMemory(root: englishRoot).excludedTraits.contains(.drums))
        let positiveRoot = root.appendingPathComponent("english-positive")
        var positive = ListeningMemory(root: positiveRoot)
        guard positive.addNote("remember that I love piano") != nil else { throw Failure(line: #line) }
        positive = ListeningMemory(root: positiveRoot)
        try check(positive.declaredTraits.contains(.piano))
        try check(positive.personalized(plain, index: 0, flash: true)?.piano == .more)
        let clearRoot = root.appendingPathComponent("clear-memory-command")
        let commandMemory = ListeningMemory(root: clearRoot)
        _ = commandMemory.addNote("记住我喜欢钢琴")
        _ = commandMemory.addNote("记住我喜欢爵士")
        try check(commandMemory.notes.count == 2)
        _ = commandMemory.addNote("暂停记忆")
        try check(!commandMemory.enabled)
        try check(commandMemory.addNote("记住我喜欢摇滚") == nil && commandMemory.notes.count == 2)
        _ = commandMemory.addNote("继续学习")
        try check(commandMemory.enabled)
        try check(commandMemory.addNote("记住我喜欢摇滚") != nil && commandMemory.notes.count == 3)
        _ = commandMemory.addNote("forget all preferences")
        try check(commandMemory.notes.isEmpty && !commandMemory.hasMemory)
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

    private static func corrections(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        let plain = Direction()
        let duet: Set<MusicTrait> = [.piano, .calm]
        let file = root.appending(path: "Listening/memory.json")
        memory.rememberCached("both", traits: duet)
        memory.rememberCached("quiet", traits: [.calm])
        memory.setLiked(true, key: "heart", traits: duet)
        memory.record(.replay, key: "again", traits: duet)
        memory.addNote("多些钢琴")
        clock.advance(1)
        memory.addNote("多些钢琴")
        let legacy = try Data(contentsOf: file)
        try check(!String(decoding: legacy, as: UTF8.self).contains("correctedTraits"))
        memory = load()
        try check(memory.correctedTraits.isEmpty && memory.preferredOpeningKeys == ["both"])
        let learned = memory.insights.first { $0.trait == .piano }
        try check(learned?.declared == false && learned?.established == true)
        let before = memory.notes.map(\.id)
        memory.setCorrected(true, trait: .piano)
        memory = load()
        try check(memory.correctedTraits == [.piano] && memory.insights.map(\.trait) == [.calm])
        try check(memory.preferredOpeningKeys == ["both", "quiet"])
        try check(memory.tags(for: "both") == duet && memory.notes.map(\.id) == before)
        try check(memory.affinity(for: "heart", traits: duet) > memory.affinity(for: "both", traits: duet))
        try check(memory.affinity(for: "both", traits: duet) == memory.affinity(for: "quiet", traits: [.calm]))
        memory.record(.replay, key: "today", traits: [.piano])
        memory.setLiked(true, key: "new", traits: [.piano])
        for i in 0..<5 {
            try check(memory.personalized(plain, index: i, flash: true)?.piano == nil)
        }
        try check(memory.excludedTraits.isEmpty && memory.likedCount == 2)
        try check(memory.refineFlash("多些钢琴", from: plain).value.piano == .more)
        let declared = memory.addNote("记住我喜欢钢琴")!
        try check(memory.insights.first { $0.trait == .piano }?.declared == true)
        try check(memory.personalized(plain, index: 4, flash: true)?.piano == .more)
        memory.forget(declared)
        try check(memory.insights.map(\.trait) == [.calm] && memory.correctedTraits == [.piano])
        memory.setEnabled(false)
        memory.setCorrected(true, trait: .calm)
        memory = load()
        try check(!memory.enabled && memory.correctedTraits == duet && memory.insights.isEmpty)
        memory.setCorrected(false, trait: .piano)
        try check(!memory.enabled && memory.personalized(plain, index: 0, flash: true) == nil)
        memory.setEnabled(true)
        try check(memory.insights.map(\.trait) == [.piano] && memory.notes.map(\.id) == before)
        memory.setCorrected(false, trait: .calm)
        try check(load().preferredOpeningKeys == ["both"] && load().correctedTraits.isEmpty)
        memory.setCorrected(true, trait: .calm)
        memory.clear()
        try check(!load().hasMemory && load().correctedTraits.isEmpty)

        // An exact heart / replay with no remaining inference must not
        // overrule a meaningful session choice on a different recording.
        memory.setLiked(true, key: "usual", traits: [.rock])
        memory.record(.replay, key: "current", traits: [.jazz])
        memory.setCorrected(true, trait: .piano)
        memory.record(.replay, key: "only", traits: [.piano])
        try check(memory.personalized(plain, index: 0, flash: true)?.request == MusicTrait.jazz.cue)
        memory.setLiked(true, key: "another", traits: [.piano])
        try check(memory.personalized(plain, index: 0, flash: true)?.request == MusicTrait.jazz.cue)
        memory.record(.replay, key: "mixed", traits: [.folk, .piano])
        try check(memory.personalized(plain, index: 0, flash: true)?.request == MusicTrait.folk.cue)
        memory.skipPreview(traits: [.piano])
        memory.skipPreview(traits: [.piano])
        try check(memory.affinity(for: "neutral", traits: [.piano]) == 0)
        print("Single-trait correction, exact likes, explicit overrides, multi-day notes, restore and v1 reload passed.")
    }

    // With only two inferred traits, correcting one should give the same
    // recommendations as a listener who only signalled the other one.
    private static func correctionPairs(_ root: URL) throws {
        let clock = Clock()
        let all = MusicTrait.allCases
        let songs = all.map { (key: $0.rawValue, traits: Set([$0])) }
        let plain = Direction()
        var pairs = 0
        for kept in all {
            let expected = ListeningMemory(root: root.appending(path: kept.rawValue), now: { clock.date })
            expected.setLiked(true, key: "heart", traits: [kept])
            expected.record(.replay, key: "repeat", traits: [kept])
            let picks = expected.affinities(for: songs)
            let recipes = (0..<5).map { expected.personalized(plain, index: $0, flash: true) }
            for ignored in all where ignored != kept {
                let path = root.appending(path: kept.rawValue).appending(path: ignored.rawValue)
                let memory = ListeningMemory(root: path, now: { clock.date })
                memory.setLiked(true, key: "heart", traits: [kept, ignored])
                memory.record(.replay, key: "repeat", traits: [kept, ignored])
                memory.setCorrected(true, trait: ignored)
                try check(memory.insights.map(\.trait) == [kept])
                try check(memory.affinities(for: songs) == picks)
                try check((0..<5).map { memory.personalized(plain, index: $0, flash: true) } == recipes)
                pairs += 1
            }
        }
        print("PASS \(all.count) traits, \(pairs) ordered pairs, \(pairs * 5) recipes and \(pairs * songs.count) recording scores.")
    }

    private static func privacy(_ root: URL) throws {
        let audio = MusicPreview.render(seed: 21, bpm: 80, piano: 0.9, energy: 0.3, duration: 2)
        let key = ListeningMemory.recordingKey(audio)
        var memory = ListeningMemory(root: root)
        #if SILENT_UI_TEST
        // Extra fixture for a low-space test host. The standard run still
        // uses the real volume. Only the capacity probe is simulated here.
        if CommandLine.arguments.contains("--privacy-space-boundary") {
            let threshold = 512_000_000 + Int64(audio.count)
            memory.library.simulatedAvailableBytes = threshold - 1
            do {
                try memory.library.add(key: key, title: "测试原版", viaFlash: false, data: audio)
                throw Failure(line: #line)
            } catch {
                try check(FavoriteLibrary.isSpaceError(error))
            }
            try check(memory.library.audio(for: key) == nil && memory.library.items.isEmpty && memory.likedCount == 0)
            memory.library.simulatedAvailableBytes = threshold
            print("PASS insufficient simulated capacity rejected before save, retrying at the exact threshold.")
        }
        #endif
        try memory.library.add(key: key, title: "测试原版", viaFlash: false, data: audio)
        #if SILENT_UI_TEST
        memory.library.simulatedAvailableBytes = nil
        #endif
        memory.setLiked(true, key: key, traits: [.calm])
        memory.rememberCached("buffer", traits: [.guitar])
        memory.setCorrected(true, trait: .calm)
        try check(memory.library.audio(for: key) == audio && memory.likedCount == 1)
        memory.setCorrected(false, trait: .calm)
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
        memory.setCorrected(true, trait: .calm)
        try check(memory.correctedTraits.isEmpty)
        memory.setEnabled(true)
        memory.addNote("轻快一点")
        memory.clear()
        try check(try Data(contentsOf: file) == damaged)
        try check(memory.library.audio(for: key) == audio)
        print("Learning pause, disk reload, independent original WAV, reset and corruption protection passed.")
    }

    private static func repeatedFeedback(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        memory.rememberCached("usual", traits: [.piano, .calm])
        memory.rememberCached("new", traits: [.guitar, .brisk])
        for index in 0..<6 {
            memory.setLiked(true, key: "usual-\(index)", traits: [.piano, .calm])
        }
        memory.record(.replay, key: "g", traits: [.guitar, .brisk])
        try check(memory.preferredOpeningKeys == ["new"])
        clock.date.addTimeInterval(6 * 3600)
        try check(memory.preferredOpeningKeys == ["usual"])
        memory.record(.replay, key: "g", traits: [.guitar, .brisk])
        memory = load()
        let replayRenewed = memory.preferredOpeningKeys == ["new"]
        let oneReplay = memory.insights.contains { $0.trait == .guitar && $0.evidence == "重听 1 次" && !$0.established }
        clock.date.addTimeInterval(6 * 3600)
        try check(memory.preferredOpeningKeys == ["usual"])

        // A new heart intervenes without adding anything to the behavior list.
        // Check order even if the clock stamps all three events identically.
        memory.clear()
        memory.record(.skipped, key: "a", traits: [.jazz])
        memory.setLiked(true, key: "a", traits: [.jazz])
        try check(memory.affinity(for: "a", traits: [.jazz]) > 0)
        memory.record(.skipped, key: "a", traits: [.jazz])
        memory = load()
        let skipRenewed = memory.affinity(for: "a", traits: [.jazz]) < 0
        let oneSkip = memory.likedCount == 1 && memory.insights.contains {
            $0.trait == .jazz && $0.evidence.contains("跳过 1 次")
        }
        print("Same-day replay renewed", replayRenewed, "one vote", oneReplay,
              "new skip after heart", skipRenewed, "one skip", oneSkip)
        try check(replayRenewed && oneReplay && skipRenewed && oneSkip)
    }

    private static func recentlyHeard(_ root: URL) throws {
        let clock = Clock()
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        memory.rememberCached("prepared", traits: [.guitar])
        memory.setLiked(true, key: "heart", traits: [.piano])
        memory.skipPreview(traits: [.jazz])
        try check(memory.recentlyHeardKeys.isEmpty)
        memory.record(.skipped, key: "skip", traits: [.jazz])
        clock.date.addTimeInterval(1)
        memory.record(.finished, key: "full", traits: [])
        memory.record(.replay, key: "active", traits: [.guitar])
        memory = load()
        try check(memory.recentlyHeardKeys == ["skip", "full", "active"])
        clock.date.addTimeInterval(-1)
        try check(memory.recentlyHeardKeys == ["skip"])
        clock.date.addTimeInterval(7 * 86400 - 1)
        try check(memory.recentlyHeardKeys == ["skip", "full", "active"])
        clock.date.addTimeInterval(1)
        try check(memory.recentlyHeardKeys == ["full", "active"])
        memory.setEnabled(false)
        memory.record(.finished, key: "private", traits: [.piano])
        try check(memory.recentlyHeardKeys.isEmpty && load().recentlyHeardKeys.isEmpty)
        memory.setEnabled(true)
        try check(memory.recentlyHeardKeys == ["full", "active"])
        memory.clear()
        try check(memory.recentlyHeardKeys.isEmpty && load().recentlyHeardKeys.isEmpty)
        print("PASS seven-day playback keys, clock rollback, expiry, paused and cleared memory.")
    }

    private static func overnightVisits(_ root: URL) throws {
        let cal = Calendar.current
        let clock = Clock()
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour, minute: minute))!
        }
        func load() -> ListeningMemory { ListeningMemory(root: root, now: { clock.date }) }
        var memory = load()
        clock.date = date(15, 23, 58)
        memory.record(.replay, key: "same", traits: [.jazz])
        let path = root.appending(path: "Listening/memory.json")
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
        let earlier = (legacy["behavior"] as! [[String: Any]])[0]
        clock.date = date(16, 0, 2)
        memory.record(.replay, key: "same", traits: [.jazz])
        var later = earlier
        later["date"] = clock.date.timeIntervalSinceReferenceDate
        try check(memory.insights.first?.evidence == "重听 1 次" && memory.insights.first?.established == false)
        // Simulate an older journal that counted the same vote twice.
        legacy["behavior"] = [later, earlier]
        let bytes = try JSONSerialization.data(withJSONObject: legacy)
        try bytes.write(to: path)
        memory = load()
        try check(memory.insights.first?.evidence == "重听 1 次" && memory.insights.first?.established == false)
        let unchanged = try Data(contentsOf: path)
        try check(unchanged == bytes)
        clock.date = date(16, 4, 59)
        memory.record(.replay, key: "same", traits: [.jazz])
        try check(load().insights.first?.evidence == "重听 1 次")
        clock.date = date(16, 5)
        memory.record(.replay, key: "same", traits: [.jazz])
        try check(load().insights.first?.evidence == "重听 2 次" && memory.insights.first?.established == true)

        memory.clear()
        let violin = Direction().adjustFlash("小提琴主奏，大提琴伴奏")
        let pair = ListeningMemory.arrangement(in: violin)!
        let tags = MusicTrait.fromPiece(Piece(id: 1, direction: violin, viaFlash: true))
        for (i, time) in [date(15, 23, 58), date(16, 0, 2), date(16, 23, 58)].enumerated() {
            clock.date = time
            memory.setLiked(true, key: "strings-\(i)", traits: tags, arrangement: pair)
            try check((load().learnedArrangement != nil) == (i == 2))
        }
        memory.clear()
        for (i, time) in [date(15, 23, 58), date(16, 0, 2), date(16, 23, 58)].enumerated() {
            clock.date = time
            for j in 0..<4 { memory.record(.finished, key: "ok-\(i)-\(j)", traits: [.piano]) }
            for j in 0..<2 { memory.record(.skipped, key: "skip-\(i)-\(j)", traits: [.rock]) }
            try check(load().insights.map(\.trait) == (i == 2 ? [.piano] : []))
        }
        memory.clear()
        clock.date = date(15, 12)
        memory.setLiked(true, key: "a", traits: [.rock])
        memory.rememberCached("rock", traits: [.rock])
        memory.rememberCached("jazz", traits: [.jazz])
        clock.date = date(16, 12)
        memory.record(.skipped, key: "a", traits: [.rock])
        memory.record(.skipped, key: "b", traits: [.rock])
        memory.record(.replay, key: "c", traits: [.jazz])
        memory.skipPreview(traits: [.rock])
        clock.date = date(15, 13)
        try check(memory.recentlyHeardKeys.isEmpty && memory.affinity(for: "a", traits: [.rock]) > 0)
        try check(memory.preferredOpeningKeys == ["rock"] && load().insights.map(\.trait) == [.rock])
        clock.date = date(16, 12)
        try check(memory.preferredOpeningKeys == ["jazz"] && memory.affinity(for: "a", traits: [.rock]) < 0)

        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        for (month, day) in [(3, 8), (11, 1)] {
            func dayKey(_ h: Int) -> Date {
                let t = pacific.date(from: DateComponents(year: 2026, month: month, day: day, hour: h))!
                return ListeningMemory.listeningDay(t, calendar: pacific)
            }
            try check(dayKey(0) == dayKey(4) && dayKey(4) != dayKey(5))
        }
        print("PASS 05:00 listening day across midnight, legacy duplicate votes, roles, implicit contrast, clock rollback and DST.")
    }

    private static func intentionalListening(_ root: URL) throws {
        for seconds in [0.5, 1, 3, 7.999, 8, 14, 15] {
            for editing in [false, true] {
                var automaticPick = ListeningVisit(eligible: true)
                automaticPick.advancingToEdit = editing
                try check(automaticPick.sample(seconds, duration: 60) == nil)
                let early = seconds >= 1 && seconds < 15 && !editing
                try check(automaticPick.end(automatic: false, duration: 60) == (early ? .skipped : nil))
                var replay = ListeningVisit(eligible: true, replay: true)
                replay.advancingToEdit = editing
                try check(replay.sample(seconds, duration: 60) == (seconds >= 8 ? .replay : nil))
                try check(replay.end(automatic: false, duration: 60) == nil)
                try check(replay.sample(40, duration: 60) == nil)
            }
        }
        var complete = ListeningVisit(eligible: true)
        complete.advancingToEdit = true
        _ = complete.sample(48, duration: 60)
        try check(complete.end(automatic: true, duration: 60) == .finished)
        var short = ListeningVisit(eligible: true, replay: true)
        try check(short.sample(3.999, duration: 5) == nil && short.sample(4, duration: 5) == .replay)
        try check(short.end(automatic: true, duration: 5) == nil)
        var seek = ListeningVisit(eligible: true, replay: true)
        _ = seek.sample(1, duration: 60)
        seek.seek(to: 58)
        try check(seek.sample(60, duration: 60) == nil && seek.end(automatic: true, duration: 60) == nil)

        let clock = Clock()
        for mode in ["unknown", "corrected", "vetoed", "declared", "mixed", "positive"] {
            let dir = root.appending(path: mode)
            func load() -> ListeningMemory { ListeningMemory(root: dir, now: { clock.date }) }
            let memory = load()
            for i in 0..<4 { memory.setLiked(true, key: "rock-\(i)", traits: [.rock]) }
            memory.rememberCached("new-jazz", traits: [.jazz])
            memory.rememberCached("new-rock", traits: [.rock])
            memory.record(.replay, key: "chosen", traits: [.jazz])
            let plain = Direction()
            func style(_ state: ListeningMemory) -> Set<MusicTrait> {
                let value = state.personalized(plain, index: 0, flash: true)
                return MusicTrait.learnable(from: value?.request ?? "").filter { $0.group == "style" }
            }
            try check(style(memory) == [.jazz])
            let traits: Set<MusicTrait>
            switch mode {
            case "unknown": traits = []
            case "corrected":
                memory.setCorrected(true, trait: .piano)
                traits = [.piano]
            case "vetoed":
                memory.addNote("以后不要民谣")
                traits = [.folk]
            case "declared":
                memory.addNote("记住我喜欢纯音乐")
                traits = [.femaleVoice]
            case "mixed":
                memory.setCorrected(true, trait: .piano)
                traits = [.piano, .folk]
            default: traits = [.rock]
            }
            memory.setLiked(true, key: "other", traits: traits)
            let hasNewStyle = mode == "mixed" || mode == "positive"
            try check(memory.likedCount == 5 && style(memory) == (hasNewStyle ? [.rock] : [.jazz]))
            if mode == "unknown" {
                try check(memory.affinity(for: "other", traits: []) == 3)
                try check(memory.preferredOpeningKeys == ["new-jazz"])
            }
            memory.record(.replay, key: "other", traits: traits)
            let expected: Set<MusicTrait> = mode == "mixed" ? [.folk] : mode == "positive" ? [.rock] : [.jazz]
            try check(style(memory) == expected && style(load()) == expected)
            if mode == "declared" { try check(memory.declaredTraits.contains(.instrumental)) }
            if mode == "vetoed" { try check(memory.excludedTraits.contains(.folk)) }
            if !hasNewStyle && mode != "declared" {
                try check(memory.affinity(for: "new-jazz", traits: [.jazz]) >
                          memory.affinity(for: "new-rock", traits: [.rock]))
                try check(memory.preferredOpeningKeys == ["new-jazz"])
            }
            clock.date = clock.date.addingTimeInterval(21_601)
            try check(style(memory) == [.rock])
            memory.setEnabled(false)
            try check(memory.personalized(plain, index: 0, flash: true) == nil)
        }
        print("PASS intentional transitions, actual replay thresholds and six replay focus profiles, reload and expiry.")
    }

    private static func visitCoverage() throws {
        func finish(_ spans: [(Double, Double)]) -> ListeningMemory.Signal? {
            var visit = ListeningVisit(eligible: true)
            for (index, span) in spans.enumerated() {
                if index > 0 || span.0 > 0 { visit.seek(to: span.0) }
                _ = visit.sample(span.1, duration: 60)
            }
            return visit.end(automatic: true, duration: 60)
        }
        let repeated = finish([(0, 16), (0, 16), (0, 16), (59, 60)])
        let overlap = finish([(0, 20), (10, 35), (48, 60)])
        print("Completion after 17 s unique", repeated == .finished, "after 47 s unique", overlap == .finished)
        try check(repeated == nil && overlap == nil)
        try check(finish([(0, 20), (10, 36), (48, 60)]) == .finished)
        try check(finish([(0, 5), (40, 50), (12, 40), (50, 60)]) == .finished)
        try check(finish([(0, 2), (0, 60)]) == .finished)
        try check(finish([(0, 4), (59, 60)]) == nil)
        var replay = ListeningVisit(eligible: true, replay: true)
        try check(replay.sample(4, duration: 60) == nil)
        try check(replay.sample(0, duration: 60) == nil && replay.sample(4, duration: 60) == nil)
        replay.seek(to: 0)
        try check(replay.sample(3.999, duration: 60) == nil)
        try check(replay.sample(4, duration: 60) == .replay)
        try check(replay.end(automatic: true, duration: 60) == nil)
        for time in [0.5, 1, 14, 15] {
            var visit = ListeningVisit(eligible: true)
            _ = visit.sample(time, duration: 60)
            try check(visit.end(automatic: false, duration: 60) == (time == 1 || time == 14 ? .skipped : nil))
        }
        print("PASS completion by unique coverage, backward seeks, real replay time and early skip boundaries.")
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
