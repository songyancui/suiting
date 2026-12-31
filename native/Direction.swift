import Foundation

// Scope words control the player, never the generator. Match commands at a
// boundary so a title like “写一首关于今天的歌” remains part of the music.
struct MusicInstruction {
    static let limit = 100
    enum Scope { case automatic, session, preference }
    let scope: Scope
    let text: String
    // Only the explicitly declared part may enter the journal. The other
    // part and the resulting recording stay in this player session.
    let mixed: (preference: String, temporary: String)?
    // "Don't save this" is a privacy request. Only a stated listening
    // period should replace a pending one-song edit with a session edit.
    private(set) var specifiesSession = false
    // A named return belongs to the queue, never to the temporary
    // caption or the preferences journal.
    private(set) var afterSingle: String?
    // A choice of two styles is permission to pick one for this turn.
    // It is not evidence for a permanent preference for either option.
    private(set) var bandChoice = false
    // Resolve an open choice at the point where both the latest direction
    // and the listener's declarations are known. A direct request for a
    // specific genre never goes through this tie breaker.
    func bandSelection(from current: Direction, preferred: Set<MusicTrait> = [],
                       excluding: Set<MusicTrait> = []) -> String? {
        guard bandChoice else { return text }
        let prior = MusicTrait.parse(MusicTrait.globalClauses(in: current.request))
        var parts = text.components(separatedBy: "，")
        guard let i = parts.firstIndex(of: "重金属") else { return text }
        let controls = parts[..<i] + parts[(i+1)...]
        let thisTurn = MusicTrait.parse(MusicTrait.globalClauses(in: controls.joined(separator: "，")))
        let vetoes = excluding.subtracting(prior.traits).union(prior.excluded).union(thisTurn.excluded)
        if vetoes.contains(.metal) && vetoes.contains(.rock) { return nil }
        let preference = prior.traits.isDisjoint(with: [.metal, .rock]) ? preferred : prior.traits
        if vetoes.contains(.metal) || (!vetoes.contains(.rock) && preference.contains(.rock) && !preference.contains(.metal)) {
            parts[i] = "摇滚"
        }
        return parts.joined(separator: "，")
    }
    // A singing technique is not a choice of language, singer or genre.
    // It never enters the long-term preference journal.
    enum Singing: String, Sendable {
        case humming = "无词哼唱"
        case words = "唱歌词"
        case noHumming = "不要哼唱"
    }
    private(set) var singing: Singing?
    private(set) var singingVoice: MusicTrait?
    private(set) var singingDetails = ""
    private(set) var singingIssue: String?

    // A comment about one part of the audible mix is not a vote for
    // the whole recording. Keep its reference distinct from its edits.
    struct MixFeedback {
        let keep: String?
        let edits: String
        var issue: String?
    }
    private(set) var mixFeedback: MixFeedback?
    var currentAdjustment: String? { mixFeedback?.edits ?? Direction.currentEdit(text) }

