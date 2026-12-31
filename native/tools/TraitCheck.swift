// swiftc -O native/{ACEControls,Direction,FlashPrompt,MusicPreview,MusicTraits,tools/TraitCheck}.swift -o /tmp/TraitCheck
import Foundation

@main struct TraitCheck {
    static func main() {
        var failures = 0
        func expect(_ traits: Set<MusicTrait>, _ expected: Set<MusicTrait>, _ label: String) {
            if traits != expected {
                failures += 1
                print(label, "got", traits.map(\.rawValue).sorted(), "expected", expected.map(\.rawValue).sorted())
            }
        }
        func note(_ text: String, _ wanted: Set<MusicTrait>) {
            expect(MusicTrait.fromNote(text), wanted, text)
        }
        for trait in MusicTrait.allCases { note(trait.cue, [trait]) }
        note("", [])
        note("恢复默认", [])
        note("适合早上听的音乐", [])
        note("多加一些钢琴，舒缓一点", [.piano, .calm])
        note("少一些鋼琴，節奏輕快點", [.sparsePiano, .brisk])
        note("清除调整", [])
        note("钢琴恢复原来的量", [])
        note("加几句女声演唱，爵士风格，去掉鼓点", [.femaleVoice, .jazz])
        note("不要钢琴，吉他多一点", [.noPiano, .guitar])
        note("不要去掉钢琴，别把人声拿掉", [.piano, .vocal])
        note("别去掉吉他，不要加钢琴", [.guitar, .noPiano])
        note("歌名叫别把钢琴拿掉", [])
        note("男声，人声别太大", [.maleVoice])
        note("男声来唱一首英文歌", [.maleVoice])
        note("男歌手演唱英文", [.maleVoice])
        note("不要唱英文歌", [])
        note("女声，人声轻一点", [.femaleVoice])
        note("quieter vocals", [])
        note("钢琴少一点，不要摇滚和鼓点，加小提琴", [.sparsePiano, .strings])
        note("吉他，还是不要吉他了，想听纯钢琴", [.instrumental, .piano])
        note("不加钢琴，不唱", [.noPiano, .instrumental])
        note("不听电子乐，想听女声唱歌", [.femaleVoice])
        note("生日快乐，给我鼓励", [])
        note("不要太多钢琴，别太快，无人声", [.sparsePiano, .calm, .instrumental])
        note("去掉人声，换成纯音乐，加长笛和贝斯", [.instrumental, .flute, .bass])
        note("不想听男声，来首民谣", [.folk])
        note("no piano, no vocals, no drums or strings", [.noPiano, .instrumental])
        note("More female vocals, less piano, fast jazz", [.femaleVoice, .sparsePiano, .brisk, .jazz])
        note("male singer with cello and electric guitar", [.maleVoice, .strings, .guitar])
        note("Nylon-string guitar accompanies the piano", [.guitar, .piano])
        note("Steel-string acoustic guitar and warm strings", [.guitar, .strings])
        note("Bass clarinet over widely spaced bass notes", [])
        note("Upright bass and a string quartet", [.bass, .strings])
        note("classical music without vocals", [.classical, .instrumental])
        note("brass instruments, rocket sounds", [])
        note("喜欢轻快的摇滚，不要电子音乐", [.brisk, .rock])
        note("钢琴不要了", [.noPiano])
        note("取消钢琴", [.noPiano])
        note("不想要钢琴", [.noPiano])
        note("钢琴少一点", [.sparsePiano])
        note("小提琴主奏，钢琴伴奏", [.strings, .sparsePiano])
        note("让钢琴只铺底", [.sparsePiano])
        note("钢琴主奏，吉他伴奏", [.piano, .guitar])
        note("不要钢琴伴奏", [.noPiano])
        note("钢琴伴奏不要了", [.noPiano])
        note("钢琴伴奏更明显", [.sparsePiano])
        note("钢琴再轻一点", [.sparsePiano])
        note("把钢琴音量调低", [.sparsePiano])
        note("钢琴不要太多", [.sparsePiano])
        note("钢琴再响一点", [.piano])
        note("quieter piano", [.sparsePiano])
        note("guitar lead, piano accompaniment", [.guitar, .sparsePiano])
        note("backing piano", [.sparsePiano])
        note("特别喜欢钢琴", [.piano])
        note("多加一些钢琴不要鼓点", [.piano])
        note("不要鼓点和快速跑动", [])
        note("不要鼓点和快速跑动，加入弦乐", [.strings])
        note("鼓点少一点", [.restrainedRhythm])
        note("减少鼓点", [.restrainedRhythm])
        note("鼓点再少一些", [.restrainedRhythm])
        note("鼓点清楚但别抢拍", [.drums, .restrainedRhythm])
        note("鼓点轻一点，突出鼓点", [.drums])
        note("只要一点点鼓", [.restrainedRhythm])
        note("soft drums", [.restrainedRhythm])
        note("鼓点不要抢拍", [.restrainedRhythm])
        note("鼓点清楚但别抢拍，不要鼓", [])
        note("少一些鼓点和吉他", [.restrainedRhythm])
        note("只有吉他", [.guitar, .instrumental])
        note("只要钢琴", [.piano, .instrumental])
        note("只有钢琴", [.piano, .instrumental])
        note("只要小提琴", [.strings, .instrumental])
        note("只要钢琴和女声", [.piano, .femaleVoice])
        note("只要女声和钢琴", [.piano, .femaleVoice])
        note("有旋律的轻音乐，乐器可以丰富但别抢拍", [.melodic, .restrainedRhythm])
        note("清楚的主旋律，伴奏克制", [.melodic, .restrainedRhythm])
        note("A hummable melody and a restrained rhythm", [.melodic, .restrainedRhythm])
        note("piano only", [.piano, .instrumental])
        note("no drums or fast runs, melodic guitar", [.guitar, .melodic])
        note("没有旋律", [])
        expect(MusicTrait.learnable(from: "先慢后快，副歌再进钢琴"), [], "section only")
        expect(MusicTrait.learnable(from: "清晰的主旋律，中段加入鼓点，结尾再慢下来"),
               [.melodic], "general direction with two local changes")

        func omitted(_ text: String, _ wanted: Set<MusicTrait>) {
            let parsed = MusicTrait.preferences(MusicInstruction(text))
            expect(parsed.excluded, wanted, "excluded: " + text)
            expect(parsed.traits.intersection(parsed.excluded), [], "mutually exclusive: " + text)
        }
        omitted("以后都不要吉他和鼓点，保留弦乐", [.guitar, .drums])
        omitted("记住我不喜欢摇滚和电子乐", [.rock, .electronic])
        omitted("以后不要女声", [.femaleVoice])
        omitted("今天不要女声", [])
        omitted("以后别去掉女声", [])
        omitted("以后别去掉吉他", [])
        expect(MusicTrait.preferences(MusicInstruction("以后别把钢琴拿掉")).traits, [.piano], "keep piano")
        expect(MusicTrait.preferences(MusicInstruction("别把钢琴拿掉")).traits, [], "keep current part only")
        expect(MusicTrait.preferences(MusicInstruction("人声再小一点")).traits, [], "voice volume only")
        expect(MusicTrait.preferences(MusicInstruction("人声早点进")).traits, [], "voice timing only")
        expect(MusicTrait.preferences(MusicInstruction("女声唱英文歌不要前奏")).traits, [.femaleVoice], "singer with intro edit")
        expect(MusicTrait.preferences(MusicInstruction("开头就有男声")).traits, [.maleVoice], "singer at entry")
        omitted("记住吉他不要了", [.guitar])
        omitted("记住不要吉他，再加入吉他", [])
        omitted("记住加入吉他，再去掉吉他", [.guitar])
        omitted("remember I prefer jazz without drums or guitar", [.drums, .guitar])
        omitted("记住我喜欢爵士，副歌不要鼓点", [])
        omitted("记住吉他轻一点，减少弦乐，鼓点少些，别太多贝斯", [])
        omitted("记住不要太响的吉他，不要鼓点抢拍，不要弦乐主奏", [])
        omitted("记住不要钢琴，不要人声", [])
        omitted("不要吉他", [])
        omitted("今天不要吉他", [])
        omitted("以后都不要摇滚，不用记住", [])

        func track(_ index: Int, _ wanted: Set<MusicTrait>, recipe: Direction = Direction(), flash: Bool = true) {
            let song = Piece(id: index, direction: Direction(), viaFlash: flash,
                             personalization: recipe, savedTitle: "不应把爵士和笛声从标题学进去")
            expect(MusicTrait.fromPiece(song), wanted, "track \(index), \(song.effectiveDirection)")
        }
        track(0, [.instrumental, .guitar, .bass])
        track(1, [.instrumental, .piano, .strings, .calm])
        track(2, [.instrumental, .guitar, .strings])
        track(3, [.femaleVoice, .guitar, .drums])
        track(4, [.instrumental, .jazz, .bass])
        track(5, [.instrumental, .guitar, .ambient])
        // Pizzicato strings above a quiet piano and a cornet over jazz
        // chords both use piano as accompaniment, unlike the lead at 1.
        track(7, [.maleVoice, .sparsePiano, .strings])
        track(18, [.instrumental, .jazz, .sparsePiano, .bass])
        track(3, [.instrumental, .sparsePiano, .brisk, .guitar],
              recipe: Direction(piano: .less, feel: .brisk, request: "只听纯音乐"))
        track(2, [.instrumental, .noPiano, .calm, .strings, .guitar],
              recipe: Direction(piano: .off, feel: .calm))
        track(3, [.instrumental, .piano, .calm],
              recipe: Direction(piano: .more, feel: .calm, request: "只要纯音乐，不要鼓点"))
        track(3, [.instrumental, .noPiano, .brisk],
              recipe: Direction(piano: .off, feel: .brisk, request: "女声和鼓点"), flash: false)
        track(0, [.instrumental], flash: false)
        let light = "有旋律的轻音乐，乐器可以丰富但别抢拍"
        // The instruction alone does not declare a favorite instrument.
        // A vote on a rendered take can include that take's actual arrangement.
        expect(MusicTrait.learnable(from: light), [.melodic, .restrainedRhythm], "open ensemble")
        track(0, [.melodic, .restrainedRhythm, .instrumental, .piano, .strings],
              recipe: Direction(request: light))
        track(1, [.melodic, .restrainedRhythm, .instrumental, .guitar, .strings, .calm],
              recipe: Direction(request: light))
        track(2, [.melodic, .restrainedRhythm, .instrumental, .sparsePiano, .strings],
              recipe: Direction(request: light))
        track(3, [.instrumental, .sparsePiano, .jazz], recipe: Direction(request: "纯音乐，爵士风格"))
        track(4, [.instrumental, .bass, .folk], recipe: Direction(request: "纯音乐，民谣风格"))
        track(0, [.melodic, .restrainedRhythm, .instrumental],
              recipe: Direction(request: light + "，乐器我来定"))
        track(1, [.instrumental], recipe: Direction(request: "纯音乐，先慢后快，副歌再进钢琴"))
        let backing = Direction().adjustFlash("吉他主奏，钢琴伴奏，72 BPM")
        let exchanged = backing.adjustFlash("不要弦乐，纯音乐").adjustFlash("主奏和伴奏互换").adjustFlash("钢琴轻一点")
        track(0, [.instrumental, .guitar, .piano, .calm], recipe: exchanged)
        track(1, [.instrumental, .piano], recipe: Direction().adjustFlash("钢琴独奏，78 BPM"))
        let bright = Direction().adjustFlash("纯音乐，有旋律的轻音乐，108 BPM")
        for i in 0..<12 {
            let tags = MusicTrait.fromPiece(Piece(id: i, direction: bright, viaFlash: true))
            expect(tags.filter { $0.group == "tempo" }, [.brisk], "melody variation at 108 BPM")
        }
        for edit in ["钢琴多一点", "钢琴少一点", "piano louder", "quieter piano"] {
            track(3, [.instrumental, .guitar, .sparsePiano, .calm], recipe: backing.adjustFlash(edit))
        }
        func check(_ ok: Bool, _ message: String, line: Int = #line) {
            if !ok { failures += 1; print("Vocal opening", line, message) }
        }
        func prompt(_ value: Direction, _ id: Int = 0) -> Piece.FlashPrompt {
            Piece(id: id, direction: value, viaFlash: true).flashPrompt()
        }
        let plain = Direction()
        let male = plain.adjustFlash("英文男声，72 BPM，前奏钢琴，副歌加小提琴")
        let sung = male.adjustFlash("开头就唱")
        for edit in ["直接开唱", "人声早点进", "一上来就唱", "不要前奏直接唱",
                     "sing immediately", "start singing right away", "vocals from the first beat"] {
            let value = male.adjustFlash(edit)
            check(value == sung && value.vocalOpening == .singFirst, edit)
            let plan = prompt(value)
            check(!plan.lyrics.contains("[Intro") && plan.lyrics.hasPrefix("[Verse - Male Vocal, English]"), edit)
            check(plan.lyrics.contains("Violin") && plan.bpm == 72 && value.label.contains("开头就唱"), edit)
        }
        for edit in ["不要前奏", "跳过前奏", "把前奏去掉", "no intro", "skip the intro", "without an instrumental intro"] {
            let value = plain.adjustFlash(edit)
            check(value.vocalOpening == .noIntro && value.requiresExactMatch && value != plain, edit)
            check(value.request.isEmpty && !value.label.isEmpty && value.adjustFlash("恢复默认") == plain, edit)
            let silent = plain.adjustFlash("纯音乐").adjustFlash(edit)
            check(prompt(silent, 3).lyrics.isEmpty && silent.vocalOpening == .noIntro, edit)
            let chorus = plain.adjustFlash("只在副歌唱").adjustFlash(edit)
            check(prompt(chorus).lyrics.hasPrefix("[Verse - Instrumental]\n[Chorus - Vocals"), edit)
            check(!prompt(chorus).caption.contains("Sing the opening line"), edit)
        }
        for edit in ["保留前奏", "恢复前奏", "不要去掉前奏", "恢复原来的前奏", "restore the intro", "don't skip the intro"] {
            let later = sung.adjustFlash(edit)
            check(later.vocalOpening == .instrumentalIntro && later != sung && later.vocalLanguage == .english, edit)
            check(prompt(later).lyrics.hasPrefix("[Intro - Instrumental]\n[Verse - Male Vocal"), edit)
            check(prompt(male.adjustFlash(edit)).lyrics.hasPrefix("[Intro - Instrumental, Piano]"), edit)
            check(later.adjustFlash("直接唱") == sung, edit)
        }
        for edit in ["主题是不要前奏", "歌词是开头就唱", "女声，关于不要前奏的歌", "歌名叫开头就唱", "title is no intro"] {
            let topic = plain.adjustFlash(edit)
            check(topic.vocalOpening == nil && !prompt(topic).lyrics.contains("[Intro"), edit)
        }
        let direct = plain.adjustFlash("开头就有女声")
        check(direct.vocalOpening == .singFirst && prompt(direct).caption.contains("female vocal"), "named singer")
        check(!prompt(plain.adjustFlash("开头就唱")).lyrics.isEmpty, "sung without a preset singer")
        check(plain.adjustFlash("女声唱英文歌不要前奏").vocalLanguage == .english, "language")
        let trailing = plain.adjustFlash("不要前奏女声唱粤语")
        check(trailing.vocalOpening == .noIntro && trailing.vocalLanguage == .cantonese &&
              prompt(trailing).caption.contains("female vocal"), "trailing singer and language")
        check(sung.adjustFlash("纯音乐").vocalOpening == nil && prompt(sung.adjustFlash("纯音乐")).lyrics.isEmpty, "return to instrumental")
        let delayed = sung.adjustFlash("只在副歌唱")
        check(delayed.vocalOpening == nil && prompt(delayed).lyrics.hasPrefix("[Verse - Instrumental]"), "later exclusive")
        let earlier = delayed.adjustFlash("开头就唱")
        check(!earlier.request.contains("只在") && prompt(earlier).lyrics.hasPrefix("[Verse - Male Vocal"), "earlier after exclusive")
        check(sung.adjustFlash("前奏不要人声").vocalOpening == nil, "preserve intro silence")
        check(sung.adjustFlash("这次恢复前奏").sessionOnly, "session-only restore")
        check(plain.adjustFlash("不要男声，开头就唱").request.contains("不要男声"), "preserve veto")
        check(plain.adjustFlash("前奏短一点").vocalOpening == nil, "short is not omitted")
        guard failures == 0 else { exit(1) }
        print("Trait cues, bilingual instructions, negations, Flash prompts, and preview recipes passed")
    }
}
