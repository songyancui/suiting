import Foundation

// Build an instrumental opening using the player's own offline synthesizer.
@main struct Opening {
    static func main() throws {
        let music = MusicPreview.render(seed: 11, bpm: 66, piano: 0.8, energy: 0.32, duration: 24)
        try music.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .withoutOverwriting)
    }
}
