// swiftc -O native/{ACEControls,Direction,FlashPrompt,MusicPreview,MusicTraits,tools/RequestCheck}.swift -o /tmp/RequestCheck
// Prompt construction and composition only. No model, service, storage or playback.
import Foundation

@main struct RequestCheck {
    private static func check(_ value: Bool, line: Int = #line) {
        guard value else { print("Request check failed at line", line); exit(1) }
    }

    private static func mixComments() {
        let base = Direction().adjustFlash("钢琴主奏，突出鼓点，纯音乐，88 BPM，4/4拍，D大调，36秒")
        for (raw, level) in [("喜欢这首的钢琴，但鼓太抢了", Direction.DrumPart.soft),
                             ("我喜欢这首歌里的钢琴不过鼓点有点重", .soft),
                             ("这首的钢琴我喜欢，鼓点太响了", .soft),
                             ("这首的鼓盖过钢琴了", .soft),
                             ("喜欢这首的钢琴，但不要鼓", .off),
                             ("这首的鼓太轻了", .clear),
                             ("I love the piano in this song but the drums are too loud", .soft)] {
            let feedback = MusicInstruction(raw)
            check(feedback.scope == .session && feedback.mixFeedback?.issue == nil)
            check(feedback.currentAdjustment == level.cue && feedback.mixed == nil)
            check(MusicInstruction.recordingTurn(raw) == nil)
            let next = base.adjustFlash(raw)
            check(next.drumPart == level && next.bpm == 88 && next.targetSeconds == 36)
            let prompt = Piece(id: 2, direction: next, viaFlash: true).flashPrompt()
            check(prompt.lyrics.isEmpty && prompt.caption.contains("钢琴主奏"))
            check(!prompt.caption.contains("喜欢这首") && !prompt.caption.contains("太抢"))
        }
        for text in ["这首的鼓没盖住钢琴", "这首鼓太轻了吗？", "上一首不喜欢钢琴"] {
            check(MusicInstruction(text).mixFeedback?.issue != nil)
        }
        check(MusicInstruction("这首鼓点抢拍了").currentAdjustment == "别抢拍")
        check(MusicInstruction("这首不喜欢").recordingRule == .avoid)
        check(MusicInstruction("鼓点轻一点").mixFeedback == nil)
        check(MusicInstruction("歌词是“这首的鼓盖过钢琴了”").mixFeedback == nil)
        print("PASS component feedback separates drum dynamics, removal, pace, title and whole-song feedback.")
    }

    private static func bandMixCorrections() {
        let origin = Direction().adjustFlash("轻音乐，民谣，舒缓，钢琴，英文女声，96 BPM，3/4拍，G大调，24秒")
        let cases: [(Direction.DrumPart, String, [String])] = [
            (.clear, "Prominent acoustic drum kit", ["鼓再猛一点", "鼓声更有冲击力", "架子鼓再炸一点",
                "鼓点别太轻", "鼓不要这么轻", "鼓点还不够重", "鼓有点太轻了", "鼓还不够有劲",
                "鼓声不要太小", "鼓点不要太弱", "鼓点别这么弱", "这首鼓再猛一点",
                "the drums need more punch", "make the drums punchier", "punchier drums"]),
            (.soft, "Very soft brushed drums", ["鼓点太猛了", "鼓点收一点", "鼓点再收一点", "鼓别那么猛",
                "鼓点别太炸", "鼓点别这么抢", "鼓有点太重了", "不是不要鼓，是鼓小一点",
                "只把鼓点调轻一点，其他不变", "鼓点小一点其他不动", "don't make the drums so heavy"]),
            (.steady, "Clear, steady acoustic drums", ["不要没有鼓", "不能没有鼓点"])
        ]
        for (style, tag) in [("硬摇滚", "High-energy hard rock."), ("重金属", "Heavy metal.")] {
            for previous in ["突出鼓点", "鼓点轻一点", "不要鼓"] {
                let base = origin.adjustFlash(style + "，" + previous)
                for (level, cue, commands) in cases {
                    for raw in commands {
                        let d = base.adjustFlash(raw)
                        let p = Piece(id: 2, direction: d, viaFlash: true).flashPrompt()
                        check(MusicInstruction(raw).scope == .session)
                        check(d.drumPart == level && d.intensity == base.intensity)
                        check(p.language == "en" && p.singleSinger == .femaleVoice && p.duration == 24 && p.bpm == 96)
                        check(d.renderedMeter == "3/4" && d.renderedKey == "G major")
                        check(p.planCaption?.contains(cue) == true && p.planCaption?.contains(tag) == true)
                        check(!p.caption.contains("No drums") && !p.caption.contains("Intensify the energy"))
                        let canonical = Piece(id: 2, direction: base.adjustFlash(level.cue), viaFlash: true).flashPrompt()
                        check(p.planCaption == canonical.planCaption && p.lyrics == canonical.lyrics)
                    }
                }
                for words in ["鼓点别动", "歌名叫《鼓再猛一点》", "主题是鼓点收一点", "歌词是“鼓太猛了”", "副歌鼓再猛一点"] {
                    check(base.adjustFlash(words).drumPart == base.drumPart)
                }
                for complaint in ["还有点像民谣", "还是有点像民谣", "你给的还是偏通俗民谣类",
                                  "听起来依然偏民谣", "这首还是偏轻音乐"] {
                    let d = base.adjustFlash(complaint)
                    let item = Piece(id: 2, direction: d, viaFlash: true)
                    let p = item.flashPrompt()
                    let traits = MusicTrait.fromPiece(item, submitted: p)
                    check(d.sessionOnly && d.drumPart == base.drumPart && d.targetBPM == 96)
                    check(!traits.contains(.folk) && traits.contains(style == "硬摇滚" ? .rock : .metal))
                    check(p.planCaption?.contains(tag) == true && !p.directBandPlan)
                    check(p.planCaption?.contains(complaint.contains("民谣") ? "No folk styling" : "weighty") == true)
                }
            }
        }
        let pending = origin.adjustFlash("重金属，突出鼓点")
        let spoken = pending.adjustFlash("还有点像民谣鼓点收一点")
        check(spoken == pending.adjustFlash("还有点像民谣，鼓点收一点"))
        check(spoken.drumPart == .soft && spoken.sessionOnly && MusicTrait.learnable(from: spoken.request).contains(.metal))
        for input in ["鼓轻一点换个男的唱", "鼓点太猛了，换成男声", "换个男的唱鼓轻一点", "换男声，鼓轻一点"] {
            let d = pending.adjustFlash(input)
            let p = Piece(id: 2, direction: d, viaFlash: true).flashPrompt()
            check(d.drumPart == .soft && p.singleSinger == .maleVoice && p.language == "en")
            check(p.planCaption?.contains("Heavy metal.") == true && p.caption.contains("Very soft brushed drums"))
        }
        let paced = pending.adjustFlash("鼓点再重一点别抢拍")
        check(paced.drumPart == .steady && Piece(id: 2, direction: paced, viaFlash: true)
            .flashPrompt().planCaption?.contains("Clear, steady acoustic drums") == true)
        let heavier = origin.adjustFlash("别这么轻，摇滚")
        check(heavier.intensity == .pushed && MusicTrait.learnable(from: heavier.request).contains(.rock))
        let without = heavier.adjustFlash("不要鼓，摇滚继续")
        check(without.drumPart == .off && Piece(id: 2, direction: without, viaFlash: true)
            .flashPrompt().planCaption?.contains("No drums or percussion") == true)
        check(!MusicInstruction("还是民谣").text.hasPrefix("不要"))
        check(!MusicInstruction("记住我喜欢民谣").text.hasPrefix("不要"))
        for raw in ["民谣摇滚", "歌名叫《还有点像民谣》", "副歌还有点像民谣", "主题是还有点像民谣"] {
            check(!MusicInstruction(raw).text.contains("不要民谣"))
        }
        let custom = pending.adjustFlash("还有点像民谣，副歌加小提琴")
        check(Piece(id: 2, direction: custom, viaFlash: true).flashPrompt().planCaption == nil)
        print("PASS 168 local drum corrections, 30 genre feedback checks, mixed singers, sections and literal boundaries.")
    }

    private static func drumControls() {
        let piano = Direction().adjustFlash("钢琴多一点，纯音乐，88 BPM，D 大调，4/4 拍，36 秒")
        let modes: [(String, Direction.DrumPart, String)] = [
            ("突出鼓点", .clear, "Prominent acoustic drum kit"),
            ("鼓点轻一点，别抢拍", .soft, "Very soft brushed drums"),
            ("鼓点清楚但别抢拍", .steady, "Clear, steady acoustic drums"),
            ("不要鼓点", .off, "No drums or percussion")
        ]
        for (previous, _, _) in modes {
            let before = piano.adjustFlash(previous)
            for (text, intent, line) in modes {
                let current = before.adjustFlash(text)
                check(current.drumPart == intent)
                for i in [0, 3, 9] {
                    let item = Piece(id: i, direction: current, viaFlash: true)
                    let plan = item.flashPrompt()
                    check(plan.bpm == 88 && plan.duration == 36 && plan.lyrics.isEmpty)
                    check(plan.caption.contains(line) && plan.planCaption?.contains(line) == true)
                    check(plan.planCaption?.contains("音乐要求") == false)
                    check(plan.planCaption?.contains("acoustic piano") == true)
                    check(plan.planCaption?.hasPrefix("Instrumental piano music.") == true)
                    check(plan.planCaption?.contains("humming") == false)
                    check(plan.bpm == before.bpm && current.renderedKey == piano.renderedKey)
                    check(plan.seed == Piece(id: i, direction: before, viaFlash: true).flashPrompt().seed)
                    let tags = MusicTrait.fromPiece(item, submitted: plan)
                    check(tags.intersection([.drums, .restrainedRhythm]) == intent.traits)
                    check(item.flashPrompt(localVocalPlan: false).planCaption == nil)
                }
            }
        }
        for (line, intent, _) in modes {
            let song = piano.adjustFlash(line)
            check(song.adjustFlash("今晚只要英文女声").drumPart == intent)
            for clause in ["主题是雨后", "爵士风格", "副歌才加鼓", "加入长笛"] {
                let edited = song.adjustFlash(clause)
                check(Piece(id: 0, direction: edited, viaFlash: true).flashPrompt().planCaption == nil)
            }
        }
        check(Direction().adjustFlash("钢琴主奏鼓点轻一点纯音乐").drumPart == .soft)
        check(Direction().adjustFlash("钢琴多一点突出鼓点纯音乐").drumPart == .clear)
        check(piano.adjustFlash("鼓点不要抢拍").drumPart == nil)
        check(piano.adjustFlash("突出鼓点").adjustFlash("鼓点不要抢拍").drumPart == .steady)
        check(piano.adjustFlash("不要鼓点").adjustFlash("别抢拍").drumPart == .off)
        check(piano.adjustFlash("歌名叫《突出鼓点，纯音乐》").drumPart == nil)
        let scoped = piano.adjustFlash("主歌不要鼓点，副歌加入鼓点")
        check(scoped.drumPart == nil && scoped.hasSectionDrums)
        check(!MusicTrait.fromPiece(Piece(id: 0, direction: scoped, viaFlash: true)).contains(.drums))
        print("PASS local percussion plans, independent levels, dictation, role, voice and section boundaries.")
    }

    private static func vocalForm() {
        func render(_ direction: Direction) -> Piece.FlashPrompt {
            Piece(id: 6, direction: direction, viaFlash: true).flashPrompt()
        }
        let tail = "\n[Outro - Instrumental]"
        for language in ["英语", "普通话", "粤语"] {
            for duration in [10, 19, 20, 36, 52, 81, 82, 90] {
                let base = Direction().adjustFlash("\(language)女声，80 BPM，4/4拍，D大调，\(duration)秒")
                let original = render(base)
                let count = duration < 20 ? 0 : duration < 52 ? 1 : duration < 82 ? 2 : 3
                check(original.lyrics.components(separatedBy: "[Chorus]").count == count + 1)
                let single = base.adjustFlash("不要重复歌词")
                let once = render(single)
                check(single.request == base.request && single.ace == base.ace)
                check(once.lyrics.components(separatedBy: "[Chorus]").count == 2 && once.lyrics.hasSuffix(tail))
                check(!once.caption.contains("refrain played twice") && once.language == original.language)
                check(once.bpm == original.bpm && once.duration == duration && once.seed == original.seed)
                check(once.lyrics.contains("[Bridge]") == (duration >= 82))
                for line in original.lyrics.split(separator: "\n") where !line.hasPrefix("[") {
                    check(once.lyrics.split(separator: "\n").contains(line))
                }
                let doubled = single.adjustFlash("副歌唱两遍")
                check(render(doubled).lyrics.components(separatedBy: "[Chorus]").count == 3)
                check(!render(doubled).lyrics.hasSuffix(tail))
                check(render(doubled.adjustFlash("恢复默认副歌次数")).lyrics == original.lyrics)
                check(render(base.adjustFlash("唱完用乐器收尾")).lyrics == original.lyrics + tail)
            }
        }
        let base = Direction().adjustFlash("英文女声，57秒")
        let original = render(base).lyrics
        let once = base.adjustFlash("副歌只唱一次")
        for text in ["只唱一遍唱完留给乐器", "歌词只唱一次", "sing the lyrics only once", "don't repeat the chorus"] {
            check(render(base.adjustFlash(text)).lyrics == render(once).lyrics)
        }
        check(render(base.adjustFlash("不要重复歌词，但是副歌唱两遍")).lyrics == original)
        check(render(base.adjustFlash("唱完用钢琴收尾")).lyrics == original + "\n[Outro - Instrumental, Piano]")
        check(render(once.adjustFlash("不要尾奏")).lyrics + tail == render(once).lyrics)
        check(render(base.adjustFlash("少重复")).lyrics == original)
        check(base.adjustFlash("唱完留十秒纯音乐") == base)
        check(!Direction.hasTimedOutro(in: "歌名叫《唱完留十秒纯音乐》"))
        check(base.adjustFlash("歌词是“副歌只唱一次”").vocalForm == .init())
        check(render(base.adjustFlash("只唱副歌")).lyrics.contains("[Verse - Instrumental]"))
        check(render(Direction().adjustFlash("纯音乐，不要重复歌词")).lyrics.isEmpty)
        let custom = "[Chorus]\none\n[Chorus]\ntwo\n[Chorus]\none\n[Outro - Male Vocal]\nthree"
        check(once.vocalForm.applying(to: custom) == "[Chorus]\none\n[Chorus]\ntwo\n[Outro - Male Vocal]\nthree")
        print("PASS chorus count, short phrases, bridge, instrumental outro, no repeated text and quoted titles.")
    }

    private static func vocalBacking() {
        let beds: [Set<InstrumentPart>] = [
            [], [.guitar], [.piano], [.piano, .bass], [], [.cello, .guitar], [.piano], [.guitar, .bass], [.strings]
        ]
        let prohibited: Set<MusicTrait> = [.piano, .sparsePiano, .guitar, .strings, .bass, .drums]
        for text in ["女声演唱", "男声", "加入人声", "这次换成女声"] {
            for i in 0..<18 {
                let song = Piece(id: i, direction: Direction().adjustFlash(text), viaFlash: true)
                let local = song.flashPrompt()
                let compatible = song.flashPrompt(localVocalPlan: false)
                check(local.planCaption != nil && local.plannedBacking == beds[i % beds.count])
                check(compatible.planCaption == nil && compatible.plannedBacking.isEmpty)
                check(MusicTrait.fromPiece(song, submitted: local).isDisjoint(with: prohibited))
            }
        }
        for text in ["女声，不要吉他", "钢琴主奏，吉他伴奏", "女声唱海边", "女声，钢琴少一点",
                     "主歌女声，副歌男声", "纯音乐"] {
            let plan = Piece(id: 2, direction: Direction().adjustFlash(text), viaFlash: true).flashPrompt()
            check(plan.plannedBacking.isEmpty)
        }
        // The automatic singing slot must have exactly one arrangement.
        let short = Piece(id: 3, direction: Direction().adjustFlash("不要前奏"), viaFlash: true)
        let local = short.flashPrompt()
        check(local.planCaption?.contains("soft electric piano") == true)
        check(!local.caption.contains("Chamber pop") && local.planCaption?.contains("Chamber pop") == false)
        check(short.flashPrompt(localVocalPlan: false).caption.contains("Chamber pop"))
        print("PASS 72 vocal plans, alternate backend, one accompaniment per opening and no implicit instrument votes.")
    }

    private static func roleEdits() {
        let pair = Direction().adjustFlash("吉他主奏，钢琴伴奏，72 BPM，3/4，D小调，57秒，纯音乐")
        func caption(_ value: Direction) -> String {
            let plan = Piece(id: 3, direction: value, viaFlash: true).flashPrompt()
            check(plan.lyrics.isEmpty && plan.bpm == 72 && plan.duration == 57)
            check(value.meter == "3/4" && value.keyscale == "D minor")
            return plan.caption
        }
        let soft = pair.adjustFlash("保留主旋律，伴奏再轻些")
        check(soft.backingLevel == .soft && soft.request == pair.request && soft.requiresExactMatch)
        check(soft == pair.adjustFlash("keep the tempo, softer accompaniment"))
        check(caption(soft).contains("single soft, low chord"))
        check(soft.adjustFlash("别把伴奏变响") == soft)
        let strong = soft.adjustFlash("让伴奏更明显")
        check(strong.backingLevel == .firm && caption(strong).contains("fuller, distinctly audible"))
        check(strong.adjustFlash("伴奏恢复正常") == pair)
        check(strong.adjustFlash("keep the main melody, turn the backing down") == soft)
        let lead = soft.adjustFlash("主旋律更突出")
        check(lead.leadLevel == .firm && lead.backingLevel == .soft && caption(lead).contains("to the foreground"))
        let flipped = lead.adjustFlash("主次互换")
        check(flipped.request.contains("钢琴主奏，吉他伴奏") && caption(flipped).contains("hushed acoustic guitar"))
        let solo = soft.adjustFlash("只留主奏")
        check(solo.backingLevel == nil && !solo.request.contains("钢琴") && !caption(solo).contains("Acoustic piano accompanies"))
        check(soft.adjustFlash("不要钢琴").backingLevel == nil)
        check(lead.adjustFlash("不要吉他").leadLevel == nil)
        check(lead.adjustFlash("不要鼓").backingLevel == .soft)
        check(pair.adjustFlash("副歌伴奏轻一点").backingLevel == nil)
        check(pair.adjustFlash("这首挺好，再慢一点").bpm == 66)
        check(pair.adjustFlash("a little slower").bpm == 66 && pair.adjustFlash("a little faster").bpm == 78)
        for subject in ["主题是伴奏再轻些", "theme is softer backing", "歌名叫钢琴主奏", "title is 120 BPM"] {
            let named = pair.adjustFlash(subject)
            check(named.backingLevel == nil && named.bpm == 72 && named.request.contains(subject))
            check(named.request.contains("吉他主奏，钢琴伴奏"))
            check(MusicTrait.fromNote(subject).isEmpty && Direction.currentEdit(subject) == nil)
        }
        check(Direction.currentEdit("不像这首一样，快一点") == nil)
        check(Direction.currentEdit("我不喜欢这首") == nil)
        let duo = Direction().adjustFlash("吉他主奏，钢琴伴奏，72 BPM")
        func testPlan(_ d: Direction) -> Piece.FlashPrompt {
            Piece(id: 3, direction: d, viaFlash: true).flashPrompt()
        }
        let plainPlan = testPlan(duo)
        check(plainPlan.planCaption?.contains("from the opening bar") == true)
        check(plainPlan.planCaption?.contains("音乐要求") == false)
        // Same palettes and order as the local listening trial. The server
        // previously replaced the trumpet, then inverted piano and cello.
        let profile = Direction().adjustFlash("纯音乐，主旋律清晰")
        let palettes = (0..<13).map { Piece(id: $0, direction: Direction(), viaFlash: true, personalization: profile).flashPrompt() }
        check(Set(palettes.compactMap(\.planCaption)).count == 13)
        check(palettes.allSatisfy { $0.useScore && $0.lyrics.isEmpty && $0.planCaption?.contains("音乐要求") == false })
        check(palettes[12].planCaption?.contains("Muted trumpet") == true)
        check(palettes[0].planCaption?.contains("piano leads over a single sustained cello") == true)
        for clause in ["主题是海边", "爵士", "不要鼓", "副歌只留钢琴", "用手风琴", "民谣风格", "让海浪声渐弱"] {
            check(testPlan(profile.adjustFlash(clause)).planCaption == nil)
        }
        for s in ["吉他轻一点", "让吉他声音小一点，保持主奏", "quieter guitar", "softer guitar"] {
            let d = duo.adjustFlash(s)
            let p = testPlan(d)
            check(d.leadLevel == .soft && p.bpm == 72 && p.lyrics.isEmpty)
            check(p.planCaption?.contains("lead melody gently") == true && MusicTrait.fromPiece(Piece(id: 3, direction: d, viaFlash: true)).contains(.guitar))
            check(d.adjustFlash("主次互换").request.contains("钢琴主奏，吉他伴奏"))
        }
        for s in ["加强钢琴伴奏", "我听不到钢琴", "钢琴伴奏太轻了", "钢琴听不清"] {
            let p = testPlan(duo.adjustFlash("伴奏轻一点").adjustFlash(s))
            check(p.planCaption?.contains("fuller, distinctly") == true && p.lyrics.isEmpty && p.bpm == 72)
            check(!p.caption.contains("single soft, low"))
        }
        for s in ["钢琴再柔和一点", "softer piano", "钢琴别抢主旋律", "别让钢琴盖过吉他"] {
            let p = testPlan(duo.adjustFlash(s))
            check(p.planCaption?.contains("single soft, low") == true && p.bpm == 72 && p.lyrics.isEmpty)
            check(!MusicTrait.preferences(MusicInstruction(s)).traits.contains(.noPiano))
        }
        // "别让钢琴太响" limits volume, not the presence of piano. Keep
        // the current player, whether leading or accompanying, across turns.
        let keyboard = Direction().adjustFlash("钢琴主奏，吉他伴奏，72 BPM，纯音乐")
        for text in ["别让钢琴太响", "不要让钢琴太突出", "钢琴别那么大声", "别把钢琴调得太大"] {
            let softer = keyboard.adjustFlash(text)
            check(softer.pianoTouch == .soft && softer.piano == .more && softer.request == keyboard.request)
            check(testPlan(softer).caption.contains("soft touch") && testPlan(softer).bpm == 72)
            check(duo.adjustFlash(text) == duo.adjustFlash("钢琴轻一点"))
            check(!MusicTrait.preferences(MusicInstruction(text)).traits.contains(.noPiano))
        }
        let quietLead = keyboard.adjustFlash("别让钢琴太响")
        let audible = quietLead.adjustFlash("别让钢琴太小声")
        check(audible.pianoTouch == .firm && testPlan(audible).caption.contains("firmer touch"))
        check(quietLead.adjustFlash("别把钢琴调小") == quietLead)
        check(audible.adjustFlash("不要钢琴").piano == .off)
        check(Direction().adjustFlash("别让钢琴太响").piano == .less)
        check(MusicTrait.preferences(MusicInstruction("记住别让钢琴太响")).traits == [.sparsePiano])
        for text in ["吉他别太突出", "不要让吉他太响", "别让吉他的音量太大", "不要太多吉他"] {
            check(audible.adjustFlash(text) == audible.adjustFlash("吉他轻一点"))
            check(MusicTrait.preferences(MusicInstruction(text)).traits.isEmpty)
        }
        let crowded = keyboard.adjustFlash("再加小提琴伴奏")
        check(crowded.adjustFlash("吉他别太突出") == crowded)
        check(keyboard.adjustFlash("歌名叫《别让钢琴太响》").pianoTouch == nil)
        check(keyboard.adjustFlash("副歌吉他别太突出").backingLevel == nil)
        let singing = Direction().adjustFlash("男声唱英文歌，72 BPM")
        check(singing.adjustFlash("别让人声太响") == singing.adjustFlash("人声轻一点"))
        check(singing.adjustFlash("别让人声太小声") == singing.adjustFlash("人声更突出"))
        // Leave the beat alone when a single player is rushing. The cue
        // must reach the actual ACE plan and remain independent of volume.
        let spaced = quietLead.adjustFlash("别让钢琴太快")
        let phrase = testPlan(spaced)
        check(spaced.request.hasPrefix(keyboard.request) && spaced.pianoTouch == .soft && phrase.bpm == 72)
        check((phrase.planCaption ?? phrase.caption).contains("钢琴乐句舒展留白"))
        check(!phrase.caption.contains("no piano") && phrase.lyrics.isEmpty)
        check(MusicTrait.preferences(MusicInstruction("别让钢琴太快")).traits.isEmpty)
        check(Direction.onlyRoleEdits("别让钢琴太快"))
        let corrected = spaced.adjustFlash("主奏别太慢")
        check(corrected.bpm == 72 && corrected.request.contains("紧凑连贯") && !corrected.request.contains("舒展留白"))
        check(spaced.adjustFlash("不要钢琴").request == quietLead.adjustFlash("不要钢琴").request)
        check(quietLead.adjustFlash("小提琴别太快") == quietLead)
        for text in ["别唱太快", "别让人声太慢", "男声别唱得太快"] {
            let voice = testPlan(singing.adjustFlash(text))
            check(voice.bpm == 72 && voice.language == "en" && !voice.lyrics.isEmpty)
            check((voice.planCaption ?? voice.caption).contains("咬字"))
            check(MusicTrait.preferences(MusicInstruction(text)).traits.isEmpty)
        }
        check(keyboard.adjustFlash("全曲别太快").feel == .calm)
        check(keyboard.adjustFlash("整首不要太慢").feel == .brisk)
        let moved = duo.adjustFlash("钢琴主奏更清晰")
        check(moved.request.contains("钢琴主奏，吉他伴奏") && moved.leadLevel == .firm)
        check(testPlan(moved).planCaption == nil && testPlan(moved).lyrics.isEmpty)
        for text in ["主题是海边", "换成中文女声", "副歌加鼓", "爵士", "加入小提琴", "主次互换", "不要钢琴", "只听钢琴"] {
            check(testPlan(duo.adjustFlash(text)).planCaption == nil)
        }
        var blocked = duo
        blocked.excluded.tempos = [66]
        let step = blocked.adjustFlash("再慢一点")
        check(step.bpm == 65 && step.targetBPM == step.bpm && step.label.contains("65 BPM"))
        print("PASS bilingual role dynamics, independent foreground and backing, solo, reversal, no speed drift and literal subjects.")
    }

