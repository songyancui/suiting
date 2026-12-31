import Foundation

private extension Direction.DrumPart {
    // Describe the sound and its job. Never infer a four-beat pattern from
    // the presence of drums, or change the pace to change their dynamics.
    var performance: String {
        switch self {
        case .clear:
            return "Prominent acoustic drum kit from the first bar. A punchy kick drum, crisp snare and tight closed hi-hat play a clearly audible, steady groove throughout."
        case .steady:
            return "Clear, steady acoustic drums from the first bar. Play a simple kick and snare pattern at an even pace, behind the melody, with no busy fills or rushing."
        case .soft:
            return "Very soft brushed drums in the background. A faint kick drum and sparse brush taps mark the pulse quietly beneath the melody."
        case .off:
            return "No drums or percussion anywhere in the performance. Let the melodic instruments carry the pulse."
        }
    }
}

extension Direction.VocalForm {
    // Edit only the app's labelled passages. A repeated line within a verse,
    // a different singer or a different text is part of the original song.
    func applying(to words: String, arrangedOutro: Bool = false) -> String {
        guard self != .init(), !words.isEmpty else { return words }
        var passages = [[String]]()
        for line in words.components(separatedBy: "\n") {
            if passages.isEmpty || (line.hasPrefix("[") && line.hasSuffix("]")) {
                passages.append([line])
            } else {
                passages[passages.count - 1].append(line)
            }
        }
        func matches(_ block: [String], _ name: String) -> Bool {
            block[0] == "[\(name)]" || block[0].hasPrefix("[\(name) - ")
        }
        let sung = passages.indices.filter {
            matches(passages[$0], "Chorus") && passages[$0].count > 1
        }
        if let first = sung.first, chorus == .once || chorus == .twice {
            let refrain = passages[first]
            let copies = sung.filter { passages[$0] == refrain }
            if chorus == .twice && sung.count == 1 {
                let end = passages.firstIndex { matches($0, "Outro") } ?? passages.endIndex
                passages.insert(refrain, at: end)
            } else {
                for id in copies.dropFirst().reversed() where chorus == .once || id != copies.last {
                    passages.remove(at: id)
                }
            }
        }
        // An implicit tail on a retained sheet follows the new count. Keep
        // explicit arrangements, including a sung or orchestrated outro.
        let tail = ["[Outro - Instrumental]"]
        if !instrumentalTail, !arrangedOutro, passages.last == tail {
            passages.removeLast()
        }
        if instrumentalTail, !passages.contains(where: { matches($0, "Outro") }) {
            passages.append(tail)
        }
        return passages.flatMap { $0 }.joined(separator: "\n")
    }
}

private extension InstrumentPart {
    var label: String {
        switch self {
        case .piano: "Piano"
        case .guitar: "Guitar"
        case .electricGuitar: "Electric Guitar"
        case .violin: "Violin"
        case .viola: "Viola"
        case .cello: "Cello"
        case .strings: "Strings"
        case .bass: "Bass"
        case .flute: "Flute"
        }
    }
}

extension Piece {
    // Keep retries stable within the app, without starting every launch from the same melody.
    private static let sessionSeed: Int = {
        #if SILENT_UI_TEST
        if let text = ProcessInfo.processInfo.environment["SUITING_QA_SESSION_SEED"],
           let seed = Int(text), (1...2_147_483_646).contains(seed) { return seed }
        #endif
        return Int.random(in: 1...2_147_483_646)
    }()

    struct FlashPrompt: Equatable, Sendable {
        let caption, lyrics: String
        let bpm, duration, seed: Int
        let language, planCaption: String?
        // These parts occur only in the pinned local plan. They are
        // evidence for a veto, never a preference or a positive match.
        let plannedBacking: Set<InstrumentPart>
        // Preserve a requested melody even when LIVE needs the faster sampler.
        let useScore: Bool
        let directBandPlan: Bool

        func scoreForPlayback(shortage: Bool, accepted: Bool, controls: ACEControls) -> Bool {
            guard shortage, accepted, directBandPlan, controls == ACEControls(),
                  (24...60).contains(duration) else { return useScore }
            return false
        }

        var singleSinger: MusicTrait? {
            for tone in ["Soft intimate", "Powerful", "Controlled"] {
                if caption.hasPrefix(tone + " female vocal in ") { return .femaleVoice }
                if caption.hasPrefix(tone + " male vocal in ") { return .maleVoice }
            }
            return nil
        }

        func lyricSheet(for piece: Piece) -> Direction.LyricSheet? {
            let recipe = piece.effectiveDirection
            guard piece.viaFlash, piece.sunoID == nil, !recipe.isHumming, lyrics.hasPrefix("[Verse]\n"),
                  !Direction.hasSections(recipe.request), recipe.vocalOpening != .instrumentalIntro,
                  let language = recipe.lyricLanguage, let singleSinger else { return nil }
            return .init(sourceID: piece.id, variation: recipe.lyricSheet?.variation ?? piece.bandVariation ?? piece.id,
                         words: lyrics, language: language, female: singleSinger == .femaleVoice)
        }
    }

