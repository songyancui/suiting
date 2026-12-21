// Copy Resources/Listeners next to the executable before running this test.
// swiftc native/{Direction,MusicPreview,FlashPrompt,MusicTraits,FavoriteLibrary,ListeningMemory,ListenerPortrait,tools/PortraitCheck}.swift -o /tmp/PortraitCheck
import AppKit

@main @MainActor struct PortraitCheck {
    static func main() {
        let roles = ListenerRole.allCases
        precondition(roles.count == 24 && Set(roles.map(\.name)).count == 24)
        let combinations: [[MusicTrait]] = [
            [], [.piano], [.jazz], [.folk], [.electronic], [.vocal],
            [.ambient], [.brisk], [.bass], [.strings], [.flute], [.classical],
            [.jazz,.calm], [.femaleVoice], [.maleVoice], [.rock], [.sparsePiano], [.strings,.brisk],
            [.drums], [.guitar], [.instrumental], [.calm,.electronic], [.instrumental,.brisk], [.calm,.piano]
        ]
        for (role, traits) in zip(roles, combinations) {
            let insights = traits.map { ListeningMemory.Insight(trait: $0, evidence:"test", established: true) }
            precondition(ListenerRole.match(insights) == role)
            precondition(ListenerRole.families.indices.contains(role.family))
            guard let url = role.asset, let data = try? Data(contentsOf: url),
                  let bitmap = NSBitmapImageRep(data: data) else {
                fatalError("Missing portrait " + role.number)
            }
            precondition(bitmap.hasAlpha && bitmap.pixelsHigh == bitmap.pixelsWide && bitmap.pixelsHigh >= 480)
        }
        print("All 24 roles are reachable. Names, group indices and bundled transparent PNGs passed.")
    }
}
