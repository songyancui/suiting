import Foundation

/// Labels describe a confirmed instruction or a known rendering recipe, never an
/// analysis of a recording inferred from its title, cover, or position in history.
enum MusicTrait: String, Codable, CaseIterable, Hashable, Sendable {
    case piano, sparsePiano, noPiano, calm, brisk, instrumental, vocal, femaleVoice, maleVoice
    case guitar, strings, jazz, electronic, ambient, folk, classical, rock, drums, flute, bass

    var title: String { labels.0 }
    var cue: String { labels.1 }

    private var labels: (String, String) {
        switch self {
        case .piano:        return ("钢琴旋律", "突出钢琴旋律")
        case .sparsePiano:  return ("钢琴点缀", "钢琴仅作点缀")
        case .noPiano:      return ("无钢琴编配", "采用不含钢琴的编配")
        case .calm:         return ("舒缓节奏", "节奏舒缓")
        case .brisk:        return ("轻快节奏", "节奏轻快")
        case .instrumental: return ("纯音乐", "纯音乐")
        case .vocal:        return ("人声演唱", "加入人声演唱")
        case .femaleVoice:  return ("女声", "女声演唱")
        case .maleVoice:    return ("男声", "男声演唱")
        case .guitar:       return ("吉他", "加入吉他")
        case .strings:      return ("弦乐", "加入弦乐")
        case .jazz:         return ("爵士", "爵士风格")
        case .electronic:   return ("电子乐", "电子乐风格")
        case .ambient:      return ("氛围音乐", "氛围音乐风格")
        case .folk:         return ("民谣", "民谣风格")
        case .classical:    return ("古典", "古典风格")
        case .rock:         return ("摇滚", "摇滚风格")
        case .drums:        return ("鼓点", "突出鼓点")
        case .flute:        return ("笛声", "加入笛声")
        case .bass:         return ("贝斯", "加入贝斯")
        }
    }

    var group: String {
        switch self {
        case .piano, .sparsePiano, .noPiano: return "piano"
        case .calm, .brisk: return "tempo"
        case .instrumental, .vocal, .femaleVoice, .maleVoice: return "voice"
        case .guitar, .strings, .drums, .flute, .bass: return "instrument"
        case .jazz, .electronic, .ambient, .folk, .classical, .rock: return "style"
        }
    }

    // Keep compound terms together so “female vocals” is not also a match for “male”.
    private static let terms: [(MusicTrait, String)] = [
        (.femaleVoice, "女声(?:演唱|唱歌)?|女歌手|女主唱|female (?:vocals?|voices?|singers?)"),
        (.maleVoice, "男声(?:演唱|唱歌)?|男歌手|男主唱|male (?:vocals?|voices?|singers?)"),
        (.instrumental, "纯音乐|纯器乐|纯伴奏|只要伴奏|只听伴奏|独奏|instrumentals?"),
        (.vocal, "人声(?:演唱)?|歌声|演唱|唱歌|歌手|主唱|唱词|歌词|唱一首|来首歌|(?<=[不别])唱|vocals?|singing|singers?|lyrics"),
        (.piano, "钢琴|钢秦|pianos?"),
        (.calm, "舒缓|柔和|安静|放松|轻柔|平静|温柔|静谧|慢|缓和|放缓|降速|slow(?:er)?|calm|relaxing|softer|unhurried"),
        (.brisk, "轻快|欢快|活泼|有活力|动感|提速|振奋|快(?!乐)|upbeat|fast(?:er)?|brisk"),
        (.guitar, "吉他|吉它|guitars?"),
        (.strings, "弦乐|小提琴|中提琴|大提琴|strings?|violins?|violas?|cellos?"),
        (.jazz, "爵士|jazz(?:y)?"),
        (.electronic, "电子(?!鼓)|合成器|电音|electronic|edm|synth(?:esizer)?s?"),
        (.ambient, "氛围(?:音乐|乐|感)|环境音乐|ambient"),
        (.folk, "民谣|folk"),
        (.classical, "古典|classical"),
        (.rock, "摇滚|rock"),
        (.drums, "鼓(?!励|掌)|打击乐|bass drums?|drums?|percussion"),
        (.flute, "笛|flutes?"),
        (.bass, "贝斯|贝司|bass")
    ]