    func flashPrompt(localVocalPlan: Bool = true) -> FlashPrompt {
        let direction = effectiveDirection
        // Preserve the arrangement slot for a requested second performance,
        // while a new recording still gets its own seed and player identity.
        let sheet = viaFlash && localVocalPlan && direction.sessionOnly ? direction.lyricSheet : nil
        let index = max(0, sheet?.variation ?? bandVariation ?? id)
        let seed = direction.ace.seed ?? (Self.sessionSeed + (max(0, id) % 2_147_483_647) * 104_729) % 2_147_483_647
        let request = String(direction.request.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines)
        let global = MusicTrait.globalClauses(in: request)
        let line = BandColor.positiveLine(global)
        func mentions(_ terms: String...) -> Bool { terms.contains { line.contains($0) } }

        // Empty lyrics is the Flash API's instrumental mode. Explicit instrumental
        // requests take precedence over both the rotation and any mention of a singer.
        let interpretation = MusicTrait.parse(global)
        let traits = interpretation.traits
        let band = viaFlash ? MusicTrait.band(in: traits) : nil
        let bandColor = band.flatMap { Self.bandColor($0, in: line, traits: traits) }
        let general = band != nil && band == direction.suggestedBand && bandColor == nil && direction.intensity == nil
        let drive = viaFlash && direction.intensity == .pushed
        let contained = viaFlash && (direction.intensity == .contained || bandColor == .soft && !drive)
        let controlledVoice = general || contained || (bandColor != nil && bandColor != .classical && !drive)
        let tone = controlledVoice ? "Controlled" : band == nil && !drive ? "Soft intimate" : "Powerful"
        let avoided = interpretation.rejectedSingers
        let requestedVoice = Direction.voice(in: traits)
        let requestedParts = MusicInstruction.clauses(request, separatedBy: CharacterSet(charactersIn: "，"))
        let parts = requestedParts.filter { !Direction.isSubject($0) }
        let drum = direction.drumPart
        let changes = parts.filter(Direction.hasSections).compactMap(Direction.SectionReplacement.init)
            .filter { !$0.cancelled }
        let varyingPiano = changes.contains { $0.source == .piano || $0.target == .piano }
        let backing = parts.first {
            direction.piano == .less && MusicTrait.pianoAccompanies($0) && !Direction.hasSections($0)
        }.map { clause -> Direction.PianoBacking in
            switch direction.backingLevel {
            case .soft: return .light
            case .firm: return .full
            case nil: return .level(in: clause)
            }
        }
        let lead = Self.featuredPart(in: parts, traits: traits)
        let roleBacking = parts.filter { !Direction.hasSections($0) }
            .compactMap { Direction.roleInstrument(in: $0, lead: false) }.first
        let roleBackingCue = Self.backingCue(roleBacking)
        // One excluded singer leaves the other available for an explicit
        // vocal passage. Do not read "不要女声" as a ban on all singing.
        let allowAlternate = avoided.count == 1 && (direction.vocalLanguage != nil || !direction.sectionVocals.isEmpty)
        let instrumental = requestedVoice == .instrumental || avoided.count == 2 || mentions("禁止人声", "禁止歌声", "禁止唱") ||
            (requestedVoice == nil && !allowAlternate && (mentions("不唱", "别唱", "不带唱", "novocal", "nolyrics", "nosinging") ||
                line.range(of: "(不想|不要|不带|别|不需要|没有|去掉|避免|不要有|禁止|取消|拿掉|无|沒|無).{0,6}([人男女][声聲]|唱|歌[声聲]|歌[词詞])", options: .regularExpression) != nil))
        let sections = parts.contains(where: Direction.hasSections) || direction.vocalOpening == .instrumentalIntro
        // Advance the 12-take tempo and vocal pattern by one slot after
        // each 24-take ensemble cycle. Keeping the ensembles in order lets
        // every fifth (discovery) pick traverse all 24, including after a
        // random start. A retry uses the same immutable take number.
        let pattern = (index % 12 + index / Self.arrangements.count) % 12
        let vocalSlots = [3, 7, 10]
        let slot = vocalSlots.firstIndex(of: pattern)
        let automaticVocal = (lead == nil || direction.suggestedLead) &&
            !direction.retainsInstrumental && slot != nil && !mentions("轻音乐", "lightmusic")
        let arrangement = sections ? Self.sectionPlan(parts, direction: direction, global: requestedVoice,
                                                       avoided: avoided, automatic: automaticVocal) : []
        let sungParts = arrangement.filter { $0.voice != nil }
        let sectionSingers = Set(sungParts.compactMap(\.voice))
        let alternatingSingers = sectionSingers.contains(.femaleVoice) && sectionSingers.contains(.maleVoice)
        let localCasting = alternatingSingers || (!sectionSingers.isEmpty && !sectionSingers.contains(.vocal) &&
            (requestedVoice.map { !sectionSingers.contains($0) } == true || !sectionSingers.isDisjoint(with: avoided)))
        let singing = (requestedVoice != nil || direction.vocalLanguage != nil || !sungParts.isEmpty) && !instrumental
        // A rotation slot must not introduce a singer over a requested lead.
        let withVoice = direction.isHumming || (!instrumental && (arrangement.isEmpty ?
            direction.lyricLanguage != nil && (singing || automaticVocal) : !sungParts.isEmpty))
        let useSuggestion = viaFlash && direction.suggestedBPM != nil && !direction.sessionOnly &&
            direction.excluded.tempos.isEmpty
        let desiredBPM: Int
        if direction.intensityTempo != nil && viaFlash {
            desiredBPM = direction.bpm
        } else if band == nil, drive, direction.targetBPM == nil && direction.feel == nil {
            desiredBPM = [128, 134, 140, 130][pattern % 4]
        } else if let bandColor, direction.targetBPM == nil && direction.feel == nil {
            let tempos = bandColor == .soft ? [94, 102, 98] : [116, 126, 120]
            desiredBPM = tempos[pattern % tempos.count]
        } else if general {
            let tempos = band == .metal ? [116, 124, 120, 128] : [106, 114, 110, 118]
            desiredBPM = direction.targetBPM == nil && direction.feel == nil && !useSuggestion
                ? tempos[pattern % tempos.count] : direction.bpm
        } else if let band, direction.targetBPM == nil && direction.feel != .calm && !traits.contains(.calm) {
            let tempi = band == .metal ? [156, 168, 146, 160, 152, 172] :
                mentions("硬摇滚","hardrock") ? [144, 152, 138, 148, 156, 142] : [132, 144, 128, 140, 136, 148]
            desiredBPM = tempi[pattern % tempi.count]
        } else {
            desiredBPM = direction.feel == nil && direction.targetBPM == nil && !useSuggestion
                ? [78, 68, 74, 76, 82, 78, 80, 76, 72, 76, 80, 84][pattern] : direction.bpm
        }
        let bpm = direction.permitted(desiredBPM, avoiding: direction.excluded.tempos, in: 1...300)
        let bar = 60 * Double(direction.timesignature ?? 4) / Double(bpm)
        let seconds = direction.targetSeconds ?? min(60, max(55, Int(((57 / bar).rounded() * bar).rounded())))
        let duration = direction.permitted(seconds, avoiding: direction.excluded.lengths, in: 10...600)
        // A featured piano can still be accompanied. On an explicit solo,
        // assign both musical roles to the pianist before naming any details.
        let pianoSolo = !withVoice && !sections && direction.piano == .more &&
            !traits.contains(where: { $0.group == "instrument" }) &&
            parts.contains {
                MusicTrait.isSolo($0) && MusicTrait.fromNote($0).contains(.piano)
            }
        // A drum level change should not also select a different melodic
        // form or replace the piano's left-hand part.
        let restrained = traits.contains(.restrainedRhythm) && drum == nil
        let melodic = traits.contains(.melodic)
        let guitarBacking = !withVoice && direction.piano == .more && lead != nil && traits.contains(.guitar) &&
            parts.contains { Self.acousticBacking.contains($0.lowercased()) }
        let duet = !withVoice && (backing != nil || guitarBacking || roleBackingCue != nil) && lead?.closed == true
        // ACE Flash may rewrite an explicit duet as a solo. Lock only a
        // fully specified acoustic guitar / piano pair. Other instructions,
        // styles, vocals and open arrangements still use the normal planner.
        let guitarPiano = duet && !sections && backing != nil && lead?.acousticGuitar == true && lead?.closed == true
        // Only an explicitly named singer in an otherwise open, fully
        // represented band may use a new song. A retake always owns its
        // original words. Keep automatic vocal slots and custom forms intact.
        let rotateVocalBand = viaFlash && localVocalPlan && band != nil && bandColor == nil && !general &&
            withVoice && (requestedVoice == .femaleVoice || requestedVoice == .maleVoice) &&
            duration >= 24 && !sections && direction.lyricSheet == nil && direction.lyricDelivery == nil &&
            direction.singing == nil && direction.vocalOpening == nil && direction.vocalForm == .init() &&
            direction.ace == ACEControls() && !direction.fullEnding && direction.excluded == .init() &&
            direction.piano == nil && direction.leadLevel == nil && direction.backingLevel == nil &&
            lead == nil && roleBacking == nil && drum == nil && !restrained && !melodic &&
            interpretation.excluded.isEmpty && avoided.isEmpty && direction.request.count <= 300 &&
            requestedParts.allSatisfy {
                Self.representedBandCue($0, singing: true, voice: requestedVoice) ||
                Self.vocalCues.contains($0.lowercased())
            }
        var description = [String]()
        var lyrics = ""
        var lyricCode: String?
        var openingPlan: String?
        var bandSinger: String?
        var plannedBacking = Set<InstrumentPart>()
        let instrumentalOpening = direction.instrumentalRepair == nil
            ? "Instrumental only. No vocals, singing, humming or spoken words."
            : "Instrumental throughout. Instruments carry the melody from the first note to the last."
        if withVoice {
            let language = direction.lyricLanguage ?? .mandarin
            let ordinal = singing ? index : (index / 12) * vocalSlots.count + (slot ?? 0)
            let take = ordinal + Self.sessionSeed
            // Naming only the last player must not replace a long song
            // with the much shorter multi-singer passage template.
            let ending = arrangement.last.flatMap { last -> String? in
                guard last.id == .outro, last.voice == nil, !last.instruments.isEmpty,
                      direction.vocalOpening != .instrumentalIntro, changes.isEmpty,
                      parts.filter(Direction.hasSections).allSatisfy({ Direction.SectionCue($0)?.section == .outro })
                else { return nil }
                return last.tag
            }
            if direction.isHumming {
                let voice = requestedVoice == .femaleVoice || avoided.contains(.maleVoice) ? "female" :
                    requestedVoice == .maleVoice || avoided.contains(.femaleVoice) ? "male" :
                    (index / 4 + index / 96).isMultiple(of: 2) ? "female" : "male"
                description.append("\(tone) \(voice) vocal in a wordless melody. Closed-mouth humming throughout. Use only gentle sustained mmm sounds with natural breaths between phrases.")
                // Nonempty syllables ask for a human voice, whereas an
                // empty lyric field requests instrumental generation.
                let phrases = min(24, max(1, Int((Double(duration) / max(1, bar * 2)).rounded())))
                let syllables = min(4, max(2, direction.timesignature ?? 4))
                let phrase = Array(repeating: "Mmm", count: syllables).joined(separator: " ")
                lyrics = "[Verse]\n" + Array(repeating: phrase, count: phrases).joined(separator: "\n")
            } else if !arrangement.isEmpty && ending == nil {
                let voices = alternatingSingers
                    ? "female and male vocals" : sectionSingers.contains(.femaleVoice) ? "female vocal" :
                    sectionSingers.contains(.maleVoice) ? "male vocal" : "vocals"
                let languages = Set(sungParts.compactMap(\.language))
                if languages.count == 1, let lang = languages.first {
                    lyricCode = lang == .english ? "en" : "zh"
                }
                if alternatingSingers {
                    // Give the planner the same casting as the lyric tags.
                    // A generic duet instruction can blend both voices.
                    description.append("Distinct female and male vocals. Keep one solo voice throughout each section.")
                    for passage in sungParts {
                        guard let language = passage.language else { continue }
                        let name = passage.id.rawValue
                        guard passage.voice == .femaleVoice || passage.voice == .maleVoice else { continue }
                        let lead = passage.voice == .femaleVoice ? "female" : "male"
                        description.append("\(name) sung by the \(lead) lead in \(language.description) from the first line through the last word.")
                    }
                } else if languages == [language], let requestedVoice, sectionSingers == [requestedVoice],
                   requestedVoice == .maleVoice || requestedVoice == .femaleVoice {
                    description.append("\(tone) \(voices) in \(language.description) for the sung sections.")
                } else {
                    description.append("Use \(voices) in the marked sections only. Follow the language and singer of each section.")
                }
                lyrics = Self.sectionText(arrangement, request: request, take: take, index: index, duration: duration)
            } else {
                let voice = requestedVoice == .femaleVoice || avoided.contains(.maleVoice) ? "female" :
                    requestedVoice == .maleVoice || avoided.contains(.femaleVoice) ? "male" :
                    (index / 4 + index / 96).isMultiple(of: 2) ? "female" : "male"
                let singer = "\(tone) \(voice) vocal in \(language.description)"
                if band != nil { bandSinger = singer }
                description.append("\(singer), clear diction, natural phrasing.")
                // A singer requested by the listener or their profile has
                // priority over an invented solo introduction. Only close
                // the plan when every clause is represented by this recipe.
                if band == nil, !drive, !contained, localVocalPlan, singing || direction.vocalOpening != nil,
                   !sections, avoided.isEmpty, direction.piano == nil, direction.excluded == .init(),
                   direction.simpleVoiceChoice != nil ||
                   requestedParts.allSatisfy({ Self.vocalCues.contains($0.lowercased()) || Direction.VocalMix(rawValue: $0) != nil ||
                       (sheet != nil && Direction(request: $0).simpleVoiceChoice != nil) }) {
                    let bed = Self.vocalBeds[index % Self.vocalBeds.count]
                    plannedBacking = bed.parts
                    openingPlan = "\(singer) starts singing the first lyric on beat one. " +
                        "The voice leads immediately over \(bed.cue). Clear diction, natural phrasing."
                } else if localVocalPlan, singing, personalization != nil, self.direction.voiceWithControls != nil,
                          direction.piano == .more, direction.pianoTouch == nil, direction.vocalOpening == nil,
                          band == nil, !drive, !contained, !sections, sheet == nil, avoided.isEmpty,
                          direction.excluded == .init(), direction.ace.sampling["plan"] == nil,
                          requestedParts.allSatisfy({ $0 == MusicTrait.jazz.cue || Direction(request: $0).simpleVoiceChoice != nil }) {
                    // An inferred piano must not displace a requested singer.
                    // Keep this plan limited to cues the accompaniment can express.
                    plannedBacking = [.piano]
                    openingPlan = "\(singer) starts singing the first lyric on beat one. Clear diction, natural phrasing."
                }
                if let sheet, sheet.language == language {
                    // A requested connected take keeps all four lines in
                    // order and drops just the internal section marker.
                    // Never change the source sheet or a default take.
                    if direction.lyricDelivery == .continuous, direction.vocalForm == .init(),
                       let joined = sheet.connectedWords {
                        lyrics = joined
                    } else {
                        lyrics = sheet.words
                    }
                    // The ordinary jazz planner is intentionally free. Only
                    // lead with the voice on an explicit short retake when
                    // the template represents every part of the request.
                    if direction.lyricDelivery == .complete, language == .english,
                       (20...30).contains(duration), sheet.connectedWords != nil,
                       direction.vocalForm == .init(), direction.vocalOpening == nil,
                       direction.ace.sampling["plan"] == nil, direction.excluded == .init(),
                       direction.piano == nil, !sections, !drive, !contained, avoided.isEmpty,
                       traits.contains(.jazz), requestedParts.allSatisfy({
                           Self.vocalCues.contains($0.lowercased()) || ["爵士", "爵士风格", "jazz"].contains($0.lowercased())
                       }) {
                        openingPlan = "\(singer) starts singing the first lyric on beat one. " +
                            "The voice leads immediately over a restrained jazz accompaniment. Clear diction, natural phrasing."
                    }
                } else {
                    let words = Self.songText(request: request, language: language, take: take, index: index,
                                              band: general ? nil : band, rotateVocalBand: rotateVocalBand)
                    lyrics = words.render(seconds: localVocalPlan ? duration : nil, language: language, take: take,
                                          shortRefrain: direction.vocalForm.resolved.chorus != nil)
                    if let ending { lyrics += "\n" + ending }
                }
                lyricCode = direction.language
            }
            if !direction.isHumming {
                lyrics = direction.vocalForm.applying(to: lyrics, arrangedOutro: arrangement.last?.id == .outro)
                if direction.singing != nil {
                    description.append("Sing the written lyrics clearly, articulating each word from the first sung phrase to the last. No humming.")
                }
            }
            if !direction.isHumming && direction.vocalForm.outro == .omit {
                description.append("End on the final sung phrase without an instrumental outro.")
            }
            if let mix = parts.compactMap(Direction.VocalMix.init(rawValue:)).last {
                if direction.isHumming {
                    description.append(mix == .soft ? "Keep the humming soft and low in the mix." : "Bring the humming forward in the mix.")
                } else { description.append(mix == .soft
                    ? "Keep the vocal low in the mix, gentle but intelligible."
                    : "Bring the vocal forward in the mix with clear, distinct words.") }
            }
        } else if !changes.isEmpty {
            description.append(instrumentalOpening)
        } else if pianoSolo {
            description.append("Solo acoustic piano instrumental. One unaccompanied piano from the first note to the last. " +
                               Self.soloPhrasing[index % Self.soloPhrasing.count])
        } else if !sections, lead == nil, direction.piano == nil || direction.piano == .off,
                  let solo = Self.soloCue(in: parts, traits: traits) {
            description.append(solo)
        } else if duet && guitarBacking {
            let guitar: String
            switch direction.backingLevel {
            case .soft: guitar = "A hushed acoustic guitar accompanies the piano with a single soft chord at the start of each phrase."
            case .firm: guitar = "An acoustic guitar accompanies the piano with fuller, clearly audible chord voicings beneath the tune."
            case nil: guitar = "A quiet acoustic guitar accompanies the piano with one muted low chord per bar."
            }
            description.append("Piano-led instrumental. Acoustic piano in the foreground plays every phrase of the melody from the opening to the last note. Two players only. " + guitar + " The piano alone plays the tune and all its variations.")
        } else if guitarPiano {
            description.append("Fingerstyle acoustic guitar leads a duet with acoustic piano from the opening bar. Just two players. The bright nylon guitar alone carries the tune in a higher register.")
        } else if let band, lead != nil,
                  parts.contains(where: { ["吉他主奏","电吉他主奏","guitar lead","electric guitar lead"].contains($0.lowercased()) }) {
            description.append(band == .metal ? "Instrumental metal with lead electric guitar." : "Instrumental rock with lead electric guitar.")
            if let roleBackingCue, backing == nil { description.append(roleBackingCue) }
        } else if let lead {
            description.append(lead.cue)
            if duet { description.append("An intimate instrumental duet with just two players.") }
            if let roleBackingCue, backing == nil, !guitarBacking { description.append(roleBackingCue) }
            if guitarBacking && direction.backingLevel == nil {
                description.append("Nylon-string guitar accompanies the piano from the first bar. Pick a warm, low chord on each downbeat, letting it ring below the piano tune.")
            }
        } else {
            description.append(instrumentalOpening)
        }
        // Only vary a complete local instrumental band. Never infer a
        // particular sound, player or passage from a partial text match.
        let openBand = viaFlash && localVocalPlan && band != nil && !withVoice && duration >= 24 &&
            !sections && sheet == nil && direction.piano == nil && direction.excluded == .init() &&
            lead == nil && roleBacking == nil && !restrained && direction.lyricSheet == nil
        let rotatingBand = openBand && bandColor == nil &&
            interpretation.excluded.intersection([.bass, .guitar, .drums]).count <= 1 &&
            requestedParts.allSatisfy {
                Self.representedBandCue($0, singing: false, voice: requestedVoice) ||
                Self.vocalCues.contains($0.lowercased()) || Direction.DrumPart.parse($0) != nil ||
                ["不要吉他", "不要贝斯", MusicTrait.guitar.cue, MusicTrait.bass.cue, "加入电吉他", "加入电贝斯",
                 "要有旋律", "有旋律", "有清晰的主旋律"].contains($0)
            }
        let varyPlayers = rotatingBand || rotateVocalBand
        let variation = BandArrangement(varyPlayers ? index : 0)
        var hasDrivingRiff = false
        var bandPlayers = Set<MusicTrait>()
        if let bandColor {
            // A compound genre is part of the request. Let the planner
            // orchestrate it without first dictating a full hard-rock band.
            // Soft rock's usual dynamics are a default. A follow-up can
            // ask for a stronger performance without changing the genre.
            let style = bandColor == .soft && drive
                ? "Soft rock. Keep the melodic phrasing, with firm downbeats and a rising hook."
                : bandColor.description
            if openBand && bandColor != .blend && drum == nil && interpretation.excluded.isEmpty &&
                Self.representedBandEdit(direction) {
                let shape = BandArrangement(index)
                description.insert([style, shape.contour, shape.articulation, shape.reprise].joined(separator: " "), at: 0)
            } else {
                description.insert(style, at: withVoice ? 1 : 0)
            }
        } else if general {
            // Keep the genre without imposing a high-gain riff, double
            // kicks or a belted vocal. Let named parts keep their roles.
            let openings = band == .metal
                ? ["Metal ensemble. Use a measured, weighty pulse with clear stops between motifs.",
                   "Metal ensemble. Alternate short rhythmic figures with longer sustained notes.",
                   "Metal ensemble. Develop a recurring low-register motif over a steady beat.",
                   "Metal ensemble. Pair long upper notes with a low pulsing figure.",
                   "Metal ensemble. Build a motif from repeated low notes and a rising leap.",
                   "Metal ensemble. Alternate ringing chords with a measured descending line.",
                   "Metal ensemble. Let a clipped pickup resolve into a sustained chord."]
                : ["Rock ensemble. Let a clear rhythmic motif carry a steady groove.",
                   "Rock ensemble. Answer short chord figures with a single melodic line.",
                   "Rock ensemble. Develop a syncopated theme over an even pulse.",
                   "Rock ensemble. Shape a winding phrase around a held upper note.",
                   "Rock ensemble. Start each phrase with an octave leap and a long descent.",
                   "Rock ensemble. Alternate compact chord stabs with a sustained tune.",
                   "Rock ensemble. Use a short pickup and a longer answering phrase."]
            var sound = [openings[rotatingBand ? variation.figure : index % 3]]
            let closed = parts.contains { MusicTrait.isSolo($0) || $0.hasPrefix("只用") || $0.hasPrefix("只留") }
            if !closed && !sections {
                if lead == nil, roleBacking == nil, !interpretation.excluded.contains(.guitar),
                   !mentions("木吉他","原声吉他","不要电吉他","acousticguitar") {
                    bandPlayers.insert(.guitar)
                    sound.append(band == .metal ? "Electric guitar balances ringing notes with muted accents." :
                        "Electric guitar phrases alternate with open chords.")
                }
                if !interpretation.excluded.contains(.bass) {
                    bandPlayers.insert(.bass)
                    sound.append(variation.bass(measured: false, moderate: true))
                }
                if drum == nil, !interpretation.excluded.contains(.drums), !restrained {
                    sound.append(variation.drums(heavy: false, measured: false, moderate: true))
                }
            }
            sound.append(variation.development(heavy: band == .metal, measured: false, moderate: true))
            description.insert(sound.joined(separator: " "), at: withVoice ? 1 : 0)
        } else if let band {
            let omissions = interpretation.excluded
            let closed = parts.contains(where: { MusicTrait.isSolo($0) || $0.hasPrefix("只用") || $0.hasPrefix("只留") })
            let heavy = band == .metal
            var sound = [contained ? (heavy ? "Melodic heavy metal with restrained dynamics." :
                "Melodic rock with restrained dynamics.") : (heavy ? "Heavy metal." : "High-energy hard rock.")]
            // Changing only the singer in one passage must not turn a
            // full-band request into a genre label with no instrumentation.
            // Keep the planner free for any unknown cue or local part.
            let castingOnly = sections && withVoice && alternatingSingers && direction.piano == nil &&
                direction.excluded == .init() && requestedParts.allSatisfy { part in
                    if Self.vocalCues.contains(part) || Direction.DrumPart.parse(part) != nil ||
                       Self.representedBandCue(part, singing: true, voice: requestedVoice) { return true }
                    guard let cue = Direction.SectionCue(part), cue.namedSinger || cue.language != nil else { return false }
                    return Self.sectionVoiceOnly.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil
                }
            if !closed && (!sections || castingOnly) {
                if !omissions.contains(.guitar) && !mentions("木吉他","原声吉他","acousticguitar","不要电吉他","不要失真") {
                    bandPlayers.insert(.guitar)
                    let riffs = heavy
                        ? ["Low-tuned distorted electric guitars hammer a palm-muted galloping riff.",
                           "High-gain electric guitars play a syncopated low chug with sharp stops.",
                           "Distorted electric guitars alternate tight downpicked riffs and soaring twin harmonies.",
                           "High-gain electric guitars strike a low pedal riff under a climbing octave line.",
                           "Twin electric guitars play a descending harmony riff against hard muted accents.",
                           "Distorted electric guitars alternate tremolo-picked runs and abrupt chord stabs.",
                           "Low electric guitars drive a repeating riff of wide leaps and ringing chords."]
                        : ["Distorted electric guitar opens with a driving power-chord riff.",
                           "Crunchy overdriven electric guitars trade short syncopated riffs.",
                           "A gritty electric guitar riff bursts into wide ringing power chords.",
                           "Overdriven electric guitar plays short octave calls with clipped chord replies.",
                           "Crunchy electric guitar sustains a bent note above a repeated chord riff.",
                           "Distorted electric guitars weave two interlocking single-note riffs.",
                           "Overdriven electric guitar drives a low sliding riff into long ringing chords."]
                    if contained {
                        let lighter = heavy
                            ? ["Low-tuned electric guitar plays a measured, palm-muted riff with rests between notes.",
                               "Sustained electric guitar harmonies answer short, low distorted chords.",
                               "Muted electric guitar moves in low, evenly spaced steps.",
                               "Low electric guitar harmonics ring between short, damped chords.",
                               "Twin electric guitars carry parallel lines in a measured register.",
                               "Low electric guitar sustains a bent note over sparse chord changes.",
                               "Lightly driven electric guitar alternates low slides with a held high note."]
                            : ["Lightly overdriven electric guitar plays a spacious riff with clear ringing notes.",
                               "Clean electric guitar phrases alternate with short low-gain chords.",
                               "Lightly driven electric guitar plays a descending line with long rests.",
                               "Clean electric guitar arpeggios outline a rising chord sequence.",
                               "Overdriven electric guitar sustains a rounded tone with subtle bends.",
                               "Clean electric guitars exchange a pair of measured single-note figures.",
                               "Muted electric guitar slides between low chords and open intervals."]
                        sound.append(lighter[varyPlayers ? variation.figure : index % 2])
                    } else {
                        hasDrivingRiff = true
                        if rotateVocalBand && !heavy && variation.figure == 0 {
                            sound.append("Distorted electric guitar punches out power chords between sung lines.")
                        } else {
                            sound.append(riffs[varyPlayers ? variation.figure : index % 3])
                        }
                    }
                }
                if rotatingBand && omissions.contains(.guitar) {
                    sound.append(variation.contour)
                }
                if !omissions.contains(.bass) {
                    bandPlayers.insert(.bass)
                    sound.append(variation.bass(measured: contained, moderate: false))
                }
                if drum == nil, !omissions.contains(.drums), !restrained {
                    sound.append(variation.drums(heavy: heavy, measured: contained, moderate: false))
                }
            }
            if rotateVocalBand {
                sound.append(variation.vocalHook)
            } else if !sections {
                sound.append(variation.development(heavy: heavy, measured: contained, moderate: false))
            }
            description.insert(sound.joined(separator: " "), at: withVoice ? 1 : 0)
        }
        // The full band templates and default soft rock already describe
        // restraint. Other subgenres otherwise lose an explicit reduction.
        if contained, band == nil || (bandColor != nil && bandColor != .soft) {
            description.append("Reduce the overall intensity. Use restrained attacks, clear space between parts and a steady pulse.")
        }
        if drive {
            description.append("Intensify the energy with a driving pulse, forceful rhythmic accents and an explosive dynamic lift.")
        }
        if parts.contains(Direction.smoothMix) {
            description.append("Keep the rhythmic impact in the low mids. Leave air between parts, with rounded transients and smooth treble, free of harsh peaks.")
        }
        // A rejection of the last take can otherwise disable the entire
        // local band plan. Only these exact corrections have a matching
        // template. Keep compound styles, section edits and free text open.
        let firmBand = band != nil && bandColor == nil && !general && !sections && !contained
        let bandCorrections = firmBand ? Set(parts).intersection(["不要民谣", "不要轻音乐"]) : []
        if bandCorrections.contains("不要民谣") {
            description.append("Shape every phrase around the band's riff. No folk styling.")
        }
        if bandCorrections.contains("不要轻音乐") {
            description.append("Keep the full band up front with a weighty, sharply defined pulse throughout.")
        }
        if let drum { description.append(drum.performance) }
        switch direction.vocalOpening {
        case .noIntro, .singFirst:
            let startsSung = withVoice && (arrangement.isEmpty || arrangement.first?.voice != nil)
            description.append(direction.isHumming ? "Start humming on beat one." : startsSung ? "Sing the opening line immediately on the first beat." :
                                            "Start directly with the main melody on beat one.")
        case .instrumentalIntro:
            description.append("Begin with an instrumental intro before the first verse.")
        case nil: break
        }
        if !changes.isEmpty {
            // Keep instrumental lyrics empty. Describe the same positive
            // part assignment for both the instrumental and vocal planner.
            description += arrangement.compactMap { passage in
                guard !passage.players.isEmpty else { return nil }
                return passage.id.rawValue + ": " + passage.players.joined(separator: " and ") + "."
            }
            if let roleBackingCue, backing == nil, let roleBacking, let part = InstrumentPart(roleBacking),
               !changes.contains(where: { $0.source == part }) {
                description.append(roleBackingCue)
            }
        }
        if let backing, !varyingPiano {
            // Both parts should enter early and occupy separate registers.
            // State the instrument and its attack before stylistic details.
            switch backing {
            case .light:
                description.append("Acoustic piano accompanies with a single soft, low chord at the start of each phrase. Let it decay under the melody.")
            case .regular:
                description.append("Acoustic piano accompanies from the first bar. Play one warm, clearly audible lower piano chord on each downbeat, with a soft hammer attack and natural decay beneath the melody.")
            case .full:
                description.append("Acoustic piano accompanies from the first beat with fuller, distinctly audible lower chords. Sustain the harmony through each bar, keeping the melody in front.")
            }
        }
        let solo = parts.contains { !Direction.hasSections($0) && MusicTrait.isSolo($0) }
        // A lone accompanist has a role even when nobody named a lead.
        // Leave the rest of the ensemble and the vocal choice open.
        if !sections, !solo, let role = InstrumentPart.Role(direction) {
            if role.lead && withVoice {
                description.append("Let the \(role.part.label.lowercased()) play the instrumental lead between sung lines, leaving the voice clear.")
            } else if !role.lead, lead == nil, backing == nil, let roleBackingCue {
                description.append(roleBackingCue)
            }
        }
        if !solo, (backing == nil && !(duet && guitarBacking)) || varyingPiano, let level = direction.backingLevel {
            description.append(level == .soft
                ? "Keep the accompaniment very quiet and sparse. Use gentle attacks and leave room for the melody."
                : "Bring the accompaniment forward with fuller, clearly audible harmonies. Keep it below the lead.")
        }
        if let level = direction.leadLevel {
            description.append(level == .soft
                ? "Play the lead melody gently with rounded, quiet attacks. Keep it distinct."
                : "Bring the main melody clearly to the foreground with a strong, distinct attack.")
        }
        let captionRequest = requestedParts.filter { part in
            // Do not restate a bare global singer across a local change.
            // The passage plan above has already applied that default.
            if localCasting, ["男声", "女声", "女声演唱", "男声演唱", "不要男声", "不要女声"].contains(part) { return false }
            if !changes.isEmpty {
                if Direction.SectionReplacement(part) != nil { return false }
                // Do not also describe the old lead or solo as unchanging.
                if changes.contains(where: { change in
                    let player = change.source.rawValue
                    return part == player + (change.role ?? "") || part == "只听" + player ||
                        part == player + "独奏"
                }) { return false }
            }
            return !duet || !Self.excludedBacking.contains(part.lowercased())
        }.joined(separator: "，")
        let requestPosition = description.count
        if melodic {
            description.append("One clear, hummable main melody.")
        }
        if restrained {
            description.append(solo ? "Keep an even, unhurried pulse throughout the solo." : backing == nil && !guitarBacking
                ? "Keep the pulse unobtrusive. Hold the supporting parts behind the lead, answering only in its rests."
                : "Keep the pulse unobtrusive. Anchor the harmony with simple, steady chord changes.")
        }
        // Only choose a palette when the user has left the instruments open.
        // Even an excluded or unfamiliar instrument may have no positive tag.
        let ensemble = sections || withVoice || direction.piano != nil || request.isEmpty
            ? nil : Self.openEnsemble(parts, traits: traits, index: index, drive: drive)
        switch varyingPiano ? nil : direction.piano {
        case .more where direction.pianoTouch == .soft || direction.leadLevel == .soft:
            description.append("Give the piano melody a soft touch, quiet dynamics and gentle attacks. Keep every phrase audible.")
        case .more where direction.pianoTouch == .firm:
            description.append("Play the piano melody with a firmer touch, full resonance and distinct attacks.")
        case .more where pianoSolo:
            description.append("Natural piano resonance, a single close recording of the solo performance.")
        case .more where contained:
            description.append("Use clear, measured piano phrases with a rounded attack.")
        case .more where band != nil:
            description.append("Percussive piano attacks and strong accented octaves carry the hook.")
        case .more where openingPlan != nil && plannedBacking == [.piano]:
            description.append(traits.contains(.jazz)
                ? "Acoustic piano supports the singer with soft jazz voicings and short answers between vocal phrases."
                : "Acoustic piano supports the singer with quiet chords and brief fills between vocal phrases.")
        case .more:
            description.append(melodic || restrained ? "Prominent acoustic piano carries the melody." :
                "Prominent acoustic piano, " + Self.pianoParts[index % Self.pianoParts.count])
        case .less where backing != nil:
            break
        case .less:
            let lead = request.isEmpty || (traits == [.instrumental] && !mentions("吉他", "吉它", "guitar"))
                ? "Guitar-led arrangement with " : "Include "
            description.append(lead + "just a few distant piano notes in the background.")
        case .off:
            description.append(request.isEmpty ? "Acoustic strings and guitar only, no piano or keyboards."
                               : "Respect the requested instrumentation, no piano.")
        case nil:
            if let ensemble {
                description.append(ensemble)
            } else if request.isEmpty && direction.vocalLanguage == nil && openingPlan == nil && !drive && !contained {
                description.append(Self.arrangements[index % Self.arrangements.count] + ".")
            }
        }
        // The requested pulse can stay slow while the performance gets
        // stronger. Never let the default phrasing reverse a dynamics edit.
        switch direction.feel {
        case .calm where band != nil || drive:
            description.append("Keep the slower tempo deliberate and steady.")
        case .brisk where contained:
            description.append("Keep the quick pulse even, with light articulation.")
        case .calm: description.append("Quiet dynamics, gentle phrasing and space between notes.")
        case .brisk where band != nil || drive: description.append("Keep the pulse driving and energetic.")
        case .brisk: description.append("Bright and buoyant, with a light, even pulse.")
        case nil:
            if !drive && index == 1 && request.isEmpty && bpm <= 72 {
                description.append("Calm and unhurried, with plenty of space between phrases.")
            }
        }
        let timing = ["\(bpm) BPM", direction.renderedMeter ?? "4/4", direction.renderedKey].compactMap { $0 }
        description.append(timing.joined(separator: ", ") + ".")
        if !sections && band == nil && !drive && !contained {
            if melodic || restrained {
                description.append(Self.melodicForms[index % Self.melodicForms.count])
            } else {
                let form = Self.forms[index % Self.forms.count]
                description.append(withVoice && direction.vocalForm.chorus == .once
                    ? form.replacingOccurrences(of: "refrain played twice", with: "single refrain") : form)
            }
            // A fixed tempo, solo or pair still leaves room for phrasing.
            // Don't fill a closed arrangement with an extra player.
            // Time, key, sampler and scope are not arrangement choices.
            // Editing them must not add or rotate a harmony instruction.
            let arranged = !request.isEmpty || direction.piano != nil || direction.feel != nil ||
                direction.vocalLanguage != nil || direction.vocalOpening != nil
            if arranged,
               ensemble == nil || traits.contains(.jazz) || traits.contains(.folk) {
                // Keep the alternate phrasing of a freely orchestrated
                // automatic instrumental. Fixed roles and sung phrases should
                // survive the transition from profile to an explicit edit.
                let fromProfile = personalization != nil && self.direction.request.isEmpty &&
                    self.direction.feel == nil && self.direction.piano == nil
                let offset = fromProfile && !withVoice && lead == nil && backing == nil && roleBacking == nil ? 1 : 0
                description.append(Self.phrasing[(index % Self.phrasing.count + offset) % Self.phrasing.count])
            }
            if !direction.fullEnding { description.append("Resolved ending with a short natural decay.") }
        }
        if band != nil, !sections, !direction.fullEnding, direction.vocalForm.outro != .omit {
            description.append(contained || general ? "Resolve cleanly and let the last chord ring." :
                "Finish with a decisive final accent and a short decay.")
        }
        // Reconstructed instrumentals can name the players already written
        // into the riff and bass lines. Only those exact cues are represented.
        // A requested role, tone or any other clause still needs the planner.
        let allowExtraCues = !withVoice && direction.ace.sampling["plan"] == nil
        var playerCues = Set(bandPlayers.map(\.cue))
        if bandPlayers.contains(.guitar) { playerCues.insert("加入电吉他") }
        if bandPlayers.contains(.bass) { playerCues.insert("加入电贝斯") }
        let namesPlayers = requestedParts.contains(where: playerCues.contains)
        let completeBand = band != nil && direction.request.count <= 300 && bandColor == nil && localVocalPlan && !sections && sheet == nil &&
            direction.excluded == .init() && direction.piano == nil &&
            requestedParts.allSatisfy { Self.representedBandCue($0, singing: withVoice, voice: requestedVoice) ||
                (allowExtraCues && (playerCues.contains($0) ||
                    (melodic && ["要有旋律","有旋律","有清晰的主旋律"].contains($0)))) ||
                Self.vocalCues.contains($0.lowercased()) ||
                Direction.DrumPart.parse($0) != nil || (drum == .steady && Direction.DrumPart.restraint($0)) ||
                $0 == Direction.smoothMix || bandCorrections.contains($0) }
        // Flash treats duration as a generation ceiling. Only reinforce
        // the ending when explicitly requested. Never pad or retime audio.
        if direction.fullEnding {
            let beats = direction.timesignature ?? 4
            let time = duration * bpm
            if !withVoice, !sections, (direction.renderedMeter ?? "4/4").hasSuffix("/4"),
               beats > 0, time.isMultiple(of: 60 * beats), time / (60 * beats) >= 2 {
                let bars = time / (60 * beats)
                description.append("A \(duration)-second performance in \(bars) bars. Carry the melody through bar \(bars - 1) and resolve in bar \(bars) with a short natural decay.")
            } else if completeBand, !withVoice, hasDrivingRiff, !melodic, direction.vocalForm.outro != .omit,
                      (direction.renderedMeter ?? "4/4").hasSuffix("/4"), beats > 0, time >= 120 * beats {
                // Fractional bar count: sustain the actual band figure instead
                // of rounding down or specifying an incorrect number of bars.
                description.append("Keep the riff moving through the last full bar. Finish with a decisive final accent and a short decay.")
            } else {
                description.append("Pace the performance across \(duration) seconds. Resolve the final phrase near the end with a short natural decay.")
            }
        }
        // The plan contains template sentences and validated musical values
        // only. Never interpolate a user clause into the plan override.
        // The queue learns the ensemble named in the caption. ACE can reverse
        // that lead or replace the instruments while planning. Keep the selected
        // rotating palette for *fully represented* instrumental requests only.
        // A style, an exclusion, a subject or any unrecognized clause still
        // needs the free-text planner and must never be silently dropped.
        let backingIsGuitar = ["吉他", "木吉他", "原声吉他", "guitar", "acoustic guitar"]
            .contains(roleBacking?.lowercased() ?? "")
        let lockedPair = requestedParts.count == parts.count && (guitarPiano ||
            (!withVoice && !sections && lead?.closed == true && roleBackingCue != nil && !backingIsGuitar))
        let selectedPalette = ensemble != nil && requestedParts.allSatisfy(Self.openOrchestration.contains)
        // Only lock an exact instrumental handoff when every player and
        // passage is expressed above. Leave any extra request to the planner.
        let handoff = !withVoice && changes.count == 1 && changes.allSatisfy { change in
            guard change.role == "主奏", let roleBacking, roleBackingCue != nil,
                  let supporting = InstrumentPart(roleBacking), supporting != change.source,
                  supporting != change.target, backing == nil, direction.pianoTouch == nil,
                  direction.excluded == .init() else { return false }
            let required = Set([change.source.rawValue + "主奏", supporting.rawValue + "伴奏", change.text])
            return Set(requestedParts.filter { $0 != "纯音乐" }) == required
        }
        let pianoAndDrums = localVocalPlan && drum != nil && !withVoice && !sections &&
            (direction.piano == .more || parts.contains("钢琴主奏")) &&
            direction.piano != .off && direction.piano != .less &&
            direction.excluded == .init() && requestedParts.allSatisfy {
                ["纯音乐", "只要纯音乐", "钢琴主奏", "钢琴", "instrumental", "instrumental only"].contains($0.lowercased()) ||
                    Direction.DrumPart.parse($0) != nil || Direction.DrumPart.restraint($0)
            }
        let planCaption: String?
        var directBandPlan = false
        if direction.isHumming {
            planCaption = nil
        } else if completeBand {
            // Only template text is pinned. Unrepresented instruments, subjects
            // and section requests must still go through the free planner.
            if let singer = bandSinger, lyrics.hasPrefix("[Verse]\n") {
                planCaption = ([singer + " starts singing the first lyric on beat one."] + description.dropFirst()).joined(separator: " ")
            } else if direction.instrumentalRepair != nil, !withVoice, band == .rock,
                      bandPlayers.contains(.guitar), !namesPlayers, !melodic, !restrained,
                      direction.intensity == nil, drum == nil, interpretation.excluded.isEmpty {
                // Only assign the melody when this template already has
                // guitars and the listener hasn't assigned another lead.
                planCaption = description.map { $0 == instrumentalOpening ?
                    "Instrumental throughout. Electric guitars play every melodic phrase from the first downbeat to the final chord." : $0
                }.joined(separator: " ")
            } else {
                planCaption = withVoice ? nil : description.joined(separator: " ")
            }
            // Only this fully described instrumental plan can safely skip
            // the optional score when LIVE lacks stock. Never weaken a
            // requested melody or use a different locked plan as evidence.
            // Preserve the score for a fixed duration or an explicit ending.
            // The automatic shortage path may still use AB3 in either case.
            // A named part needs the score. The only exception is a
            // default player inferred from established listening choices.
            let automaticPlayers = direction.inferredBandPlayers && self.direction == Direction()
            directBandPlan = direction.automaticDuration && !withVoice && lyrics.isEmpty &&
                !melodic && !restrained && direction.intensity == nil && drum == nil &&
                interpretation.excluded.isEmpty && bandCorrections.isEmpty && (!namesPlayers || automaticPlayers)
        } else if pianoAndDrums, description.first == instrumentalOpening {
            // In the sparse instrumental setting, name the opening attack
            // instead of enumerating vocal sounds in the plan's first line.
            let piano = "Instrumental piano music. Start directly with a distinct acoustic piano attack. Keep the melody on the piano keys."
            planCaption = ([piano] + description.dropFirst()).joined(separator: " ")
        } else if let openingPlan {
            planCaption = ([openingPlan] + description.dropFirst()).joined(separator: " ")
        } else {
            planCaption = lockedPair || selectedPalette || handoff || pianoAndDrums ? description.joined(separator: " ") : nil
        }
        if !captionRequest.isEmpty { description.insert("音乐要求：\(captionRequest)。", at: requestPosition) }
        return FlashPrompt(caption: description.joined(separator: " "), lyrics: lyrics,
                           bpm: bpm, duration: duration, seed: seed, language: lyricCode,
                           planCaption: planCaption, plannedBacking: plannedBacking,
                           useScore: (melodic || band != nil) && !withVoice && !sections,
                           directBandPlan: directBandPlan)
    }