    private static func singingTechnique() {
        let singer = Direction().adjustFlash("爵士，英文女声，96 BPM，3/4拍，G大调，24秒")
        let pure = singer.adjustFlash("纯音乐")
        for text in ["只要哼唱，不要歌词", "Humming only, no lyrics", "只改下一首，女声哼唱，之后照旧"] {
            let hum = singer.adjustFlash(text)
            let piece = Piece(id: 3, direction: hum, viaFlash: true)
            let prompt = piece.flashPrompt()
            check(hum.isHumming && hum.sessionOnly && hum.requiresExactMatch)
            check(prompt.singleSinger == .femaleVoice && prompt.language == nil)
            check(prompt.caption.contains("Closed-mouth humming") && !prompt.caption.contains("No humming"))
            let lines = prompt.lyrics.split(separator: "\n")
            check(lines.count > 1 && lines.first == "[Verse]")
            check(lines.dropFirst().allSatisfy { $0.split(separator: " ").allSatisfy { $0 == "Mmm" } })
            check(prompt.lyricSheet(for: piece) == nil && prompt.bpm == 96 && prompt.duration == 24)
            let slower = hum.adjustFlash("慢一点")
            check(slower.isHumming)
            let back = Piece(id: 3, direction: slower.adjustFlash("恢复正常唱"), viaFlash: true).flashPrompt()
            check(back.language == "en" && back.singleSinger == .femaleVoice && back.caption.contains("No humming"))
            check(!back.lyrics.isEmpty && !back.lyrics.contains("Mmm"))
            check(Piece(id: 3, direction: hum.adjustFlash("纯音乐"), viaFlash: true).flashPrompt().lyrics.isEmpty)
        }
        check(Piece(id: 3, direction: pure.adjustFlash("别哼唱"), viaFlash: true).flashPrompt().lyrics.isEmpty)
        check(!pure.adjustFlash("歌名叫《女声哼唱》").isHumming)
        let man = singer.adjustFlash("换男声")
        for correction in ["我没说不要女声，只是别哼", "I didn't say no female vocals, just no humming"] {
            for prior in [pure, singer, man] {
                let next = prior.adjustFlash(correction)
                let prompt = Piece(id: 3, direction: next, viaFlash: true).flashPrompt()
                check(!next.isHumming && next.sessionOnly)
                check(prior == pure ? prompt.lyrics.isEmpty :
                      prompt.singleSinger == (prior == man ? .maleVoice : .femaleVoice) && prompt.language == "en")
            }
        }
        for invalid in ["副歌只要哼唱，主歌正常唱", "这里有人在哼吗", "记住我喜欢哼唱"] {
            check(MusicInstruction.clarification(invalid) != nil)
        }
        print("PASS temporary humming, singer and language restoration, quoting and clarification.")
    }

    private static func spokenCorrections() {
        func prompt(_ value: Direction, _ id: Int = 3) -> Piece.FlashPrompt {
            Piece(id: id, direction: value, viaFlash: true).flashPrompt()
        }
        let english = Direction().adjustFlash("男声来唱一首英文歌")
        check(english.vocalLanguage == .english && !english.request.contains("主题"))
        check(prompt(english).caption.hasPrefix("Soft intimate male vocal in English"))
        let chinese = english.adjustFlash("换女声唱中文")
        check(chinese.vocalLanguage == .mandarin && prompt(chinese).language == "zh")
        check(prompt(chinese).caption.hasPrefix("Soft intimate female vocal in Mandarin"))
        check(Direction().adjustFlash("女声演唱粤语").vocalLanguage == .cantonese)
        for omission in ["不要唱英文歌", "别唱英语了", "不唱英文"] {
            let revised = english.adjustFlash(omission)
            check(revised.excluded.languages == [.english] && revised.vocalLanguage == nil)
            check(prompt(revised).caption.hasPrefix("Soft intimate male vocal in Mandarin"))
            check(revised.adjustFlash("男声唱英文歌").excluded.languages.isEmpty)
        }
        let subject = Direction().adjustFlash("女声唱关于英文课的歌")
        check(subject.request.contains("主题是英文课的歌") && subject.vocalLanguage == nil)

        let quiet = english.adjustFlash("人声别太大")
        check(quiet == english.adjustFlash("人声再小一点") && quiet == english.adjustFlash("quieter vocals"))
        check(quiet.adjustFlash("人声恢复正常") == english)
        let loud = quiet.adjustFlash("把人声音量调高")
        for id in [0, 3, 7] {
            let soft = prompt(quiet, id), firm = prompt(loud, id)
            check(soft.caption.hasPrefix("Soft intimate male vocal in English") && soft.caption.contains("vocal low in the mix"))
            check(firm.caption.hasPrefix("Soft intimate male vocal in English") && firm.caption.contains("vocal forward"))
            check(!firm.caption.contains("vocal low") && soft.lyrics == firm.lyrics && soft.bpm == firm.bpm)
        }
        let silent = quiet.adjustFlash("不要人声")
        check(prompt(silent).lyrics.isEmpty && !silent.request.contains("人声轻一点"))
        check(silent.adjustFlash("人声小点") == silent)
        check(english.adjustFlash("别把人声拿掉") == english)
        for report in ["说好了纯音乐，怎么还有人声", "不是说好纯音乐了吗？怎么还有人在唱歌呀？",
                       "我说，呃，纯音乐，怎么还在唱", "说好的纯音乐……怎么又有人唱了"] {
            let correction = english.adjustFlash(report)
            check(correction.sessionOnly && prompt(correction).lyrics.isEmpty)
            check(!prompt(correction).caption.contains("怎么"))
            check(MusicInstruction.recordingTurn(report)?.rule == .quality)
        }
        check(MusicInstruction.recordingTurn("刚才那首有人声")?.rule == .previousQuality)
        check(MusicInstruction.recordingTurn("这首还有人在唱歌，只改下一首，纯音乐，之后照旧")?
            .adjustment == "只改下一首，纯音乐，之后照旧")
        check(MusicInstruction.recordingTurn("前奏怎么还有人声") == nil)
        check(MusicInstruction.recordingTurn("歌词里有一句“说好纯音乐，怎么还有人声”") == nil)
        for correction in ["我说的是女声，怎么还有男声", "说好是女声，怎么又变成纯音乐了"] {
            check(prompt(english.adjustFlash(correction)).caption.contains("female vocal"))
        }
        var repair = Direction().adjustFlash("硬摇滚，纯音乐，132 BPM，4/4拍，E小调，24秒")
        repair.instrumentalRepair = 1
        check(prompt(repair).planCaption?.contains("Electric guitars play every melodic phrase") == true)
        check(repair.adjustFlash("再快一点").instrumentalRepair == 1)
        check(repair.adjustFlash("恢复女声").instrumentalRepair == nil)
        print("PASS unintended vocals, explicit singer corrections, temporary plan and recovery.")

        let duo = Direction().adjustFlash("钢琴主奏，吉他伴奏，72 BPM")
        for keep in ["不要去掉钢琴", "别把钢琴拿掉", "不要去掉吉他"] {
            check(duo.adjustFlash(keep) == duo)
        }
        check(duo.adjustFlash("不要加钢琴").piano == .off)
        let bowed = duo.adjustFlash("伴奏换成小提琴")
        check(bowed.request == "钢琴主奏，小提琴伴奏" && bowed.bpm == 72 && bowed.piano == .more)
        for edit in ["伴奏用小提琴", "换小提琴伴奏", "把吉他伴奏换成小提琴"] {
            check(duo.adjustFlash(edit) == bowed)
        }
        check(prompt(bowed).caption.contains("violin accompanies") && !prompt(bowed).caption.contains("guitar"))
        check(bowed.adjustFlash("小提琴轻一点").backingLevel == .soft)
        check(duo.adjustFlash("再加小提琴伴奏").request.contains("吉他伴奏"))
        check(duo.adjustFlash("副歌伴奏换成小提琴").request.contains("吉他伴奏"))
        let cello = duo.adjustFlash("主次互换").adjustFlash("换成大提琴伴奏")
        check(cello.request == "吉他主奏，大提琴伴奏" && cello.piano == nil)
        check(prompt(cello).caption.contains("cello accompanies") && !prompt(cello).caption.contains("piano"))
        print("PASS sung languages, local vocal levels, retained instruments and explicit accompaniment replacements.")
    }

    private static func scopedSingerEdits() {
        func song(_ d: Direction) -> Piece.FlashPrompt {
            Piece(id: 3, direction: d, viaFlash: true).flashPrompt()
        }
        let source = Direction().adjustFlash("爵士，英文，女声，96 BPM，3/4拍，G大调，24秒")
        let verse = "[Verse - Female Vocal, English]"
        let chorus = "[Chorus - Male Vocal, English]"
        for words in ["只在副歌换个男的唱", "副歌换个男的唱", "只改副歌，换个男的唱",
                      "换个男的唱，只改副歌", "仅副歌改成男声", "副歌女声先不要", "副歌别让女生唱",
                      "主歌女声副歌换个男生来唱", "只改下一首，只在副歌换个男的唱", "只在副歌用男声"] {
            let d = source.adjustFlash(words)
            let p = song(d)
            check(p.lyrics.hasPrefix(verse) && p.lyrics.contains(chorus))
            check(p.caption.contains("Verse sung by the female lead in English") &&
                  p.caption.contains("Chorus sung by the male lead in English"))
            check(p.planCaption == nil && p.language == "en" && p.singleSinger == nil)
            check(p.duration == 24 && p.bpm == 96 && d.renderedKey == "G major" && d.timesignature == 3)
            check(d.sessionOnly)
        }
        let split = source.adjustFlash("只在副歌换个男的唱")
        let local = song(split.adjustFlash("副歌改成粤语"))
        check(local.language == nil && local.lyrics.hasPrefix(verse))
        check(local.lyrics.contains("[Chorus - Male Vocal, Cantonese Chinese]"))
        check(song(source.adjustFlash("副歌改成粤语").adjustFlash("只在副歌换个男的唱")).lyrics == local.lyrics)
        let fromMixed = Direction().adjustFlash("主歌普通话女声和钢琴，副歌英文女声和吉他")
        let mixed = song(fromMixed.adjustFlash("只在副歌换个男的唱"))
        check(mixed.lyrics.hasPrefix("[Verse - Female Vocal, Mandarin Chinese, Piano]"))
        check(mixed.lyrics.contains("[Chorus - Male Vocal, English, Guitar]"))
        let reversed = song(split.adjustFlash("再换回女声"))
        check(reversed.lyrics.hasPrefix(verse) && reversed.lyrics.contains("[Chorus - Female Vocal, English]"))
        let together = song(source.adjustFlash("主歌和副歌都换个男的唱"))
        check(together.lyrics.contains("[Verse - Male Vocal, English]") && together.lyrics.contains(chorus))
        check(!together.caption.contains("女声"))
        let alone = song(source.adjustFlash("只在副歌唱"))
        check(alone.lyrics.hasPrefix("[Verse - Instrumental]\n[Chorus - Female Vocal, English]"))
        check(song(split.adjustFlash("副歌只保留乐器")).lyrics.contains("[Chorus - Instrumental]"))
        let rock = song(split.adjustFlash("再躁一点"))
        check(rock.lyrics.hasPrefix(verse) && rock.lyrics.contains(chorus) && rock.planCaption == nil)
        check(rock.caption.contains("hard rock") && rock.caption.contains("electric guitar"))
        let noGuitar = song(split.adjustFlash("不要吉他，重金属"))
        check(!noGuitar.caption.lowercased().contains("electric guitar"))
        let localPart = song(split.adjustFlash("副歌钢琴独奏").adjustFlash("再躁一点"))
        check(!localPart.caption.lowercased().contains("electric guitar"))
        for words in ["歌名叫《只在副歌换个男的唱》", "歌词是「副歌让男生来唱」"] {
            let title = song(source.adjustFlash(words))
            check(title.singleSinger == .femaleVoice && !title.lyrics.contains(chorus))
        }
        print("PASS scoped spoken singers, global defaults, instrumental limits, section joins and band handoff.")
    }

    private static func spokenSingerEdits() {
        let original = Direction().adjustFlash("爵士，女声，英文，96 BPM，3/4 拍，G 大调，24 秒")
        func take(_ d: Direction, id: Int = 3) -> Piece.FlashPrompt {
            Piece(id: id, direction: d, viaFlash: true).flashPrompt()
        }
        for words in ["女声先不要", "先把女声换掉", "女声暂时拿掉", "女声先别唱了",
                      "别再用女声唱了", "女声就别用了", "先别让女生唱", "别再让女的唱了",
                      "换个男的唱", "换一个男生来唱", "能不能换男生唱", "让男的来唱吧",
                      "女生换成男生唱", "女声先不要了用男声", "换个男的唱速度不变"] {
            let edited = original.adjustFlash(words)
            check(MusicInstruction(words).scope == .session && edited.sessionOnly)
            check(edited.vocalLanguage == .english && edited.targetSeconds == 24 && edited.bpm == 96)
            check(edited.renderedKey == "G major" && edited.timesignature == 3)
            check(!edited.request.contains("主题是"))
            for id in [0, 4, 13] {
                let prompt = take(edited, id: id)
                check(prompt.singleSinger == .maleVoice && prompt.language == "en" && !prompt.lyrics.isEmpty)
            }
        }
        for words in ["再躁一点，换个男的唱", "再躁一点换个男的唱", "躁一点但换个男的唱",
                      "换个男的唱再躁一点", "女声先不要再躁一点", "再躁一点别用女声",
                      "再躁一点但是先别用女声"] {
            let d = original.adjustFlash(words)
            let prompt = take(d)
            check(prompt.singleSinger == .maleVoice && prompt.caption.contains("High-energy hard rock"))
            check(prompt.caption.contains("electric guitar") && prompt.bpm == 96)
            check(take(d.adjustFlash("还是换回女声")).singleSinger == .femaleVoice)
        }
        for words in ["女声小一点", "别让女声抢了吉他的风头", "女声不要盖过钢琴", "女声轻点但别换掉",
                      "女声比钢琴小一点", "女声不要比钢琴响", "唱得再轻一点"] {
            let d = original.adjustFlash(words)
            check(take(d).singleSinger == .femaleVoice && take(d).caption.contains("vocal low in the mix"))
            check(!MusicTrait.learnable(from: d.request).contains(.guitar))
        }
        for words in ["女声有点小", "女声有点听不清", "女声不要太小"] {
            let d = original.adjustFlash(words)
            check(take(d).singleSinger == .femaleVoice && take(d).caption.contains("vocal forward in the mix"))
        }
        for words in ["别把女声换掉", "我不是不要女声", "别碰女声", "不要换掉女声"] {
            check(take(original.adjustFlash(words)).singleSinger == .femaleVoice)
        }
        for words in ["歌名叫《换个男的唱，再躁一点》", "歌词是「女声先不要」", "主题是让男生唱歌",
                      "副歌换个男的唱", "主歌女声小一点", "女生宿舍的故事", "男生和女生"] {
            check(MusicInstruction(words).text == words)
        }
        check(take(Direction().adjustFlash("男声小一点"), id: 0).singleSinger == .maleVoice)
        check(take(Direction().adjustFlash("女声小一点"), id: 4).singleSinger == .femaleVoice)
        check(take(original.adjustFlash("纯音乐").adjustFlash("女声小一点")).lyrics.isEmpty)
        check(take(original.adjustFlash("女声和男声都不要")).lyrics.isEmpty)
        check(take(original.adjustFlash("女声换掉，但不要男声")).lyrics.isEmpty)
        check(take(original.adjustFlash("换个男的唱，别用男声")).singleSinger == .femaleVoice)
        print("PASS spoken singer selection, joint veto, level, scope, punctuation, topic and rock controls.")
    }

    private static func voiceChoices() {
        let plain = Direction()
        let groups: [(MusicTrait, [String])] = [
            (.femaleVoice, ["女声", "这次换成女声", "来首女声", "女声演唱", "switch to female vocals"]),
            (.maleVoice, ["改成男声", "要男声", "男声唱", "male singer"]),
            (.vocal, ["加点人声", "人声演唱", "加入人声", "vocals"]),
            (.instrumental, ["这次只听纯音乐", "换纯音乐", "不要人声", "去掉人声", "instrumental only", "no vocals"])
        ]
        for (target, texts) in groups {
            for text in texts {
                let d = plain.adjustFlash(text)
                check(d.simpleVoiceChoice == target && d.requiresExactMatch)
                for n in [0, 3, 11, 63] {
                    let piece = Piece(id: n, direction: d, viaFlash: true)
                    let prompt = piece.flashPrompt()
                    check(prompt.lyrics.isEmpty == (target == .instrumental))
                    if target != .instrumental {
                        check(prompt.planCaption?.contains("first lyric on beat one") == true)
                        check(piece.flashPrompt(localVocalPlan: false).planCaption == nil)
                    }
                    if target == .femaleVoice || target == .maleVoice {
                        check(MusicTrait.fromPiece(piece).contains(target))
                    }
                }
            }
        }
        for text in ["不要男声", "不要女声", "双人合唱", "女声清唱", "女声独唱", "女声唱英文歌", "歌名叫女声",
                     "女声，不要前奏", "男声，副歌女声", "女声小一点", "女声，72 BPM", "女声，3/4",
                     "钢琴伴奏，女声", "女声，不要鼓", "只听纯音乐，吉他主奏", "30秒纯音乐", "女声，主题是海边"] {
            check(plain.adjustFlash(text).simpleVoiceChoice == nil)
        }
        let changed = plain.adjustFlash("这次换成女声").adjustFlash("改成男声")
        check(changed.simpleVoiceChoice == .maleVoice && changed.sessionOnly)
        check(plain.adjustFlash("女声，78 BPM").adjustFlash("换成男声").simpleVoiceChoice == nil)
        for (veto, allowed, replacement) in [("不要男声", "female", "男声"), ("不要女声", "male", "女声")] {
            let d = plain.adjustFlash(veto).adjustFlash("这次加入人声")
            check(d.request.contains(veto))
            for id in 0..<12 {
                let song = Piece(id: id, direction: d, viaFlash: true).flashPrompt()
                check(!song.lyrics.isEmpty && song.caption.hasPrefix("Soft intimate " + allowed + " vocal"))
            }
            let explicit = d.adjustFlash("换成" + replacement)
            check(!explicit.request.contains(veto))
            check(explicit.simpleVoiceChoice == (replacement == "男声" ? .maleVoice : .femaleVoice))
        }
        print("PASS voice-only requests match the actual singing plan and preserve strict controls and topic boundaries")
    }

