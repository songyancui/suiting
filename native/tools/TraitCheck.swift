// swiftc -O native/{Direction,FlashPrompt,MusicPreview,MusicTraits,tools/TraitCheck}.swift -o /tmp/TraitCheck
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
        note("classical music without vocals", [.classical, .instrumental])
        note("brass instruments, rocket sounds", [])
        note("喜欢轻快的摇滚，不要电子音乐", [.brisk, .rock])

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
        track(7, [.maleVoice, .piano, .strings])
        track(3, [.instrumental, .sparsePiano, .brisk, .guitar],
              recipe: Direction(piano: .less, feel: .brisk, request: "只听纯音乐"))
        track(2, [.instrumental, .noPiano, .calm, .strings, .guitar],
              recipe: Direction(piano: .off, feel: .calm))
        track(3, [.instrumental, .piano, .calm],
              recipe: Direction(piano: .more, feel: .calm, request: "只要纯音乐，不要鼓点"))
        track(3, [.instrumental, .noPiano, .brisk],
              recipe: Direction(piano: .off, feel: .brisk, request: "女声和鼓点"), flash: false)
        track(0, [.instrumental], flash: false)
        guard failures == 0 else { exit(1) }
        print("Trait cues, bilingual instructions, negations, Flash prompts, and preview recipes passed")
    }
}
