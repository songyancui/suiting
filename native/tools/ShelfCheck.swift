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

        let preferred = Set([keys[2], keys[4], keys[20], keys[22]])
        let targeted = await restored.recordings(limit: 2, blocked: [keys[20]], matching: preferred)
        precondition(targeted.map(\.key) == [keys[22], keys[4]])
        let size = samples[22].count
        let exact = await restored.recordings(limit: 1, matching: [keys[22]], retainedBridgeBytes: 72_000_000 - size)
        let excess = await restored.recordings(limit: 1, matching: [keys[22]], retainedBridgeBytes: 72_000_001 - size)
        let invalid = await restored.recordings(limit: 1, matching: [keys[22]], retainedBridgeBytes: -1)
        precondition(exact.map(\.key) == [keys[22]] && excess.isEmpty && invalid.isEmpty)
        let none = await restored.recordings(limit: 2, matching: [])
        let wrong = await restored.recordings(limit: 2, matching: preferred, source: .turbo)
        precondition(none.isEmpty && wrong.isEmpty)
        print("PASS bounded, targeted edit read with recording vetoes and exact source.")
        let opening = await restored.recordings(limit: 4, recent: recent, preferred: preferred)
        precondition(opening.map(\.data) == [samples[4], samples[2], samples[19], samples[18]])
        let mixedOpening = await restored.recordings(limit: 4, recent: Set(keys[4...25]), preferred: preferred)
        precondition(mixedOpening.map(\.key) == [keys[2], keys[3], keys[22], keys[20]])
        let heardOpening = await restored.recordings(limit: 4, recent: allHeard, preferred: preferred)
        precondition(heardOpening.map(\.key) == [keys[22], keys[20], keys[4], keys[2]])

        // With four or more unheard non-matches, an explicit preference
        // still gets an opening slot even when its only match was heard.
        let inferred = await restored.recordings(limit: 4, recent: recent, preferred: [keys[22]])
        let declared = await restored.recordings(limit: 4, recent: recent, preferred: [keys[22]],
                                                  prioritizePreferred: true)
        precondition(inferred.map(\.key) == [keys[19], keys[18], keys[17], keys[16]])
        precondition(declared.map(\.key) == [keys[22], keys[19], keys[18], keys[17]])
        let both = await restored.recordings(limit: 4, recent: recent, preferred: preferred,
                                             prioritizePreferred: true)
        precondition(both.map(\.key) == [keys[4], keys[2], keys[22], keys[20]])

        let validated = Dictionary(uniqueKeysWithValues: both.map { ($0.key, $0.data.count) })
        let tail = await restored.recordings(recent: recent, preferred: preferred,
                                              prioritizePreferred: true, excluding: validated)
        let whole = await restored.recordings(recent: recent, preferred: preferred, prioritizePreferred: true)
        precondition(tail.count == 20 && (both + tail).map(\.data) == whole.map(\.data))
        let bounded = FlashShelf(root: root, maxCount: 5)
        let oneMore = await bounded.recordings(recent: recent, excluding: validated)
        precondition(oneMore.map(\.key) == [keys[19]])
        let fullPool = await FlashShelf(root: root, maxCount: 4).recordings(excluding: validated)
        precondition(fullPool.isEmpty)
        // Simulate a nearly full byte budget without allocating a 480 MB fixture.
        let last = await restored.recordings(excluding: [keys[25]: 480_000_000 - samples[24].count])
        precondition(last.map(\.key) == [keys[24]])
        let oversize = await restored.recordings(excluding: [keys[25]: Int.max])
        precondition(oversize.isEmpty)
        print("Declared vs learned opening priority, two-pass identity, count and byte limits passed")

        // A bad preferred file must not occupy one of the four opening slots.
        // A legacy WAV has no digest in its filename but still has a real key.
        let damaged = live.appendingPathComponent("flash-\(keys[2]).wav")
        try samples[1].write(to: damaged)
        let legacy = root.appendingPathComponent("next-flash.wav")
        try samples[0].write(to: legacy)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: legacy.path)
        let legacyOpening = await restored.recordings(limit: 4, preferred: [keys[0], keys[2]])
        precondition(legacyOpening.map(\.key) == [keys[0], keys[25], keys[24], keys[23]])
        let heardLegacy = await restored.recordings(limit: 4, recent: [keys[0]], preferred: [keys[0], keys[2]])
        precondition(heardLegacy.map(\.key) == [keys[25], keys[24], keys[23], keys[22]])
        let declaredLegacy = await restored.recordings(limit: 4, recent: [keys[0]], preferred: [keys[0], keys[2]],
                                                        prioritizePreferred: true)
        precondition(declaredLegacy.map(\.key) == [keys[0], keys[25], keys[24], keys[23]])
        let prior = Dictionary(uniqueKeysWithValues: declaredLegacy.map { ($0.key, $0.data.count) })
        let legacyTail = await restored.recordings(limit: 4, recent: [keys[0]], preferred: [keys[0], keys[2]],
                                                    prioritizePreferred: true, excluding: prior)
        precondition(legacyTail.map(\.key) == [keys[22], keys[21], keys[20], keys[19]])
        let zero = await restored.recordings(limit: 0, preferred: preferred)
        precondition(zero.isEmpty)
        let denied: Set<String> = [keys[0], keys[25], keys[24], keys[23], keys[22]]
        let filtered = await restored.recordings(limit: 4, preferred: denied, prioritizePreferred: true, blocked: denied)
        precondition(filtered.map(\.key) == [keys[21], keys[20], keys[19], keys[18]])
        let released = await restored.recordings(limit: 1, preferred: [keys[0]])
        precondition(released.first?.key == keys[0])
        print("PASS excluded managed and legacy WAVs cost no opening slots and can be released.")
        print("Preferred opening across all 24 takes, recent fallback, damaged match and legacy identity passed")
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
        let mixed = root.appendingPathComponent("Engines", isDirectory: true)
        let pool = FlashShelf(root: mixed, minimumFreeBytes: 0, maxCount: 3)
        await pool.save(samples[1])
        let legacy = mixed.appendingPathComponent("next-flash.wav")
        try samples[0].write(to: legacy)
        await pool.save(samples[0], source: .turbo)
        await pool.save(samples[3], source: .sft)
        let opened = FlashShelf(root: mixed)
        let flash = await opened.recordings()
        let turbo = await opened.recordings(source: .turbo)
        let sft = await opened.recordings(source: .sft)
        precondition(Set(flash.map(\.data)) == [samples[0], samples[1]])
        precondition(turbo.map(\.data) == [samples[0]] && sft.map(\.data) == [samples[3]])
        precondition(turbo.first?.key == flash.first(where: { $0.data == samples[0] })?.key)
        let stepKey = SHA256.hash(data: samples[3]).map { String(format: "%02x", $0) }.joined()
        let file = mixed.appending(path: "Live/ace-sft-\(stepKey).wav")
        try samples[4].write(to: file)
        let corrupt = await opened.recordings(source: .sft)
        precondition(corrupt.isEmpty)
        await pool.save(samples[4], source: .turbo)
        let managed = try fm.contentsOfDirectory(atPath: mixed.appending(path: "Live").path)
        precondition(managed.count == 3)
        print("PASS separate model reopening, shared cap, legacy identity and STEP digest mismatch")
        // Exceed a one-file limit. Lookalike filenames and recordings belonging
        // to other builds must not count towards the limit or be removed.
        let isolated = root.appending(path: "Ownership")
        let folder = isolated.appending(path: "Live")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let single = FlashShelf(root: isolated, minimumFreeBytes: 0, maxCount: 1)
        var foreign = ["ace-unknown-\(stepKey).wav", "ace-sft-\(stepKey).wav\n",
                       "flash-\(stepKey.uppercased()).wav", "flash-\(stepKey.dropLast()).wav"]
        #if !SUITING_MAGENTA
        foreign.append("ace-magenta-\(stepKey).wav")
        #endif
        for name in foreign {
            let file = folder.appending(path: name)
            try samples[3].write(to: file, options: .withoutOverwriting)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        }
        for source in FlashShelf.Source.allCases {
            precondition(FlashShelf.Source.manages(source.prefix + stepKey + ".wav"))
        }
        await single.save(samples[2], source: .turbo)
        await single.save(samples[1])
        let names = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(names.filter(FlashShelf.Source.manages).count == 1)
        for name in foreign {
            precondition(!FlashShelf.Source.manages(name))
            precondition((try? Data(contentsOf: folder.appending(path: name))) == samples[3])
        }
        print("PASS retention ignores inactive engines and filenames outside the cache format")
        try await checkOpeningPool(at: root.appendingPathComponent("Default", isDirectory: true))
    }
}
