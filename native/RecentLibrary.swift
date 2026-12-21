import Foundation
import Darwin

/// A bounded history, independent of favorites. Only the caller knows whether
/// listening memory is enabled. Never pass free-form requests to this index.
@MainActor final class RecentLibrary {
    struct Item: Codable, Equatable, Identifiable {
        let key: String
        let title: String
        let viaFlash: Bool
        let date: Date
        let artwork: Int
        let traits: Set<MusicTrait>
        var id: String { key }
        var sunoID: String? { key.hasPrefix("suno:") ? String(key.dropFirst(5)) : nil }
    }

    private struct Entry: Codable, Equatable {
        let item: Item
        let bytes: Int
    }

    private let root: URL
    private let originals: FavoriteLibrary
    private let now: () -> Date
    private let maximumBytes: Int
    private let minimumFreeBytes: Int64
    private let indexName = "recent-v1.json"
    private var entries: [Entry] = []
    private var damaged = false
    private(set) var items: [Item] = []

    init(root: URL, minimumFreeBytes: Int64 = 1_500_000_000, maximumBytes: Int = 400_000_000,
         now: @escaping () -> Date = Date.init) {
        self.root = root
        self.minimumFreeBytes = minimumFreeBytes
        self.maximumBytes = max(0, maximumBytes)
        self.now = now
        originals = FavoriteLibrary(root: root.appending(path: "Originals"), minimumFreeBytes: minimumFreeBytes)
        guard let folder = directory(create: false) else { return }
        let fd = openat(folder.fileDescriptor, indexName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { damaged = errno != ENOENT; return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, regular(info), (2...128_000).contains(info.st_size),
              let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let decoded = try? JSONDecoder().decode([Entry].self, from: data),
              decoded.allSatisfy({ valid($0) }) else { damaged = true; return }
        // Audio reads and digest checks remain lazy on launch.
        let available = Set(originals.items.map(\.key))
        entries = retained(decoded.filter { $0.item.sunoID != nil || available.contains($0.item.key) })
        items = entries.map(\.item)
        if entries != decoded { try? save(entries) }
        pruneOriginals()
    }

    func remember(key: String, title: String, viaFlash: Bool, artwork: Int,
                  traits: Set<MusicTrait>, data: Data) {
        let remote = key.hasPrefix("suno:")
        let item = Item(key: key, title: title, viaFlash: !remote && viaFlash, date: now(),
                        artwork: artwork, traits: traits)
        let entry = Entry(item: item, bytes: remote ? 0 : data.count)
        guard !damaged, valid(entry), entry.bytes <= maximumBytes,
              let folder = directory(create: true) else { return }
        var space = statfs()
        guard fstatfs(folder.fileDescriptor, &space) == 0,
              Int64(space.f_bavail) * Int64(space.f_bsize) >= minimumFreeBytes else { return }
        do {
            if !remote {
                try originals.add(key: key, title: title, viaFlash: viaFlash, data: data)
            }
            let next = retained([entry] + entries.filter { $0.item.key != key })
            try save(next)
            entries = next
            items = next.map(\.item)
        } catch {
            // A failed history update must not interrupt the current song.
        }
        pruneOriginals()
    }

    func audio(for key: String) -> Data? {
        guard let entry = entries.first(where: { $0.item.key == key }), entry.item.sunoID == nil,
              entry.item.date > cutoff, let data = originals.audio(for: key),
              data.count == entry.bytes else { return nil }
        return data
    }

    func clear() {
        entries.removeAll()
        items.removeAll()
        if let folder = directory(create: false) {
            var info = stat()
            if fstatat(folder.fileDescriptor, indexName, &info, AT_SYMLINK_NOFOLLOW) == 0,
               regular(info), unlinkat(folder.fileDescriptor, indexName, 0) == 0 { damaged = false }
        }
        pruneOriginals()
    }

    private var cutoff: Date { now().addingTimeInterval(-7 * 86400) }

    private func retained(_ candidates: [Entry]) -> [Entry] {
        var remaining = maximumBytes
        var seen = Set<String>()
        let earliest = cutoff
        var kept: [Entry] = []
        for entry in candidates where entry.item.date > earliest && seen.insert(entry.item.key).inserted {
            guard kept.count < 30, entry.bytes <= remaining else { break }
            kept.append(entry)
            remaining -= entry.bytes
        }
        return kept
    }

    private func valid(_ entry: Entry) -> Bool {
        let item = entry.item
        guard !item.title.isEmpty, item.title.utf8.count <= 512, item.artwork >= 0 else { return false }
        if let id = item.sunoID {
            return !item.viaFlash && entry.bytes == 0 && id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#,
                                                               options: .regularExpression) != nil
        }
        return (44...200_000_000).contains(entry.bytes) &&
            item.key.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil
    }

    private func pruneOriginals() {
        let keep = Set(items.map(\.key))
        for file in originals.items where file.sunoID == nil && !keep.contains(file.key) {
            try? originals.remove(key: file.key)
        }
    }

    private func regular(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1
    }

    private func save(_ entries: [Entry]) throws {
        guard let folder = directory(create: false) else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        if fstatat(folder.fileDescriptor, indexName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard regular(info) else { throw CocoaError(.fileWriteNoPermission) }
        } else if errno != ENOENT { throw CocoaError(.fileWriteNoPermission) }
        try JSONEncoder().encode(entries).write(to: root.appending(path: indexName), options: .atomic)
    }

    private func directory(create: Bool) -> FileHandle? {
        var path = root.path.split(separator: "/").map(String.init)
        guard root.isFileURL, root.path.hasPrefix("/"), !path.isEmpty,
              !path.contains(".."), !path.contains(".") else { return nil }
        if path.first == "var" || path.first == "tmp" { path.insert("private", at: 0) }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var fd = open("/", flags)
        guard fd >= 0 else { return nil }
        for part in path {
            var next = openat(fd, part, flags)
            if next < 0 && errno == ENOENT && create && mkdirat(fd, part, 0o700) == 0 {
                next = openat(fd, part, flags)
            }
            _ = Darwin.close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