    private static func vocalEntrances() {
        let plain = Direction()
        func piece(_ d: Direction, id: Int = 63) -> Piece {
            Piece(id: id, direction: d, viaFlash: true)
        }
        for voice in ["女声", "男声", "人声演唱", "女声唱英文歌", "男声唱粤语"] {
            let d = plain.adjustFlash(voice + "，主旋律清晰")
            for (seconds,count) in [(12,2),(24,4),(40,6),(51,6),(52,8),(58,8),(90,12)] {
                var edit = d
                edit.targetSeconds = seconds
                let song = piece(edit)
                let v = song.flashPrompt()
                let lines = v.lyrics.split(separator: "\n").filter { !$0.hasPrefix("[") }
                check(v.duration == seconds && lines.count == count)
                check(v.lyrics.hasPrefix("[Verse]\n") && v == song.flashPrompt())
                if count >= 8 {
                    check(lines[0] != lines[4] && lines[1] != lines[5])
                    check(lines[2] == lines[6] && lines[3] == lines[7])
                }
                let other = song.flashPrompt(localVocalPlan: false)
                check(other.planCaption == nil && other.lyrics.split(separator: "\n").count == 6)
                check(other.seed == v.seed && other.bpm == v.bpm && other.duration == v.duration)
            }
        }
        let known = plain.adjustFlash("女声演唱，主旋律清晰")
        let plans = (0..<30).map { piece(known, id: $0).flashPrompt() }
        check(Set(plans.map(\.lyrics)).count == 30)
        check(plans.allSatisfy { $0.planCaption?.contains("first lyric on beat one") == true &&
            $0.planCaption?.contains("female vocal in Mandarin Chinese") == true &&
            $0.planCaption?.contains("hummable") == true && $0.planCaption?.contains("音乐要求") == false })
        for unhandled in ["前奏不要人声", "保留前奏", "主歌纯音乐", "只在副歌唱", "爵士",
                          "不要鼓", "手风琴伴奏", "主题是海边", "尾奏留给大提琴", "歌名叫《不要前奏》"] {
            check(piece(known.adjustFlash(unhandled)).flashPrompt().planCaption == nil)
        }
        let when = piece(plain.adjustFlash("只在副歌唱，不要前奏")).flashPrompt()
        check(when.lyrics.hasPrefix("[Verse - Instrumental]") && !when.caption.contains("Sing the opening"))
        let intro = piece(known.adjustFlash("前奏钢琴，保留前奏")).flashPrompt()
        check(intro.lyrics.hasPrefix("[Intro - Instrumental, Piano]"))
        let nodrum = piece(known.adjustFlash("不要鼓，开头就唱")).flashPrompt()
        check(nodrum.caption.contains("不要鼓") && nodrum.caption.contains("Sing the opening"))
        let solo = piece(plain.adjustFlash("纯音乐，不要前奏")).flashPrompt()
        check(solo.lyrics.isEmpty && !solo.caption.contains("Sing the opening"))
        print("PASS timed original lyrics, local first-line plan eligibility, artist, instrumental and section overrides.")
    }

    private static func themeBoundaries() {
        let home = Direction().adjustFlash("女声唱海边")
        let list = home.adjustFlash("不要生日和群山、火车与毕业")
        let school = list.adjustFlash("唱校园")
        check(school.request.contains("校园") && !school.request.contains("毕业"))
        for veto in ["生日", "群山", "火车"] { check(school.request.contains(veto)) }
        let sea = ["沙滩", "白帆", "拖鞋"]
        let cases: [(Direction, [String], [String])] = [
            (list, sea, ["群山","生日","车票","放学铃"]),
            (school, ["放学铃"], ["群山","生日","车票","海浪","沙滩"]),
            (home.adjustFlash("不要山谷和火车").adjustFlash("不要离别"), sea, ["群山","山谷","再见","过站"]),
            (Direction().adjustFlash("英文女声唱太空旅行，不要火车和故乡"), ["spaceship"], ["train","home"]),
            (Direction().adjustFlash("English female vocals, ocean, no trains or mountains or home"), ["beach","ocean","surf"], ["train","mountain","home"]),
            (Direction().adjustFlash("粤语女声唱毕业，不要城市或海边"), ["放学","课室","操场"], ["街","海"]),
            (Direction().adjustFlash("女声，主题是北方的雪，不要早晨"), ["雪","冬日"], ["清晨","天亮"]),
            (Direction().adjustFlash("女声，不要雨天、海边、生日与雪夜"), [], ["雨","生日","雪","冬日","海","白帆","岸边","潮汐"])
        ]
        for (var cue, required, omitted) in cases {
            var choruses = Set<String>()
            for id in 0..<66 {
                cue.targetSeconds = id % 2 == 0 ? 57 : 90
                let piece = Piece(id: id, direction: cue, viaFlash: true)
                let words = piece.flashPrompt().lyrics
                let output = (piece.title + "\n" + words).lowercased()
                check(!words.isEmpty && (required.isEmpty || required.contains(where: words.contains)))
                check(!omitted.contains(where: output.contains))
                let parts = words.components(separatedBy: "[Chorus]\n")
                check(parts.count == (cue.targetSeconds == 57 ? 3 : 4))
                let hooks = parts.dropFirst().map { $0.components(separatedBy: "\n[").first! }
                check(Set(hooks).count == 1)
                choruses.insert(hooks[0])
            }
            check(choruses.count >= 15)
        }
        let short = home.adjustFlash("18秒")
        let snippets = (0..<39).map { Piece(id: $0, direction: short, viaFlash: true).flashPrompt().lyrics }
        check(Set(snippets).count == 39)
        let title = Direction().adjustFlash("女声，歌名叫不要生日和毕业")
        check(title.request.contains("歌名叫不要生日和毕业"))
        check(Piece.themeID(in: "生日出发") == Piece.themeID(in: "生日"))
        print("PASS vetoes across verse, reply, refrain and title, grouped edits, re-allow, winter and short themed variations")
    }

    private static func singleTrackEdits() {
        let scheduled: [(String, String, String?)] = [
            ("平时我爱听女声，这首只要乐器", "纯音乐", nil),
            ("平时我爱听女声这首只想听男声", "男声", nil),
            ("这首只要乐器", "纯音乐", nil),
            ("先听一首纯音乐，之后女声照旧", "纯音乐", "女声"),
            ("先听一首纯音乐，钢琴主奏，80 BPM，之后女声照旧", "纯音乐，钢琴主奏，80 BPM", "女声"),
            ("先听一首男声之后女声照旧", "男声", "女声"),
            ("先听一首女声，之后不要女声", "女声", "不要女声"),
            ("先听一首重金属，之后民谣照旧", "重金属", "民谣"),
            ("只改下一首，纯音乐，之后恢复女声", "纯音乐", "女声"),
            ("One instrumental track, then back to female vocals", "纯音乐", "女声"),
            ("I usually like female vocals, just instruments for this song", "纯音乐", nil)
        ]
        for (raw, first, after) in scheduled {
            let turn = MusicInstruction(raw)
            check(turn.scope == .session && !turn.specifiesSession && turn.mixed == nil)
            check(turn.text == first && MusicInstruction.singleTrack(raw) == first && turn.afterSingle == after)
            let input = Direction().adjustFlash("英文男声，爵士，96 BPM，3/4拍，G大调，36秒")
            let target = input.adjustFlash(raw)
            let prompt = Piece(id: 1, direction: target, viaFlash: true).flashPrompt()
            check(!prompt.caption.contains("照旧") && !prompt.caption.contains("平时"))
            if first.hasPrefix("纯音乐") {
                check(prompt.lyrics.isEmpty && target.vocalLanguage == nil && prompt.duration == 36)
                check(prompt.bpm == (first.contains("80 BPM") ? 80 : 96))
            }
        }
        let subject = "主题是我平时喜欢民谣，今晚想听重金属"
        let result = Direction().adjustFlash("女声，爵士").adjustFlash(subject)
        check(!MusicTrait.learnable(from: result.request).contains(.metal))
        check(MusicTrait.learnable(from: Direction().adjustFlash("主题是星夜，今晚想听重金属").request).contains(.metal))
        print("PASS one-song choices, spoken contrasts, named follow-up, scoped controls and literal subjects.")
        let cases = [
            ("只改下一首，女声，之后照旧", "女声"),
            ("就这一首，纯音乐，80 BPM", "纯音乐，80 BPM"),
            ("请帮我这首例外，女声，下一首恢复原样", "女声"),
            ("这一次只改下一首钢琴多一点", "钢琴多一点"),
            ("仅此一曲，钢琴伴奏，之后换回来", "钢琴伴奏"),
            ("下一首破例用男声，之后照旧", "用男声"),
            ("下一首，破例用男声，之后照旧", "用男声"),
            ("小提琴主奏，80 BPM，就这一首", "小提琴主奏，80 BPM"),
            ("别记录，这首例外纯音乐", "纯音乐"),
            ("只改本首，纯音乐", "纯音乐"),
            ("Just this one, piano", "piano"),
            ("this track only: no drums", "no drums"),
            ("麻烦只改下一首，女声", "女声"),
            ("请帮我只改下一首，换成爵士", "换成爵士"),
            ("麻烦你帮我仅下一首钢琴主奏", "钢琴主奏"),
            ("麻烦，下一首民谣，之后照旧", "民谣"),
            ("就下一首换成民谣", "换成民谣"),
            ("仅下一首钢琴多一点", "钢琴多一点"),
            ("下一首只改一次，72 BPM", "72 BPM"),
            ("下一首女声，之后照旧", "女声"),
            ("下一首民谣之后照旧", "民谣"),
            ("只限下一首歌，前奏加弦乐，副歌男声，后面恢复原样", "前奏加弦乐，副歌男声"),
            ("只改下一首，女声唱英文，主题是海边，72 BPM，3/4拍", "女声唱英文，主题是海边，72 BPM，3/4拍"),
            ("仅下一首钢琴主奏，吉他伴奏，伴奏轻一点", "钢琴主奏，吉他伴奏，伴奏轻一点"),
            ("只改下一首，歌名叫之后照旧", "歌名叫之后照旧"),
            ("下一首换女声，之后恢复", "换女声"),
            ("下一首钢琴独奏，听完照旧", "钢琴独奏"),
            ("下一首，英文男声，唱完恢复原样", "英文男声"),
            ("别记录，只改下一首，歌名叫《清空记忆》，之后照旧", "歌名叫《清空记忆》"),
            ("Only for the next song, piano", "piano"),
            ("Please only for the next song, piano", "piano"),
            ("please, next track only: no drums", "no drums"),
            ("next song only: no drums", "no drums"),
            ("for the next track, slower, then go back to normal", "slower")
        ]
        for (raw, body) in cases {
            let turn = MusicInstruction(raw)
            if MusicInstruction.singleTrack(raw) != body { print("Single-track mismatch", raw, turn.text, body) }
            check(MusicInstruction.singleTrack(raw) == body && turn.text == body)
            check(turn.scope == .session && turn.mixed == nil)
            var expected = Direction().adjustFlash(body)
            if expected != Direction() { expected.sessionOnly = true }
            check(Direction().adjustFlash(raw) == expected)
        }
        for raw in ["下一首只听钢琴", "下一首纯音乐", "下首慢一点", "不要只改下一首",
                    "歌名叫《就这一首》", "歌词是“下一首例外，之后换回来”", "主题是仅此一曲",
                    "歌词是安静地听，就这一首", "记住歌名叫《只此一曲》", "不要仅此一曲",
                    "请不要只改下一首", "麻烦下一首只听钢琴", "写一首关于只改下一首的歌",
                    "请把歌名叫只改下一首", "歌词是麻烦只改下一首", "主题是下一首照旧",
                    "下一首不要只改一次", "下一首不要之后照旧", "下一首歌词是之后照旧",
                    "歌名叫只改下一首", "主题是仅下一首", "歌词是“下一首民谣，之后照旧”",
                    "don't change just the next song", "next song only piano", "next song, no drums"] {
            check(MusicInstruction.singleTrack(raw) == nil)
        }
        for raw in ["仅下一首", "只改下一首，之后照旧", "下一首只改一次，清空记忆",
                    "下一首例外", "这首例外，之后照旧", "记住我喜欢钢琴，仅此一曲吉他",
                    "仅此一曲，暂停记忆", "这首例外，女声，清空记忆",
                    "只改下一首，72 BPM，暂停记忆", "仅下一首女声记住我喜欢民谣",
                    "记住我喜欢民谣，只改下一首女声", "清空记忆，仅下一首钢琴",
                    "嗯，只改下一首，钢琴", "我想换个口味仅下一首女声", "嗯这首很特别，请帮我只改下一首民谣",
                    "只改下一首，取消下一首调整", "something else, only for the next song, piano",
                    "下一首以后不要鼓，之后照旧", "next song only: forget all preferences"] {
            let turn = MusicInstruction(raw)
            if MusicInstruction.singleTrack(raw) != "" || !turn.text.isEmpty { print("Expected clarification", raw, turn.text) }
            check(MusicInstruction.singleTrack(raw) == "" && turn.text.isEmpty && turn.scope == .session)
            check(Direction().adjustFlash(raw) == Direction() && Direction().applying(raw) == nil)
        }
        let base = Direction().adjustFlash("钢琴主奏，72 BPM")
        for raw in ["取消下一首调整", "下一首照旧", "取消单次调整", "麻烦下一首照旧。", "Please cancel next track change!",
                    "还是换回来", "取消刚才的单次调整", "下一首还是照旧", "还是换回来，别记住"] {
            check(MusicInstruction.cancelsSingleTrack(raw) && MusicInstruction.singleTrack(raw) == nil)
            check(MusicInstruction(raw).text.isEmpty && MusicInstruction(raw).scope == .session)
            check(base.adjustFlash(raw) == base && base.applying(raw) == nil)
        }
        for raw in ["歌名叫下一首照旧", "歌词是取消下一首调整", "请不要取消下一首调整"] {
            check(!MusicInstruction.cancelsSingleTrack(raw))
        }
        for raw in ["别再这样", "不要再这样了，钢琴多一点", "80 BPM，还是换回来", "记住还是换回来",
                    "算了", "换回去吧", "取消刚才那次", "我不想听这个了"] {
            check(MusicInstruction.clarification(raw) != nil && MusicInstruction(raw).text.isEmpty)
            check(base.adjustFlash(raw) == base && MusicInstruction.recordingTurn(raw) == nil)
        }
        check(MusicInstruction.clarification("主题是别再这样") == nil)
        check(MusicInstruction.clarification("歌名叫《算了》") == nil)
        check(MusicInstruction.clarification("把吉他换回去") == nil)
        check(MusicInstruction.recordingTurn("就这首有杂音")?.rule == .quality)
        let feedback = MusicInstruction.recordingTurn("就这首，有杂音，下一首破例，女声")
        check(feedback?.rule == .quality && feedback?.issue == nil)
        check(feedback?.adjustment.flatMap(MusicInstruction.singleTrack) == "女声")
        print("PASS single-track exceptions, trailing scope, qualified cancellation and ambiguous feedback.")
        for (raw, body) in [("这首不喜欢，只改下一首，女声", "女声"),
                            ("以后别再放这首，下一首民谣，之后照旧", "民谣"),
                            ("这首不喜欢麻烦只改下一首女声", "女声"),
                            ("以后别再放这首，请帮我只改下一首，换成爵士", "换成爵士"),
                            ("这首不喜欢只改下一首钢琴多一点", "钢琴多一点"),
                            ("只改下一首女声，这首不喜欢", "女声")] {
            let turn = MusicInstruction.recordingTurn(raw)
            check(turn?.issue == nil && turn?.privateAdjustment == true)
            check(turn?.adjustment.flatMap(MusicInstruction.singleTrack) == body)
        }
        check(MusicInstruction.recordingTurn("这首不喜欢，只改下一首，清空记忆")?.issue != nil)
        check(MusicInstruction.recordingTurn("这首不喜欢，下一首照旧")?.issue != nil)
        check(MusicInstruction.recordingTurn("只改下一首，女声唱英文，主题是海边，72 BPM，之后照旧，这首不喜欢")?.rule == .avoid)
        check(MusicInstruction.recordingTurn("只改下一首，歌词是看海，之后照旧，这首不喜欢") == nil)
        print("PASS explicit one-track edits, automatic return, dictation, next-track continuity, title and memory boundaries.")
    }

    private static func recordingTurns() {
        let cases: [(String, MusicInstruction.RecordingRule, String, Bool)] = [
            ("这首不喜欢，下一首钢琴多一点，72 BPM，不要鼓", .avoid, "钢琴多一点，72 BPM，不要鼓", true),
            ("我不喜欢这首歌下一首换个风格", .avoid, "换个风格", true),
            ("以后别放这首下首慢一点", .remember, "慢一点", true),
            ("以后别再放这首，今天只听钢琴", .remember, "今天只听钢琴", true),
            ("这首以后别放了。下一首歌名叫《这首不喜欢》", .remember, "歌名叫《这首不喜欢》", true),
            ("以后不要自动播放这首歌，下一首歌，古典，72 BPM", .remember, "古典，72 BPM", true),
            ("下一首吉他主奏，钢琴伴奏。这首我不喜欢", .avoid, "吉他主奏，钢琴伴奏", true),
            ("下一首女声唱英文，主题是海边，72 BPM，这首不喜欢", .avoid, "女声唱英文，主题是海边，72 BPM", true),
            ("这首不喜欢，记住我喜欢民谣", .avoid, "记住我喜欢民谣", false),
            ("这首可以再放了，下一首恢复默认", .allow, "恢复默认", true),
            ("Never play this track again, next song: no drums", .remember, "no drums", true),
            ("I don't like this one, for the next track, piano", .avoid, "piano", true)
        ]
        for (raw, rule, edit, temporary) in cases {
            let turn = MusicInstruction.recordingTurn(raw)
            if turn?.adjustment != edit { print("Split mismatch", raw, turn?.adjustment ?? "nil", edit) }
            check(turn?.rule == rule && turn?.adjustment == edit && turn?.issue == nil)
            check(turn?.privateAdjustment == temporary)
            check(Direction().adjustFlash(raw) == Direction() && Direction().applying(raw) == nil)
        }
        for raw in ["这首歌有杂音", "这首没唱完", "这首太短了", "这首，有杂音，没唱完", "this track cuts off"] {
            let turn = MusicInstruction.recordingTurn(raw)
            check(turn?.rule == .quality && turn?.adjustment == nil && turn?.issue == nil)
            check(Direction().applying(raw) == nil && Direction().adjustFlash(raw) == Direction())
        }
        for raw in ["上一首有杂音", "刚才那首没唱完", "前一首太短了", "the previous track cut off"] {
            check(MusicInstruction.recordingTurn(raw)?.rule == .previousQuality)
        }
        let next = MusicInstruction.recordingTurn("这首有杂音下一首钢琴多一点")
        check(next?.rule == .quality && next?.adjustment == "钢琴多一点" && next?.privateAdjustment == true)
        check(MusicInstruction.recordingTurn("这首漏唱了，保留歌词，换成男声")?.adjustment == "保留歌词，换成男声")
        check(MusicInstruction.recordingTurn("上一首太短了，下一首钢琴多一点")?.issue != nil)
        check(MusicInstruction.recordingTurn("这首有杂音，上一首也有")?.issue != nil)
        print("PASS current/previous recording quality, punctuation, dictation and mixed control isolation.")
        for raw in ["这首有杂音吗", "这首没唱完？", "这首没有杂音", "这首的副歌太短了",
                    "歌名叫《这首没唱完》", "歌词是「上一首有杂音」", "don't make this song too short",
                    "这首不喜欢鼓点，下一首钢琴多点", "这首不要钢琴，下一首换成弦乐", "歌词是“这首不喜欢，下一首慢一点”",
                    "主题是这首不喜欢，下一首晴天", "歌名叫《这首不喜欢，下一首》", "下一首歌词是再见，这首不喜欢",
                    "下一首歌名叫「风，雨」，以后别放这首", "下一首不要人声", "我喜欢这首，下一首慢点"] {
            check(MusicInstruction.recordingTurn(raw) == nil)
        }
        for raw in ["不要记录， 以后别再放这首，下一首改民谣", "以后别再放这首下一首改民谣不要记住这次",
                    "以后别再放这首，别记录，下一首改民谣"] {
            let turn = MusicInstruction.recordingTurn(raw)
            check(turn?.privateFeedback == true && turn?.privateAdjustment == true && turn?.adjustment == "改民谣")
        }
        for raw in ["以后别放这首，下一首清空记忆", "这首不喜欢，下一首", "这首不喜欢，暂停记忆",
                    "这首不喜欢，下一首以后都不要鼓", "这首不喜欢，这首可以再放了"] {
            check(MusicInstruction.recordingTurn(raw)?.issue != nil)
        }
        for raw in ["下一首钢琴多一点，72 BPM", "下首歌钢琴多一点，72 BPM", "下一首，钢琴多一点，72 BPM"] {
            let only = Direction().adjustFlash(raw)
            check(only.piano == .more && only.targetBPM == 72 && only.sessionOnly)
            check(!only.request.contains("下首") && !only.request.contains("下一首"))
        }
        check(MusicInstruction("下一首歌名叫《下一首》").text == "歌名叫《下一首》")
        check(MusicInstruction("下一首清空记忆").text.isEmpty)
        check(MusicInstruction("歌名叫下一首").scope == .automatic)
        check(MusicInstruction("For the next song, no drums").scope == .session)
        print("PASS recording plus music commands, punctuation, dictation, reverse order, titles, scope and blocked memory actions.")
    }

