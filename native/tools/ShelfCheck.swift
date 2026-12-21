// swiftc -O native/{FlashShelf,MusicPreview,tools/ShelfCheck}.swift -o /tmp/ShelfCheck
import Foundation
import CryptoKit

@main struct ShelfCheck {
    private static func checkOpeningPool(at root: URL) async throws {
        let shelf = FlashShelf(root: root, minimumFreeBytes: 0)
        let live = root.appendingPathComponent("Live")
        let fm = FileManager.default
        let samples = (0..<26).map { id in
            MusicPreview.render(seed: 100 + id, bpm: 80, piano: 0.8, energy: 0.45, duration: 1)
        }
        let keys = samples.map { data in
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        precondition(Set(keys).count == samples.count)
        for index in samples.indices {
            await shelf.save(samples[index])
            // Fix the order even on volumes with coarse timestamp resolution.
            let date = Date(timeIntervalSince1970: 1_600_000_000 + Double(index))
            let file = live.appendingPathComponent("flash-\(keys[index]).wav")
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        let saved = try fm.contentsOfDirectory(atPath: live.path)
        precondition(saved.count == 24)
        let restored = FlashShelf(root: root)
        let expected = Array(samples[2...25].reversed())
        let first = await restored.load(limit: 4)
        precondition(first == Array(expected.prefix(4)))
        let recent = Set(keys[20...25])
        let unheardFirst = await restored.load(limit: 4, recent: recent)
        precondition(unheardFirst == Array(samples[16...19].reversed()))
        let full = await restored.load(recent: recent)
        precondition(full == Array(samples[2...19].reversed()) + Array(samples[20...25].reversed()))
        let mixed = await restored.load(limit: 4, recent: Set(keys[4...25]))
        precondition(mixed == [samples[3], samples[2], samples[25], samples[24]])
        let allHeard = Set(keys[2...25])
        let fallback = await restored.load(limit: 4, recent: allHeard)
        let fullFallback = await restored.load(recent: allHeard)
        precondition(fallback == first && fullFallback == expected)
        print("Flash cache default 24, opening limit 4, unheard priority, partial and all-heard fallback passed")
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let shelf = FlashShelf(root: root, minimumFreeBytes: 0, maxCount: 5)
        let old = root.appendingPathComponent("next-flash.wav")
        let live = root.appendingPathComponent("Live")
        let samples = (0...7).map { id -> Data in
            MusicPreview.render(seed: id, bpm: 72 + id, piano: 0.8, energy: 0.45, duration: 2)
        }
        precondition(Set(samples).count == samples.count)
        try samples[0].write(to: old)
        await shelf.save(samples[0])
        await shelf.save(Data("invalid".utf8))
        await shelf.save(samples[1].dropLast(128))
        let initial = await shelf.load()
        precondition(initial == [samples[0]])
        let other = live.appendingPathComponent("another.wav")
        try samples[7].write(to: other)
        for sample in samples[1...6] { await shelf.save(sample) }
        await shelf.save(samples[6])
        let tracks = await FlashShelf(root: root, maxCount: 5).load()
        precondition(tracks == Array(samples[2...6].reversed()))
        let files = try fm.contentsOfDirectory(at: live, includingPropertiesForKeys: nil)
        precondition(files.count == 6 && (try? Data(contentsOf: other)) == samples[7])
        precondition((try? Data(contentsOf: old)) == samples[0])

        let noSpace = FlashShelf(root: root, minimumFreeBytes: .max, maxCount: 5)
        await noSpace.save(samples[7])
        let unchanged = await shelf.load()
        precondition(unchanged == tracks)
        let damaged = files.first { (try? Data(contentsOf: $0)) == samples[6] }!
        try samples[7].write(to: damaged)
        let recovered = await shelf.load()
        precondition(recovered == [samples[5], samples[4], samples[3], samples[2], samples[0]])
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: nested.appendingPathComponent("Live"), withDestinationURL: live)
        let redirected = FlashShelf(root: nested)
        await redirected.save(samples[7])
        let ignored = await redirected.load()
        let intact = await shelf.load()
        precondition(ignored.isEmpty && intact == recovered)
        print("Flash cache order, deduplication, retention, low space, legacy, corruption and folder isolation passed")
        try await checkOpeningPool(at: root.appendingPathComponent("Default", isDirectory: true))
    }
}