    private struct Passage {
        let id: Direction.Section
        var voice: MusicTrait?
        var language: Direction.VocalLanguage?
        var instruments = [String]()
        var players = [String]()

        var tag: String {
            var notes = [String]()
            switch voice {
            case .femaleVoice: notes.append("Female Vocal")
            case .maleVoice: notes.append("Male Vocal")
            case nil: notes.append("Instrumental")
            default: notes.append("Vocals")
            }
            if let language { notes.append(language.description) }
            return "[" + id.rawValue + " - " + (notes + instruments).joined(separator: ", ") + "]"
        }
    }

    // Resolve section-specific requests once for both the caption and lyrics.
    // Do not copy user wording into singable lines or into control tags.
    private static func sectionPlan(_ parts: [String], direction: Direction, global: MusicTrait?,
                                    avoided: Set<MusicTrait>, automatic: Bool) -> [Passage] {
        let cues = parts.compactMap { part in Direction.SectionCue(part).map { ($0, part) } }
        let substitutions = cues.compactMap { $0.0.replacement }
        guard !cues.isEmpty || direction.vocalOpening == .instrumentalIntro else { return [] }
        let localVoice = cues.contains { $0.0.sung }
        let onlyNamed = cues.contains { $0.0.exclusive } || (localVoice && global == nil)
        let normal = !onlyNamed && (global != nil || direction.vocalLanguage != nil || automatic)
        let instruments: [(MusicTrait, String)] = [(.piano, "Piano"), (.sparsePiano, "Piano Backing"),
            (.guitar, "Guitar"), (.strings, "Strings"), (.drums, "Drums"), (.bass, "Bass"), (.flute, "Flute")]
        return Direction.Section.allCases.compactMap { id in
            let instrumentalIntro = id == .intro && direction.vocalOpening == .instrumentalIntro
            if id == .intro, direction.vocalOpening != nil && !instrumentalIntro { return nil }
            let edits = cues.filter { $0.0.section == id }
            let main = id == .verse || id == .chorus
            guard main || instrumentalIntro || !edits.isEmpty else { return nil }
            var entry = Passage(id: id)
            var assigned = Set<InstrumentPart>()
            for change in substitutions where assigned.insert(change.source).inserted {
                let local = substitutions.last { $0.source == change.source && $0.section == id }
                let player = (local?.target ?? change.source).label
                let role = (local ?? change).role
                let job = role == "伴奏" ? " accompaniment" : role == "独奏" ? " solo" : role == "主奏" ? " lead" : ""
                entry.players.append(player + job)
                entry.instruments.append(player)
            }
            var requested: MusicTrait?
            var language: Direction.VocalLanguage?
            var forbidden = direction.excluded.languages
            var blocked = avoided
            for (cue, part) in edits {
                if cue.replacement != nil { continue }
                // A later timing cue ("only sing in the chorus") may sit
                // beside a named singer. Keep the casting in either order.
                if let singer = cue.voice, singer != .vocal || requested == nil {
                    requested = singer == .vocal && (global == .maleVoice || global == .femaleVoice)
                        ? global : singer
                    blocked.remove(singer)
                }
                blocked.formUnion(cue.rejectedSingers)
                if let chosen = cue.language {
                    forbidden.remove(chosen)
                    language = chosen
                }
                forbidden.formUnion(cue.excluded)
                let traits = cue.traits
                for (trait, name) in instruments where traits.contains(trait) {
                    let note = trait == .strings && part.contains("小提琴") ? "Violin" :
                        trait == .strings && part.contains("大提琴") ? "Cello" :
                        trait == .strings && part.contains("中提琴") ? "Viola" :
                        trait == .guitar && part.contains("电吉他") ? "Electric Guitar" : name
                    if !entry.instruments.contains(note) { entry.instruments.append(note) }
                }
            }
            let enters = id == .verse && direction.vocalOpening == .singFirst
            guard !instrumentalIntro, blocked.count < 2, requested != .instrumental,
                  requested != nil || language != nil || (main && normal) || enters else {
                return entry
            }
            let choices: [Direction.VocalLanguage?] = [language, direction.vocalLanguage, .mandarin, .english, .cantonese]
            if let allowed = choices.compactMap({ $0 }).first(where: { !forbidden.contains($0) }) {
                entry.voice = blocked.contains(.maleVoice) ? .femaleVoice :
                    blocked.contains(.femaleVoice) ? .maleVoice : requested ?? global ?? .vocal
                entry.language = allowed
            }
            return entry
        }
    }