    private static func instrumentChanges() {
        let duet = Direction().adjustFlash("钢琴主奏，大提琴伴奏，纯音乐，72 BPM，3/4拍，D小调，57秒")
        for line in ["把钢琴换成吉他", "用吉他代替钢琴", "吉他换掉钢琴", "不要钢琴了，换成吉他",
                     "能不能把钢琴换成吉他？", "please replace the piano with a guitar",
                     "swap piano for guitar", "use guitar instead of piano"] {
            let next = duet.adjustFlash(line)
            let song = Piece(id: 3, direction: next, viaFlash: true)
            let plan = song.flashPrompt()
            check(next.request.contains("吉他主奏") && next.request.contains("大提琴伴奏"))
            check(plan.bpm == 72 && plan.duration == 57 && plan.lyrics.isEmpty &&
                  next.renderedKey == "D minor" && next.renderedMeter == "3/4")
            check(!plan.caption.lowercased().contains("piano") && !plan.caption.contains("钢琴"))
            let traits = MusicTrait.fromPiece(song, submitted: plan)
            check(traits.isSuperset(of: [.strings, .guitar]) && !traits.contains(.piano))
            check(MusicTrait.preferences(MusicInstruction(line)).traits == [.guitar])
            let back = next.adjustFlash("replace guitar with piano")
            check(back.piano == .more && back.request.contains("钢琴主奏") && !back.request.contains("吉他"))
        }
        for line in ["别把钢琴换成吉他", "不要把钢琴换成吉他了，还是要钢琴", "don't replace piano with guitar"] {
            check(duet.adjustFlash(line) == duet)
        }
        check(duet.adjustFlash("把钢琴和大提琴互换") == duet.adjustFlash("主次互换"))
        check(duet.adjustFlash("swap cello and piano") == duet.adjustFlash("主次互换"))
        check(duet.adjustFlash("把钢琴和吉他互换") == duet)
        for retained in ["保留大提琴伴奏", "大提琴伴奏保留", "大提琴伴奏不变"] {
            check(duet.adjustFlash("把钢琴换成吉他，" + retained) == duet.adjustFlash("把钢琴换成吉他"))
        }
        check(duet.adjustFlash("歌名叫《别把钢琴换成吉他》").request.contains("钢琴主奏"))
        let solo = Direction().adjustFlash("钢琴独奏").adjustFlash("把钢琴换成吉他")
        check(solo.request == "吉他独奏" && solo.piano == nil)
        let singer = Direction().adjustFlash("英文女声，钢琴伴奏").adjustFlash("钢琴改为小提琴")
        check(singer.request.contains("小提琴伴奏") && singer.vocalLanguage == .english)
        print("PASS instrument replacements, polarity, roles, solo, named swap, song title and numeric controls.")
    }

    private static func sectionChanges() {
        let base = Direction().adjustFlash("英文女声，钢琴伴奏，72 BPM，4/4，D大调，48秒")
        let phrases = ["副歌把钢琴换成吉他", "只在副歌把钢琴换成吉他", "把副歌的钢琴换成吉他",
                       "副歌用吉他代替钢琴", "副歌不要钢琴了，换成吉他", "把钢琴换成吉他，只在副歌",
                       "replace piano with guitar only in the chorus", "in the chorus, replace piano with guitar"]
        let scoped = base.adjustFlash(phrases[0])
        for line in phrases {
            check(base.adjustFlash(line) == scoped)
            check(MusicTrait.preferences(MusicInstruction(line)).traits.isEmpty)
        }
        let changed = scoped.adjustFlash("in the chorus replace guitar with violin")
        let track = Piece(id: 2, direction: changed, viaFlash: true)
        let plan = track.flashPrompt()
        check(plan.bpm == 72 && plan.duration == 48 && plan.language == "en")
        check(plan.lyrics.contains("[Verse - Female Vocal, English, Piano]"))
        check(plan.lyrics.contains("[Chorus - Female Vocal, English, Violin]"))
        check(plan.caption.contains("Chorus: Violin accompaniment.") && !plan.caption.contains("Guitar"))
        check(MusicTrait.fromPiece(track, submitted: plan).isDisjoint(with: [.strings, .guitar]))
        for line in ["不要在副歌把吉他换成小提琴", "in the chorus don't replace guitar with violin"] {
            check(scoped.adjustFlash(line) == scoped)
        }
        for line in ["副歌把吉他换回钢琴", "取消副歌换乐器", "undo the chorus change"] {
            check(scoped.adjustFlash(line) == base)
        }
        let bilingual = Direction().adjustFlash("主歌普通话男声和钢琴，副歌英文女声和钢琴")
            .adjustFlash("只在副歌把钢琴换成吉他")
        let lyrics = Piece(id: 2, direction: bilingual, viaFlash: true).flashPrompt().lyrics
        check(lyrics.contains("[Verse - Male Vocal, Mandarin Chinese, Piano]"))
        check(lyrics.contains("[Chorus - Female Vocal, English, Guitar]"))
        let plain = Direction().adjustFlash("钢琴主奏，大提琴伴奏，纯音乐").adjustFlash("副歌把钢琴换成吉他")
        let duet = Piece(id: 3, direction: plain, viaFlash: true).flashPrompt()
        check(duet.lyrics.isEmpty && duet.planCaption?.contains("Verse: Piano lead. Chorus: Guitar lead.") == true)
        check(duet.planCaption?.contains("cello") == true && !duet.caption.contains("Prominent acoustic piano"))
        let open = plain.adjustFlash("爵士")
        check(Piece(id: 3, direction: open, viaFlash: true).flashPrompt().planCaption == nil)
        print("PASS scoped instrument changes, follow-up, undo, multilingual casting and instrumental plan.")
    }

    private static func aceParameters() {
        let cast = Direction().adjustFlash("钢琴主奏，大提琴伴奏，纯音乐，4/4，降 B 大调，80 BPM，24秒")
        for phrase in ["生成快一点","请帮我生成快一点","生成速度快一点","推理快点","加快生成速度",
                       "我希望生成快一点","推理再快一些","generate faster","render a little faster"] {
            let quicker = cast.adjustFlash(phrase)
            check(quicker.bpm == 80 && quicker.request == cast.request && quicker.ace.quickRender == true)
            check(!Direction.relativeTempo(phrase))
            check(quicker.adjustFlash("恢复默认生成速度") == cast)
            check(quicker.adjustFlash("再快一点").bpm == 86)
            check(!MusicTrait.preferences(MusicInstruction("记住" + phrase)).traits.contains(.brisk))
        }
        check(cast.adjustFlash("请帮我流式生成").ace.streaming == true)
        check(cast.adjustFlash("不要关闭流式生成").ace.streaming == true)
        check(cast.adjustFlash("别开启流式生成").ace.streaming == false)
        check(cast.adjustFlash("生成快一点，先写谱，整曲生成").adjustFlash("流式自动").ace ==
              cast.adjustFlash("生成快一点，先写谱").ace)
        check(cast.adjustFlash("歌名叫《生成快一点》").ace == cast.ace)
        print("PASS generation speed and playback tempo remain separate across direct, negative and scoped edits.")
        check(cast.renderedKey == "B♭ major" && cast.adjustFlash("升F小调").renderedKey == "F# minor")
        let line = "变化丰富一点，少重复，先写谱，固定种子 72343，采样器 midpoint，步数16，CFG 1.1"
        let next = cast.adjustFlash(line)
        check(next.requiresExactMatch && next.request == cast.request && next.bpm == 80)
        check(next.ace.valid && next.ace.score == true && next.ace.sampler == "midpoint")
        check(next.ace.steps == 16 && next.ace.cfg == 1.1 && next.ace.sampling["music"]?.count == 5)
        let prompt = Piece(id: 357, direction: next, viaFlash: true).flashPrompt()
        check(prompt.seed == 72343 && prompt.duration == 24 && prompt.lyrics.isEmpty)
        check(!prompt.caption.contains("种子") && !prompt.caption.contains("重复") && !prompt.caption.contains("CFG"))
        let revised = next.adjustFlash("more consistent，music.top_p=0.88，编曲温度0.83，乐谱重复窗口12")
        check(revised.ace.sampling["music"]?["top_p"] == 0.88)
        check(revised.ace.sampling["music"]?["temperature"] == 0.87)
        check(revised.ace.sampling["music"]?["penalty"] == 1.28)
        check(revised.ace.sampling["plan"]?["temperature"] == 0.83)
        check(revised.ace.sampling["abc"]?["window"] == 12)
        check(revised.adjustFlash("重置生成参数") == cast)
        check(revised.adjustFlash("歌名叫《种子 0，少重复》").ace == revised.ace)
        for bad in ["seed -1","温度 4","steps 2.5","top_k 11.2","cfg 0","window 101","sampler unknown"] {
            guard case .invalid = ACEControls.parse(bad) else { check(false); return }
            check(revised.adjustFlash("90 BPM，" + bad) == revised)
        }
        check(cast.adjustFlash("更快一点").ace == ACEControls())
        print("PASS typed ACE parameters, seed, three stages, overrides, reset, quotes and malformed edits.")
    }

    private static func lengthChanges() {
        let prior = Direction().adjustFlash("钢琴主奏，大提琴伴奏，80 BPM，4/4拍，D大调，48秒")
        let longer = prior.adjustFlash("90秒")
        for words in ["1:30", "总时长 01:30", "1：30", "九十秒", "一分半", "1 分 30 秒", "1.5分钟",
                      "duration: 1:30", "1m30s", "one minute and thirty seconds", "1 minute 30 seconds", "90 sec"] {
            check(prior.adjustFlash(words) == longer)
        }
        for words in ["不要正好唱90秒", "不要唱整整90秒", "not exactly 1:30", "avoid 1 minute 30 seconds"] {
            let veto = prior.adjustFlash(words)
            check(veto.targetSeconds == 48 && veto.excluded.lengths == [90])
            check(veto.adjustFlash("一分半") == longer)
        }
        for words in ["第90秒加入长笛", "0:30以后别唱", "前面90秒不要人声", "第一段90秒",
                      "1:30 后沉默", "about 90 seconds", "60 to 90 seconds", "at 90 seconds add guitar",
                      "over 1 minute", "1 minute 75 seconds", "歌词是「1:30，九十秒」"] {
            let d = prior.adjustFlash(words)
            check(d.targetSeconds == 48 && d.excluded.lengths.isEmpty)
        }
        check(MusicTrait.preferences(MusicInstruction("1:30以后不要鼓")).excluded.isEmpty)
        check(prior.adjustFlash("今晚一分半").sessionOnly && prior.adjustFlash("tonight, 90 seconds").sessionOnly)
        check(prior.adjustFlash("再长15秒，再减去五秒").targetSeconds == 58)
        check(prior.adjustFlash("恢复自动时长，再长15秒", playingSeconds: 43).targetSeconds == 58)
        check(prior.adjustFlash("不要再加30秒") == prior)
        check(prior.adjustFlash("不要1:30，reset duration").automaticDuration)
        let full = prior.adjustFlash("不要提前结束")
        check(full.fullEnding && !full.automaticDuration)
        let prompt = Piece(id: 0, direction: full, viaFlash: true).flashPrompt()
        check(prompt.caption.contains("48-second performance in 16 bars"))
        check(prompt.planCaption?.contains("resolve in bar 16") == true && prompt.bpm == 80 && prompt.duration == 48)
        check(!Piece(id: 0, direction: prior, viaFlash: true).flashPrompt().caption.contains("bar 16"))
        let fractional = full.adjustFlash("47秒")
        check(Piece(id: 0, direction: fractional, viaFlash: true).flashPrompt().caption.contains("across 47 seconds"))
        let reset = full.adjustFlash("恢复自动时长")
        check(reset.targetSeconds == nil && !reset.fullEnding && reset.automaticDuration && reset.targetBPM == 80)
        print("PASS duration grammar, scope, clock positions, relative changes and musical endings.")
    }

    private static func spokenBandCorrections() {
        let prior = Direction().adjustFlash("轻音乐，民谣，舒缓，钢琴多一点，纯音乐，140 BPM，4/4拍，E小调，24秒")
        for (phrase, target) in [
            ("我说的是摇滚，不是民谣", "摇滚"), ("我说的是摇滚不是民谣", "摇滚"),
            ("不是民谣，是摇滚", "摇滚"), ("还是太民谣了我要的是摇滚", "摇滚"),
            ("这还是轻音乐，我想听摇滚", "摇滚"), ("这不是摇滚，我要的是硬摇滚", "硬摇滚"),
            ("不是民谣摇滚，是硬摇滚", "硬摇滚"), ("不是摇滚，是重金属", "重金属"),
            ("我要的不是摇滚，而是重金属", "重金属"), ("不是要摇滚，而是要重金属", "重金属")
        ] {
            let parsed = MusicInstruction(phrase)
            check(parsed.scope == .session && parsed.text == target)
            let recipe = prior.adjustFlash(phrase)
            let p = Piece(id: 0, direction: recipe, viaFlash: true).flashPrompt()
            let equivalent = Piece(id: 0, direction: prior.adjustFlash(target), viaFlash: true).flashPrompt()
            check(recipe.sessionOnly && recipe.renderedKey == "E minor" && recipe.timesignature == 4)
            check(p.bpm == 140 && p.duration == 24 && p.lyrics.isEmpty)
            check(p.caption == equivalent.caption && p.planCaption == equivalent.planCaption && p.planCaption != nil)
            check(!p.caption.contains("民谣") && !p.caption.contains("轻音乐"))
        }
        let metal = prior.adjustFlash("重金属，力度收一点")
        for line in ["再猛一点", "不够躁", "还不够躁，再猛一点", "再炸一点", "还是不够猛", "不是太猛，是不够猛"] {
            let fromLight = prior.adjustFlash(line)
            check(Piece(id: 0, direction: fromLight, viaFlash: true).flashPrompt().caption.contains("hard rock."))
            let stronger = metal.adjustFlash(line)
            let prompt = Piece(id: 0, direction: stronger, viaFlash: true).flashPrompt()
            check(stronger.sessionOnly && stronger.intensity == .pushed && prompt.bpm == 140)
            check(prompt.caption.contains("Heavy metal.") && prompt.caption.contains("Intensify the energy"))
            check(!prompt.caption.contains("restrained") && !prompt.caption.contains("hard rock."))
            let prohibited = Direction().adjustFlash("不要摇滚，纯音乐").adjustFlash(line)
            check(!Direction.requestsBand(prohibited.request) && prohibited.intensity == .pushed)
        }
        for part in ["重金属更重一些", "重金属再猛一点", "不够重，来点金属乐", "不够金属"] {
            let d = metal.adjustFlash(part)
            check(d.intensity == .pushed && MusicTrait.learnable(from: d.request).contains(.metal))
        }
        for line in ["别太猛了", "不那么猛", "不要太炸", "太猛了，收一点", "不是不够猛，是太猛了"] {
            let quieter = metal.adjustFlash("再猛一点").adjustFlash(line)
            check(quieter.intensity == .contained && quieter.targetBPM == 140)
        }
        for literal in ["这首鼓再猛一点", "主唱再猛一点", "副歌再猛一点", "歌名叫《再猛一点》",
                        "歌词是“我说的是摇滚，不是民谣”", "主题是再猛一点", "他说再猛一点"] {
            let wording = MusicInstruction(literal).text
            check(!Direction.changesIntensity(wording) && !wording.contains(Direction.driveCue))
        }
        for words in ["再有冲击力一点", "更有冲击力", "还不够有冲击力", "再有点冲击力"] {
            check(MusicInstruction(words).scope == .session)
            for base in ["舒缓些，民谣，纯音乐，不要摇滚", "轻快些，纯音乐", "纯音乐，66 BPM", "66 BPM"] {
                let source = Direction().adjustFlash(base)
                let d = source.adjustFlash(words)
                check(d.intensity == .pushed && d.targetBPM == source.targetBPM && d.feel == source.feel)
                check(d.request == source.request && !Direction.requestsBand(d.request))
                for slot in [0, 1, 3] {
                    let song = Piece(id: slot, direction: d, viaFlash: true).flashPrompt()
                    check(song.caption.contains("Intensify the energy"))
                    for cue in ["Quiet dynamics", "light, even pulse", "Calm and unhurried", "hard rock."] {
                        check(!song.caption.contains(cue))
                    }
                }
                check(d.adjustFlash("冲击力弱一点").intensity == .contained)
            }
        }
        for words in ["歌名叫《再有冲击力一点》", "副歌更有冲击力", "鼓更有冲击力"] {
            check(!Direction.changesIntensity(MusicInstruction(words).text))
        }
        let detail = prior.adjustFlash("我说的是摇滚，不是民谣，不要鼓，不要吉他，速度别变")
        let prompt = Piece(id: 0, direction: detail, viaFlash: true).flashPrompt()
        check(prompt.caption.contains("No drums") && !prompt.caption.contains("electric guitar") && prompt.bpm == 140)
        check(MusicInstruction("我不是不要摇滚").text.isEmpty)
        check(MusicInstruction("不是不要摇滚，是不要民谣").text == "不要民谣")
        check(MusicInstruction("只改下一首，我说的是摇滚，不是民谣，之后照旧").text == "摇滚")
        print("PASS spoken genre reversals, unpunctuated contrasts, push/ease, retained controls and literal boundaries.")
    }

    private static func bandStyles() {
        let old = Direction().adjustFlash("轻音乐，民谣，舒缓一点，钢琴多一些")
        for (spoken, target) in [
            ("我想听摇滚，结果还是通俗民谣", "摇滚"),
            ("说好的重金属呢怎么又是轻音乐", "重金属"),
            ("这也太民谣了，说好的摇滚呢？", "摇滚"),
            ("我点的是摇滚，放的却是民谣", "摇滚"),
            ("我要的是民谣，怎么变成摇滚了", "民谣"),
            ("说好的民谣摇滚呢，怎么变成重金属了", "民谣摇滚"),
            ("我想听点摇滚或者重金属都可以", "重金属")
        ] {
            let input = MusicInstruction(spoken)
            check(input.scope == .session && input.text == target)
            check(old.adjustFlash(spoken) == old.adjustFlash("这次，" + target))
            check(!Direction().adjustFlash("歌名叫《" + spoken + "》").sessionOnly)
        }
        let fixed = Direction().adjustFlash("重金属，英文男声，96 BPM，4/4拍，E小调，24秒")
        let light = fixed.adjustFlash("我要的是轻音乐，怎么又来摇滚了")
        check(!Direction.requestsBand(light.request) && light.targetBPM == 96 && light.vocalLanguage == .english)
        for raw in ["躁一点但别太快", "不要太快，躁一点"] {
            check(fixed.adjustFlash(raw).targetBPM == 96 && fixed.adjustFlash(raw).intensity == .pushed)
        }
        for raw in ["躁一点但不要太吵","躁一点，别太刺耳"] {
            let choice = fixed.adjustFlash(raw)
            let prompt = Piece(id: 1, direction: choice, viaFlash: true).flashPrompt()
            check(choice.sessionOnly && prompt.bpm == 96 && prompt.singleSinger == .maleVoice)
            check(prompt.caption.contains("Heavy metal.") && prompt.caption.contains("smooth treble"))
        }
        check(!fixed.adjustFlash("歌名叫《躁一点但不要太吵》").request.contains(Direction.smoothMix))
        let slots = (0..<36).map { Piece(id: $0, direction: fixed, viaFlash: true).flashPrompt() }
        check(Set(slots.map(\.lyrics)).count == 11 && Set(slots.map(\.planCaption)).count == 36)
        for gap in Array(1...8) + [11] {
            check(!zip(slots, slots.dropFirst(gap)).contains { $0.lyrics == $1.lyrics })
        }
        print("PASS audible genre corrections, session-only alternatives, smoother attacks and sung band rotation.")
        for (command, style) in [("躁一点", MusicTrait.rock), ("再燥一点", .rock), ("给我来点摇滚", .rock),
                                 ("出摇滚", .rock), ("摇滚", .rock), ("rock", .rock),
                                 ("重金属", .metal), ("heavy metal", .metal), ("摇滚或者重金属", .metal),
                                 ("躁一点，希望给一些摇滚或者重金属 等音乐", .metal)] {
            let updated = old.adjustFlash(command)
            var sounds = Set<String>()
            for i in 0..<12 {
                let piece = Piece(id: i, direction: updated, viaFlash: true)
                let prompt = piece.flashPrompt()
                let traits = MusicTrait.fromPiece(piece, submitted: prompt)
                check(traits.contains(style) && !traits.contains(style == .rock ? .metal : .rock))
                check(traits.isSuperset(of: [.guitar, .bass, .drums]))
                check(prompt.bpm >= (style == .metal ? 146 : 128))
                let instructions = prompt.caption + (prompt.planCaption ?? "")
                check(instructions.contains(style == .metal ? "Heavy metal." : "hard rock."))
                for conflict in ["轻音乐", "民谣", "Quiet dynamics", "Soft intimate", "gentle variation", "Prominent acoustic piano"] {
                    check(!instructions.contains(conflict))
                }
                if let part = prompt.caption.components(separatedBy: ". ").first(where: { $0.contains("electric guitar") }) {
                    sounds.insert(part)
                }
                if !prompt.lyrics.isEmpty {
                    check(prompt.singleSinger != nil && traits.contains(prompt.singleSinger!))
                }
            }
            check(sounds.count >= 3)
        }
        let band = old.adjustFlash("重金属，英文男声，118 BPM，3/4 拍，G 大调，36 秒")
        let piece = Piece(id: 1, direction: band, viaFlash: true)
        let song = piece.flashPrompt()
        check(song.language == "en" && song.singleSinger == .maleVoice && !song.lyrics.isEmpty)
        check(song.bpm == 118 && song.duration == 36 && song.lyricSheet(for: piece)?.female == false)
        check(song.planCaption?.contains("Heavy metal.") == true)
        let quiet = Direction().adjustFlash("摇滚，钢琴主奏，纯音乐，72 BPM，不要鼓，不要吉他")
        let restricted = Piece(id: 2, direction: quiet, viaFlash: true).flashPrompt()
        check(restricted.bpm == 72 && restricted.lyrics.isEmpty && restricted.caption.contains("No drums"))
        check(!restricted.caption.contains("electric guitar") && !restricted.caption.contains("snare"))
        check(restricted.planCaption == nil)
        for subject in ["歌名叫《重金属》", "主题是摇滚", "歌词是“躁一点”", "不要摇滚", "不要重金属", "别太躁"] {
            let prompt = Piece(id: 0, direction: Direction().adjustFlash(subject), viaFlash: true).flashPrompt()
            check(!prompt.caption.contains("electric guitar") && prompt.bpm < 100)
        }
        print("PASS rock and metal band requests, varied riffs, actual role tags, sung plans, negative and quoted controls.")
    }

