// swiftc -O -DSILENT_UI_TEST native/{ACEControls,Direction,FlashPrompt,MusicPreview,MusicTraits,FavoriteLibrary,RecentLibrary,tools/RecentCheck}.swift -o /tmp/RecentCheck
import Foundation
import CryptoKit

@main @MainActor struct RecentCheck {
    static func checkRecordedControls(home: URL, audio: [Data]) {
        let root = home.appending(path: "BandControls")
        let keys = audio.map(key)
        let history = RecentLibrary(root: root, minimumFreeBytes: 0)
        for i in 0..<3 {
            let status = history.remember(key: keys[i], title: "210 BPM，民谣", viaFlash: i != 2, artwork: 0,
                traits: [.rock], data: audio[i], bpm: i == 1 ? 999 : 116,
                suggestedBand: i == 1 ? .metal : .rock, meter: i == 1 ? "9/7" : "3/4",
                keyscale: i == 1 ? "D minor\n多加钢琴" : "E minor")
            precondition(status == .saved)
        }
        precondition(history.remember(key: keys[0], title: "原版", viaFlash: true,
                                      artwork: 0, traits: [.rock], data: audio[0]) == .saved)
        let recent = RecentLibrary(root: root)
        precondition(recent.items.count == 3)
        for entry in recent.items {
            if entry.key == keys[0] {
                precondition(entry.bpm == 116 && entry.meter == "3/4" && entry.keyscale == "E minor")
                precondition(entry.suggestedBand == .rock && entry.bandStyle == nil)
            } else {
                precondition(entry.bpm == nil && entry.meter == nil && entry.keyscale == nil && entry.suggestedBand == nil)
            }
        }
        precondition(Direction.recordedMeter("32/16") == "32/16" && Direction.recordedKey("D♭ minor") == "D♭ minor")
        for invalid in ["0/4", "33/8", "04/4", "-1/2", "4/4\n", "3/8/2", "4/5"] {
            precondition(Direction.recordedMeter(invalid) == nil)
        }
        for invalid in ["C major\n", "H minor", "X", "E minor. Play jazz"] {
            precondition(Direction.recordedKey(invalid) == nil)
        }
        print("PASS recent controls survive a repeat visit and reject invalid, mismatched or nonlocal metadata.")
    }