    private static func sectionText(_ passages: [Passage], request: String, take: Int, index: Int,
                                    duration: Int) -> String {
        var rendered = [String]()
        let onlyOneVocal = passages.filter { $0.voice != nil }.count == 1
        for passage in passages {
            rendered.append(passage.tag)
            guard let language = passage.language else { continue }
            // Keep the theme-bearing verse when there is only one sung passage.
            let chorus = passage.id == .chorus && !onlyOneVocal
            let offset = passage.id == .verse || chorus ? 0 : rendered.count
            let words = songText(request: request, language: language, take: take + offset, index: index)
            var lines = chorus ? words.chorus : words.first
            // In a sufficiently long single sung passage the matching reply
            // can fit too. Never insert another singer or a new section tag.
            if onlyOneVocal, duration >= max(50, 25 * passages.count) {
                lines += "\n" + words.chorus
            }
            rendered.append(lines)
        }
        return rendered.joined(separator: "\n")
    }

    // Keep a small typed style on recordings. Do not persist the prompt
    // or derive an arrangement by guessing from a title.
    // A submitted generic request is a competing choice. A legacy rock
    // tag alone is silent about the specific style.
    // Keep musical decisions on the take's arrangement index. Retries and
    // revisions of the same take must not roll a new groove or song form.
    private struct BandArrangement {
        let figure: Int
        let groove: Int
        let form: Int
        init(_ index: Int) {
            // 7 shapes, 4 matched rhythm sections and 5 theme treatments.
            // Offset the form so every fifth (exploratory) pick doesn't
            // always remove the same treatment from the regular programme.
            figure = index % 7
            groove = index % 4
            form = (index % 5 + groove) % 5
        }

        // A subgenre can carry the hook without prescribing its players.
        // Likewise an omitted guitar must never be replaced by a guitar riff.
        var contour: String {
            switch figure {
            case 1: return "Shape the theme as a rising line with a held last note."
            case 2: return "Answer a repeated pitch with a long falling line."
            case 3: return "Outline an octave and fill the space between its endpoints."
            case 4: return "Turn a short pickup into a sequence of widening intervals."
            case 5: return "Balance a sustained pitch against a moving inner line."
            case 6: return "Introduce a compact arch and invert it in the answering phrase."
            default: return "Develop the theme around two neighboring notes and a leap."
            }
        }

        var articulation: String {
            switch groove {
            case 1: return "Group the notes in pairs with a breath at each phrase end."
            case 2: return "Alternate detached attacks and long ringing tones."
            case 3: return "Place short answers just ahead of the next downbeat."
            default: return "Link the phrases in one smooth line over a regular pulse."
            }
        }

        var reprise: String {
            switch form {
            case 1: return "Let the answer become the next main theme."
            case 2: return "Reharmonize the motif on its return."
            case 3: return "Return to the main theme in a contrasting register."
            case 4: return "Reduce the theme to a single figure before restoring the full phrase."
            default: return "Build toward one clear statement of the opening idea."
            }
        }

        func bass(measured: Bool, moderate: Bool) -> String {
            switch groove {
            case 1: return measured || moderate
                ? "Electric bass moves by step into each chord, holding the landing note."
                : "Electric bass climbs in octaves into each downbeat, then leaves a gap."
            case 2: return measured || moderate
                ? "Electric bass holds a low pedal, moving only at the phrase endings."
                : "Electric bass drives a repeated low pedal with short offbeat answers."
            case 3: return measured || moderate
                ? "Electric bass echoes the last two notes of each phrase at an even level."
                : "Electric bass answers each short phrase with a descending run."
            default: return moderate ? "Electric bass holds a steady line." : measured
                ? "Even electric bass holds long notes under the melody."
                : "Punchy electric bass locks tightly to the riff."
            }
        }

        func drums(heavy: Bool, measured: Bool, moderate: Bool) -> String {
            if measured || moderate {
                switch groove {
                case 1: return "Live drums mark the downbeat with a soft kick and a closed hi-hat pulse."
                case 2: return "Live drums keep an even rim-click pattern with sparse ride taps."
                case 3: return "Live drums alternate a low tom pulse with short rests at phrase endings."
                default: return moderate ? "Live drums keep a clear backbeat with short fills."
                    : "A restrained live drum kit keeps a simple backbeat with sparse fills."
                }
            }
            switch groove {
            case 1: return heavy
                ? "Live drums build double-kick bursts into a sharp snare accent, then cut together."
                : "Live drums punch the downbeat and leave air after the snare, with tight hi-hat pickups."
            case 2: return heavy
                ? "Live drums drive a relentless kick pattern under offbeat cymbal hits and a hard snare."
                : "Live drums ride a steady kick pulse, with crisp offbeat snare accents and a ringing ride."
            case 3: return heavy
                ? "Live drums trade rolling floor toms for precise double-kick runs at each turnaround."
                : "Live drums push with rolling toms and a cracking snare, leaving space for the answering run."
            default: return heavy
                ? "Thunderous live drums with precise double-kick bursts, cracking snare and cymbal accents."
                : "Driving live drum kit, hard snare backbeat, punchy kick and open crash cymbals."
            }
        }

        // A sung hook leaves the first beat to the voice. Avoid prescribing
        // an instrumental breakdown inside a short verse and chorus.
        var vocalHook: String {
            switch form {
            case 1: return "Let the singer climb in short steps. Answer the held chorus note with the riff."
            case 2: return "Sing a narrow verse melody, then open the chorus with a rising fifth over a new chord."
            case 3: return "Shape the vocal hook as a long descending line. The band cuts off together at the breath."
            case 4: return "Repeat a short sung phrase over moving chords. Lift the last syllable on its return."
            default: return "Sing the verse in short rhythmic bursts. Stretch the first chorus phrase across the beat."
            }
        }

        func development(heavy: Bool, measured: Bool, moderate: Bool) -> String {
            let arc: String
            switch form {
            case 1: arc = "Trade a short rising question with a descending answer. Bring them together in the reprise."
            case 2: arc = "State the hook over one chord. Change the harmony beneath the same hook on its return."
            case 3: arc = "Start with a low theme. Open into a higher register, then return to its original range."
            case 4: arc = "Break the opening motif into short fragments. Reassemble it as one continuous phrase."
            default:
                if moderate { return "Keep dynamics moderate and leave room between phrases." }
                if measured { return "Leave room between phrases. Let the hook grow through harmony at a steady level." }
                return heavy ? "A crushing half-time breakdown sets up a final full-force return."
                    : "Build from a tight verse groove to a big, anthemic chorus hook."
            }
            if moderate { return arc + " Keep dynamics moderate and leave room between phrases." }
            if measured { return arc + " Keep the level steady and leave space between phrases." }
            return arc
        }
    }

    struct BandStyle: Codable, Hashable, Sendable {
        // Missing on old rows. Never reconstruct performance from a genre,
        // tempo, volume or a later request for a different recording.
        enum Performance: String, Codable, Sendable {
            case standard, contained, pushed
            init(_ value: Direction.Intensity?) {
                switch value {
                case .contained: self = .contained
                case .pushed: self = .pushed
                case nil: self = .standard
                }
            }
            var intensity: Direction.Intensity? {
                switch self {
                case .standard: return nil
                case .contained: return .contained
                case .pushed: return .pushed
                }
            }
        }

        let family: MusicTrait
        let color: BandColor?
        let performance: Performance?
        var intensity: Direction.Intensity? { performance?.intensity }
        var label: String {
            let name = color?.rawValue ?? family.title
            return name + (intensity == .contained ? " · 力度收敛" : intensity == .pushed ? " · 力度增强" : "")
        }

        init?(family: MusicTrait?, color: BandColor?, performance: Performance? = nil) {
            guard let parent = family ?? color?.family, parent == .rock || parent == .metal,
                  color != .blend, color == nil || color?.family == parent else { return nil }
            self.family = parent
            self.color = color
            self.performance = performance
        }

        func matches(_ tags: Set<MusicTrait>) -> Bool {
            guard tags.contains(family), family == .rock || family == .metal,
                  color == nil || (color != .blend && color?.family == family) else { return false }
            return !tags.contains { $0.group == "style" && $0 != family && $0 != color?.companion }
        }
    }

    enum BandColor: String, Codable, Sendable, CaseIterable {
        case soft = "软摇滚", folk = "民谣摇滚", jazz = "爵士摇滚", pop = "流行摇滚"
        case indie = "独立摇滚", classical = "古典与重金属融合", blend = "混合曲风"
        var family: MusicTrait { self == .classical ? .metal : .rock }
        var companion: MusicTrait? {
            switch self {
            case .folk: return .folk
            case .jazz: return .jazz
            case .classical: return .classical
            default: return nil
            }
        }

