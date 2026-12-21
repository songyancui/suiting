// swiftc -O native/{FavoriteLibrary,tools/FavoriteCheck}.swift -o /tmp/FavoriteCheck
import Foundation
import CryptoKit

@main struct FavoriteCheck {
    static func wav(seconds: Int) -> Data {
        let bytes = seconds * 48_000 * 6
        var data = Data()
        func word(_ x: Int, width: Int = 4) {
            for i in 0..<width { data.append(UInt8(truncatingIfNeeded: x >> (8*i))) }
        }
        data.append(contentsOf: "RIFF".utf8); word(36 + bytes)
        data.append(contentsOf: "WAVEfmt ".utf8); word(16); word(1, width: 2); word(2, width: 2)
        word(48_000); word(288_000); word(6, width: 2); word(24, width: 2)
        data.append(contentsOf: "data".utf8); word(bytes); data.append(Data(count: bytes))
        return data
    }

    static func key(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func rejected(_ operation: () throws -> Void) {
        do { try operation(); fatalError("Expected rejection") } catch {}
    }

    @MainActor static func main() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let root = home.appendingPathComponent("Application Support/Suiting/Favorites", isDirectory: true)
        let a = wav(seconds: 1), b = wav(seconds: 57)
        let one = key(a), two = key(b)
        let library = FavoriteLibrary(root: root)
        precondition(library.items.isEmpty)
        rejected { try library.add(key: "../../outside", title: "无效", viaFlash: true, data: a) }
        rejected { try library.add(key: two, title: "错误摘要", viaFlash: true, data: a) }
        let bad = a.dropLast(4)
        rejected { try library.add(key: key(bad), title: "损坏", viaFlash: true, data: bad) }
        try library.add(key: one, title: "雨季以后", viaFlash: false, data: a)
        try library.add(key: one, title: "不同的标题", viaFlash: true, data: a)
        precondition(library.items.count == 1 && library.items[0].title == "雨季以后")
        let full = FavoriteLibrary(root: root, minimumFreeBytes: .max)
        rejected { try full.add(key: two, title: "夜航", viaFlash: true, data: b) }
        let start = ContinuousClock.now
        try library.add(key: two, title: "夜航", viaFlash: true, data: b)
        let saved = ContinuousClock.now
        let recovered = FavoriteLibrary(root: root)
        let loaded = ContinuousClock.now
        precondition(recovered.items.map(\.key) == [two, one])
        precondition(recovered.items[0].title == "夜航" && recovered.items[0].viaFlash)
        precondition(recovered.audio(for: two) == b)
        print("57 s WAV. Add", start.duration(to:saved), "index", saved.duration(to:loaded),
              "replay read + compare", loaded.duration(to:.now))
        try recovered.remove(key: two)
        precondition(FavoriteLibrary(root: root).items.map(\.key) == [one])
        let other = home.appendingPathComponent("external.wav")
        try a.write(to: other)
        let item = root.appendingPathComponent("favorite-\(one).wav")
        try fm.removeItem(at: item)
        try fm.createSymbolicLink(at: item, withDestinationURL: other)
        precondition(recovered.audio(for: one) == nil)
        rejected { try recovered.remove(key: one) }
        rejected { try recovered.add(key: one, title: "雨季以后", viaFlash: false, data: a) }
        try fm.removeItem(at: item)
        try a.write(to: item)
        rejected { try recovered.remove(key: one) }
        rejected { try recovered.add(key: one, title: "雨季以后", viaFlash: false, data: a) }
        precondition((try? Data(contentsOf: item)) == a && (try? Data(contentsOf: other)) == a)
        let link = home.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let redirected = FavoriteLibrary(root: link.appendingPathComponent("Subfolder"))
        rejected { try redirected.add(key: one, title: "雨季以后", viaFlash: false, data: a) }
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("Subfolder").path))
        try recovered.add(key: two, title: "夜航", viaFlash: true, data: b)
        let file = root.appendingPathComponent("favorite-\(two).wav")
        let writer = try FileHandle(forWritingTo: file)
        try writer.write(contentsOf: Data([0]))
        try writer.close()
        precondition(recovered.audio(for: two) == nil)
        rejected { try recovered.remove(key: two) }
        precondition(fm.fileExists(atPath: file.path))
        print("Favorites restart, original WAV, order, duplicates, removal, low space, damage and path isolation passed.")
    }
}
