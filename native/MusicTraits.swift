import Foundation

extension Direction {
    // A quiet player is still present. Keep dynamics and the absence of
    // an instrument separate from general advice about rushing the beat.
    enum DrumPart: String, Codable, Sendable {
        case clear, steady, soft, off

        // Tags corroborate a submitted part. The absence of a drum tag
        // by itself does not mean the listener asked for no drums.
        func isConsistent(with tags: Set<MusicTrait>) -> Bool {
            switch self {
            case .off: return !tags.contains(.drums)
            case .clear: return tags.contains(.drums) && !tags.contains(.restrainedRhythm)
            case .soft: return tags.contains(.restrainedRhythm) && !tags.contains(.drums)
            case .steady: return tags.isSuperset(of: [.drums, .restrainedRhythm])
            }
        }

        var cue: String {
            switch self {
            case .clear: return "突出鼓点"
            case .steady: return "鼓点清楚但别抢拍"
            case .soft: return "鼓点轻一点"
            case .off: return "不要鼓点"
            }
        }

        var traits: Set<MusicTrait> {
            switch self {
            case .clear: return [.drums]
            case .steady: return [.drums, .restrainedRhythm]
            case .soft: return [.restrainedRhythm]
            case .off: return []
            }
        }

        private static let player = #"(?:架子鼓|鼓点|鼓声|鼓组|鼓|打击乐)"#
        private static let en = #"(?:the )?(?:drums?|drum beat|drum kit|percussion)"#
        private static let ending = #"(?:一点点|一点儿?|一些|点|些|点儿|一些些|些许|了)?"#
        private static let softWords = #"(?:轻|轻柔|柔和|少|弱|小|小声|低|稀疏|简单|克制|淡|轻柔些|轻一档|轻声)"#
        private static let clearWords = #"(?:多|重|强|大|响|明显|突出|清楚|清晰|有力|鲜明|有存在感|扎实)"#
        private static func rule(_ pattern: String) -> NSRegularExpression {
            try! NSRegularExpression(pattern: "^(?:" + pattern + ")$")
        }
        private static let omit = rule(
            #"(?:不要|不用|别|不|别再|不再|无|没有|不想|去掉|拿掉|删掉|去除|移除|取消|关掉|禁止|避免|不喜欢|不听)(?:有|加|再加|放|用|听到|任何|出现|加入|来|保留|要|带|含)?"# + player +
            #"|"# + player + #"(?:不要了?|去掉|取消|关掉|拿掉|不要加|别加了?|停掉|静音)|(?:no |without |remove |avoid |drop |mute |do not add |don't add )"# + en)
        private static let quiet = rule(
            #"(?:只要|只加|只来|就加|来|要|加)一点点(?:的)?"# + player + "|" +
            #"(?:少|少加|少来|少用|减轻|减少|弱化|减弱|降低|压低|调低|淡化|轻一点的?|加一点轻柔的?)"# + ending + player +
            #"|(?:让|把|将)?"# + player + #"(?:再|稍微|稍|更|调|再调|声音|音量|要|放|变|改|收|来)?(?:再|调|稍微)?"# + softWords + ending +
            #"|(?:轻柔的?|轻|轻轻的|柔和的?|微弱的?)"# + player +
            #"|(?:不要|别)(?:太多|太重|太响|太强|太密|太抢|太突出)(?:的)?"# + player +
            #"|"# + player + #"(?:不要|别|不能|不)(?:太|这么|那么)?(?:抢拍|抢节奏|抢戏|抢(?:主)?旋律|密|多|大|响|重|强|突出)"# +
            #"|(?:别让|不要让|不要)"# + player + #"(?:太|这么)?(?:抢拍|抢戏|太响|太重)"# +
            #"|(?:soft|gentle|light|quieter|lighter|softer|quiet|subtle|fewer|less|reduce|lower|sparse) "# + en +
            #"|(?:make |keep )?"# + en + #" (?:a little )?(?:softer|lighter|quieter|soft|quiet|gentle|subtle|sparse)"#)
        private static let strong = rule(
            #"(?:恢复|加回|加回来|重新加|重新加上|还是要|加|加点|加上|加入|增加|加强|增强|突出|保留|多加|多|多来|来|要|保留一点|清楚的?|清晰的?|明显的?|强烈的?)?"# + ending + player +
            #"|(?:让|把|将)?"# + player + #"(?:声音|音量)?(?:再|要|更|来|调|加|稍微|变|再来)?"# + clearWords + ending +
            #"|"# + player + #"(?:加回来|加上|恢复|加强|加重|更近一点|明显些|突出些)"# +
            #"|(?:add |bring back |more |clear |prominent |strong |stronger |louder |punchy )?"# + en +
            #"|(?:make |bring )?"# + en + #" (?:clearer|louder|stronger|more prominent|up front|forward)"#)
        private static let held = rule(
            player + #"(?:要|更|再)?(?:清晰|清楚|明显|突出|有力|稳|稳定|明确|清晰一点|清楚一点)(?:但|但是|又|可)?(?:别|不要|不|不能)(?:抢拍|抢戏|抢节奏|抢(?:主)?旋律|盖过(?:主)?旋律|太密|太重|太响)"# +
            #"|(?:clear|steady|prominent) drums? (?:but |and )?(?:don't rush|without rushing|not busy|keep it simple)"#)

        // "鼓再猛一点" changes the kit, not the band's intensity. Match
        // whole commands, never a passing reference to a drum or a lyric.
        private static let kit = #"(?:我想(?:要|让)|帮我|请)?(?:只)?(?:把|让|将)?"# + player +
            #"(?:的)?(?:声音|音量|力度)?(?:再|稍微|稍|更|再稍微)?(?:调得?|变得?|来|放|打得?)?"#
        private static let punch = rule(
            kit + #"(?:猛|狠|炸|有劲|有冲击力|有力度|给力|有力道|加重|加强|更有冲击力)"# + ending +
            #"|"# + kit + #"(?:不要|别)(?:再)?(?:太|这么|那么|过于)(?:轻|软|弱|小声|小|淡|少|轻柔)"# +
            #"|(?:punchier|harder|more powerful) "# + en +
            #"|(?:make |give )?"# + en + #" (?:punchier|hit harder|(?:need |needs )?more punch)"#)
        private static let ease = rule(
            kit + #"(?:收一?[点些]|收敛一?[点些]|减弱一?[点些]?|压一?[点些]|往后收一?[点些]|轻一点点)"# +
            #"|"# + kit + #"(?:不要|别)(?:再)?(?:太|这么|那么|过于)?(?:猛|炸|狠|吵|抢|抢耳|抢眼|抢镜)"# +
            #"|(?:don't |do not )make "# + en + #" (?:so |too )(?:heavy|strong|loud)"#)

        static func spokenLevel(_ raw: String) -> Self? {
            let text = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(text.startIndex..., in: text)
            if punch.firstMatch(in: text, range: range) != nil { return .clear }
            if ease.firstMatch(in: text, range: range) != nil { return .soft }
            return nil
        }

        // Descriptions of what went wrong carry the opposite polarity
        // from commands. In particular "太轻了" asks for a clearer beat.
        private static let tooLoud = rule(
            player + #"(?:的)?(?:声音|音量|力度)?(?:还是|还)?(?:太|有点太?|有些太?|过于|特别|比较)(?:抢(?:戏|耳|眼|镜|人声|主旋律)?|吵|闹|重|猛|狠|强|响|大声|大|炸|密|多|突出|明显|喧宾夺主)(?:了|啦)?|"# +
            player + #"(?:把)?(?:盖过|盖住|压过|压住|抢了?)(?:了)?(?:"# + NamedMix.instrument + #"|主旋律|旋律|人声|主唱|主奏|歌声)了?|"# +
            player + #"把(?:"# + NamedMix.instrument + #"|主旋律|旋律|人声|主唱|主奏|歌声)(?:都)?(?:盖过|盖住|压过|压住)了?|"# +
            en + #" (?:is |are )?(?:too loud|too heavy|overpowering|too busy)"#)
        private static let tooQuiet = rule(
            player + #"(?:的)?(?:声音|音量|力度)?(?:还是|还)?(?:(?:太|有点太?|有些太?|过于)(?:轻|小声|小|弱|软|淡|少)|不够(?:清楚|清晰|有力|有劲|有冲击力|猛|重|强|明显|响|突出)|(?:几乎)?听不(?:清|见|到))了?|"# +
            #"(?:几乎)?听不(?:清|见|到)"# + player + "|" + en + #" (?:is |are )?(?:too quiet|too soft|too faint)"#)
        private static let rushed = rule(player + #"(?:有点|太|总是|一直在?)?抢(?:拍|节奏)了?"#)

        static func reaction(_ text: String) -> String? {
            let range = NSRange(text.startIndex..., in: text)
            if tooLoud.firstMatch(in: text, range: range) != nil { return Self.soft.cue }
            if tooQuiet.firstMatch(in: text, range: range) != nil { return Self.clear.cue }
            if rushed.firstMatch(in: text, range: range) != nil { return "别抢拍" }
            return nil
        }

        static func paceOnly(_ text: String) -> Bool {
            guard text.contains("鼓") || text.contains("打击") else { return false }
            return text.range(of: #"^(?:(?:不要|别|不能|不)(?:让)?(?:架子鼓|鼓点?|鼓声|打击乐)|(?:架子鼓|鼓点?|鼓声|打击乐)(?:不要|别|不能|不))(?:再)?抢(?:拍|节奏|(?:主)?旋律)$"#,
                              options: .regularExpression) != nil
        }

        static func parse(_ raw: String) -> Self? {
            guard raw.contains("鼓") || raw.contains("打击乐") ||
                  raw.localizedCaseInsensitiveContains("drum") || raw.localizedCaseInsensitiveContains("percussion")
            else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !Direction.isSubject(text), !Direction.hasSections(text), !paceOnly(text) else { return nil }
            let value = text.replacingOccurrences(of: #"^(?:(?:但(?:是)?|不过|还是|改成|改为|请|帮我|全曲|整首|please |but )\s*)"#,
                with: "", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "吧。!！."))
            let range = NSRange(value.startIndex..., in: value)
            for (mode, pattern) in [(Self.off, omit), (.steady, held), (.soft, quiet), (.clear, strong)] {
                if pattern.firstMatch(in: value, range: range) != nil { return mode }
            }
            return spokenLevel(value)
        }
        static func restraint(_ raw: String) -> Bool {
            ["别抢拍", "不要抢拍", "不抢拍", "但别抢拍", "但不要抢拍", "伴奏节奏克制", "节奏克制",
             "don't rush", "do not rush", "keep it simple"].contains(raw.lowercased())
        }

        // Dictation may join a cast, a drum instruction and an ending
        // qualification. Split only when the middle is a complete command.
        static func splitSpoken(_ part: String) -> [String] {
            guard part.contains("鼓") || part.contains("打击乐") else { return [part] }
            let raw = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Direction.isSubject(raw), !Direction.hasSections(raw), parse(raw) == nil else { return [part] }
            let voice = #"(?:纯音乐|不要人声|(?:英文|英语|粤语|国语|普通话|中文)?[男女]声)"#
            let lead = #"(?:钢琴多一点|钢琴主奏|钢琴伴奏|吉他主奏|吉他伴奏|大提琴主奏|小提琴主奏)"#
            var mid = raw
            var before = [String](), after = [String]()
            for _ in 0..<2 {
                guard let cut = mid.range(of: "^(?:" + voice + "|" + lead + ")", options: .regularExpression) else { break }
                before.append(String(mid[cut]))
                mid = String(mid[cut.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            if paceOnly(mid) { return before + [mid] }
            for _ in 0..<2 {
                guard let cut = mid.range(of: "(?:" + voice + "|" + lead + "|(?:但)?(?:别|不要)抢拍)$", options: .regularExpression) else { break }
                after.insert(String(mid[cut]), at: 0)
                mid = String(mid[..<cut.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            guard !before.isEmpty || !after.isEmpty, parse(mid) != nil else { return [part] }
            return before + [mid] + after
        }
    }

    var drumPart: DrumPart? {
        let parts = MusicInstruction.clauses(request, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n"))
        guard let part = parts.compactMap(DrumPart.parse).last else { return nil }
        return part == .clear && parts.contains(where: DrumPart.restraint) ? .steady : part
    }

    var hasSectionDrums: Bool {
        guard Self.hasSections(request) else { return false }
        return MusicInstruction.clauses(request, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n")).contains {
            guard !Self.isSubject($0), Self.hasSections($0),
                  $0.range(of: #"鼓(?!掌|励)|打击乐|(?i:\b(?:drums?|percussion)\b)"#, options: .regularExpression) != nil
            else { return false }
            guard let cue = SectionCue($0) else { return true }
            return !cue.omitted.contains(.drums)
        }
    }
}

/// Shared vocabulary for saved arrangements and the local generator's
/// specified backing. Both use the same stable instrument names on disk.
enum InstrumentPart: String, Codable, Sendable {
    case piano = "钢琴", guitar = "吉他", electricGuitar = "电吉他"
    case violin = "小提琴", cello = "大提琴", flute = "长笛"
    case viola = "中提琴", bass = "贝斯", strings = "弦乐"

    init?(_ name: String) {
        switch name.lowercased() {
        case "piano": self = .piano
        case "guitar", "acoustic guitar", "吉它", "原声吉他", "木吉他": self = .guitar
        case "electric guitar": self = .electricGuitar
        case "violin": self = .violin
        case "cello": self = .cello
        case "flute": self = .flute
        case "viola": self = .viola
        case "bass": self = .bass
        case "strings": self = .strings
        default:
            guard let value = Self(rawValue: name) else { return nil }
            self = value
        }
    }

    // "Guitar leads" leaves the rest of the ensemble open. It is neither
    // a guitar solo nor an invitation to invent a complete pair.
    struct Role: Codable, Hashable, Sendable {
        let part: InstrumentPart
        let lead: Bool
        var cue: String { part.rawValue + (lead ? "主奏" : "伴奏") }
        var trait: MusicTrait { !lead && part == .piano ? .sparsePiano : part.trait }

        init?(_ direction: Direction) {
            guard !direction.request.isEmpty else { return nil }
            var named: InstrumentPart?
            var melody = false
            for clause in MusicTrait.globalClauses(in: direction.request).components(separatedBy: "，") {
                if MusicTrait.isSolo(clause) { return nil }
                let first = Direction.roleInstrument(in: clause, lead: true)
                guard let name = first ?? Direction.roleInstrument(in: clause, lead: false),
                      let instrument = InstrumentPart(name) else { continue }
                guard named == nil else { return nil }
                named = instrument
                melody = first != nil
            }
            guard let named else { return nil }
            part = named
            lead = melody
        }
    }

    var trait: MusicTrait {
        switch self {
        case .piano: return .piano
        case .guitar, .electricGuitar: return .guitar
        case .flute: return .flute
        case .bass: return .bass
        case .violin, .cello, .viola, .strings: return .strings
        }
    }
}

/// A replacement names two players, but only the destination is a positive
/// musical request. Keep the distinction through playback and journal replay.
struct InstrumentReplacement {
    let source, target: InstrumentPart
    let cancelled: Bool
    let role: String?

    private static let name = "(" + Direction.NamedMix.instrument + ")"
    private static let part = name + #"(主奏|领奏|主旋律|伴奏|铺底|独奏| lead| backing| accompaniment| solo)?"#
    private static let negative = #"(不要|不必|不用|别|不要再|别再|don't |don’t |do not |never )?"#
    private static let forms: [(NSRegularExpression, Bool)] = [
        (#"(?:把|将)?"# + part + #"\s*(?:替换成|替换为|换成|换为|换回|改回|改成|改为|改用|换用)\s*"# + name, false),
        (#"(?:用|改用|换用)?"# + part + #"\s*(?:来)?(?:代替|替代|替换掉?|换掉|取代)\s*"# + name, true),
        (#"(?:replace|swap|switch|change) (?:(?:the|an?) )?"# + part + #" (?:with|for|to) (?:(?:the|an?) )?"# + name, false),
        (#"(?:use |play )?(?:(?:the|an?) )?"# + part + #" instead of (?:(?:the|an?) )?"# + name, true)
    ].map { (try! NSRegularExpression(pattern: #"^(?:请|麻烦|能不能|可以|可不可以|能否|please |can you |could you )?(?:帮我|给我)?(?:以后|再|然后|then )?"# +
        negative + $0.0 + #"(?:了|吧|吗|就好)?[?？]?$"#), $0.1) }

    init?(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard text.contains("换") || text.contains("改") || text.contains("代") || text.contains(" ") else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        let line = text as NSString
        for (pattern, reversed) in Self.forms {
            guard let match = pattern.firstMatch(in: text, range: range),
                  let a = InstrumentPart(line.substring(with: match.range(at: 2))),
                  let b = InstrumentPart(line.substring(with: match.range(at: 4))) else { continue }
            source = reversed ? b : a
            target = reversed ? a : b
            cancelled = a == b || match.range(at: 1).location != NSNotFound
            if match.range(at: 3).location == NSNotFound { role = nil }
            else {
                switch line.substring(with: match.range(at: 3)) {
                case "主奏", "领奏", "主旋律", " lead": role = "主奏"
                case "独奏", " solo": role = "独奏"
                default: role = "伴奏"
                }
            }
            return
        }
        return nil
    }

    // Dictation often puts a pause between “不要钢琴了” and “换成吉他”.
    // Join only two complete clauses, never a quoted or section-specific cue.
    private static let remove = try! NSRegularExpression(pattern: #"^(?:不要|不用|去掉|拿掉|换掉|(?:我)?以前喜欢)"# + name + "了?$")
    private static let add = try! NSRegularExpression(pattern: #"^(?:换成|改成|改用|换用|换为|改为)"# + name + "$")
    private static let exchange = try! NSRegularExpression(pattern:
        "^" + negative + "(?:请把|请|把)?" + name + "(?:和|与|跟)" + name + "(?:互换|对调|交换|调换)(?:一下)?$")
    private static let englishExchange = try! NSRegularExpression(pattern:
        "^" + negative + "swap (?:the )?" + name + " and (?:the )?" + name + "$")
    static func exchange(in raw: String) -> Set<InstrumentPart>? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let english = text.contains("swap ")
        guard english || text.contains("换") || text.contains("对调"),
              let hit = (english ? englishExchange : exchange).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let a = InstrumentPart((text as NSString).substring(with: hit.range(at: 2))),
              let b = InstrumentPart((text as NSString).substring(with: hit.range(at: 3))) else { return nil }
        return hit.range(at: 1).location == NSNotFound && a != b ? [a, b] : []
    }
    static func joined(_ clauses: [String]) -> [String] {
        var result = [String]()
        for clause in clauses {
            let text = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            if let previous = result.last, Direction.hasSections(previous) || Direction.hasSections(text),
               let combined = Direction.SectionReplacement.join(previous, text) {
                result[result.count - 1] = combined
                continue
            }
            guard let previous = result.last, text.hasPrefix("换") || text.hasPrefix("改"),
                  let target = add.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let source = remove.firstMatch(in: previous, range: NSRange(previous.startIndex..., in: previous))
            else {
                if text.hasPrefix("换掉"), let name = InstrumentPart(String(text.dropFirst(2))) {
                    result.append("去掉" + name.rawValue)
                } else { result.append(text) }
                continue
            }
            result[result.count - 1] = (previous as NSString).substring(with: source.range(at: 1)) +
                "换成" + (text as NSString).substring(with: target.range(at: 1))
        }
        return result
    }
}

/// Labels describe a confirmed instruction or a known rendering recipe, never an
/// analysis of a recording inferred from its title, cover, or position in history.
enum MusicTrait: String, Codable, CaseIterable, Hashable, Sendable {
    case piano, sparsePiano, noPiano, calm, brisk, instrumental, vocal, femaleVoice, maleVoice
    case guitar, strings, jazz, electronic, ambient, folk, classical, rock, drums, flute, bass
    case melodic, restrainedRhythm, metal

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
        case .metal:        return ("重金属", "重金属风格")
        case .drums:        return ("鼓点", "突出鼓点")
        case .flute:        return ("笛声", "加入笛声")
        case .bass:         return ("贝斯", "加入贝斯")
        case .melodic:      return ("主旋律清晰", "主旋律清晰")
        case .restrainedRhythm: return ("节奏克制", "伴奏节奏克制")
        }
    }

    var group: String {
        switch self {
        case .piano, .sparsePiano, .noPiano: return "piano"
        case .calm, .brisk: return "tempo"
        case .instrumental, .vocal, .femaleVoice, .maleVoice: return "voice"
        case .guitar, .strings, .drums, .flute, .bass: return "instrument"
        case .jazz, .electronic, .ambient, .folk, .classical, .rock, .metal: return "style"
        case .melodic: return "melody"
        case .restrainedRhythm: return "rhythm"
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
        // Guitar construction and piano registers aren't extra players.
        (.strings, #"弦乐|小提琴|中提琴|大提琴|strings|string(?![ -]+(?:(?:acoustic|classical|electric)[ -]+)?guitars?\b)|violins?|violas?|cellos?"#),
        (.jazz, "爵士|jazz(?:y)?"),
        // "Add electronic noise" requests a texture, not a switch from
        // the current band to a new genre.
        (.electronic, #"电子(?!鼓|噪[音声]|音效|音色)|合成器|电音|electronic(?!\s+(?:noise|effects?|textures?)\b)|edm|synth(?:esizer)?s?"#),
        (.ambient, "氛围(?:音乐|乐|感)|环境音乐|ambient"),
        (.folk, "民谣|folk"),
        (.classical, "古典|classical"),
        (.metal, #"重金属(?!感|材料|污染|元素)|金属乐|(?:heavy[ -])?metal"#),
        (.rock, "硬?摇滚|(?:hard[ -])?rock"),
        (.drums, "鼓(?!励|掌)(?:点|声|组)?|打击乐|bass drums?|drums?|percussion"),
        (.flute, "笛|flutes?"),
        (.bass, #"贝斯|贝司|bass(?![ -]+(?:clarinets?|notes?|register|clef)\b)"#),
        (.melodic, "(?<!没)有旋律|旋律感强|(?:主)?旋律(?:清晰|清楚|突出|鲜明|抓耳|好记|易记|优美)|(?:清晰|清楚|突出|鲜明|好记|易记|优美|可(?:以)?哼唱)(?:的)?(?:主)?旋律|melodic|(?:hummable|memorable|clear) (?:main )?melody"),
        (.restrainedRhythm, "(?:伴奏|节奏)(?:要|更|再)?克制|(?:别|不要|不能|不|避免|勿)(?:再|互相)?抢(?:拍|节奏)|(?:restrained|unobtrusive) (?:rhythm|pulse)")
    ]

    // A time word can introduce any recognized musical cue, not just the
    // original piano and singer shortcuts. Keep this vocabulary in one place.
    static let cuePattern = "(?i:" + terms.map(\.1).joined(separator: "|") + ")(?![a-zA-Z])"
    private static let matcher = try! NSRegularExpression(pattern: "(?<![a-z])(?:" +
        terms.map { "(\($0.1))" }.joined(separator: "|") + ")(?![a-z])")
    // Retain the actual instrument name and role in a compound phrase such
    // as “爵士吉他主奏”. A broad guitar tag alone cannot restore either.
    private static let genreWords = try! NSRegularExpression(pattern:
        "(?<![a-z])(?:" + terms.filter { $0.0.group == "style" }.map(\.1).joined(separator: "|") +
        ")(?![a-z])(?:风格)?(?:的)?", options: .caseInsensitive)

    static func removingGenre(from text: String) -> String {
        genreWords.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                           withTemplate: "").trimmingCharacters(in: .whitespaces)
    }
    private static let negative = try! NSRegularExpression(
        pattern: #"不想|不要|不用|不含|不带|不喜欢|不需要|不加|不放|不听|不$|讨厌|去掉|去除|取消|拿掉|避免|禁止|(?<!特)别|没有|无|\b(?:no|without|not|avoid|remove|drop|don't)\b"#)
    private static let less = try! NSRegularExpression(
        pattern: #"少|减弱|降低|弱化|淡化|不要太多|别太多|\b(?:less|fewer|reduce|little)\b"#)
    private static let separators = CharacterSet(charactersIn: "，。；！？,;.!?\n")
    // Match a complete double negative only. “不要加钢琴” and a song
    // called “别把钢琴拿掉” must never pass through this rule.
    private static let retained = try! NSRegularExpression(pattern:
        #"^(?:请)?(?:不要|别|不用)(?:再)?(?:(?:去掉|去除|拿掉|移除|取消|删掉)(.+?)|(?:把|将)?(.+?)(?:去掉|去除|拿掉|移除|取消|删掉))(?:了|吧)?$"#)
    private static let retainable = try! NSRegularExpression(pattern:
        #"^(?:"# + Direction.NamedMix.instrument + #"|鼓点?|打击乐|女声|男声|人声|歌声|主唱)(?:主奏|伴奏|铺底)?$"#)

    static func keptPart(_ clause: String) -> String? {
        let value = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hit = retained.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
        let range = hit.range(at: 1).location == NSNotFound ? hit.range(at: 2) : hit.range(at: 1)
        let part = (value as NSString).substring(with: range)
        guard retainable.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil else { return nil }
        return part
    }
    // Explicit solo with an optional description of tone. This is narrower
    // than “has piano”, and survives a later tempo or instrumental edit.
    private static let solo = try! NSRegularExpression(pattern:
        #"^(?:换成|改成|改为)?(?:(?:我)?(?:只要|只想听|只听|仅用|只有|只用|只留|只保留|纯)(?:轻柔|温柔|柔和|舒缓|安静|清澈|温暖|简单)?的?(?:原声|木|电)?(?:钢琴|吉他|吉它|小提琴|大提琴|长笛)(?:独奏)?|(?:钢琴|(?:原声|木|电)?吉他|小提琴|大提琴|长笛)独奏|(?:(?:solo|only) (?:piano|guitar)|(?:piano|guitar) (?:solo|only)))$"#, options: .caseInsensitive)

    static func isSolo(_ clause: String) -> Bool {
        solo.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)) != nil
    }

    // A backing part is not a request to feature the piano or to play
    // only a few notes. Preserve the user's arrangement in the caption.
    private static let backingPiano = try! NSRegularExpression(pattern:
        #"(?:钢琴|钢秦)(?:只|仅|轻轻)?(?:担任|负责|用来|做|作|作为|放在|在|来|当)?(?:伴奏|铺底|伴随|背景|衬托)|(?:伴奏|铺底)(?:用|交给|由|换成|改成)(?:钢琴|钢秦)|\b(?:backing piano|piano (?:accompaniment|in the background|backing))\b"#,
        options: .caseInsensitive)

    static func pianoAccompanies(_ text: String) -> Bool {
        backingPiano.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // Recognize the intensity of a single piano cue independently of its
    // role. A quieter accompaniment is still an accompaniment, not a mute.
    private static let quieter = try! NSRegularExpression(pattern:
        #"(?:轻|小声|弱|淡|小|低|少)(?:一?[点些]|一点儿|一些些)$|(?:再|更|调|放)(?:轻|小声|弱|淡|小|低|少)$|(?:不要|别)太(?:多|响|大)|减弱|减小|降低|调低|调小|弱化|淡化|少放|少加|少来|\b(?:quieter|softer|less|lower|reduce|turn down)\b"#,
        options: .caseInsensitive)
    private static let louder = try! NSRegularExpression(pattern:
        #"(?:明显|清楚|突出|响|大声|强|重|大|高|多)(?:一?[点些]|一点儿|一些些)$|(?:再|更|调|放)(?:明显|清楚|突出|响|大声|强|重|大|高|多)$|加强|增大|提高|调高|调大|多放|多加|多来|\b(?:louder|more|raise|increase|turn up)\b"#,
        options: .caseInsensitive)

    static func pianoLevel(_ text: String) -> Direction.Piano? {
        guard !text.isEmpty else { return nil }
        let modifier = text.replacingOccurrences(of: #"的?钢[琴秦](?:伴奏|铺底)?$"#, with: "", options: .regularExpression)
        let range = NSRange(modifier.startIndex..., in: modifier)
        if quieter.firstMatch(in: modifier, range: range) != nil { return .less }
        if louder.firstMatch(in: modifier, range: range) != nil { return .more }
        return nil
    }

    static func preferences(_ instruction: MusicInstruction) -> (traits: Set<Self>, excluded: Set<Self>) {
        guard instruction.scope != .session else { return ([], []) }
        // A role edit concerns the balance of this arrangement. In particular
        // "softer accompaniment" says nothing about tempo or a favorite player.
        let preference = instruction.preferenceText
        let input = Direction.currentEdit(preference) ?? preference
        // "女声开头就唱" names a singer. "人声早点进" by itself adjusts
        // timing only, and must not become a second vote for a singer.
        let parts = input.components(separatedBy: separators).flatMap(Direction.splitSingerForm)
            .flatMap(Direction.DrumPart.splitSpoken)
        let subject = Direction.isSubject(input)
        let musical = InstrumentReplacement.joined(parts).compactMap { clause -> String? in
            if subject && MusicInstruction.isDrumComment(clause) { return nil }
            if ACEControls.parse(clause) != nil { return nil }
            if let edit = Direction.VocalOpening.parse(clause) { return edit.singer }
            return clause
        }.joined(separator: "，")
        let text = globalClauses(in: musical).components(separatedBy: separators)
            .filter { part in
                if Direction.RoleEdit(part) != nil { return false }
                if instruction.scope != .preference, keptPart(part) != nil { return false }
                guard let mix = Direction.NamedMix(part) else { return true }
                // A complaint about a quiet part, a comparison or a request
                // to preserve it must never become a vote for tempo or removal.
                guard mix.name != "人声", mix.other == nil, mix.action != .keep, mix.action != .normal else { return false }
                if instruction.scope == .preference { return true }
                // Preserve simple standalone piano controls and their legacy
                // journal tags. Bound role changes are handled in the player.
                return mix.name == "钢琴" && mix.lead == nil && pianoLevel(part) != nil &&
                    !fromNote(part).contains(where: { $0.group == "tempo" })
            }.joined(separator: "，")
        var parsed = parse(text)
        // In a correction ("摇滚，改成民谣") retain only the final genre.
        // A list of explicitly liked genres can still contain several.
        if parsed.traits.filter({ $0.group == "style" }).count > 1,
           let last = text.components(separatedBy: separators).last,
           last.range(of: #"^(?:再|还是|但)?(?:换成|改成|改为|换为|换|改)"#, options: .regularExpression) != nil {
            let chosen = fromNote(last).filter { $0.group == "style" }
            if chosen.count == 1 {
                parsed.traits = parsed.traits.filter { $0.group != "style" }.union(chosen)
            }
        }
        // The raw request suppresses the automatic singer on light music.
        // Preserve that choice when the journal later rebuilds short cues.
        // A singer, language or specific passage wins. A count by itself
        // does not turn "light music" into a request for vocals.
        let hasPassage = parts.contains { Direction.hasSections($0) && Direction.VocalForm.parse($0) == nil }
        if !hasPassage, Direction.voice(in: parsed.traits) == nil,
           text.range(of: #"(?i)(?:^|[，,。；;])\s*(?:(?:我)?喜欢|来点|来首|想听|只听|只要)?(?:有旋律的|舒缓的?|轻柔的?|安静的?)?(?:轻音乐|light music)\s*(?:$|[，,。；;])"#,
                      options: .regularExpression) != nil,
           Direction().adjustFlash(text).vocalLanguage == nil {
            parsed.traits.insert(.instrumental)
        }
        // A relative step says which way to move from a particular song,
        // not where the listener's preferred tempo lies.
        if Direction.relativeTempo(text) && instruction.scope == .automatic {
            parsed.traits = parsed.traits.filter { $0.group != "tempo" }
        }
        // A one-off omission is not a lasting veto, even after several plays.
        if instruction.scope == .preference { parsed.excluded.formUnion(parsed.rejectedSingers) }
        return (parsed.traits, instruction.scope == .preference ? parsed.excluded : [])
    }

    private static func localEnding(_ clause: String) -> Bool {
        guard clause.contains("唱完") || clause.contains("尾奏") else { return false }
        return Direction.outroPlayer(clause) != nil || Direction.hasTimedOutro(in: clause)
    }

    /// A late piano entry or a faster chorus does not express an overall
    /// preference for prominent piano or fast music. Keep the other clauses.
    static func globalClauses(in text: String) -> String {
        // Titles may contain both punctuation and musical terms. A quote in
        // a submitted caption is still a title when it returns as feedback.
        let clean = MusicInstruction.unquoted(text)
        let clauses = clean.components(separatedBy: separators)
        let global = clauses.filter { !Direction.isSubject($0) && !Direction.hasSections($0) && !localEnding($0) }
        return global.count == clauses.count ? clean : global.joined(separator: "，")
    }

    static func learnable(from text: String) -> Set<MusicTrait> {
        fromNote(globalClauses(in: text))
    }

    static func band(in traits: Set<MusicTrait>) -> MusicTrait? {
        if traits.contains(.metal) { return .metal }
        return traits.contains(.rock) ? .rock : nil
    }

    /// Parse just this turn. Never inherit a trait from an earlier adjustment here.
    static func fromNote(_ text: String) -> Set<MusicTrait> {
        parse(text).traits
    }

    // A rejected voice is a constraint on this request. Do not turn "no
    // male singer" into a positive vote for a female singer in the journal.
    static func parse(_ text: String) -> (traits: Set<Self>, excluded: Set<Self>, rejectedSingers: Set<Self>) {
        let lower = MusicInstruction.unquoted(text).lowercased()
        let input = lower.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? lower
        var result = Set<MusicTrait>()
        var excluded = Set<MusicTrait>()
        var rejectedSingers = Set<MusicTrait>()
        var instrumentsOnly = false
        func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        var previousDrum: Direction.DrumPart?
        for raw in input.components(separatedBy: separators).flatMap(Direction.DrumPart.splitSpoken) {
            // "不要民谣摇滚" rejects a combination, not all folk and rock.
            if Piece.BandColor.veto(raw) != nil { continue }
            if Direction.DrumPart.paceOnly(raw) {
                result.insert(.restrainedRhythm)
                continue
            }
            if let drum = Direction.DrumPart.parse(raw) {
                if previousDrum?.traits.contains(.restrainedRhythm) == true { result.remove(.restrainedRhythm) }
                previousDrum = drum
                result.remove(.drums)
                if drum == .off { excluded.insert(.drums) }
                else { excluded.remove(.drums); result.formUnion(drum.traits) }
                continue
            }
            // How many times to sing a chorus is not a request for a
            // singer. In particular "lyrics" must not erase a named voice.
            if Direction.isSubject(raw) || Direction.VocalForm.parse(raw) != nil || localEnding(raw) ||
                Direction.PartPace(raw) != nil || InstrumentReplacement.exchange(in: raw) != nil { continue }
            let mix = Direction.NamedMix(raw)
            if mix?.name == "人声" { continue }
            let part: String
            if let edit = InstrumentReplacement(raw) {
                if edit.cancelled { continue }
                result.remove(edit.source.trait)
                if edit.source == .piano { result.remove(.sparsePiano) }
                part = edit.target.rawValue + (edit.role ?? "")
            } else {
                part = mix?.limitCue ?? keptPart(raw) ?? Direction.topicExclusion(raw) ?? Direction.languageClause(raw)
            }
            if isSolo(part.trimmingCharacters(in: .whitespaces)) { instrumentsOnly = true }
            let clause = part as NSString
            let hits = matcher.matches(in: part, range: NSRange(location: 0, length: clause.length))
            var previous = 0
            var rejecting = false
            var reduced = false
            for (index, hit) in hits.enumerated() {
                guard let key = terms.indices.first(where: { hit.range(at: $0 + 1).location != NSNotFound }) else { continue }
                var trait = terms[key].0
                let contextStart = previous
                let before = clause.substring(with: NSRange(location: previous, length: hit.range.location - previous))
                    .trimmingCharacters(in: .whitespaces)
                previous = NSMaxRange(hit.range)
                let end = index + 1 < hits.count ? hits[index + 1].range.location : clause.length
                let after = clause.substring(with: NSRange(location: previous, length: end - previous))
                    .trimmingCharacters(in: .whitespaces)
                let joined = ["", "、", "和", "或", "以及", "跟", "与", "and", "or"].contains(before)
                // Between two subjects, a bare modifier belongs to the second one.
                // “钢琴不要鼓点” keeps the piano, while “钢琴不要了” removes it.
                let tail = index == hits.count - 1 ? after : ""
                let roleTail = trait == .piano && !tail.isEmpty
                    ? tail.replacingOccurrences(of: #"^(?:伴奏|铺底|主奏|领奏)"#, with: "", options: .regularExpression)
                    : tail
                rejecting = matches(negative, before) || (joined && rejecting) ||
                    ["去掉", "不要", "不要了", "别加了", "拿掉", "取消"].contains(roleTail)
                // "a little slower" scales a tempo step. "little piano"
                // still asks for a quieter instrument.
                let smallStep = trait.group == "tempo" && before.hasSuffix("a little")
                reduced = (!smallStep && matches(less, before)) || (joined && reduced) ||
                    ["少", "再少", "弱一点", "轻一点", "淡一点", "仅作点缀", "太多", "减弱", "降低"].contains(where: tail.hasPrefix) ||
                    (trait == .piano && !rejecting && (pianoLevel(before) == .less || pianoLevel(tail) == .less))
                if before.contains("恢复") || tail.hasPrefix("恢复") { continue }
                if rejecting || reduced { result.remove(trait) }
                if trait == .femaleVoice || trait == .maleVoice {
                    if rejecting { rejectedSingers.insert(trait) }
                    else if !reduced { rejectedSingers.remove(trait) }
                }
                // Keep a specific omission independent of its ensemble or genre.
                // A quieter part, a change of role or a section edit must never
                // become a blanket ban. Piano and voice have dedicated opposites.
                if trait.group == "instrument" || trait.group == "style" {
                    if !rejecting { excluded.remove(trait) }
                    else if !reduced, !before.contains("太"),
                            ["", "了", "乐", "风格", "音乐", "声", "去掉", "不要", "不要了", "别加了", "拿掉", "取消"].contains(tail) {
                        excluded.insert(trait)
                    }
                }
                if (trait == .piano || trait.group == "instrument"), !rejecting, !reduced,
                   (["纯", "只要", "只有", "只用", "只听", "只想听", "只留", "仅用", "只保留", "only", "solo"].contains(where: before.hasSuffix)
                    || tail == "only" || tail == "solo") {
                    instrumentsOnly = true
                }
                // The normalized flanks are trimmed for Chinese modifiers.
                // Use the original substring for English word boundaries.
                if trait == .piano && (reduced || (!rejecting && pianoAccompanies(
                    clause.substring(with: NSRange(location: contextStart, length: end - contextStart))))) {
                    trait = .sparsePiano
                } else if rejecting {
                    switch trait {
                    case .piano: trait = .noPiano
                    case .vocal: trait = .instrumental
                    case .calm where before.hasSuffix("太"): trait = .brisk
                    case .brisk where before.hasSuffix("太"): trait = .calm
                    default: continue
                    }
                } else if trait == .drums && reduced {
                    trait = .restrainedRhythm
                } else if reduced { continue }
                if ["voice", "tempo", "piano"].contains(trait.group) {
                    result = result.filter { $0.group != trait.group }
                }
                result.insert(trait)
            }
        }
        if instrumentsOnly && !result.contains(where: { $0.group == "voice" }) {
            result.insert(.instrumental)
        }
        return (result, excluded, rejectedSingers)
    }

    static func fromPiece(_ piece: Piece, submitted: Piece.FlashPrompt? = nil) -> Set<MusicTrait> {
        let recipe = piece.effectiveDirection
        var traits: Set<MusicTrait> = [.instrumental]
        if piece.viaFlash || piece.sunoID != nil {
            let prompt = submitted ?? piece.flashPrompt(localVocalPlan: piece.viaFlash)
            // An instrumental caption can mention "no vocals". The actual
            // presence of lyrics determines whether this recipe includes singing.
            traits = learnable(from: prompt.caption).filter { $0.group != "voice" }
            // A generated template can mention a melody or sparse percussion.
            // Only learn these refinements when explicitly requested.
            let requested = learnable(from: recipe.request)
            if let drum = recipe.drumPart {
                // The caption may name a brush or a drum in an omission.
                // A request for less percussion must not reinforce more.
                traits.remove(.drums)
                traits.formUnion(drum.traits)
                if requested.contains(.restrainedRhythm) { traits.insert(.restrainedRhythm) }
            }
            if Direction.hasSections(recipe.request) {
                // The caption can now name a global lead only in its
                // passages. Restore the declared baseline, not its override.
                traits.formUnion(requested.filter { $0.group == "instrument" })
            }
            for trait in [MusicTrait.melodic, .restrainedRhythm] where !requested.contains(trait) &&
                recipe.drumPart?.traits.contains(trait) != true {
                traits.remove(trait)
            }
            // A generated phrase like "a softer, lower reprise" describes
            // dynamics. Use the listener's tempo cue or the actual request BPM.
            traits = traits.filter { $0.group != "tempo" }
            traits.formUnion(requested.filter { $0.group == "tempo" })
            if prompt.lyrics.isEmpty { traits.insert(.instrumental) }
            else if prompt.singleSinger == .femaleVoice { traits.insert(.femaleVoice) }
            else if prompt.singleSinger == .maleVoice { traits.insert(.maleVoice) }
            else { traits.insert(.vocal) }
            if !traits.contains(where: { $0.group == "tempo" }) && !Direction.hasSections(recipe.request) {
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

/// Temporary handoff constraints, not preferences. Tags alone cannot tell
/// whether a violin or a cello was playing, or which part it played.
struct EditVeto {
    private var excluded = Set<MusicTrait>()
    private var leads = Set<InstrumentPart>()
    private var backings = Set<InstrumentPart>()

    init(_ direction: Direction, notes: [String]) {
        let parsed = MusicTrait.parse(MusicTrait.globalClauses(in: direction.request))
        excluded = parsed.excluded.union(parsed.rejectedSingers)
        // The resolved request also contains constraints inherited from
        // before this edit. Replay only typed musical parts from the actual
        // corrections, never the title, a quoted lyric or a passage cue.
        apply(direction.request, resolved: true)
        for note in notes {
            let text = MusicInstruction(note).preferenceText
            apply(Direction.currentEdit(text) ?? text)
        }
        // A structured "no piano" can leave no free text. A veto on a
        // particular role, however, still permits the opposite role.
        if direction.piano == .off, !leads.contains(.piano), !backings.contains(.piano) {
            leads.insert(.piano)
            backings.insert(.piano)
        }
    }

    private static let negative = try! NSRegularExpression(pattern:
        #"^(?:请|麻烦)?我?(?:不想要?|不要|不用|别|去掉|拿掉|移除|避免|禁止|不加|不听|不含|没有|无)(?:再)?(?:让|用|把)?"# +
        #"|^(?:please )?(?:don't|don’t|do not|never|no|without|remove|avoid|drop) (?:let |use )?(?:the )?"# +
        #"|(?:别|不要)(?:再)?(?:当|做|作|担任)?(?=主奏|领奏|伴奏|铺底|主旋律)|(?:不要了?|去掉|拿掉)$"#)
    private static let modifier = try! NSRegularExpression(pattern:
        #"^(?:请|以后)?(?:我要|恢复|允许|还是|再?加(?:入|上)?|换回|用|保留|restore |allow |add |keep )"# +
        #"|(?:还是|改为|改成)(?=主奏|领奏|伴奏|铺底|主旋律)|了$"#)

    private enum Role { case lead, backing, both }

    private mutating func apply(_ text: String, resolved: Bool = false) {
        let input = MusicInstruction.clauses(text, separatedBy: CharacterSet(charactersIn: "，。；！？,;.!?\n"))
        for clause in InstrumentReplacement.joined(input) {
            if Direction.isSubject(clause) || Direction.hasSections(clause) { continue }
            if Direction.resets(clause) { leads.removeAll(); backings.removeAll(); continue }
            let normalized = MusicTrait.keptPart(clause) ?? clause
            let line = normalized.lowercased().trimmingCharacters(in: .whitespaces)
            let stripped = Self.negative.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line),
                                                                  withTemplate: "")
            let negative = stripped != line
            let body = Self.modifier.stringByReplacingMatches(in: stripped,
                range: NSRange(stripped.startIndex..., in: stripped), withTemplate: "")
            let player: InstrumentPart
            let role: Role
            if let replacement = InstrumentReplacement(line) {
                guard !replacement.cancelled else { continue }
                player = replacement.target
                role = replacement.role.map { $0 == "伴奏" ? .backing : .lead } ?? .both
            } else if let name = Direction.roleInstrument(in: body, lead: true), let part = InstrumentPart(name) {
                player = part
                role = .lead
            } else if let name = Direction.roleInstrument(in: body, lead: false), let part = InstrumentPart(name) {
                player = part
                role = .backing
            } else {
                guard let part = InstrumentPart(body) else { continue }
                player = part
                role = .both
            }
            // Refine only an exact veto in the resolved request. An older
            // positive note must not undo a later “no guitar and drums”.
            if resolved && negative { excluded.remove(player.trait) }
            let members: Set<InstrumentPart>
            switch player {
            case .strings: members = [.strings, .violin, .viola, .cello]
            case .guitar: members = [.guitar, .electricGuitar]
            default: members = [player]
            }
            if role != .backing {
                if negative { leads.formUnion(members) } else { leads.subtract(members) }
            }
            if role != .lead {
                if negative { backings.formUnion(members) } else { backings.subtract(members) }
            }
        }
    }

    func permits(traits: Set<MusicTrait>, lead: InstrumentPart?, backing: InstrumentPart?,
                 planned: Set<InstrumentPart>) -> Bool {
        guard !excluded.isEmpty || !leads.isEmpty || !backings.isEmpty else { return true }
        guard !traits.isEmpty, traits.isDisjoint(with: excluded) else { return false }
        if !excluded.isDisjoint(with: [.maleVoice, .femaleVoice]),
           traits.contains(.vocal) || traits.isDisjoint(with: [.maleVoice, .femaleVoice, .instrumental]) { return false }
        let support = backing.map { planned.union([$0]) } ?? planned
        let cast = lead.map { support.union([$0]) } ?? support
        for part in cast where excluded.contains(part.trait) { return false }
        func vetoed(_ part: InstrumentPart, by parts: Set<InstrumentPart>) -> Bool {
            parts.contains(part) || (part == .strings && parts.contains { $0.trait == .strings })
        }
        if let lead, vetoed(lead, by: leads) { return false }
        if support.contains(where: { vetoed($0, by: backings) }) { return false }
        if leads.contains(.piano) && traits.contains(.piano) { return false }
        if backings.contains(.piano) && traits.contains(.sparsePiano) { return false }
        if lead == nil, leads.contains(.piano), backings.contains(.piano), !traits.contains(.noPiano) { return false }
        // An unresolved family tag cannot prove a given player is absent.
        for part in leads.union(backings) where part != .piano && traits.contains(part.trait) {
            if !cast.contains(where: { $0.trait == part.trait }) { return false }
        }
        return true
    }
}