        // Match a whole rejected subgenre, including a saved instruction
        // replayed in the caption. A title or a local passage is not a veto.
        private static let variantName =
            #"(软摇滚|轻摇滚|轻柔的?摇滚|柔和的?摇滚|民谣摇滚|爵士摇滚|流行摇滚|独立摇滚|古典与重金属融合|重金属和古典融合|(?:soft|folk|jazz|pop|indie)[ -]?rock)(?:风格|音乐)?"#
        private static let rejection = try! NSRegularExpression(pattern:
            #"^(?:音乐要求[：:]\s*)?(?:(?:(?:请|麻烦)?(?:以后|今后)?我?(?:不要|别|不想要?|不喜欢|不听|避免|去掉|取消)(?:再)?(?:播放|放|播|听|来)?"# +
            #"|(?:please\s+)?(?:no|avoid|without|not|(?:i\s+)?(?:don['’]t|do\s+not)\s+(?:like|want|play|listen\s+to|enjoy|prefer))\s+)\s*"# +
            variantName + "|" + variantName + #"\s*(?:不要|不想听|不听|别放|去掉))(?:了)?(?:吧|啊|呀)?$"#)
        static func veto(_ clause: String) -> Self? {
            guard clause.contains("摇滚") || clause.contains("重金属") ||
                clause.localizedCaseInsensitiveContains("rock") else { return nil }
            let line = clause.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if line == "不要太软的摇滚" { return .soft }
            guard let match = rejection.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            let index = match.range(at: 1).location == NSNotFound ? 2 : 1
            let style = (line as NSString).substring(with: match.range(at: index))
            if style.contains("古典") { return .classical }
            if style.hasPrefix("民谣") || style.hasPrefix("folk") { return .folk }
            if style.hasPrefix("爵士") || style.hasPrefix("jazz") { return .jazz }
            if style.hasPrefix("独立") || style.hasPrefix("indie") { return .indie }
            if style.hasPrefix("流行") || style.hasPrefix("pop") { return .pop }
            return .soft
        }
        private static let separators = CharacterSet(charactersIn: "，。；！？,;.!?\n")
        static func vetoes(in request: String) -> Set<Self> {
            Set(MusicTrait.globalClauses(in: request).components(separatedBy: separators).compactMap(veto))
        }
        static func positiveLine(_ global: String) -> String {
            global.components(separatedBy: separators).filter { veto($0) == nil }
                .joined().lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        }
        var description: String {
            switch self {
            case .soft: return "Soft rock. Keep the phrasing melodic and the dynamics restrained."
            case .folk: return "Folk rock. Balance a storytelling melody with a steady rock pulse."
            case .jazz: return "Jazz rock. Syncopated phrasing with shifting harmonies over a rock groove."
            case .pop: return "Pop rock. A concise singable hook over a crisp rock pulse."
            case .indie: return "Indie rock. A distinctive repeating motif and an organic band feel."
            case .classical: return "Symphonic metal. A heavy metal pulse with classical thematic development."
            case .blend: return "Blend the requested styles, keeping both clearly audible."
            }
        }
    }

    static func namedBandColor(in request: String) -> BandColor? {
        guard Direction.requestsBand(request) else { return nil }
        let global = MusicTrait.globalClauses(in: request)
        let traits = MusicTrait.fromNote(global)
        guard let band = MusicTrait.band(in: traits) else { return nil }
        let line = BandColor.positiveLine(global)
        guard let value = bandColor(band, in: line, traits: traits), value != .blend else { return nil }
        // "I like rock and jazz" does not imply jazz rock.
        switch value {
        case .folk where !["民谣摇滚", "folkrock", "融合"].contains(where: line.contains): return nil
        case .jazz where !["爵士摇滚", "jazzrock", "融合"].contains(where: line.contains): return nil
        case .classical where !line.contains("融合"): return nil
        default: return value
        }
    }

    private static func bandColor(_ band: MusicTrait, in text: String, traits: Set<MusicTrait>) -> BandColor? {
        if band == .rock {
            if traits.contains(.folk) { return .folk }
            if traits.contains(.jazz) { return .jazz }
            if ["轻摇滚","轻柔摇滚","软摇滚","柔和摇滚","柔和的摇滚","轻柔的摇滚","softrock"].contains(where: text.contains) { return .soft }
            if text.contains("流行摇滚") || text.contains("poprock") { return .pop }
            if text.contains("独立摇滚") || text.contains("indierock") { return .indie }
        }
        if band == .metal && traits.contains(.classical) { return .classical }
        return traits.contains(where: { $0.group == "style" && $0 != band }) ? .blend : nil
    }

    // Consume a whole short command, never just a genre substring. Unknown
    // timbres, subjects, negations and passage instructions stay unpinned.
    private static let bandVoice = #"(?:纯音乐|纯器乐|纯伴奏|无人声|不要人声|不要唱歌|别唱歌|不唱歌|男声|女声|instrumental(?: only)?|no vocals?|(?:male|female) vocals?)"#
    private static let shortBand = try! NSRegularExpression(pattern:
        #"^(?:(?:麻烦|请)(?:你)?\s*)?(?:(?:帮我|给我|我想|我要)?(?:来|放|生成|出|做|听|换成|改成|来听|想听|切换到)?(?:一首|一段|一曲|一些|一点|点|首|段)?|(?:please )?(?:play|give me|make|generate|switch to)(?: some| a)? )\s*"# +
        "(" + bandVoice + #")?\s*(?:硬摇滚|摇滚|重金属|金属乐|hard[ -]rock|rock|heavy[ -]metal|metal)(?:音乐|乐|风格|一点|一些)?\s*("# +
        bandVoice + #")?(?:吧|谢谢)?$"#)

    private static func representedBandCue(_ input: String, singing: Bool, voice: MusicTrait?) -> Bool {
        let part = input.lowercased().trimmingCharacters(in: .whitespaces)
        func matchesVoice(_ cue: String) -> Bool {
            switch cue {
            case "女声","female vocal","female vocals": return singing && voice == .femaleVoice
            case "男声","male vocal","male vocals": return singing && voice == .maleVoice
            default: return !singing && voice == .instrumental
            }
        }
        if let match = shortBand.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) {
            let voices = [1, 2].compactMap { Range(match.range(at: $0), in: part).map { String(part[$0]) } }
            return voices.count <= 1 && voices.allSatisfy(matchesVoice)
        }
        if ["换男声", "换成男声", "换女声", "换成女声"].contains(part) {
            return matchesVoice(String(part.suffix(2)))
        }
        return ["纯音乐","纯器乐","纯伴奏","无人声","不要人声","不要唱歌","别唱歌","不唱歌",
                "instrumental","instrumental only","no vocal","no vocals"].contains(part) && matchesVoice(part)
    }
    private static let sectionVoiceOnly = try! NSRegularExpression(pattern:
        #"^(?:前奏|主歌|副歌|桥段|间奏|尾奏)(?:换成|改成|改为|用)?(?:英语|英文|普通话|国语|中文|粤语|广东话)?(?:[男女]声(?:演唱)?)?$"#)
    private static let vocalCues: Set<String> = [
        "", "女声演唱", "男声演唱", "人声演唱", "加入人声演唱", "女声", "男声", "人声",
        "female vocal", "male vocal", "female vocals", "male vocals", "vocals",
        "主旋律清晰", "有清楚的主旋律", "伴奏节奏克制", "节奏克制"
    ]

    // A full-band auto take can reconstruct these generic players from its
    // submitted tags. Neither cue specifies a tone, solo or named role.
    static func bandPlayers(_ request: String) -> Set<MusicTrait> {
        let cues = Set(MusicInstruction.clauses(request, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) })
        return Set([MusicTrait.guitar, .bass].filter { cues.contains($0.cue) })
    }

    // The catalog stores genre and controls, but cannot prove that a take
    // has a specific guitar tone, passage, lyric or subject. Use the same
    // eligibility boundary for memory, disk and cached history.
    static func verifiableBandEdit(_ direction: Direction) -> Bool {
        direction.ace.seed == nil && representedBandEdit(direction)
    }

    // A seed constrains generation and prevents cache substitution, but
    // choosing it must not change the musical request for this take.
    private static func representedBandEdit(_ direction: Direction) -> Bool {
        guard !Direction.hasSections(direction.request), direction.lyricSheet == nil else { return false }
        let voice = Direction.voice(in: MusicTrait.learnable(from: direction.request))
        return MusicInstruction.clauses(direction.request, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n")).allSatisfy { raw in
            let clause = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if BandColor.veto(clause) != nil || Direction.DrumPart.parse(clause) != nil { return true }
            if clause == MusicTrait.guitar.cue || clause == MusicTrait.bass.cue { return true }
            if ["女声", "男声", "人声", "女声演唱", "男声演唱", "人声演唱", "female vocal", "male vocal"].contains(clause) {
                return voice != nil
            }
            var normalized = clause
            if let color = namedBandColor(in: clause) {
                normalized = clause.replacingOccurrences(of: color.rawValue, with: color.family.title)
                if normalized == clause {
                    normalized = clause.replacingOccurrences(
                        of: #"重金属和古典融合|轻柔?的?摇滚|柔和的?摇滚|(?:soft|folk|jazz|pop|indie)[ -]?rock"#,
                        with: color.family.title, options: .regularExpression)
                }
            }
            return representedBandCue(normalized, singing: voice != .instrumental, voice: voice)
        }
    }

    private static let vocalBeds: [(cue: String, parts: Set<InstrumentPart>)] = [
        ("sparse, steady acoustic chords", []),
        ("quiet fingerpicked nylon guitar", [.guitar]),
        ("a warm felt piano", [.piano]),
        ("soft electric piano and a mellow bass", [.piano, .bass]),
        ("a small acoustic trio with a brushed pulse", []),
        ("plucked cello and airy acoustic guitar", [.cello, .guitar]),
        ("delicate broken piano chords", [.piano]),
        ("gentle guitar strums and muted bass", [.guitar, .bass]),
        ("sustained string harmonies", [.strings])
    ]

    private static let openOrchestration: Set<String> = [
        "有旋律的轻音乐", "有旋律的音乐", "轻音乐", "纯音乐", "纯器乐",
        "有清楚的主旋律", "主旋律清晰", "伴奏节奏克制", "乐器可以丰富但别抢拍",
        "乐器可以丰富", "别抢拍", "不要抢拍", "旋律优美", "节奏克制"
    ]

    // Only whole, recognized positive clauses are open to orchestration.
    // Unknown words can name an instrument, a role or an omission.
    private static func openEnsemble(_ parts: [String], traits: Set<MusicTrait>, index: Int, drive: Bool) -> String? {
        let clauses = parts.map { part in
            part.replacingOccurrences(of: #"^(?:舒缓|轻快|轻柔|安静|柔和|放松)(?:的)?"#,
                                      with: "", options: .regularExpression)
        }
        guard clauses.allSatisfy({ $0.isEmpty || openOrchestration.contains($0) ||
            ["爵士", "爵士风格", "爵士纯音乐", "民谣", "民谣风格", "民谣纯音乐"].contains($0) }) else { return nil }
        let jazz = traits.contains(.jazz)
        let folk = traits.contains(.folk)
        guard !(jazz && folk) else { return nil }
        if jazz || folk {
            // A forceful folk or jazz take can keep its style. Avoid
            // pairing the stronger attack with an automatic gentle backing.
            if drive {
                let choices = jazz ? drivenJazz : drivenFolk
                return choices[index % choices.count]
            }
            let choices = jazz ? jazzEnsembles : folkEnsembles
            return choices[index % choices.count]
        }
        guard traits.contains(.instrumental) || traits.contains(.melodic) || traits.contains(.restrainedRhythm)
              || clauses.contains("轻音乐") else { return nil }
        return melodicEnsembles[index % melodicEnsembles.count]
    }

    private static func soloCue(in parts: [String], traits: Set<MusicTrait>) -> String? {
        guard traits.filter({ $0.group == "instrument" }).count == 1,
              let solo = parts.first(where: MusicTrait.isSolo) else { return nil }
        let line = solo.lowercased()
        let instrument: String
        if line.contains("电吉他") { instrument = "clean electric guitar" }
        else if line.contains("吉他") || line.contains("吉它") || line.contains("guitar") { instrument = "acoustic guitar" }
        else if line.contains("小提琴") { instrument = "violin" }
        else if line.contains("大提琴") { instrument = "cello" }
        else if line.contains("长笛") { instrument = "flute" }
        else { return nil }
        return "Solo \(instrument) instrumental. One unaccompanied \(instrument) throughout."
    }

    private static let excludedBacking: Set<String> = [
        "不要弦乐", "去掉弦乐", "不加弦乐", "不用弦乐", "无弦乐", "no strings", "without strings"
    ]
    private static let acousticBacking: Set<String> = [
        "吉他伴奏", "木吉他伴奏", "原声吉他伴奏", "吉他铺底", "guitar accompaniment", "backing guitar"
    ]

    private static func featuredPart(in request: [String], traits: Set<MusicTrait>) -> (cue: String, closed: Bool, acousticGuitar: Bool)? {
        // Recognize the role separately from the ensemble size. Extra style
        // or instrumentation keeps the named lead but leaves the group open.
        let parts = request.map { $0.lowercased() }
        for part in parts.reversed() {
            guard let instrument = Direction.roleInstrument(in: part, lead: true) else { continue }
            let cue: String
            var acousticGuitar = false
            switch instrument {
            case "吉他", "木吉他", "原声吉他", "guitar", "acoustic guitar":
                acousticGuitar = true
                cue = "Fingerstyle acoustic guitar instrumental. A bright nylon guitar leads with distinct plucked notes, finger slides and natural fret noise."
            case "电吉他", "electric guitar":
                cue = "Clean electric guitar instrumental. The electric guitar leads with rounded pick attacks and expressive bends."
            case "长笛", "flute":
                cue = "Solo flute melody. The flute leads with a clear breathy attack and a warm sustained tone."
            case "小提琴", "violin":
                cue = "Violin-led instrumental. A bright, high bowed violin carries the tune with gentle vibrato."
            case "大提琴", "cello":
                cue = "Cello-led instrumental. A resonant bowed cello carries the tune in a warm tenor register."
            case "钢琴", "piano":
                cue = "Piano-led instrumental. The right hand carries a clear acoustic piano melody."
            default: continue
            }
            guard !MusicTrait.fromNote(instrument).isDisjoint(with: traits) else { continue }
            let allowed: Set<String> = ["钢琴", "piano"].contains(instrument) ? acousticBacking.union([part]) :
                                       [part, "钢琴伴奏", "钢琴铺底", "钢琴只铺底", "钢琴作伴奏",
                                        "钢琴做伴奏", "piano accompaniment", "backing piano",
                                        Direction.PianoBacking.light.rawValue, Direction.PianoBacking.full.rawValue]
            // A recognized suffix such as “伴奏” can also follow an unknown
            // player or an exclusion. Only close a duet if every role can
            // be represented, with exactly one distinct accompaniment.
            let roleClauses = Set(parts.filter { Direction.roleInstrument(in: $0, lead: false) != nil })
            let singleBacking = roleClauses.count == 1 && roleClauses.allSatisfy {
                backingCue(Direction.roleInstrument(in: $0, lead: false)) != nil
            }
            let closed = singleBacking && parts.allSatisfy {
                allowed.contains($0) || roleClauses.contains($0) ||
                    openOrchestration.contains($0) || excludedBacking.contains($0)
            }
            return (cue, closed, acousticGuitar)
        }
        return nil
    }

    private static func backingCue(_ instrument: String?) -> String? {
        guard let instrument else { return nil }
        switch instrument.lowercased() {
        case "小提琴", "violin":
            return "A soft bowed violin accompanies from the opening, sustaining harmony below the lead and never taking the melody."
        case "大提琴", "cello":
            return "A warm bowed cello accompanies from the opening with low sustained notes below the lead and never takes the melody."
        case "中提琴", "viola":
            return "A quiet viola accompanies from the opening with warm sustained harmony below the lead and never takes the melody."
        case "长笛", "flute":
            return "A breathy flute accompanies from the opening with short, quiet answers below the lead and never takes the melody."
        case "贝斯", "bass":
            return "A restrained bass accompanies from the opening with low notes beneath the lead and never takes the melody."
        case "吉他", "木吉他", "原声吉他", "guitar", "acoustic guitar":
            return "A quiet acoustic guitar accompanies from the opening with restrained chords below the lead and never takes the melody."
        case "电吉他", "electric guitar":
            return "A clean electric guitar accompanies from the opening with restrained chords below the lead and never takes the melody."
        case "钢琴", "piano":
            return "A soft acoustic piano accompanies from the opening with low chords below the lead and never takes the melody."
        default:
            return nil
        }
    }