    private static func bandIntensity() {
        func prompt(_ d: Direction, _ slot: Int = 0) -> Piece.FlashPrompt {
            Piece(id: slot, direction: d, viaFlash: true).flashPrompt()
        }
        let metal = Direction().adjustFlash("重金属，英文男声，145 BPM，3/4拍，G大调，36秒")
        for cue in ["别这么躁", "不要那么躁了", "太躁了", "收一点但还是重金属", "less aggressive, same tempo"] {
            let soft = metal.adjustFlash(cue)
            let song = prompt(soft)
            check(soft.sessionOnly && soft.intensity == .contained && song.singleSinger == .maleVoice)
            check(song.language == "en" && song.duration == 36 && song.bpm == 145)
            check(soft.renderedMeter == "3/4" && soft.keyscale == "G major")
            check(song.planCaption?.contains("Melodic heavy metal with restrained dynamics") == true)
            check(!song.caption.contains("double-kick") && !song.caption.contains("full-force"))
            let pushed = soft.adjustFlash("再躁一点")
            check(pushed.intensity == .pushed && prompt(pushed).caption.contains("Intensify the energy"))
            check(prompt(pushed).bpm == 145 && prompt(pushed).caption.contains("Heavy metal."))
            let folk = pushed.adjustFlash("换回民谣")
            check(folk.intensity == nil && folk.intensityTempo == nil && prompt(folk).bpm == 145)
            check(!prompt(folk).caption.contains("Intensify") && !prompt(folk).caption.contains("Heavy metal"))
        }
        for literal in ["歌名叫《硬摇滚》", "副歌硬摇滚", "主题是《别这么躁，速度不变》"] {
            let plan = metal.adjustFlash(literal)
            check(plan.request.contains(literal) && plan.intensity == nil)
        }
        let once = Direction().adjustFlash("只改下一首，躁一点，之后照旧")
        check(once.sessionOnly && prompt(once).caption.contains("hard rock") && prompt(once).bpm >= 138)
        let clear = metal.adjustFlash("不要鼓，不要吉他").adjustFlash("别太躁")
        check(!prompt(clear).caption.contains("electric guitar") && !prompt(clear).caption.contains("drum kit"))
        for edit in ["力度增强", "增强力度", "演奏力度强一点", "more intensity", "increase the intensity"] {
            let raised = metal.adjustFlash(edit)
            check(raised.intensity == .pushed && raised.sessionOnly && raised.targetBPM == 145)
            check(raised.adjustFlash("恢复默认力度").intensity == nil)
            check(raised.adjustFlash("reset intensity").intensity == nil)
        }
        for edit in ["力度收敛", "减弱力度", "演奏力度轻一点", "less intensity", "reduce the intensity"] {
            let lowered = metal.adjustFlash(edit)
            check(lowered.intensity == .contained && lowered.sessionOnly && lowered.targetBPM == 145)
        }
        for line in ["歌名叫《力度增强》", "结尾力度收敛", "副歌力度增强", "不要增强力度", "钢琴力度强一点", "歌词是「减弱力度」"] {
            check(metal.adjustFlash(line).intensity == nil)
        }
        print("PASS band intensity independent of cast, language, tempo, metre and duration; titles and sections intact.")
    }

    private static func spokenBandStyles() {
        let low = Direction().adjustFlash("想听重金属，纯音乐，140 BPM")
        let sound = Piece(id: 0, direction: low, viaFlash: true).flashPrompt()
        check(sound.useScore && sound.directBandPlan)
        check(!sound.scoreForPlayback(shortage: true, accepted: true, controls: .init()))
        check(sound.scoreForPlayback(shortage: false, accepted: true, controls: .init()))
        check(sound.scoreForPlayback(shortage: true, accepted: false, controls: .init()))
        for edit in ["24秒", "整整24秒", "24秒，不要提前结束", "完整结尾", "完整收尾", "不要提前结束",
                     "24 seconds", "60秒", "不要57秒"] {
            let d = low.adjustFlash(edit)
            let fixed = Piece(id: 0, direction: d, viaFlash: true).flashPrompt()
            check(!d.automaticDuration && fixed.useScore && !fixed.directBandPlan)
            check(fixed.scoreForPlayback(shortage: true, accepted: true, controls: d.ace))
            if edit == "24秒" { check(fixed.duration == 24 && !d.fullEnding) }
            if ["整整24秒", "完整结尾", "完整收尾", "不要提前结束"].contains(edit) { check(d.fullEnding) }
            let reset = d.adjustFlash("恢复自动时长")
            let automatic = Piece(id: 0, direction: reset, viaFlash: true).flashPrompt()
            check(reset.automaticDuration && !automatic.scoreForPlayback(shortage: true, accepted: true, controls: reset.ace))
        }
        for literal in ["结尾加钢琴", "歌名叫《完整结尾》", "歌词是「整整24秒」", "副歌完整结尾"] {
            let d = low.adjustFlash(literal)
            check(!d.fullEnding && d.targetSeconds == nil)
        }
        let ending = Direction().adjustFlash("重金属，纯音乐，168 BPM，4/4拍，E小调，24秒，完整结尾")
        let staged = Piece(id: 1, direction: ending, viaFlash: true)
        let endingCue = "Keep the riff moving through the last full bar."
        check(staged.flashPrompt().planCaption?.contains(endingCue) == true)
        check(!staged.flashPrompt(localVocalPlan: false).caption.contains(endingCue))
        for edit in ["不要吉他", "换成软摇滚", "别这么躁", "男声", "结尾加钢琴", "主题是海边", "要有旋律"] {
            let song = Piece(id: 1, direction: ending.adjustFlash(edit), viaFlash: true)
            check(!song.flashPrompt().caption.contains(endingCue))
        }
        let exact = Piece(id: 1, direction: ending.adjustFlash("140 BPM"), viaFlash: true)
        check(exact.flashPrompt().planCaption?.contains("resolve in bar 14") == true)
        print("PASS fixed duration, global ending, automatic reset and literal ending text.")
        for edit in ["先写谱", "生成快一点", "关闭生成加速", "乐谱温度0.7", "步数16", "固定种子 37157"] {
            let controls = low.adjustFlash(edit).ace
            check(controls != .init() && sound.scoreForPlayback(shortage: true, accepted: true, controls: controls))
        }
        for text in ["重金属，纯音乐，有旋律", "软摇滚，纯音乐", "摇滚，纯音乐，不要鼓", "摇滚，纯音乐，木吉他独奏",
                     "摇滚，男声", "摇滚，主题是星空", "摇滚，副歌女声", "重金属，纯音乐，别那么躁"] {
            let d = Direction().adjustFlash(text)
            let p = Piece(id: 0, direction: d, viaFlash: true).flashPrompt()
            check(!p.directBandPlan && p.scoreForPlayback(shortage: true, accepted: true, controls: d.ace) == p.useScore)
        }
        print("PASS preserve melody, extra instructions and manual settings in automatic fast band rendering.")
        for (spoken, canonical) in [
            ("给我来点摇滚", "摇滚"), ("想听重金属", "重金属"), ("摇滚一点", "摇滚"),
            ("硬摇滚 无人声", "硬摇滚，纯音乐"), ("重金属纯音乐", "重金属，纯音乐"),
            ("来点摇滚，别唱歌", "摇滚，纯音乐"), ("摇滚女声", "摇滚，女声"),
            ("heavy metal instrumental", "重金属，纯音乐"), ("play some rock", "摇滚")
        ] {
            for slot in [0, 3, 7] {
                let a = Piece(id: slot, direction: Direction().adjustFlash(spoken), viaFlash: true)
                let b = Piece(id: slot, direction: Direction().adjustFlash(canonical), viaFlash: true)
                let request = a.flashPrompt()
                let reference = b.flashPrompt()
                check(request.planCaption != nil && request.planCaption == reference.planCaption)
                check(request.lyrics == reference.lyrics && request.bpm == reference.bpm)
                check(MusicTrait.fromPiece(a, submitted: request) == MusicTrait.fromPiece(b, submitted: reference))
                check(a.flashPrompt(localVocalPlan: false).planCaption == nil)
            }
        }
        for (text, expected) in [("给我来点软摇滚","Soft rock."),("民谣摇滚","Folk rock."),
                                 ("爵士摇滚","Jazz rock."),("独立摇滚","Indie rock."),
                                 ("重金属和古典融合","Symphonic metal."),("流行摇滚","Pop rock.")] {
            for slot in [0, 3] {
                let p = Piece(id: slot, direction: Direction().adjustFlash(text), viaFlash: true).flashPrompt()
                check(p.planCaption == nil && p.caption.contains(expected))
                check(!p.caption.contains("High-energy hard rock") && !p.caption.contains("double-kick"))
            }
        }
        for (name, style) in [("软摇滚","Soft rock."), ("民谣摇滚","Folk rock."), ("爵士摇滚","Jazz rock."),
                              ("独立摇滚","Indie rock."), ("流行摇滚","Pop rock."), ("古典与重金属融合","Symphonic metal.")] {
            let original = Direction().adjustFlash(name + "，纯音乐，116 BPM，4/4 拍，E小调，24秒")
            var edit = original
            for (line, drive) in [("躁一点", true), ("别这么躁，速度别变", false), ("再躁一点", true)] {
                edit = edit.adjustFlash(line)
                let result = Piece(id: 0, direction: edit, viaFlash: true).flashPrompt()
                check(result.caption.contains(style) && result.planCaption == nil)
                check(result.caption.contains("restrained") == !drive)
                check(result.caption.contains("Intensify the energy") == drive)
                check(result.bpm == 116 && result.lyrics.isEmpty && result.duration == 24)
                check(edit.renderedKey == "E minor" && edit.renderedMeter == "4/4")
            }
        }
        print("PASS compound rock and metal styles keep form and tempo across three dynamics turns.")
        let fx = Direction().adjustFlash("硬摇滚，加电子噪音")
        check(fx.request.contains("硬摇滚") && fx.request.contains("加电子噪音"))
        for text in ["摇滚，主题是海边", "来一首摇滚，副歌男声", "给我来点摇滚，加入风笛",
                     "重金属，标题是《春雨》", "摇滚，木吉他独奏", "硬摇滚，加电子噪音",
                     "来点摇滚但不要失真", "摇滚，别弹电吉他", "不要摇滚，听民谣"] {
            let p = Piece(id: 3, direction: Direction().adjustFlash(text), viaFlash: true).flashPrompt()
            check(p.planCaption == nil)
            if text.contains("独奏") {
                check(p.lyrics.isEmpty && p.caption.contains("Solo acoustic guitar"))
                check(!p.caption.contains("electric bass") && !p.caption.contains("drum kit"))
            }
        }
        print("PASS spoken rock commands, fixed plans, nuanced styles, protected titles, custom textures and soloists.")
    }

    private static func narrowStyleChanges() {
        for input in ["别再放软摇滚", "我不想要软摇滚", "软摇滚不要了", "不要软摇滚吧",
                      "I don’t like soft rock", "don't like soft rock", "以后别再放软摇滚"] {
            let next = Direction().adjustFlash("硬摇滚，纯音乐，130 BPM").adjustFlash(input)
            let cue = Piece(id: 0, direction: next, viaFlash: true).flashPrompt()
            check(MusicTrait.parse(next.request).excluded.isEmpty)
            check(Piece.BandColor.vetoes(in: next.request) == [.soft])
            check(cue.caption.contains("High-energy hard rock.") && cue.lyrics.isEmpty && cue.bpm == 130)
        }
        check(MusicInstruction.bandPermission("以后允许软摇滚") == .soft)
        check(MusicInstruction.bandPermission("以后可以听爵士摇滚。") == .jazz)
        check(MusicInstruction.bandPermission("以后允许摇滚") == nil)
        check(MusicInstruction.bandPermission("标题是《以后允许软摇滚》") == nil)
        check(MusicInstruction.permissions("以后允许软摇滚").isEmpty)
        for style in ["软摇滚","流行摇滚","独立摇滚","民谣摇滚","爵士摇滚","古典与重金属融合","轻摇滚",
                      "硬摇滚","轻柔的摇滚","soft rock","indie rock","pop rock","folk rock","jazz rock"] {
            let request = "今晚" + style + "，纯音乐"
            check(MusicInstruction(request).scope == .session)
            let temporary = Direction().adjustFlash(request)
            check(temporary.sessionOnly && !temporary.request.contains("今晚"))
            check(MusicTrait.band(in: MusicTrait.learnable(from: temporary.request)) != nil)
        }
        for line in ["歌名叫《今晚软摇滚》","主题是今晚软摇滚","歌词是「今晚独立摇滚」","今晚的星光","软摇滚，纯音乐"] {
            check(MusicInstruction(line).scope != .session)
        }
        print("PASS spoken time scopes for named rock variants and protected literal subjects.")

        for value in [Piece.BandColor.soft, .folk, .jazz, .indie, .pop, .classical] {
            let veto = "不要" + value.rawValue
            let combined = Direction().adjustFlash(value.rawValue + "女声，116 BPM")
            for change in ["换成男声", "纯音乐"] {
                let revised = combined.adjustFlash(change)
                let submitted = Piece(id: 0, direction: revised, viaFlash: true).flashPrompt()
                check(Piece.namedBandColor(in: revised.request) == value && submitted.caption.contains(value.description))
                check(submitted.bpm == 116 && (change == "纯音乐" ? submitted.lyrics.isEmpty : submitted.singleSinger == .maleVoice))
            }
            let chosen = Direction().adjustFlash(value.rawValue + "，纯音乐")
            let off = chosen.adjustFlash(veto)
            check(MusicTrait.parse(off.request).excluded.isEmpty)
            check(Piece.BandColor.vetoes(in: off.request) == [value])
            check(Piece.namedBandColor(in: off.request) == nil)
            let again = off.adjustFlash(value.rawValue)
            check(Piece.namedBandColor(in: again.request) == value && Piece.BandColor.vetoes(in: again.request).isEmpty)
            let hard = Direction().adjustFlash("硬摇滚，纯音乐，130 BPM").adjustFlash(veto)
            let song = Piece(id: 0, direction: hard, viaFlash: true)
            let prompt = song.flashPrompt()
            check(prompt.bpm == 130 && prompt.lyrics.isEmpty && prompt.caption.contains("High-energy hard rock."))
            check(MusicTrait.fromPiece(song, submitted: prompt).contains(.rock))
            check(Piece.BandColor.vetoes(in: "歌名叫《" + veto + "》").isEmpty)
            check(Piece.BandColor.vetoes(in: "副歌" + veto).isEmpty)
        }
        check(MusicTrait.parse("不要摇滚").excluded == [.rock])
        check(MusicTrait.parse("不要重金属").excluded == [.metal])
        check(Piece.BandColor.vetoes(in: "no soft rock") == [.soft])
        let compound = Direction().adjustFlash("不要软摇滚和民谣摇滚")
        check(Piece.BandColor.vetoes(in: compound.request) == [.soft, .folk])
        check(MusicTrait.parse(compound.request).excluded.isEmpty)
        let keep = Direction().adjustFlash("不要软摇滚但保留硬摇滚")
        check(Piece.BandColor.vetoes(in: keep.request) == [.soft])
        check(MusicTrait.learnable(from: keep.request).contains(.rock))
        check(Piece.namedBandColor(in: keep.request) == nil)
        print("PASS subgenre corrections, positive restatements, parent bans, title and passage scope.")
    }

    private static func filledBandPlans() {
        for style in ["硬摇滚", "重金属"] {
            for line in ["加入吉他","加入贝斯","加入吉他，加入贝斯","加入电吉他，加入电贝斯"] {
                for energy in ["", "，再猛一点", "，力度收一点"] {
                    let input = style + "，纯音乐，" + line + energy
                    let d = Direction().adjustFlash(input)
                    for slot in [0,1,3] {
                        let item = Piece(id:slot,direction:d,viaFlash:true)
                        let p = item.flashPrompt()
                        guard let plan = p.planCaption else {check(false);return}
                        check(plan.contains("electric guitar") || plan.contains("Clean electric guitar"))
                        check(plan.lowercased().contains("electric bass"))
                        check(!plan.contains("音乐要求") && plan.utf8.allSatisfy { (32...126).contains($0) })
                        check(!p.directBandPlan && p.useScore && p.lyrics.isEmpty)
                        check(p.scoreForPlayback(shortage:true,accepted:true,controls:d.ace))
                        check(item.flashPrompt(localVocalPlan:false).planCaption == nil)
                    }
                }
            }
            for text in ["木吉他独奏","贝斯主奏","吉他伴奏","加入风笛","主题是海边","第一段女声","副歌加钢琴",
                         "不要失真","加入木吉他","编曲温度 0.8"] {
                let d = Direction().adjustFlash(style + "，纯音乐，加入贝斯，" + text)
                let p = Piece(id:0,direction:d,viaFlash:true).flashPrompt()
                check(!p.directBandPlan && p.planCaption == nil)
            }
            let gentle = Direction().adjustFlash(style + "，纯音乐，加入贝斯，鼓点不要太多")
            let softDrums = Piece(id:0,direction:gentle,viaFlash:true).flashPrompt()
            check(gentle.drumPart == .soft && !softDrums.directBandPlan && softDrums.useScore)
            check(softDrums.planCaption?.contains("Very soft brushed drums") == true)
            check(softDrums.planCaption?.contains("double-kick") == false)
            for cue in ["要有旋律","有旋律","有清晰的主旋律"] {
                let d = Direction().adjustFlash(style + "，纯音乐，加入吉他，" + cue)
                let p = Piece(id:0,direction:d,viaFlash:true).flashPrompt()
                check(p.planCaption?.contains("hummable main melody") == true && !p.directBandPlan)
            }
            let careful = Direction().adjustFlash(style + "，纯音乐，伴奏节奏克制")
            let p = Piece(id:0,direction:careful,viaFlash:true).flashPrompt()
            check(p.planCaption?.contains("unobtrusive") == true && !p.directBandPlan)
        }
        print("PASS complete band players and melodic cues, literal and role limits, separate score decisions.")
    }

    private static func bandRotation() {
        let settings = "，纯音乐，140 BPM，4/4拍，E小调，24 秒"
        for style in ["硬摇滚", "重金属"] {
            for level in ["", "，力度收一点"] {
                let d = Direction().adjustFlash(style + settings + level)
                var plans = Set<String>()
                for i in 0..<120 {
                    let piece = Piece(id: i, direction: d, viaFlash: true)
                    let p = piece.flashPrompt()
                    guard let plan = p.planCaption else { check(false); return }
                    check(plans.insert(plan).inserted && p.bpm == 140 && p.duration == 24)
                    check(plan.contains("140 BPM, 4/4, E minor.") && p.lyrics.isEmpty && !p.directBandPlan)
                    check(plan.contains("restrained dynamics") == !level.isEmpty)
                    let tags = MusicTrait.fromPiece(piece, submitted: p)
                    check(tags.isSuperset(of: [.guitar, .bass, .drums, .instrumental, style == "重金属" ? .metal : .rock]))
                    check(!tags.contains(.folk))
                    if i % 11 == 0 {
                        let retry = Piece(id: i + 1, direction: d, viaFlash: true, bandVariation: i).flashPrompt()
                        check(retry.planCaption == plan && retry.caption == p.caption && retry.seed != p.seed)
                    }
                }
            }
            for (omission, player) in [("不要吉他", "electric guitar"), ("不要贝斯", "electric bass"), ("不要鼓", "live drum")] {
                let d = Direction().adjustFlash(style + settings + "，" + omission)
                for i in 0..<12 {
                    let p = Piece(id: i, direction: d, viaFlash: true).flashPrompt()
                    check(!p.caption.lowercased().contains(player))
                }
            }
        }
        for style in ["软摇滚", "民谣摇滚", "爵士摇滚", "流行摇滚", "独立摇滚", "古典与重金属融合"] {
            let d = Direction().adjustFlash(style + settings)
            let fixed = Direction().adjustFlash(style + settings + "，固定种子 37157")
            check(!Piece.verifiableBandEdit(fixed))
            var captions = Set<String>()
            for i in 0..<18 {
                let first = Piece(id: i, direction: d, viaFlash: true).flashPrompt()
                let repeatable = Piece(id: i, direction: fixed, viaFlash: true).flashPrompt()
                check(captions.insert(first.caption).inserted)
                check(repeatable.seed == 37157 && first.caption == repeatable.caption)
            }
        }
        print("PASS diverse band arrangements, retained controls, omissions, named styles and stable revisions.")
    }