    private static let matcher = try! NSRegularExpression(pattern: "(?<![a-z])(?:" +
        terms.map { "(\($0.1))" }.joined(separator: "|") + ")(?![a-z])")
    private static let negative = try! NSRegularExpression(
        pattern: #"不想|不要|不用|不含|不带|不喜欢|不需要|不加|不放|不听|不$|讨厌|去掉|去除|取消|拿掉|避免|别|没有|无|\b(?:no|without|not|avoid|remove|drop|don't)\b"#)
    private static let less = try! NSRegularExpression(
        pattern: #"少|减弱|降低|弱化|淡化|不要太多|别太多|\b(?:less|fewer|reduce|little)\b"#)

    /// Parse just this turn. Never inherit a trait from an earlier adjustment here.
    static func fromNote(_ text: String) -> Set<MusicTrait> {
        let lower = text.lowercased()
        let input = lower.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? lower
        var result = Set<MusicTrait>()
        func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        for part in input.components(separatedBy: CharacterSet(charactersIn: "，。；！？,;.!?\n")) {
            let clause = part as NSString
            let hits = matcher.matches(in: part, range: NSRange(location: 0, length: clause.length))
            var previous = 0
            var rejecting = false
            for (index, hit) in hits.enumerated() {
                guard let key = terms.indices.first(where: { hit.range(at: $0 + 1).location != NSNotFound }) else { continue }
                var trait = terms[key].0
                let before = clause.substring(with: NSRange(location: previous, length: hit.range.location - previous))
                    .trimmingCharacters(in: .whitespaces)
                previous = NSMaxRange(hit.range)
                let end = index + 1 < hits.count ? hits[index + 1].range.location : clause.length
                let after = clause.substring(with: NSRange(location: previous, length: end - previous))
                    .trimmingCharacters(in: .whitespaces)
                let joined = ["", "、", "和", "或", "以及", "跟", "与", "and", "or"].contains(before)
                rejecting = matches(negative, before) || (joined && rejecting) ||
                    ["去掉", "不要", "不要了", "别加了", "太多了", "拿掉"].contains(after)
                let reduced = matches(less, before) ||
                    ["少", "再少", "弱一点", "轻一点", "淡一点", "仅作点缀", "太多"].contains(where: after.hasPrefix)
                if before.contains("恢复") || after.hasPrefix("恢复") { continue }
                if rejecting || reduced { result.remove(trait) }
                if trait == .piano && before.hasSuffix("纯") && !rejecting {
                    result = result.filter { $0.group != "voice" }
                    result.insert(.instrumental)
                }
                if trait == .piano && reduced {
                    trait = .sparsePiano
                } else if rejecting {
                    switch trait {
                    case .piano: trait = .noPiano
                    case .vocal: trait = .instrumental
                    case .calm where before.hasSuffix("太"): trait = .brisk
                    case .brisk where before.hasSuffix("太"): trait = .calm
                    default: continue
                    }
                } else if reduced { continue }
                if ["voice", "tempo", "piano"].contains(trait.group) {
                    result = result.filter { $0.group != trait.group }
                }
                result.insert(trait)
            }
        }
        return result
    }

    static func fromPiece(_ piece: Piece) -> Set<MusicTrait> {
        let recipe = piece.effectiveDirection
        var traits: Set<MusicTrait> = [.instrumental]
        if piece.viaFlash || piece.sunoID != nil {
            let prompt = piece.flashPrompt()
            // The standard intro mentions "instrumental opening" on songs and
            // "no vocals" on instrumentals. Lyrics are authoritative for this flag.
            traits = fromNote(prompt.caption).filter { $0.group != "voice" }
            if prompt.lyrics.isEmpty { traits.insert(.instrumental) }
            else if prompt.caption.hasPrefix("Soft intimate female vocal") { traits.insert(.femaleVoice) }
            else if prompt.caption.hasPrefix("Soft intimate male vocal") { traits.insert(.maleVoice) }
            else { traits.insert(.vocal) }
            if !traits.contains(where: { $0.group == "tempo" }) {
                if prompt.bpm <= 72 { traits.insert(.calm) }
                if prompt.bpm >= 96 { traits.insert(.brisk) }
            }
        }
        // The preview synthesizer implements only these two adjustments.
        if let piano = recipe.piano {
            traits = traits.filter { $0.group != "piano" }
            switch piano {
            case .more: traits.insert(.piano)
            case .less: traits.insert(.sparsePiano)
            case .off: traits.insert(.noPiano)
            }
        }
        if let feel = recipe.feel {
            traits = traits.filter { $0.group != "tempo" }
            traits.insert(feel == .calm ? .calm : .brisk)
        }
        return traits
    }
}