    private static let melodicEnsembles = [
        "Warm felt piano leads over a single sustained cello line, changing only at phrase ends.",
        "Nylon guitar plays the tune with rounded attacks. Soft strings sustain the harmony underneath.",
        "A warm viola carries the tune over hushed piano accompaniment in the lower register.",
        "A breathy flute carries long notes over a quiet harp, with a low bowed string drone.",
        "An intimate upright piano carries the tune over softly sustained string harmonics.",
        "Lyrical cello in its upper register above spare nylon guitar chords.",
        "A low clarinet carries the tune over a muted string quartet playing long chords in the background.",
        "A rounded vibraphone melody over softly plucked harp, with space between attacks.",
        "A mellow horn shapes a broad tune above a soft sustained viola.",
        "Fingerpicked acoustic guitar in front, with quiet bass notes at each phrase opening.",
        "A single oboe line floats over a warm sustained organ chord.",
        "A clear piano theme with soft guitar harmonics only at the ends of phrases.",
        "Muted trumpet playing a lyrical line above quiet marimba chords."
    ]

    private static let drivenJazz = [
        "A bold trumpet melody trades sharply accented phrases with a punchy upright bass.",
        "A tenor saxophone riff answers syncopated piano chords.",
        "A crisply articulated vibraphone figure locks to accented double bass notes."
    ]
    private static let drivenFolk = [
        "A steel-string guitar drives a strongly accented pattern under a soaring fiddle tune.",
        "An accordion plays a bold hook over punchy double bass notes.",
        "A bright mandolin carries the tune against emphatic acoustic guitar downstrokes."
    ]

    private static let jazzEnsembles = [
        "A warm flugelhorn theme over a quiet upright bass.",
        "A piano trio with the melody on piano, soft brushes and upright bass.",
        "A hollow-body guitar plays the tune over quiet vibraphone chords.",
        "A breathy tenor saxophone with spare piano accompaniment.",
        "A muted trumpet carries the melody over sparse guitar chords.",
        "A round vibraphone lead above a soft double bass line.",
        "A mellow clarinet playing long, connected notes over brushed chords on guitar."
    ]

    private static let folkEnsembles = [
        "A lyrical acoustic guitar melody over a soft, sustained cello line.",
        "A violin leads with an open, warm tone above a plucked mandolin.",
        "A wooden flute over gentle fingerpicked guitar.",
        "A mandolin carries a simple tune with quiet piano accompaniment.",
        "A gentle accordion tune over widely spaced tones on double bass.",
        "A harmonica melody supported by a very soft acoustic guitar.",
        "An intimate harp melody with a low sustained viola."
    ]

    private static let melodicForms = [
        "Begin with a rising three-note idea. Repeat it with a longer last note, then return home.",
        "Open high, descend in small steps, and answer the phrase an octave lower.",
        "Use a short arching motif. Hold its peak before a softer, lower reprise.",
        "Give each long phrase a breath of silence. Bring back the first phrase with a new final note.",
        "State a narrow theme. Open it into one wide interval and gently resolve it.",
        "Start with a falling fifth and climb home in small steps.",
        "Answer two brief phrases with one flowing line twice as long.",
        "Circle a single note, then let the tune escape into a higher register.",
        "Give the first two phrases the same beginning and different cadences.",
        "Start below the tonic. Save the highest note for the final return of the theme.",
        "Repeat one lilting figure at descending pitches, then land on a sustained note."
    ]

    private static let soloPhrasing = [
        "A single pianist plays the melody in the right hand and broken chords in the left hand.",
        "One pianist plays a singing treble line above quiet, widely spaced bass notes.",
        "One pianist brings out a middle-register melody, with a soft upper note at the ends of phrases.",
        "One pianist plays a warm low melody with light chords suspended above it."
    ]

    // Curated original lyric fragments. Never turn a raw instruction, saved
    // profile or personal name into a library title or a line to be sung.
    private struct Scene {
        let pattern: NSRegularExpression
        // The lyric and title bank uses extra imagery. Recognize it in the
        // output only, so e.g. "再见" does not become a new editing command.
        let imagery: NSRegularExpression
        let zh, en, yue: [String]
        init(_ pattern: String, related: String = "", _ zh: [String], _ en: [String], _ yue: [String]) {
            self.pattern = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
            self.imagery = related.isEmpty ? self.pattern :
                try! NSRegularExpression(pattern: pattern + "|" + related, options: .caseInsensitive)
            self.zh = zh
            self.en = en
            self.yue = yue
        }
        func image(in language: Direction.VocalLanguage, index: Int, topics: Topics) -> String {
            let choices: [String]
            switch language {
            case .mandarin: choices = zh
            case .english: choices = en
            case .cantonese: choices = yue
            }
            for offset in choices.indices {
                let image = choices[(index + offset) % choices.count]
                if topics.permits(image) { return image }
            }
            return topics.neutralImage(language)
        }
    }

    private static let scenes = [
        Scene(#"太空|宇宙|星际|星球|飞船|银河|\b(space|orbit|galaxy|spaceship)\b"#, related: "天文馆|星河|舷窗",
              ["舷窗外的银河", "失重的月光", "飞船的蓝尾焰"],
              ["the stars outside our spaceship", "the red light on our spaceship", "the shadow of our spaceship"],
              ["太空船外嘅星河", "舷窗边嘅月光", "太空船嘅蓝尾焰"]),
        Scene(#"校园|毕业|学校|同桌|教室|操场|\b(school|campus|graduation)\b"#, related: "放学|课室|classroom",
              ["蝉鸣里的放学铃", "放学铃里的夏天", "最后一次放学铃"],
              ["the last school bell of summer", "the chalk dust in our classroom", "the swings behind our school"],
              ["夏天嘅放学钟声", "课室窗边嘅阳光", "操场边嘅单车"]),
        Scene(#"海边|海岸|海浪|沙滩|海洋|大海|\b(ocean|beach|coast|sea)\b"#,
              related: "海|白帆|潮汐|浮标|岸边|岛屿|渡轮|退潮|surf",
              ["退潮后的沙滩", "海浪里的白帆", "岸边的蓝拖鞋"],
              ["the footprints by the ocean", "the sail above the surf", "the shells along the beach"],
              ["退潮后嘅沙滩", "海面嗰张白帆", "岸边嘅蓝拖鞋"]),
        Scene(#"雨天|下雨|雨后|夜雨|雨季|雨夜|\b(rain|rainy)\b"#, related: "雨|伞|积水|水氹|puddles",
              ["雨后的屋檐", "雨声里的钟摆", "积水中的路灯"],
              ["the rain against the awning", "the gutters full of rain", "the streetlights in the puddles"],
              ["雨后嘅骑楼", "雨水打落把遮", "水氹入面嘅街灯"]),
        Scene(#"列车|火车|车站|远行|\b(trains?|road trip)\b"#,
              related: "月台|站台|车票|车飞|班车|电车|夜车|过站|汽笛|station|tickets?",
              ["远行的夜车", "月台上的钟", "折过的车票"],
              ["the night train heading west", "the station clock at midnight", "the crease across our tickets"],
              ["开往远方嘅夜车", "月台上面个钟", "折过嘅车飞"]),
        Scene(#"家乡|故乡|回家|想家|\b(home|hometown)\b"#, related: "屋企|家门口|家里|doorway",
              ["家门口的灯", "故乡的小巷", "家里那张圆桌"],
              ["the light above our doorway", "the alley back in our hometown", "the round table back home"],
              ["屋企门口盏灯", "细个住嗰条巷", "屋企张圆枱"]),
        Scene(#"城市|街道|霓虹|街角|都市|\b(street|city)\b"#, related: "街|天桥|楼群|大厦|夜市|streetlights|towers",
              ["转角的霓虹", "天桥下的车流", "楼群间的窄月"],
              ["the neon on the corner", "the taxis down on Main Street", "the moon between the towers"],
              ["街角嘅霓虹灯", "天桥底嘅车龙", "大厦中间个月光"]),
        Scene(#"日出|黎明|清晨|早晨|\b(dawn|sunrise|morning)\b"#, related: "天亮|晨间|天光|朝早|break of day",
              ["天亮前的风", "清晨的薄雾", "窗边的第一缕光"],
              ["the breeze before the sunrise", "the mist at break of day", "the first light on the window"],
              ["天光前嘅风", "朝早嘅薄雾", "窗边第一线光"]),
        Scene(#"雪夜|初雪|下雪|雪花|雪地|大雪|冬天|冬日|雪(?=$|[，,。；;、和与或])|\b(snow|winter|snowfall)\b"#,
              related: "雪|初霜",
              ["雪夜里的脚印", "冬日的围巾", "初雪的清晨"],
              ["the tracks across the snow", "the wool of your winter coat", "the first snow of the year"],
              ["雪地上嘅脚印", "冬天嗰条颈巾", "第一场雪"]),
        Scene(#"春天|春日|春风|春季|春暖花开|\b(spring|springtime)\b"#,
              ["春天的新芽", "吹过长堤的春风", "春日的纸鸢"],
              ["the first green shoots of spring", "the scent of spring along the river", "the kites we flew last spring"],
              ["春天嘅嫩芽", "堤边嘅春风", "春天嗰只纸鸢"]),
        Scene(#"高山|山谷|山林|山顶|山间|群山|\b(mountains?|valley|summit)\b"#, related: "山腰|半山|山外",
              ["山谷的回声", "山腰的云海", "山顶的晚霞"],
              ["the echo in the valley", "the clouds below the mountain", "the glow along the summit"],
              ["山谷嘅回音", "半山嘅云海", "山顶嘅晚霞"]),
        Scene(#"生日|生辰|\bbirthday\b"#,
              ["生日的烛光", "生日蛋糕上的星星", "生日许下的愿望"],
              ["the candles on your birthday cake", "the birthday stars in icing", "your secret birthday wish"],
              ["生日嘅烛光", "生日蛋糕上嘅星星", "你嘅生日愿望"]),
        Scene(#"离别|告别|分别|送别|分手|\b(farewell|goodbye|parting)\b"#, related: "再见|临走",
              ["告别时的拥抱", "离别前的合影", "没说完的再见"],
              ["the last goodbye we shared", "the picture from our farewell", "the goodbye we never finished"],
              ["临走前嘅拥抱", "分别前张相", "讲唔完嘅再见"])
    ]

    private static func mentions(in text: String) -> [(id: Int, range: NSRange)] {
        guard !text.isEmpty else { return [] }
        let all = NSRange(text.startIndex..., in: text)
        var hits = [(id: Int, range: NSRange)]()
        for (id, scene) in scenes.enumerated() {
            for hit in scene.pattern.matches(in: text, range: all) { hits.append((id, hit.range)) }
        }
        // Adjacent Chinese words may share a character across two matches
        // ("生日出发" contains 日出). Do not process overlapping spans twice.
        var end = 0
        return hits.sorted { $0.range.location < $1.range.location }.filter { hit in
            guard hit.range.location >= end else { return false }
            end = NSMaxRange(hit.range)
            return true
        }
    }

    static func themeID(in text: String) -> Int? { mentions(in: text).last?.id }

    private static let rejection = try! NSRegularExpression(
        pattern: #"(?:不要|去掉|别唱|不唱|避免|不写|别写|不想听|取消|不再|不用|禁止)(?:再|提到|出现|提|写|唱|关于|有关|描写|涉及|用|的|一首|\s)*$|\b(?:without|avoid|no|not|remove)\s+(?:the\s+|any\s+|lyrics about\s+)?$"#,
        options: .caseInsensitive)
    private static let connectors: Set<String> = ["、", "和", "与", "跟", "及", "以及", "或", "或者", "还有", "and", "or", "nor", "&"]

    // Keep each veto independently editable. Only split a complete list of
    // known topics, never a title, a lyric, a mixed edit or a partial match.
    static func splitThemeExclusions(_ text: String) -> [String]? {
        let line = text.lowercased()
        guard ["不要","去掉","别唱","不唱","避免","不写","别写","不想听","取消","不再","不用","禁止",
               "without ","avoid ","no ","not ","remove "].contains(where: line.hasPrefix) else { return nil }
        let hits = mentions(in: text)
        let source = text as NSString
        guard hits.count > 1, let end = hits.last, NSMaxRange(end.range) == source.length else { return nil }
        var pos = 0
        var result = [String]()
        for hit in hits {
            let gap = NSRange(location: pos, length: hit.range.location - pos)
            if pos == 0 {
                guard rejection.firstMatch(in: text, range: gap)?.range == gap else { return nil }
            } else if !connectors.contains(source.substring(with: gap).trimmingCharacters(in: .whitespaces).lowercased()) {
                return nil
            }
            let subject = source.substring(with: hit.range)
            result.append((subject.first?.isASCII == true ? "no " : "不要") + subject)
            pos = NSMaxRange(hit.range)
        }
        return result
    }

    private struct Topics {
        let selected: Scene?
        let excluded: Set<Int>

        init(_ request: String) {
            var choices = [Int]()
            var blocked = Set<Int>()
            let source = request as NSString
            var pos = 0, rejecting = false
            for hit in Piece.mentions(in: request) {
                let gap = NSRange(location: pos, length: hit.range.location - pos)
                let connector = source.substring(with: gap).trimmingCharacters(in: .whitespaces).lowercased()
                if !connectors.contains(connector) {
                    let prefix = connector.components(separatedBy: CharacterSet(charactersIn: "，,。；;")).last ?? ""
                    rejecting = !Direction.isSubject(prefix) && rejection.firstMatch(in: request, range: gap) != nil
                }
                if rejecting { blocked.insert(hit.id) }
                else { blocked.remove(hit.id); choices.append(hit.id) }
                pos = NSMaxRange(hit.range)
            }
            selected = choices.last(where: { !blocked.contains($0) }).map { scenes[$0] }
            excluded = blocked
        }

        func permits(_ text: String) -> Bool {
            !excluded.contains { scenes[$0].imagery.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
        }
        func neutralImage(_ language: Direction.VocalLanguage) -> String {
            switch language {
            case .mandarin: "那本旧相册"
            case .english: "the pictures in our album"
            case .cantonese: "嗰本旧相簿"
            }
        }
    }

    var sceneTitle: String? {
        guard viaFlash else { return nil }
        let topics = Topics(effectiveDirection.request)
        guard let scene = topics.selected else {
            guard !topics.excluded.isEmpty else { return nil }
            let allowed = Self.names.filter(topics.permits)
            guard !allowed.isEmpty else { return "片刻" }
            return allowed[id % allowed.count] + (id < allowed.count ? "" : " · \(1 + id / allowed.count)")
        }
        let language = effectiveDirection.lyricLanguage ?? .mandarin
        let image = scene.image(in: language, index: id, topics: topics)
        let names: [String]
        switch language {
        case .mandarin: names = [image, "记得" + image, "梦见" + image, "再看一遍" + image]
        case .english: names = [image.capitalized, "Remember " + image, "Dreaming of " + image, "Beyond " + image]
        case .cantonese: names = [image, "仲记得" + image, "梦见" + image, "再睇一次" + image]
        }
        return names[(id / 3) % names.count]
    }