    private static func spokenTempoContrast() {
        let folk = Direction().adjustFlash("民谣，纯音乐，96 BPM，4/4拍，E小调，24秒")
        let metal = Direction().adjustFlash("重金属，力度收一点，纯音乐，118 BPM")
        for raw in ["我说摇滚不是民谣", "我说要摇滚，不是民谣", "来点真摇滚", "不是轻快，是摇滚"] {
            let d = folk.adjustFlash(raw)
            let p = Piece(id: 1, direction: d, viaFlash: true).flashPrompt()
            check(p.bpm == 96 && p.duration == 24 && p.planCaption?.contains("hard rock.") == true)
            check(!p.caption.contains("民谣") && d.sessionOnly)
        }
        for raw in ["不是快一点，是躁一点", "不是快一点是躁一点", "躁一点但不要加快", "不是更快是更猛"] {
            let d = metal.adjustFlash(raw)
            check(d.targetBPM == 118 && d.intensity == .pushed && d.sessionOnly)
            check(MusicTrait.band(in: MusicTrait.learnable(from: d.request)) == .metal)
            let e = folk.adjustFlash(raw)
            check(e.targetBPM == 96 && MusicTrait.band(in: MusicTrait.learnable(from: e.request)) == .rock)
        }
        for raw in ["不是躁一点，是快一点", "不是轻，是快一点"] {
            let d = folk.adjustFlash(raw)
            check(d.targetBPM == 102 && d.intensity == nil && d.sessionOnly)
        }
        for raw in ["不要轻快", "别轻快一点", "不要变轻快", "歌名叫《不是快一点，是躁一点》", "副歌躁一点", "生成快一点"] {
            let d = folk.adjustFlash(raw)
            check(d.targetBPM == 96 && !Direction.requestsBand(d.request) && d.intensity == nil)
        }
        for raw in ["歌名叫《摇滚》，躁一点", "歌词是「不要摇滚」，躁一点", "副歌摇滚，躁一点"] {
            let d = metal.adjustFlash(raw)
            check(d.intensity == .pushed && MusicTrait.band(in: MusicTrait.learnable(from: d.request)) == .metal)
        }
        for i in 0..<14 {
            let force = folk.adjustFlash("我要的是更重，不是更快")
            let p = Piece(id: i, direction: force, viaFlash: true).flashPrompt()
            check(force.intensity == .pushed && p.bpm == 96 && !p.caption.contains("gentle accordion"))
        }
        print("PASS spoken genre contrasts, tempo vs force, lexical and quoted boundaries.")
    }