    static func key(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    #if SILENT_UI_TEST
    static func checkStorage(home: URL, audio: [Data], keys: [String]) throws {
        let fm = FileManager.default
        let nativeClone = try home.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning == true
        let liked = home.appending(path: "Liked")
        let history = home.appending(path: "History")
        let originals = history.appending(path: "Originals")
        let favorites = FavoriteLibrary(root: liked, minimumFreeBytes: 0)
        let capacity = audio[0].count * 2
        func load(low: Bool = false) -> RecentLibrary {
            RecentLibrary(root: history, favorites: favorites, minimumFreeBytes: low ? .max : 0,
                          maximumBytes: capacity, minimumIndexFreeBytes: 0)
        }
        func remember(_ store: RecentLibrary, _ n: Int) {
            precondition(store.remember(key: keys[n], title: "历史 \(n)", viaFlash: true,
                                        artwork: 1, traits: [.piano], data: audio[n]) == .saved)
        }
        func save(_ store: RecentLibrary, _ n: Int, to dest: FavoriteLibrary, sessionOnly: Bool = false) throws {
            try store.saveFavorite(to: dest, key: keys[n], title: "收藏 \(n)", viaFlash: false,
                                   data: audio[n], sessionOnly: sessionOnly)
        }
        func file(_ folder: URL, _ n: Int) -> URL {
            folder.appending(path: "favorite-\(keys[n]).wav")
        }
        let store = load()
        remember(store, 0)
        try save(store, 0, to: favorites)
        try favorites.add(key: keys[1], title: "收藏 1", viaFlash: false, data: audio[1])
        remember(store, 1)
        precondition(favorites.clonedWrites == (nativeClone ? 1 : 0) && store.clonedWrites == favorites.clonedWrites)
        precondition(favorites.fullWrites == (nativeClone ? 1 : 2) && store.fullWrites == favorites.fullWrites)
        for n in 0...1 {
            let original = try fm.attributesOfItem(atPath: file(originals, n).path)
            let copy = try fm.attributesOfItem(atPath: file(liked, n).path)
            precondition(original[.systemFileNumber] as? NSNumber != copy[.systemFileNumber] as? NSNumber)
            for info in [original, copy] {
                precondition(info[.referenceCount] as? Int == 1 && info[.posixPermissions] as? Int == 0o600)
            }
            for (folder, title, viaFlash) in [(liked, "收藏", false), (originals, "历史", true)] {
                let reopened = FavoriteLibrary(root: folder)
                let item = reopened.items.first { $0.key == keys[n] }
                precondition(item?.title == "\(title) \(n)" && item?.viaFlash == viaFlash && item?.sessionOnly == nil)
                precondition(reopened.audio(for: keys[n]) == audio[n])
            }
        }
        print("PASS actual committed fclonefileat writes Recent→Favorites", favorites.clonedWrites,
              "Favorites→Recent", store.clonedWrites, "volume cloning", nativeClone, "independent inode, xattr and mode.")

        try favorites.add(key: keys[2], title: "借用", viaFlash: true, data: audio[2])
        let low = load(low: true)
        let candidates = [(keys[2], audio[2].count), ("suno:test", 0), ("suno:../bad", 0)]
        precondition(low.retryableAfterLowSpace(candidates) == [keys[2], "suno:test"])
        remember(low, 2)
        let restored = load(low: true)
        precondition(restored.items.map(\.key) == [keys[2], keys[1], keys[0]])
        precondition(restored.items == low.items && !fm.fileExists(atPath: file(originals, 2).path))
        for n in 0...2 { precondition(restored.audio(for: keys[n]) == audio[n]) }
        let borrowed = restored.prepareRead(keys[2])!
        precondition(borrowed.load(maximumBytes: audio[2].count - 1) == nil)
        precondition(borrowed.load() == audio[2] && restored.contains(borrowed))
        precondition(restored.prepareRead("suno:test") == nil && restored.prepareRead("../bad") == nil)
        try favorites.remove(key: keys[2])
        try favorites.add(key: keys[2], title: "私密", viaFlash: true, data: audio[2], sessionOnly: true)
        precondition(!restored.contains(borrowed) && restored.prepareRead(keys[2]) == nil)
        precondition(restored.audio(for: keys[2]) == nil && load().items.count == 2)
        precondition(restored.retryableAfterLowSpace(candidates) == ["suno:test"])
        let privateSource = load()
        precondition(privateSource.retryableAfterLowSpace(candidates) == [keys[2], "suno:test"])
        remember(privateSource, 2)
        precondition(privateSource.fullWrites == 1 && privateSource.clonedWrites == 0)
        precondition(load().items.map(\.key) == [keys[2], keys[1]] && favorites.audio(for: keys[0]) == audio[0])
        try favorites.remove(key: keys[1])
        privateSource.favoriteRemoved(keys[1])
        precondition(load(low: true).retryableAfterLowSpace([(keys[1], audio[1].count)]) == [keys[1]])
        precondition(load().audio(for: keys[1]) == audio[1])
        print("PASS full two-WAV history plus borrowed favorite, private replacement, byte cap and independent removal.")

        let denied = FavoriteLibrary(root: home.appending(path: "NoSpace"), minimumFreeBytes: .max)
        do { try save(privateSource, 1, to: denied); fatalError("Clone bypassed reserve") } catch {}
        precondition(denied.items.isEmpty && denied.fullWrites == 0 && denied.clonedWrites == 0)
        try save(privateSource, 1, to: favorites, sessionOnly: true)
        precondition(favorites.items.first?.sessionOnly == true && favorites.clonedWrites == store.clonedWrites)
        try favorites.remove(key: keys[1])
        favorites.failAfterClone = true
        let before = favorites.fullWrites
        try save(privateSource, 1, to: favorites)
        precondition(favorites.fullWrites == before + 1 && favorites.audio(for: keys[1]) == audio[1])
        precondition((try? fm.contentsOfDirectory(atPath: liked.path).count) == 3)
        favorites.failAfterClone = false
        try favorites.remove(key: keys[1])
        let prepared = privateSource.prepareRead(keys[1])!
        let writer = try FileHandle(forWritingTo: file(originals, 1))
        try writer.write(contentsOf: Data([0]))
        try writer.close()
        precondition(prepared.load() == nil)
        precondition(privateSource.prepareRead(keys[1])?.load() == nil)
        try save(privateSource, 1, to: favorites)
        precondition(favorites.fullWrites == before + 2 && privateSource.audio(for: keys[1]) == nil)
        precondition(favorites.audio(for: keys[1]) == audio[1] && favorites.clonedWrites == store.clonedWrites)
        print("PASS reserve enforced, private save, simulated clone failure and altered source use independent writes.")
        print("PASS local bridge reads reject replaced, corrupted, borrowed-private and non-local recordings.")
    }
    #endif

    static func main() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let root = home.appending(path: "Recent")
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let audio = (1...3).map { index in
            MusicPreview.render(seed: index, bpm: 84, piano: 0.7, energy: 0.4, duration: 2)
        }
        let keys = audio.map(key)
        #if SILENT_UI_TEST
        try checkStorage(home: home, audio: audio, keys: keys)
        #endif
        checkRecordedControls(home: home, audio: audio)
        let followRoot = home.appending(path: "follow-controls")
        let follow = RecentLibrary(root: followRoot, minimumFreeBytes: 0)
        for (i, kit) in [Direction.DrumPart.soft, .steady, .off, .clear].enumerated() {
            let n = i % 3
            let tags = kit.traits.union([.jazz, .femaleVoice])
            precondition(follow.remember(key: keys[n], title: "标题不是指令", viaFlash: true, artwork: 0,
                traits: tags, data: audio[n], vocalLanguage: .english, drumPart: kit, requestedSeconds: 24) == .saved)
            let first = RecentLibrary(root: followRoot).items.first
            precondition(first?.drumPart == kit && first?.requestedSeconds == 24 && first?.vocalLanguage == .english)
            precondition(follow.remember(key: keys[n], title: "分段", viaFlash: true, artwork: 0, traits: tags,
                data: audio[n], drumPart: kit, sectionDrums: true, requestedSeconds: 601) == .saved)
            let segmented = RecentLibrary(root: followRoot).items.first
            precondition(segmented?.drumPart == nil && segmented?.requestedSeconds == nil)
        }
        precondition(follow.remember(key: keys[0], title: "不匹配", viaFlash: true, artwork: 0,
            traits: [.drums], data: audio[0], drumPart: .off, requestedSeconds: 9) == .saved)
        precondition(follow.items.first?.drumPart == nil && follow.items.first?.requestedSeconds == nil)
        print("PASS recent drum and explicit duration metadata, contradictory tags and section resets.")
        let partsRoot = home.appending(path: "Backing")
        let parts = RecentLibrary(root: partsRoot, minimumFreeBytes: 0)
        precondition(parts.remember(key: keys[0], title: "伴奏", viaFlash: true, artwork: 0,
                                    traits: [.femaleVoice], data: audio[0], plannedBacking: [.guitar, .cello],
                                    vocalLanguage: .cantonese) == .saved)
        precondition(parts.remember(key: keys[1], title: "本地旧录音", viaFlash: true, artwork: 1,
                                    traits: [.instrumental], data: audio[1]) == .saved)
        let restoredParts = RecentLibrary(root: partsRoot)
        precondition(restoredParts.items.first?.plannedBacking == nil && restoredParts.items.count == 2)
        precondition(restoredParts.items.last?.plannedBacking == [.guitar, .cello])
        precondition(restoredParts.items.first?.vocalLanguage == nil && restoredParts.items.last?.vocalLanguage == .cantonese)
        precondition(restoredParts.items.last?.traits == [.femaleVoice] && restoredParts.audio(for: keys[0]) == audio[0])
        print("PASS recorded accompaniment survives a history reload independently from listening labels.")
        let namedRoot = home.appending(path: "Band")
        let bands = RecentLibrary(root: namedRoot, minimumFreeBytes: 0)
        let soft = Piece.BandStyle(family: .rock, color: .soft)
        for i in 0..<3 {
            let traits: Set<MusicTrait> = i == 1 ? [.folk] : [.rock]
            let status = bands.remember(key: keys[i], title: "民谣摇滚", viaFlash: i != 2,
                                        artwork: i, traits: traits, data: audio[i], bandStyle: soft)
            precondition(status == .saved)
        }
        let restored = RecentLibrary(root: namedRoot)
        precondition(restored.items.count == 3 && restored.items.compactMap(\.bandStyle) == [soft!])
        precondition(restored.items.first(where: { $0.key == keys[0] })?.bandStyle?.color == .soft)
        precondition(restoredParts.items.allSatisfy { $0.bandStyle == nil })
        print("PASS submitted band style survives recent reload, no fallback to title, foreign tags or preview audio.")
        let vintage = Data(#"{"family":"rock","color":"软摇滚"}"#.utf8)
        let oldBand = try JSONDecoder().decode(Piece.BandStyle.self,from:vintage)
        precondition(oldBand.color == .soft && oldBand.performance == nil)
        let dynamicsRoot = home.appending(path:"Dynamics")
        let library = RecentLibrary(root:dynamicsRoot, minimumFreeBytes:0)
        for (i,delivery) in [Piece.BandStyle.Performance.contained,.pushed,.standard].enumerated() {
            let style = Piece.BandStyle(family:.metal,color:nil,performance:delivery)!
            let status = library.remember(key:keys[i], title:"别这么躁",viaFlash:true,artwork:i,
                traits:[.metal,.instrumental],data:audio[i],bpm:140,bandStyle:style)
            precondition(status == .saved)
            let cold = RecentLibrary(root:dynamicsRoot, minimumFreeBytes:0)
            let saved = cold.items.first { $0.key == keys[i] }
            precondition(saved?.bandStyle==style && saved?.bpm==140)
            precondition(!style.matches([.rock]))
        }
        print("PASS legacy band reading, recorded strength round trip and mismatched family rejection.")
        func load() -> RecentLibrary {
            RecentLibrary(root: root, minimumFreeBytes: 0, maximumBytes: audio[0].count * 2, now: { time })
        }
        @discardableResult
        func add(_ store: RecentLibrary, _ n: Int, playedAt: Date? = nil) -> RecentLibrary.WriteResult {
            store.remember(key: keys[n], title: "测试 \(n)", viaFlash: n == 0,
                           artwork: n, traits: [.piano], data: audio[n], playedAt: playedAt)
        }
        let retryRoot = home.appending(path: "Retry")
        let blocked = RecentLibrary(root: retryRoot, minimumFreeBytes: .max, now: { time })
        let firstPlay = time
        precondition(add(blocked, 0) == .lowSpace && blocked.items.isEmpty)
        precondition(blocked.retryableAfterLowSpace([("suno:test", 0)]).isEmpty)
        precondition(blocked.remember(key: "suno:test", title: "测试", viaFlash: false,
                                      artwork: 0, traits: [], data: Data()) == .lowSpace)
        let recovered = RecentLibrary(root: retryRoot, minimumFreeBytes: 0, now: { time })
        time.addTimeInterval(120)
        precondition(add(recovered, 1) == .saved && add(recovered, 0, playedAt: firstPlay) == .saved)
        precondition(recovered.items.map(\.key) == [keys[1], keys[0]])
        precondition(recovered.items.last?.date == firstPlay)
        precondition(add(recovered, 1, playedAt: firstPlay) == .outsideWindow)
        precondition(add(recovered, 2, playedAt: time.addingTimeInterval(-7 * 86400)) == .outsideWindow)
        let reopened = RecentLibrary(root: retryRoot, now: { time })
        precondition(reopened.items == recovered.items && reopened.audio(for: keys[0]) == audio[0])
        precondition(reopened.audio(for: keys[2]) == nil)
        print("PASS delayed storage retains playback order, dates and original audio. No stale or expired retry.")
        let store = load()
        add(store, 0)
        add(store, 1)
        time.addTimeInterval(86_400)
        add(store, 0)
        precondition(store.items.map(\.key) == [keys[0], keys[1]])
        let nextDay = load()
        precondition(nextDay.items == store.items && nextDay.items[0].date == time)
        precondition(nextDay.items[0].viaFlash && nextDay.items[1].artwork == 1)
        precondition(nextDay.items[0].traits == [.piano] && nextDay.audio(for: keys[0]) == audio[0])
        add(nextDay, 2)
        precondition(load().items.map(\.key) == [keys[2], keys[0]])
        let files = root.appending(path: "Originals")
        precondition((try? fm.contentsOfDirectory(atPath: files.path).count) == 2)
        let noSpace = RecentLibrary(root: root, minimumFreeBytes: .max, now: { time })
        precondition(add(noSpace, 1) == .lowSpace)
        precondition(load().items == nextDay.items)
        let favorites = FavoriteLibrary(root: home.appending(path: "Favorites"), minimumFreeBytes: 0)
        try favorites.add(key: keys[0], title: "保留", viaFlash: true, data: audio[0])
        let shared = home.appending(path: "Reference")
        func lowDisk() -> RecentLibrary {
            RecentLibrary(root: shared, favorites: favorites, minimumFreeBytes: .max,
                          minimumIndexFreeBytes: 0, now: { time })
        }
        let refs = lowDisk()
        precondition(add(refs, 0) == .saved && add(refs, 1) == .lowSpace)
        precondition(lowDisk().audio(for: keys[0]) == audio[0])
        precondition(!fm.fileExists(atPath: shared.appending(path: "Originals").path))
        precondition(refs.remember(key: keys[0], title: "测试", viaFlash: true, artwork: 1,
                                   traits: [], data: audio[1]) != .saved)
        precondition(refs.remember(key: keys[0], title: "校验异常", viaFlash: true, artwork: 1,
                                   traits: [], data: audio[1]) == .unavailable)
        try favorites.add(key: keys[1], title: "仅本次", viaFlash: true, data: audio[1], sessionOnly: true)
        precondition(add(refs, 1) == .lowSpace && lowDisk().items.count == 1)
        try favorites.add(key: keys[2], title: "可删除", viaFlash: true, data: audio[2])
        precondition(add(refs, 2) == .saved && lowDisk().audio(for: keys[2]) == audio[2])
        try favorites.remove(key: keys[2])
        refs.favoriteRemoved(keys[2])
        precondition(refs.items.map(\.key) == [keys[0]] && lowDisk().items == refs.items)
        let independent = RecentLibrary(root: shared, favorites: favorites, minimumFreeBytes: 0, now: { time })
        precondition(add(independent, 0) == .saved)
        independent.favoriteRemoved(keys[0])
        precondition(lowDisk().audio(for: keys[0]) == audio[0])
        independent.clear()
        precondition(lowDisk().items.isEmpty && favorites.audio(for: keys[0]) == audio[0])
        print("PASS reuse verified favorite under storage pressure, reject mismatched or private copies, unlink and clear.")
        time.addTimeInterval(7 * 86400)
        precondition(nextDay.audio(for: keys[0]) == nil && load().items.isEmpty)
        precondition((try? fm.contentsOfDirectory(atPath: files.path).isEmpty) == true)
        precondition(favorites.audio(for: keys[0]) == audio[0])
        print("Restart, metadata, recency, bounded original WAVs, low space, expiration and favorites passed.")

        let cloud = load()
        for i in 0...30 {
            cloud.remember(key: "suno:clip-\(i)", title: "音乐 \(i)", viaFlash: false, artwork: 1,
                           traits: [.jazz], data: audio[0])
        }
        cloud.remember(key: "suno:../../bad", title: "失效", viaFlash: false, artwork: 0,
                       traits: [], data: audio[0])
        let reloaded = load()
        precondition(reloaded.items.count == 30 && reloaded.items.first?.sunoID == "clip-30")
        precondition(reloaded.items.last?.sunoID == "clip-1" && reloaded.audio(for: "suno:clip-1") == nil)
        precondition((try? fm.contentsOfDirectory(atPath: files.path).isEmpty) == true)
        let index = root.appending(path: "recent-v1.json")
        let indexData = try Data(contentsOf: index)
        precondition(indexData.count < 20_000 && indexData.range(of: audio[0]) == nil)
        add(reloaded, 1)
        reloaded.clear()
        precondition(load().items.isEmpty && favorites.audio(for: keys[0]) == audio[0])
        precondition((try? fm.contentsOfDirectory(atPath: files.path).isEmpty) == true)
        print("30 tracks, no Suno audio written, invalid IDs rejected and explicit clear passed.")

        let protected = Data("damaged".utf8)
        try protected.write(to: index)
        let failed = load()
        precondition(add(failed, 0) == .unavailable)
        precondition(failed.items.isEmpty && (try? Data(contentsOf: index)) == protected)
        failed.clear()
        let external = home.appending(path: "external")
        try protected.write(to: external)
        try fm.createSymbolicLink(at: index, withDestinationURL: external)
        let invalid = load()
        add(invalid, 0)
        invalid.clear()
        precondition(invalid.items.isEmpty && (try? Data(contentsOf: external)) == protected)
        try fm.removeItem(at: index)
        let redirected = home.appending(path: "redirect")
        try fm.createSymbolicLink(at: redirected, withDestinationURL: root)
        add(RecentLibrary(root: redirected.appending(path: "subdir")), 0)
        precondition(!fm.fileExists(atPath: root.appending(path: "subdir").path))
        let modified = load()
        add(modified, 2)
        let wav = files.appending(path: "favorite-\(keys[2]).wav")
        let writer = try FileHandle(forWritingTo: wav)
        try writer.write(contentsOf: Data([0]))
        try writer.close()
        precondition(modified.audio(for: keys[2]) == nil && load().audio(for: keys[2]) == nil)
        print("Index damage, path isolation, altered recording checks passed.")
    }
}