    private struct SongWords {
        let first, answer, chorus: String
        // These are original default lyrics only. A request with explicit
        // sections uses its own passage list and never gains another singer.
        func render(seconds: Int?, language: Direction.VocalLanguage, take: Int, shortRefrain: Bool) -> String {
            let start = "[Verse]\n" + first
            let refrain = "\n[Chorus]\n" + chorus
            guard let seconds else { return start + refrain }
            if seconds < 20 {
                // A very short song normally has no separate refrain. Use the
                // answer from the existing couplet as a one-line hook only
                // when the listener asks for a count. Keep both original lines.
                if shortRefrain, let split = first.firstIndex(of: "\n") {
                    return "[Verse]\n" + first[..<split] + "\n[Chorus]" + first[split...]
                }
                return start
            }
            if seconds < 39 { return start + refrain }
            if seconds < 52 { return start + "\n" + answer + refrain }
            let pair = start + refrain + "\n[Verse]\n" + answer + refrain
            guard seconds >= 82 else { return pair }
            let bridges: [String]
            switch language {
            case .mandarin:
                bridges = ["我唱到这里 你就接下去\n像我们当初约好的一样", "从前没舍得说的那句话\n今天终于找到了它的调子",
                           "停一停 听你轻声应和\n有一拍 我们谁都没唱", "这一段我唱得轻一点\n好听见 你在另一边"]
            case .english:
                bridges = ["Pick up the line where I leave off\nJust like we always used to do",
                           "I found a tune for all the words\nI used to keep behind my teeth",
                           "For just one beat we both fall still\nAnd I can hear you breathe again",
                           "I'll sing this part a little low\nTo hear you on the other side"]
            case .cantonese:
                bridges = ["我唱到呢度 你就接落去\n好似嗰阵约好咁", "嗰句收埋咗咁耐嘅说话\n今日终于识得点唱",
                           "停一停 等你轻轻跟住唱\n有一拍 我哋都冇出声", "呢一段我唱细声啲\n等我听到你喺嗰边"]
            }
            return pair + "\n[Bridge]\n" + bridges[take % bridges.count] + refrain
        }
    }

    // Each verse and its answer share one scene. Keep the hook meaningful
    // without the answer too, since a short take omits the second verse.
    private static func additionalBandSongs(_ language: Direction.VocalLanguage) -> [SongWords] {
        switch language {
        case .mandarin:
            return [
                .init(first: "旧球场拆到最后一排\n你还把球传过来",
                      answer: "鞋印压在白线外\n这一脚要踢向海",
                      chorus: "把门打开 让风进来\n看我们再踢一场加时赛"),
                .init(first: "扳手敲着生锈的船\n潮水刚好过膝弯",
                      answer: "灯塔闪了第三遍\n你割断最后一根缆",
                      chorus: "向背风的港口喊一声\n明天我在浪头等"),
                .init(first: "老电梯停在十三层\n我们撬开了屋顶的门",
                      answer: "天线勾住一朵云\n楼下有人喊我的名",
                      chorus: "往上走 往上走\n天亮之前别松手"),
                .init(first: "我把退回的信折成飞机\n在大桥上放它去找你",
                      answer: "它擦过一辆蓝色货车\n撞进西边的暴雨里",
                      chorus: "飞过这座城的灯火\n带上我没说完的如果"),
                .init(first: "新鼓皮上写满了名字\n有个空位留给你",
                      answer: "台下忽然多了一双手\n跟我敲出同一个节奏",
                      chorus: "这一下 等了多少年\n响到最后一排也听见"),
                .init(first: "收音机里全是沙沙声\n隧道还有三公里",
                      answer: "车窗掠过一串黄灯\n出口那边下着雨",
                      chorus: "穿过去 穿过去\n我要亲耳听见你"),
                .init(first: "你用粉笔画了一扇窗\n画在厂房背面的墙",
                      answer: "大雨把窗框冲到脚下\n墙里透出一道光",
                      chorus: "推开它 哪怕只有一掌宽\n也够春风吹进来"),
                .init(first: "凌晨四点换班的铃\n叫醒口袋里的硬币",
                      answer: "两杯热茶一张旧票\n你数着车轮的心跳",
                      chorus: "下一站 你来挑\n趁这条路还没睡着")
            ]
        case .english:
            return [
                .init(first: "One last goal before they tear it down\nTwo torn nets on the edge of town",
                      answer: "Chalk on my shoes and a split right knee\nYou take the shot and it slips past me",
                      chorus: "Kick it high above the wire\nLet the floodlights catch fire"),
                .init(first: "A red hull scraping on the stones\nSalt in the seams of our coats",
                      answer: "Three white flashes out at sea\nYou cut the rope and look at me",
                      chorus: "Roll us out beyond the pier\nLet the whole coast hear"),
                .init(first: "The lift gave up on floor thirteen\nWe climbed the stairs on hands and knees",
                      answer: "An aerial caught a scrap of cloud\nI read the weather to the crowd",
                      chorus: "Up we go through the roof hatch\nThrow the ladder down the back"),
                .init(first: "Your letter came back with a red ink stain\nI folded it into a paper plane",
                      answer: "It sailed above a river of trucks\nA flash of white in the evening rush",
                      chorus: "Fly that last mile for me\nOver the roofs and out to sea"),
                .init(first: "We signed our names on the new drum head\nLeft one space for an absent friend",
                      answer: "Two sticks rose from the back of the hall\nI knew that count before the fall",
                      chorus: "Hit it once for the missing years\nShake the dust from these old ears"),
                .init(first: "Static on the radio dial\nYellow lights for half a mile",
                      answer: "A tunnel mouth and a sheet of rain\nYour voice comes through the wire again",
                      chorus: "Cut through the hiss and the hum\nCall my name till the daylight comes"),
                .init(first: "You drew a window on the factory wall\nI stood on a crate to see it all",
                      answer: "The rain ran blue along the sill\nA little light came through the mill",
                      chorus: "Push it wide with both hands\nI can smell the sea and sand"),
                .init(first: "Four in the morning the night shift ends\nTwo hot teas and a pocket of change",
                      answer: "Our train rolls in with a broken sign\nYou pick a seat and I take mine",
                      chorus: "Pick a stop and pull the cord\nWe can walk from there to dawn"),
                .init(first: "A bent brass key in a coffee tin\nOne hard turn and the band gets in",
                      answer: "We dragged the amps across the floor\nScuffed our names into the door",
                      chorus: "Strike that chord in the empty room\nMake the old boards move")
            ]
        case .cantonese:
            return [
                .init(first: "听朝就拆呢个波场\n你仲传个波畀我",
                      answer: "白界线畀雨冲走咗\n龙门仲有你同我",
                      chorus: "再踢多场 踢到天光\n等成条街都拍掌"),
                .init(first: "生锈只船搁喺岸边\n海水浸到我膝头",
                      answer: "灯塔闪咗第三次\n你一刀割断条缆",
                      chorus: "开船喇 风都等紧我\n越过个浪先至唱歌"),
                .init(first: "电梯停咗喺十三楼\n我哋行楼梯上天台",
                      answer: "晾衫绳勾住半边天\n楼下有人嗌我个名",
                      chorus: "上多一层 再上一层\n天光之前咪放手"),
                .init(first: "封信寄咗又退返嚟\n折只飞机去搵你",
                      answer: "佢擦过架蓝色货车\n转个弯就飞入雨里",
                      chorus: "飞过对面嗰排楼\n带埋我嗰句问候"),
                .init(first: "新鼓皮上签满咗名\n我留咗个位畀你",
                      answer: "最后嗰排有对手举起\n一听就知嗰个系你",
                      chorus: "敲多一下 等咗几年\n震到成个场都听见"),
                .init(first: "收音机得返沙沙声\n架车啱啱入隧道",
                      answer: "一盏黄灯跟住一盏\n出口嗰边落紧雨",
                      chorus: "听唔清 再讲多次\n我要听到你把声"),
                .init(first: "你用粉笔画咗只窗\n画喺工厦后面幅墙",
                      answer: "大雨冲走咗个窗框\n砖罅漏出一线光",
                      chorus: "推开佢 畀啲风吹入嚟\n我闻到海水嗰阵味"),
                .init(first: "朝早四点啱啱收工\n两杯热茶几个银仔",
                      answer: "头班车到咗月台\n你话去边都咁精彩",
                      chorus: "下一站 由你拣\n行到天光都未算晏"),
                .init(first: "铁罐入面收埋条锁匙\n扭多两扭就开到门",
                      answer: "我哋搬齐啲音箱入去\n木地板都识得打拍子",
                      chorus: "弹多一声 等间房应我\n听吓块板仲记唔记得首歌")
            ]
        }
    }

    private static func songText(request: String, language: Direction.VocalLanguage, take: Int, index: Int,
                                 band: MusicTrait? = nil, rotateVocalBand: Bool = false) -> SongWords {
        let topics = Topics(request)
        let constrained = topics.selected != nil || !topics.excluded.isEmpty
        if band != nil, !constrained, !MusicInstruction.clauses(request, separatedBy: CharacterSet(charactersIn: "，")).contains(where: Direction.isSubject) {
            let words: [SongWords]
            switch language {
            case .mandarin:
                words = [
                    .init(first: "末班车开走 整条街发烫\n我把迟疑丢在旧站牌上", answer: "鞋底敲响了 高架下的光\n隔了三条街 你还在跟唱", chorus: "把夜敲响 一拍一拍敲响\n让整座城听见我们开场"),
                    .init(first: "他们给我画条线 要我停在这边\n我把它弯成弦 弹出一道闪电", answer: "风从指缝往外冲 吹散满地碎片\n看台最后那个人 也站到了前面", chorus: "线外见 线外见\n让脚下的地平线再远一点"),
                    .init(first: "熄灯的车库 还剩一格电\n把门拉开一点 就够一个春天", answer: "整排旧车窗 在跟着我震颤\n你冲进来说 再来一遍", chorus: "就这一格电 唱到天亮之前\n让沉默的铁皮也跟着冒烟")]
            case .english:
                words = [
                    .init(first: "Last train gone and the street runs hot\nI tap out a beat in the parking lot", answer: "The shutters shake when the amps kick in\nYou take a breath and we start again", chorus: "Wake the wires, wake the street\nLet the whole block stamp its feet"),
                    .init(first: "You drew a line to keep me in\nI pulled it tight like a violin", answer: "One more spark from an old machine\nA wall of noise where the line had been", chorus: "Step outside, step outside\nTake that line for a midnight ride")]
            case .cantonese:
                words = [
                    .init(first: "尾班车走咗 条街仲发烫\n我哋喺天桥底 等第一声响", answer: "旧闸门震到 对面都听见\n你话唔够喉 再嚟多一遍", chorus: "敲响呢一晚 敲响呢条街\n成座城跟住我哋一齐嗌"),
                    .init(first: "佢画咗条界 话唔准我行\n我拉紧条线 弹到天都震", answer: "风吹过围墙 吹唔熄盏灯\n后排嗰班人 都行到咁近", chorus: "行多步 行多步\n条路系我哋自己做到")]
            }
            if rotateVocalBand {
                let songs = words + additionalBandSongs(language)
                // Eleven complete songs per language, out of phase with
                // the 7 x 4 x 5 arrangements and with the other genre.
                let offset = band == .metal ? songs.count / 2 : 0
                let cycle = take / songs.count
                // Shift by one and then two places on successive passes,
                // keeping a gap without looping the same order every 11.
                let start = (cycle % songs.count + (cycle / 2) % songs.count + offset) % songs.count
                return songs[(take % songs.count + start) % songs.count]
            }
            return words[take % words.count]
        }
        // Interleave complete short songs with original scene-based lyrics.
        // A named or excluded theme never enters the automatic rotation.
        if language == .mandarin && !constrained &&
            (take / verses.count).isMultiple(of: 4) { return verses[take % verses.count] }
        let pool = topics.excluded.isEmpty ? scenes : scenes.indices.compactMap { topics.excluded.contains($0) ? nil : scenes[$0] }
        let match = topics.selected ?? (pool.isEmpty ? nil : pool[take % pool.count])
        let image = match?.image(in: language, index: index, topics: topics) ?? topics.neutralImage(language)
        var lines: [String], replies: [String], hooks: [String]
        switch language {
        case .mandarin:
            lines = ["你还记得\(image)吗\n我们说过要再去看一看",
                     "我把\(image)\n画进寄给你的第一张明信片",
                     "有人问我那年最想念什么\n我想起\(image)",
                     "你念到信的最后一页\n抬头又是\(image)",
                     "我在梦里找到了\(image)\n醒来时枕边还留一片蓝",
                     "那天的照片只洗了一张\n上面是\(image)",
                     "你说\(image)\n很像我们没写完的诗",
                     "我给\(image)\n留了整整一页空白"]
            replies = ["我沿着旧路又走了一遍\n在转角给你留了张纸条", "寄出那天 我忘了写日期\n你说 收到就是好天气",
                       "答案绕过了许多个地名\n最后停在你笑的声音", "信纸被风翻回第一页\n开头还是你的小名",
                       "我闭上眼 想回到那里\n听见你叫我 别睡过站", "背面歪歪扭扭两行字\n一行是日期 一行是你",
                       "我添上半句 又留下一行\n等你回来 给它收尾", "纸上慢慢落下一道光\n像你从前画的那扇窗"]
            hooks = ["隔着半个世界\n你和我听见同一首歌", "把那一天再借我一遍\n让我好好说再见",
                     "在日历上圈一个明天\n等我们慢慢走回从前", "小小的光绕过群山\n落在你摊开的手掌",
                     "就让风带走我的名字\n等你唱到这句才停", "如果你也偶尔想起\n就朝我的方向眨眨眼",
                     "别急着给故事画句点\n留一小段路等我走完"]
        case .english:
            lines = ["Do you remember \(image)\nWe counted every second till the sky turned gold",
                     "I drew \(image)\nIn the margin of a letter I forgot to send",
                     "I close my eyes and hear you laughing\nI can almost see \(image)",
                     "We had a secret name for \(image)\nI still say it softly when the day is done",
                     "I dream in faded shades of blue\nAnd wake to find \(image)",
                     "You took a picture of \(image)\nAnd taped it to the kitchen door",
                     "I used to sing about \(image)\nWhen the lights went out at ten",
                     "I kept a page for \(image)\nIn a book of things we almost lost"]
            replies = ["I took the long way home again\nAnd left a note beneath the stone",
                       "Today I put a stamp on it\nAnd traced your name in faded ink",
                       "I tried to draw it from my seat\nYour laugh was all I got just right",
                       "Somebody said it on the train\nI turned before I knew your name",
                       "I close the curtains for a while\nTo see if I can find you there",
                       "A tiny corner curling up\nStill moves each time the door swings wide",
                       "Somewhere a window opens wide\nA stranger sings the other part",
                       "The sunlight falls across the page\nYour pencil marks are showing through"]
            hooks = ["A thousand miles of quiet blue\nAnd every mile a little closer to you",
                     "Leave a little room for me\nBetween the here and there we used to be",
                     "Fold a little daylight in your hands\nSave it for the morning when we meet again",
                     "Turn the pages slowly now\nI still know the words but I forget the sound",
                     "You kept the map and I kept the tune\nWe will meet on the other side of June",
                     "Can you hear me counting down\nAll the lights are coming on in town",
                     "Save the last line for another day\nThere's a little more that I want to say"]
        case .cantonese:
            lines = ["你记唔记得\(image)\n嗰日我哋笑到唔舍得走",
                     "我画低\(image)\n寄咗张明信片俾你",
                     "一合埋眼又谂起\n仲有\(image)",
                     "嗰日你指住\(image)\n问我几时先会翻嚟",
                     "寻晚又梦见\(image)\n一醒返就想打俾你",
                     "张相影低咗\(image)\n一直贴喺房门后面",
                     "你话\(image)\n好似我哋写唔完嗰首诗",
                     "我为\(image)\n留低一页空白"]
            replies = ["今日我又行过嗰条路\n转角间铺仲认得我", "寄出先知冇写低日期\n你话收到嗰日就啱啱好",
                       "想画返低俾你睇\n画嚟画去都系你个笑样", "班车停喺旧路口\n我谂住俾个惊喜你",
                       "电话响咗两三声\n你第一句就问我醒咗未", "每次有人推开道门\n相入面嘅你都会郁一郁",
                       "我写多半句 留低一行\n等你返嚟帮我收尾", "阳光跌落嗰页纸上面\n照到你写低嘅细字"]
            hooks = ["行慢啲 等埋我\n转个弯再唱多次嗰首歌", "留返一格空白俾听日\n写低我哋几时再见",
                     "街灯一盏一盏咁开\n我仲企喺呢度等你返嚟", "就算隔住成个海\n你一开声我就认得你",
                     "时间可唔可以行慢啲\n等我讲埋心入面嗰句", "有啲说话唔使讲晒\n你笑一笑我就明白",
                     "等到天光都唔眼瞓\n有你陪我数住星星"]
        }
        if constrained {
            // Keep the default song sequence untouched. For a recurring theme,
            // let the chorus return to this song's image instead of repeating
            // the same unrelated seven refrains across the entire playlist.
            switch language {
            case .mandarin:
                lines += ["在掌心画个圈\n圈住\(image)", "多年以后 你会不会认出\n\(image)",
                          "\(image)\n藏进了我们的小秘密", "我在纸上折出\(image)\n轻轻放在你手边",
                          "闭上眼数到三\n又看见\(image)"]
                replies += ["手心一合拢\n就把那天带走了", "你说不用提醒\n第一眼就能认出",
                            "谁也不说破\n只会心地笑一笑", "你把纸慢慢展开\n里面还藏着一个心愿",
                            "你从一数到三\n我从那天数到今天"]
                hooks += ["\(image)\n一点一点亮起来", "留住\(image)\n留住你眼里的光",
                          "把\(image)\n唱给明天的你听", "只要想起\(image)\n我就能想起你"]
            case .english:
                lines += ["I traced a circle round\n\(image)", "Would you know it after all these years\n\(image)",
                          "We had a little secret\nAbout \(image)", "I folded up a page that held\n\(image)",
                          "I counted up to three\nAnd saw \(image)"]
                replies += ["I held the circle in my palm\nAnd carried that day away", "You said you knew it at a glance\nAs if no time had passed",
                            "Neither of us told a soul\nOne smile was quite enough", "You opened it to find a wish\nI left between the folds",
                            "You counted slowly up to three\nI counted every day since then"]
                hooks += ["Remember \(image)\nIt still shines a little brighter", "Hold on to \(image)\nHold on to that light in your eyes",
                          "I'll sing of \(image)\nWhen we meet again", "One thought of \(image)\nAnd I can see you too"]
            case .cantonese:
                lines += ["我画咗个圈\n圈住\(image)", "过多几年 仲认唔认得\n\(image)",
                          "\(image)\n收埋咗我哋嘅秘密", "我摺好画住\(image)嘅纸\n摆喺你手边",
                          "合埋眼数到三\n又见到\(image)"]
                replies += ["我握实只手\n带埋嗰日一齐走", "你话唔使提你\n一眼就认得",
                            "大家都冇讲出口\n净系望住对方笑", "你摊开张纸\n仲有个愿望喺里面",
                            "你由一数到三\n我由嗰日数到今日"]
                hooks += ["\(image)\n慢慢光返晒", "留住\(image)\n留住你眼入面嘅光",
                          "将\(image)\n唱俾听日嘅你听", "一谂起\(image)\n我就谂起你"]
            }
        }
        let position = take % lines.count, hook = take % hooks.count
        let first = lines[position], answer = replies[position], chorus = hooks[hook]
        guard !topics.excluded.isEmpty else { return SongWords(first: first, answer: answer, chorus: chorus) }
        // A reply can mention a train or a refrain can evoke mountains.
        // Replace only the affected passage, preserving the rotation and
        // never interpolating raw requests or personal names.
        let verse, reply: String
        let refrains: [String]
        switch language {
        case .mandarin:
            verse = "我记得\(image)\n也记得你的声音"
            reply = "我学着你的笔迹\n轻轻写下一行字"
            refrains = ["一盏灯悄悄亮了\n照见你弯弯的眉", "听一听风的声音\n我们跟着轻轻哼", "一张纸折成两半\n一半是我一半是你"]
        case .english:
            verse = "I remember \(image)\nAnd the way you said my name"
            reply = "I heard a voice behind me\nAnd turned before I knew your name"
            refrains = ["You drew a little circle\nAnd left a place for me", "Listen to the breeze\nAnd hum along with me", "The paper folds in two\nOne half for me and one for you"]
        case .cantonese:
            verse = "仲记得\(image)\n仲记得你把声"
            reply = "有把声好似你\n我忍唔住望多眼"
            refrains = ["有盏灯慢慢光\n照住你对眼", "听吓风把声\n我哋跟住轻轻哼", "张纸一摺开两边\n一半俾我一半俾你"]
        }
        let allowedHook = topics.permits(chorus) ? chorus : refrains[hook % refrains.count]
        return SongWords(first: topics.permits(first) ? first : verse, answer: topics.permits(answer) ? answer : reply,
                         chorus: allowedHook)
    }

