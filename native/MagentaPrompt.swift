#if SUITING_MAGENTA
import Foundation

extension Direction {
    var asksForVocals: Bool {
        guard let voice = Self.voice(in: MusicTrait.fromNote(request)) else { return false }
        return voice != .instrumental
    }
}

extension Piece {
    /// Keep the style encoder's short context focused on instruments, style and tempo.
    /// Explicit instructions win over the alternating arrangements and memory.
    var magentaPrompt: String {
        let recipe = effectiveDirection
        let defaults = [
            "bossa nova, nylon guitar melody, light brushes, acoustic bass",
            "gentle folk, fingerpicked acoustic guitar, warm strings",
            "soul jazz, grand piano, upright bass, brushed drums",
            "ambient, spacious electric guitar, warm synthesizer pads",
            "quiet chamber music, cello and lyrical piano",
            "soft jazz waltz, flute and guitar duet",
            "downtempo electronic, mellow synth, delicate percussion",
            "gentle acoustic felt piano melody, warm strings"
        ]
        let tags = MusicTrait.fromNote(recipe.request)
        var words = [String]()
        let cues: [(MusicTrait, String)] = [
            (.jazz,"jazz"), (.electronic,"electronic"), (.ambient,"ambient"),
            (.folk,"acoustic folk"), (.classical,"classical"), (.rock,"rock"),
            (.guitar,"acoustic guitar"), (.strings,"warm strings"),
            (.drums,"prominent drums"), (.flute,"flute"), (.bass,"bass")
        ]
        for (tag, cue) in cues where tags.contains(tag) { words.append(cue) }
        switch recipe.piano {
        case .more: words.insert("prominent acoustic piano melody", at: 0)
        case .less: words.append("sparse quiet background piano")
        case .off: words.append("no piano")
        case nil: break
        }
        let request = recipe.request
        if !request.isEmpty, tags.isEmpty || request.contains(where: { $0.isASCII && $0.isLetter }) {
            words.append(String(request.prefix(240)))
        }
        if words.isEmpty {
            words.append(defaults[id % defaults.count])
        } else if words.count == 1 && (recipe.piano == .off || recipe.piano == .less) {
            words.insert("fingerstyle acoustic guitar and warm strings", at: 0)
        }
        if request.range(of: "(去掉|不要|没有|不用|别加|无).{0,3}(鼓|打击乐)", options: .regularExpression) != nil {
            words.append("no drums")
        }
        switch recipe.feel {
        case .calm: words.append("peaceful, soft, slow spacious notes, 60 bpm")
        case .brisk: words.append("upbeat, lively syncopated groove, 108 bpm")
        case nil: words.append("warm, relaxed, 82 bpm")
        }
        return "instrumental, " + words.joined(separator: ", ")
    }

    var magentaTraits: Set<MusicTrait> {
        var tags = MusicTrait.fromNote(magentaPrompt).filter { $0.group != "voice" }
        tags.insert(.instrumental)
        if let piano = effectiveDirection.piano {
            tags = tags.filter { $0.group != "piano" }
            tags.insert(piano == .off ? .noPiano : piano == .less ? .sparsePiano : .piano)
        }
        return tags
    }
}
#endif
