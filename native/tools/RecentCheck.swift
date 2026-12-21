// swiftc -O native/{Direction,FlashPrompt,MusicPreview,MusicTraits,FavoriteLibrary,RecentLibrary,tools/RecentCheck}.swift -o /tmp/RecentCheck
import Foundation
import CryptoKit

@main @MainActor struct RecentCheck {
    static func key(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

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
        func load() -> RecentLibrary {
            RecentLibrary(root: root, minimumFreeBytes: 0, maximumBytes: audio[0].count * 2, now: { time })
        }
        func add(_ store: RecentLibrary, _ n: Int) {
            store.remember(key: keys[n], title: "测试 \(n)", viaFlash: n == 0,
                           artwork: n, traits: [.piano], data: audio[n])
        }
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
        add(noSpace, 1)
        precondition(load().items == nextDay.items)
        let favorites = FavoriteLibrary(root: home.appending(path: "Favorites"), minimumFreeBytes: 0)
        try favorites.add(key: keys[0], title: "保留", viaFlash: true, data: audio[0])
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
        add(failed, 0)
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
