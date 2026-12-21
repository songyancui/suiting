// swiftc -O native/{Direction,FlashPrompt,MusicPreview,MusicTraits,tools/RequestCheck}.swift -o /tmp/RequestCheck
// Prompt construction and composition only. No model, service, storage or playback.
import Foundation

@main struct RequestCheck {
    private static func check(_ value: Bool, line: Int = #line) {
        guard value else { print("Request check failed at line", line); exit(1) }
    }

    static func main() {
        func song(_ direction: Direction, _ index: Int = 3) -> Piece {
            Piece(id: index, direction: direction, viaFlash: true)
        }
        let plain = Direction()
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
    }
}