    private static let partName = "(?:" + Direction.NamedMix.instrument + #"|主旋律|主奏|伴奏|人声|鼓点?|drums?|vocals?)"#
    private static let thisTake = #"(?:这(?:一)?首(?:歌|曲子)?(?:里|中)?的?)"#
    private static let likedPart = try! NSRegularExpression(pattern:
        #"^(?:(?:我)?(?:很|挺|特别)?喜欢"# + thisTake + "(" + partName + ")|" +
        "(?:" + thisTake + ")?(" + partName + #")(?:我(?:很|挺)?喜欢|很好听|挺好听(?:的)?|不错|挺好|很好)|"# +
        #"i (?:love|like) the ("# + partName + #") (?:in|on) this (?:song|track))(?=$|[\s，,。；;！!]|但|可|不过|就是|鼓|下一首)"#)
    private static let dislikedPart = try! NSRegularExpression(pattern:
        #"^(?:(?:我)?不喜欢"# + thisTake + "(" + partName + ")|" + thisTake +
        #"(?:(?:我)?不喜欢("# + partName + ")|(" + partName + #")(?:我不喜欢|不好听)))(?=$|[，,。；;！!]|但|不过|就是)"#)
    private static let currentPart = try! NSRegularExpression(pattern: "^" + thisTake + #"\s*"#)
    // “记住我喜欢钢琴，这首的鼓太响了” has two distinct owners.
    private static let declaredBeforeComment = try! NSRegularExpression(pattern:
        #"^(?:我)?喜欢("# + partName + #")[，,。；;！!\s]*(?:但是|但|不过|就是)?(?:"# + thisTake + #")?(?=鼓|打击乐|架子鼓)"#)
    private static let mixPeriod = try! NSRegularExpression(pattern: #"^(?:今天|今晚|这次|本次|这一次|暂时|临时)"#)
    private static let contrast = try! NSRegularExpression(pattern:
        #"^(?:但是|不过|可是|就是|只是|但|可|but\b)?\s*(?:下一?首(?:歌)?(?:请)?\s*)?"#)
    private static let uncertainMix = try! NSRegularExpression(pattern:
        #"^(?:(?:这(?:一)?首(?:歌)?(?:里|中)?的?)?(?:鼓点?|鼓声|鼓组|打击乐|架子鼓)(?:不算|没有|没|并不|不是|不太|不轻|不重|不响|太快|太慢|好像没)|"# +
        thisTake + #"(?:是)?(?:"# + partName + #")(?:[^，。；,;?!？！]{0,16})?(?:吗|么|？|\?)|(?:上一首|上首|刚才那首|之前那首|前一首).*(?:鼓|打击乐|不喜欢|太抢|太重)|"# +
        partName + #"(?:盖过|盖住|压过|压住)了?鼓(?:点|声)?了?$)"#)
    private static let englishKit = try! NSRegularExpression(pattern:
        #"^((?:the )?(?:drums?|percussion)) (?:in|on) this (?:song|track) "#)

    static func isDrumComment(_ clause: String) -> Bool {
        let tail = contrast.stringByReplacingMatches(in: clause,
            range: NSRange(clause.startIndex..., in: clause), withTemplate: "")
        return Direction.DrumPart.reaction(tail) != nil
    }

    private static func mixComment(_ raw: String) -> (feedback: MixFeedback, save: String?, period: Bool)? {
        guard raw.contains("鼓") || raw.contains("打击乐") || raw.contains("喜欢") || raw.contains("不错") ||
              raw.contains("好听") || raw.localizedCaseInsensitiveContains("drum") ||
              raw.localizedCaseInsensitiveContains("percussion") || (raw.contains("首") &&
                (raw.contains("吗") || raw.contains("？") || raw.contains("?"))) else { return nil }
        var line = raw.lowercased()
        guard !Direction.isSubject(line) else { return nil }
        func strip(_ expression: NSRegularExpression) -> String? {
            guard let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            let source = line as NSString
            line = source.substring(from: NSMaxRange(match.range)).trimmingCharacters(in: singleMarks)
            for i in 1..<match.numberOfRanges where match.range(at: i).location != NSNotFound {
                return source.substring(with: match.range(at: i))
            }
            return ""
        }
        let period = strip(mixPeriod) != nil || strip(sessionHead) != nil
        let remember = line.hasPrefix("记住")
        if remember { line = String(line.dropFirst(2)).trimmingCharacters(in: singleMarks) }
        var liked = strip(likedPart)
        if remember && liked == nil, let preferred = strip(declaredBeforeComment) {
            // Only a complaint is local here. An explicit positive command
            // such as “记住我喜欢钢琴，突出鼓点” still declares both.
            guard Direction.DrumPart.reaction(line) != nil else { return nil }
            liked = preferred
        }
        let disliked = liked == nil ? strip(dislikedPart) : nil
        let named = liked != nil || disliked != nil
        if !named, uncertainMix.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
            return (MixFeedback(keep: nil, edits: "", issue: "请直接说想怎么调，比如「鼓点轻一点」或「鼓点清楚一点」"), nil, period)
        }
        if let kit = strip(englishKit) { line = kit + " " + line }
        let anchored = !named && strip(currentPart) != nil
        if !named && !anchored && !line.contains("鼓") && !line.contains("drum") && !line.contains("percussion") { return nil }
        if remember && liked == nil {
            guard anchored, Direction.DrumPart.reaction(line) != nil else { return nil }
            return (MixFeedback(keep: nil, edits: "", issue: "请说明想长期保留的变化，例如「记住鼓点轻一点」"), nil, period)
        }
        var edits = [String]()
        if let disliked { edits.append("不要" + disliked) }
        var recognized = named
        var issue: String?
        let clauses = Self.clauses(line, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n"))
        for clause in clauses {
            var part = clause.trimmingCharacters(in: .whitespaces)
            if part.isEmpty { continue }
            if named || anchored {
                part = contrast.stringByReplacingMatches(in: part, range: NSRange(part.startIndex..., in: part), withTemplate: "")
                part = part.trimmingCharacters(in: singleMarks)
            }
            if let edit = Direction.DrumPart.reaction(part) {
                edits.append(edit)
                recognized = true
            } else if named || anchored || recognized {
                if Direction.DrumPart.paceOnly(part) || Direction.DrumPart.restraint(part) {
                    edits.append("别抢拍")
                } else if ["鼓我不喜欢", "鼓点我不喜欢"].contains(part) {
                    edits.append(Direction.DrumPart.off.cue)
                } else if let drum = Direction.DrumPart.parse(part) {
                    edits.append(drum.cue)
                } else if let singer = SingerEdit.cue(part), ["男声", "女声"].contains(singer) {
                    edits.append(singer)
                } else if ["男声", "女声", "换成男声", "换成女声", "纯音乐"].contains(part) {
                    edits.append(part.hasPrefix("换成") ? String(part.dropFirst(2)) : part)
                } else if part == "伴奏太响了" || part == "伴奏太抢了" {
                    edits.append("伴奏轻一点")
                } else if Direction.RoleEdit(part) != nil || Direction.NamedMix(part) != nil ||
                          Direction.LengthEdit(part) != nil || Direction.relativeTempo(part) ||
                          part.range(of: #"^\d{2,3}\s*bpm$"#, options: .regularExpression) != nil {
                    edits.append(part)
                } else if recognized {
                    issue = "请将这首的配器反馈和其他要求分开发送"
                } else { return nil }
                recognized = true
            } else { return nil }
        }
        guard recognized else { return nil }
        let keep = liked.map { InstrumentPart($0)?.rawValue ?? $0 }
        let save = remember && !period ? keep.map { "记住我喜欢" + $0 } : nil
        return (MixFeedback(keep: keep, edits: edits.joined(separator: "，"), issue: issue), save, period)
    }

    // Match complete spoken requests before the generic “no lyrics”
    // rule can turn them into instrumentals. Never infer a performance
    // technique from a hummable tune, quoted title or lyric.
    private struct SingingRequest {
        var mode: Singing
        var voice: MusicTrait?
        var details = ""
        var session = false
        var issue: String?

        private static let period = try! NSRegularExpression(pattern:
            #"^(?:(?:今天|今晚|这会儿|这次|仅本次|本次|这首歌?|这一首|下一首歌?|下首|暂时|现在)|(?i:(?:for now|this time|tonight|(?:the )?next (?:song|track))\b))[\s，,：:]*"#)
        private static let hum = try! NSRegularExpression(pattern:
            #"^(?:(?:我)?(?:只|仅|就)?(?:想听|保留|要|用|听|来点|换成|改成|改为|让)?(?:一点)?(?:轻轻|轻柔|轻声)?的?([男女]声)?(?:轻轻|轻声)?的?(?:无词|无歌词)?(?:哼唱|哼歌|哼一哼|哼鸣|哼)(?:就好|即可|吧)?|(?:just|only)?(female|male)?(?:wordless)?(?:hum|humming)(?:only)?)$"#)
        private static let noHum = try! NSRegularExpression(pattern:
            #"^(?:只是|只要|就|just)?(?:(?:不要|不用|别|不想听|去掉|取消)(?:再|有)?(?:哼唱|哼歌|哼鸣|哼)(?:了|声)?|(?:no|without|stop|don't|donot)(?:hum|humming))$"#)
        private static let correct = try! NSRegularExpression(pattern:
            #"^(?:我)?(?:没(?:有)?说|不是|没说过)(?:不要|不想要|不想听)([男女]声|人声)(?:只是|只要|就)?(?:别|不要|不用)(?:再)?哼(?:唱|歌)?了?$|^i(?:didn't|didnot)sayno(female|male)(?:vocals?|voice)(?:just)?(?:no|don't|donot)(?:hum|humming)$"#)
        private static let words = try! NSRegularExpression(pattern:
            #"^(?:恢复|改回|照常|正常|还是|继续|重新|开始|要)(?:正常)?(?:唱歌?|演唱)(?:歌词|原词|有词的歌)?$|^(?:singnormally|singthelyrics|singwithlyrics|bringbackthelyrics|vocalswithlyrics)$"#)
        private static let gender = try! NSRegularExpression(pattern:
            #"^(?:保留|换成|改成|恢复|我要|要|用|让)?([男女]声)(?:(?:正常|照常)?(?:唱歌?|演唱))?$|^(?:keep|use|switchto)?(female|male)(?:voice|vocals?|singer)$"#)
        private static let complaint = try! NSRegularExpression(pattern:
            #"^(?:不是|明明)?(?:我)?(?:说好的?|说好了|说了|说的是|要的是)(?:只要|只|无词)?哼唱(?:了吗|吗|呢)?(?:怎么|为什么|为啥)(?:又|还|还是)(?:有|唱了?|唱出(?:了)?)(?:歌词|唱词|字)了?$"#)
        private static let strip = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，,。；;：:！!？?…." ))
        private static func compact(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "’", with: "'").components(separatedBy: strip).joined()
        }
        private static func hit(_ pattern: NSRegularExpression, _ s: String) -> NSTextCheckingResult? {
            pattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
        }
        private static func named(_ match: NSTextCheckingResult, in s: String) -> MusicTrait? {
            for i in 1..<match.numberOfRanges where match.range(at: i).location != NSNotFound {
                switch (s as NSString).substring(with: match.range(at: i)) {
                case "女声", "female": return .femaleVoice
                case "男声", "male": return .maleVoice
                default: break
                }
            }
            return nil
        }

        static func parse(_ raw: String) -> Self? {
            guard !raw.isEmpty, raw.count <= MusicInstruction.limit,
                  raw.contains("哼") || raw.localizedCaseInsensitiveContains("hum") ||
                    raw.contains("正常唱") || raw.contains("正常演唱") || raw.contains("照常唱") ||
                    raw.localizedCaseInsensitiveContains("sing normally") ||
                    raw.localizedCaseInsensitiveContains("sing the lyrics") else { return nil }
            guard !Direction.isSubject(raw), hit(preference, raw) == nil else { return nil }
            var input = raw, scoped = false
            if let prefix = hit(period, raw) {
                input = (raw as NSString).substring(from: NSMaxRange(prefix.range))
                scoped = hit(sessionHead, raw) != nil || raw.hasPrefix("今晚") || raw.hasPrefix("今天") ||
                    raw.lowercased().hasPrefix("tonight")
            }
            let all = compact(input)
            // “I didn't say no female vocals, just no humming” only
            // withdraws the technique. Naming a singer here doesn't ask
            // to replace the current performer or start singing.
            if hit(correct, all) != nil { return Self(mode: .noHumming, session: scoped) }
            if hit(complaint, all) != nil { return Self(mode: .humming, session: scoped) }
            let omission = ["不要歌词", "不用歌词", "不要唱词", "不唱歌词", "没有歌词", "nolyrics", "withoutlyrics", "nowords"]
            var mode: Singing?, singer: MusicTrait?, extra: [String] = []
            var hasWords = false, noWords = false, soft = false
            for line in clauses(input, separatedBy: CharacterSet(charactersIn: "，,。；;！!？?\n")) {
                var token = compact(line)
                if token.isEmpty { continue }
                guard !Direction.isSubject(line), hit(preference, line) == nil else { return nil }
                if hit(correct, token) != nil {
                    mode = .noHumming
                    continue
                }
                if hit(noHum, token) != nil { mode = .noHumming; continue }
                if hit(words, token) != nil { hasWords = true; continue }
                if let match = hit(gender, token) {
                    singer = named(match, in: token)
                    if token.contains("唱") { hasWords = true }
                    continue
                }
                if omission.contains(token) { noWords = true; continue }
                for suffix in omission {
                    if token.hasSuffix(suffix) { token.removeLast(suffix.count); noWords = true }
                    if token.hasPrefix(suffix) { token.removeFirst(suffix.count); noWords = true }
                }
                if let match = hit(hum, token) {
                    mode = .humming
                    singer = named(match, in: token) ?? singer
                    soft = token.contains("轻")
                    continue
                }
                extra.append(line)
            }
            if hasWords { mode = .words }
            guard let mode else { return nil }
            let rest = extra.joined(separator: "，")
            if !rest.isEmpty, !Direction.refinesMusic(rest) { return nil }
            if mode == .noHumming, singer == nil, !rest.isEmpty,
               MusicTrait.learnable(from: rest).contains(.instrumental) { return nil }
            if soft && mode == .humming { extra.append("人声轻一点") }
            var result = Self(mode: mode, voice: singer, details: extra.joined(separator: "，"), session: scoped)
            if noWords && mode != .humming || mode == .humming && !rest.isEmpty &&
                MusicTrait.learnable(from: rest).contains(.instrumental) {
                result.issue = "请选一种唱法，例如「只要哼唱」或「纯音乐」"
            }
            return result
        }
    }

    // An opinion about a particular recording is neither a composition
    // request nor a vote on its instruments, singer or genre.
    enum RecordingRule { case avoid, remember, allow, quality, previousQuality }
    // These are reports about a particular recording. Qualifiers, requests
    // about a future take, and a preference for a sound must not match.
    private static let localTrack = #"(?:这(?:一?首(?:歌)?|一?段|一?版|个录音)|[上前]一首(?:歌)?|上首(?:歌)?|上一版|刚才(?:那首歌?|那段|那版|的那首歌?)|刚刚那首歌?)"#
    private static let defect = try! NSRegularExpression(pattern:
        #"^(?:"# + localTrack + #"\s*[，,：:]?\s*(?:的)?(?:好像|听起来)?(?:"# +
        #"(?:时长|时间)?(?:有点)?(?:太短|提前结束|结束得太早|没听完就结束)|"# +
        #"(?:副歌|最后一句|后两句)(?:没(?:有)?唱|漏(?:唱)?了)|没(?:有)?唱(?:副歌|最后一句|后两句)|(?:少唱|漏唱|唱漏)了?(?:一|两|二|三|四)句|"# +
        #"(?:音频|录音|声音|音乐|歌声|人声|音质|歌词|开头|中间|结尾|尾音|最后一句|副歌)?(?:有点)?(?:"# +
        #"没(?:有)?(?:唱完|唱全|唱完整|唱出来|放完|播完|生成完|生成完整)|(?:被)?截断|(?:突然|唱到一半就)?断了|断断续续的?|卡住|"# +
        #"(?:有(?:一?点|些|很多|明显的)?|全是|都是)(?:杂音|杂声|噪音|噪声|底噪|爆音|电流声)|"# +
        #"(?:有|出现)?(?:破音|爆音|卡顿|断音|跳音|漏唱|漏词|漏字|唱错词|唱错了词)|(?:漏唱|唱漏|漏)(?:了)?(?:一句|几句|最后一句|副歌|歌词)|音质(?:太差|不好)|生成有问题|录音有问题))(?:了|啊|呀|呢)?|"# +
        #"(?:this|(?:the )?(?:previous|last)) (?:song|track|take|version|recording) (?:(?:is|was) too short|(?:is |was )?(?:cut|cuts|cutting) off(?: early)?|"# +
        #"(?:ends|ended) (?:too )?(?:early|soon)|(?:has|had) (?:static|noise|a glitch|distortion|crackling)|(?:is|was) (?:noisy|distorted|glitchy)|"# +
        #"(?:skips|skipped|misses|missed) (?:a line|the last line|the chorus)|(?:didn't|did not) finish))$"#)

    private static func qualityRule(_ phrase: String) -> RecordingRule? {
        guard defect.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)) != nil else { return nil }
        return phrase.hasPrefix("这") || phrase.hasPrefix("this ") ? .quality : .previousQuality
    }

    private var feedbackPhrase: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "。！？.!?"))).lowercased()
    }
    var recordingRule: RecordingRule? {
        guard mixed == nil else { return nil }
        // Scope separation may have inserted a dictation boundary.
        let phrase = feedbackPhrase.replacingOccurrences(of: "这首歌", with: "这首")
            .replacingOccurrences(of: "这首，以后", with: "这首以后")
        switch phrase {
        case "这首不喜欢", "这首我不喜欢", "不喜欢这首", "我不喜欢这首",
             "这首不想听", "这首别再放了", "别再放这首", "别再播这首", "别再播放这首",
             "不要再放这首", "不要再播这首", "不要再播放这首", "不要再听这首",
             "不要放这首", "不要播这首", "不要播放这首", "别放这首", "别播这首", "别播放这首",
             "先别放这首", "今天先别放这首", "不要这首", "别自动播放这首", "不要自动播放这首", "不要再自动播放这首",
             "i don't like this song", "i don't like this one", "don't play this track again":
            return scope == .preference ? .remember : .avoid
        case "这首以后别再放了", "这首以后别放了", "这首以后不要再放了", "这首以后别再播了",
             "这首以后不要再播了", "永远别再放这首",
             "never play this song again", "never play this track again":
            return scope == .session ? .avoid : .remember
        case "这首可以再放了", "这首可以放了", "允许再放这首", "恢复自动播放这首",
             "允许自动播放这首", "可以再放这首", "可以放这首", "allow this song again":
            return .allow
        default: return text.contains("?") || text.contains("？") ? nil : Self.qualityRule(phrase)
        }
    }

    // Split before scope normalization. In "以后别放这首，下一首不要鼓"
    // the word 以后 applies only to the WAV. In particular, never pass that
    // half to the composer or persist the entire utterance as a preference.
    struct RecordingTurn {
        let rule: RecordingRule
        let privateFeedback: Bool
        let adjustment: String?
        let privateAdjustment: Bool
        var issue: String? = nil
        var unexpectedVoice = false
        var currentTakeOnly = false
    }

    // A complaint about audible vocals must not become a request for
    // vocals. Match whole statements, not words embedded in a title, a
    // verse instruction or a request to turn a singer down.
    private enum VoiceReport {
        case current, previous, correction, nextOnly

        private static let sound = #"(?:[男女]?人声|[男女]声|歌声|唱歌声|说话声|哼唱声?|旁白|(?:有人|人|[男女]生|[男女]的)(?:在)?(?:唱歌?|哼唱|哼歌|哼|说话|讲话))"#
        private static let pure = #"(?:纯音乐|纯器乐|纯伴奏|只要乐器|只想听伴奏|不要(?:有)?人声|不要唱歌)"#
        private static let asked = #"(?:(?:明明|不是)?(?:我)?(?:说好(?:了|的)?|说了|说的是|说要|说[呃嗯]?|要的是|想要的是|要|只要|只想听)?)"# + pure + #"(?:了吗|吗|呢|的|里|里面)?"#
        private static let residual = #"(?:怎么|为什么|为啥)?(?:还(?:是)?|又|仍然)(?:(?:有|带有|听到|听见|出现了?|加回了(?:我喜欢的)?)?"# + sound + #"|在唱歌?)"#
        private static let wantsPure = try! NSRegularExpression(pattern: pure)
        private static let marks = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "，,。；;：:！!？?.…"))
        private static let more = try! NSRegularExpression(pattern:
            #"^(?:"# + asked + #")?(?:"# + MusicInstruction.localTrack + #")?(?:"# + residual +
            #"|(?:为什么|怎么|为啥)(?:有|听到|听见)"# + sound + #"|别再唱(?:歌)?了)(?:了|呢|呀|啊)?(?:"# + asked + #")?$"#)
        private static let named = try! NSRegularExpression(pattern:
            "^" + MusicInstruction.localTrack + #"(?:里|里面|中间)?(?:有|出现了|听到|听见|(?=有人))"# + sound + #"(?:了|呀|啊)?$"#)
        private static let contrast = try! NSRegularExpression(pattern:
            #"^(?:我)?(?:说了|说的是|说|要的是|只要|只想听)?"# + pure +
            #"(?:不是(?:要)?|不要(?:有)?|别(?:加|再)?)(?:有人说话|人声|歌声|唱歌?|哼唱|说话)(?:了)?$"#)

        static func parse(_ raw: String) -> Self? {
            guard raw.count <= MusicInstruction.limit,
                  raw.contains("声") || raw.contains("唱") || raw.contains("哼") ||
                    raw.contains("说话") || raw.contains("旁白") || raw.contains("讲话") else { return nil }
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let one = MusicInstruction.singleTrack(line) {
                // A one-track qualifier after the complaint belongs to
                // the replacement. Never discard unrelated instructions.
                if one.isEmpty, let marker = embeddedSingle.matches(in: line, range: NSRange(line.startIndex..., in: line))
                    .first(where: { $0.range(at: 1).location != NSNotFound }),
                   let span = Range(marker.range, in: line), span.lowerBound != line.startIndex,
                   let edit = MusicInstruction.singleTrack(String(line[span.lowerBound...])),
                   ["纯音乐", "纯器乐", "不要人声", "只要乐器"].contains(edit),
                   parse(String(line[..<span.lowerBound])) == .current { return .nextOnly }
                line = one
            }
            let compact = line.components(separatedBy: marks).joined()
            guard !compact.isEmpty, !Direction.isSubject(line) else { return nil }
            let range = NSRange(compact.startIndex..., in: compact)
            let previous = ["上一首","上首","前一首","上一版","刚才","刚刚"].contains(where: compact.hasPrefix)
            if more.firstMatch(in: compact, range: range) != nil {
                if compact == "别再唱了" || compact == "别再唱歌了" { return .correction }
                return previous ? .previous : .current
            }
            if !line.contains("?"), !line.contains("？"), named.firstMatch(in: compact, range: range) != nil {
                return previous ? .previous : .current
            }
            if contrast.firstMatch(in: compact, range: range) != nil { return .correction }
            return nil
        }

        static func explicitlyInstrumental(_ raw: String) -> Bool {
            wantsPure.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil
        }
    }

    // Politeness may be spoken without a pause. Strip it only when the
    // next words identify the target, never from a lyric or a song title.
    private static let politePrefix =
        #"(?:(?:(?:麻烦|请)(?:你)?(?:帮我|给我)?|帮我|给我|(?i:please\b))[\s,，:：]*)?"#
    private static let nextPrefix = #"(?:然后|接着|再来)?"# + politePrefix +
        #"(?:下一?首(?:歌(?!名|词))?|(?i:(?:for (?:the )?)?next (?:song|track)\b))"#
    // “下一首只听钢琴” limits the arrangement, not the number of tracks.
    // Require an explicit lifetime, or a separate instruction to return.
    private static let singleUnit = #"(?:(?:[下这]一?|本)首(?:歌(?!名|词))?|[下这]一?曲)"#
    private static let singleMarker =
        #"(?:(?:只改|仅改|只限|仅限|就|仅|只对|仅对)"# + singleUnit + #"(?:生效|就好)?|[只单]这一[首曲](?:歌(?!名|词))?|[仅只]此一[曲首]|"# +
        singleUnit + #"[\s，,：:]*(?:只改一次|只改一首|仅改一次|仅此一次|只限这一次|(?:就)?破例(?:一次)?|(?:是个?)?例外|就好(?=$|[，,。！!]))|"# +
        #"(?i:(?:only for|just for|only|just) (?:the )?next (?:song|track)\b|(?:for (?:the )?)?next (?:song|track) only(?=$|[:,，。.!])|(?:(?:only|just) (?:for )?this (?:song|track|one)|(?:for )?this (?:song|track) only)(?=$|[:,，。.!])))"#
    private static let singlePrefix = #"(?:然后|接着)?"# + politePrefix +
        #"(?:这一次|这次|本次)?[\s，,：:]*"# + singleMarker
    private static let singleHead = try! NSRegularExpression(pattern: "^" + singlePrefix)
    private static let singleTail = try! NSRegularExpression(pattern: #"[，,。；;！!\n]\s*"# + singleMarker + "$")
    private static let embeddedSingle = try! NSRegularExpression(pattern: quoted + "|(" + singlePrefix + ")")
    private static let notAnEdit = try! NSRegularExpression(pattern:
        #"(?:不|别|不要|不是|不必|不用|不想|不希望|关于|歌名[是叫]|标题是|歌词是|主题是|(?i:\b(?:not|don't|don’t|never)(?: change)?|\b(?:title|theme|lyrics?) (?:is|are)))$"#)
    private static let returnTail = try! NSRegularExpression(pattern:
        #"(?:之后|然后|后面|接下来|再?下一首|唱完|播完|听完)(?:再|就)?(?:照旧|换回来|恢复(?:原样)?|恢复之前的(?:风格|设置)|恢复原来的(?:风格|设置)|回到原来(?:的风格)?|按原来的来)$|(?i:\bthen (?:go back to normal|as before|return to normal)$)"#)
    private static let singleMarks = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。.!！;；:："))
    // In “先听一首纯音乐，之后女声照旧” the singer is a separate
    // instruction for later. Accept complete musical choices, so a title,
    // a memory command or an edit inside a verse cannot become a schedule.
    private struct ListeningPlan {
        let music: String
        let one: Bool
        var after: String? = nil

        private static let gap = #"[\s，,；;。:：]*+"#
        private static let choice = #"(?:只(?:想听|听|要|保留|用)乐器|乐器(?!声)|(?:中文|英文|粤语)[男女]声|纯乐器|轻音乐|软摇滚|(?i:(?:just |only )?instruments(?: only)?|instrumental only)|"# + MusicTrait.cuePattern + ")"
        private static let habit = #"(?:(?:(?:我)?(?:平时|平常|通常|一般)(?:我)?(?:比较|更)?(?:爱听|喜欢听?|偏爱)|(?i:i usually (?:listen to|prefer|like)\s+))"# +
            choice + gap + #"(?:(?:不过|可是|但是|但|(?i:but\b))\s*)?)"#
        private static let period = #"(?:今晚|今天|这次|这会儿|暂时|现在|(?i:tonight\b|for now\b))"#
        private static let one = #"(?:先(?:放|来|听|给我放)一[首曲]|(?:这(?:一)?首|本首)(?:歌)?(?=(?:只|仅|就|先|用|放|想听|要|换成|来|不要|别))|(?i:one (?:song|track) (?:with|of)\b|one(?=\s+.+\s+(?:track|song)\b)))"#
        private static let verb = #"(?:(?:我)?(?:只|就|先|仅)?(?:想听|想要|听|要|来|放|用|换成|改成)|(?i:(?:i (?:want|would like)|play|use)\s+))?"#
        private static let target = #"(?:(?:不要|不听|别加|别放)"# + MusicTrait.cuePattern + "|" + choice + ")"
        // Restrict extra clauses to musical controls. They apply to the
        // first song only. Scope and memory commands cannot enter as cues.
        private static let control = "(?:" + target + #"(?:主奏|伴奏)?|(?i:\d{1,3}\s*(?:bpm|秒|seconds?)|\d{1,2}/\d{1,2}\s*拍?|[a-g][#♯b♭]?\s*(?:大调|小调|major|minor)))"#
        private static let body = "(" + target + #"(?:[，,；;。]\s*"# + control + "){0,5})"
        private static let tail = #"(?:"# + gap + #"(?:(?:然后|之后|听完|播完|后面|再下一首)(?:再|就)?\s*(?:照旧|恢复原样|换回来|(?:恢复|换回|回到)?("# +
            target + #")(?:照旧)?)|(?i:then (?:back to ("# + choice + #")|as before|go back to normal))))?"#
        private static let sequence = try! NSRegularExpression(pattern: "^" + politePrefix + "(?:" + habit + ")?(" +
            one + "|" + period + ")" + gap + verb + gap + body + #"(?i:(?:\s+(?:track|song))?)"# + tail + "$")
        private static let suffix = try! NSRegularExpression(pattern: "^" + "(?:" + habit + ")?(" + choice +
            #")(?i:\s+(?:for )?this (?:song|track))"# + tail + "$")
        private static let namedReturn = try! NSRegularExpression(pattern: "^" + "(?:" + singlePrefix + "|" + nextPrefix +
            ")" + gap + verb + gap + body + tail + "$")
        private static let narrated = try! NSRegularExpression(pattern:
            #"^(主题是|主题改成|歌名叫|歌名是|标题是|歌词是|歌词里有一句|(?i:theme is |lyrics are |title is ))("# +
            habit + #".+)$"#)

        static func narratedSubject(_ line: String) -> String? {
            guard line.count <= limit, Direction.isSubject(line),
                  let hit = narrated.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            let content = (line as NSString).substring(with: hit.range(at: 2))
            // Require a complete first-person contrast. “主题是星夜，今晚
            // 想听重金属” still has its own musical instruction.
            guard sequence.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)) != nil else { return nil }
            return (line as NSString).substring(with: hit.range(at: 1)) + "“" + content + "”"
        }

        private static func normalized(_ raw: String) -> String {
            switch raw.lowercased() {
            case "乐器", "纯乐器", "只要乐器", "只听乐器", "只想听乐器", "只用乐器", "只保留乐器",
                 "just instruments", "only instruments", "instruments only", "instruments", "instrumental only",
                 "instrumental", "instrumentals": return "纯音乐"
            case "female vocals", "female vocal", "female voice": return "女声"
            case "male vocals", "male vocal", "male voice": return "男声"
            default: return raw
            }
        }

        static func parse(_ line: String) -> Self? {
            guard line.count <= limit, !line.isEmpty,
                  line.contains("首") || line.contains("曲") || line.contains("平") ||
                  line.contains("通常") || line.contains("一般") ||
                  line.first?.isASCII == true else { return nil }
            // “我平时喜欢…” is an existing explicit declaration. Retain
            // its mixed-scope and privacy handling even with a later edit.
            let range = NSRange(line.startIndex..., in: line)
            guard preference.firstMatch(in: line, range: range) == nil else { return nil }
            let source = line as NSString
            func field(_ m: NSTextCheckingResult, _ i: Int) -> String? {
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : source.substring(with: r)
            }
            func plan(_ match: NSTextCheckingResult, _ body: Int, one: Bool) -> Self {
                let later = field(match, body + 1) ?? field(match, body + 2)
                let music = field(match, body)!.components(separatedBy: CharacterSet(charactersIn: "，,；;。"))
                    .map { normalized($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: "，")
                return Self(music: music, one: one, after: later.map(normalized))
            }
            if let m = sequence.firstMatch(in: line, range: range) {
                let head = field(m, 1)!
                let once = head.range(of: "^" + period + "$", options: .regularExpression) == nil
                guard once || m.range(at: 1).location > 0 else { return nil }
                let result = plan(m, 2, one: once)
                return once || result.after == nil ? result : nil
            }
            if let m = suffix.firstMatch(in: line, range: range) { return plan(m, 1, one: true) }
            if line.contains("之后") || line.contains("然后") || line.contains("照旧") ||
                line.localizedCaseInsensitiveContains("then back to"),
               let m = namedReturn.firstMatch(in: line, range: range) {
                let result = plan(m, 1, one: true)
                if result.after != nil { return result }
            }
            return nil
        }
    }
    private static let singleCancellation = try! NSRegularExpression(pattern:
        "^" + politePrefix + #"(?:(?:撤销|取消)(?:刚才的?)?(?:下一首|单次)(?:的)?调整|下一首(?:还是)?照旧|还是换回来(?:吧)?|(?i:cancel next (?:track|song) change))$"#)
    private static let cancelSongRetry = try! NSRegularExpression(pattern:
        "^" + politePrefix + #"(?:(?:取消|撤销|不用|不要|别|不必)(?:再)?(?:按原词|用原词)?(?:重唱|连唱|重新唱)(?:了|一遍|一次)?|(?i:cancel (?:the )?retake|do not sing (?:it|the lyrics) again|don't sing (?:it|the lyrics) again))$"#)
    static func cancelsReprise(_ raw: String) -> Bool {
        guard raw.contains("唱") || raw.localizedCaseInsensitiveContains("retake") ||
            raw.localizedCaseInsensitiveContains("again") else { return false }
        var line = raw
        _ = removePrivacyRequests(from: &line)
        line = line.trimmingCharacters(in: singleMarks)
        return cancelSongRetry.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }
    static func cancelsSingleTrack(_ raw: String) -> Bool {
        var line = raw
        _ = removePrivacyRequests(from: &line)
        line = line.trimmingCharacters(in: singleMarks)
        return singleCancellation.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    // Don't teach the profile a guess about which part of a song was
    // unwelcome. Quoted lyrics, titles and specific edits remain literal.
    private static let ambiguousFeedback = try! NSRegularExpression(pattern:
        "^" + politePrefix + #"(?:以后|下一首)?(?:再也)?(?:别|不要)(?:再)?这样(?:了|吧)?$"#)

    static func clarification(_ raw: String) -> String? {
        // These complete replies have no unambiguous object. In particular
        // “算了” alone must not undo a setting, an edit or a listening vote.
        let reply = raw.trimmingCharacters(in: singleMarks)
        if reply.contains("哼") || reply.localizedCaseInsensitiveContains("humm") {
            let clean = unquoted(reply)
            if clean.range(of: #"^(?:这首|这里|刚才|前面|是)?(?:有)?(?:人|歌手|谁)(?:在)?哼(?:唱|歌)?(?:吗|么|呢)[?？]?$"#,
                           options: .regularExpression) != nil {
                return "想改变唱法，可以说「只要哼唱」或「正常唱歌词」"
            }
            let parts = clauses(clean, separatedBy: CharacterSet(charactersIn: "，,。;；!！\n"))
            if let first = parts.first, !Direction.isSubject(first),
               preference.firstMatch(in: first, range: NSRange(first.startIndex..., in: first)) != nil,
               first.range(of: #"哼唱(?!的?旋律)|(?i:\bhumming\b)"#, options: .regularExpression) != nil {
                return "哼唱暂时只用于本次收听，可以直接说「只要哼唱」"
            }
            if parts.contains(where: { !Direction.isSubject($0) && Direction.hasSections($0) &&
                $0.range(of: #"(?:只要|只用|改为|改成|只|用|让|加入|换成)(?:[男女]声)?哼唱(?!的?旋律)|(?i:\b(?:only hum|humming only|wordless humming)\b)"#,
                         options: .regularExpression) != nil }) {
                return "暂时只能整首哼唱，请单独说「只要哼唱」"
            }
        }
        if reply.contains("不是"), reply.range(of:
            #"^(?:我)?不是(?:不要|不听|不喜欢)(?:硬摇滚|软摇滚|摇滚|重金属|金属乐|民谣|轻音乐)$"#,
            options: .regularExpression) != nil {
            return "请直接说你想听的曲风，或说「允许摇滚」来撤销排除"
        }
        switch reply {
        case "我不想听这个了", "不想听这个了":
            return "请说「这首别再放了」，或直接告诉我想换什么"
        case "算了", "算了吧", "换回去", "换回去吧", "取消刚才那次":
            return "想取消单次调整，请说「下一首照旧」。也可以直接说想听什么"
        default: break
        }
        guard raw.contains("这样") || raw.contains("换回来") || raw.contains("取消") ||
              raw.contains("撤销") || raw.contains("照旧") ||
              raw.range(of: "cancel ", options: .caseInsensitive) != nil else { return nil }
        var text = raw
        _ = removePrivacyRequests(from: &text)
        text = text.trimmingCharacters(in: singleMarks)
        guard !Direction.isSubject(text) else { return nil }
        let parts = clauses(text, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n"))
            .map { $0.trimmingCharacters(in: singleMarks) }.filter { !$0.isEmpty }
        for clause in parts where !Direction.isSubject(clause) {
            if ambiguousFeedback.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)) != nil {
                return "请说想避开什么，比如「不要鼓点」或「这首别再放了」"
            }
            if parts.count > 1, cancelsSingleTrack(clause), singleTrackBody(text)?.isEmpty != false {
                return "请单独取消下一首调整，再说新的要求"
            }
            for prefix in ["记住", "请记住", "不要", "请不要", "别", "不用"] where clause.hasPrefix(prefix) {
                if cancelsSingleTrack(String(clause.dropFirst(prefix.count))) {
                    return "没有取消调整。请直接说下一首想听什么"
                }
            }
        }
        return nil
    }
    private static let protectedWords = try! NSRegularExpression(pattern: quoted)
    private static let openingQuotes = CharacterSet(charactersIn: "《“「『\"")

    // Quoted punctuation must survive every edit, including the next turn
    // when we parse the existing recipe again. Do not insert sentinels into
    // the user's text or send them to the renderer.
    static func clauses(_ text: String, separatedBy separators: CharacterSet) -> [String] {
        guard text.rangeOfCharacter(from: openingQuotes) != nil else { return text.components(separatedBy: separators) }
        var parts = [String]()
        var start = text.startIndex
        var cursor = start
        for match in protectedWords.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let span = Range(match.range, in: text) else { continue }
            while let cut = text.rangeOfCharacter(from: separators, range: cursor..<span.lowerBound) {
                parts.append(String(text[start..<cut.lowerBound]))
                start = cut.upperBound
                cursor = start
            }
            cursor = span.upperBound
        }
        while let cut = text.rangeOfCharacter(from: separators, range: cursor..<text.endIndex) {
            parts.append(String(text[start..<cut.lowerBound]))
            start = cut.upperBound
            cursor = start
        }
        parts.append(String(text[start...]))
        return parts
    }

    static func unquoted(_ text: String) -> String {
        guard text.rangeOfCharacter(from: openingQuotes) != nil else { return text }
        return protectedWords.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "…")
    }
    // Quoted lyrics and titles are not evidence for a singer, genre or
    // instrument. Keep them intact for composition and the editable note.
    var preferenceText: String { Self.unquoted(text) }

    // These words refer to the playing recording. A quoted lyric, a song
    // title or "不要保留歌词" must never create a reference by accident.
    private static let keepWords = try! NSRegularExpression(pattern:
        #"^(?:请|帮我)?(?:(?:保留|沿用|用|保持)(?:(?:当前|现在播放的)?这首(?:歌)?的?)?(?:原来?的?)?(?:歌词|原词)(?:不变|重唱)?|(?:这首(?:歌)?的?)?(?:歌词|原词)(?:保持不变|不变|不改|照旧|重唱)|别改歌词|(?i:(?:keep|use) (?:the |these |this (?:song|track)['’]s )?(?:same |original )?lyrics(?: unchanged)?|same lyrics))(?=$|[，,。；;！!\s]|换|改|再|加|用|让|把|慢|快)"#)

    // These are requests for a new performance of the actual submitted
    // text. A report such as “这首没唱完” alone must not commission it.
    enum LyricDelivery: String {
        case complete = "原词重唱"
        case continuous = "原词连唱"
    }
    private static let singWords = try! NSRegularExpression(pattern:
        #"^(?:请|麻烦)?(?:帮我)?(?:再|重新)?(?:把|将|按|用|照着|按照|沿用|保留)?(?:这(?:一)?首(?:歌)?的?)?(?:原来的?|原版的?)?(?:原词|歌词)(?:(?:重新|再)?(?:完整(?:地)?(?:重唱|唱完|唱)|重唱|唱完整|唱完|唱全)|(?:重新|再)唱)(?:一遍|一次|吧)?$|(?i:^(?:please )?(?:sing|resing) (?:all (?:of )?)?(?:the |these )?(?:original |same )?lyrics (?:again|in full|all the way through)$)"#)
    private static let connectWords = try! NSRegularExpression(pattern:
        #"^(?:请|麻烦)?(?:帮我)?(?:把|将|按|用|按照|沿用|保留)?(?:这(?:一)?首(?:歌)?的?)?(?:原来的?)?(?:原词|歌词)(?:重新|再)?(?:连起来|连着|连续|一口气|合成一段|合在一起)(?:重唱|唱完|唱)(?:一遍|一次|吧)?$|(?i:^(?:please )?sing (?:the |these )?(?:original |same )?lyrics (?:in one verse|as one verse|as a single verse)$)"#)

    private static func delivery(_ line: String) -> LyricDelivery? {
        guard line.contains("词") || line.localizedCaseInsensitiveContains("lyrics") else { return nil }
        let range = NSRange(line.startIndex..., in: line)
        if connectWords.firstMatch(in: line, range: range) != nil { return .continuous }
        return singWords.firstMatch(in: line, range: range) != nil ? .complete : nil
    }

    var lyricDelivery: LyricDelivery? {
        guard text.contains("词") || text.localizedCaseInsensitiveContains("lyrics") else { return nil }
        return Self.clauses(text, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n"))
            .compactMap { Self.delivery($0.trimmingCharacters(in: .whitespaces)) }.last
    }

    var lyricEdit: String? {
        guard text.contains("词") || text.range(of: "lyrics", options: .caseInsensitive) != nil else { return nil }
        let source = Direction.currentEdit(text) ?? text
        var found = false
        var edits = [String]()
        for token in Self.clauses(source, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n")) {
            let clause = token.trimmingCharacters(in: .whitespaces)
            if Self.delivery(clause) != nil {
                found = true
                continue
            }
            guard let match = Self.keepWords.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)) else {
                if !clause.isEmpty { edits.append(clause) }
                continue
            }
            found = true
            let edit = (clause as NSString).substring(from: NSMaxRange(match.range)).trimmingCharacters(in: .whitespaces)
            if !edit.isEmpty { edits.append(edit) }
        }
        guard found else { return nil }
        return edits.compactMap { clause -> String? in
            switch clause.lowercased() {
            case "原唱不变", "保持语言不变", "语种不变", "same language", "same singer": return nil
            case "make the voice male", "use a male singer": return "male vocals"
            case "make the voice female", "use a female singer": return "female vocals"
            default: return clause
            }
        }.joined(separator: "，")
    }
    private static let conflictingScope = try! NSRegularExpression(pattern:
        preferencePrefix + #"|以后(?:允许|可以听)|(?:清空|清除|暂停|恢复|开启)(?:听歌)?记忆|(?:暂停|继续|停止)学习|(?i:\b(?:remember|(?:pause|resume|clear|forget) (?:all )?(?:memory|preferences?))\b)"#)

    // nil means an ordinary ongoing edit. A recognized but incomplete or
    // conflicting request returns "" so neither half of a turn can commit.
    private static func mayTargetOneTrack(_ line: String) -> Bool {
        line.contains("首") || line.contains("曲") ||
            line.range(of: "next ", options: .caseInsensitive) != nil ||
            line.range(of: "this ", options: .caseInsensitive) != nil
    }

    static func singleTrack(_ raw: String) -> String? {
        guard mayTargetOneTrack(raw) || raw.localizedCaseInsensitiveContains("song") ||
            raw.localizedCaseInsensitiveContains("track") else { return nil }
        var line = raw
        _ = removePrivacyRequests(from: &line)
        line = line.trimmingCharacters(in: singleMarks)
        if let plan = ListeningPlan.parse(line) { return plan.one ? plan.music : nil }
        return singleTrackBody(line)
    }

    private static func singleTrackBody(_ line: String) -> String? {
        guard mayTargetOneTrack(line) else { return nil }
        let range = NSRange(line.startIndex..., in: line)
        let explicit = singleHead.firstMatch(in: line, range: range)
        let clauses = CharacterSet(charactersIn: "，,。；;！!\n")
        if explicit == nil, let tail = singleTail.firstMatch(in: line, range: range),
           let span = Range(tail.range, in: line) {
            // A final spoken qualifier belongs to this turn. Leave titles
            // and unquoted lyrics alone when their ending is ambiguous.
            let before = String(line[..<span.lowerBound]).trimmingCharacters(in: singleMarks)
            if !Direction.isSubject(before) && !Self.clauses(before, separatedBy: clauses).contains(where: Direction.isSubject) {
                return singleTrackBody("只改下一首，" + before)
            }
        }
        guard let head = explicit ?? nextTrack.firstMatch(in: line, range: range) else {
            // An unexplained lead must not turn an explicit one-track
            // request into a saved note. recordingTurn handles WAV feedback
            // separately, before the player validates the remaining edit.
            guard !Direction.isSubject(line),
                  let match = embeddedSingle.matches(in: line, range: range).first(where: { $0.range(at: 1).location != NSNotFound })
            else { return nil }
            let lead = (line as NSString).substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Direction.isSubject(lead.components(separatedBy: clauses).last ?? ""),
                  notAnEdit.firstMatch(in: lead, range: NSRange(lead.startIndex..., in: lead)) == nil
            else { return nil }
            return ""
        }
        var edit = (line as NSString).substring(from: NSMaxRange(head.range)).trimmingCharacters(in: singleMarks)
        if let tail = returnTail.firstMatch(in: edit, range: NSRange(edit.startIndex..., in: edit)),
           let match = Range(tail.range, in: edit) {
            // Preserve an unquoted title such as “下一首歌名叫之后照旧”.
            let before = String(edit[..<match.lowerBound])
            let phrase = before.components(separatedBy: clauses).last?.trimmingCharacters(in: .whitespaces) ?? ""
            if !Direction.isSubject(phrase) && !["不", "别", "不要", "不用"].contains(where: phrase.hasSuffix) {
                edit = before.trimmingCharacters(in: singleMarks)
            } else if explicit == nil { return nil }
        } else if explicit == nil { return nil }
        let controls = protectedWords.stringByReplacingMatches(in: edit,
            range: NSRange(edit.startIndex..., in: edit), withTemplate: "…")
        for clause in controls.components(separatedBy: clauses) where !Direction.isSubject(clause) {
            if cancelsSingleTrack(clause) || memoryCommandStatus(clause) != nil ||
                conflictingScope.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)) != nil {
                return ""
            }
        }
        return edit
    }

    private static let trackBreak = try! NSRegularExpression(pattern:
        quoted + #"|([，,。；;！!\n]+|(?="# + singlePrefix + "|" + nextPrefix + #"|这次|今天|换个风格|换个曲风))"#)
    private static let nextTrack = try! NSRegularExpression(pattern:
        "^" + nextPrefix + #"[\s，,：:]*"#)

    static func recordingTurn(_ raw: String) -> RecordingTurn? {
        if let report = VoiceReport.parse(raw), report != .correction {
            if report == .previous {
                return RecordingTurn(rule: .previousQuality, privateFeedback: true,
                                     adjustment: nil, privateAdjustment: true, unexpectedVoice: true)
            }
            let single = singleTrack(raw) != nil
            return RecordingTurn(rule: .quality, privateFeedback: true,
                                 adjustment: single ? "只改下一首，纯音乐，之后照旧" : "纯音乐",
                                 privateAdjustment: true, unexpectedVoice: true,
                                 currentTakeOnly: !single && !VoiceReport.explicitlyInstrumental(raw))
        }
        guard raw.contains("这") || raw.contains("上") || raw.contains("刚") || raw.contains("前一首") ||
                raw.range(of: #"\b(?:this|previous|last)\s"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let marks = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。；;！!"))
        var line = raw.trimmingCharacters(in: marks)
        let privateTurn = removePrivacyRequests(from: &line).privateTurn
        line = line.trimmingCharacters(in: marks)
        guard !line.isEmpty, !Direction.isSubject(line) else { return nil }
        // In “就这首有杂音”, 就 singles out the flawed recording.
        // Never pass the defect itself to the music generator.
        if line.hasPrefix("就这首") || line.hasPrefix("就这一首") {
            let report = String(line.dropFirst())
            let opening = Self.clauses(report, separatedBy: marks).filter { !$0.isEmpty }.prefix(2)
            if Self.qualityRule(opening.first ?? report) != nil || Self.qualityRule(opening.joined()) != nil {
                line = report
            }
        }
        if let boundary = line.range(of: "而且"), Self.qualityRule(String(line[..<boundary.lowerBound])) != nil,
           Self.qualityRule("这首" + line[boundary.upperBound...]) != nil {
            line.replaceSubrange(boundary, with: "，")
        }
        // A speech transcript can join the complaint to the instruction.
        // Require a complete defect on the left and a complete request on
        // the right. Do not split at an arbitrary mention of words or singing.
        if line.contains("词"), line.contains("唱"), line.rangeOfCharacter(from: marks) == nil {
            for i in line.indices.dropFirst() where "请麻帮把将按用照沿保原歌重再".contains(line[i]) {
                if Self.qualityRule(String(line[..<i])) != nil, Self.delivery(String(line[i...])) != nil {
                    line.insert("，", at: i)
                    break
                }
            }
        }
        let whole = MusicInstruction(line)
        if let rule = whole.recordingRule {
            return RecordingTurn(rule: rule, privateFeedback: privateTurn || whole.scope == .session,
                                 adjustment: nil, privateAdjustment: true)
        }
        // Dictated "这首不喜欢下一首…" needs no punctuation. Do not
        // split inside a title, or before an instrument in “这首不喜欢鼓点”.
        var parts = [String]()
        var start = line.startIndex
        for match in trackBreak.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let cut = Range(match.range(at: 1), in: line) else { continue }
            let part = line[start..<cut.lowerBound].trimmingCharacters(in: marks)
            if cut.isEmpty, part.isEmpty || MusicInstruction(part).recordingRule == nil { continue }
            if !part.isEmpty { parts.append(part) }
            start = cut.upperBound
        }
        let tail = line[start...].trimmingCharacters(in: marks)
        if !tail.isEmpty { parts.append(tail) }
        // Dictation can pause after "这首" or list two defects. Only
        // consume complete defect clauses, never a new musical request.
        if parts.count > 1, Self.qualityRule(parts[0] + parts[1]) != nil {
            let second = parts.remove(at: 1)
            parts[0] += second
        }
        if let first = parts.first, let rule = Self.qualityRule(first) {
            while parts.count > 1, Self.qualityRule("这首" + parts[1]) != nil { parts.remove(at: 1) }
            if parts.count == 1 {
                return RecordingTurn(rule: rule, privateFeedback: true, adjustment: nil, privateAdjustment: true)
            }
        }
        guard parts.count > 1 else { return nil }
        var index = 0
        if MusicInstruction(parts[0]).recordingRule == nil {
            // Reverse order is unambiguous after a next-track request. Do
            // not turn punctuation in a lyric or subject into a player action.
            let first = parts[0]
            let range = NSRange(first.startIndex..., in: first)
            guard let prefix = singleHead.firstMatch(in: first, range: range) ?? nextTrack.firstMatch(in: first, range: range)
            else { return nil }
            let subject = Direction.isSubject((first as NSString).substring(from: NSMaxRange(prefix.range))) ||
                parts.dropLast().contains(where: Direction.isSubject)
            // The end of an unquoted lyric is ambiguous. A separate tempo,
            // key, meter or duration clause establishes a return to controls.
            var boundary = parts.count - 2
            if boundary > 0, returnTail.firstMatch(in: parts[boundary],
                range: NSRange(parts[boundary].startIndex..., in: parts[boundary]))?.range.location == 0 {
                boundary -= 1
            }
            if subject && !Direction.isRecordingBoundary(parts[boundary]) { return nil }
            index = parts.count - 1
        }
        let feedback = MusicInstruction(parts.remove(at: index))
        guard let rule = feedback.recordingRule else { return nil }
        let privateFeedback = privateTurn || feedback.scope == .session
        let first = parts[0]
        let prefix = nextTrack.firstMatch(in: first, range: NSRange(first.startIndex..., in: first))
        // Keep a one-track boundary until the player resolves the music half.
        if let prefix, !cancelsSingleTrack(first), singleTrack(parts.joined(separator: "，")) == nil,
           let range = Range(prefix.range, in: first) {
            parts[0] = first[range.upperBound...].trimmingCharacters(in: marks)
            if parts[0].isEmpty { parts.removeFirst() }
        }
        if rule == .quality, let first = parts.first,
           ["重新唱完整", "重新唱一遍", "重唱一遍", "重唱一次", "唱完整", "把漏掉的补上"].contains(first) {
            parts[0] = "按原词重唱"
        }
        let edit = parts.joined(separator: "，")
        let instruction = MusicInstruction(edit)
        var turn = RecordingTurn(rule: rule, privateFeedback: privateFeedback, adjustment: edit,
                                 privateAdjustment: privateTurn || prefix != nil || instruction.scope != .preference)
        if rule == .previousQuality {
            turn.issue = "请单独反馈上一首，再调整接下来的音乐"
        } else if rule == .quality, parts.contains(where: {
            $0.range(of: "^" + localTrack + #"(?:也|同样)"#, options: .regularExpression) != nil
        }) {
            turn.issue = "请分别反馈这首和上一首"
        } else if rule == .quality && cancelsReprise(edit) {
            return turn
        } else if edit.isEmpty || instruction.text.isEmpty {
            turn.issue = "请补充下一首想怎么调整"
        } else if parts.contains(where: { memoryCommandStatus($0) != nil || MusicInstruction($0).recordingRule != nil }) ||
                  instruction.mixed != nil || (prefix != nil && instruction.scope == .preference) {
            turn.issue = "请把这首的反馈和其他记忆指令分开发送"
        }
        return turn
    }

    // A request to explore has no genre of its own. Dictation may omit the
    // comma before a follow-up. Only split at a known instruction boundary.
    private static let otherStyle = try! NSRegularExpression(pattern:
        #"^(?:(?:请|麻烦)?(?:帮我|给我)?(?:下一首|下首)?(?:再)?(?:换(?:一?个|一?种|一下|换)?(?:新的?|别的|不同的?|不一样的)?(?:曲风|风格|口味)|试试(?:别的|不同的|不一样的)(?:曲风|风格)|别(?:总|老)(?:是)?(?:这个|这种)(?:曲风|风格))(?:吧|试试|听听)?\s*(?=$|不要|别加|保留|其他不变|纯音乐|慢一点|快一点|改成|\d+\s*(?i:bpm))"# +
        #"|(?i:(?:please )?(?:(?:try|play|switch to) (?:a |an )?(?:different|new|another)|(?:change|switch)(?: the)?) (?:musical |music )?(?:style|genre))$)"#)

    struct StyleChange {
        enum Action { case choose, again, previous, named, cancel, avoidPlaying }
        let adjustments: String
        let action: Action
    }
    // Short replies only make sense in an active style conversation. Match
    // complete clauses, so a title, a lyric or "再换一个主奏" stays intact.
    private static let anotherStyle: Set<String> = [
        "再换一个", "再换个", "再换一种", "再来一种", "再换一个吧", "再换一种吧",
        "再换个试试", "换个别的", "try another one", "try another", "another one"
    ]
    private static let previousStyle: Set<String> = [
        "还是刚才那个好", "还是刚才那个", "还是上一个好", "还是上一种好", "换回刚才那个",
        "换回上一个", "换回上一种", "上一个风格", "上一个曲风", "还是刚才的风格好",
        "换回上一个风格", "换回上一个曲风", "换回上一种风格", "换回上一种曲风",
        "换回刚才的风格", "换回刚才的曲风", "撤销换风格", "撤销换曲风",
        "previous style", "previous genre", "go back to the previous style", "go back to the previous genre"
    ]
    private static let cancelReturn: Set<String> = [
        "别换回去", "不要换回去", "别再换了", "不要再换了"
    ]
    private static func cancelsStyle(_ reply: String) -> Bool {
        if cancelReturn.contains(reply) { return true }
        for prefix in ["不要", "别", "不用"] where reply.hasPrefix(prefix) {
            let command = String(reply.dropFirst(prefix.count))
            if previousStyle.contains(command) || anotherStyle.contains(command) { return true }
        }
        return false
    }
    private static let keepStyle: Set<String> = [
        "不要换风格", "别换风格", "风格不变", "曲风不变", "不要换曲风", "别换曲风",
        "别换了", "不换了", "算了别换了", "还是原来的风格", "keep the same style", "don't change the genre"
    ]
    static func keepsStyle(_ text: String) -> Bool { keepStyle.contains(text.lowercased()) }

    var styleChange: StyleChange? {
        guard mixed == nil, scope != .preference, Direction.currentEdit(text) == nil else { return nil }
        if specifiesSession && feedbackPhrase == "not this genre" {
            return StyleChange(adjustments: "", action: .avoidPlaying)
        }
        switch feedbackPhrase {
        case "今天先别放这种", "先别放这种", "别放这种", "别放这种风格", "不想听这种风格",
             "今天先别放这种风格", "先别放这种风格", "先别放这种曲风", "不想听这种曲风",
             "先别放这个风格", "今天先别放这个风格", "not this genre for now":
            return StyleChange(adjustments: "", action: .avoidPlaying)
        default: break
        }
        let clauses = Self.clauses(text, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".?？"))) }
            .filter { !$0.isEmpty }
        var action: StyleChange.Action?
        var last = 0
        var remaining = [String]()
        for clause in clauses {
            let reply = clause.lowercased()
            let rest = Self.otherStyle.stringByReplacingMatches(in: clause, range: NSRange(clause.startIndex..., in: clause), withTemplate: "")
            if rest != clause { action = .choose }
            else if Self.anotherStyle.contains(reply) { action = .again }
            else if Self.previousStyle.contains(reply) { action = .previous }
            else if Self.cancelsStyle(reply) { action = .cancel }
            else { remaining.append(clause); continue }
            last = remaining.count
            if rest != clause, !rest.isEmpty { remaining.append(rest) }
        }
        guard let action else { return nil }
        // "Jazz, try another style" and "try another style, jazz" differ.
        // A final cancellation must not be converted back into a choice.
        let tail = remaining[last...].joined(separator: "，")
        let cancelled = remaining[last...].contains(where: Self.keepsStyle) || Direction.resets(tail)
        let named = MusicTrait.learnable(from: tail).contains { $0.group == "style" }
        let edits = remaining.filter { !$0.isEmpty && !Self.keepsStyle($0) }.joined(separator: "，")
        return StyleChange(adjustments: edits, action: cancelled ? .cancel : named ? .named : action)
    }

    // "今天爵士" and "今晚睡前来点钢琴" set a listening horizon.
    // A bare scene, "每天通勤", or "今天的月亮" does not.
    private static let scene = #"(?:通勤(?:路上)?|上班路上|下班路上|回家路上|睡前|工作时|跑步时|开车时)"#
    // Require a musical action after these words. “今晚再见” and
    // “今天把心事写进歌里” should stay intact as subjects.
    // Keep the time boundary in “今晚主歌普通话男声”. Match a complete
    // language cue, so “英文课” in a title is not a playback command.
    private static let passageLanguage =
        #"(?:演?唱)?(?:英文|英语|中文|国语|普通话|粤语|广东话)(?=$|[\s，,。；;！!]|[男女]声|[男女]歌手|人声|唱|演唱|歌|和|配|主歌|副歌|但|记住)"#
    private static let timedEdit =
        #"(?:再(?:快|慢|提速|放缓|加|减|多|少|换)|稍(?:快|慢)|把(?=速度|节奏|音量|"# + MusicTrait.cuePattern + ")" +
        #"|(?:(?:只|仅)?在)?(?:前奏|主歌|副歌|间奏|桥段|尾奏|开头|结尾)(?=把|将|不要|别|加|用|换|只|让|快|慢|"# +
        passageLanguage + "|" + MusicTrait.cuePattern + "))"
    private static let period =
        #"(?:(?:今天(?:早上|上午|中午|下午|晚上)?|今晚|今早|今夜|现在|这会)(?:"# + scene + #")?|这(?:趟|次)"# + scene + ")"
    private static let englishPeriod = #"(?i:\b(?:tonight|today)\b)"#
    private static let isolatedPeriod = try! NSRegularExpression(pattern: "^(?:" + period + "|" + englishPeriod + ")$")
    private static let beforeControl = try! NSRegularExpression(pattern: "^(?:" + period + "|" + englishPeriod + #")\s*"#)
    // A dictation lead-in belongs to the listening period, not the musical
    // request. In particular, the 不 in 能不能 must never veto the instrument.
    // Only consume it before a concrete edit. “今晚试试运气” remains a subject.
    private static let vocalFormTarget =
        #"(?:(?:副歌|歌词|唱词|原词)(?:只|仅|就|不|别|唱|重复|再唱|次数)|(?:只|仅)?唱(?:完|一遍|一次)|(?:恢复默认|不要|取消|去掉)(?:副歌次数|重复次数|尾奏|器乐尾奏)|尾奏(?:恢复默认|自动)|(?:不要|别)重复(?:歌词|副歌))"#
    private static let musicalTarget =
        #"(?:(?:别|不要|有点|太)?(?:这么|那么|太)?[躁燥猛]|(?:力度)?收(?:敛)?一?[点些]|(?:演奏)?力度(?:再强|更强|轻|弱|小|恢复)|恢复正常力度|速度(?:别变|不变|保持不变)|保持(?:原速|速度)|(?i:(?:more|less) (?:aggressive|intense)|same tempo|keep the tempo)|"# +
        // "今晚软摇滚" is a temporary choice even without a verb.
        #"(?:(?:软|轻|轻柔的?|柔和的?|流行|独立)摇滚|(?i:(?:soft|pop|indie)[ -]rock\b))|"# +
        #"(?:长笛|电吉他|轻音乐|器乐|中文|英文|英语|普通话|国语|粤语|广东话|每分钟|(?:更|再)?[躁燥](?:起来|一?[点些])|"# +
        #"(?:(?:突出|加强|减弱|减少|降低|恢复|弱化|调低|加回|关掉|轻柔的?)(?:架子鼓|鼓(?!掌|励)|打击乐))|(?i:(?:soft|gentle|light|clear|prominent|louder|quieter|lighter|softer|punchy|steady) (?:drums?|percussion)\b)|"# +
        #"(?i:[a-g][#♯b♭]?\s*(?:大调|小调|major|minor)|[0-9零〇一二两三四五六七八九十百]+\s*(?:bpm|拍每分钟|分之|/|秒|分钟))|"# +
        vocalFormTarget + "|" + timedEdit + "|" + MusicTrait.cuePattern + "))"
    private static let spokenLead =
        #"(?:(?:请|麻烦)(?:你)?|[帮给]我|还是|继续|不妨|能不能|可不可以|能否|可以|试试看?|试一下|试一试|尝试(?:一下)?|试着|试下)"#
    private static let conversationalPeriod = period +
        #"(?:(?:\s*)"# + spokenLead + #"){1,4}\s*(?=(?:再|稍微|想听|听|放|来|换|改|加|用|要|不要|别|不加|去掉|多|少|只|让|一点|一些|点|个|成|为|上|把|将){0,5}"# +
        "(?:曲风|风格|速度|节奏|主奏|伴奏|" + musicalTarget + "))"
    private static let spokenEnglish = englishPeriod +
        #"[\s,，:：]+(?i:(?:please\s+)?(?:(?:let['’]s|i(?:'d like| want)(?: to)?)\s+)?(?:try|play|listen to|switch to|go with|use)?\s*)"# +
        #"(?=(?i:(?:(?:only )?in (?:the )?(?:intro|verse|chorus|bridge|interlude|outro)[,\s]+)?(?:(?:a little|some|more|less|no|without|add|only|just|soft|english|chinese|cantonese|mandarin|replace|swap|switch|change|the)\s+){0,4})"# +
        musicalTarget + ")"
    private static let timePrefix = "(?:" + conversationalPeriod + "|" + spokenEnglish + "|" + period +
        #"(?=我|想|只|仅|先|就|听|要|来|换|改|把|将|别|不|放|更|让|多|少|加|给|去|用|慢|快|变化|减少重复|稳定一点|先写谱|[，,：:\s]|"# +
        musicalTarget + "))"
    private static let currentOnly =
        #"(?:(?:这(?:一)?首|本首)(?:歌)?(?:就|只|先)?(?:用|要|改用|改为|改成|换成)|(?<!优)先用)(?=\s*(?:"# +
        musicalTarget + #"|[0-9零〇一二两三四五六七八九十百半]+\s*(?:[:：]|分)|升|降))"# +
        #"|(?i:\b(?:(?:only |just )?(?:for )?this (?:song|track|time)(?: only)?|make this (?:song|track)|(?:for )?tonight)\s+(?=(?:(?:use|play|make it|try)\s+)?(?:\d|english|cantonese|mandarin|[a-g][#b♭]?\s+(?:major|minor))))"#
    private static let sessionPrefix = "(?:" + currentOnly + "|" + timePrefix +
        "|当前(?=" + vocalFormTarget + ")" +
        #"|仅这次|仅本次|就这次|只限这次|这一次|这次|本次|临时|暂时|此刻|这会儿|(?i:\b(?:just for (?:now|today)|just this time|for now|today only)\b))"#
    private static let temporaryPrefix = "(?:" + sessionPrefix + "|" + nextPrefix +
        #"|(?:这(?:一)?首|本首)(?:歌)?(?=(?:只|仅|先|就|暂时)(?:想|听|要|用|放|来|加)))"#
    private static let replacementScope =
        "以后(?=" + vocalFormTarget + ")|" +
        #"以后(?=(?:把|将)?[男女](?:声|歌手|主唱)(?:就)?(?:不要|别用|不用|换掉|去掉|拿掉)(?:了|吧)?(?:$|[，,。;；！!\s]))|"# +
        #"以后(?=变化[多大小少]|减少重复|少重复|更有变化|旋律少重复|稳定一点)"# +
        #"|"# +
        #"以后(?=(?:(?:(?:只|仅)?(?:在|把|将)?)?(?:前奏|主歌|副歌|桥段|间奏|尾奏|开头|结尾)的?)?"# +
        #"(?:把|将|用)?(?:"# + Direction.NamedMix.instrument + #")(?:主奏|伴奏|独奏)?(?:改|换|替|代|取代))"# +
        #"|(?i:\b(?:from now on|remember to)[,，\s]+(?=(?:(?:only )?in (?:the )?(?:intro|verse|chorus|bridge|interlude|outro)[,\s]+)?(?:replace|swap|switch|change|use) (?:the )?(?:"# +
        Direction.NamedMix.instrument + #")\b))"#
    private static let repeatedSong =
        #"(?:每一?首(?:歌)?|每次|歌曲)(?:都)?(?:设为|改成|保持|固定|用|来|要|听)?\s*"#
    private static let fixedPreference =
        #"以后(?=(?:"# + repeatedSong + #")|[0-9]{1,3}\s*(?:BPM|秒|分|[:：/]))|(?i:\b(?:from now on|remember)\s+(?=\d{1,3}\s*(?:bpm|seconds?|minutes?|[:/])|(?:english|mandarin|cantonese)\s+(?:male|female)\s+vocals?))"#
    private static let preferencePrefix =
        "(?:" + fixedPreference + ")|" +
        #"(?:(?:请)?(?:帮我)?记住(?:了)?|以后(?:都|默认|优先|更喜欢|我喜欢|我更喜欢|喜欢|不喜欢|不听|不想|不要|别|不加|只听|仅听|只想听|只要)|(?:我)?平时(?:更)?(?:喜欢|不喜欢|不听|不想|不要|别|不加)|"# + replacementScope + ")"
    private static let transient = try! NSRegularExpression(pattern: "^" + temporaryPrefix + #"[，,：:\s]*"#)
    private static let sessionHead = try! NSRegularExpression(pattern: "^" + sessionPrefix)
    private static let quoted = #"《[^》]*》|“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*""#
    private static let privateObject =
        #"(?:这(?:一)?(?:次|条|首|个)(?:要求|偏好|指令|记录|歌|曲子)?|(?:我的)?(?:听歌)?(?:偏好|画像|记忆|喜好|历史))"#
    // Exclude a whole turn before separating its permanent and temporary clauses.
    // Consume the object as well, so "不要记录这首" doesn't become a song topic.
    private static let privateTurn = try! NSRegularExpression(pattern:
        quoted + "|(" +
        #"(?:但是|不过|可是|但)?(?:请)?(?:不用|不要|不必|别|无需|不希望|不想|不(?=记录|保存|记入|记这))(?:你|被)?(?:帮我)?(?:把"# + privateObject + #")?"# +
        #"(?:记住|记下|记忆|记录(?!片)|保存|记入|加入(?=(?:我的)?(?:偏好|画像|记忆))|记(?=$|[，,；;。！!\s]|这|到|在|我))"# +
        "(?:" + privateObject + ")?(?:(?:到|在|进)" + privateObject + "里?)?" +
        #"|仅本次|(?i:\b(?:don't|don’t|do not) (?:remember|save|log|record) (?:this|it|my preferences?)\b))"#)
    private static let preference = try! NSRegularExpression(pattern:
        "^(?:" + preferencePrefix + #"|(?i:remember (?:that )?i (?:like|prefer|love|enjoy|am into)\b|remember (?:that )?i (?:don't|do not) (?:like|want|listen to|prefer|enjoy)\b|remember (?:that )?i (?:avoid|never listen to|never want|hate|cannot stand)\b))[\s,，:：]*(?:我(?:更)?(?:喜欢|偏爱|偏好)(?:听)?)?"#)
    // Keep the polarity when a long-term negative prefix is stripped. Without
    // this marker, “以后不喜欢鼓” becomes the positive cue “鼓” in memory.
    private static let negativePreference = try! NSRegularExpression(pattern:
        #"^(?:以后(?:都|默认|优先|更喜欢|我喜欢|我更喜欢)?|(?:我)?平时(?:更)?)(?:不喜欢|不听|不想|不要|别|不加)|(?i:^remember (?:that )?i (?:(?:don't|do not) (?:like|want|listen to|prefer|enjoy)|avoid|never listen to|never want|hate|cannot stand)\b)"#)
    private static let negativeEnglishPreference = try! NSRegularExpression(pattern:
        #"(?i:^remember (?:that )?i (?:(?:don't|do not) (?:like|want|listen to|prefer|enjoy)|avoid|never listen to|never want|hate|cannot stand)\b)"#)

    // A short, unambiguous command removes the latest saved instruction. It
    // must stay separate from a song subject such as “忘记这条街的歌”。
    static func forgetsLatest(_ raw: String) -> Bool {
        let punctuation = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "。.!！?？"))
        let value = raw.trimmingCharacters(in: punctuation).lowercased()
        return ["忘记这条养料", "忘记这条偏好", "忘记这条记忆", "忘记刚才这条",
                "forget this preference", "forget this memory", "forget this"]
            .contains(value)
    }

    // Clearing memory is intentionally exact. A song subject that happens to
    // contain “清空记忆” must remain a subject and never become a data action.
    static func clearsMemory(_ raw: String) -> Bool {
        let punctuation = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "。.!！?？"))
        let value = raw.trimmingCharacters(in: punctuation).lowercased()
        return ["清空听歌记忆", "清空记忆", "清除听歌记忆", "忘记所有养料",
                "忘记全部偏好", "清除所有记忆", "forget all preferences",
                "forget all memory", "clear listening memory", "clear all preferences"]
            .contains(value)
    }

    static func pausesMemory(_ raw: String) -> Bool {
        let punctuation = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "。.!！?？"))
        let value = raw.trimmingCharacters(in: punctuation).lowercased()
        return ["暂停记忆", "暂停听歌记忆", "停止学习", "暂停学习",
                "pause memory", "pause listening memory", "stop learning"]
            .contains(value)
    }

    static func resumesMemory(_ raw: String) -> Bool {
        let punctuation = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "。.!！?？"))
        let value = raw.trimmingCharacters(in: punctuation).lowercased()
        return ["恢复记忆", "恢复听歌记忆", "继续学习", "开启记忆",
                "resume memory", "resume listening memory", "continue learning"]
            .contains(value)
    }

    // Release one named veto without inferring a new favorite. Never act on
    // a quoted phrase, a lyric or a request with a temporary qualifier.
    private static func permissionTarget(_ raw: String) -> String? {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "。.!！?？")))
        guard let prefix = ["以后允许", "以后可以听"].first(where: line.hasPrefix) else { return nil }
        return line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
    }

    static func bandPermission(_ raw: String) -> Piece.BandColor? {
        guard let target = permissionTarget(raw) else { return nil }
        return Piece.BandColor.veto("不要" + target)
    }

    static func permissions(_ raw: String) -> Set<MusicTrait> {
        guard let target = permissionTarget(raw) else { return [] }
        if target == "鼓" { return [.drums] }
        if target == "笛子" { return [.flute] }
        return Set(MusicTrait.allCases.filter {
            ($0.group == "instrument" || $0.group == "style" || $0 == .femaleVoice || $0 == .maleVoice)
                && $0.title == target
        })
    }

    static func memoryCommandStatus(_ raw: String) -> String? {
        if pausesMemory(raw) { return "将暂停记录和使用偏好" }
        if resumesMemory(raw) { return "将恢复记录和使用偏好" }
        if clearsMemory(raw) { return "将清空本机听歌画像和学习记录" }
        if forgetsLatest(raw) { return "将忘记最近一条养料" }
        if let color = bandPermission(raw) { return "解除对\(color.rawValue)的长期限制" }
        if let trait = permissions(raw).first { return "解除对\(trait.title)的长期限制" }
        return nil
    }

    // Dictation often omits commas. Restore only scope boundaries, leaving
    // quoted titles and subjects such as “关于今天不要走的歌” intact.
    // An unpunctuated role change must be a complete edit. Only consider
    // these candidates here; RoleEdit validates the entire following clause.
    private static let rolePeriod = period + #"(?=(?:请)?(?:把|将)?(?:伴奏|铺底|主奏|主旋律|领奏))"#
    private static let boundary = try! NSRegularExpression(pattern:
        quoted + #"|(?:(?:但是|不过|可是|但|(?i:\bbut\b))\s*)?("# +
        temporaryPrefix + "|" + preferencePrefix + #"|(?i:\bremember (?=(?:that )?i ))"# + "|(?<role>" + rolePeriod + "))")
    private static let scopeBreak = try! NSRegularExpression(pattern: quoted + #"|([，,。;；！!\n]+)"#)

    private static func scopeParts(_ value: String, trimming delimiters: CharacterSet) -> [String] {
        // Splitting a quoted title at its comma would make its second half
        // look like a new instruction, even after separateScopes skipped it.
        var parts = [String]()
        var start = value.startIndex
        for match in scopeBreak.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
            guard let cut = Range(match.range(at: 1), in: value) else { continue }
            let part = value[start..<cut.lowerBound].trimmingCharacters(in: delimiters)
            // Keep the comma in “今晚，换个风格”. Otherwise the period loses
            // the lookahead that distinguishes a scope from a song subject.
            if isolatedPeriod.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil { continue }
            if !part.isEmpty { parts.append(part) }
            start = cut.upperBound
        }
        let tail = value[start...].trimmingCharacters(in: delimiters)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    private static func separateScopes(_ text: String) -> String {
        let source = text as NSString
        var result = source
        for hit in boundary.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            let marker = hit.range(at: 1)
            guard marker.location != NSNotFound else { continue }
            let prefix = source.substring(to: hit.range.location).trimmingCharacters(in: .whitespaces)
            let role = hit.range(withName: "role").location != NSNotFound
            if role {
                // Later scope changes have already been separated in result.
                let stops = CharacterSet(charactersIn: "，,。;；！!\n")
                let clause = result.substring(from: NSMaxRange(marker)).components(separatedBy: stops).first ?? ""
                guard Direction.RoleEdit(clause) != nil,
                      !Direction.isSubject(prefix.components(separatedBy: stops).last ?? "") else { continue }
            }
            if marker.location == hit.range.location {
                guard !prefix.isEmpty || role, !["关于", "描写", "讲述", "主题是", "主题改成", "歌名叫", "歌名是", "歌词是", "标题是",
                                       "title is", "theme is", "lyrics are", "about", "about the"].contains(where: prefix.lowercased().hasSuffix),
                      !source.substring(from: NSMaxRange(marker)).hasPrefix("的") else { continue }
                // Do not extract a playback command from a negation or
                // from the middle of “取消下一首调整”.
                let token = source.substring(with: marker)
                // “女声暂时拿掉” is one local gesture. Splitting after
                // the singer would turn the first half into a positive cue.
                if token == "暂时" || token == "临时" {
                    let stops = CharacterSet(charactersIn: "，,。;；！!\n")
                    let lhs = prefix.components(separatedBy: stops).last ?? ""
                    let rhs = source.substring(from: NSMaxRange(marker)).components(separatedBy: stops).first ?? ""
                    if SingerEdit.trailingVeto(lhs + token + rhs) != nil { continue }
                }
                // “90 秒以后不要鼓” describes a position, not the start
                // of a permanent preference. An explicit comma still wins.
                if token.hasPrefix("以后"),
                   prefix.range(of: #"(?:[0-9零〇一二两三四五六七八九十百半]\s*(?:秒钟?|分钟|分半)|\d{1,2}[:：]\d{2})$"#,
                                options: .regularExpression) != nil { continue }
                if nextTrack.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil,
                   ["不要", "别", "取消", "只改", "仅改", "仅限", "不是", "并非"].contains(where: prefix.hasSuffix) {
                    continue
                }
            }
            let separate = prefix.last.map { !"，,。;；！!\n".contains($0) } ?? false
            let replacement = (separate ? "，" : "") + source.substring(with: marker) + (role ? "，" : "")
            result = result.replacingCharacters(in: hit.range, with: replacement) as NSString
        }
        return result as String
    }

    private static func removePrivacyRequests(from value: inout String) -> (privateTurn: Bool, session: Bool) {
        var noLearning = false
        var session = false
        for hit in privateTurn.matches(in: value, range: NSRange(value.startIndex..., in: value)).reversed() {
            guard let clause = Range(hit.range(at: 1), in: value) else { continue }
            noLearning = true
            if value[clause] == "仅本次" { session = true }
            value.removeSubrange(clause)
        }
        return (noLearning, session)
    }

    init(_ raw: String) {
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。.!！;；:："))
        var value = raw.trimmingCharacters(in: delimiters)
        func strip(_ rule: NSRegularExpression) -> Bool {
            let range = NSRange(value.startIndex..., in: value)
            guard rule.firstMatch(in: value, range: range) != nil else { return false }
            value = rule.stringByReplacingMatches(in: value, range: range, withTemplate: " ")
                .trimmingCharacters(in: delimiters)
            return true
        }
        let privacy = Self.removePrivacyRequests(from: &value)
        let noLearning = privacy.privateTurn
        value = value.trimmingCharacters(in: delimiters)
        if Self.delivery(value) != nil {
            mixed = nil
            scope = .session
            text = value
            return
        }
        if let subject = ListeningPlan.narratedSubject(value) {
            mixed = nil
            scope = .session
            text = subject
            return
        }
        if let plan = ListeningPlan.parse(value) {
            mixed = nil
            scope = .session
            specifiesSession = !plan.one
            afterSingle = plan.after
            text = plan.music
            return
        }
        if let report = VoiceReport.parse(value) {
            mixed = nil
            scope = .session
            text = report == .previous ? "" : "纯音乐"
            return
        }
        // Qualify only a complete control. “今晚旋律稳定一点” is private,
        // but titles starting with the same words are not instructions.
        if let hit = Self.beforeControl.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
           let span = Range(hit.range, in: value) {
            let rest = String(value[span.upperBound...]).trimmingCharacters(in: delimiters)
            if let first = Self.clauses(rest, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n")).first,
               ACEControls.parse(first) != nil || Direction.LengthEdit(first) != nil ||
                Direction.VocalForm.parse(first) != nil || Direction.DrumPart.parse(first) != nil {
                value = "仅本次，" + rest
            }
        }
        // A player cancellation is not an instruction to compose “照旧”.
        if Self.cancelsSingleTrack(value) || Self.cancelsReprise(value) || Self.clarification(value) != nil {
            mixed = nil
            scope = .session
            text = ""
            return
        }
        let single = Self.singleTrackBody(value)
        if let choice = SingingRequest.parse(single ?? value) {
            mixed = nil
            scope = .session
            specifiesSession = choice.session || privacy.session
            singing = choice.mode
            singingVoice = choice.voice
            singingDetails = choice.details
            singingIssue = choice.issue
            text = choice.issue == nil ? [choice.voice?.cue ?? "人声演唱", choice.details]
                .filter { !$0.isEmpty }.joined(separator: "，") : ""
            return
        }
        if let comment = Self.mixComment(single ?? value) {
            mixFeedback = comment.feedback
            specifiesSession = comment.period || privacy.session
            scope = .session
            text = comment.feedback.issue == nil ? comment.feedback.edits : ""
            if let preference = comment.save, !noLearning, single == nil, comment.feedback.issue == nil {
                mixed = (preference, text)
            } else { mixed = nil }
            return
        }
        if let edit = single {
            mixed = nil
            scope = .session
            let kit = Self.drumTurn(edit) ?? edit
            let part = Self.spokenVoiceChoice(kit) ?? kit
            let music = Self.resolveGenreChange(BandFeedback.parse(part) ?? part, choice: &bandChoice)
            text = Self.energyRequest(music) ?? music
            return
        }
        let negativeDeclaration = Self.negativePreference.firstMatch(
            in: value, range: NSRange(value.startIndex..., in: value)) != nil
        let negativeEnglishDeclaration = Self.negativeEnglishPreference.firstMatch(
            in: value, range: NSRange(value.startIndex..., in: value)) != nil
        value = Self.separateScopes(value).trimmingCharacters(in: delimiters)
        let parts = Self.scopeParts(value, trimming: delimiters)
        func starts(_ part: String, _ re: NSRegularExpression) -> Bool {
            re.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil
        }
        specifiesSession = privacy.session || parts.contains { starts($0, Self.sessionHead) }
        if parts.count > 1 {
            let temporaryIndex = parts.firstIndex { starts($0, Self.transient) }
            let declarationIndex = parts.firstIndex { starts($0, Self.preference) }
            if let t = temporaryIndex, let d = declarationIndex, min(t, d) == 0 {
                let boundary = max(t, d)
                // If the speaker changes scope twice, keep the turn private
                // and in spoken order. Swapping its halves could reverse the
                // very last correction.
                let firstScope = t < d ? Self.transient : Self.preference
                if parts.dropFirst(boundary + 1).contains(where: { starts($0, firstScope) }) {
                    mixed = nil
                    scope = .session
                    text = parts.map { MusicInstruction($0).text }.filter { !$0.isEmpty }.joined(separator: "，")
                    return
                }
                let first = parts.prefix(boundary).joined(separator: "，")
                let second = parts.dropFirst(boundary).joined(separator: "，")
                let saved = t < d ? second : first
                let current = t < d ? first : second
                let base = MusicInstruction(saved)
                let edit = MusicInstruction(current)
                // A privacy instruction anywhere vetoes the entire turn.
                mixed = !noLearning && base.scope == .preference && !base.text.isEmpty && base.text != "我" &&
                    edit.mixed == nil && !edit.text.isEmpty ? (saved, current) : nil
                scope = .session
                // A missing adjustment must not commit a partial statement
                // such as “以后别放这首，下一首清空记忆”.
                text = edit.text.isEmpty && starts(current, Self.nextTrack) ? "" :
                    [base.text, edit.text].filter { !$0.isEmpty }.joined(separator: "，")
                return
            }
            if let t = temporaryIndex, t > 0 {
                // An unlabeled introduction never makes today's request permanent.
                mixed = nil
                scope = .session
                let edit = MusicInstruction(parts.dropFirst(t).joined(separator: "，")).text
                // Do not let an invalid or cancelled next-track clause turn
                // the remaining words into a standalone recording veto.
                text = edit.isEmpty && starts(parts[t], Self.nextTrack) ? "" :
                    (Array(parts.prefix(t)) + [edit]).filter { !$0.isEmpty }.joined(separator: "，")
                return
            }
            // Each repeated prefix owns its own polarity. Never send the
            // extra "remember…" or "tonight…" words to the music model.
            if let first = parts.first, temporaryIndex == 0 || declarationIndex == 0 {
                let marker = temporaryIndex == 0 ? Self.transient : Self.preference
                if parts.dropFirst().contains(where: { starts($0, marker) }) {
                    mixed = nil
                    scope = noLearning || starts(first, Self.transient) ? .session : .preference
                    text = parts.map { starts($0, marker) ? MusicInstruction($0).text : $0 }
                        .filter { !$0.isEmpty }.joined(separator: "，")
                    return
                }
            }
        }
        mixed = nil
        // A plain “下一首” is temporary but can be paired with a lasting
        // preference in either order. Only strip it after separating scopes.
        if strip(Self.nextTrack) {
            scope = .session
            text = Self.memoryCommandStatus(value) == nil ? MusicInstruction(value).text : ""
            return
        }
        let temporary = strip(Self.transient)
        let declared = strip(Self.preference)
        if declared && !negativeDeclaration {
            // Strip recurrence only at the beginning of an actual command.
            // Quoted lyrics and a title such as “每首歌” remain subjects.
            let plain = value.replacingOccurrences(of: #"^(?:以后)?"# + Self.repeatedSong, with: "", options: .regularExpression)
            if !plain.isEmpty, plain != value, !Direction.isSubject(value),
               Direction.LengthEdit(plain) != nil || Direction.isRecordingBoundary(plain) ||
                Direction.VocalForm.parse(plain) != nil ||
                plain.range(of: #"^(?:英文|英语|粤语|普通话|男声|女声|纯音乐|钢琴|吉他)"#, options: .regularExpression) != nil {
                value = plain
            }
        }
        if declared && negativeDeclaration {
            // “不想要弦乐” leaves the auxiliary “要” after the scope prefix
            // has been removed. Normalize it before parsing so the saved
            // instruction stays natural and never becomes “不要要弦乐”.
            if negativeEnglishDeclaration {
                value = "don't like " + value
            } else {
                if value.hasPrefix("要") { value.removeFirst() }
                if !value.hasPrefix("不要") { value = "不要" + value }
            }
        }
        // A request for a burst of energy is about this session. Do not
        // turn a colloquial mood into a permanent genre preference.
        let kitChange = Self.drumTurn(value)
        if let kitChange { value = kitChange }
        let voiceChange = Self.spokenVoiceChoice(value)
        if let voiceChange { value = voiceChange }
        let feedback = BandFeedback.parse(value, declared: declared)
        if let feedback { value = feedback }
        if !Direction.isSubject(value) {
            // Resolve a choice or a change before both the editor and the
            // journal see it. A single performance should not vote for both.
            value = Self.resolveGenreChange(value, choice: &bandChoice, declared: declared)
        }
        let energy = Self.energyRequest(value, declared: declared)
        let hold = Direction.holdsTempo(value) && !Direction.onlyRoleEdits(value)
        scope = noLearning || temporary || (!declared && (energy != nil || hold || feedback != nil || voiceChange != nil || kitChange != nil || bandChoice)) ?
            .session : declared ? .preference : .automatic
        text = energy ?? value
    }

    // Keep a colloquial kit adjustment separate from whole-band dynamics.
    // Accept dictation without a comma only if each side is a complete edit.
    private static let kitCompanion = try! NSRegularExpression(pattern:
        #"^(?:(?:来点|给我来点|换成)?(?:硬摇滚|软摇滚|重金属|摇滚)|[躁燥]一点|换(?:个|成)?[男女](?:的唱|声))|(?:换(?:个|成)?[男女](?:的唱|声)|[躁燥]一点)$"#)
    private static let keepOthers = ["其他不变", "其他不动", "其他保持不变", "其他的别动"]
    private static let kitContrast = try! NSRegularExpression(pattern:
        #"^(?:我)?不是不要(?:鼓点?|架子鼓|鼓声)，?(?:而|只)?是(.+)$"#)
    private static let requireKit = try! NSRegularExpression(pattern:
        #"^(?:不能|不要|别再?|不可以)没有(?:鼓点?|架子鼓|鼓声)了?$"#)
    private static let holdKit = try! NSRegularExpression(pattern:
        #"^(?:(?:鼓点?|架子鼓|鼓声)(?:保持不变|不变|别动|别改)|(?:别动|别改)(?:鼓点?|架子鼓|鼓声))$"#)
    private static func drumTurn(_ raw: String) -> String? {
        guard raw.contains("鼓") || raw.contains("打击乐") || raw.localizedCaseInsensitiveContains("drum") ||
                raw.localizedCaseInsensitiveContains("percussion") else { return nil }
        let parts = clauses(raw, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n"))
        let joined = parts.joined(separator: "，")
        if let m = kitContrast.firstMatch(in: joined, range: NSRange(joined.startIndex..., in: joined)),
           let level = Direction.DrumPart.parse((joined as NSString).substring(with: m.range(at: 1))), level != .off {
            return level.cue
        }
        var changed = false
        var result = [String]()
        for part in parts {
            let line = part.trimmingCharacters(in: .whitespaces)
            guard !Direction.isSubject(line), !Direction.hasSections(line),
                  line.rangeOfCharacter(from: openingQuotes) == nil else { result.append(part); continue }
            let range = NSRange(line.startIndex..., in: line)
            if requireKit.firstMatch(in: line, range: range) != nil {
                result.append(Direction.DrumPart.steady.cue)
                changed = true
                continue
            }
            if holdKit.firstMatch(in: line, range: range) != nil {
                changed = true
                continue
            }
            let suffix = keepOthers.first(where: line.hasSuffix)
            let command = suffix.map { String(line.dropLast($0.count)) } ?? line
            if let level = Direction.DrumPart.spokenLevel(command) {
                result.append(level.cue)
                changed = true
                continue
            }
            let onlyKit = command.hasPrefix("只把") || command.hasPrefix("只让")
            if onlyKit || suffix != nil,
               let level = Direction.DrumPart.parse(onlyKit ? String(command.dropFirst()) : command) {
                result.append(level.cue)
                changed = true
                continue
            }
            // Dictation may omit the break between a complaint about
            // the old style and a change to one player in the new band.
            if let start = line.range(of: #"(?:架子鼓|鼓|打击乐)"#, options: .regularExpression)?.lowerBound,
               start != line.startIndex, let level = Direction.DrumPart.parse(String(line[start...])),
               let correction = BandFeedback.lightReport(String(line[..<start])) {
                result += [correction, level.cue]
                changed = true
                continue
            }
            if let match = kitCompanion.firstMatch(in: line, range: range),
               let span = Range(match.range, in: line) {
                let first = span.lowerBound == line.startIndex
                let other = first ? String(line[span.upperBound...]) : String(line[..<span.lowerBound])
                if let level = Direction.DrumPart.parse(other) {
                    let companion = String(line[span])
                    result += first ? [companion, level.cue] : [level.cue, companion]
                    changed = true
                    continue
                }
            }
            result.append(part)
        }
        guard changed else { return nil }
        return result.filter { !keepOthers.contains($0) }.joined(separator: "，")
    }

    private static let singerCorrection = try! NSRegularExpression(pattern:
        #"^(?:我)?(?:明明)?(?:说好(?:了|的)?是?|说的是|说要|要的是)([男女]声)(?:(?:怎么|为什么|为啥)(?:还|又)?(?:变成|变成了|有|是|换成)|不是(?:要)?)(纯音乐|纯器乐|[男女]声)(?:了|呢|呀|啊)?$"#)
    private static let restoreSinger = try! NSRegularExpression(pattern:
        #"^(?:这首不要纯音乐了|我改主意了)?(?:恢复|加回|把)(?:刚才的)?([男女]声)(?:加回来)?$"#)

    // Normalize complete spoken instructions before inferring the song
    // subject or learning preferences. A direction can name the *old*
    // singer, the replacement, or just the level of the existing vocal.
    private enum SingerEdit {
        private static let singer = #"([男女])(?:声|主唱|歌手)"#
        private static let leadIn = #"^(?:请|麻烦|能不能|可不可以|帮我|给我|还是){0,3}"#
        private static let ending = #"(?:了|吧|啊|呀|呢|吗)?$"#
        private static let tail = try! NSRegularExpression(pattern: leadIn +
            #"(?:先)?(?:把|将)?"# + singer + #"(?:就)?(?:先|暂时|临时)?"# +
            #"(?:换掉|去掉|拿掉|撤掉|去除|取消|(?:不要|别|不用)(?:再)?(?:有|用|唱|演唱|加|保留)?)"# + ending)
        private static let remove = try! NSRegularExpression(pattern: leadIn +
            #"(?:先|暂时)?(?:换掉|撤掉)"# + singer + ending)
        private static let keep = try! NSRegularExpression(pattern: leadIn +
            #"(?:(?:别|不要|不用)(?:再)?(?:(?:把|将)?([男女])(?:声|歌手|主唱)换掉|换掉([男女])(?:声|歌手|主唱))|(?:我?不是|别)不要([男女])声)"# + ending)
        private static let leaveAlone = try! NSRegularExpression(pattern: leadIn +
            #"(?:别|不要)(?:碰|动|换)(?:这个)?[男女]声"# + ending)
        private static let pair = #"(?:男声[和跟、或]?女声|女声[和跟、或]?男声|男女声)"#
        private static let neither = try! NSRegularExpression(pattern: leadIn +
            #"(?:(?:不要|不用|去掉)"# + pair + "|" + pair + #"都(?:不要|不用|去掉))"# + ending)
        // The homophones 男生/女生 are people in most sentences. Require
        // a singing verb before treating them as a request for a voice.
        private static let sung = #"([男女])(?:生|的|声|主唱|歌手)(?:来)?(?:演唱|唱)(?:这首歌?|歌词|歌)?"#
        private static let avoid = try! NSRegularExpression(pattern: leadIn +
            #"(?:先|暂时)?(?:别|不用|不要|不想让)(?:再)?(?:让|用|请)?"# + sung + ending)
        private static let select = try! NSRegularExpression(pattern: leadIn +
            #"(?:(?:把|将)?[男女](?:声|主唱|歌手|生|的)(?=换|改))?(?:再|先)?"# +
            #"(?:换成|换个|换一个|改成|改用|改为|换|让|请|用)(?:一?个)?"# + sung + ending)
        private static let person = try! NSRegularExpression(pattern: leadIn +
            #"([男女])(?:生|的)(?:来)?(?:唱|演唱)(?:这首歌?|歌词|歌)?"# + ending)
        private static let plainVeto = try! NSRegularExpression(pattern: leadIn +
            #"(?:先)?(?:别|不要|不用)(?:再)?(?:用|加)?"# + singer + ending)
        private static let replacement = try! NSRegularExpression(pattern:
            #"^(.+?(?:拿掉|换掉|不要|唱)了?)(?:还是|改成|换成|我要|用)([男女])声$"#)
        private static let adjunct = try! NSRegularExpression(pattern:
            #"(?:再|更|稍微)?[躁燥猛炸燃](?:起来|一点儿?|一些|点)|速度不变|保持原速|速度别变"#)
        private static let connector = try! NSRegularExpression(pattern: #"^(?:但是|不过|然后|但)"#)
        private static let relativeLevel = try! NSRegularExpression(pattern:
            #"^人声(?:比(?:"# + Direction.NamedMix.instrument + #")小一?[点些]|(?:不要|别)比(?:"# +
            Direction.NamedMix.instrument + #")(?:大声?|响亮?))$"#)
        private static let singingLevel = try! NSRegularExpression(pattern:
            #"^唱得?((?:再|稍微|更)?(?:轻|弱|小声|响亮|响|清楚|清晰|突出)一?[点些]儿?)$"#)
        private static let passage = #"(主歌|副歌|桥段|间奏|前奏|尾奏)"#
        private static let sectionHead = try! NSRegularExpression(pattern: leadIn +
            #"((?:只|仅|就)?(?:在|给|把|让|改|调整)?|只改动|仅改动)"# + passage +
            #"(?:部分|这一段|这段|的时候|的)?(.+)$"#)
        private static let sectionOnly = try! NSRegularExpression(pattern:
            #"^(?:只|仅)(?:在|改动?|调整|修改|给)"# + passage + #"(?:部分|这段)?$"#)
        private static let joint = try! NSRegularExpression(pattern:
            #"^(?:把|让)?"# + passage + #"(?:和|跟|与|、)"# + passage + #"(?:都|一起)(.+)$"#)
        private static let typedSinger = try! NSRegularExpression(pattern:
            #"^(?:(?:把|将)?[男女](?:声|主唱|歌手)(?=换|改))?(?:换成|换为|换回|改成|改用|改为|切换到|换|让|用|由|加上|加入)?"#
            + singer + #"(?:来)?(?:演唱|唱歌?)?"# + ending)
        private static let localLanguage = try! NSRegularExpression(pattern:
            #"英语|英文|普通话|国语|中文|粤语|广东话"#)

        private static func voice(_ pattern: NSRegularExpression, _ line: String) -> String? {
            let value = line as NSString
            guard let match = pattern.firstMatch(in: line, range: NSRange(location: 0, length: value.length))
            else { return nil }
            for i in 1..<match.numberOfRanges where match.range(at: i).location != NSNotFound {
                return value.substring(with: match.range(at: i)) + "声"
            }
            return nil
        }

        static func trailingVeto(_ line: String) -> String? { voice(tail, line) }

        // A change of singer is scoped to a passage. In “只在副歌换男声”
        // only the change is local. “只在副歌唱” still limits singing itself.
        static func scoped(_ raw: String) -> String? {
            guard raw.contains("歌") || raw.contains("桥段") || raw.contains("奏"),
                  raw.contains("男") || raw.contains("女") || raw.contains("乐器") else { return nil }
            let line = raw.filter { !$0.isWhitespace }
            let full = line as NSString
            guard let match = sectionHead.firstMatch(in: line, range: NSRange(location: 0, length: full.length))
            else { return nil }
            let whereOnly = full.substring(with: match.range(at: 1))
            let name = full.substring(with: match.range(at: 2))
            var body = full.substring(with: match.range(at: 3))
            if ["只保留乐器", "只要乐器", "只听乐器", "只用乐器"].contains(body) { return name + "纯音乐" }
            let languages = localLanguage.matches(in: body, range: NSRange(body.startIndex..., in: body))
            guard languages.count < 2 else { return nil }
            var language = ""
            if let label = languages.first, let span = Range(label.range, in: body) {
                language = String(body[span])
                body.removeSubrange(span)
            }
            let choice = standalone(body) ?? voice(plainVeto, body).map { "不要" + $0 } ?? voice(typedSinger, body)
            guard let choice, ["男声", "女声", "不要男声", "不要女声", "纯音乐"].contains(choice) else { return nil }
            // Never turn a rejected language into a positive assignment by
            // detaching it from “不要英文女声” and moving it to the front.
            if !language.isEmpty, choice != "男声" && choice != "女声" { return nil }
            // Keep simple existing descriptions and their original scope.
            if whereOnly.isEmpty && (body == choice || body == choice + "演唱") { return nil }
            return name + language + choice
        }

        static func separate(_ raw: String) -> [String] {
            guard raw.contains("男") || raw.contains("女"),
                  raw.contains("歌") || raw.contains("桥段") || raw.contains("奏"),
                  !Direction.isSubject(raw), raw.rangeOfCharacter(from: openingQuotes) == nil else { return [raw] }
            let line = raw.trimmingCharacters(in: .whitespaces)
            let ns = line as NSString
            if let match = joint.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let command = ns.substring(with: match.range(at: 3))
                let parts = [1, 2].map { ns.substring(with: match.range(at: $0)) + command }
                if parts[0] != parts[1], parts.allSatisfy({ scoped($0) != nil }) { return parts }
            }
            let parts = Direction.separatePassages(line)
            return parts.count > 1 && parts.contains(where: { scoped($0) != nil }) ? parts : [raw]
        }

        // Bind an isolated scope on either side of the request before a
        // standalone singer change can be interpreted as a global one.
        static func joinScoped(_ parts: [String]) -> [String] {
            guard parts.count > 1 else { return parts }
            func join(_ marker: String, _ command: String) -> String? {
                let line = marker.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let hit = sectionOnly.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
                else { return nil }
                return scoped("只改" + (line as NSString).substring(with: hit.range(at: 1)) + command)
            }
            var result = [String]()
            for part in parts {
                if let prior = result.last, let merged = join(prior, part) ?? join(part, prior) {
                    result[result.endIndex - 1] = merged
                } else { result.append(part) }
            }
            return result
        }

        static func cue(_ raw: String) -> String? {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "？? \t")).filter { !$0.isWhitespace }
            if line.hasPrefix("唱"), let hit = singingLevel.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                return "人声" + (line as NSString).substring(with: hit.range(at: 1))
            }
            guard line.contains("男") || line.contains("女") else { return nil }
            if let single = standalone(line) { return single }
            let range = NSRange(line.startIndex..., in: line)
            if let hit = replacement.firstMatch(in: line, range: range),
               standalone((line as NSString).substring(with: hit.range(at: 1)))?.hasPrefix("不要") == true {
                return (line as NSString).substring(with: hit.range(at: 2)) + "声"
            }
            // Some dictation engines deliver no punctuation. Split only
            // at an edge, and require both halves to be complete commands.
            guard let match = adjunct.firstMatch(in: line, range: range),
                  let span = Range(match.range, in: line) else { return nil }
            let first = span.lowerBound == line.startIndex
            guard first || span.upperBound == line.endIndex else { return nil }
            let other = first ? String(line[span.upperBound...]) : String(line[..<span.lowerBound])
            let phrase = first ? connector.stringByReplacingMatches(in: other,
                range: NSRange(other.startIndex..., in: other), withTemplate: "") : other
            let veto = voice(plainVeto, phrase).map { "不要" + $0 }
            guard let part = standalone(phrase) ?? veto else { return nil }
            let change = String(line[span])
            return first ? change + "，" + part : part + "，" + change
        }

        private static func standalone(_ line: String) -> String? {
            let range = NSRange(line.startIndex..., in: line)
            if neither.firstMatch(in: line, range: range) != nil { return "纯音乐" }
            if leaveAlone.firstMatch(in: line, range: range) != nil { return "人声保持不变" }
            if let retained = voice(keep, line) { return retained }
            if let removed = trailingVeto(line) ?? voice(remove, line) ?? voice(avoid, line) {
                return "不要" + removed
            }
            if let replacement = voice(select, line) ?? voice(person, line) { return replacement }
            // A fader gesture on an existing voice cannot change its
            // gender, clear a veto, or add a new instrument to the song.
            let male = line.contains("男声"), female = line.contains("女声")
            guard male != female else { return nil }
            let part = male ? "男声" : "女声"
            var balance = line.replacingOccurrences(of: part, with: "人声")
            for keep in ["但别换掉", "不要换", "别换掉"] where balance.hasSuffix(keep) {
                balance.removeLast(keep.count)
                break
            }
            if relativeLevel.firstMatch(in: balance, range: NSRange(balance.startIndex..., in: balance)) != nil {
                return part + "轻一点"
            }
            guard let mix = Direction.NamedMix(balance), mix.name == "人声" else { return nil }
            switch mix.action {
            case .soft: return part + "轻一点"
            case .firm: return part + "更突出"
            default: return nil
            }
        }
    }

    fileprivate static func scopedSinger(_ text: String) -> String? { SingerEdit.scoped(text) }

    // Automatic playback has no explicit direction. A local singer change
    // still needs the audible song as its starting point in that case.
    var changesPassageSinger: Bool {
        guard scope == .session, mixed == nil, text.contains("男") || text.contains("女"),
              Direction.hasSections(text) else { return false }
        let parts = Self.clauses(text, separatedBy: CharacterSet(charactersIn: "，,。;；！!\n"))
        return parts.contains { part in
            guard !Direction.isSubject(part) else { return false }
            if SingerEdit.scoped(part) != nil { return true }
            // The editor may have already joined “只改副歌，换成男声”.
            return Direction.SectionCue(part)?.namedSinger == true
        }
    }

    private static func spokenVoiceChoice(_ input: String) -> String? {
        if ["只要乐器", "只听乐器", "只保留乐器", "只用乐器", "只想听乐器", "纯乐器"].contains(input) { return "纯音乐" }
        if ["女声", "男声", "女声演唱", "男声演唱", "人声演唱", "人声"].contains(input) { return nil }
        guard input.contains("声") || input.contains("唱") || input.contains("歌手") || input.contains("乐器") else { return nil }
        let value = input.components(separatedBy: CharacterSet(charactersIn: "，,。！!；;？?… \n")).joined()
        let range = NSRange(value.startIndex..., in: value)
        if let match = singerCorrection.firstMatch(in: value, range: range) {
            let wanted = (value as NSString).substring(with: match.range(at: 1))
            if wanted != (value as NSString).substring(with: match.range(at: 2)) { return wanted }
        }
        if let match = restoreSinger.firstMatch(in: value, range: range) {
            return (value as NSString).substring(with: match.range(at: 1))
        }
        switch value {
        case "恢复人声", "加回人声", "把人声加回来", "人声加回来", "想听有人唱的歌",
             "听有人唱的歌", "我不是不要人声", "不是不要人声只是不要哼唱":
            return "人声演唱"
        case "我说要女声不是纯音乐", "不是纯音乐我要女声": return "女声"
        case "我说要男声不是纯音乐", "不是纯音乐我要男声": return "男声"
        case "把人声拿掉", "只保留乐器不要歌声", "不要唱不要哼不要说话只要纯音乐":
            return "纯音乐"
        default:
            guard input.contains("男") || input.contains("女") || input.contains("唱") || input.contains("乐器") else { return nil }
            let original = clauses(input, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n"))
            let bound = SingerEdit.joinScoped(original.flatMap(SingerEdit.separate))
            var changed = bound != original
            let parts = bound.map { raw -> String in
                // Preserve the wording until the section parser merges
                // singer, language and instruments with earlier edits.
                if SingerEdit.scoped(raw) != nil {
                    changed = true
                    return raw
                }
                guard let cue = SingerEdit.cue(raw) else { return raw }
                changed = true
                return cue
            }
            return changed ? parts.joined(separator: "，") : nil
        }
    }

    // A correction names the rejected style as well as the wanted one.
    // Match complete clauses only, before the genre parser or journal sees
    // them. In particular, "不是" inside a lyric isn't a general veto.
    private enum BandFeedback {
        private static let genre = #"(?:硬摇滚|软摇滚|民谣摇滚|独立摇滚|爵士摇滚|流行摇滚|摇滚|重金属|金属乐|民谣|轻音乐|爵士|古典|电子乐)"#
        private static let wanted = #"(?:我要的是|我想要的是|我说的是|我想听的是|我?想听点?|我想要|我要|请给我|给我|换成|改成|来一首|来首|来点|来个|要|听|是)"#
        // A report describes two different things: what the listener
        // requested and what arrived. Only use the request, in either
        // order. Require an explicit report marker, so “想听摇滚还是民谣”
        // or an actual folk-rock request is not a correction.
        private static let desiredStyle =
            #"(?:说好的?|我(?:明明)?(?:点的|说的?|要的|想听的|想要的)是?|我?想听点?|我要听?|给我来点|来点)(?:真正的|正宗的)?("# +
            genre + #")(?:风格|音乐|乐)?(?:呢|啊|呀|吧)?[？?]?"#
        private static let heardStyle =
            #"(?:(?:这首歌?|这|你)?(?:怎么|为什么|为啥)(?:听起来|听着|给的|放的)?(?:还|又|仍然)?(?:给我)?(?:放的?是?|来|是|变成了?|成了?|给的是)|"# +
            #"(?:结果|放的|给我的|生成的|听起来|听着|明明)(?:却|还|又|仍然)?是|还是偏|(?:这首歌?|这)?(?:也|还是|听着|听起来)?太像?)"# +
            #"(?:偏|像)?(?:通俗)?("# + genre + #")(?:风格|音乐|乐|类|味)?了?[呢啊呀吧]?[？?]?"#
        private static let heardLast = try! NSRegularExpression(pattern: "^" + desiredStyle + "，?" + heardStyle + "$")
        private static let heardFirst = try! NSRegularExpression(pattern: "^" + heardStyle + "，?" + desiredStyle + "$")
        private static let target = wanted + #"(?:真正的|正宗的|更硬的)?("# + genre + #")(?:风格|音乐|乐)?(?:吧|啊)?$"#
        private static let rejected = #"(?:(?:我要的|我想要的|我说的|我想听的|这首歌?|这)?不是(?:想听|要)?|这(?:首歌?)?还是|(?:这首歌?|这)?(?:听起来)?(?:还是|仍然)?(?:太像|太|像极了))"#
        private static let negativeFirst = try! NSRegularExpression(pattern:
            "^" + rejected + "(" + genre + #")(?:风格|音乐|乐)?了?，?(?:而|但|而是|但是|应该)?"# + target)
        private static let positiveFirst = try! NSRegularExpression(pattern:
            #"^(?:我说要听|我说要|我说|我要听|我想听的|"# + wanted + #")?(?:真正的|正宗的|真)?("# + genre + #")(?:风格|音乐|乐)?，?(?:而|但)?不是("# + genre + #")(?:风格|音乐|乐)?[啊呀]?$"#)
        private static let named = try! NSRegularExpression(pattern:
            #"^(?:我说的是|我要的是|我想听的是|我想要的是|(?:给我|来点|来首|来一首|来个|要|我想听|我要|我要听)(?:真正的|正宗的|真))("# + genre + #")(?:风格|音乐|乐)?$"#)
        private static let stronger = try! NSRegularExpression(pattern:
            #"^(?:这首歌?)?(?:太轻(?:柔)?了|(?:不要|别)(?:这么|那么)轻|不够重|不够猛|不够躁|不要那么温柔)，?(?:"# +
            wanted + #")?(?:真正的|正宗的|更硬的)?("# + genre + #")(?:风格|音乐|乐)?(?:吧|啊)?$"#)
        private static let tooLight = try! NSRegularExpression(pattern:
            #"^(?:(?:这首歌?|这)?(?:听起来|听着)?(?:还是|仍然|也|有点)?(?:太像|太)|(?:听着|听起来|怎么|这首歌?)还是)(民谣|轻音乐)(?:味|风格)?了?$"#)
        private static let stillLight = try! NSRegularExpression(pattern:
            #"^(?:(?:你)?(?:给我的|给的|生成的)|这首歌?|这)?(?:听起来|听着)?(?:(?:还|还是|依然|仍然|怎么还是|怎么又)(?:有点儿?|有些|比较)?(?:像是?|偏向?|更像)|怎么(?:还|又)是)(?:通俗)?(民谣|轻音乐)(?:风格|类|味|的感觉)?了?[啊呢]?[？?]?$"#)

        static func lightReport(_ clause: String) -> String? {
            let words = clause.replacingOccurrences(of: " ", with: "")
            guard let m = stillLight.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) else { return nil }
            return "不要" + (words as NSString).substring(with: m.range(at: 1))
        }
        private static let repeatVeto = try! NSRegularExpression(pattern:
            #"^(?:别|不要)再?(?:给我)?(?:放|播|来)?("# + genre + #")了，?"# + target)
        private static let vetoLast = try! NSRegularExpression(pattern:
            #"^(?:给我)?(?:来点|来首|我想听|我要|想听点?)("# + genre + #")，?(?:别|不要)再(?:给我)?(?:放|播|来)?("# + genre + #")了?$"#)
        private static let rejectedInstead = try! NSRegularExpression(pattern:
            #"^(?:我)?不是(?:不要|不听|不喜欢)("# + genre + #")，?(?:而)?是(?:不要|不听|不喜欢)("# + genre + #")$"#)
        private static let missing = try! NSRegularExpression(pattern:
            #"^(?:这首歌?|听起来)?(?:还是|还)?(?:不够|一点也不|一点都不|更|要更)(摇滚|重金属|金属)(?:一?[点些]|了)?$"#)
        private static let attached = try! NSRegularExpression(pattern:
            #"^("# + genre + #")((?:再|更)?[躁燥猛炸狠硬重]一?[点些])$"#)
        // A speaker can reject a tempo change while asking for more force
        // or vice versa. Only consume a complete two-axis contrast. A title,
        // a section, an instrumental part and render speed are not edits here.
        private static let change = #"(?:再|更|变|再变)?(?:快|慢)(?:一?点儿?|一些)?|(?:速度|节奏)?(?:加快|提速|加速|放慢|减速|变快|变慢)(?:速度|节奏|一点)?"#
        private static let force = #"(?:加强|增强)(?:演奏)?力度|(?:力度|演奏力度)?(?:再|更|变|再变)?(?:[躁燥猛炸燃重硬强轻弱]|有冲击力)(?:起来|一?点儿?|一些)?"#
        private static let reject = #"(?:(?:我说的|我要的|我的意思)?不是(?:要|让它)?|(?:请)?(?:别|不要|不用)(?:再)?)"#
        private static let want = #"(?:(?:而|但|但是)?(?:我要的是|我说的是|我要|只要|是要|是|要|请)?)"#
        private static let styleNotTempo = try! NSRegularExpression(pattern:
            "^(?:我说的|我要的)?不是(?:要)?(?:轻快|更快|快一?点|加快速度|加速)，?(?:而)?" + target)
        private static let tempoThenForce = try! NSRegularExpression(pattern:
            "^" + reject + "(?:太快|" + change + ")，?" + want + "(" + force + ")(?:吧|啊)?$")
        private static let forceThenTempo = try! NSRegularExpression(pattern:
            "^" + want + "(" + force + ")，?(?:但(?:是)?|而)?" + reject + "(?:太快|" + change + ")(?:了|吧)?$")
        private static let rejectForce = try! NSRegularExpression(pattern:
            "^" + reject + "(?:" + force + ")，?" + want + "(" + change + ")(?:吧|啊)?$")
        private static let preferTempo = try! NSRegularExpression(pattern:
            "^" + want + "(" + change + ")，?(?:但(?:是)?|而)?" + reject + "(?:" + force + ")(?:了|吧)?$")

        private static func tempoContrast(_ words: String, declared: Bool) -> String? {
            guard !words.contains("轻快"), words.contains("快") || words.contains("慢") || words.contains("速") else { return nil }
            func value(_ pattern: NSRegularExpression) -> String? {
                let range = NSRange(words.startIndex..., in: words)
                guard let match = pattern.firstMatch(in: words, range: range),
                      let part = Range(match.range(at: 1), in: words) else { return nil }
                return String(words[part])
            }
            if let force = value(tempoThenForce) ?? value(forceThenTempo) {
                let cue: String
                if force.contains("轻") || force.contains("弱") {
                    cue = Direction.Intensity.contained.rawValue
                } else if force.contains(where: { "躁燥猛炸燃".contains($0) }) {
                    cue = "躁一点"
                } else {
                    cue = Direction.driveCue
                }
                // An explicit long-term preference never saves today's BPM.
                return declared ? cue : cue + "，" + Direction.playingTempoCue
            }
            if let tempo = value(rejectForce) ?? value(preferTempo) {
                return tempo.contains("慢") || tempo.contains("减速") ? "再慢一点" : "再快一点"
            }
            return nil
        }

        private static func resolve(_ phrase: String, declared: Bool) -> String? {
            let words = phrase.replacingOccurrences(of: " ", with: "")
            if let contrast = tempoContrast(words, declared: declared) { return contrast }
            let ns = words as NSString
            func captures(_ pattern: NSRegularExpression) -> [String]? {
                guard let m = pattern.firstMatch(in: words, range: NSRange(location: 0, length: ns.length)) else { return nil }
                return (1..<m.numberOfRanges).map {ns.substring(with: m.range(at: $0))}
            }
            if !declared {
                if let pair = captures(heardLast), pair[0] != pair[1] { return pair[0] }
                if let pair = captures(heardFirst), pair[0] != pair[1] { return pair[1] }
            }
            if let style = captures(styleNotTempo)?.first {
                return declared ? style : style + "，" + Direction.playingTempoCue
            }
            if let pair = captures(rejectedInstead), pair[0] != pair[1] { return "不要" + pair[1] }
            if let style = captures(missing)?.first {
                return (style == "摇滚" ? "硬摇滚" : "重金属") + "，力度增强"
            }
            if let pair = captures(negativeFirst), pair[0] != pair[1] { return pair[1] }
            if let pair = captures(positiveFirst), pair[0] != pair[1] { return pair[0] }
            if let pair = captures(repeatVeto), pair[0] != pair[1] { return "不要" + pair[0] + "，" + pair[1] }
            if let pair = captures(vetoLast), pair[0] != pair[1] { return pair[0] + "，不要" + pair[1] }
            if let style = captures(stronger)?.first, style.contains("摇滚") || style.contains("金属") {
                return style + "，力度增强"
            }
            if let parts = captures(attached) { return parts[0] + "，力度增强" }
            if let style = captures(named)?.first { return style }
            // A complaint alone does not justify a permanent genre ban.
            if let style = captures(tooLight)?.first { return declared ? "" : "不要" + style }
            if !declared { return lightReport(words) }
            return nil
        }

        static func parse(_ text: String, declared: Bool = false) -> String? {
            guard text.contains("摇滚") || text.contains("金属") || text.contains("民谣") ||
                  text.contains("轻音乐") || text.contains("快") || text.contains("慢") || text.contains("速")
            else { return nil }
            let parts = MusicInstruction.clauses(text, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            var edited = false, index = 0, values = [String]()
            while index < parts.count {
                let item = parts[index]
                if index + 1 < parts.count, let pair = resolve(item + "，" + parts[index+1], declared: declared) {
                    values.append(pair)
                    index += 2
                    edited = true
                    continue
                }
                if let one = resolve(item, declared: declared) {
                    values.append(one)
                    edited = true
                } else { values.append(item) }
                index += 1
            }
            return edited ? values.filter { !$0.isEmpty }.joined(separator: "，") : nil
        }
    }

    private static let drive = try! NSRegularExpression(pattern:
        #"^(?:请|给我|帮我|让它|让音乐|音乐|节奏|来点|来首|来一首|我想听|想听|我想要|想要|我要|要|能不能|可以|再|更|稍微|比较|有点)*[躁燥](?:起来|一?[点些](?:儿)?|一点点)(?:的?(?:歌|音乐|曲子))?(?:吧|啊|呀|了)?$"#)
    // "不是太猛，是不够猛" can be dictated with or without punctuation.
    // Restrict the repair to an explicit opposing pair and the same adjective.
    private static let reverseEnergy = try! NSRegularExpression(pattern:
        #"^(?:我说的)?不是(太|不够)([躁燥猛炸])了?，?(?:而)?是(太|不够)\2了?$"#)
    private static let push = try! NSRegularExpression(pattern:
        #"^(?:这首歌?|听起来)?(?:还是|还|仍然)?(?:不够[躁燥猛燃炸]|(?:请|给我|稍微|再|更)?[猛燃炸狠]一?[点些]儿?|来点[躁燥猛燃炸]的)(?:吧|啊|了)?$"#)
    private static let ease = try! NSRegularExpression(pattern:
        #"^(?:但(?:是)?|不过|只是|就是)?(?:请|稍微|再|有点)?(?:(?:不要|不用|别|不想要)(?:再)?(?:这么|那么|太|过于)?[躁燥猛炸]|不(?:那么|这么)[躁燥猛炸]|(?:太|有点|过于)[躁燥猛炸]|(?:力度|演奏力度|整体力度)?收(?:敛)?一?[点些]|力度(?:小|弱|轻)一?[点些]|别这么猛|太猛)(?:了|吧|啊)?(?:[，\s]*(?:但(?:是)?|不过)?(?:还(?:是|要)|保持|保留)(硬摇滚|摇滚|重金属)(?:风格)?)?$"#)
    private static let keepBand = try! NSRegularExpression(pattern:
        #"^(?:但(?:是)?|不过)?(?:还(?:是|要)|保持|保留|继续)(硬摇滚|摇滚|重金属)(?:风格)?$"#)
    private static let genreShift = try! NSRegularExpression(pattern:
        #"^(?:把|从)?(?:摇滚|硬摇滚|重金属|金属乐|民谣|轻音乐|爵士|古典|电子乐)(?:风格)?(?:换成|换为|改成|改为|变成|换到)(摇滚|硬摇滚|重金属|金属乐|民谣|轻音乐|爵士|古典|电子乐)(?:风格)?$"#)

    private static let bandAlternatives = try! NSRegularExpression(pattern:
        #"^(?:请|给我|我?想听点?|(?:给我)?来(?:点|首|一首|一些)|希望(?:给我?|来)一?[些点])?(?:摇滚乐?或(?:者)?重金属|重金属或(?:者)?摇滚乐?)(?:\s*等?音乐|乐|都行|都可以)?[吧啊呀]?$"#)

    private static func resolveGenreChange(_ input: String, choice: inout Bool, declared: Bool = false) -> String {
        guard input.contains("摇滚") || input.contains("金属") ||
            input.localizedCaseInsensitiveContains("rock") else { return input }
        let parts = clauses(input, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
        var changed = false
        let edits = parts.map { raw -> String in
            let part = raw.trimmingCharacters(in: .whitespaces)
            // Keep scope parsing above this normalization. In particular,
            // "remember I don't like ..." and "tonight ..." differ in scope.
            if let veto = Piece.BandColor.veto(part) {
                changed = true
                return "不要" + veto.rawValue
            }
            if let match = genreShift.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) {
                changed = true
                return (part as NSString).substring(with: match.range(at: 1))
            }
            if !declared, bandAlternatives.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil {
                changed = true
                choice = true
                return "重金属"
            }
            // Dictated lists often lack punctuation. Only split a complete
            // list of rejected subgenres or an explicit named contrast.
            if part.hasPrefix("不要") {
                let items = part.dropFirst(2).components(separatedBy: CharacterSet(charactersIn: "和与或、"))
                if items.count > 1, items.allSatisfy({ Piece.BandColor.veto("不要" + $0) != nil }) {
                    changed = true
                    return items.map { "不要" + $0 }.joined(separator: "，")
                }
                if let split = part.range(of: #"但(?:是)?(?:要|保留|换成|想听|来点)"#, options: .regularExpression) {
                    let veto = String(part[..<split.lowerBound])
                    let positive = String(part[split.upperBound...])
                    if Piece.BandColor.veto(veto) != nil,
                       ["摇滚", "硬摇滚", "重金属"].contains(positive) || Piece.BandColor.veto("不要" + positive) != nil {
                        changed = true
                        return veto + "，" + positive
                    }
                }
            }
            return raw
        }
        return changed ? edits.joined(separator: "，") : input
    }

    private static func energyRequest(_ input: String, declared: Bool = false) -> String? {
        guard ["躁","燥","收","力度","冲击力","猛","燃","炸","狠","硬","重","摇滚","重金属","aggressive","intense","intensity"].contains(where: {
            input.localizedCaseInsensitiveContains($0)
        }) else { return nil }
        var parts = clauses(input, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if input.contains("吵") || input.contains("刺耳") {
            // The listener is asking for drive without harshness, not
            // slower music or a ban on drums. Keep an exact mix cue.
            let smooth = #"^(?:但(?:是)?|不过)?(?:不要|别|不用)(?:太|那么)?(?:吵|刺耳)(?:了|吧)?$"#
            parts = parts.flatMap { part -> [String] in
                guard !Direction.isSubject(part) else { return [part] }
                if part.range(of: smooth, options: .regularExpression) != nil { return [Direction.smoothMix] }
                guard let split = part.range(of: #"(?:但(?:是)?|不过)?(?:不要|别|不用)(?:太|那么)?(?:吵|刺耳)(?:了|吧)?$"#,
                                             options: .regularExpression) else { return [part] }
                let energy = String(part[..<split.lowerBound])
                guard drive.firstMatch(in: energy, range: NSRange(energy.startIndex..., in: energy)) != nil else { return [part] }
                return [energy, Direction.smoothMix]
            }
        }
        if input.contains("不是") {
            for i in parts.indices.reversed() where parts[i].contains("不是") {
                for last in (i...min(i+1, parts.count-1)).reversed() {
                    let pair = parts[i...last].joined(separator:"，") as NSString
                    guard let match = reverseEnergy.firstMatch(in: pair as String, range: NSRange(location:0,length:pair.length)),
                          pair.substring(with:match.range(at:1)) != pair.substring(with:match.range(at:3)) else { continue }
                    let cue = pair.substring(with:match.range(at:3)) + pair.substring(with:match.range(at:2))
                    parts.replaceSubrange(i...last, with:[cue])
                    break
                }
            }
        }
        var changed = parts.contains(Direction.smoothMix)
        var result = [String]()
        for part in parts {
            let range = NSRange(part.startIndex..., in: part)
            if let match = ease.firstMatch(in: part, range: range) {
                if match.range(at: 1).location != NSNotFound {
                    result.append((part as NSString).substring(with: match.range(at: 1)))
                }
                result.append(Direction.Intensity.contained.rawValue)
            } else if let match = keepBand.firstMatch(in: part, range: range) {
                result.append((part as NSString).substring(with: match.range(at: 1)))
            } else if ["摇滚继续", "硬摇滚继续", "重金属继续"].contains(part) {
                result.append(String(part.dropLast(2)))
            } else if ["别太有冲击力", "不要太有冲击力", "冲击力弱一点",
                       "力度收敛", "力度减弱", "减弱力度", "减轻力度", "演奏力度收敛", "演奏力度轻一点",
                       "less aggressive", "less intense", "less intensity", "reduce the intensity"].contains(part.lowercased()) {
                result.append(Direction.Intensity.contained.rawValue)
            } else if ["恢复正常力度", "力度恢复默认", "恢复原来的力度", "恢复默认力度", "还原力度",
                       "reset intensity"].contains(part.lowercased()) {
                result.append(Direction.normalIntensity)
            } else if ["力度增强", "增强力度", "加强力度", "力度强一点", "力度更强", "力度再强一点",
                       "演奏力度增强", "演奏力度强一点", "more aggressive", "more intense",
                       "more intensity", "increase the intensity"].contains(part.lowercased()) {
                result.append(Direction.driveCue)
            } else if ["再重一点", "再硬一点", "不够重", "还不够重", "不够硬",
                       "再有冲击力一点", "更有冲击力", "更有冲击力一点", "再有点冲击力",
                       "不够有冲击力", "还不够有冲击力"].contains(part) {
                result.append(Direction.driveCue)
            } else if drive.firstMatch(in: part, range: range) != nil || push.firstMatch(in: part, range: range) != nil {
                let named = MusicTrait.parse(MusicTrait.globalClauses(in: input))
                let explicit = named.traits.contains { $0.group == "style" }
                // Only a temporary gesture can suggest a default genre.
                // A saved intensity must refine the listener's actual style.
                let cue = declared || explicit || named.excluded.contains(.rock) ? Direction.driveCue : "硬摇滚"
                if result.last != cue { result.append(cue) }
            } else {
                result.append(part)
                continue
            }
            changed = true
        }
        return changed ? result.joined(separator: "，") : nil
    }
}

// The preview only executes changes the local instrument can actually render.
struct Direction: Equatable, Sendable {
    // Performance intensity is independent of tempo, volume and the balance
    // of individual instruments. It travels with the take, never as a genre.
    enum Intensity: String, Sendable {
        case contained = "力度收一点"
        case pushed = "增强力度和节奏冲击感"
    }
    var intensity: Intensity?
    var intensityTempo: Int?
    enum Piano: String, Sendable { case more = "钢琴多些", less = "钢琴少些", off = "去掉钢琴" }
    // A pianist can play the lead quietly. Keep touch independent of the
    // arrangement so a volume edit does not demote a lead or expand a solo.
    enum PianoTouch: String, Sendable {
        case soft = "钢琴轻一点", firm = "钢琴更明显"

        init?(_ text: String) {
            switch MusicTrait.pianoLevel(text) {
            case .less: self = .soft
            case .more: self = .firm
            case nil where text.range(of: #"钢琴(?:音色|声音)?(?:再|更)?(?:轻柔|柔和|温柔)(?:一?[点些])?$"#,
                                      options: .regularExpression) != nil: self = .soft
            default: return nil
            }
        }
    }
    // Store dynamics in the editable request so equality, history replay and
    // queue matching all see a level change without promoting piano to lead.
    enum PianoBacking: String {
        case light = "钢琴伴奏轻一点", regular = "钢琴伴奏", full = "钢琴伴奏更明显"

        static func level(in text: String) -> Self {
            switch MusicTrait.pianoLevel(text) {
            case .less: return .light
            case .more: return .full
            default: return .regular
            }
        }
    }
    enum Feel: String, Sendable { case calm = "舒缓些", brisk = "轻快些" }
    // Role volume is independent of the choice of instrument and of tempo.
    // Keep these controls out of the clause list used for swapping players.
    enum Level: String, Sendable { case soft = "轻一点", firm = "更突出" }
    // Keep the mix as an editable clause, independent of the singer and language.
    enum VocalMix: String { case soft = "人声轻一点", firm = "人声更突出" }
    var leadLevel: Level?
    var backingLevel: Level?

    struct RoleEdit {
        enum Action { case soft, firm, normal, keep, onlyLead }
        let lead: Bool
        let name: String?
        let action: Action

        // Match a whole instruction. A lyric subject, an unfamiliar instrument
        // or a section-local change must not become a global volume control.
        private static let chinese = try! NSRegularExpression(pattern:
            #"^(?:请)?(不要|别|不用)?(?:把|让|将)?(钢琴|原声吉他|木吉他|电吉他|吉他|小提琴|大提琴|中提琴|长笛|弦乐|贝斯)?(?:的)?(伴奏|铺底|主奏|主旋律|领奏)(?:的)?(?:声音|音量)?(?:请|要|可以)?(?:再|更|稍微|稍|略微|稍稍)?(?:调得|调|放|变|改得|改成|变得)?(?:再|更|稍微)?(轻柔|柔和|小声|轻|弱|淡|小|低|少|突出|明显|清楚|清晰|响亮|响|大声|强|大|多|恢复正常|回到正常|正常|恢复|不变|保持不变|别动|不要变|不要太响|别太响|别太突出|不要太突出)(?:一?[点些]儿?|一些些)?(?:吧|就好)?$"#)
        private static let english = try! NSRegularExpression(pattern:
            #"^(?:please )?(don't |do not )?(?:make |turn |keep |restore |bring )?(?:the )?(?:(softer|quieter|lighter|louder|stronger|more prominent) )?(?:(acoustic guitar|electric guitar|guitar|piano|violin|cello|flute|viola|bass|strings) )?(accompaniment|backing|lead|main melody|melody)(?: (?:a little |a bit |slightly |even )?(softer|quieter|lighter|louder|stronger|more prominent|back to normal|to normal|normal|unchanged|the same|down|up))?$"#)

        init?(_ line: String) {
            let text = line.lowercased().trimmingCharacters(in: .whitespaces)
            if text == MusicTrait.melodic.cue || text == MusicTrait.restrainedRhythm.cue { return nil }
            if ["只要主奏", "只留主奏", "只保留主奏", "去掉伴奏", "不要伴奏", "伴奏不要了",
                "remove the backing", "remove the accompaniment", "lead only"].contains(text) {
                lead = false; name = nil; action = .onlyLead
                return
            }
            if ["保留主旋律", "保持主旋律", "保留主奏", "保持主奏", "保持伴奏", "主旋律照旧", "保持主旋律不变",
                "保留伴奏", "伴奏照旧", "速度不变", "节奏不变", "拍子不变", "保持原速",
                "keep the tempo", "same tempo", "keep the rest", "keep the main melody"].contains(text) {
                lead = true; name = nil; action = .keep
                return
            }
            let range = NSRange(text.startIndex..., in: text)
            let match: NSTextCheckingResult
            let chinese: Bool
            if let hit = Self.chinese.firstMatch(in: text, range: range) {
                match = hit; chinese = true
            } else if let hit = Self.english.firstMatch(in: text, range: range) {
                match = hit; chinese = false
            } else { return nil }
            func group(_ i: Int) -> String {
                let r = match.range(at: i)
                return r.location == NSNotFound ? "" : (text as NSString).substring(with: r)
            }
            let part = group(chinese ? 2 : 3)
            name = part.isEmpty ? nil : part
            lead = !["伴奏", "铺底", "backing", "accompaniment"].contains(group(chinese ? 3 : 4))
            let value = chinese ? group(4) : (group(5).isEmpty ? group(2) : group(5))
            guard !value.isEmpty || text.hasPrefix("keep ") else { return nil }
            if !group(1).isEmpty { action = .keep; return }
            switch value {
            case "恢复正常", "回到正常", "正常", "恢复", "back to normal", "to normal", "normal": action = .normal
            case "不变", "保持不变", "别动", "不要变", "unchanged", "the same", "": action = .keep
            case "突出", "明显", "清楚", "清晰", "响亮", "响", "大声", "强", "大", "多",
                 "louder", "stronger", "more prominent", "up": action = .firm
            default: action = .soft
            }
        }

        var level: Level? {
            switch action {
            case .soft: return .soft
            case .firm: return .firm
            default: return nil
            }
        }
    }

    // Resolve "guitar softer" against the current arrangement. Matching a
    // whole clause keeps instrument names in subjects and section edits inert.
    struct NamedMix {
        let name: String
        let singer: String?
        let lead: Bool?
        let action: RoleEdit.Action
        let other: String?
        // A limit negates an extreme, not the instrument. Give the trait
        // parser the same reading even without an existing duet to edit.
        private(set) var limitCue: String?
        private static let names = [
            "piano":"钢琴", "guitar":"吉他", "acoustic guitar":"吉他", "木吉他":"吉他",
            "原声吉他":"吉他", "electric guitar":"电吉他", "violin":"小提琴", "cello":"大提琴",
            "flute":"长笛", "viola":"中提琴", "bass":"贝斯", "strings":"弦乐",
            "歌声":"人声", "主唱":"人声", "vocal":"人声", "vocals":"人声"
        ]
        static func identity(_ value: String) -> String { names[value] ?? value }
        static let instrument = #"钢琴|原声吉他|木吉他|电吉他|吉他|小提琴|大提琴|中提琴|长笛|弦乐|贝斯|acoustic guitar|electric guitar|guitar|piano|violin|cello|flute|viola|bass|strings"#
        private static let player = try! NSRegularExpression(pattern:
            #"^(?:请|please )?(.*?)("# + instrument + #"|[男女]声|人声|歌声|主唱|vocals?)(主奏|主旋律|领奏|伴奏|铺底| lead| accompaniment| backing)?(?:的?(?:声音|音量|声)| volume)?(.*?)$"#)
        private static let after = try! NSRegularExpression(pattern:
            #"^(?:再|更|稍微|稍|稍稍|略微)?(?:调得|调|放|变得|变|改得|改成)?(?:再|更|稍微)?(轻柔|柔和|温柔|小声|轻|弱|淡|小|低|少|突出|明显|清楚|清晰|响亮|响|大声|强|大|高|多|有存在感|加大|降低|加强|减弱)(?:一?[点些]儿?|一些些)?(?:吧|就好)?$"#)
        private static let before = try! NSRegularExpression(pattern:
            #"^(?:再|稍微)?(多|少|增强|加强|提高|增大|调高|调大|减少|减弱|减小|降低|调低|调小|弱化|淡化)(?:一?[点些]儿?)?$"#)
        private static let cover = try! NSRegularExpression(pattern:
            #"^(?:盖过|压过|抢了?)("# + instrument + #"|主旋律|主奏)(?:的?风头)?$"#)
        private static let limit = try! NSRegularExpression(pattern:
            #"^(?:调得?|放得?|开得?|变得?)?(?:太|那么|这么|过于)(响亮|响|大声|大|重|强|突出|明显|抢|吵|多|轻|小声|小|弱|淡|少)(?:了|吧)?$"#)

        init?(_ clause: String) {
            let line = clause.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(line.startIndex..., in: line)
            guard let hit = Self.player.firstMatch(in: line, range: range) else { return nil }
            func group(_ i: Int) -> String {
                let r = hit.range(at: i)
                return r.location == NSNotFound ? "" : (line as NSString).substring(with: r).trimmingCharacters(in: .whitespaces)
            }
            let head = group(1), tail = group(4), role = group(3)
            let player = group(2)
            singer = (player == "女声" || player == "男声") ? player : nil
            name = singer == nil ? Self.identity(player) : "人声"
            lead = role.isEmpty ? nil : ["主奏","主旋律","领奏","lead"].contains(role)
            func value(_ rule: NSRegularExpression, _ text: String) -> String? {
                guard let m = rule.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
                return (text as NSString).substring(with: m.range(at: 1))
            }
            let prevent = ["不要让","别让","不要把","别把"].contains(head)
            let rest: String?
            if prevent { rest = tail }
            else if head.isEmpty && (tail.hasPrefix("别") || tail.hasPrefix("不要")) {
                rest = String(tail.dropFirst(tail.hasPrefix("别") ? 1 : 2))
            } else if tail.isEmpty && (head.hasPrefix("别") || head.hasPrefix("不要")) {
                let modifier = head.dropFirst(head.hasPrefix("别") ? 1 : 2)
                rest = String(modifier.hasSuffix("的") ? modifier.dropLast() : modifier)
            } else { rest = nil }
            if let rest {
                if let word = value(Self.limit, rest) {
                    other = nil
                    action = ["轻","小声","小","弱","淡","少"].contains(word) ? .firm : .soft
                    let part = lead.map { $0 ? "主奏" : "伴奏" } ?? ""
                    limitCue = name + part + (action == .soft ? "轻一点" : "更突出")
                    return
                }
                if let target = value(Self.cover, rest) {
                    other = Self.identity(target)
                    action = .soft
                    return
                }
            }
            other = nil
            if prevent || ["do not turn the","don't turn the","do not make the","don't make the"].contains(head) {
                guard value(Self.after, tail) != nil || ["up","down","softer","louder","quieter"].contains(tail) else { return nil }
                action = .keep
            } else if ["","把","让","将","make","make the","turn","turn the","the"].contains(head) {
                switch tail {
                case "保留","不变","保持不变","别动","不要变","unchanged","the same": action = .keep
                case "恢复正常","回到正常","正常","back to normal","normal": action = .normal
                case "听不清","有点听不清","听不见","听不到","太轻了","太轻","太小","太小了",
                     "有点小","有点小了","有点太小了","有点轻","小了点","少了",
                     "too quiet","louder","stronger","up","should be louder","more prominent": action = .firm
                case "太响","太响了","太大声","太大声了","太大","太大了","太重了","太多了","太抢","太抢了",
                     "too loud","quieter","softer","lighter","down","should be quieter": action = .soft
                default:
                    guard let word = value(Self.after, tail) else { return nil }
                    action = ["轻柔","柔和","温柔","小声","轻","弱","淡","小","低","少","降低","减弱"].contains(word) ? .soft : .firm
                }
            } else if tail.isEmpty {
                switch head {
                case "别动","保留","保持","keep","keep the","don't change the","do not change the": action = .keep
                case "我听不到","听不到","听不清","我听不清","听不见","我听不见","louder","more","stronger","more prominent","increase","increase the","turn up","turn up the": action = .firm
                case "更柔和的","更轻柔的","softer","quieter","lighter","less","lower","reduce","reduce the","turn down","turn down the": action = .soft
                default:
                    guard let word = value(Self.before, head) else { return nil }
                    action = ["多","增强","加强","提高","增大","调高","调大"].contains(word) ? .firm : .soft
                }
            } else { return nil }
        }
    }

    // An individual player can leave more space between notes without
    // changing the song's beat. Keep this as a local phrasing edit, not
    // a ban on the instrument or a new tempo vote.
    struct PartPace {
        let player: String
        let spaced: Bool

        private static let names = NamedMix.instrument +
            #"|吉它|鼓点?|打击乐|主旋律|领奏|主奏|铺底|伴奏|女声|男声|人声|歌声|主唱|演唱|唱歌|唱"#
        private static let limit = try! NSRegularExpression(pattern:
            #"^(?:请)?(?:(?:别|不要|不能)(?:再)?)?(?:让|把|将)?("# + names +
            #")(?:主奏|伴奏|领奏|铺底)?(?:的?(?:节奏|速度|语速))?(?:别|不要|不能)?(?:再)?(?:弹奏|演奏|演唱|弹|拉|吹|唱|敲|打|调|变)?[得的]?(?:别|不要|不能)?(?:太|那么|这么|过于)(快|慢)(?:了|吧)?$"#)
        private static let qualifier = try! NSRegularExpression(pattern:
            #"^(?:请)?(?:不要|别)太(快|慢)的("# + names + #")$"#)
        private static let saved = try! NSRegularExpression(pattern:
            #"^按原拍让("# + names + #")(?:乐句|咬字)(舒展留白|紧凑连贯)$"#)

        init?(_ input: String) {
            guard input.contains("快") || input.contains("慢") || input.contains("按原拍让") else { return nil }
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let range = NSRange(text.startIndex..., in: text)
            let match: NSTextCheckingResult
            let reversed: Bool
            if let hit = Self.limit.firstMatch(in: text, range: range) ??
                Self.saved.firstMatch(in: text, range: range) {
                match = hit; reversed = false
            } else if let hit = Self.qualifier.firstMatch(in: text, range: range) {
                match = hit; reversed = true
            } else { return nil }
            let name = (text as NSString).substring(with: match.range(at: reversed ? 2 : 1))
            let value = (text as NSString).substring(with: match.range(at: reversed ? 1 : 2))
            switch name {
            case "唱", "唱歌", "演唱": player = "人声"
            case "铺底": player = "伴奏"
            case "主旋律", "领奏": player = "主奏"
            case "吉它": player = "吉他"
            case "鼓点": player = "鼓"
            default: player = NamedMix.identity(name)
            }
            spaced = value == "快" || value == "舒展留白"
        }

        var cue: String {
            let voice = ["人声", "男声", "女声"].contains(player)
            return "按原拍让" + player + (voice ? "咬字" : "乐句") + (spaced ? "舒展留白" : "紧凑连贯")
        }
    }

    static func hasNamedMix(_ text: String) -> Bool {
        text.components(separatedBy: CharacterSet(charactersIn: "，。；,;！!\n")).contains { NamedMix($0) != nil }
    }

    func appliesNamedMix(_ text: String) -> Bool {
        let turns = text.components(separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard turns.contains(where: { NamedMix($0) != nil }) else { return false }
        let free = request.components(separatedBy: "，").map(Clause.init)
        return turns.allSatisfy {
            guard let edit = NamedMix($0) else { return RoleEdit($0) != nil || PartPace($0) != nil }
            return edit.name == "人声" || Self.part(for: edit, in: free) != nil
        }
    }

    // A lead-in is an explicit reference to the playing take, not a genre
    // request or a vote. Recognize only anchored, affirmative expressions.
    private static let currentIntro = try! NSRegularExpression(pattern:
        #"^(?:就|请)?(?:(?:像|跟|和)(?:当前|现在|正在播的|现在播的|正在播放的)?这首(?:歌|曲子)?(?:一样|差不多)|这首(?:歌|曲子)?(?:挺好听|挺好|真好听|很好听|不错|我喜欢)|(?:沿着|照着|按)这首(?:歌|曲子)?(?:的风格|继续|来)|我喜欢这首(?:歌|曲子)?|(?i:like this (?:one|song|track)|same as (?:this one|this track)|i like this (?:one|song)))(?=$|[，。；,;！!\s]|再|稍|慢|快|伴奏|主奏|主旋律|保留|别|只要|把)"#)

    static func currentEdit(_ text: String) -> String? {
        // The short spoken form is anchored to the audible recording.
        // An unqualified "再慢一点" still adjusts the pending request.
        if let lead = text.range(of: #"^(?:这首歌?|这一首歌?)[，, ]*(?=(?:再|更|稍微|稍)?(?:快|慢)一?[点些]儿?[啊吧]?[。.!！]?$)"#,
                                 options: .regularExpression) {
            return String(text[lead.upperBound...])
        }
        guard let match = currentIntro.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return (text as NSString).substring(from: NSMaxRange(match.range))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "，。；,;！!")))
    }

    static func hasRoleEdit(_ text: String) -> Bool {
        text.components(separatedBy: CharacterSet(charactersIn: "，。；,;！!\n")).contains {
            RoleEdit($0) != nil || NamedMix($0) != nil || PartPace($0) != nil || MusicTrait.keptPart($0) != nil
        }
    }

    static func onlyRoleEdits(_ text: String) -> Bool {
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return !clauses.isEmpty && clauses.allSatisfy { RoleEdit($0) != nil || PartPace($0) != nil }
    }

    static func isSubject(_ text: String) -> Bool {
        var line = text.trimmingCharacters(in: .whitespaces).lowercased()
        if line.hasPrefix("音乐要求：") { line = String(line.dropFirst("音乐要求：".count)) }
        let literal = MusicInstruction.unquoted(line)
        if ["…", "主歌歌词写成…", "副歌歌词写成…"].contains(literal) { return true }
        return ["主题是", "主题改成", "歌名叫", "歌名是", "标题是", "歌词是", "歌词里有一句", "关于", "写一首关于", "来一首关于",
                "theme is ", "the theme is ", "title is ", "the title is ", "lyrics are ", "song about ", "a song about ", "write a song about "]
            .contains(where: line.hasPrefix)
    }

    var piano: Piano?
    var pianoTouch: PianoTouch?
    var feel: Feel?
    var request = ""
    enum VocalLanguage: String, Codable, Sendable {
        case mandarin = "普通话", english = "英语", cantonese = "粤语"
        var description: String {
            switch self {
            case .mandarin: return "Mandarin Chinese"
            case .english: return "English"
            case .cantonese: return "Cantonese Chinese"
            }
        }
    }
    var targetBPM: Int?
    var targetSeconds: Int?
    var fullEnding = false
    var automaticDuration: Bool { targetSeconds == nil && excluded.lengths.isEmpty && !fullEnding }
    var ace = ACEControls()
    var meter: String?
    var keyscale: String?
    var vocalLanguage: VocalLanguage?
    // A count affects occurrences of the same sung chorus, never the
    // sampler's repetition penalty. Nil inherits a declaration. Automatic
    // explicitly releases it without losing a setting on the other axis.
    struct VocalForm: Equatable, Codable, Sendable {
        enum Count: String, Codable, Sendable { case once, twice, automatic }
        enum Outro: String, Codable, Sendable { case instrumental, omit, automatic }
        var chorus: Count?
        var outro: Outro?

        var resolved: Self {
            Self(chorus: chorus == .automatic ? nil : chorus,
                 outro: outro == .automatic ? nil : outro)
        }
        var instrumentalTail: Bool {
            outro == .instrumental || (chorus == .once && outro != .omit)
        }
        mutating func overlay(_ change: Self) {
            if let count = change.chorus { chorus = count }
            if let ending = change.outro { outro = ending }
        }
        func label(hasSungOutro: Bool) -> String? {
            var values = [String]()
            switch chorus {
            case .once: values.append("副歌只唱一遍")
            case .twice: values.append("副歌唱两遍")
            case .automatic: values.append("副歌次数自动")
            case nil: break
            }
            if !hasSungOutro {
                if instrumentalTail { values.append("器乐收尾") }
                else if outro == .omit { values.append("不要尾奏") }
                else if outro == .automatic { values.append("尾奏自动") }
            }
            return values.isEmpty ? nil : values.joined(separator: " · ")
        }

        private static let once =
            #"^(?:(?:这首歌?|整首歌?|整曲|全曲|所有)?(?:歌词|副歌部分|副歌|唱词|原词|每句歌词)?(?:只|就|仅)?(?:演唱|唱|出现|保留)?(?:一|1)(?:遍|次)(?:就好|就行|即可)?|"# +
            #"(?:不要|不用|别|不|避免)(?:再)?(?:重复(?:唱)?|重唱|反复唱)(?:歌词|原词|唱词|副歌)|(?:副歌|歌词|原词)(?:不要|别|不)(?:再)?(?:重复(?:唱)?|重唱|反复唱)|"# +
            #"(?:不要|别)(?:唱两遍|唱第二遍)|副歌只来一遍|no repeated lyrics|"# +
            #"(?:(?:only |just )?(?:sing |play ))?(?:the )?(?:lyrics|chorus|refrain) (?:only |just )?once|(?:only |just )?sing (?:only |just )?once|"# +
            #"(?:don't|don’t|do not|never) repeat (?:the )?(?:lyrics|chorus|refrain))$"#
        private static let twice =
            #"^(?:(?:副歌部分|副歌)(?:只|就|一共|总共)?(?:演唱|唱|出现|保留)?(?:两|二|2)(?:遍|次)|(?:再唱一遍|重复一次)副歌|副歌(?:再唱一遍|再来一遍|重复一次)|(?:sing |play )?(?:the )?(?:chorus|refrain) (?:twice|two times)|repeat the chorus once)$"#
        private static let ending =
            #"^(?:(?:唱完(?:后|以后)?|唱完歌词(?:后)?|最后|结尾|尾奏|剩下的时间)?(?:就|只)?(?:留给|交给|用|留|保留|加|加入|来一段)?(?:器乐|乐器|纯音乐|伴奏)(?:来)?(?:收尾|结尾|尾奏)?|instrumental outro|(?:finish|end) with an instrumental(?: outro)?)$"#

        static func parse(_ raw: String) -> Self? {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard text.contains("唱") || text.contains("歌") || text.contains("词") || text.contains("尾") ||
                  text.contains("结尾") || text.contains("chorus") || text.contains("lyrics") ||
                  text.contains("outro") || text.contains("sing ") || text.contains("refrain") ||
                  text.contains("instrumental") else { return nil }
            guard !Direction.isSubject(text) else { return nil }
            let command = text.replacingOccurrences(of: #"^(?:但是|不过|改成|改为|还是|但|but\s+)?\s*(?:请帮我|帮我|请|please\s+)?\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "。!！.吧"))
            switch command {
            // Keep authored sections in the arrangement (including their
            // original caption and positions relative to other players).
            case "尾奏纯音乐", "尾奏器乐", "尾奏伴奏", "结尾纯音乐": return nil
            case "恢复默认副歌次数", "副歌次数恢复默认", "副歌次数自动", "恢复默认重复次数",
                 "reset chorus count", "default chorus count": return Self(chorus: .automatic)
            case "恢复默认尾奏", "尾奏恢复默认", "尾奏自动", "恢复默认收尾", "reset outro", "default outro":
                return Self(outro: .automatic)
            case "不要尾奏", "别加尾奏", "去掉尾奏", "不要器乐尾奏", "取消尾奏", "no outro", "without an outro":
                return Self(outro: .omit)
            case "恢复默认副歌次数和尾奏", "恢复默认歌词结构":
                return Self(chorus: .automatic, outro: .automatic)
            default: break
            }
            if let cut = command.range(of: "唱完"), cut.lowerBound != command.startIndex,
               cut.upperBound != command.endIndex,
               command[cut.lowerBound...].range(of: ending, options: .regularExpression) != nil,
               let count = parse(String(command[..<cut.lowerBound]))?.chorus {
                return Self(chorus: count, outro: .instrumental)
            }
            if command.range(of: once, options: .regularExpression) != nil { return Self(chorus: .once) }
            if command.range(of: twice, options: .regularExpression) != nil { return Self(chorus: .twice) }
            if command.range(of: ending, options: .regularExpression) != nil {
                return Self(outro: .instrumental)
            }
            return nil
        }
    }
    var vocalForm = VocalForm()
    // A recommendation never requests a singer. It is used only if the
    // composition already has a vocal slot. Keep it out of explicit edits.
    var suggestedLanguage: VocalLanguage?
    // This belongs to a single personalized take, never to a hard filter
    // or the input of a later user edit.
    var suggestedBPM: Int?
    // An inferred instrumental lead must not cancel a normal vocal slot.
    // A deliberate lead or solo instruction keeps its stronger semantics.
    var suggestedLead = false
    // A broad automatic style with no evidence for hard playing. Never
    // substitute this for a named subgenre or an explicit genre switch.
    var suggestedBand: MusicTrait?
    // Submission metadata only. A refinement must not turn a suggested
    // instrument into permission to skip a requested arrangement stage.
    var inferredBandPlayers = false
    // A previous tempo or length adjustment can borrow a solo or pair
    // without explicitly asking for it. Keep provenance by instrument:
    // adding a singer can turn the borrowed solo into an accompaniment.
    var borrowedParts: Set<String> = []
    mutating func markBorrowedArrangement() {
        for raw in request.components(separatedBy: "，") {
            let part = Clause(raw)
            if part.solo || part.role { borrowedParts.formUnion(part.players) }
        }
    }
    // Only an original, single-language vocal prompt submitted by this
    // player. This value is never encoded in memory, shelf or favorites.
    struct LyricSheet: Equatable, Sendable {
        let sourceID: Int
        let variation: Int
        let words: String
        let language: VocalLanguage
        let female: Bool

        // Join only the generated two-line verse and two-line chorus.
        // Keep the four lines verbatim; never strip a role, repeated
        // refrain, custom section or a requested instrumental passage.
        var connectedWords: String? {
            let lines = words.components(separatedBy: "\n")
            guard lines.count == 6, lines[0] == "[Verse]", lines[3] == "[Chorus]",
                  [1, 2, 4, 5].allSatisfy({ !lines[$0].isEmpty && !lines[$0].hasPrefix("[") }) else { return nil }
            return [lines[0], lines[1], lines[2], lines[4], lines[5]].joined(separator: "\n")
        }
    }
    var lyricSheet: LyricSheet?
    var lyricDelivery: MusicInstruction.LyricDelivery?
    // Keep the singer and language underneath the temporary technique.
    // Language applies again when the listener asks to sing words.
    var singing: MusicInstruction.Singing?
    var isHumming: Bool { singing == .humming }
    // An entry instruction is not an Intro section. "No intro" can still
    // describe an instrumental, whereas "sing right away" asks for a voice.
    enum VocalOpening: String, Sendable {
        case noIntro = "不要前奏", singFirst = "开头就唱", instrumentalIntro = "保留前奏"

        // Match whole commands only. Do not turn "前奏不要人声", "前奏短一点",
        // a quoted title or a subject containing these words into a removal.
        private static let omit =
            #"(?:不要[有加]?|不用|别加|不加|去掉|拿掉|取消|跳过|省去|省略|删掉|无|没有)(?:纯音乐|器乐|任何)?前奏|"# +
            #"(?:把)?前奏(?:不要了?|去掉|取消|跳过|拿掉|删掉)|(?:no|skip|remove|without|drop|omit)\s+(?:(?:an?|the)\s+)?(?:instrumental\s+)?intro"#
        private static let restore =
            #"(?:恢复|保留|加回|加上|还是要|不要去掉|别去掉|别跳过|不要跳过)(?:原来(?:的)?)?前奏|(?:把)?前奏(?:恢复|加回来|保留)|"# +
            #"(?:不要|别)(?:开头|开场|一开始)?(?:就|直接|马上)(?:开)?唱|(?:restore|keep|bring back|add|start with|don't skip|do not skip)\s+(?:(?:an?|the)\s+)?(?:instrumental\s+)?intro"#
        private static let sing =
            #"(?:(?:开头|开场|一开头|一开始|一?上来|从第一拍|从第一句)(?:就|直接|就直接|马上|立刻)?|直接|马上|立刻|早点)(?:开唱|唱歌?|开始唱|进人声|有人声)|"# +
            #"(?:人声|歌声|主唱)(?:早点|早一点|直接|一开始就|开头就|从第一拍)(?:进来?|进入|加入|出现)|"# +
            #"(?:start|begin)\s+(?:with\s+(?:the )?vocals?|singing)(?:\s+(?:immediately|right away))?|"# +
            #"sing (?:right away|immediately|from the (?:start|first beat))|vocals? (?:from the (?:start|first beat)|on beat one|right away|immediately)"#
        private static let singer =
            #"(?:英语|英文|中文|普通话|粤语)?(?:女声|男声|女歌手|男歌手)(?:演?唱(?:一首)?(?:英文|英语|中文|普通话|粤语)歌?|演唱)?|(?:female|male)\s+vocals?"#
        private static let command = try! NSRegularExpression(
            pattern: #"^(?:请|please\s+)?(?:让|由)?(?<singer>"# + singer + #")?\s*(?:(?<restore>"# +
                restore + ")|(?<omit>" + omit + ")|(?:(?:" + omit + #")\s*)?(?:"# + sing +
                #")|(?:开头|开场|一开始|一上来)(?:就|直接)(?:有|上|加|加入|来)?(?<entry>女声|男声)(?:演唱|开唱|唱)?)(?:\s*(?:让|由)?(?<trailing>"# +
                singer + #"))?(?:吧|了| please)?$"#,
            options: .caseInsensitive)

        static func parse(_ text: String) -> (mode: Self, singer: String?)? {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let hit = command.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
            let mode: Self = hit.range(withName: "restore").location != NSNotFound ? .instrumentalIntro :
                hit.range(withName: "omit").location != NSNotFound ? .noIntro : .singFirst
            // Dictation can put the language and singer before or after the command.
            let name = ["trailing", "entry", "singer"].map { hit.range(withName: $0) }
                .first { $0.location != NSNotFound }
            return (mode, name.map { (value as NSString).substring(with: $0) })
        }
    }
    var vocalOpening: VocalOpening?
    // Dropping an instrumental lead leaves the melody open, not the choice
    // of singer. Keep this weaker than an explicit voice or section request.
    var retainsInstrumental = false
    // An excluded value differs from an unspecified one. Carry it through
    // queue equality, personalization and later edits, without echoing it to ACE.
    struct Exclusions: Equatable, Sendable {
        var tempos = Set<Int>()
        var lengths = Set<Int>()
        var meters = Set<String>()
        var keys = Set<String>()
        var languages = Set<VocalLanguage>()
        var summary: String? {
            let values = tempos.sorted().map { "\($0) BPM" } + lengths.sorted().map { "\($0) 秒" } +
                meters.sorted() + keys.sorted() + languages.map(\.rawValue).sorted()
            return values.isEmpty ? nil : "不要" + values.joined(separator: "、")
        }
    }
    var excluded = Exclusions()
    // Carried through the queue and manual replay, even after the next edit.
    var sessionOnly = false
    // The scope can be private, but a fixed BPM, metre, key or length
    // never specifies a style. Compare the full direction so a seed,
    // named performer or future control cannot accidentally qualify.
    var onlyFixedControls: Bool {
        guard targetBPM != nil || meter != nil || keyscale != nil || targetSeconds != nil else { return false }
        var controls = Direction(sessionOnly: sessionOnly)
        controls.targetBPM = targetBPM
        controls.meter = meter
        controls.keyscale = keyscale
        controls.targetSeconds = targetSeconds
        controls.fullEnding = fullEnding
        return controls == self
    }

    // Check the words too. "A little slower" and "keep the rest" can
    // leave only numbers in the result but still refer to another take.
    static func setsOnlyFixedControls(_ text: String, voice: MusicTrait? = nil) -> Bool {
        var controls = Direction()
        var chosen: MusicTrait?
        for part in MusicInstruction.clauses(text, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n")) {
            let clause = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if clause.isEmpty { continue }
            if case .offset = LengthEdit(clause) { return false }
            let rest = controls.extractControls(clause).text
            if rest.isEmpty { continue }
            guard voice != nil, chosen == nil,
                  let next = Direction(request: rest).simpleVoiceChoice else { return false }
            chosen = next
        }
        if let voice {
            guard controls.excluded == .init() else { return false }
            // A later turn can change just the numbers. "Sing in English"
            // supplies generic vocals but leaves a named singer in place.
            if let chosen {
                return chosen == voice || (chosen == .vocal && voice != .instrumental && controls.vocalLanguage != nil)
            }
            return controls.onlyFixedControls || controls.vocalLanguage != nil
        }
        return controls.onlyFixedControls
    }

    // A named voice or an instrumental request can leave the genre open.
    // Keep simpleVoiceChoice strict: stock also has to verify every numeric
    // control and the singing language before a recording can be reused.
    var voiceWithControls: MusicTrait? {
        guard !request.isEmpty else { return nil }
        var rest = self
        rest.request = ""
        rest.sessionOnly = false
        rest.vocalLanguage = nil
        guard rest == Direction() || rest.onlyFixedControls else { return nil }
        return Direction(request: request).simpleVoiceChoice
    }
    // The same mix can be rejected twice on different takes. Never let
    // an earlier WAV satisfy the replacement just because its tags say
    // "instrumental". This identity never goes to ACE or the journal.
    var instrumentalRepair: Int?
    // The same bounds as the player and ACE request. Old or damaged
    // metadata may be missing, and never supplies arbitrary prompt text.
    static func recordedTempo(_ value: Int?) -> Int? {
        guard let value, (1...300).contains(value) else { return nil }
        return value
    }
    static func recordedDurationTarget(_ value: Int?) -> Int? {
        guard let value, (10...600).contains(value) else { return nil }
        return value
    }
    static func recordedMeter(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 5 else { return nil }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let beats = Int(parts[0]), (1...32).contains(beats),
              String(beats) == parts[0], ["2", "4", "8", "16"].contains(parts[1]) else { return nil }
        return value
    }
    static func recordedKey(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 10,
              value.range(of: #"^[A-G][#♭]? (major|minor)\z"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    var renderedMeter: String? {
        if let meter { return meter }
        guard !excluded.meters.isEmpty else { return nil }
        return ["4/4", "3/4", "6/8", "2/4", "5/4", "7/8"].first { !excluded.meters.contains($0) }
    }
    var renderedKey: String? {
        if let keyscale { return keyscale }
        guard !excluded.keys.isEmpty else { return nil }
        return ["C major", "G major", "A minor", "D major", "E minor", "F major"].first { !excluded.keys.contains($0) }
    }
    var timesignature: Int? { renderedMeter?.split(separator: "/").first.flatMap { Int($0) } }
    var lyricLanguage: VocalLanguage? {
        if let vocalLanguage { return vocalLanguage }
        if !sessionOnly, excluded.languages.isEmpty, let suggestedLanguage { return suggestedLanguage }
        return [VocalLanguage.mandarin, .english, .cantonese].first { !excluded.languages.contains($0) }
    }
    var language: String? {
        if isHumming { return nil }
        let selected = excluded.languages.isEmpty && suggestedLanguage == nil ? vocalLanguage : lyricLanguage
        return selected.map { $0 == .english ? "en" : "zh" }
    }
    var requiresExactMatch: Bool {
        intensity != nil || sessionOnly || singing != nil || lyricSheet != nil || vocalForm != .init() || ace != ACEControls() || !request.isEmpty || leadLevel != nil || backingLevel != nil || pianoTouch != nil || targetBPM != nil || !automaticDuration ||
            meter != nil || keyscale != nil || vocalLanguage != nil || vocalOpening != nil || retainsInstrumental || excluded != Exclusions()
    }
    var label: String {
        let hasRole = pianoTouch != nil || (piano == .less && MusicTrait.pianoAccompanies(request)) ||
            (piano == .more && request.range(of: #"钢琴(?:主奏|领奏)|(?:主奏|领奏)(?:用|是)?钢琴|(?i:\blead piano\b|\bpiano lead\b)"#, options: .regularExpression) != nil)
        let levels = [leadLevel.map { "主奏" + $0.rawValue }, backingLevel.map { "伴奏" + $0.rawValue }, intensity?.rawValue]
        let parts = [singing?.rawValue, hasRole ? nil : piano?.rawValue, pianoTouch?.rawValue, feel?.rawValue, targetBPM.map { "\($0) BPM" }, meter,
                     keyscale, targetSeconds.map { "目标 \($0) 秒" }, isHumming ? nil : vocalLanguage?.rawValue, vocalOpening?.rawValue,
                     request.isEmpty ? nil : request, excluded.summary]
        let source = lyricSheet == nil ? [] : [lyricDelivery?.rawValue ?? "沿用原词"]
        let sungEnding = vocalForm != .init() && Self.hasSections(request) &&
            MusicInstruction.clauses(request, separatedBy: CharacterSet(charactersIn: "，")).contains {
                guard let cue = SectionCue($0) else { return false }
                return cue.section == .outro && cue.sung
            }
        let form = vocalForm.label(hasSungOutro: sungEnding)
        return (source + (parts + levels + [form, fullEnding ? "完整收尾" : nil, ace.summary]).compactMap { $0 }).joined(separator: " · ")
    }
    var amount: Double {
        switch piano { case .more: return 0.98; case .less: return 0.14; case .off: return 0; case nil: return 0.42 }
    }
    func permitted(_ value: Int, avoiding rejected: Set<Int>, in limits: ClosedRange<Int>) -> Int {
        guard rejected.contains(value) else { return value }
        for offset in 1...limits.count {
            for alternative in [value - offset, value + offset] where limits.contains(alternative) {
                if !rejected.contains(alternative) { return alternative }
            }
        }
        return value
    }
    var bpm: Int {
        let suggestion = sessionOnly || !excluded.tempos.isEmpty ? nil : suggestedBPM
        let pace = targetBPM ?? intensityTempo ?? suggestion
        return permitted(pace ?? (feel == .calm ? 60 : feel == .brisk ? 108 : 82),
                         avoiding: excluded.tempos, in: 1...300)
    }
    var energy: Double { feel == .calm ? 0.17 : feel == .brisk ? 0.85 : 0.48 }

    static func resets(_ line: String) -> Bool {
        let commands = ["恢复默认", "恢复原样", "取消调整", "清除调整",
                        "reset", "restore default", "restore defaults",
                        "cancel adjustment", "cancel changes", "clear adjustment"]
        let clauses = MusicInstruction.clauses(line, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
        return clauses.contains { raw in
            let part = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = part.hasPrefix("请") ? String(part.dropFirst()).trimmingCharacters(in: .whitespaces) :
                part.replacingOccurrences(of: #"(?i)^please\s+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            let normalized = command.lowercased()
            return commands.contains(command) || commands.contains(normalized) || command.hasPrefix("按原来的") ||
                normalized.hasPrefix("go back to default")
        }
    }

    private static let tempoStep =
        #"(?:再|更|稍)(?:快|慢)|再(?:提速|放缓)|(?<![轻欢明愉赶])(?:快|慢)一?[点些]|(?i:\b(?:slower|faster)\b)"#
    static func relativeTempo(_ text: String) -> Bool {
        guard text.range(of: tempoStep, options: .regularExpression) != nil else { return false }
        return MusicInstruction.clauses(text, separatedBy: CharacterSet(charactersIn: "，,；;。！!\n")).contains {
            ACEControls.parse($0) == nil && !isSubject($0) &&
                $0.range(of: tempoStep, options: .regularExpression) != nil
        }
    }

    // The preview uses the same interpretation as ACE, but can only change two knobs.
    func applying(_ raw: String) -> Self? {
        guard MusicInstruction.recordingTurn(raw) == nil else { return nil }
        let instruction = MusicInstruction(raw)
        if let split = instruction.mixed {
            let base = applying(split.preference) ?? self
            return base.applying(split.temporary)
        }
        let text = instruction.text
        if Self.resets(text) { return Self() }
        let base = sessionOnly && instruction.scope == .preference ? Self() : self
        guard let next = base.applyingTraits(MusicTrait.fromNote(text), text: text) else { return nil }
        var preview = Direction(piano: next.piano, feel: next.feel)
        if preview != Direction() { preview.sessionOnly = base.sessionOnly || instruction.scope == .session }
        return preview
    }

    private func applyingTraits(_ traits: Set<MusicTrait>, text: String) -> Self? {
        var next = self
        var changed = true
        if traits.contains(.noPiano) { next.piano = .off }
        else if traits.contains(.sparsePiano) { next.piano = .less }
        else if traits.contains(.piano) { next.piano = .more }
        else if text.contains("钢琴恢复") || text.contains("恢复钢琴") { next.piano = nil }
        else { changed = false }
        if text.range(of: "恢复速度|原来的速度|正常速度", options: .regularExpression) != nil {
            next.feel = nil
            next.targetBPM = nil
            next.excluded.tempos.removeAll()
        } else if traits.contains(.calm) != traits.contains(.brisk) {
            let feel: Feel = traits.contains(.calm) ? .calm : .brisk
            let relative = Self.relativeTempo(text)
            next.feel = feel
            next.targetBPM = nil
            if relative {
                // Step from the previous target, without speeding up an already slow track.
                let start = bpm
                let bounds = feel == .calm ? min(40, start)...start : start...300
                let target = feel == .calm ? max(bounds.lowerBound, start - 6) : min(300, start + 6)
                next.targetBPM = permitted(target, avoiding: excluded.tempos, in: bounds)
            }
        } else if !changed { return nil }
        return next
    }
}

struct Piece: Identifiable, Equatable, Sendable {
    static let names = [
        "日落之前", "雨季以后", "夜航", "靠窗的位置", "岛屿来信", "月光停留",
        "晨间列车", "山外的云", "深海来电", "星期天的海", "绿荫", "风吹过站台",
        "石阶上的猫", "青梅时节", "风筝线", "蓝色邮筒", "空椅子", "小满",
        "橘子汽水", "上弦月", "檐下的燕子", "旧书摊", "海平面以北", "半杯晚霞",
        "留声机", "三月小径", "末班渡轮", "电车转弯", "野草莓", "一封慢信",
        "夜市散场", "雨滴练习曲", "松针与雪", "未完的拼图", "空白明信片", "六点零五",
        "第一盏路灯", "白帆远去", "风铃借宿", "雾里的桥", "青苔巷口", "桂花落在肩上",
        "漫长的午休", "潮汐表", "初霜", "旧车票", "落叶圆舞曲", "昨天的天气",
        "玻璃温室", "透明的伞", "候鸟南飞", "木窗框", "晚风散步", "雪地脚印",
        "再过一条街", "浮标", "遥远的汽笛", "起风的屋顶", "午后收音机", "雾散一刻",
        "橱窗倒影", "月台尽头", "小小天文馆", "无人公路", "路过你的花园", "栀子初开",
        "岸边来客", "铅笔画", "黄昏照相馆", "借一点星光", "河湾过夜", "春天的回声"
    ]
    let id: Int
    let direction: Direction
    var viaFlash = false
    // The player's temporary adjustment and the actual generation recipe are separate.
    var personalization: Direction?
    var savedTitle: String?
    var sunoID: String?
    // A revised, still-unheard take keeps its vocal and arrangement slot.
    // The actual seed, playback identity and subsequent rotation stay new.
    var bandVariation: Int?
    var effectiveDirection: Direction { personalization ?? direction }
    var title: String { savedTitle ?? sceneTitle ?? (Self.names[id % Self.names.count] + (id < Self.names.count ? "" : " · \(1 + id / Self.names.count)")) }
    var duration: Double { 16 * 4 * 60 / Double(effectiveDirection.bpm) }
    func audio() -> Data {
        let recipe = effectiveDirection
        return MusicPreview.render(seed: id + 11, bpm: recipe.bpm, piano: recipe.amount,
                                   energy: recipe.energy, duration: duration)
    }
}

extension Direction {
    /// Recreate a musical direction without copying a previous prompt, title, or lyrics.
    static func fromTraits(_ traits: Set<MusicTrait>) -> Direction? {
        var next = Direction()
        if traits.contains(.noPiano) { next.piano = .off }
        else if traits.contains(.sparsePiano) { next.piano = .less }
        else if traits.contains(.piano) { next.piano = .more }
        if traits.contains(.calm) != traits.contains(.brisk) {
            next.feel = traits.contains(.calm) ? .calm : .brisk
        }
        var cues = [String]()
        if let voice = voice(in: traits) { cues.append(voice.cue) }
        // Iterating the declaration order keeps the label and queue identity stable.
        for trait in MusicTrait.allCases where traits.contains(trait) {
            if ["style", "instrument", "melody", "rhythm"].contains(trait.group) { cues.append(trait.cue) }
        }
        next.request = cues.joined(separator: "，")
        return next == Direction() ? nil : next
    }

    static func voice(in traits: Set<MusicTrait>) -> MusicTrait? {
        if traits.contains(.instrumental) { return .instrumental }
        if traits.contains(.femaleVoice) && traits.contains(.maleVoice) { return .vocal }
        if traits.contains(.femaleVoice) { return .femaleVoice }
        if traits.contains(.maleVoice) { return .maleVoice }
        return traits.contains(.vocal) ? .vocal : nil
    }

    // A tag can answer "switch to female vocals", never "female vocals
    // in the second verse". Match the whole instruction and require every
    // other control to be absent, including those added in future versions.
    private static let voiceChoice = try! NSRegularExpression(
        pattern: #"^(?:(?:请)?(?:下一?首|这首)?(?:给我|帮我)?(?:换成|换为|改成|改为|换|改|只想听|只听|只要|想听|我要听|要|听|用|来一?首|来点|加点|加入|加上)?(?:[男女]声(?:演唱|唱歌?)?|[男女](?:歌手|主唱)|人声(?:演唱)?|唱歌|纯音乐|纯器乐)|(?:不要有?|不用|去掉|拿掉|取消|没有|不带|无)(?:人声|歌声)|(?:please\s+)?(?:(?:switch to|change to|use|add|play)\s+)?(?:(?:female|male)\s+(?:vocals?|voices?|singers?)|vocals?|singing|instrumental(?: only)?|(?:no|without|remove)\s+(?:vocals?|singing)))\z"#,
        options: .caseInsensitive)

    var simpleVoiceChoice: MusicTrait? {
        // Inferred fields never change which words the user actually said.
        // Keep the immediate vocal entrance for "换成男声" with a soft tempo.
        var plain = self
        plain.suggestedLanguage = nil
        plain.suggestedBPM = nil
        plain.suggestedLead = false
        plain.suggestedBand = nil
        plain.inferredBandPlayers = false
        guard !request.isEmpty, plain == Direction(request: request, sessionOnly: sessionOnly),
              Self.voiceChoice.firstMatch(in: request, range: NSRange(request.startIndex..., in: request)) != nil
        else { return nil }
        let parsed = MusicTrait.parse(request)
        guard parsed.traits.count == 1, parsed.rejectedSingers.isEmpty, parsed.excluded.isEmpty else { return nil }
        return Self.voice(in: parsed.traits)
    }

    // These belong to a particular section, so never apply them as global controls.
    private static let section = try! NSRegularExpression(
        pattern: #"主歌|副歌|前奏|间奏|尾奏|桥段|开头|结尾|前半|后半|中段|先.{0,12}(后|再)|(?i:\b(?:verse|chorus|outro|intro|bridge|interlude)\b)"#)
    private static let timedPassage = try! NSRegularExpression(pattern:
        #"(?i)^\s*(?:(?:前面?|后面?|最后|第[0-9一二两三四五六七八九十]+段|再过|at\s+|after\s+|before\s+|from\s+|first\s+|last\s+)\s*(?=[0-9零〇一二两三四五六七八九十百半])|(?:在|第|到|从)?\s*(?:[0-9]{1,2}[:：][0-9]{2}|[0-9零〇一二两三四五六七八九十百半]+\s*(?:秒钟?|分钟?|分半|seconds?|minutes?))\s*(?:以后|之后|处|时|后|开始|结束|进入|加入|再|切换|保持|加|唱|换|进|停|鼓|add\b|start\b|switch\b|bring\b|into\b)|(?:start|begin|stop)\s+.{1,32}\d+\s*seconds?\s+in\b)"#)
    static func hasSections(_ text: String) -> Bool {
        // A standalone request for a full ending is a global length edit.
        // "结尾加钢琴" and other local arrangements remain passages.
        if text == "完整结尾" { return false }
        let r = NSRange(text.startIndex..., in: text)
        return section.firstMatch(in: text, range: r) != nil ||
            timedPassage.firstMatch(in: text, range: r) != nil
    }

    enum Section: String, CaseIterable {
        case intro = "Intro", verse = "Verse", chorus = "Chorus", bridge = "Bridge"
        case interlude = "Interlude", outro = "Outro"

        var name: String {
            switch self {
            case .intro: "前奏"
            case .verse: "主歌"
            case .chorus: "副歌"
            case .bridge: "桥段"
            case .interlude: "间奏"
            case .outro: "尾奏"
            }
        }

        init?(_ name: String) {
            switch name.lowercased() {
            case "前奏", "开头", "intro": self = .intro
            case "主歌", "verse": self = .verse
            case "副歌", "chorus": self = .chorus
            case "桥段", "bridge": self = .bridge
            case "间奏", "interlude": self = .interlude
            case "尾奏", "结尾", "outro": self = .outro
            default: return nil
            }
        }
    }

    /// A substitution in one passage overrides a player there only. Keep
    /// the source for subsequent edits, but never count it as a new player.
    struct SectionReplacement {
        let section: Section
        let source, target: InstrumentPart
        let role: String?
        let cancelled: Bool

        var text: String {
            section.name + "把" + source.rawValue + (role ?? "") + "换成" + target.rawValue
        }

        init(_ id: Section, from: InstrumentPart, to: InstrumentPart, role: String?) {
            section = id
            source = from
            target = to
            self.role = role
            cancelled = false
        }

        private static let prefix = try! NSRegularExpression(pattern:
            #"^(?:请|麻烦|please )?(不要|不用|不必|别|别再|don't |don’t |do not |never )?(?:(?:只|仅)?(?:在|把|将)?|(?:(?:only|just) )?(?:in|during|for)(?: the)?)$"#)
        private static let suffix = try! NSRegularExpression(pattern:
            #"\s+(?:(?:only|just) )?(?:in|during|for)(?: the)?$|(?:只在|仅在)$"#)

        init?(_ raw: String) {
            let line = raw.lowercased()
            let hits = Direction.section.matches(in: line, range: NSRange(line.startIndex..., in: line))
            guard hits.count == 1, let match = hits.first, let range = Range(match.range, in: line),
                  let id = Section(String(line[range])) else { return nil }
            let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":："))
            let left = String(line[..<range.lowerBound]).trimmingCharacters(in: trim)
            let right = String(line[range.upperBound...]).trimmingCharacters(in: trim)
            let command: String
            let negated: Bool
            if let m = Self.prefix.firstMatch(in: left, range: NSRange(left.startIndex..., in: left)) {
                command = right.replacingOccurrences(of: #"^(?:部分|中|里)?的?\s*"#, with: "", options: .regularExpression)
                negated = m.range(at: 1).location != NSNotFound
            } else if right.isEmpty || right == "only",
                      let m = Self.suffix.firstMatch(in: left, range: NSRange(left.startIndex..., in: left)) {
                command = (left as NSString).substring(to: m.range.location)
                negated = false
            } else { return nil }
            guard let edit = InstrumentReplacement(command) else { return nil }
            section = id
            source = edit.source
            target = edit.target
            role = edit.role
            cancelled = negated || edit.cancelled
        }

        // A pause after “in the chorus” must not turn the next clause into
        // a global edit. Join only if the entire result is a valid edit.
        static func join(_ left: String, _ right: String) -> String? {
            guard !left.isEmpty, !right.isEmpty, !Direction.isSubject(left), !Direction.isSubject(right) else { return nil }
            let combined = left + " " + right
            if Self(combined) != nil { return combined }
            if right.hasPrefix("换") || right.hasPrefix("改"),
               let hit = Direction.section.firstMatch(in: left, range: NSRange(left.startIndex..., in: left)),
               let span = Range(hit.range, in: left) {
                let pair = InstrumentReplacement.joined([String(left[span.upperBound...]), right])
                guard pair.count == 1 else { return nil }
                let edit = String(left[..<span.upperBound]) + pair[0]
                if Self(edit) != nil { return edit }
            }
            return nil
        }
    }

    /// A local language or singer never mutates the global language and
    /// never becomes a whole-song preference. Preserve ambiguous spans as text.
    struct SectionCue {
        let section: Section
        let replacement: SectionReplacement?
        let namedPlayer: InstrumentPart?
        let voice: MusicTrait?
        let language: VocalLanguage?
        let excluded: Set<VocalLanguage>
        let traits: Set<MusicTrait>
        let rejectedSingers: Set<MusicTrait>
        let omitted: Set<MusicTrait>
        let exclusive: Bool

        init?(_ text: String) {
            guard !Direction.isSubject(text), Direction.VocalOpening.parse(text) == nil else { return nil }
            let hits = Direction.section.matches(in: text, range: NSRange(text.startIndex..., in: text))
            guard hits.count == 1, let hit = hits.first,
                  let id = Section((text as NSString).substring(with: hit.range)) else { return nil }
            let prefix = (text as NSString).substring(to: hit.range.location)
            guard prefix.range(of: #"关于|歌名|歌词是|主题|《|「|“|(?i:\b(?:song about|title is)\b)"#,
                               options: .regularExpression) == nil else { return nil }
            section = id
            replacement = SectionReplacement(text)
            if replacement?.cancelled == true { return nil }
            let body = replacement.map { $0.target.rawValue } ?? Direction.languageClause((text as NSString).replacingCharacters(in: hit.range, with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines))
            let player = body.replacingOccurrences(of: #"^(?:加入|加|用)|(?:主奏|伴奏|独奏)$"#,
                                                   with: "", options: .regularExpression)
            namedPlayer = InstrumentPart(player)
            var controls = Direction()
            _ = controls.extractControls(body)
            language = controls.vocalLanguage
            excluded = controls.excluded.languages
            let parsed = MusicTrait.parse(body)
            traits = parsed.traits
            rejectedSingers = parsed.rejectedSingers
            omitted = parsed.excluded
            if body.range(of: #"不要唱|别唱|不唱$|禁止演唱|不要唱歌|没人唱|(?i:\bno singing\b)"#,
                          options: .regularExpression) != nil && Piece.themeID(in: body) == nil {
                voice = .instrumental
            } else if let singer = Direction.voice(in: traits) {
                voice = singer
            } else if body.range(of: #"^(?:只有|(?:只|仅)(?:在|让)?)?\s*(?:才|再|也)?(?:开始|开|加入|有人|要|可以)?唱(?:歌)?$|^(?i:sing(?: only)?(?: (?:in|during)(?: the)?)?|only (?:in|during)(?: the)?\s+sing)$"#,
                                 options: .regularExpression) != nil {
                voice = .vocal
            } else { voice = nil }
            exclusive = (voice != nil && voice != .instrumental || language != nil) &&
                text.range(of: #"只在|仅在|只让|只有|才(?:加|进|出|有|唱|开)|(?i:\bonly\b)"#, options: .regularExpression) != nil
        }

        var sung: Bool { voice != .instrumental && (voice != nil || language != nil) }
        var namedSinger: Bool { voice == .maleVoice || voice == .femaleVoice }
    }

    // A silent chorus and a sung verse can coexist. Flattening both into
    // one voice trait would make a genre change depend on the clause order.
    var sectionVocals: Set<MusicTrait> {
        guard Self.hasSections(request) else { return [] }
        return Set(MusicInstruction.clauses(request, separatedBy: CharacterSet(charactersIn: "，")).compactMap { part in
            guard !Self.isSubject(part), let cue = SectionCue(part), cue.sung else { return nil }
            return cue.voice ?? .vocal
        })
    }

    // "别唱毕业" rejects a subject. "别唱歌" still turns singing off.
    static func topicExclusion(_ input: String) -> String? {
        guard let prefix = ["别唱", "不唱", "不要唱"].first(where: input.hasPrefix),
              Piece.themeID(in: input) != nil else { return nil }
        return "不要" + input.dropFirst(prefix.count)
    }

    /// An edit to the entire take, never a position in a verse. Parse the
    /// whole quantity before the general controls can see its last number.
    enum LengthEdit: Equatable {
        case set(Int), avoid(Int), offset(Int), automatic, fullEnding, invalid, cancelled

        private static let reset: Set<String> = [
            "恢复自动时长", "时长恢复自动", "自动时长", "时长自动", "时长改成自动", "时长恢复默认",
            "取消固定时长", "取消时长限制", "恢复默认时长", "恢复默认长度", "回到默认长度", "长度自动",
            "长度恢复自动", "时长不限", "不限时长", "自动决定时长", "duration auto", "automatic duration",
            "reset duration", "reset length", "auto length", "auto duration", "duration automatic"
        ]
        private static let shell = try! NSRegularExpression(pattern:
        #"^(?:请|帮我|please\s+|give me\s+)?(?:把|将)?(?:(?:(?:set|change|make)\s+)?(?:the\s+)?(?:(?:song|track)\s+)?(?:duration|length|it)\s*|(?:这首歌?|每一?首(?:歌)?(?:都要|都用)?|整首歌?|整曲|全曲|歌曲|音乐|目标)?(?:总?时长|总?长度|歌长|片长)?)"# +
            #"\s*(?:(?:重新)?(?:设为|设成|改成|改为|换成|换为|定为|调到|做成|控制在|延长到|缩短到|加长到|为|是|to\s+)|[:：=])?\s*"# +
            #"(不要用|不要唱|不要|别用|别|不用|避免|取消|去掉|not\s+|no\s+|avoid\s+|without\s+|don't use\s+|do not use\s+)?"# +
            #"\s*(?:保证|确保)?(?:精确到?|准确|严格(?:按|控制在)?|正好|恰好|刚好|整整|exactly\s+)?(?:整首|唱够|唱到|唱)?\s*(.+?)\s*(不要了|不要|取消|去掉)?(?:整|吧|就好|不提前结束| please| long)?$"#)
        private static let clock = try! NSRegularExpression(pattern: #"^([0-9]{1,2})\s*[:：分]\s*([0-9]{2})$"#)
        private static let decimal = try! NSRegularExpression(pattern: #"^([0-9]{1,2}\.[0-9]{1,3})\s*(?:分钟|minutes?|mins?)$"#)
        private static let amount = #"(?:[0-9]{1,3}|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[- ](?:one|two|three|four|five|six|seven|eight|nine))?)"#
        private static let english = try! NSRegularExpression(pattern:
            #"^(?:("# + amount + #")\s*(?:minutes?|mins?|m)\s*(?:and\s+)?)?(?:("# + amount + #")\s*(?:seconds?|secs?|s))?$"#)
        private static let half = try! NSRegularExpression(pattern:
            #"^(?:("# + amount + #") (?:and a half minutes?|minutes? and a half)|half a minute)$"#)
        private static let relative = try! NSRegularExpression(pattern:
            #"^(?:请|帮我|please\s+)?(?:把)?(?:时长|长度|整首歌?|歌曲)?(?:再|稍微|稍)?(延长|加长|拉长|长|缩短|短|增加|减少|加上|减去|加|减|extend(?: it)? by |shorten(?: it)? by )\s*(.+?)$"#)
        private static let trailing = try! NSRegularExpression(pattern: #"^(.+?)\s+(longer|shorter)$"#)

        private static func values(_ pattern: NSRegularExpression, _ line: String) -> [String]? {
            guard let m = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            return (1..<m.numberOfRanges).map { index in
                Range(m.range(at: index), in: line).map { String(line[$0]) } ?? ""
            }
        }
        private static func number(_ text: String) -> Int? {
            if let value = Int(text) { return value }
            if text == "a" || text == "an" { return 1 }
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "en_US")
            formatter.numberStyle = .spellOut
            return formatter.number(from: text.replacingOccurrences(of: "-", with: " "))?.intValue
        }
        private static func seconds(_ raw: String, relative: Bool = false) -> Int? {
            let value = raw.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return nil }
            if let pair = values(clock, value), let minutes = Int(pair[0]), let s = Int(pair[1]) {
                return s < 60 ? minutes * 60 + s : -1
            }
            if value.range(of: #"^\d+[:：]\d+(?:[.:：]\d+)?$"#, options: .regularExpression) != nil { return -1 }
            if let pair = values(decimal, value), let minutes = Double(pair[0]) {
                let total = minutes * 60
                return abs(total.rounded() - total) < 0.0001 ? Int(total.rounded()) : -1
            }
            if let pair = values(half, value) { return (number(pair[0]) ?? 0) * 60 + 30 }
            if let pair = values(english, value) {
                let minutes = number(pair[0]) ?? 0, extra = number(pair[1]) ?? 0
                guard pair[0].isEmpty || extra < 60 else { return -1 }
                return minutes * 60 + extra
            }
            if value.hasSuffix("秒") || value.hasSuffix("秒钟") || value.hasSuffix("分钟") ||
                value.hasSuffix("分半") || value.hasSuffix("分钟半") || value.hasSuffix("分半钟") {
                let normal = value.replacingOccurrences(of: "分半钟", with: "分半")
                if let plain = Direction.spokenControls(normal, minimumSeconds: relative ? 1 : 10), plain.last == "秒",
                   let n = Int(plain.dropLast()) { return n }
                if normal.range(of: #"^[\d零〇一二两三四五六七八九十百分秒钟半\s]+$"#,
                                options: .regularExpression) != nil { return -1 }
            }
            return nil
        }

        init?(_ raw: String) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !t.isEmpty, !Direction.isSubject(t), !Direction.hasSections(t) else { return nil }
            if Self.reset.contains(t) { self = .automatic; return }
            if ["时长一样", "长度一样", "一样长", "保持时长", "same length", "same duration"].contains(t) {
                self = .offset(0)
                return
            }
            if ["不要提前结束","别提前结束","不要提前收尾","别提前收尾","不要缩短时长","不要提前淡出",
                "不要缩短","唱完整首","完整收尾","完整结尾","do not end early","don't end early","don't cut it short",
                "do not cut it short","no early fade out"].contains(t) { self = .fullEnding; return }
            if let negation = ["不要", "别", "不用", "不要再", "don't ", "do not "].first(where: t.hasPrefix) {
                let rest = String(t.dropFirst(negation.count))
                if let match = Self.values(Self.relative, rest) ?? Self.values(Self.trailing, rest),
                   Self.seconds(match[1] == "longer" || match[1] == "shorter" ? match[0] : match[1],
                                relative: true) != nil {
                    self = .cancelled
                    return
                }
            }
            if let change = Self.values(Self.relative, t) ?? Self.values(Self.trailing, t) {
                let suffix = change[1] == "longer" || change[1] == "shorter"
                let amount = suffix ? change[0] : change[1]
                let verb = suffix ? change[1] : change[0]
                if let n = Self.seconds(amount, relative: true) {
                    guard (1...590).contains(n) else { self = .invalid; return }
                    self = .offset(["缩短","短","减少","减去","减","shorter","shorten by ","shorten it by "].contains(verb) ? -n : n)
                    return
                }
            }
            guard let fields = Self.values(Self.shell, t), let n = Self.seconds(fields[1]) else { return nil }
            guard (10...600).contains(n) else { self = .invalid; return }
            self = fields[0].isEmpty && fields[2].isEmpty ? .set(n) : .avoid(n)
        }
    }

    static func lengthEdits(in text: String) -> [LengthEdit] {
        let value = MusicInstruction(text)
        if let split = value.mixed { return lengthEdits(in: split.preference) + lengthEdits(in: split.temporary) }
        return MusicInstruction.clauses(value.lyricEdit ?? currentEdit(value.text) ?? value.text,
            separatedBy: CharacterSet(charactersIn: "，,。;；！!\n")).compactMap(LengthEdit.init)
    }

    private static let uncertainLength = try! NSRegularExpression(pattern:
        #"(?i:\b(?:between|about|around|roughly|approximately|up to|at least|at most|under|over|no longer than|no shorter than|more than|less than|or less|or more|after|before|from|until)\b|\bat\s+\d+\s*(?:min|sec)|\d+\s*seconds?\s+in\b|\d\s*(?:(?:min(?:ute)?s?|sec(?:ond)?s?)\s*)?(?:to|through|[-~–—])\s*\d|\d+\s*(?:min(?:ute)?s?|m)\s*(?:and\s*)?\d+\s*(?:sec(?:ond)?s?|s)\b)|(?:第|到|从|在|再过|前|后)\s*[0-9零〇一二两三四五六七八九十百]+\s*(?:分|秒)|(?:分|秒)钟?\s*(?:时|以后|之后|后|处|开始|结束|进入|加入|切换)"#)

    // Strip only recognized scalar values. Old values must never survive in a free
    // text fragment when the user changes one control several turns later.
    private static let controls = try! NSRegularExpression(
        pattern: #"(?<![\d./])(?:(\d{1,3})\s*(?:bpm|拍每分钟)|(\d{1,3})\s*(分钟|秒钟?|minutes?\b|seconds?\b)|(\d{1,2})\s*/\s*(2|4|8|16)(?!\d)\s*拍?)|(?<![a-z])([a-g])([#♯b♭]?)\s*(大调|小调|major\b|minor\b)|英语|英文|普通话|国语|中文|粤语|广东话|\b(?:english|mandarin|cantonese)\b"#,
        options: .caseInsensitive)

    // Dictation can mix Arabic digits with spoken Chinese numbers. Recognize
    // only complete quantities. One minute and thirty seconds is one value.
    private static let spokenValues: NSRegularExpression = {
        let n = #"(?:[0-9]{1,3}|[零〇一二两三四五六七八九十百]{1,6})"#
        return try! NSRegularExpression(
            pattern: #"(?<![\d./零〇一二两三四五六七八九十百千万])(?:每分钟\s*(\#(n))\s*拍|(\#(n))\s*(?:BPM|拍每分钟)|(\#(n))\s*分之\s*(\#(n))\s*拍|(\#(n))\s*分(?:钟)?\s*(?:(\#(n))\s*秒钟?|(半))|(\#(n)|半)\s*分钟|(\#(n))\s*秒钟?)"#,
            options: .caseInsensitive)
    }()
    private static let uncertainValue = try! NSRegularExpression(
        pattern: #"超过|最多|最少|至少|至多|少于|多于|低于|高于|不满|以内|以上|以下|左右|上下|大约|大概|[0-9零〇一二两三四五六七八九十百拍分秒钟半]\s*(?:到|至|[-~～—])\s*[0-9零〇一二两三四五六七八九十百半]|关于|讲述|描写|主题|歌名|标题|歌词|故事|《|》|[钟秒拍]的(?!歌|曲|音乐|纯音乐|轻音乐|节奏|速度|拍子)"#)

    // nil keeps uncertain quantities in the original text. Never partially
    // apply a malformed combination by reading only its final seconds.
    private static func spokenControls(_ text: String, minimumSeconds: Int = 10) -> String? {
        guard text.contains("拍") || text.contains("分") || text.contains("秒") ||
              text.localizedCaseInsensitiveContains("bpm") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        guard uncertainValue.firstMatch(in: text, range: range) == nil else { return nil }
        let source = text as NSString
        var result = text
        for hit in spokenValues.matches(in: text, range: range).reversed() {
            func token(_ index: Int) -> String {
                let r = hit.range(at: index)
                return r.location == NSNotFound ? "" : source.substring(with: r)
            }
            func number(_ index: Int) -> Int? {
                let raw = token(index)
                guard !raw.isEmpty else { return nil }
                if let decimal = Int(raw) { return decimal }
                // Require an unambiguous spelling. In particular, do not
                // guess whether 一百二 means 102 or 120.
                let formatter = NumberFormatter()
                formatter.locale = Locale(identifier: "zh_CN")
                formatter.numberStyle = .spellOut
                let canonical = raw.replacingOccurrences(of: "两", with: "二").replacingOccurrences(of: "〇", with: "零")
                guard let value = formatter.number(from: canonical),
                      formatter.string(from: value)?.replacingOccurrences(of: "〇", with: "零") == canonical else { return nil }
                return value.intValue
            }
            let replacement: String
            if let bpm = number(1) ?? number(2), (1...300).contains(bpm) {
                replacement = "\(bpm) BPM"
            } else if let unit = number(3), [2, 4, 8, 16].contains(unit),
                      let beats = number(4), (1...32).contains(beats) {
                replacement = "\(beats)/\(unit)拍"
            } else {
                let seconds: Int
                if let minutes = number(5) {
                    guard let extra = token(7) == "半" ? 30 : number(6), extra < 60 else { return nil }
                    seconds = minutes * 60 + extra
                } else if token(8) == "半" { seconds = 30 }
                else if let minutes = number(8) { seconds = minutes * 60 }
                else if let value = number(9) { seconds = value }
                else { return nil }
                guard (minimumSeconds...600).contains(seconds) else { return nil }
                replacement = "\(seconds)秒"
            }
            result = (result as NSString).replacingCharacters(in: hit.range, with: replacement)
        }
        return result
    }

    fileprivate static func isRecordingBoundary(_ text: String) -> Bool {
        var probe = Direction()
        let remainder = probe.extractControls(text)
        return remainder.text.isEmpty &&
            (probe.targetBPM != nil || probe.meter != nil || probe.keyscale != nil || probe.targetSeconds != nil)
    }

    private mutating func extractControls(_ raw: String, playingSeconds: Int? = nil) -> (text: String, hasTempo: Bool) {
        if Self.isSubject(raw) { return (raw, false) }
        if let length = LengthEdit(raw) {
            switch length {
            case .set(let seconds):
                excluded.lengths.remove(seconds)
                targetSeconds = seconds
                if raw.range(of: #"保证|确保|精确|准确|严格|正好|恰好|刚好|整整|唱够|不提前|(?i:\bexactly\b)"#,
                             options: .regularExpression) != nil { fullEnding = true }
            case .avoid(let seconds):
                excluded.lengths.insert(seconds)
                if targetSeconds == seconds { targetSeconds = nil; fullEnding = false }
            case .automatic:
                targetSeconds = nil
                excluded.lengths.removeAll()
                fullEnding = false
            case .fullEnding:
                fullEnding = true
            case .offset(let delta):
                let total = (targetSeconds ?? playingSeconds ?? 57) + delta
                guard (10...600).contains(total) else { return (raw, false) }
                targetSeconds = total
                excluded.lengths.remove(total)
            case .invalid: return (raw,false)
            case .cancelled: break
            }
            return ("",false)
        }
        let spoken = Self.spokenControls(raw)
        let input = (spoken ?? raw)
            .replacingOccurrences(of: #"降\s*([A-Ga-g])(?=\s*(?:大调|小调))"#, with: "$1♭", options: .regularExpression)
            .replacingOccurrences(of: #"升\s*([A-Ga-g])(?=\s*(?:大调|小调))"#, with: "$1#", options: .regularExpression)
        let source = input as NSString
        var rest = input
        var applied = Set<String>()
        for hit in Self.controls.matches(in: input, range: NSRange(location: 0, length: source.length)).reversed() {
            if spoken == nil && (1...5).contains(where: { hit.range(at: $0).location != NSNotFound }) { continue }
            func group(_ n: Int) -> String {
                let range = hit.range(at: n)
                return range.location == NSNotFound ? "" : source.substring(with: range).lowercased()
            }
            let prefix = source.substring(to: hit.range.location).trimmingCharacters(in: .whitespaces).lowercased()
            let suffix = source.substring(from: NSMaxRange(hit.range)).trimmingCharacters(in: .whitespaces).lowercased()
            // Reject only a whole control clause. A range ("不要超过 90 秒")
            // or a longer phrase can have a different scope and stays intact.
            let negative = ["不要", "不要再用", "不要用", "别用", "别唱", "不唱", "不想听", "避免", "不是", "不用",
                            "去掉", "取消", "no", "not", "avoid", "without", "don't use", "do not use"]
            let revoke = (negative.contains(prefix) && ["", "了", "的", "please"].contains(suffix)) ||
                (prefix.isEmpty && ["不要了", "不要", "取消", "去掉"].contains(suffix))
            if !revoke && (negative + ["超过", "少于", "低于", "高于", "more than", "less than"]).contains(where: {
                $0.first?.isASCII == true ? (prefix == $0 || prefix.hasSuffix(" " + $0)) : prefix.hasSuffix($0)
            }) {
                continue
            }
            if let value = Int(group(1)) {
                guard (1...300).contains(value) else { continue }
                if revoke {
                    excluded.tempos.insert(value)
                    if targetBPM == value { targetBPM = nil }
                } else if applied.insert("tempo").inserted {
                    excluded.tempos.remove(value)
                    targetBPM = value
                    feel = nil
                }
            } else if let value = Int(group(2)) {
                if prefix.hasSuffix("剩") || prefix.hasSuffix("剩余") { continue }
                guard Self.uncertainLength.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) == nil
                else { continue }
                let seconds = value * (group(3).hasPrefix("分") || group(3).hasPrefix("min") ? 60 : 1)
                guard (10...600).contains(seconds) else { continue }
                if revoke {
                    excluded.lengths.insert(seconds)
                    if targetSeconds == seconds { targetSeconds = nil }
                } else if applied.insert("duration").inserted {
                    excluded.lengths.remove(seconds)
                    targetSeconds = seconds
                }
            } else if let beats = Int(group(4)) {
                guard (1...32).contains(beats) else { continue }
                let value = "\(beats)/\(group(5))"
                if revoke {
                    excluded.meters.insert(value)
                    if meter == value { meter = nil }
                } else if applied.insert("meter").inserted {
                    excluded.meters.remove(value)
                    meter = value
                }
            } else if !group(6).isEmpty {
                let accidental = group(7).replacingOccurrences(of: "b", with: "♭").replacingOccurrences(of: "♯", with: "#")
                let mode = ["小调", "minor"].contains(group(8)) ? "minor" : "major"
                let value = "\(group(6).uppercased())\(accidental) \(mode)"
                if revoke {
                    excluded.keys.insert(value)
                    if keyscale == value { keyscale = nil }
                } else if applied.insert("key").inserted {
                    excluded.keys.remove(value)
                    keyscale = value
                }
            } else {
                let value: VocalLanguage
                switch group(0) {
                case "英语", "英文", "english": value = .english
                case "粤语", "广东话", "cantonese": value = .cantonese
                default: value = .mandarin
                }
                if revoke {
                    excluded.languages.insert(value)
                    if group(0) == "中文" { excluded.languages.insert(.cantonese) }
                    if let current = vocalLanguage, excluded.languages.contains(current) { vocalLanguage = nil }
                } else if applied.insert("language").inserted {
                    excluded.languages.remove(value)
                    vocalLanguage = value
                }
            }
            if revoke { return ("", false) }
            rest = (rest as NSString).replacingCharacters(in: hit.range, with: " ")
        }
        rest = rest.trimmingCharacters(in: .whitespaces)
        if applied.contains("language"), ["歌曲", "歌"].contains(rest) { return ("人声演唱", applied.contains("tempo")) }
        if applied.contains("language"), rest.range(
            of: #"^(?:全曲|整首|全部)?(?:改用|改成|改为|换成|换用|用)?\s*(?:来)?(?:演)?唱$"#, options: .regularExpression) != nil {
            return ("人声演唱", applied.contains("tempo"))
        }
        if !applied.isEmpty && rest.range(of: #"^(?:请)?(?:把)?(?:时长|长度|歌长|速度|节奏|拍号|拍子)?\s*(?:改为|改成|换成|改用|换用|设为|调到|调成|用|来点|为|是)?$"#,
                                         options: .regularExpression) != nil {
            rest = ""
        }
        return (rest, applied.contains("tempo"))
    }

    private struct Clause {
        let text: String
        let sectionID: String?
        let cue: SectionCue?
        let traits: Set<MusicTrait>
        let keys: Set<String>
        let solo: Bool
        let lead: Bool
        let role: Bool
        let stringPart: String?

        var addsPart: Bool {
            traits.contains { $0.group == "instrument" || $0 == .piano || $0 == .sparsePiano }
        }
        var players: Set<String> {
            guard sectionID == nil else { return [] }
            return Set(traits.compactMap { trait in
                if trait == .piano || trait == .sparsePiano { return "piano" }
                if trait == .strings, let stringPart { return stringPart }
                return trait.group == "instrument" ? trait.rawValue : nil
            })
        }
        var addsVoice: Bool { traits.contains { $0.group == "voice" && $0 != .instrumental } }

        init(_ text: String) {
            self.text = text
            if Direction.isSubject(text) {
                cue = nil
                sectionID = nil
                solo = false
                traits = []
                lead = false
                role = false
                stringPart = nil
                keys = Piece.themeID(in: text).map { ["topic", "topic-\($0)"] } ?? ["topic"]
                return
            }
            let marker = Direction.section.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            cue = marker == nil ? nil : SectionCue(text)
            sectionID = cue?.section.rawValue ?? marker.map { (text as NSString).substring(with: $0.range).lowercased() }
                ?? (Direction.hasSections(text) ? "timed" : nil)
            solo = cue?.replacement == nil && MusicTrait.isSolo(text)
            traits = cue?.traits ?? MusicTrait.fromNote(text)
            lead = text.range(of: #"主奏|领奏|主旋律|(?i:\blead\b)"#, options: .regularExpression) != nil
            role = lead || MusicTrait.pianoAccompanies(text) ||
                text.range(of: #"伴奏|铺底|点缀|衬托|(?i:\b(?:backing|accompaniment)\b)"#, options: .regularExpression) != nil
            // Keep the broad "strings" tag for learning, but editing a violin
            // must not erase an independent cello part.
            let selected = cue?.replacement?.target.rawValue ?? text
            stringPart = ["小提琴|violins?", "中提琴|violas?", "大提琴|cellos?"].first {
                selected.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
            }
            // A negative cue must also supersede a previous positive instruction.
            // Keep its original wording rather than treating the removed instrument as a preference.
            if sectionID == nil, let rejected = Piece.BandColor.veto(text) {
                keys = ["variant-" + rejected.rawValue]
                return
            }
            let subject = text.replacingOccurrences(
                of: #"不想|不要|不用|不含|不带|不喜欢|不需要|不加|不放|不听|去掉|去除|取消|拿掉|避免|别|没有|无|恢复|减少|少|(?i:\b(?:no|without|not|avoid|remove|drop|less)\b)"#,
                with: " ", options: .regularExpression)
            let mentions = subject == text ? traits : traits.union(MusicTrait.fromNote(subject))
            var aspects = Set(mentions.map(Self.key))
            if sectionID == nil, MusicTrait.band(in: traits) != nil, let color = Piece.namedBandColor(in: text) {
                aspects.insert("variant-" + color.rawValue)
            }
            if Direction.DrumPart.parse(text) != nil { aspects.insert("drums") }
            if let cue {
                if cue.voice != nil { aspects.insert("voice") }
                if cue.language != nil || !cue.excluded.isEmpty { aspects.insert("language") }
            }
            // "不要摇滚" cancels rock only. "换成爵士" replaces the positive genre.
            if traits.contains(where: { $0.group == "style" }) { aspects.insert("style") }
            if text.contains("速度") && text.contains("恢复") { aspects.insert("tempo") }
            if let theme = Piece.themeID(in: text) {
                // A new subject replaces the previous one. A rejection only
                // removes that subject, including aliases like 校园 and 毕业.
                aspects.insert("topic-\(theme)")
                if text.range(of: #"^(?:别|不想|不要|不用|不唱|避免|去掉|取消|(?i:no |not |without |avoid |remove ))"#,
                              options: .regularExpression) == nil { aspects.insert("topic") }
            } else if text.hasPrefix("主题是") || text.hasPrefix("主题改成") || text.hasSuffix("主题") {
                aspects.insert("topic")
            }
            keys = aspects
        }

        static func key(_ trait: MusicTrait) -> String {
            trait.group == "instrument" || trait.group == "style" ? trait.rawValue : trait.group
        }

        func samePart(as other: Self) -> Bool {
            if let stringPart, let second = other.stringPart { return stringPart == second }
            return traits.contains { trait in
                (trait.group == "instrument" || trait.group == "piano") && other.keys.contains(Self.key(trait))
            }
        }

        func liftingVocalLimit() -> Self {
            guard cue?.exclusive == true else { return self }
            let plain = text.replacingOccurrences(
                of: #"只在|仅在|只让|只有|才(?=加|进|出|有|唱|开)|(?i:\bonly\b\s*)"#,
                with: "", options: .regularExpression)
            return Self(plain.trimmingCharacters(in: .whitespaces))
        }

        // Expanding a solo retains its instrument and lack of a singer.
        // Never send both "only piano" and "add guitar" to the generator.
        func expandedSolo(adding change: Self) -> [Self] {
            let vocal = change.addsVoice || change.cue?.sung == true
            guard solo, vocal || (change.addsPart && (!samePart(as: change) || change.role)) else { return [self] }
            var parts = [Self]()
            if !vocal { parts.append(Self("纯音乐")) }
            if !change.lead, !samePart(as: change),
               let name = text.range(of: #"(?:原声|木|电)?(?:钢琴|吉他|吉它|小提琴|大提琴|长笛)|(?i:piano|guitar)"#, options: .regularExpression) {
                parts.append(Self(String(text[name]) + (vocal ? "伴奏" : "主奏")))
            }
            return parts
        }

        // Keep independent instructions scoped when only the singer, language
        // or one instrument changes. Never promote a chorus cue to the song.
        func retainingSection(except changed: Set<String>) -> [Self] {
            guard let cue, !keys.isDisjoint(with: changed) else { return [self] }
            if keys.isSubset(of: changed) { return [] }
            let name = cue.section.name
            var kept = [String]()
            if !changed.contains("language") {
                if let language = cue.language { kept.append(language.rawValue) }
                kept += cue.excluded.map(\.rawValue).sorted().map { "不要" + $0 }
            }
            if !changed.contains("voice"), let voice = cue.voice { kept.append(voice.cue) }
            if !changed.contains("voice") {
                kept += cue.rejectedSingers.map(\.title).sorted().map { "不要" + $0 }
            }
            kept += cue.omitted.filter { !changed.contains(Self.key($0)) }.map(\.title).sorted().map { "不要" + $0 }
            for trait in MusicTrait.allCases where traits.contains(trait) && trait.group != "voice" &&
                !changed.contains(Self.key(trait)) && !changed.contains(trait.group) {
                let part = ["小提琴", "中提琴", "大提琴"].first(where: text.contains)
                if trait == .piano || trait == .sparsePiano || trait.group == "instrument" {
                    let instrument = trait == .strings ? (part ?? trait.title) :
                        trait.group == "piano" ? "钢琴" : trait.title
                    if role { kept.append(instrument + (lead ? "主奏" : "伴奏")) }
                    else if trait == .sparsePiano { kept.append(trait.cue) }
                    else { kept.append(instrument) }
                }
                else { kept.append(trait.cue) }
            }
            return kept.map { Self(name + $0) }
        }

        // A compound instruction can have several independent aspects, e.g.
        // "舒缓的爵士女声". Preserve its other cues when replacing the singer.
        func retaining(except changed: Set<String>) -> [Self] {
            guard sectionID == nil else { return [self] }
            guard !keys.isDisjoint(with: changed) else { return [self] }
            if solo && changed == ["tempo"] { return [self] }
            if changed.contains("style"), keys.contains("style"), role || solo,
               changed.isDisjoint(with: keys.subtracting(["style"]).subtracting(
                traits.filter { $0.group == "style" }.map(\.rawValue))) {
                let part = Self(MusicTrait.removingGenre(from: text))
                if part.addsPart && (part.role || part.solo) { return [part] }
            }
            let rejectedVariant = changed.contains { $0.hasPrefix("variant-") && keys.contains($0) }
            var preserved = traits.filter {
                !(rejectedVariant && $0.group == "style") && !changed.contains(Self.key($0)) && !changed.contains($0.group)
            }
            // Rebuilding "软摇滚女声" from the broad tags alone turns a
            // singer edit into a change of genre. Keep a surviving name once.
            var result = [Self]()
            if MusicTrait.band(in: preserved) != nil, let color = Piece.namedBandColor(in: text),
               preserved.contains(color.family), color.companion.map(preserved.contains) != false {
                result.append(Self(color.rawValue))
                preserved.remove(color.family)
                if let companion = color.companion { preserved.remove(companion) }
            }
            result += Direction.fromTraits(preserved)?.request.split(separator: "，").map { Self(String($0)) } ?? []
            if changed.contains("style"), keys.contains("style") {
                // "爵士不要鼓" has a negative part which cannot be recovered
                // from the positive trait set. Keep it across genre edits.
                let parsed = MusicTrait.parse(text)
                let vetoes = parsed.excluded.union(parsed.rejectedSingers)
                for trait in MusicTrait.allCases where vetoes.contains(trait) && !changed.contains(Self.key(trait)) {
                    result.append(Self("不要" + trait.title))
                }
            }
            return result
        }
    }

    // Isolate the subject before replacing a singer. Keep the section scope
    // intact, so a localized instruction never becomes a whole-song control.
    private static let namedRoles = try! NSRegularExpression(pattern:
        #"^(钢琴|原声吉他|木吉他|电吉他|吉他|小提琴|大提琴|中提琴|长笛|弦乐|贝斯)(为主|为辅|弹主旋律|主旋律)(?:配?(钢琴|原声吉他|木吉他|电吉他|吉他|小提琴|大提琴|中提琴|长笛|弦乐|贝斯)(?:为辅|伴奏|铺底))?$"#)

    // “女声唱英文歌” selects a language, “别唱英文歌” rejects only
    // that language. Leave actual subjects like “唱关于英文课的歌” intact.
    private static let sungLanguage = try! NSRegularExpression(pattern:
        #"(?:(女声|男声|女歌手|男歌手)(?:来)?|^\s*(?:请)?(?:别|不要|不)(?:再)?)(?:演)?唱\s*(?:一首)?(英语|英文|普通话|国语|中文|粤语|广东话)(?:的?歌曲?)?(?:了)?\s*$"#)

    static func languageClause(_ text: String) -> String {
        guard text.contains("唱"),
              let match = sungLanguage.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return text }
        let source = text as NSString
        let prefix = match.range(at: 1).location == NSNotFound ? "不要" : source.substring(to: NSMaxRange(match.range(at: 1)))
        return prefix + source.substring(with: match.range(at: 2))
    }

    // Voice dictation often runs the singer and performance together.
    // Keep the same boundary for immediate edits and saved preferences.
    static func splitSingerForm(_ part: String) -> [String] {
        guard part.contains("声") else { return [part] }
        let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
        if let singer = text.range(of: #"^(?:我(?:更)?(?:喜欢|偏爱|偏好)(?:听)?)?(?:英语|英文|普通话|中文|国语|粤语|广东话)?(?:女声|男声|人声)(?:演唱)?\s*"#, options: .regularExpression),
           VocalForm.parse(String(text[singer.upperBound...])) != nil {
            return [String(text[singer]), String(text[singer.upperBound...])]
        }
        return [part]
    }

    // A length scoped to a passage must never become the track duration.
    static func hasTimedOutro(in raw: String, includeSection: Bool = true) -> Bool {
        guard raw.contains("唱完") || raw.contains("尾奏"),
              raw.contains("秒") || raw.contains("分") else { return false }
        let instruction = MusicInstruction(raw)
        let text = instruction.lyricEdit ?? currentEdit(instruction.text) ?? instruction.text
        return MusicInstruction.clauses(text, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n")).contains {
            guard !isSubject($0), includeSection || !$0.hasPrefix("尾奏") else { return false }
            return $0.range(of: #"^(?:(?:唱完(?:歌词)?(?:后|以后)?|尾奏)(?:再|多|只|用|加|留|留出|持续|保留|给|让|播放|一段|纯音乐|器乐|伴奏|乐器|尾奏|钢琴|\s)*[0-9一二两三四五六七八九十百零半]+\s*(?:秒|分)|(?:留|加|用)?\s*[0-9一二两三四五六七八九十百零半]+\s*(?:秒钟?|分钟?)(?:的)?(?:器乐|纯音乐)?尾奏)"#, options: .regularExpression) != nil
        }
    }

    static func outroPlayer(_ part: String) -> String? {
        let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("唱完"),
              let name = text.range(of: #"(?<=用)(?:"# + NamedMix.instrument + #")(?=(?:来)?(?:收尾|结尾)$)"#, options: .regularExpression),
              ["唱完用", "唱完后用", "唱完以后用"].contains(String(text[..<name.lowerBound])) else { return nil }
        return String(text[name])
    }

    // A dictated passage can end with a colloquial singer request which
    // doesn't have a trait until its section context has been resolved.
    fileprivate static func separatePassages(_ part: String) -> [String] {
        let hits = section.matches(in: part, range: NSRange(part.startIndex..., in: part))
        guard hits.count > 1 else { return [part] }
        let source = part as NSString
        var result = [String]()
        var start = 0
        for hit in hits.dropFirst() {
            let previous = source.substring(with: NSRange(location: start, length: hit.range.location - start))
            guard MusicInstruction.scopedSinger(previous) != nil || !Clause(previous).keys.isEmpty else { continue }
            result.append(previous)
            start = hit.range.location
        }
        return result + [source.substring(from: start)]
    }

    private static func splitEdits(_ part: String) -> [String] {
        if DrumPart.parse(part) != nil { return [part] }
        let spoken = DrumPart.splitSpoken(part)
        if spoken.count > 1 { return spoken }
        if isSubject(part) || PartPace(part) != nil { return [part] }
        if VocalForm.parse(part) != nil { return [part] }
        if ACEControls.parse(part) != nil { return [part] }
        let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
        let singerForm = splitSingerForm(text)
        if singerForm.count > 1 { return singerForm }
        if let player = outroPlayer(text) { return ["尾奏不要人声", "尾奏" + player] }
        if text == "只唱副歌" { return ["只在副歌唱"] }
        if let exclusions = Piece.splitThemeExclusions(text) { return exclusions }
        if let opening = VocalOpening.parse(text) {
            return [opening.singer.map(languageClause), opening.mode.rawValue].compactMap { $0 }
        }
        if let match = namedRoles.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
            let name = (text as NSString).substring(with: match.range(at: 1))
            let role = (text as NSString).substring(with: match.range(at: 2))
            if match.range(at: 3).location != NSNotFound {
                return [name + "主奏", (text as NSString).substring(with: match.range(at: 3)) + "伴奏"]
            }
            if role != "主旋律" { return [name + (role == "为辅" ? "伴奏" : "主奏")] }
        }
        if hasSections(part) {
            return separatePassages(part).map { MusicInstruction.scopedSinger($0) ?? $0 }
        }
        if replaceBacking.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { return [text] }
        let edits = languageClause(part).replacingOccurrences(
            of: #"(女声|男声|女歌手|男歌手)(?:来)?(?:演)?唱(?!歌|词|声)(?:一首)?(?:关于)?(.+)$"#,
            with: "$1，主题是$2", options: .regularExpression)
            .replacingOccurrences(of: #"(?i:\b((?:female|male) (?:vocals?|singer)) (?:singing )?about (.+)$)"#,
                                  with: "$1，主题是$2", options: .regularExpression)
            .replacingOccurrences(of: #"(主奏|领奏|铺底|伴奏|独奏)(?:和|、)?(?=(?:让|由|用)?(?:钢琴|吉他|小提琴|中提琴|大提琴|长笛|贝斯))"#,
                                  with: "$1，", options: .regularExpression)
        return MusicInstruction.clauses(edits, separatedBy: CharacterSet(charactersIn: "，"))
    }

    private static let leadPart = try! NSRegularExpression(pattern:
        #"^(?:请)?(?:换成|改为|改成|换为|再加(?:入|上)?|加上|加入|让|用|由|切换到|switch to |change to )?(?:(.+?)(?:(?:来|担任|负责|演奏)?(?:主奏|领奏|主旋律)| lead)|(?:(?:主奏|领奏|主旋律)(?:交给|用|由|是|换成|改成)?|lead )(.+))$"#)
    private static let backingPart = try! NSRegularExpression(pattern:
        #"^(?:请)?(?:换成|改为|改成|换为|让|用|由)?(?:(.+?)(?:(?:只|来|作|做|担任|负责)?(?:伴奏|铺底)(?:轻一点|更明显)?| accompaniment| backing)|(?:(?:伴奏|铺底)(?:交给|用|由|是|换成|改成)?|backing )(.+))$"#)

    // Only an explicit replacement displaces another accompanist. A second
    // player ("再加小提琴伴奏") can coexist with the original one.
    private static let replaceBacking = try! NSRegularExpression(pattern:
        #"^(?:请)?(?:把)?(?:("# + NamedMix.instrument + #")?(?:伴奏|铺底)(?:换成|换为|改成|改为|换用|改用|交给|用|换)("# +
        NamedMix.instrument + #")|(?:换成|换为|改成|改为|换用|改用|换)("# + NamedMix.instrument + #")(?:来|做|作|负责)?(?:伴奏|铺底))$"#)

    static func roleInstrument(in text: String, lead: Bool) -> String? {
        guard !isSubject(text) else { return nil }
        let part = text.lowercased()
        let rule = lead ? leadPart : backingPart
        guard let match = rule.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) else { return nil }
        let range = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
        return (part as NSString).substring(with: range).trimmingCharacters(in: .whitespaces)
    }

    private static let swap = try! NSRegularExpression(pattern:
        #"^(不要|别|不用|do not |don't )?(?:请|把|请把)?(?:(?:主奏和伴奏|主奏与伴奏|主伴奏|主次)(?:互换|交换|对调|调换|换一?下)|(?:互换|交换|对调|调换)(?:一下)?(?:主奏和伴奏|主奏与伴奏|主伴奏|主次)|swap (?:the )?lead and (?:backing|accompaniment)|swap roles)(?:一下)?$"#,
        options: .caseInsensitive)

    // Only swap an unambiguous pair. A free-form phrase may contain other
    // instruments or a section instruction that must survive future edits.
    private mutating func swapPair(in parts: inout [Clause], matching named: Set<InstrumentPart>? = nil) {
        func name(_ part: Clause) -> String? {
            guard let value = Self.roleInstrument(in: part.text, lead: part.lead) else { return nil }
            switch value {
            case "钢琴", "吉他", "原声吉他", "木吉他", "电吉他", "小提琴", "中提琴", "大提琴", "长笛", "贝斯", "弦乐": return value
            case "piano": return "钢琴"
            case "guitar", "acoustic guitar": return "吉他"
            case "electric guitar": return "电吉他"
            case "violin": return "小提琴"
            case "cello": return "大提琴"
            case "flute": return "长笛"
            default: return nil
            }
        }
        let roles = parts.indices.filter {
            let part = parts[$0]
            return part.role && (part.addsPart || part.traits.isEmpty) && !Self.hasSections(part.text)
        }
        guard roles.count == 2, let lead = roles.first(where: { parts[$0].lead }),
              let backing = roles.first(where: { !parts[$0].lead }),
              let first = name(parts[lead]), let second = name(parts[backing]), first != second else { return }
        if let named, named != Set([first, second].compactMap { InstrumentPart($0) }) { return }
        var support = first + "伴奏"
        if second == "钢琴" {
            piano = .more
            pianoTouch = PianoTouch(parts[backing].text)
            if pianoTouch != nil, let leadLevel {
                backingLevel = leadLevel
                self.leadLevel = nil
            }
        } else if first == "钢琴" {
            piano = .less
            if let pianoTouch {
                support = (pianoTouch == .soft ? PianoBacking.light : .full).rawValue
                self.pianoTouch = nil
                if let backingLevel {
                    leadLevel = backingLevel
                    self.backingLevel = nil
                }
            }
        }
        parts[lead] = Clause(second + "主奏")
        parts[backing] = Clause(support)
    }

    private static func part(for edit: NamedMix, in free: [Clause]) -> Int? {
        let roles = free.indices.filter {
            let item = free[$0]
            return item.sectionID == nil && (item.role || item.solo) && item.addsPart
        }
        func name(_ index: Int) -> String? {
            let item = free[index]
            if item.solo {
                let text = item.text.lowercased()
                if text.contains("电吉他") { return "电吉他" }
                if item.traits.contains(.piano) { return "钢琴" }
                if item.traits.contains(.guitar) { return "吉他" }
                return ["小提琴","大提琴","长笛"].first(where: text.contains)
            }
            return roleInstrument(in: item.text, lead: item.lead).map(NamedMix.identity)
        }
        guard let index = roles.first(where: { name($0) == edit.name }) else { return nil }
        let lead = free[index].lead || free[index].solo
        if let expected = edit.lead, lead != expected { return nil }
        // The renderer has one control per role. Never turn down several
        // players just because one of them was named.
        guard roles.filter({ (free[$0].lead || free[$0].solo) == lead }).count == 1 else { return nil }
        if let other = edit.other {
            guard !lead, roles.contains(where: {
                free[$0].lead && (other == "主旋律" || other == "主奏" || name($0) == other)
            }) else { return nil }
        }
        return index
    }

    private mutating func applyMix(_ edit: NamedMix, at index: Int, in free: inout [Clause]) {
        if edit.action == .keep { return }
        let level: Level? = edit.action == .soft ? .soft : edit.action == .firm ? .firm : nil
        if free[index].lead || free[index].solo {
            if edit.name == "钢琴" {
                leadLevel = nil
                pianoTouch = level.map { $0 == .soft ? .soft : .firm }
            } else { leadLevel = level }
        } else if edit.name == "钢琴" {
            backingLevel = nil
            let value: PianoBacking = level == .soft ? .light : level == .firm ? .full : .regular
            free[index] = Clause(value.rawValue)
            piano = .less
        } else { backingLevel = level }
    }

    // Returns a replacement clause only when a named player is being added.
    // Other intensity edits modify the active role in place.
    private mutating func applyRoleEdit(_ edit: RoleEdit, to free: inout [Clause]) -> String? {
        let roles = free.filter { $0.sectionID == nil && $0.role && $0.addsPart }
        let leads = roles.filter(\.lead)
        let backing = roles.filter { !$0.lead }
        if edit.action == .keep { return nil }
        if edit.action == .onlyLead {
            guard leads.count == 1, backing.count == 1,
                  let name = Self.roleInstrument(in: leads[0].text, lead: true),
                  !free.contains(where: { $0.sectionID != nil || $0.addsVoice || ($0.addsPart && !$0.role) }),
                  vocalLanguage == nil else { return nil }
            let supported = ["钢琴":"钢琴", "吉他":"吉他", "小提琴":"小提琴", "大提琴":"大提琴", "长笛":"长笛",
                "piano":"钢琴", "guitar":"吉他", "violin":"小提琴", "cello":"大提琴", "flute":"长笛"]
            guard let solo = supported[name] else { return nil }
            return "只听" + solo
        }
        let targets = edit.lead ? leads : backing
        let existing = targets.count == 1 ? Self.roleInstrument(in: targets[0].text, lead: edit.lead) : nil
        if let name = edit.name {
            // A named level must not accidentally affect a different player.
            if existing.map(NamedMix.identity) != NamedMix.identity(name) {
                // "钢琴主奏更清晰" explicitly gives the other player the lead.
                // Switch only when both members of this duet are known.
                let opposite = edit.lead ? backing : leads
                if edit.level != nil, targets.count == 1, opposite.count == 1,
                   let other = Self.roleInstrument(in: opposite[0].text, lead: !edit.lead),
                   NamedMix.identity(other) == NamedMix.identity(name) {
                    swapPair(in: &free)
                    let moved = free.contains { clause in
                        guard clause.sectionID == nil, clause.role, clause.lead == edit.lead,
                              let part = Self.roleInstrument(in: clause.text, lead: edit.lead) else { return false }
                        return NamedMix.identity(part) == NamedMix.identity(name)
                    }
                    guard moved else { return nil }
                    if edit.lead { pianoTouch = nil; leadLevel = edit.level }
                    else { backingLevel = edit.level }
                    return nil
                }
                guard targets.isEmpty else { return nil }
                let part = NamedMix.identity(name)
                if !edit.lead && part == "钢琴" {
                    backingLevel = nil
                    return (edit.level == .soft ? PianoBacking.light : edit.level == .firm ? .full : .regular).rawValue
                }
                if edit.lead { leadLevel = edit.level } else { backingLevel = edit.level }
                return part + (edit.lead ? "主奏" : "伴奏")
            }
        }
        if edit.lead {
            if pianoTouch != nil { pianoTouch = nil }
            leadLevel = edit.level
        } else if !free.contains(where: { $0.solo && $0.sectionID == nil }) {
            // Preserve the original language/wording on a generic edit. If
            // the piano already encoded a level, remove only that modifier.
            if let i = free.firstIndex(where: { $0.sectionID == nil &&
                (PianoBacking.light.rawValue == $0.text || PianoBacking.full.rawValue == $0.text) }) {
                free[i] = Clause(PianoBacking.regular.rawValue)
            }
            backingLevel = edit.level
        }
        return nil
    }

    /// Reduce successive spoken changes to the currently effective instructions.
    private static let retainRest: Set<String> = [
        "别的照旧", "其他照旧", "其它照旧", "其余照旧", "其他不变", "其它不变", "其余不变",
        "别的不变", "keep the rest", "keep the rest unchanged"
    ]

    // A refinement can use a structured musical context. New subjects, full
    // compositions and explicit resets must not borrow yesterday's arrangement.
    static func refinesMusic(_ text: String) -> Bool {
        guard !text.isEmpty, !resets(text),
              text.range(of: #"写一|来一|换一|重新|全新|关于|主题|描写|讲述|一首|(?i:\b(?:song about|new song|write a|start over)\b)"#,
                         options: .regularExpression) == nil else { return false }
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return !parts.isEmpty && InstrumentReplacement.joined(parts).allSatisfy { part in
            if ACEControls.parse(part) != nil || VocalOpening.parse(part) != nil || VocalForm.parse(part) != nil { return true }
            if hasSections(part) { return SectionReplacement(part) != nil }
            if retainRest.contains(part.lowercased()) || RoleEdit(part) != nil || NamedMix(part) != nil ||
                PartPace(part) != nil { return true }
            if swap.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil { return true }
            let keys = Clause(part).keys
            if keys.contains("topic") { return false }
            if !keys.isEmpty { return true }
            var controls = Direction()
            let remainder = controls.extractControls(part).text
            return remainder.isEmpty || remainder == "人声演唱"
        }
    }

    // A phrasing limit cannot add a performer. If a later edit removes or
    // replaces the part, do not ask ACE to bring it back for its old cue.
    private func paceTarget(_ player: String, in parts: [Clause]) -> String? {
        switch player {
        case "钢琴": return piano == .more || piano == .less ? player : nil
        case "人声", "男声", "女声":
            let male = parts.contains { $0.traits.contains(.maleVoice) }
            let female = parts.contains { $0.traits.contains(.femaleVoice) }
            if player == "男声" && !male || player == "女声" && !female { return nil }
            guard vocalLanguage != nil || parts.contains(where: { $0.addsVoice || $0.cue?.sung == true })
                else { return nil }
            return male && female ? player : "人声"
        case "主奏", "伴奏":
            let role = parts.filter { $0.addsPart && ($0.role || $0.solo) &&
                ($0.lead || $0.solo) == (player == "主奏") }
            guard let part = role.first else { return nil }
            if role.count == 1 {
                if part.keys.contains("piano") { return "钢琴" }
                if let name = Self.roleInstrument(in: part.text, lead: part.lead) { return NamedMix.identity(name) }
            }
            return player
        default:
            let present = parts.contains { part in
                guard part.addsPart else { return false }
                if let name = Self.roleInstrument(in: part.text, lead: part.lead) {
                    return NamedMix.identity(name) == player
                }
                return part.text.contains(player)
            }
            return present ? player : nil
        }
    }

    // Keep each passage editable. In particular, changing where the
    // singer enters should not also change who sings or what they play.
    private mutating func applySection(_ fragment: String, to free: inout [Clause]) {
        if let edit = SectionReplacement(fragment) {
            guard !edit.cancelled else { return }
            let section = edit.section
            let source = Clause(edit.source.rawValue)
            let target = Clause(edit.target.rawValue)
            let local = free.filter { $0.cue?.section == section }
            let previous = local.compactMap { $0.cue?.replacement }.last {
                $0.target == edit.source || $0.source == edit.source
            }
            let origin = previous?.source ?? edit.source
            let original = Clause(origin.rawValue)
            let global = free.first { $0.sectionID == nil && $0.addsPart && $0.samePart(as: original) }
            let player = local.first { $0.samePart(as: source) && ($0.role || $0.solo) } ?? global
            let role = edit.role ?? previous?.role ?? player.flatMap { part -> String? in
                if part.solo { return "独奏" }
                return part.role ? (part.lead ? "主奏" : "伴奏") : nil
            }
            free = free.flatMap { old -> [Clause] in
                guard let prior = old.cue, prior.section == section else { return [old] }
                if let earlier = prior.replacement, earlier.source == origin { return [] }
                var changed = Set<String>()
                if source.samePart(as: old) { changed.insert(Clause.key(edit.source.trait)) }
                if target.samePart(as: old) { changed.insert(Clause.key(edit.target.trait)) }
                return old.retainingSection(except: changed)
            }
            // A local player needs only its new name. For a global player
            // retain the exception, so a second edit can replace or undo it.
            if global != nil || (origin == .piano && (piano == .more || piano == .less)) {
                if edit.target != origin {
                    free.append(Clause(SectionReplacement(section, from: origin, to: edit.target, role: role).text))
                }
            } else {
                free.append(Clause(section.name + edit.target.rawValue + (role ?? "")))
            }
            return
        }
        let scoped = Clause(fragment)
        guard let cue = scoped.cue else {
            free.removeAll { $0.text == fragment }
            free.append(scoped)
            return
        }
        let previous = free.compactMap(\.cue)
        let wasExclusive = previous.last(where: \.exclusive)?.section == cue.section
        if cue.section == .intro || (vocalOpening == .singFirst &&
            (cue.exclusive || (cue.section == .verse && cue.voice == .instrumental))) {
            vocalOpening = nil
        }
        // Keep the default singer when only the entrance moved. A later
        // "start singing immediately" then restores the same voice.
        let target = previous.filter { $0.section == cue.section }
        let replacesDefault = (cue.exclusive || wasExclusive) &&
            (cue.namedSinger || cue.voice == .instrumental || !cue.rejectedSingers.isEmpty ||
             target.contains { $0.namedSinger || !$0.rejectedSingers.isEmpty })
        free = free.flatMap { old -> [Clause] in
            if old.text == fragment { return [] }
            guard let prior = old.cue else {
                guard old.sectionID == nil else { return [old] }
                if replacesDefault && old.addsVoice && VocalMix(rawValue: old.text) == nil {
                    return old.retaining(except: ["voice"])
                }
                guard cue.sung else { return [old] }
                if old.solo {
                    if old.keys.contains("piano") { piano = .less }
                    return old.expandedSolo(adding: scoped)
                }
                if old.traits.contains(.instrumental) { return old.retaining(except: ["voice"]) }
                return [old]
            }
            if prior.section != cue.section {
                if cue.exclusive && prior.sung {
                    return old.retainingSection(except: ["voice", "language"])
                }
                return [cue.sung ? old.liftingVocalLimit() : old]
            }
            var replaced = scoped.keys
            if cue.voice == .vocal && (prior.namedSinger || prior.rejectedSingers.count == 1) {
                replaced.remove("voice")
            }
            if cue.sung && prior.voice == .instrumental { replaced.insert("voice") }
            if cue.voice == .instrumental { replaced.insert("language") }
            if let a = old.stringPart, let b = scoped.stringPart, a != b { replaced.remove("strings") }
            if scoped.lead && scoped.addsPart && old.lead {
                replaced.formUnion(old.keys.intersection(Self.partKeys))
            }
            return old.retainingSection(except: replaced)
        }
        free.append(scoped)
        // Changing the singer or language may split a compound instruction.
        // Silence in the last sung passage also rules out automatic vocals.
        guard wasExclusive, !free.contains(where: { $0.cue?.exclusive == true }) else { return }
        if cue.voice == .instrumental {
            vocalLanguage = nil
            free.removeAll { VocalMix(rawValue: $0.text) != nil }
            free.append(Clause("纯音乐"))
        } else {
            free.append(Clause("只在" + cue.section.name + "唱"))
        }
    }

    // Resolve a substitution against the arrangement before removing anything.
    // The destination inherits the *job* of the old player, never its name.
    private mutating func replace(_ edit: InstrumentReplacement, in parts: inout [Clause]) -> String? {
        guard !edit.cancelled else { return nil }
        let source = Clause(edit.source.rawValue)
        let target = Clause(edit.target.rawValue)
        func matches(_ part: Clause) -> Bool {
            part.addsPart && part.samePart(as: source)
        }
        let original = parts.first { $0.sectionID == nil && matches($0) && ($0.role || $0.solo) }
        let role = edit.role ?? original.map { $0.solo ? "独奏" : ($0.lead ? "主奏" : "伴奏") }
        let key = Clause.key(edit.source.trait)
        parts = parts.flatMap { part -> [Clause] in
            if let local = part.cue?.replacement, local.source == edit.source {
                if local.target == edit.target { return [] }
                return [Clause(SectionReplacement(local.section, from: edit.target,
                                                  to: local.target, role: local.role).text)]
            }
            guard matches(part) else { return [part] }
            if part.sectionID != nil { return part.retainingSection(except: [key]) }
            if part.solo { return [] }
            return part.retaining(except: [key])
        }
        if edit.source == .piano {
            if role == "主奏" || role == "独奏", let touch = pianoTouch {
                leadLevel = touch == .soft ? .soft : .firm
            }
            pianoTouch = nil
            piano = role == nil ? .off : nil
        }
        // If both players already led/supported, moving one into the other
        // job must not leave a duplicate or manufacture a second musician.
        if role == nil || role == "伴奏", parts.contains(where: {
            $0.sectionID == nil && $0.addsPart && $0.samePart(as: target) &&
                ($0.lead || $0.solo || (role == nil && $0.role))
        }) { return nil }
        if role == nil && piano == .less && edit.target == .piano { return "钢琴伴奏" }
        return edit.target.rawValue + (role ?? "")
    }

    static func controlEdits(in text: String) -> [ACEControls.Edit] {
        let instruction = MusicInstruction(text)
        if let split = instruction.mixed {
            return controlEdits(in: split.preference) + controlEdits(in: split.temporary)
        }
        let input = instruction.lyricEdit ?? currentEdit(instruction.text) ?? instruction.text
        return MusicInstruction.clauses(input, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .compactMap { isSubject($0) ? nil : ACEControls.parse($0) }
    }

    static let driveCue = Intensity.pushed.rawValue
    static let smoothMix = "混音清晰不刺耳"
    static let normalIntensity = "恢复正常力度"
    // Only a direct correction of "faster/slower" should bypass the BPM
    // of a queued edit. An ordinary tempo hold still follows that edit.
    static let playingTempoCue = "保持正在播放的速度"
    static func correctsTempo(_ text: String) -> Bool {
        text.contains(playingTempoCue) && MusicInstruction.clauses(text, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
            .contains { $0.trimmingCharacters(in: .whitespaces) == playingTempoCue }
    }
    private static let tempoHolds: Set<String> = [
        playingTempoCue, "保持这个速度", "保持现在的速度", "不要变快", "别变快", "不要加快", "别加快",
        "不要提速", "别提速", "不要加快速度", "别加快速度", "不要加快节奏", "别加快节奏",
        "速度别变", "别改速度", "不要改速度", "速度不变", "保持原速", "保持速度", "速度保持不变",
        "保持原来的速度", "保持当前速度", "不改速度", "keep the tempo", "same tempo", "keep the same tempo"
    ]
    static func holdsTempo(_ input: String) -> Bool {
        guard input.contains("速") || input.contains("快") || input.localizedCaseInsensitiveContains("tempo") else { return false }
        return MusicInstruction.clauses(input, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n")).contains {
            tempoHolds.contains($0.trimmingCharacters(in: .whitespaces).lowercased())
        }
    }
    static func changesIntensity(_ input: String) -> Bool {
        guard input.contains("力度") || input.contains("硬摇滚") else { return false }
        return MusicInstruction.clauses(input, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n")).contains {
            Intensity(rawValue: $0) != nil || $0 == normalIntensity || $0 == "硬摇滚"
        }
    }
    static func requestsBand(_ input: String) -> Bool {
        guard input.contains("摇滚") || input.contains("重金属") || input.contains("金属乐") || input.contains("搖滾") ||
                input.localizedCaseInsensitiveContains("rock") || input.localizedCaseInsensitiveContains("metal") else { return false }
        return MusicTrait.band(in: MusicTrait.learnable(from: input)) != nil
    }

    func adjustFlash(_ raw: String, playingSeconds: Int? = nil) -> Direction {
        // A recording directive needs the player's current WAV. Only the
        // independent, validated music half may reach a bare composer.
        if let turn = MusicInstruction.recordingTurn(raw) {
            guard turn.unexpectedVoice, turn.rule == .quality, let music = turn.adjustment else { return self }
            var result = adjustFlash(music, playingSeconds: playingSeconds)
            result.sessionOnly = true
            return result
        }
        guard !MusicInstruction.cancelsSingleTrack(raw),
              !Self.hasTimedOutro(in: raw, includeSection: false) else { return self }
        let instruction = MusicInstruction(raw)
        if let split = instruction.mixed {
            return adjustFlash(split.preference, playingSeconds: playingSeconds)
                .adjustFlash(split.temporary, playingSeconds: playingSeconds)
        }
        if let mode = instruction.singing {
            guard instruction.singingIssue == nil else { return self }
            var next = self
            if !instruction.singingDetails.isEmpty {
                next = next.adjustFlash(instruction.singingDetails, playingSeconds: playingSeconds)
            }
            let prior = Self.voice(in: MusicTrait.parse(MusicTrait.globalClauses(in: next.request)).traits)
            let named = instruction.singingVoice
            let previousLanguage = next.vocalLanguage ?? next.suggestedLanguage
            if let named, named != prior {
                next = next.adjustFlash(named.cue, playingSeconds: playingSeconds)
            } else if mode != .noHumming, prior == nil || prior == .instrumental {
                next = next.adjustFlash("人声演唱", playingSeconds: playingSeconds)
            }
            // Don't replace a specified singer with generic vocals or
            // forget the chosen language while no words are being sung.
            if next.vocalLanguage == nil, let old = previousLanguage, next.excluded.languages.isEmpty {
                next.vocalLanguage = old
            }
            next.singing = named != nil && mode == .noHumming ? .words : mode
            next.sessionOnly = true
            return next
        }
        let separators = CharacterSet(charactersIn: "，。；,;！!\n")
        guard let selection = instruction.bandSelection(from: self) else { return self }
        var input = Self.currentEdit(selection) ?? selection
        if input.contains("硬摇滚"), !Self.requestsBand(raw),
           !MusicTrait.globalClauses(in: raw).contains("摇滚"), !MusicTrait.globalClauses(in: raw).contains("金属") {
            let prior = MusicTrait.parse(MusicTrait.globalClauses(in: request))
            if MusicTrait.band(in: prior.traits) != nil || prior.excluded.contains(.rock) {
                input = MusicInstruction.clauses(input, separatedBy: separators)
                    .map { $0 == "硬摇滚" ? Self.driveCue : $0 }.joined(separator: "，")
            }
        }
        guard !input.isEmpty else { return self }
        var next = sessionOnly && instruction.scope == .preference ? Direction() : self
        next.suggestedLanguage = nil
        next.suggestedBPM = nil
        next.suggestedLead = false
        next.inferredBandPlayers = false
        if Self.requestsBand(input) || Self.changesIntensity(input) { next.suggestedBand = nil }
        var free = MusicInstruction.clauses(next.request, separatedBy: separators).filter { !$0.isEmpty }.map(Clause.init)
        if !next.borrowedParts.isEmpty {
            if Self.requestsBand(input) {
                // Apply the new explicit parts later in this same turn.
                free.removeAll { part in
                    (part.solo || part.role) && !part.players.isEmpty &&
                        part.players.isSubset(of: next.borrowedParts)
                }
                next.borrowedParts.removeAll()
            } else {
                for raw in MusicInstruction.clauses(input, separatedBy: separators) {
                    let edit = Clause(raw)
                    next.borrowedParts.subtract(edit.players)
                    if !edit.players.isEmpty && edit.players.contains("strings") {
                        // A general string ensemble may have been specified
                        // instead of the previously borrowed string player.
                        next.borrowedParts.subtract(free.compactMap(\.stringPart))
                    }
                }
            }
        }
        // “轻音乐” is a musical direction, but it has no genre tag.
        // Drop the preceding band arrangement just as a switch to jazz
        // would, without throwing away a singer, an exact BPM or a veto.
        if input.contains("轻音乐") || input.localizedCaseInsensitiveContains("light music") {
            let light = MusicInstruction.clauses(input, separatedBy: separators).contains {
                $0.range(of: #"^(?:来点|来首|想听|听|换成|改成|换回|我要|我想听)?(?:有旋律的|轻柔的?|舒缓的?)?(?:轻音乐|(?i:light music))$"#,
                         options: .regularExpression) != nil
            }
            if light && !Self.requestsBand(input) {
                free = free.flatMap { old -> [Clause] in
                    guard old.sectionID == nil, MusicTrait.band(in: old.traits) != nil else { return [old] }
                    return old.retaining(except: ["style"])
                }
                next.intensity = nil
                next.intensityTempo = nil
                next.suggestedBand = nil
            }
        }
        if next.intensity != nil {
            let style = MusicTrait.parse(MusicTrait.globalClauses(in: input))
            let prior = MusicTrait.band(in: MusicTrait.learnable(from: next.request))
            if style.traits.contains(where: { $0.group == "style" && $0 != prior }) ||
               prior.map(style.excluded.contains) == true {
                next.intensity = nil
                next.intensityTempo = nil
            }
        }
        if Self.requestsBand(input) {
            // Retain deliberate controls (including a slow numeric BPM),
            // named roles, soloists and exclusions. A prior light-music bed
            // must not quietly turn this new song into another ballad.
            next.feel = nil
            if next.piano != .off && !free.contains(where: {
                ($0.solo || $0.role) && $0.keys.contains("piano")
            }) {
                next.piano = nil
                next.pianoTouch = nil
            }
            free = free.flatMap { old -> [Clause] in
                guard old.sectionID == nil, !Self.isSubject(old.text), !old.role, !old.solo else { return [old] }
                if old.text.range(of: #"轻音乐|(?i:\blight music\b)"#, options: .regularExpression) != nil {
                    let clean = old.text.replacingOccurrences(of: #"轻音乐|(?i:\blight music\b)"#, with: "", options: .regularExpression)
                    let other = Clause(clean)
                    return other.keys.isEmpty ? [] : other.retaining(except: ["tempo", "style"])
                }
                if old.traits.contains(.calm) || old.traits.contains(.brisk) {
                    return old.retaining(except: ["tempo", "style"])
                }
                if ["木吉他", "原声吉他", "acoustic guitar"].contains(old.text.lowercased()) { return [] }
                return [old]
            }
        }
        var pacing = free.compactMap { PartPace($0.text) }
        if !pacing.isEmpty { free.removeAll { PartPace($0.text) != nil } }
        let edits = MusicInstruction.clauses(input, separatedBy: separators).flatMap(Self.splitEdits)
        var rejectedThisTurn = Set<MusicTrait>()
        for part in InstrumentReplacement.joined(edits) {
            var fragment = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fragment.isEmpty else { continue }
            // “再换回女声” after a single local singer swap restores that
            // passage. A generic global change would leave the exception.
            if ["换回女声", "换回男声", "再换回女声", "再换回男声", "还是换回女声", "还是换回男声"].contains(fragment) {
                let requested: MusicTrait = fragment.hasSuffix("女声") ? .femaleVoice : .maleVoice
                let named = free.compactMap(\.cue).filter(\.namedSinger)
                if named.count == 1, let cue = named.first, cue.voice != requested,
                   free.contains(where: { $0.sectionID == nil && $0.traits.contains(requested) }) {
                    fragment = cue.section.name + requested.title
                }
            }
            if Self.tempoHolds.contains(fragment.lowercased()) {
                // Commands in a turn are ordered. "Slower, actually keep
                // the tempo" restores the input to this turn, and vice versa.
                next.targetBPM = targetBPM
                next.feel = feel
                next.excluded.tempos = excluded.tempos
                continue
            }
            if let intensity = Intensity(rawValue: fragment) {
                next.intensity = intensity
                continue
            }
            if fragment == Self.normalIntensity {
                next.intensity = nil
                next.intensityTempo = nil
                continue
            }
            if DrumPart.paceOnly(fragment) { fragment = "别抢拍" }
            if DrumPart.restraint(fragment), free.contains(where: { DrumPart.parse($0.text) != nil }) {
                free.removeAll { DrumPart.restraint($0.text) }
                free.append(Clause(fragment))
                continue
            }
            if let edit = DrumPart.parse(fragment) {
                // A quieter kit is still a kit. Replace the old part as a
                // whole, without demoting a lead or softening every player.
                let change = Clause(edit == .soft ? "突出鼓点" : fragment)
                let replacing = free.contains { DrumPart.parse($0.text) != nil }
                free = free.flatMap { old -> [Clause] in
                    if old.sectionID != nil {
                        return edit == .off ? old.retainingSection(except: ["drums"]) : [old]
                    }
                    if DrumPart.parse(old.text) != nil || (replacing && DrumPart.restraint(old.text)) { return [] }
                    if edit != .off && old.solo { return old.expandedSolo(adding: change) }
                    return old.retaining(except: ["drums"])
                }
                free.append(Clause(fragment))
                continue
            }
            if let edit = VocalForm.parse(fragment) {
                next.vocalForm.overlay(edit)
                if edit.outro == .omit { free.removeAll { $0.cue?.section == .outro } }
                if edit.outro == .instrumental, free.contains(where: { $0.cue?.section == .outro && $0.cue?.sung == true }) {
                    next.applySection("尾奏不要人声", to: &free)
                }
                continue
            }
            if let cue = SectionCue(fragment), cue.section == .outro {
                if cue.sung { next.vocalForm.outro = .automatic }
                else if next.vocalForm.outro == .omit { next.vocalForm.outro = nil }
            }
            if !Self.isSubject(fragment), let edit = ACEControls.parse(fragment) {
                if case .invalid = edit { return self }
                next.ace.apply(edit)
                continue
            }
            if Self.hasSections(fragment), !Self.isSubject(fragment) {
                // “副歌换成吉他” has an implicit source only when exactly
                // one known part was explicitly set for this passage.
                if let section = Section.allCases.first(where: { fragment.hasPrefix($0.name + "换成") }),
                   let target = InstrumentPart(String(fragment.dropFirst(section.name.count + 2))) {
                    let players = free.compactMap(\.cue).filter { $0.section == section }
                        .filter { $0.traits.contains { $0.group == "instrument" || $0.group == "piano" } }
                    if players.count == 1, let source = players.first?.namedPlayer {
                        fragment = SectionReplacement(section, from: source, to: target, role: nil).text
                    }
                }
                if SectionReplacement(fragment) != nil {
                    next.applySection(fragment, to: &free)
                    continue
                }
                if let section = Section.allCases.first(where: {
                    ["取消" + $0.name + "换乐器", $0.name + "恢复原样",
                     "undo the " + $0.rawValue.lowercased() + " change"].contains(fragment.lowercased())
                }), free.contains(where: { $0.cue?.replacement?.section == section }) {
                    free.removeAll { $0.cue?.replacement?.section == section }
                    continue
                }
            }
            if let named = InstrumentReplacement.exchange(in: fragment) {
                next.swapPair(in: &free, matching: named)
                continue
            }
            if fragment.hasPrefix("还是要"), let name = InstrumentPart(String(fragment.dropFirst(3))) {
                fragment = "不要去掉" + name.rawValue
            }
            if let edit = InstrumentReplacement(fragment) {
                guard let replacement = next.replace(edit, in: &free) else { continue }
                fragment = replacement
            }
            if let pace = PartPace(fragment) {
                pacing.append(pace)
                continue
            }
            if Self.retainRest.contains(fragment.lowercased()) || MusicInstruction.keepsStyle(fragment) { continue }
            if let opening = VocalOpening(rawValue: fragment) {
                next.vocalOpening = opening
                free = free.flatMap { old -> [Clause] in
                    guard let cue = old.cue else { return [old] }
                    if cue.section == .intro {
                        guard opening == .instrumentalIntro else { return [] }
                        return cue.sung ? old.retainingSection(except: ["voice", "language"]) : [old]
                    }
                    guard opening == .singFirst else { return [old] }
                    if cue.section == .verse, cue.voice == .instrumental {
                        return old.retainingSection(except: ["voice"])
                    }
                    // Preserve the named chorus voice and instrumentation
                    // while withdrawing an earlier "only in the chorus".
                    return [old.liftingVocalLimit()]
                }
                guard opening == .singFirst else { continue }
                fragment = "人声演唱"
            }
            if let retained = MusicTrait.keptPart(fragment) {
                let target = Clause(retained)
                // Do not turn a quiet pianist into a lead or lose a named
                // singer merely because the user asked to keep that part.
                if target.keys.contains("piano"), next.piano == .more || next.piano == .less { continue }
                if free.contains(where: {
                    $0.sectionID == nil && ($0.samePart(as: target) ||
                        ($0.addsVoice && (target.traits.contains(.vocal) || !$0.traits.isDisjoint(with: target.traits))))
                }) { continue }
                fragment = retained
            }
            if let edit = RoleEdit(fragment) {
                guard let replacement = next.applyRoleEdit(edit, to: &free) else { continue }
                fragment = replacement
            } else if let mix = NamedMix(fragment) {
                if mix.name == "人声" {
                    if mix.action == .keep { continue }
                    free.removeAll { VocalMix(rawValue: $0.text) != nil }
                    guard mix.action != .normal, !free.contains(where: {
                        $0.sectionID == nil && ($0.solo || $0.traits.contains(.instrumental))
                    }) else { continue }
                    // Use a named voice on a blank programme. A mix edit
                    // never swaps an existing singer or releases a veto.
                    if (next.vocalLanguage == nil || mix.singer != nil) && !free.contains(where: {
                        $0.keys.contains("voice") || $0.cue?.sung == true
                    }) { free.append(Clause(mix.singer ?? "人声演唱")) }
                    free.append(Clause((mix.action == .soft ? VocalMix.soft : .firm).rawValue))
                    continue
                }
                if let index = Self.part(for: mix, in: free) {
                    next.applyMix(mix, at: index, in: &free)
                    continue
                }
                // A comparison, a negated level or a "keep" command must
                // never create an instrument or erase a different part.
                if mix.other != nil || mix.action == .keep { continue }
                if free.contains(where: { ($0.role || $0.solo) && $0.addsPart }),
                   mix.lead == nil, mix.name != "钢琴" || next.piano != nil { continue }
            }
            if Self.resets(fragment) {
                next = Direction()
                free.removeAll()
                pacing.removeAll()
                continue
            }
            if !Self.isSubject(fragment), Self.hasSections(fragment) {
                next.applySection(fragment, to: &free)
                continue
            }
            let range = NSRange(fragment.startIndex..., in: fragment)
            if let hit = Self.replaceBacking.firstMatch(in: fragment, range: range) {
                let source = fragment as NSString
                let name = hit.range(at: 2).location == NSNotFound ? hit.range(at: 3) : hit.range(at: 2)
                fragment = source.substring(with: name) + "伴奏"
                free.removeAll { old in
                    guard old.sectionID == nil, !old.lead, old.addsPart,
                          let part = Self.roleInstrument(in: old.text, lead: false) else { return false }
                    if hit.range(at: 1).location != NSNotFound,
                       NamedMix.identity(source.substring(with: hit.range(at: 1))) != NamedMix.identity(part) { return false }
                    if old.keys.contains("piano") { next.piano = nil }
                    return true
                }
            }
            let (body, explicitTempo) = next.extractControls(fragment, playingSeconds: playingSeconds)
            var text = Self.topicExclusion(body) ?? body
            let uniform = fragment.range(of: #"全曲|整首|所有段落|全部|都换|(?i:\bthroughout\b)"#,
                                         options: .regularExpression) != nil
            if !free.isEmpty && free.contains(where: { $0.cue?.language != nil || $0.cue?.excluded.isEmpty == false }) {
                var controls = Direction()
                _ = controls.extractControls(fragment)
                if uniform && controls.vocalLanguage != nil || !controls.excluded.languages.isEmpty {
                    free = free.flatMap { old -> [Clause] in
                        guard let cue = old.cue, old.keys.contains("language"),
                              uniform || cue.language.map(controls.excluded.languages.contains) == true else { return [old] }
                        return old.retainingSection(except: ["language"])
                    }
                }
            }
            if explicitTempo {
                free = free.flatMap { $0.retaining(except: ["tempo"]) }
            }
            if text.isEmpty { continue }
            if let match = Self.swap.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
                if match.range(at: 1).location == NSNotFound { next.swapPair(in: &free) }
                continue
            }
            if text == "人声演唱", free.contains(where: { $0.sectionID == nil && $0.addsVoice }) { continue }
            var change = Clause(text)
            // Two separate global vetoes in one utterance must not evict
            // each other. A later positive singer can still override both.
            if change.sectionID == nil && change.keys.contains("voice") {
                if change.addsVoice || change.traits.contains(.instrumental) { rejectedThisTurn.removeAll() }
                else if change.keys == ["voice"] {
                    rejectedThisTurn.formUnion(MusicTrait.parse(text).rejectedSingers)
                    if rejectedThisTurn.count == 2 {
                        text = "纯音乐"
                        change = Clause(text)
                        rejectedThisTurn.removeAll()
                    }
                }
            }
            // A request for singing can still honor one rejected singer.
            // A specific replacement or a return from a blanket veto may
            // choose a new singer. Keep the two cases separate.
            let keepSingerVeto = change.traits.contains(.vocal) &&
                Set(free.filter { $0.sectionID == nil }.flatMap {
                    MusicTrait.parse($0.text).rejectedSingers
                }).count == 1
            let disallowed = change.keys.contains("voice") && !change.addsVoice
                ? MusicTrait.parse(text).rejectedSingers : []
            var globalRemoval = Set<String>()
            if change.traits.contains(.instrumental) || change.solo {
                if next.vocalOpening == .singFirst { next.vocalOpening = nil }
                globalRemoval.formUnion(["voice", "language"])
                free.removeAll { VocalMix(rawValue: $0.text) != nil }
            } else if uniform, !change.traits.isDisjoint(with: [.maleVoice, .femaleVoice]) {
                globalRemoval.insert("voice")
            }
            if change.solo { globalRemoval.formUnion(Self.partKeys) }
            if change.traits.contains(.noPiano) { globalRemoval.insert("piano") }
            if change.keys.contains(where: Self.partKeys.contains), !change.addsPart {
                let omitted = MusicTrait.parse(text).excluded
                globalRemoval.formUnion(omitted.map(Clause.key))
            }
            if !change.role && !change.solo && change.addsPart &&
                change.keys.contains("piano") && change.keys.isSubset(of: ["piano", "tempo"]),
               let touch = PianoTouch(text),
               free.contains(where: { ($0.solo || $0.lead) && $0.traits.contains(.piano) && !Self.hasSections($0.text) }) {
                next.pianoTouch = touch
                next.leadLevel = nil
                continue
            }
            if change.keys.contains("piano") || change.solo { next.pianoTouch = nil }
            var backingEdit: PianoBacking?
            if change.solo {
                next.backingLevel = nil
                // “只听吉他” replaces a previous piano lead, even across turns.
                next.piano = nil
                let instruments = Set(MusicTrait.allCases.filter { $0.group == "instrument" }.map(\.rawValue))
                free = free.flatMap { old in
                    old.addsPart || old.addsVoice ? old.retaining(except: instruments.union(["piano", "voice"])) : [old]
                }
            } else if change.addsPart || change.addsVoice {
                if change.lead && change.addsPart && !change.keys.contains("piano") &&
                    free.contains(where: { $0.sectionID == nil && ($0.lead || $0.solo) && $0.keys.contains("piano") }) {
                    next.piano = nil
                }
                free = free.flatMap { $0.expandedSolo(adding: change) }
                if change.lead && change.addsPart { free.removeAll { $0.sectionID == nil && $0.lead && $0.addsPart } }
                let hasBacking = free.contains {
                    $0.traits.contains(.sparsePiano) && MusicTrait.pianoAccompanies($0.text) && !Self.hasSections($0.text)
                }
                if hasBacking { next.piano = .less }
                let otherLead = free.contains { $0.lead && $0.addsPart && !$0.keys.contains("piano") && !Self.hasSections($0.text) }
                if !change.role, (hasBacking || otherLead),
                   change.traits.contains(.piano) || change.traits.contains(.sparsePiano) {
                    // Keep the lead when a later turn asks for more or less
                    // piano. A role change must be explicit, e.g. 钢琴主奏.
                    backingEdit = PianoBacking.level(in: text)
                }
            }
            let tempo = next.targetBPM
            let structured = next.applyingTraits(change.traits, text: text)
            if let update = structured { next = update }
            if backingEdit != nil { next.piano = .less; next.backingLevel = nil }
            if explicitTempo || change.solo { next.targetBPM = tempo }
            if change.traits.contains(.instrumental) { next.vocalLanguage = nil }
            if !change.addsPart {
                // A structured omission like "不要钢琴" may leave no text
                // in the final request. Clear its mix while the role is known.
                let removed = free.filter { $0.sectionID == nil && $0.addsPart && $0.samePart(as: change) }
                if removed.contains(where: { $0.lead }) { next.retainsInstrumental = true }
                if removed.contains(where: { $0.lead || $0.solo }) { next.leadLevel = nil }
                if removed.contains(where: { $0.role && !$0.lead }) { next.backingLevel = nil }
            }
            free = free.filter { $0.text != text }.flatMap { old -> [Clause] in
                if keepSingerVeto, old.sectionID == nil,
                   !MusicTrait.parse(old.text).rejectedSingers.isEmpty { return [old] }
                if !disallowed.isEmpty, let singer = Direction.voice(in: old.traits) {
                    if !disallowed.contains(singer) { return [old] }
                    if old.sectionID != nil { return old.retainingSection(except: ["voice"]) }
                }
                if old.sectionID != nil {
                    if !change.solo, let a = old.stringPart, let b = change.stringPart, a != b {
                        return old.retainingSection(except: globalRemoval.subtracting(["strings"]))
                    }
                    return old.retainingSection(except: globalRemoval)
                }
                if old.solo && change.traits == [.instrumental] { return [old] }
                if let part = old.stringPart, let other = change.stringPart, part != other { return [old] }
                return old.retaining(except: change.keys)
            }
            if let backingEdit, change.keys.isSubset(of: ["piano", "tempo"]) {
                free.append(Clause(backingEdit.rawValue))
            } else if structured == nil || change.role || !change.keys.isSubset(of: ["piano", "tempo"]) {
                free.append(change)
            }
        }
        // "钢琴" and "主奏" may address the same player. Resolve against
        // the final arrangement and keep only the last edit per performer.
        var paced = Set<String>()
        let cues = pacing.reversed().compactMap { pace -> Clause? in
            guard let target = next.paceTarget(pace.player, in: free), paced.insert(target).inserted else { return nil }
            return Clause(pace.cue)
        }
        free.append(contentsOf: cues.reversed())
        // Bound the prompt without cutting a clause or dropping the newest turn.
        while free.count > 1 && free.reduce(0, { $0 + $1.text.count + 1 }) > 301 { free.removeFirst() }
        var included = Set<String>()
        next.request = String(free.map(\.text).filter { included.insert($0).inserted }.joined(separator: "，").prefix(300))
        if next.singing != nil {
            let currentVoice = Self.voice(in: MusicTrait.parse(MusicTrait.globalClauses(in: next.request)).traits)
            if currentVoice == .instrumental || next.retainsInstrumental {
                next.singing = nil
            } else if next.isHumming && (next.vocalLanguage != vocalLanguage ||
                next.vocalForm != vocalForm || next.vocalOpening == .instrumentalIntro ||
                Self.hasSections(MusicInstruction.unquoted(input)) ||
                input.contains("演唱") || input.contains("唱歌") ||
                ["恢复女声","恢复男声","恢复人声","加回女声","加回男声","加回人声"].contains(raw)) {
                next.singing = .words
            }
        }
        if next.vocalLanguage != nil || free.contains(where: { $0.addsVoice || $0.cue?.sung == true }) {
            next.instrumentalRepair = nil
        }
        if next.targetBPM != nil || next.feel != nil { next.intensityTempo = nil }
        if next.retainsInstrumental, next.vocalLanguage != nil || free.contains(where: {
            ($0.sectionID == nil && $0.lead && $0.addsPart) || $0.addsVoice || $0.traits.contains(.instrumental)
        }) {
            next.retainsInstrumental = false
        }
        if next.piano != .more || !free.contains(where: { ($0.solo || $0.lead) && $0.traits.contains(.piano) }) {
            next.pianoTouch = nil
        }
        if next.label.isEmpty { return Direction() }
        if instruction.scope == .session { next.sessionOnly = true }
        return next
    }

    private static let partKeys = Set(MusicTrait.allCases.filter { $0.group == "instrument" }.map(\.rawValue))
        .union(["piano"])
}
