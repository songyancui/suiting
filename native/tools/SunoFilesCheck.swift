// swiftc -O native/{SunoFiles,tools/SunoFilesCheck}.swift -o /tmp/SunoFilesCheck
// Synthetic silence only. No Suno account, HTTP, speaker or real library.
import AVFoundation

@main struct SunoFilesCheck {
    private static func mp3Silence() -> Data {
        // MPEG-1 Layer III, 128 kbps, 44.1 kHz stereo, zero side and main data.
        var data = Data()
        for _ in 0..<40 {
            data.append(contentsOf: [0xff, 0xfb, 0x90, 0x00])
            data.append(Data(count: 413))
        }
        return data
    }

    private static func silence(seconds: Int) -> Data {
        var bytes = Data()
        func word(_ n: Int, _ size: Int = 4) {
            for i in 0..<size { bytes.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        let count = seconds * 16_000 * 2
        bytes.append(contentsOf: "RIFF".utf8); word(count + 36)
        bytes.append(contentsOf: "WAVEfmt ".utf8); word(16); word(1, 2); word(1, 2)
        word(16_000); word(32_000); word(2, 2); word(16, 2)
        bytes.append(contentsOf: "data".utf8); word(count); bytes.append(Data(count: count))
        return bytes
    }

    private static func reject(_ body: () throws -> Void, line: Int = #line) {
        do { try body(); fatalError("Expected failure at \(line)") } catch {}
    }

    @MainActor static func main() throws {
        let fm = FileManager.default
        let test = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: test, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: test) }
        let root = test.appendingPathComponent("Suiting/Downloads")
        let one = mp3Silence(), two = silence(seconds: 2)
        let first = "aB-123_z", second = String(repeating: "b", count: 128)
        let title = "雨 / 春 · .."
        let initial = SunoFiles(root: root)
        precondition(initial.items.isEmpty && !fm.fileExists(atPath: root.path))
        for id in ["", ".", "..", "../outside", "a/b", "1.mp3", "é", "abc\n", "x\0", second + "z"] {
            reject { try initial.save(id: id, title: title, data: one) }
            precondition(initial.audio(for: id) == nil)
        }
        for bad in ["", "  ", String(repeating: "雨", count: 200)] {
            reject { try initial.save(id: first, title: bad, data: one) }
        }
        reject { try initial.save(id: first, title: title, data: Data(count: 200)) }
        reject { try initial.save(id: first, title: title, data: Data()) }
        try initial.save(id: first, title: title, data: one)
        let path = root.appendingPathComponent(first + ".mp3")
        precondition(initial.items.first?.url == path && initial.audio(for: first) == one)
        let permissions = try fm.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int
        precondition(permissions == 0o600)
        try initial.save(id: first, title: "Different", data: one)
        precondition(initial.items.count == 1 && initial.items.first?.title == title)
        reject { try initial.save(id: first, title: "Different", data: two) }
        let full = SunoFiles(root: root, minimumFreeBytes: .max)
        reject { try full.save(id: second, title: "第二首", data: two) }
        try initial.save(id: second, title: "第二首", data: two)
        let restored = SunoFiles(root: root)
        precondition(restored.items == initial.items)
        precondition(restored.audio(for: first) == one && restored.audio(for: second) == two)
        let player = try AVAudioPlayer(contentsOf: path)
        precondition(player.duration > 1 && player.numberOfChannels == 2)
        print("Download metadata, offline playback bytes, valid IDs, duplicates, rejected inputs and low space passed.")

        // Substitutions, damaged audio and unrelated files never replace the originals.
        let extra = test.appendingPathComponent("extra.mp3")
        try fm.linkItem(at: path, to: extra)
        precondition(restored.audio(for: first) == nil)
        reject { try restored.save(id: first, title: title, data: one) }
        try fm.removeItem(at: extra)
        let writer = try FileHandle(forWritingTo: path)
        try writer.seek(toOffset: 1024)
        try writer.write(contentsOf: Data([1]))
        try writer.close()
        precondition(restored.audio(for: first) == nil)
        reject { try restored.save(id: first, title: title, data: one) }
        try fm.removeItem(at: path)
        try one.write(to: extra)
        try fm.createSymbolicLink(at: path, withDestinationURL: extra)
        precondition(restored.audio(for: first) == nil)
        reject { try restored.save(id: first, title: title, data: one) }
        try fm.removeItem(at: path)
        try one.write(to: path)
        reject { try restored.save(id: first, title: title, data: two) }
        precondition((try? Data(contentsOf: extra)) == one && (try? Data(contentsOf: path)) == one)
        let link = test.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let redirected = SunoFiles(root: link.appendingPathComponent("subfolder"))
        reject { try redirected.save(id: first, title: title, data: two) }
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("subfolder").path))
        let names = try fm.contentsOfDirectory(atPath: root.path)
        precondition(names.count == 2 && names.allSatisfy { $0.hasSuffix(".mp3") })
        let final = SunoFiles(root: root)
        precondition(final.items.map(\.id) == [second] && final.audio(for: second) == two)
        print("No replacement of external files, symlinks, hard links or modified content. No pending files.")
    }
}