    static func main() {
        scopedSingerEdits()
        spokenSingerEdits()
        spokenTempoContrast()
        bandRotation()
        narrowStyleChanges()
        filledBandPlans()
        spokenBandStyles()
        bandIntensity()
        spokenBandCorrections()
        bandStyles()
        lengthChanges()
        aceParameters()
        instrumentChanges()
        sectionChanges()
        singleTrackEdits()
        recordingTurns()
        for text in ["这首不喜欢", "我不喜欢这首", "今天别再放这首", "这次不要再播这首歌",
                     "我不喜欢这首歌", "这首歌我不喜欢", "今天先别放这首歌", "别再播放这首",
                     "I don't like this song.", "这次以后别再放这首"] {
            check(MusicInstruction(text).recordingRule == .avoid)
        }
        for text in ["以后别再放这首", "以后不要再播这首", "以后不要自动播放这首", "这首以后别放了",
                     "以后别放这首", "以后别播这首", "以后不要播放这首歌", "这首歌以后别放了",
                     "以后不要再播放这首歌", "以后不要自动播放这首歌", "Never play this track again!"] {
            check(MusicInstruction(text).recordingRule == .remember)
        }
        for text in ["这首可以再放了", "恢复自动播放这首", "Allow this song again."] {
            check(MusicInstruction(text).recordingRule == .allow)
        }
        for text in ["歌名叫这首不喜欢", "这首不要钢琴", "以后不要爵士", "不要把这首删掉",
                     "主题是以后别再放这首", "这首不喜欢鼓点", "别放这种风格", "我喜欢这首"] {
            check(MusicInstruction(text).recordingRule == nil)
        }
        for text in ["今天先别放这种", "先别放这种风格", "这次不想听这种曲风"] {
            check(MusicInstruction(text).styleChange?.action == .avoidPlaying)
        }
        print("PASS exact recording, temporary genre, explicit scope, restore, title and instrument boundaries.")
        for word in ["换个风格", "换换口味", "换种曲风", "下一首换一种风格吧", "请再换一个风格",
                     "这次换个曲风！", "别老是这个风格", "try a different genre", "Change the style."] {
            check(MusicInstruction(word).styleChange?.adjustments == "")
            check(MusicInstruction(word).styleChange?.action == .choose)
        }
        for word in ["不要换风格", "歌名叫换个风格", "主题是换换口味", "歌词是“换个风格”",
                     "记住我喜欢爵士", "换成摇滚", "don't change the genre", "title is try a different style"] {
            check(MusicInstruction(word).styleChange == nil)
        }
        check(MusicInstruction("换个风格，别用鼓，72 BPM").styleChange?.adjustments == "别用鼓，72 BPM")
        check(MusicInstruction("这次换换口味不要摇滚").styleChange?.adjustments == "不要摇滚")
        check(MusicInstruction("换个风格 78 BPM").styleChange?.adjustments == "78 BPM")
        check(MusicInstruction("爵士，换个风格").styleChange?.action == .choose)
        check(MusicInstruction("换个风格，爵士").styleChange?.action == .named)
        for text in ["再换一个", "再换一种", "这次再换一个吧", "Try another one."] {
            check(MusicInstruction(text).styleChange?.action == .again)
            check(MusicInstruction(text).styleChange?.adjustments == "")
        }
        for text in ["还是刚才那个好", "换回上一个曲风", "换回刚才的风格", "Previous genre!"] {
            check(MusicInstruction(text).styleChange?.action == .previous)
        }
        for text in ["再换一个主奏", "歌词是再换一个", "歌名叫还是刚才那个好", "主题是换回上一个曲风",
                     "Title is previous genre", "记住我喜欢民谣"] {
            check(MusicInstruction(text).styleChange == nil)
        }
        for text in ["换回上一个，别换回上一个", "不要换回上一个曲风", "还是刚才那个好，不要换回刚才那个",
                     "再换一个，恢复默认", "再换一个，别换了"] {
            check(MusicInstruction(text).styleChange?.action == .cancel)
        }
        check(MusicInstruction("换回上一个曲风，改成古典").styleChange?.action == .named)
        check(MusicInstruction("再换一个，慢一点").styleChange?.adjustments == "慢一点")
        print("PASS contextual style replies, explicit overrides, negated returns and titles.")
        for veto in [MusicTrait.drums, .maleVoice, .rock] {
            let value = Direction().adjustFlash("爵士不要" + veto.title).adjustFlash("民谣风格")
            let parsed = MusicTrait.parse(value.request)
            check(parsed.excluded.union(parsed.rejectedSingers).contains(veto))
        }
        let compound = Direction().adjustFlash("爵士吉他主奏，钢琴伴奏，纯音乐")
        check(compound.adjustFlash("不要换风格") == compound)
        let newStyle = compound.adjustFlash("民谣风格")
        check(newStyle.request.contains("吉他主奏") && newStyle.request.contains("钢琴伴奏"))
        check(newStyle.request.contains("民谣风格") && !newStyle.request.contains("爵士"))
        print("PASS relative genre clauses, negations, titles, compound leads and backing.")
        mixComments()
        drumControls()
        bandMixCorrections()
        vocalForm()
        vocalBacking()
        themeBoundaries()
        voiceChoices()
        vocalEntrances()
        singingTechnique()
        spokenCorrections()
        roleEdits()
        sectionVoices()
        rotation()
        func song(_ direction: Direction, _ index: Int = 3) -> Piece {
            Piece(id: index, direction: direction, viaFlash: true)
        }
        let plain = Direction()
        let profile = Direction(feel: .brisk, request: "加入吉他，纯音乐")
        for i in 0..<36 {
            let blank = song(plain, i).flashPrompt()
            let restated = song(plain.adjustFlash("\(blank.bpm) BPM"), i).flashPrompt()
            check(blank == restated)
            let waltz = song(plain.adjustFlash("3/4 拍"), i).flashPrompt()
            check(waltz.caption.contains("3/4") && !waltz.caption.contains("four-beat"))
            let vocal = plain.adjustFlash("英文女声，80 BPM，4/4 拍，D 大调，24 秒")
            let recalled = Piece(id: i, direction: plain, viaFlash: true, personalization: vocal).flashPrompt()
            let faster = song(vocal.adjustFlash("今晚改成 100 BPM"), i).flashPrompt()
            check(recalled.caption.replacingOccurrences(of: "80 BPM", with: "100 BPM") == faster.caption)
            check(recalled.planCaption?.replacingOccurrences(of: "80 BPM", with: "100 BPM") == faster.planCaption)
            check(recalled.lyrics == faster.lyrics && recalled.seed == faster.seed)
        }
        for example in ["别保留歌词，男声", "歌名叫《歌词不变，换成男声》", "lyrics are \"keep the lyrics\""] {
            check(MusicInstruction(example).lyricEdit == nil)
        }
        check(MusicInstruction("保留这首的歌词，100 BPM").lyricEdit == "100 BPM")
        check(MusicInstruction("只改下一首，歌词不变，男声，之后照旧").lyricEdit == "男声")
        for request in ["按原词重唱", "用原词重新唱一遍", "把这首歌词唱完整", "sing the lyrics in full"] {
            let parsed = MusicInstruction(request)
            check(parsed.lyricDelivery == .complete && parsed.lyricEdit == "" && parsed.scope == .session)
        }
        for request in ["把歌词连起来唱", "用原词连着唱", "sing the original lyrics as one verse"] {
            let parsed = MusicInstruction(request)
            check(parsed.lyricDelivery == .continuous && parsed.lyricEdit == "" && parsed.scope == .session)
        }
        for request in ["这首没唱副歌", "这首少唱了两句", "这首的副歌没唱", "这首后两句没唱"] {
            let report = MusicInstruction.recordingTurn(request)
            check(report?.rule == .quality && report?.adjustment == nil)
        }
        for request in ["这首副歌没唱，把歌词连起来唱", "这首后两句没唱把歌词连起来唱"] {
            let report = MusicInstruction.recordingTurn(request)
            check(report?.rule == .quality && report?.adjustment == "把歌词连起来唱")
        }
        check(MusicInstruction.recordingTurn("这首没唱完，重唱一遍")?.adjustment == "按原词重唱")
        for command in ["不要重唱了", "不用重唱", "取消重唱", "别再按原词重唱", "cancel the retake"] {
            check(MusicInstruction.cancelsReprise(command))
            check(MusicInstruction(command).text.isEmpty && !MusicInstruction.cancelsSingleTrack(command))
        }
        check(!MusicInstruction.cancelsReprise("歌名叫《不要重唱了》"))
        for request in ["歌词是“按原词重唱”", "歌名叫《把歌词连起来唱》", "不要把歌词连起来唱", "歌词只唱一遍",
                        "这首没唱完？", "前奏不要人声", "不要按原词重唱", "别把歌词唱完整"] {
            check(MusicInstruction(request).lyricDelivery == nil)
        }
        let shortJazz = plain.adjustFlash("英文女声，爵士，96 BPM，3/4拍，G大调，24秒")
        let sourceJazz = Piece(id: 2, direction: shortJazz, viaFlash: true)
        let originalJazz = sourceJazz.flashPrompt()
        check(originalJazz.planCaption == nil && originalJazz.lyrics.contains("[Chorus]"))
        var retake = shortJazz
        retake.sessionOnly = true
        retake.lyricSheet = originalJazz.lyricSheet(for: sourceJazz)
        retake.lyricDelivery = .complete
        let newJazz = Piece(id: 4, direction: retake, viaFlash: true).flashPrompt()
        check(newJazz.planCaption?.contains("restrained jazz accompaniment") == true)
        check(newJazz.lyrics == originalJazz.lyrics && newJazz.language == "en" && newJazz.bpm == 96)
        retake.lyricDelivery = .continuous
        let joinedJazz = Piece(id: 5, direction: retake, viaFlash: true).flashPrompt()
        check(joinedJazz.planCaption == nil)
        check(joinedJazz.lyrics == originalJazz.lyrics.replacingOccurrences(of: "[Chorus]\n", with: ""))
        check(retake.lyricSheet?.words == originalJazz.lyrics && sourceJazz.flashPrompt() == originalJazz)
        print("PASS exact lyric retake, connected verse, complaint intent, titles and protected song structure.")
        print("PASS stable single-field prompt edits and explicit lyric references.")
        var automatic = Set<String>()
        for index in 0..<35 {
            let pick = Piece(id: index, direction: plain, viaFlash: true, personalization: profile)
            let plan = pick.flashPrompt()
            let direct = song(profile, index).flashPrompt()
            check(plan.caption == pick.flashPrompt().caption && plan.seed == pick.flashPrompt().seed)
            check(plan.bpm == 108 && plan.lyrics.isEmpty && plan.duration == direct.duration)
            check(MusicTrait.fromNote(plan.caption) == MusicTrait.fromNote(direct.caption))
            check(plan.caption != direct.caption)
            let edited = Piece(id: index, direction: Direction(feel: .brisk), viaFlash: true, personalization: profile)
            check(edited.flashPrompt().caption == direct.caption)
            automatic.insert(plan.caption)
        }
        check(automatic.count == 35)
        let settings = "英文女声唱海边，78 BPM，4/4，C大调，57秒"
        let selected = plain.adjustFlash(settings)
        for turn in ["前奏不要人声", "尾奏只听钢琴", "intro without vocals", "别唱毕业", "不唱生日", "不要唱毕业"] {
            let result = selected.adjustFlash(turn)
            check(result.vocalLanguage == .english && result.targetBPM == 78 && result.request.contains("海边"))
            for index in 0..<12 {
                let prompt = song(result, index).flashPrompt()
                check(prompt.caption.hasPrefix("Soft intimate female vocal in English") && !prompt.lyrics.isEmpty)
                check(!prompt.lyrics.contains("graduation") && !prompt.lyrics.contains("birthday"))
            }
        }
        check(song(selected.adjustFlash("别唱歌")).flashPrompt().lyrics.isEmpty)
        let chorusEdit = selected.adjustFlash("前奏不要人声，副歌再加鼓").adjustFlash("前奏加人声")
        check(!chorusEdit.request.contains("前奏不要人声") && chorusEdit.request.contains("副歌再加鼓"))
        check(chorusEdit.adjustFlash("快一点").request.contains("前奏加人声"))
        check(!chorusEdit.adjustFlash("纯音乐").request.contains("前奏加人声"))
        let songAgain = plain.adjustFlash("纯音乐").adjustFlash("改用粤语唱")
        check(songAgain.vocalLanguage == .cantonese && !song(songAgain, 0).flashPrompt().lyrics.isEmpty)
        check(song(selected.adjustFlash("改用粤语唱")).flashPrompt().caption.hasPrefix("Soft intimate female vocal in Cantonese"))
        let withIntro = plain.adjustFlash("钢琴主奏，吉他伴奏，120 BPM").adjustFlash("钢琴轻一点")
            .adjustFlash("前奏不要钢琴，副歌慢一点")
        check(withIntro.piano == .more && withIntro.pianoTouch == .soft && withIntro.bpm == 120)
        check(withIntro.request.contains("钢琴主奏") && withIntro.request.contains("前奏不要钢琴"))
        for text in ["记住我喜欢钢琴，今天不要钢琴", "今天不要钢琴，以后都喜欢钢琴"] {
            let edit = plain.adjustFlash(text)
            check(edit.sessionOnly && edit.piano == .off && MusicInstruction(text).mixed != nil)
            check(plain.applying(text)?.piano == .off)
        }
        check(MusicInstruction("记住我喜欢钢琴，今天不要钢琴，不要记住这次").mixed == nil)
        check(MusicInstruction("记住我喜欢钢琴，今天的月亮").scope == .preference)
        check(MusicInstruction("钢琴，今晚来点爵士").scope == .session)
        check(MusicInstruction("今晚纯音乐，72 BPM").scope == .session)
        check(MusicInstruction("今晚纯音乐，72 BPM").text == "纯音乐，72 BPM")
        check(MusicInstruction("not this genre for now").styleChange?.action == .avoidPlaying)
        check(MusicInstruction("歌名叫《not this genre for now》").styleChange == nil)
        for turn in ["记住我喜欢男声，今晚英文女声，72 BPM", "今晚英文女声，72 BPM，但记住我喜欢男声",
                     "记住我喜欢男声今晚英文女声，72 BPM"] {
            let edit = plain.adjustFlash(turn)
            let prompt = song(edit).flashPrompt()
            check(edit.sessionOnly && edit.vocalLanguage == .english)
            check(prompt.bpm == 72 && !prompt.lyrics.isEmpty && prompt.caption.hasPrefix("Soft intimate female vocal in English"))
            check(!prompt.caption.contains("今晚") && !prompt.caption.contains("记住"))
        }
        check(MusicInstruction("今天器乐").scope == .session)
        for turn in ["今晚试试女声", "今晚请换女声", "今晚可以试一下女声吗", "今天帮我换成女声",
                     "今晚能不能来点女声", "这首歌只想听女声", "今晚还是女声", "今晚继续女声"] {
            for input in ["记住我喜欢男声" + turn, turn + "但记住我喜欢男声"] {
                let parsed = MusicInstruction(input)
                check(parsed.mixed?.preference == "记住我喜欢男声" && parsed.mixed?.temporary == turn)
                let next = plain.adjustFlash(input)
                let prompt = song(next).flashPrompt()
                check(next.sessionOnly && prompt.caption.hasPrefix("Soft intimate female vocal"))
                check(!prompt.caption.contains("今晚") && !prompt.caption.contains("记住"))
            }
        }
        for turn in ["Tonight play female vocals", "today try female vocals", "tonight I want female vocals"] {
            let saved = "Remember I like male vocals"
            for input in [saved + " but " + turn, turn + ", " + saved] {
                check(MusicInstruction(input).mixed?.preference == saved)
                check(song(plain.adjustFlash(input)).flashPrompt().caption.hasPrefix("Soft intimate female vocal"))
            }
        }
        for subject in ["《今晚试试女声，记住我喜欢男声》", "歌名叫「副歌男声，恢复默认，90 BPM」",
                        "歌词是“今晚试试女声，换个风格，再慢一点”", "title is Tonight play jazz",
                        "关于今晚试试爵士的歌", "a song about tonight play jazz"] {
            let parsed = MusicInstruction(subject)
            check(parsed.scope == .automatic && !parsed.specifiesSession && parsed.styleChange == nil)
            check(!Direction.resets(subject))
            let edited = Direction(targetBPM: 68).adjustFlash(subject).adjustFlash("72 BPM")
            let take = song(edited, 2)
            let prompt = take.flashPrompt()
            check(prompt.bpm == 72 && prompt.lyrics.isEmpty && edited.request.contains(subject))
            check(prompt.caption.contains(subject) && prompt.planCaption == nil)
            check(MusicTrait.fromPiece(take).isDisjoint(with: [.maleVoice, .femaleVoice, .jazz]))
        }
        print("PASS spoken temporary edits, bilingual scope order, intact quoted titles, no song-title feedback")
        check(MusicInstruction("歌名叫《今晚纯音乐》").text == "歌名叫《今晚纯音乐》")
        check(MusicInstruction("记住我喜欢吉他，今天想听摇滚，以后都喜欢弦乐").mixed == nil)
        check(MusicInstruction("以后喜欢钢琴").scope == .preference)
        check(MusicInstruction("平时不喜欢鼓").scope == .preference)
        let negativePreference = MusicInstruction("平时不喜欢鼓")
        check(MusicTrait.preferences(negativePreference).excluded.contains(.drums))
        let rememberedNegative = MusicTrait.preferences(MusicInstruction("记住我不喜欢鼓"))
        check(rememberedNegative.excluded.contains(.drums) && !rememberedNegative.traits.contains(.drums))
        let englishNegative = MusicInstruction("remember that I don't like drums")
        check(englishNegative.scope == .preference && englishNegative.text == "don't like drums")
        let englishParsed = MusicTrait.preferences(englishNegative)
        check(englishParsed.excluded.contains(.drums) && !englishParsed.traits.contains(.drums))
        let englishPositive = MusicInstruction("remember that I love piano")
        check(englishPositive.scope == .preference && englishPositive.text == "piano")
        check(MusicTrait.preferences(englishPositive).traits.contains(.piano))
        let englishEnjoy = MusicInstruction("remember that I don't enjoy drums")
        check(englishEnjoy.scope == .preference && englishEnjoy.text == "don't like drums")
        check(MusicTrait.preferences(englishEnjoy).excluded.contains(.drums))
        let englishNoVoice = MusicTrait.preferences(MusicInstruction("remember that I don't want vocals"))
        check(englishNoVoice.traits.contains(.instrumental) && !englishNoVoice.traits.contains(.vocal))
        for (phrase, trait) in [("remember that I avoid strings", MusicTrait.strings),
                                ("remember that I never listen to rock", .rock)] {
            let instruction = MusicInstruction(phrase)
            check(instruction.scope == .preference)
            check(MusicTrait.preferences(instruction).excluded.contains(trait))
        }
        for (phrase, trait) in [("以后不要钢琴", MusicTrait.noPiano), ("以后别加鼓", .drums),
                                ("平时不听摇滚", .rock), ("平时不想要弦乐", .strings)] {
            let instruction = MusicInstruction(phrase)
            check(instruction.scope == .preference)
            let parsed = MusicTrait.preferences(instruction)
            check(parsed.excluded.contains(trait) || parsed.traits.contains(trait))
            if phrase == "平时不想要弦乐" { check(instruction.text == "不要弦乐") }
        }
        let mixedPreference = MusicInstruction("以后喜欢钢琴，今天不要钢琴")
        check(mixedPreference.scope == .session && mixedPreference.mixed?.preference == "以后喜欢钢琴" && mixedPreference.mixed?.temporary == "今天不要钢琴")
        print("PASS scope boundaries, singer and subject exclusions, section edits and explicit return to singing.")
        let removed = selected.adjustFlash("不要英文，78 BPM不要了，不用4/4，不要C大调，取消57秒")
        check(removed.requiresExactMatch && removed.vocalLanguage == nil && removed.targetBPM == nil)
        check(removed.meter == nil && removed.keyscale == nil && removed.targetSeconds == nil)
        check(removed.timesignature == 3 && removed.language == "zh" && removed.renderedKey != "C major")
        for index in 0..<24 {
            let plan = song(removed, index).flashPrompt()
            check(!plan.lyrics.isEmpty && plan.caption.contains("female") && plan.caption.contains("Mandarin Chinese"))
            check(plan.bpm != 78 && plan.duration != 57 && !plan.caption.contains("4/4"))
            check(!plan.caption.contains("English") && !plan.caption.contains("C major"))
        }
        check(removed.adjustFlash(settings) == selected)
        check(removed.adjustFlash("恢复默认") == plain)
        for subject in ["主题是恢复默认", "歌名叫取消调整", "写一首关于清除调整"] {
            let literal = selected.adjustFlash(subject)
            check(literal.request.contains(subject) && literal.targetBPM == 78 && literal != Direction())
        }
        check(Direction.resets("请恢复默认\n"))
        check(!Direction.resets("主题是恢复默认\n下一段"))
        for command in ["忘记这条养料", "忘记这条偏好", "forget this preference", "forget this memory", "forget this preference."] {
            check(MusicInstruction.forgetsLatest(command))
        }
        check(!MusicInstruction.forgetsLatest("忘记这条街的歌"))
        for command in ["清空听歌记忆", "清空记忆", "忘记所有养料", "forget all preferences", "clear listening memory"] {
            check(MusicInstruction.clearsMemory(command))
        }
        check(!MusicInstruction.clearsMemory("写一首关于清空记忆的歌"))
        for command in ["暂停记忆", "停止学习", "pause memory", "stop learning"] {
            check(MusicInstruction.pausesMemory(command))
        }
        for command in ["恢复记忆", "继续学习", "resume memory", "continue learning"] {
            check(MusicInstruction.resumesMemory(command))
        }
        check(!MusicInstruction.pausesMemory("写一首关于暂停记忆的歌"))
        check(!MusicInstruction.resumesMemory("写一首关于继续学习的歌"))
        check(MusicInstruction.memoryCommandStatus("暂停记忆") == "将暂停记录和使用偏好")
        check(MusicInstruction.memoryCommandStatus("forget this preference") == "将忘记最近一条养料")
        check(MusicInstruction.memoryCommandStatus("写一首关于暂停记忆的歌") == nil)
        for command in ["reset", "please restore defaults", "cancel changes", "clear adjustment", "go back to default"] {
            check(Direction.resets(command))
        }
        check(!Direction.resets("the song title is reset"))
        let other = selected.adjustFlash("不要120 BPM，no Cantonese，避免D大调")
        check(other.targetBPM == 78 && other.vocalLanguage == .english && other.renderedKey == "C major")
        let allLanguagesExcluded = selected.adjustFlash("no English").adjustFlash("不唱中文")
        check(song(allLanguagesExcluded).flashPrompt().lyrics.isEmpty && allLanguagesExcluded.language == nil)
        check(allLanguagesExcluded.adjustFlash("粤语").language == "zh")
        check(selected.adjustFlash("不要英文，改成粤语").vocalLanguage == .cantonese)
        check(plain.adjustFlash("不要超过90秒").request.contains("不要超过90秒"))
        check(plain.adjustFlash("副歌不要英文").excluded.languages.isEmpty)
        print("PASS rejected scalar settings, alternates, voice and theme retention, explicit re-enable and reset.")
        let temporary = plain.adjustFlash("今天只想听钢琴，舒缓一点")
        check(temporary.sessionOnly && temporary.requiresExactMatch && temporary.bpm == 60)
        check(temporary.adjustFlash("再慢一些").sessionOnly && temporary.adjustFlash("再慢一些").bpm == 54)
        check(temporary.adjustFlash("恢复默认") == plain)
        check(temporary.adjustFlash("记住我喜欢吉他") == plain.adjustFlash("吉他"))
        check(plain.adjustFlash("写一首关于今天的歌").request.contains("今天"))
        check(!plain.adjustFlash("今天的月亮，钢琴独奏").sessionOnly)
        check(plain.applying("不用记住，多加钢琴") == Direction(piano: .more, sessionOnly: true))
        check(plain.adjustFlash("just for now, only guitar").sessionOnly)
        check(plain.adjustFlash("记住我喜欢舒缓的钢琴，不要记住这次").sessionOnly)
        let solo = plain.adjustFlash("只要轻柔钢琴，不要鼓，72 BPM，纯音乐，24 秒")
        let guitar = solo.adjustFlash("只要轻柔吉他")
        check(solo.piano == .more && guitar.piano == nil && !guitar.request.contains("钢琴"))
        for i in 0..<12 {
            let plan = song(temporary, i).flashPrompt()
            check(plan.lyrics.isEmpty && !plan.caption.contains("今天"))
            for instrument in ["钢琴", "吉他"] {
                let request = "只要轻柔" + instrument + "，不要鼓，72 BPM，纯音乐，24 秒"
                let rendered = song(plain.adjustFlash(request), i).flashPrompt()
                check(rendered.lyrics.isEmpty && rendered.bpm == 72 && rendered.duration == 24)
                check(rendered.caption.contains("只要轻柔" + instrument) && rendered.caption.contains("不要鼓"))
                check(rendered.caption.hasPrefix("Solo acoustic piano") == (instrument == "钢琴"))
                check(!rendered.caption.contains("Prominent acoustic piano"))
            }
        }
        for phrase in ["钢琴独奏", "只要钢琴", "纯钢琴", "piano solo"] {
            check(song(plain.adjustFlash(phrase)).flashPrompt().caption.hasPrefix("Solo acoustic piano"))
        }
        for phrase in ["钢琴主奏，弦乐伴奏", "只要钢琴和女声", "副歌换成钢琴独奏", "多加钢琴"] {
            check(!song(plain.adjustFlash(phrase)).flashPrompt().caption.hasPrefix("Solo acoustic piano"))
        }
        print("Scope stripping, multi-turn isolation, instrumental solos, timbre with explicit BPM and duration passed.")
        for roles in ["钢琴主奏，小提琴伴奏", "钢琴主奏小提琴伴奏"] {
            let pair = plain.adjustFlash(roles)
            check(pair.request.contains("钢琴主奏") && pair.request.contains("小提琴伴奏"))
            let removed = pair.adjustFlash("不要小提琴")
            check(removed.piano == .more && removed.request.contains("钢琴主奏"))
            check(removed.request.contains("不要小提琴") && !removed.request.contains("小提琴伴奏"))
            check(!MusicTrait.fromNote(removed.request).contains(.strings))
            let exchanged = pair.adjustFlash("换成小提琴主奏，钢琴伴奏")
            check(exchanged.piano == .less && exchanged.request.contains("小提琴主奏"))
            check(!exchanged.request.contains("钢琴主奏") && !exchanged.request.contains("小提琴伴奏"))
            check(MusicTrait.pianoAccompanies(exchanged.request))
            check(!song(exchanged).flashPrompt().caption.contains("Prominent acoustic piano"))
        }
        let strings = plain.adjustFlash("大提琴主奏，小提琴伴奏").adjustFlash("不要小提琴")
        check(strings.request.contains("大提琴主奏") && !strings.request.contains("小提琴伴奏"))
        let duet = plain.adjustFlash("钢琴独奏，不要鼓，72 BPM").adjustFlash("加点吉他")
        check(duet.piano == .more && duet.bpm == 72 && duet.request.contains("不要鼓"))
        check(!duet.request.contains("独奏") && duet.request.contains("吉他") && duet.request.contains("钢琴主奏"))
        check(song(duet).flashPrompt().lyrics.isEmpty && !song(duet).flashPrompt().caption.contains("unaccompanied"))
        let again = duet.adjustFlash("换成钢琴独奏")
        check(again.request.contains("不要鼓") && !again.request.contains("吉他"))
        check(song(again).flashPrompt().caption.hasPrefix("Solo acoustic piano"))
        let accompanied = plain.adjustFlash("只有吉他").adjustFlash("加点钢琴")
        check(accompanied.piano == .less && accompanied.request.contains("吉他主奏"))
        check(!accompanied.request.contains("只有") && MusicTrait.pianoAccompanies(accompanied.request))
        let sung = plain.adjustFlash("钢琴独奏").adjustFlash("加上女声")
        check(!sung.request.contains("独奏") && !song(sung).flashPrompt().lyrics.isEmpty)
        check(sung.piano == .less && MusicTrait.pianoAccompanies(sung.request))
        print("PASS lead and backing parts, independent strings, expanding a solo and returning to solo.")
        let calm = plain.adjustFlash("舒缓一点，多加钢琴，不要人声")
        let jazz = calm.adjustFlash("换成爵士")
        check(jazz.piano == .more && jazz.feel == .calm)
        check(song(jazz).flashPrompt().lyrics.isEmpty)
        check(song(jazz).flashPrompt().caption.contains("爵士"))
        check(jazz.adjustFlash("换成爵士") == jazz)
        let noRock = jazz.adjustFlash("不要摇滚")
        check(noRock.request.contains("爵士") && noRock.request.contains("不要摇滚"))
        check(!noRock.adjustFlash("改成摇滚").request.contains("爵士"))
        check(!noRock.adjustFlash("改成摇滚").request.contains("不要摇滚"))
        check(!jazz.adjustFlash("不要爵士").request.contains("换成爵士"))
        let resetTempo = plain.adjustFlash("舒缓的爵士").adjustFlash("恢复速度")
        check(resetTempo.feel == nil && resetTempo.request.contains("爵士") && !resetTempo.request.contains("舒缓"))
        check(song(plain.adjustFlash("禁止人声")).flashPrompt().lyrics.isEmpty)
        let singer = jazz.adjustFlash("来点女声")
        check(!singer.request.contains("不要人声") && singer.request.contains("爵士"))
        check(song(singer, 0).flashPrompt().caption.hasPrefix("Soft intimate female vocal"))
        check(!song(singer, 0).flashPrompt().lyrics.isEmpty)
        let male = singer.adjustFlash("男声演唱，换成民谣，来点吉他，轻快些")
        check(!male.request.contains("爵士") && !male.request.contains("女声"))
        check(male.piano == .more && male.feel == .brisk)
        check(song(male).flashPrompt().caption.hasPrefix("Soft intimate male vocal"))
        let quiet = male.adjustFlash("只要纯音乐，去掉吉他")
        check(quiet.request.contains("民谣") && !quiet.request.contains("来点吉他"))
        check(!quiet.request.contains("男声") && song(quiet).flashPrompt().lyrics.isEmpty)
        check(quiet.adjustFlash("恢复默认") == plain)
        check(quiet.adjustFlash("取消调整，换成爵士") == plain.adjustFlash("换成爵士"))
        check(plain.applying("生日快乐") == nil)
        let mixed = plain.adjustFlash("雨后的街角，舒缓的爵士女声").adjustFlash("轻快些，纯音乐")
        check(mixed.feel == .brisk && !mixed.request.contains("舒缓"))
        check(mixed.request.contains("爵士") && mixed.request.contains("雨后的街角"))
        check(song(mixed).flashPrompt().lyrics.isEmpty)
        check(song(mixed.adjustFlash("female vocals"), 4).flashPrompt().caption.hasPrefix("Soft intimate female vocal"))
        let instrumental = plain.adjustFlash("instrumental").adjustFlash("jazz").adjustFlash("more guitar")
        check(song(instrumental).flashPrompt().lyrics.isEmpty)
        check(MusicTrait.fromNote(instrumental.request) == [.instrumental, .guitar, .jazz])
        check(!song(plain.adjustFlash("只要纯音乐").adjustFlash("来点女声"), 0).flashPrompt().lyrics.isEmpty)
        let many = (1...5).reduce(plain) { prior, i in prior.adjustFlash(String(repeating: "雨", count: 95) + String(i)) }
        check(many.request.count <= 300 && many.request.hasSuffix("5") && !many.request.contains("1"))
        print("Multi-turn requests, voice and style changes, compound details, reset and length bound passed.")

        for phrase in ["取消钢琴", "钢琴不要了", "不想要钢琴", "不要钢琴", "without piano"] {
            let removed = plain.adjustFlash("突出钢琴").adjustFlash(phrase)
            check(removed.piano == .off && plain.applying(phrase)?.piano == .off)
            check(!song(removed).flashPrompt().caption.contains("Prominent acoustic piano"))
        }
        check(plain.adjustFlash("多加钢琴不要鼓点").piano == .more)
        check(plain.adjustFlash("不要鼓点和快速跑动").feel == nil)
        let slower = calm.adjustFlash("再慢一点")
        check(slower.bpm < calm.bpm && slower.piano == .more)
        check(slower.adjustFlash("恢复速度").targetBPM == nil)
        let fast = plain.adjustFlash("120 BPM，爵士，90秒")
        let slow = plain.adjustFlash("52 BPM，3/4拍")
        for edit in ["快一点", "节奏快些", "速度快一些", "faster"] {
            let updated = fast.adjustFlash(edit)
            check(updated.bpm == 126 && updated.targetSeconds == 90 && updated.request.contains("爵士"))
            check(updated.adjustFlash("慢一点").bpm == 120)
        }
        for edit in ["慢一点", "稍慢些", "慢一些", "slower"] {
            let updated = slow.adjustFlash(edit)
            check(updated.bpm == 46 && updated.meter == "3/4" && song(updated).flashPrompt().bpm == 46)
            check(updated.adjustFlash(edit).bpm == 40)
        }
        check(plain.adjustFlash("32 BPM").adjustFlash("慢点").bpm == 32)
        check(plain.adjustFlash("299 BPM").adjustFlash("快点").bpm == 300)
        check(fast.adjustFlash("不要快一点").bpm == 120)
        check(fast.adjustFlash("副歌慢一点").bpm == 120)
        check(fast.adjustFlash("快一点到132 BPM").bpm == 132)
        check(plain.adjustFlash("轻快一点").bpm == 108)
        let sections = plain.adjustFlash("先慢后快，副歌再进钢琴")
        check(sections.piano == nil && sections.feel == nil)
        check(song(sections).flashPrompt().caption.contains("先慢后快，副歌再进钢琴"))
        let shape = plain.adjustFlash("96 BPM").adjustFlash("120 BPM，3/4拍，D小调，90秒，后半段换节奏")
        check(shape.timesignature == 3 && shape.keyscale == "D minor" && shape.requiresExactMatch)
        let shape2 = shape.adjustFlash("改成6/8拍，B♭ major，2分钟")
        check(shape2.timesignature == 6 && shape2.keyscale == "B♭ major" && shape2.targetSeconds == 120)
        check(shape2.adjustFlash("恢复默认") == plain)
        for index in 0..<12 {
            let plan = song(shape, index).flashPrompt()
            check(plan.bpm == 120 && plan.duration == 90 && plan.caption.contains("3/4"))
            check(!plan.caption.contains("96 BPM") && !plan.caption.contains("4/4"))
            for phrase in ["只要钢琴", "只有吉他", "纯钢琴", "钢琴独奏"] {
                check(song(plain.adjustFlash(phrase),index).flashPrompt().lyrics.isEmpty)
            }
        }
        let light = plain.adjustFlash("有旋律的轻音乐，乐器可以丰富但别抢拍")
        let quietPlan = song(light).flashPrompt()
        check(quietPlan.caption.contains("hummable") && quietPlan.caption.contains("unobtrusive"))
        check(quietPlan.useScore)
        check(!quietPlan.caption.contains("syncopated"))
        let english = plain.adjustFlash("英文女声唱太空旅行")
        let changedVocal = english.adjustFlash("改成男声")
        check(changedVocal.request.contains("太空旅行") && !changedVocal.request.contains("女声"))
        check(changedVocal.language == "en" && song(changedVocal).flashPrompt().caption.hasPrefix("Soft intimate male vocal"))
        let campus = plain.adjustFlash("女声唱校园")
        let beach = campus.adjustFlash("改成海边")
        check(beach.request.contains("女声") && !beach.request.contains("校园") && beach.request.contains("海边"))
        let exclude = campus.adjustFlash("不要毕业")
        check(exclude.request.contains("女声") && !exclude.request.contains("校园") && exclude.request.contains("不要毕业"))
        check(exclude.adjustFlash("唱校园").request.contains("校园") && !exclude.adjustFlash("唱校园").request.contains("不要毕业"))
        check(beach.adjustFlash("不要毕业").request.contains("海边"))
        let chinese = plain.adjustFlash("中文男声唱夏日校园")
        check(english.language == "en" && chinese.language == "zh")
        check(english.adjustFlash("换成纯音乐").vocalLanguage == nil)
        let engSong = song(english)
        check(engSong.flashPrompt().lyrics.contains("spaceship"))
        check(engSong.flashPrompt().caption.contains("in English"))
        check(!engSong.flashPrompt().caption.contains("Mandarin"))
        check(engSong.title != song(chinese).title && song(chinese).flashPrompt().lyrics.contains("放学铃"))
        check(song(english.adjustFlash("换成粤语")).flashPrompt().caption.contains("Cantonese"))
        for (cue, allowed) in [
            ("英文女声唱太空旅行", ["spaceship"]),
            ("中文男声唱夏日校园", ["放学铃"]),
            ("粤语女声唱海边", ["沙滩", "白帆", "拖鞋"]),
            ("中文女声唱雪夜", ["雪", "冬日"]),
            ("中文女声唱海边，不要毕业", ["沙滩", "白帆", "拖鞋"])
        ] {
            let request = plain.adjustFlash(cue)
            let songs = (0..<120).map { song(request, $0) }
            let texts = songs.map { $0.flashPrompt().lyrics }
            check(texts.allSatisfy { text in allowed.contains(where: text.contains) })
            check(Set(texts).count == texts.count && Set(songs.prefix(12).map(\.title)).count == 12)
        }
        let open = plain.adjustFlash("有旋律的轻音乐，乐器可以丰富但别抢拍，72 BPM")
        let variations = (0..<35).map { song(open, $0).flashPrompt() }
        check(Set(variations.map(\.caption)).count == 35)
        check(variations.allSatisfy { $0.lyrics.isEmpty && $0.bpm == 72 && $0.caption.contains("unobtrusive") })
        let restricted = open.adjustFlash("只听钢琴，不要弦乐")
        check((0..<35).allSatisfy { song(restricted, $0).flashPrompt().caption.hasPrefix("Solo acoustic piano") })
        let backing = plain.adjustFlash("吉他主奏，钢琴伴奏，纯音乐")
        for extra in ["长笛伴奏", "再加手风琴伴奏", "萨克斯伴奏"] {
            let larger = song(plain.adjustFlash("吉他主奏，钢琴伴奏，" + extra + "，纯音乐")).flashPrompt()
            check(larger.caption.contains(extra) && larger.planCaption == nil)
            check(!larger.caption.lowercased().contains("two players"))
        }
        let lyrical = song(plain.adjustFlash("纯音乐，旋律优美")).flashPrompt()
        check(lyrical.useScore && lyrical.planCaption?.contains("hummable") == true)
        check(!backing.label.contains("钢琴少些"))
        check(song(backing).flashPrompt().caption.contains("piano accompanies"))
        check(!song(backing).flashPrompt().caption.contains("distant piano"))
        let leadPair = open.adjustFlash("吉他主奏，钢琴伴奏，不要弦乐，纯音乐")
        check(leadPair.request.contains("不要弦乐"))
        let pairCaption = song(leadPair).flashPrompt().caption
        check(pairCaption.hasPrefix("Fingerstyle acoustic guitar") && pairCaption.contains("piano accompanies"))
        check(!pairCaption.contains("弦乐") && !pairCaption.contains("cello") && !pairCaption.contains("violin"))
        check(song(leadPair.adjustFlash("电吉他主奏")).flashPrompt().caption.hasPrefix("Clean electric guitar"))
        check(song(leadPair.adjustFlash("长笛主奏")).flashPrompt().caption.hasPrefix("Solo flute melody"))
        for extra in ["副歌再加鼓", "萨克斯也要", "爵士", "再加贝斯"] {
            let expanded = song(leadPair.adjustFlash(extra)).flashPrompt().caption
            check(!expanded.contains("just two players") && expanded.contains("不要弦乐"))
        }
        let reversed = song(leadPair.adjustFlash("改成钢琴主奏，吉他伴奏")).flashPrompt().caption
        check(!reversed.contains("Fingerstyle acoustic guitar") && !reversed.contains("piano accompanies"))
        check(reversed.hasPrefix("Piano-led instrumental"))
        check(reversed.contains("guitar accompanies the piano") && !reversed.contains("only in its rests"))
        check(!song(leadPair.adjustFlash("主伴奏互换，去掉吉他")).flashPrompt().caption.contains("guitar accompanies"))
        check(pairCaption.contains("each downbeat") && !pairCaption.contains("only in its rests"))
        let louder = leadPair.adjustFlash("钢琴多一点")
        let softer = louder.adjustFlash("钢琴再轻一点")
        check(louder != leadPair && softer != louder && softer != leadPair)
        check(louder.adjustFlash("钢琴多一点") == louder)
        check(softer.adjustFlash("再多一点钢琴") == louder)
        for (direction, detail) in [(leadPair, "each downbeat"), (louder, "fuller"), (softer, "each phrase")] {
            check(direction.piano == .less && direction.requiresExactMatch)
            check(direction.request.contains("吉他主奏") && direction.request.contains("不要弦乐"))
            let prompt = song(direction).flashPrompt()
            check(prompt.caption.contains(detail) && prompt.caption.contains("piano accompanies"))
            check(prompt.caption.hasPrefix("Fingerstyle acoustic guitar") && !prompt.caption.contains("弦乐"))
            check(!prompt.caption.contains("Prominent acoustic piano") && !prompt.caption.contains("distant piano"))
        }
        let newLead = softer.adjustFlash("换成长笛主奏")
        let changed = song(newLead).flashPrompt().caption
        check(changed.hasPrefix("Solo flute melody") && changed.contains("each phrase") && !changed.contains("吉他"))
        let muted = newLead.adjustFlash("钢琴伴奏不要了")
        check(muted.piano == .off && !song(muted).flashPrompt().caption.contains("piano accompanies"))
        let restored = muted.adjustFlash("加点钢琴")
        check(restored.piano == .less && song(restored).flashPrompt().caption.contains("each downbeat"))
        let openPair = plain.adjustFlash("lead electric guitar, piano accompaniment")
        for i in [0, 3, 7, 10] {
            let openPlan = song(openPair.adjustFlash("more piano, jazz"), i).flashPrompt()
            check(openPlan.lyrics.isEmpty && openPlan.caption.hasPrefix("Clean electric guitar"))
            check(openPlan.caption.contains("fuller") && openPlan.caption.contains("jazz"))
            check(!openPlan.caption.contains("just two players"))
        }
        let vocalPair = song(openPair.adjustFlash("女声演唱，钢琴伴奏轻一点"), 0).flashPrompt()
        check(!vocalPair.lyrics.isEmpty && vocalPair.caption.hasPrefix("Soft intimate female vocal"))
        check(vocalPair.caption.contains("each phrase") && !vocalPair.caption.contains("just two players"))
        let cello = song(plain.adjustFlash("主奏换成大提琴，钢琴伴奏"), 3).flashPrompt()
        check(cello.lyrics.isEmpty && cello.caption.hasPrefix("Cello-led instrumental"))
        let chorus = song(plain.adjustFlash("副歌用吉他主奏，副歌钢琴伴奏"), 0).flashPrompt()
        check(!chorus.caption.hasPrefix("Fingerstyle") && !chorus.caption.contains("each downbeat"))
        let remaining = plain.adjustFlash("吉他主奏，钢琴伴奏").adjustFlash("去掉吉他")
        check(remaining.request.contains("钢琴伴奏") && !remaining.request.contains("吉他主奏"))
        check(remaining.adjustFlash("恢复默认") == plain)
        let singers = remaining.adjustFlash("主歌男声，副歌女声")
        let femaleChorus = remaining.adjustFlash("副歌女声")
        for i in 0..<12 {
            check(song(remaining, i).flashPrompt().lyrics.isEmpty)
            let mixed = song(singers, i).flashPrompt()
            check(!mixed.lyrics.isEmpty && mixed.caption.contains("主歌男声，副歌女声"))
            check(mixed.caption.contains("female and male vocals") && !mixed.caption.hasPrefix("Soft intimate"))
            let section = song(femaleChorus, i)
            check(section.flashPrompt().caption.contains("female vocal") && !section.flashPrompt().caption.contains(" male vocal"))
            check(MusicTrait.fromPiece(section).isDisjoint(with: [.maleVoice, .femaleVoice]))
        }
        check(song(remaining.adjustFlash("再加吉他主奏")).flashPrompt().caption.hasPrefix("Fingerstyle acoustic guitar"))
        check(song(remaining.adjustFlash("换成女声")).flashPrompt().caption.contains("female vocal"))
        check(song(remaining.adjustFlash("换成粤语唱")).flashPrompt().caption.contains("Cantonese Chinese"))
        check(!song(plain.adjustFlash("不要吉他")).flashPrompt().lyrics.isEmpty)
        print("PASS lead removal, restored lead, explicit singer, language and section-local voice changes.")
        print("PASS role-preserving piano dynamics, lead changes, removals, explicit singers and section scope.")
        for role in ["只听钢琴", "钢琴独奏", "piano solo", "钢琴主奏，小提琴伴奏", "lead piano, guitar accompaniment"] {
            let featured = plain.adjustFlash(role + "，不要鼓，72 BPM")
            let soft = featured.adjustFlash("钢琴轻一点")
            let firm = soft.adjustFlash("钢琴更明显")
            check(soft != featured && firm != soft && soft == firm.adjustFlash("钢琴再轻一点"))
            check(soft.request == featured.request && firm.request == featured.request)
            check(soft.piano == .more && soft.bpm == 72 && soft.label != firm.label)
            check(soft.adjustFlash("钢琴轻一点") == soft)
            check(featured.adjustFlash("钢琴柔和一点") == soft)
            check(soft.adjustFlash("再慢一点").bpm == 66)
            check(soft.adjustFlash("去掉钢琴").piano == .off)
            check(soft.adjustFlash("恢复默认") == plain)
            let changedLead = soft.adjustFlash("换成长笛主奏")
            check(!song(changedLead).flashPrompt().caption.contains("soft touch"))
            for i in [0, 3, 7, 10] {
                let plan = song(soft, i).flashPrompt()
                check(plan.lyrics.isEmpty && plan.caption.contains("soft touch"))
                check(plan.caption.hasPrefix(role.contains("伴奏") || role.contains("accompaniment")
                    ? "Piano-led instrumental" : "Solo acoustic piano"))
                check(!plan.caption.contains("Guitar-led") && !plan.caption.contains("distant piano"))
                check(song(firm, i).flashPrompt().caption.contains("firmer touch"))
            }
        }
        let original = plain.adjustFlash("钢琴主奏，吉他伴奏，72 BPM，不要鼓，纯音乐")
        for edit in ["主奏和伴奏互换", "主伴奏对调一下", "交换主次", "swap lead and backing"] {
            let swapped = original.adjustFlash(edit)
            check(swapped.piano == .less && swapped.bpm == 72 && swapped.request.contains("不要鼓"))
            check(swapped.request.contains("吉他主奏") && swapped.request.contains("钢琴伴奏"))
            check(!swapped.request.contains("吉他伴奏") && !swapped.request.contains("钢琴主奏"))
            let plan = song(swapped).flashPrompt()
            check(plan.caption.hasPrefix("Fingerstyle acoustic guitar") && plan.caption.contains("piano accompanies"))
            check(plan.lyrics.isEmpty && swapped.adjustFlash(edit) == original)
        }
        let bowed = plain.adjustFlash("小提琴主奏，大提琴伴奏").adjustFlash("主次互换")
        check(bowed.request == "大提琴主奏，小提琴伴奏")
        let gentleLead = original.adjustFlash("钢琴轻一点")
        let gentleBacking = gentleLead.adjustFlash("主次互换")
        check(gentleBacking.request.contains("钢琴伴奏轻一点") && gentleBacking.pianoTouch == nil)
        check(gentleBacking.adjustFlash("主次互换") == gentleLead)
        for ambiguous in ["只听钢琴", "钢琴主奏", "钢琴主奏，吉他伴奏，小提琴伴奏",
                          "钢琴主奏，吉他伴奏，萨克斯伴奏", "前奏钢琴主奏，吉他伴奏"] {
            let unchanged = plain.adjustFlash(ambiguous)
            check(unchanged.adjustFlash("主奏和伴奏互换") == unchanged)
        }
        check(original.adjustFlash("不要互换主次") == original)
        print("PASS relative tempo direction, featured piano dynamics, unambiguous lead and backing swaps.")
        print("PASS stable themes, three languages, 120 distinct texts per theme, open and constrained arrangements.")
        print("PASS negation, relative edits, section scope, tempo, key, meter, duration, arrangements and lyric language.")

        check(Direction.fromTraits([]) == nil)
        for tag in MusicTrait.allCases {
            guard let recipe = Direction.fromTraits([tag]) else { check(false); return }
            check(MusicTrait.fromPiece(song(recipe)).contains(tag) ||
                  (tag == .vocal && !song(recipe).flashPrompt().lyrics.isEmpty))
        }
        let blend: Set<MusicTrait> = [.guitar, .brisk, .jazz, .flute, .noPiano, .femaleVoice]
        let recipe = Direction.fromTraits(blend)!
        check(recipe == Direction.fromTraits(Set(blend.reversed())))
        check(recipe.piano == .off && recipe.feel == .brisk)
        check(blend.isSubset(of: MusicTrait.fromPiece(song(recipe))))
        check(song(Direction.fromTraits([.instrumental, .vocal, .maleVoice])!).flashPrompt().lyrics.isEmpty)
        check(Direction.fromTraits([.brisk, .calm]) == nil)
        let edited = recipe.adjustFlash("换成纯音乐，慢些")
        check(edited.feel == .calm && song(edited).flashPrompt().lyrics.isEmpty)
        check(edited.request.contains("爵士") && edited.request.contains("笛"))
        print("All trait-only directions, deterministic cue ordering, conflicts and subsequent overrides passed.")

        let voices = (0..<30).map { song(singer, $0).flashPrompt().lyrics }
        check(Set(voices).count == 30 && !voices.contains(""))
        let fresh = (0..<120).map { song(plain, $0).flashPrompt() }
        let lyrics = fresh.map(\.lyrics).filter { !$0.isEmpty }
        check(lyrics.count == 30 && Set(lyrics).count == lyrics.count)
        check(fresh.allSatisfy { (55...60).contains($0.duration) })
        check(Set((0..<72).map { song(plain, $0).title }).count == 72)
        check(song(singer, 4).flashPrompt() == song(singer, 4).flashPrompt())
        print("72 distinct titles, 30 original verses, rotation and stable retries passed.")
        spokenQuantities()
    }