    private static let arrangements = [
        "Fingerpicked nylon guitar and muted upright bass",
        "Warm felt piano with a quiet bed of sustained strings",
        "Acoustic guitar with delicate harmonics and a soft cello counterline",
        "Chamber pop with a softly picked guitar and brushed percussion",
        "Light jazz trio with warm bass and muted trumpet",
        "Mellow electric guitar and spacious ambient textures",
        "Bamboo flute answered by gently plucked guzheng, long breath between phrases",
        "Pizzicato strings with quiet close-miked upright piano accompaniment",
        "Bossa nova guitar, soft rim clicks and a lightly syncopated bass line",
        "Muted vibraphone, hand drums and brushed snare in a small jazz room",
        "Folk ensemble with a bright mandolin and fingerpicked acoustic guitar",
        "Glass-like electronic pads, mallet melody and a quiet low pulse",
        "Clarinet over a rocking harp ostinato with distant viola harmonies",
        "Classical guitar duet in warm natural room acoustics",
        "Clean electric guitar, bass harmonics and a light indie rock backbeat",
        "Soul arrangement with soft organ chords and a gently dancing bass",
        "Lyrical piano trio with violin and cello taking alternating phrases",
        "Ambient marimba echoes over a slowly changing analog synth chord",
        "Muted cornet with sparse jazz piano accompaniment and a walking upright bass",
        "Folk ballad on acoustic guitar and accordion with a lilting sway",
        "Gently strummed ukulele with pizzicato strings and hand percussion",
        "Nylon guitar, resonant open notes and subtle fret noises",
        "Quiet electronic soul, plucked synth and lightly swung drums",
        "Warm bass clarinet and flute with softly rippling harp"
    ]

    private static let pianoParts = [
        "flowing broken chords and an expressive melody.",
        "a delicate high register theme above soft sustained chords.",
        "a lyrical left hand answered by short treble phrases.",
        "a repeated two-note figure opening into rich harmonies."
    ]

    // A different cycle from the arrangements gives each return a new phrasing.
    private static let forms = [
        "Clear recurring motif with one gentle variation.",
        "A sparse opening gradually blooms, then returns to its first phrase.",
        "A short question and answer develops into a single long melody.",
        "Start with the hook, then thin the texture for a contrasting middle.",
        "Two linked phrases converge on the same final note.",
        "A rising theme returns one octave lower after a short turnaround.",
        "A long opening line gives way to a brief refrain played twice.",
        "Build the theme from a repeated note and a gentle downward leap.",
        "A familiar phrase comes back with a different chord under its last note.",
        "A stepwise tune widens into a single arch and settles back.",
        "Open with a short refrain and weave fragments of it through a longer second phrase."
    ]

    private static let phrasing = [
        "Let a common tone ring across the chord changes.",
        "Use open fifths and bring in the third at the cadence.",
        "Resolve suspended seconds by step at phrase endings.",
        "Shape each phrase with a small swell on its longest note.",
        "Link consecutive phrases with a short ascending pickup.",
        "Echo the last few notes of the tune in a lower register.",
        "Let the final note of each phrase carry into the next bar.",
        "Let the melody lean into a suspended fourth before resolving.",
        "Leave a small breath before the second phrase.",
        "Touch the upper neighbor of the main note before a cadence.",
        "Use a soft passing note between the longer tones.",
        "Give the first long note a rounded attack and a tapering tail.",
        "Lean gently on the penultimate note of the tune."
    ]

    // Original short verses. Rotate whole scenes instead of mixing unrelated lines.
    private static let verses = [
        SongWords(first: "最后那班车 绕过了海湾\n我把玻璃上的雾 擦去一半",
                  answer: "你在没擦的那半边\n用指尖 画了一只船",
                  chorus: "你看 远处那一盏\n从傍晚 一直等到船靠岸"),
        SongWords(first: "你从山的那一边寄来一朵云\n邮戳是昨夜的月亮",
                  answer: "我把信封垫在花盆下面\n今天它也开出一朵白",
                  chorus: "等它落进窗前那口井\n我就寄回一整天的晴朗"),
        SongWords(first: "梧桐把影子挪过了长椅\n书还停在你折起的那一页",
                  answer: "我把书签 往后移了一页\n让明天的风也读一遍",
                  chorus: "蝉声歇一歇 风也歇一歇\n让我把这一行 慢慢读给你听"),
        SongWords(first: "楼下的小店收起了雨棚\n水珠顺着布边排成一行",
                  answer: "你偏要踩进 最深的水洼\n溅得我鞋上也开了花",
                  chorus: "滴答 滴答 沿着石板响\n我们跟着它 一路唱回家"),
        SongWords(first: "早市的橘子滚出竹筐\n你追了几步 我弯下腰",
                  answer: "你把果皮 剥成小小的花\n摆在我单车的铃铛旁",
                  chorus: "我们一人分一半\n半个清晨 都是橘子的香"),
        SongWords(first: "打开抽屉 找到那张旧船票\n背面画着一座小小的桥",
                  answer: "我循着铅笔 淡淡的痕迹\n又在桥边画了两个家",
                  chorus: "桥下的水还往东流吗\n那只纸船 如今漂到了哪"),
        SongWords(first: "玻璃房里 第一株薄荷醒了\n推开窗 浓雾散成小小的河",
                  answer: "我剪下带露的 两片叶子\n一片放进你的玻璃杯",
                  chorus: "借一阵风 送到你桌上\n替我说一声 早安啊"),
        SongWords(first: "你在楼顶教我认星座\n每一条线 我都连错",
                  answer: "第二天那张 画错的星图\n被你贴在了 天花板上",
                  chorus: "错就错吧 那是我们的\n一只大鲸鱼 游过银河"),
        SongWords(first: "六点零五 厨房飘来米香\n门口放好 两只旧藤箱",
                  answer: "天边有一线 金黄的光\n你把手伸过去 说暖洋洋",
                  chorus: "走吧 趁天还没有亮\n去看那座山 慢慢穿上太阳"),
        SongWords(first: "铜铃晃过 石头铺的小巷\n谁家的白猫 占了车筐",
                  answer: "白猫翻了个身 打个哈欠\n又把脸埋进 一束花香",
                  chorus: "叮铃 叮铃 就让它睡吧\n今天多绕半里路又怎样"),
        SongWords(first: "我把车停在风车旁边\n一片麦浪 拍到脚尖",
                  answer: "我把耳朵 贴在车窗上\n一阵风吹来 一片金黄",
                  chorus: "你说这里离海很远\n可我也听见了潮水 一遍一遍"),
        SongWords(first: "衬衫口袋 还剩半张电影票\n恰好留下 那排靠窗的座号",
                  answer: "我把票根 放在灯光下\n想起散场时 你说的话",
                  chorus: "灯又亮了 你还在笑\n那个夏天 怎么也散不了"),
        SongWords(first: "谁忘了带走 一把红伞\n安静地靠在邮局门边",
                  answer: "我站在门口 假装看信\n等一个人 来认领那把伞",
                  chorus: "雨又下了 城里的路都变短\n能不能一起 走过这段"),
        SongWords(first: "手心的线 牵着一只纸燕\n寻了半天风 它忽然飞上天",
                  answer: "你一松手 我就追出好远\n跑过了开满花的院墙",
                  chorus: "高一点 再高一点\n让那条尾巴 扫过童年的屋檐"),
        SongWords(first: "旧唱针落在 一圈深蓝\n沙沙两声 就到了那年",
                  answer: "你赤着脚 踩着我的影子\n客厅的灯 晃得像月亮",
                  chorus: "再转一圈 就一圈\n让那支舞 多跳一小段"),
        SongWords(first: "天刚放晴 操场上还有水\n你跳过去 踏碎了云堆",
                  answer: "你鞋尖还挂着 一滴小雨\n又把半个蓝天 还给我",
                  chorus: "我数到三 你尽管往前飞\n那一整片天空 都跟着你追"),
        SongWords(first: "蛋糕店的灯 亮到很晚\n橱窗里多了 一轮月牙弯",
                  answer: "我把最后 一块留给你\n奶油上还有 星星两颗",
                  chorus: "熄掉蜡烛 再许个愿\n让这条街 今夜都尝到甜"),
        SongWords(first: "枕边传来 细碎的声音\n窗外是雪 压低了松林",
                  answer: "你把被角 悄悄拉过来\n那片松林 又安静一寸",
                  chorus: "轻轻 轻轻 等一等清晨\n我想先听清 你梦里的琴"),
        SongWords(first: "修表的师傅 摘下镜片\n说分针还会偶尔走偏",
                  answer: "你戴上它 又回头问我\n现在离开 还算不算早",
                  chorus: "就让它慢一点 慢一点\n给拥抱多留 几秒钟时间"),
        SongWords(first: "河堤上有人放起了烟花\n你的声音 一下被盖住啦",
                  answer: "你凑到我耳边 轻轻地说\n原来你叫的 是我的名字",
                  chorus: "再说一次吧 再说一次吧\n我看见你笑着 张开了嘴巴"),
        SongWords(first: "奶奶把青梅 装进玻璃罐\n一层是糖 一层是酸",
                  answer: "我拧开盖子 听见一声响\n像她喊我回家 吃晚饭",
                  chorus: "过完这个夏天 再尝一尝\n你看时间 也会把人变软"),
        SongWords(first: "打烊的花店 留下一枝白兰\n我把它别在 单车把手上",
                  answer: "等到清晨 花瓣落下来\n还在车铃里 藏了一片白",
                  chorus: "一路香 一路香\n整座小城 都在身后开了花"),
        SongWords(first: "风从球场那头 跑了过来\n吹开我藏在掌心的纸牌",
                  answer: "我把最后一张 塞给你\n这一次换我 来唱开场",
                  chorus: "输了就唱吧 唱到天色白\n反正这场游戏 随时能重来"),
        SongWords(first: "电车拐弯 经过旧广场\n拉琴的人 还在老地方",
                  answer: "你把下车铃 按早了一站\n说走回去吧 还能听一段",
                  chorus: "一开窗 旋律飞进车厢\n下一站到了 谁都不想下"),
        SongWords(first: "把满天的雨 收进一段录音\n连同你在伞下 打的喷嚏",
                  answer: "你在电话那边 又打了一个\n我连忙把它 也录下来",
                  chorus: "每次听到这里 我都会笑\n谁说雨天 只适合想念你"),
        SongWords(first: "天空刚挂好 新月的钩\n一艘小船 把岸推到身后",
                  answer: "你把船桨 搁在膝盖上\n让水替我们 选个方向",
                  chorus: "不问今晚 会划到哪一头\n只要你在船上 我就不急着走"),
        SongWords(first: "街角书店 摆着一张地图\n红色的笔 标满了去处",
                  answer: "我们在纸上 走了一下午\n脚边的猫 也去了一趟",
                  chorus: "你指向一片 空白的山谷\n笑着说 我们去画一条路"),
        SongWords(first: "我把围巾 留在北方\n一头还缠着 细小的霜",
                  answer: "你把它绕在 窗前的枝头\n那棵树像我 朝你招手",
                  chorus: "等到春风 吹绿那面墙\n替我把它 晒在老地方"),
        SongWords(first: "追着晚霞 跑上了山岗\n鞋带松了 裤脚沾满草香",
                  answer: "等回声一声一声 停下来\n你还在我耳边 轻轻地喊",
                  chorus: "喊一声吧 让山谷来唱\n我们的名字 一直响到月亮"),
        SongWords(first: "路灯下你用粉笔画了家\n左边有树 右边留给花",
                  answer: "夜里一场雨 洗去了屋顶\n你撑开伞 站在家门前",
                  chorus: "别急着走 还少两笔呀\n画个开着的门 等我们回家")
    ]
}