    private static func rotation() {
        func request(_ text: String, index: Int) -> Piece {
            Piece(id: index, direction: Direction().adjustFlash(text), viaFlash: true)
        }
        // Count musical instructions separately from the random sampler seed.
        for cue in ["吉他主奏，钢琴伴奏", "只听钢琴", "只听吉他", "舒缓的纯音乐",
                    "爵士，纯音乐", "民谣风格，纯音乐", "纯音乐，不要钢琴，不要鼓", "女声"] {
            let text = cue + "，72 BPM，3/4拍，D小调，57秒"
            let pieces = (0..<120).map { request(text, index: $0) }
            let plans = pieces.map { $0.flashPrompt() }
            check(plans.allSatisfy { $0.bpm == 72 && $0.duration == 57 && $0.caption.contains("3/4") })
            check(plans.allSatisfy { $0.lyrics.isEmpty == (cue != "女声") })
            check(Set(plans.map(\.caption)).count == plans.count)
            if cue == "吉他主奏，钢琴伴奏" {
                check(plans.allSatisfy { $0.caption.hasPrefix("Fingerstyle acoustic guitar") &&
                    $0.caption.contains("piano accompanies") && !$0.caption.contains("percussion") })
            } else if cue == "只听吉他" {
                check(plans.allSatisfy { $0.caption.contains("unaccompanied acoustic guitar") })
            } else if cue.contains("不要") {
                check(pieces.allSatisfy {
                    MusicTrait.fromPiece($0).isDisjoint(with: [.piano, .sparsePiano, .drums, .strings, .guitar])
                })
            }
        }
        // Check coverage in every exploration phase. The automatic voice
        // marker and form can vary even when the same players return.
        var ensembles = Array(repeating: Set<String>(), count: 5)
        var tempo = [String: Set<Int>]()
        var voice = [String: Set<Bool>]()
        for i in 0..<120 {
            let plan = Piece(id: i, direction: Direction(), viaFlash: true).flashPrompt()
            let instrumental = plan.lyrics.isEmpty
            let phrases = plan.caption.components(separatedBy: ". ")
            let arrangement = phrases[instrumental ? 2 : 1]
            ensembles[i % 5].insert(arrangement)
            tempo[arrangement, default: []].insert(plan.bpm)
            voice[arrangement, default: []].insert(instrumental)
        }
        check(ensembles.allSatisfy { $0.count == 24 })
        check(tempo.count == 24 && tempo.values.allSatisfy { $0.count >= 3 })
        check(voice.count == 24 && voice.values.allSatisfy { $0.count == 2 })
        let oneSection = Direction().adjustFlash("主歌不要人声，副歌英文女声，海边，57秒")
        let lyrics = (0..<120).map { Piece(id: $0, direction: oneSection, viaFlash: true).flashPrompt().lyrics }
        check(Set(lyrics).count == 120)
        check(lyrics.allSatisfy { $0.contains("[Verse - Instrumental]\n[Chorus - Female Vocal, English]") })
        print("PASS fixed constraints across eight 120-take runs, all 24 ensembles per discovery phase, tempo, voice and single sung section.")
    }

    private static func sectionVoices() {
        let plain = Direction()
        let mixed = plain.adjustFlash("主歌普通话男声和钢琴，副歌英文女声和吉他")
        func piece(_ value: Direction, _ i: Int) -> Piece { Piece(id: i, direction: value, viaFlash: true) }
        func words(_ text: String, _ section: String) -> String {
            var selected = false
            var result = [String]()
            for line in text.split(separator: "\n") {
                if line.hasPrefix("[") { selected = line.hasPrefix("[" + section) }
                else if selected { result.append(String(line)) }
            }
            return result.joined(separator: " ")
        }
        let limited = mixed.adjustFlash("只在副歌唱")
        let edited = limited.adjustFlash("副歌改成粤语").adjustFlash("副歌换成男声")
        let moved = edited.adjustFlash("只在桥段唱")
        let again = plain.adjustFlash("女声演唱，只有副歌唱").adjustFlash("副歌不要人声")
        let generic = plain.adjustFlash("主歌不要女声").adjustFlash("只在主歌唱")
        let english = plain.adjustFlash("副歌不要人声").adjustFlash("只在副歌用英文唱")
        for i in [0, 3, 7, 10] {
            let one = piece(limited, i).flashPrompt()
            check(one.lyrics.contains("[Verse - Instrumental, Piano]\n[Chorus - Female Vocal, English, Guitar]"))
            check(one.language == "en" && !one.caption.contains("男声") && !words(one.lyrics,"Chorus").isEmpty)
            check(MusicTrait.fromPiece(piece(limited, i)) == [.vocal])
            let changed = piece(edited, i).flashPrompt()
            check(changed.lyrics.contains("[Verse - Instrumental, Piano]\n[Chorus - Male Vocal, Cantonese Chinese, Guitar]"))
            check(changed.language == "zh" && !changed.caption.contains("女声"))
            let bridge = piece(moved, i).flashPrompt()
            check(words(bridge.lyrics,"Verse").isEmpty && words(bridge.lyrics,"Chorus").isEmpty)
            check(!words(bridge.lyrics,"Bridge").isEmpty && !bridge.caption.contains("只在副歌"))
            let opened = piece(edited.adjustFlash("主歌也加女声"), i).flashPrompt()
            check(!words(opened.lyrics,"Verse").isEmpty && !words(opened.lyrics,"Chorus").isEmpty)
            check(!opened.caption.contains("只在副歌"))
            check(piece(again, i).flashPrompt().lyrics.isEmpty)
            check(piece(generic, i).flashPrompt().lyrics.contains("[Verse - Male Vocal, Mandarin Chinese]"))
            check(piece(english, i).flashPrompt().lyrics.contains("[Verse - Instrumental]\n[Chorus - Vocals, English]"))
            let guitar = piece(mixed.adjustFlash("只在副歌用吉他"), i).flashPrompt()
            check(!words(guitar.lyrics,"Verse").isEmpty && !words(guitar.lyrics,"Chorus").isEmpty)
        }
        let backing = plain.adjustFlash("主歌英文女声和大提琴伴奏，副歌粤语男声和吉他主奏")
            .adjustFlash("sing only in the chorus")
        check(backing.request.contains("主歌大提琴伴奏") && !backing.request.contains("女声"))
        check(piece(backing, 3).flashPrompt().lyrics.contains("[Verse - Instrumental, Cello]\n[Chorus - Male Vocal, Cantonese Chinese, Guitar]"))
        print("PASS exclusive vocals retain singer, language and backing across edits, allow moving, reopening and silencing.")
        for i in 0..<12 {
            let plan = piece(mixed, i).flashPrompt()
            check(plan.language == nil)
            check(plan.lyrics.contains("[Verse - Male Vocal, Mandarin Chinese, Piano]"))
            check(plan.lyrics.contains("[Chorus - Female Vocal, English, Guitar]"))
            check(words(plan.lyrics, "Verse").range(of: #"[一-龥]"#, options: .regularExpression) != nil)
            check(words(plan.lyrics, "Chorus").range(of: #"[A-Za-z]"#, options: .regularExpression) != nil)
            check(MusicTrait.fromPiece(piece(mixed, i)) == [.vocal])
            let sameLanguage = piece(mixed.adjustFlash("全曲用粤语唱"), i).flashPrompt()
            check(sameLanguage.language == "zh" && !sameLanguage.lyrics.contains("English"))
            check(sameLanguage.lyrics.contains("Male Vocal, Cantonese") && sameLanguage.lyrics.contains("Female Vocal, Cantonese"))
            let updated = mixed.adjustFlash("副歌改成男声")
            let revised = piece(updated, i).flashPrompt()
            check(revised.lyrics.contains("Male Vocal, English, Guitar") && !revised.lyrics.contains("Female Vocal"))
            let quiet = piece(mixed.adjustFlash("副歌不要人声"), i).flashPrompt()
            check(quiet.language == "zh" && !words(quiet.lyrics, "Verse").isEmpty && words(quiet.lyrics, "Chorus").isEmpty)
            check(quiet.lyrics.contains("[Chorus - Instrumental, Guitar]"))
            let none = piece(mixed.adjustFlash("全曲都不要人声"), i).flashPrompt()
            check(none.language == nil && none.lyrics.isEmpty && none.caption.contains("钢琴") && none.caption.contains("吉他"))
            for start in ["纯音乐", "只听钢琴", "男声演唱"] {
                let localized = plain.adjustFlash(start).adjustFlash("只在副歌唱")
                let plan = piece(localized, i).flashPrompt()
                check(!words(plan.lyrics, "Chorus").isEmpty && words(plan.lyrics, "Verse").isEmpty)
                check(!plan.caption.contains("No vocals") && !plan.caption.contains("unaccompanied"))
            }
            let dictated = plain.adjustFlash("主歌男声副歌女声").adjustFlash("副歌换成男声")
            check(!dictated.request.contains("女声") && dictated.request.contains("主歌男声"))
            let forbidden = piece(plain.adjustFlash("男声演唱，副歌不要男声"), i).flashPrompt()
            check(!forbidden.lyrics.contains("[Chorus - Male Vocal") && !forbidden.caption.hasPrefix("Soft intimate male"))
            let noMale = piece(plain.adjustFlash("不要男声"), i).flashPrompt()
            check(!noMale.caption.hasPrefix("Soft intimate male"))
            let localized = plain.adjustFlash("前奏纯音乐，主歌女声，副歌才加入鼓点，尾奏钢琴独奏")
            let text = piece(localized, i).flashPrompt().lyrics
            check(words(text,"Intro").isEmpty && words(text,"Outro").isEmpty)
            check(text.contains("[Chorus - Instrumental, Drums]") && !text.contains("Verse - Drums"))
            check(!MusicTrait.fromPiece(piece(localized, i)).contains(.drums))
        }
        print("PASS scoped singers, mixed languages, silent passages, no-comma dictation and changing one part of a compound request.")
    }

    private static func spokenQuantities() {
        let plain = Direction()
        let target = plain.adjustFlash("72 BPM，3/4拍，120秒")
        for words in ["每分钟72拍，四分之三拍，两分钟", "七十二拍每分钟，4分之3拍，2分钟",
                      "速度改成每分钟七十二拍，拍号用四分之三拍，时长两分钟",
                      "每分钟七十二拍四分之三拍两分钟"] {
            let direction = plain.adjustFlash(words)
            check(direction == target && direction.request.isEmpty)
            let plan = Piece(id: 0, direction: direction, viaFlash: true).flashPrompt()
            check(plan.bpm == 72 && plan.duration == 120 && plan.caption.contains("3/4"))
        }
        for words in ["一分半", "一分三十秒", "1分钟30秒", "一分30秒钟", "九十秒", "一分钟半"] {
            check(target.adjustFlash(words) == target.adjustFlash("90秒"))
        }
        let revised = target.adjustFlash("每分钟一百零八拍，八分之六拍，两分十五秒")
        check(revised == plain.adjustFlash("108 BPM，6/8，135秒"))
        check(revised.adjustFlash("再慢一点").bpm == 102)
        check(plain.adjustFlash("半分钟").targetSeconds == 30)
        check(plain.adjustFlash("七十二 BPM").targetBPM == 72)
        let removed = target.adjustFlash("不要每分钟七十二拍，别用四分之三拍，两分钟不要了")
        check(removed.targetBPM == nil && removed.meter == nil && removed.targetSeconds == nil)
        check(removed.excluded.tempos == [72] && removed.excluded.meters == ["3/4"] && removed.excluded.lengths == [120])
        check(removed.adjustFlash("每分钟七十二拍，四分之三拍，两分钟") == target)
        for words in ["副歌每分钟九十拍", "前奏八分之六拍", "尾奏三十秒", "写一首关于两分钟的故事",
                      "2分钟的故事", "不要超过一分半", "1分到2分钟", "九十到一百拍每分钟", "每分钟八十拍左右",
                      "一分钟75秒", "十一分钟", "每分钟一百二拍", "四分之四拍的回忆"] {
            let edit = target.adjustFlash(words)
            check(edit.targetBPM == 72 && edit.meter == "3/4" && edit.targetSeconds == 120)
            check(edit.request.contains(words))
        }
        print("PASS dictated Chinese tempo, meter and duration, combinations, corrections, exclusions, local sections and literal themes.")
    }
}
