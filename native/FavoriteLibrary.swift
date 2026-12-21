import AVFoundation
import CryptoKit
import Darwin

/// Each WAV carries its own tiny index entry. A single no-replace rename commits
/// both, and damage to one recording cannot invalidate the other favorites.
@MainActor final class FavoriteLibrary {
    struct Item: Codable, Identifiable, Equatable {
        let key: String
        let title: String
        let viaFlash: Bool
        var id: String { key }
        var sunoID: String? { key.hasPrefix("suno:") ? String(key.dropFirst(5)) : nil }
    }

    private enum Failure: LocalizedError {
        case invalid, unsafe, space
        var errorDescription: String? {
            switch self {
            case .invalid: return "收藏音频不完整或校验失败。"
            case .unsafe: return "收藏目录或文件异常，已保留原文件。"
            case .space: return "磁盘空间不足，暂时无法保存收藏。"
            }
        }
    }

    private let root: URL
    private let minimumFreeBytes: Int64
    private let tag = "local.suiting.favorite.v1"
    private let maxSize = 200_000_000
    private(set) var items: [Item] = []
    private var bookmarks: URL { root.appending(path: "suno-bookmarks.json") }
    private var damagedBookmarks = false

    init(root: URL, minimumFreeBytes: Int64 = 512_000_000) {
        self.root = root
        self.minimumFreeBytes = minimumFreeBytes
        guard let directory = try? directory(create: false),
              let files = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        // Index reads only. Verify audio lazily when a recording is requested.
        let entries = files.compactMap { name -> (Item, timespec)? in
            guard name.hasPrefix("favorite-"), name.hasSuffix(".wav"),
                  let (item, _, info) = try? entry(directory, name: name) else { return nil }
            return (item, info.st_birthtimespec)
        }
        items = entries.sorted {
            ($0.1.tv_sec, $0.1.tv_nsec) > ($1.1.tv_sec, $1.1.tv_nsec)
        }.map(\.0)
        if FileManager.default.fileExists(atPath: bookmarks.path) {
            guard let data = try? Data(contentsOf: bookmarks),
                  let saved = try? JSONDecoder().decode([Item].self, from: data),
                  saved.allSatisfy({ $0.sunoID != nil }) else { damagedBookmarks = true; return }
            items += saved
        }
    }

    // A stream is not a download grant. Store only the Suno clip reference.
    func bookmark(id: String, title: String) throws {
        guard !damagedBookmarks, id.range(of: #"^[a-zA-Z0-9_-]{1,200}$"#,
                                          options: .regularExpression) != nil else { throw Failure.unsafe }
        let song = Item(key: "suno:" + id, title: title, viaFlash: false)
        guard !items.contains(where: { $0.key == song.key }) else { return }
        _ = try directory(create: true)
        try JSONEncoder().encode([song] + items.filter { $0.sunoID != nil }).write(to: bookmarks, options: .atomic)
        items.insert(song, at: 0)
    }

    func add(key: String, title: String, viaFlash: Bool, data: Data) throws {
        guard validKey(key), !title.isEmpty, title.utf8.count <= 512,
              (44...maxSize).contains(data.count), digest(data) == key,
              data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WAVE".utf8),
              data.withUnsafeBytes({ Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian) + 8 <= data.count }),
              let audio = try? AVAudioPlayer(data: data), audio.duration.isFinite, audio.duration > 0
        else { throw Failure.invalid }
        let folder = try directory(create: true)
        let name = filename(key)
        if let existing = try? entry(folder, name: name) {
            guard try read(existing) == data else { throw Failure.unsafe }
            if !items.contains(existing.0) { items.insert(existing.0, at: 0) }
            return
        }
        var space = statfs()
        guard fstatfs(folder.fileDescriptor, &space) == 0,
              Int64(space.f_bavail) * Int64(space.f_bsize) - Int64(data.count) >= minimumFreeBytes
        else { throw Failure.space }
        let item = Item(key: key, title: title, viaFlash: viaFlash)
        let index = try JSONEncoder().encode(item)
        let temp = ".favorite-" + UUID().uuidString
        let fd = openat(folder.fileDescriptor, temp, O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
            guard index.withUnsafeBytes({ fsetxattr(fd, tag, $0.baseAddress, index.count, 0, XATTR_CREATE) }) == 0,
                  sameFile(folder, name: temp, fd: fd),
                  renameatx_np(folder.fileDescriptor, temp, folder.fileDescriptor, name, UInt32(RENAME_EXCL)) == 0
            else { throw Failure.unsafe }
        } catch {
            if sameFile(folder, name: temp, fd: fd) { _ = unlinkat(folder.fileDescriptor, temp, 0) }
            throw error
        }
        items.removeAll { $0.key == key }
        items.insert(item, at: 0)
    }

    func remove(key: String) throws {
        if key.hasPrefix("suno:") {
            guard !damagedBookmarks else { throw Failure.unsafe }
            _ = try directory(create: false)
            let kept = items.filter { $0.sunoID != nil && $0.key != key }
            try JSONEncoder().encode(kept).write(to: bookmarks, options: .atomic)
            items.removeAll { $0.key == key }
            return
        }
        guard validKey(key) else { throw Failure.invalid }
        guard let item = items.first(where: { $0.key == key }) else { return }
        let folder = try directory(create: false)
        let name = filename(key)
        let record = try entry(folder, name: name)
        guard record.0 == item, try read(record) != nil,
              sameFile(folder, name: name, fd: record.1.fileDescriptor),
              unlinkat(folder.fileDescriptor, name, 0) == 0 else { throw Failure.unsafe }
        items.removeAll { $0.key == key }
    }

    func audio(for key: String) -> Data? {
        guard validKey(key), let item = items.first(where: { $0.key == key }),
              let folder = try? directory(create: false),
              let record = try? entry(folder, name: filename(key)), record.0 == item else { return nil }
        return try? read(record)
    }

    private func validKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func filename(_ key: String) -> String { "favorite-\(key).wav" }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Walk from the filesystem root without following a user-controlled link.
    private func directory(create: Bool) throws -> FileHandle {
        guard root.isFileURL, root.path.hasPrefix("/") else { throw Failure.unsafe }
        var parts = root.path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { throw Failure.unsafe }
        if parts.first == "var" || parts.first == "tmp" { parts.insert("private", at: 0) }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var fd = open("/", flags)
        guard fd >= 0 else { throw Failure.unsafe }
        for part in parts {
            var next = openat(fd, part, flags)
            if next < 0 && errno == ENOENT && create && mkdirat(fd, part, 0o700) == 0 {
                next = openat(fd, part, flags)
            }
            _ = Darwin.close(fd)
            guard next >= 0 else { throw Failure.unsafe }
            fd = next
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private typealias Record = (Item, FileHandle, stat)

    private func entry(_ folder: FileHandle, name: String) throws -> Record {
        let fd = openat(folder.fileDescriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, (44...maxSize).contains(Int(info.st_size))
        else { throw Failure.unsafe }
        let count = fgetxattr(fd, tag, nil, 0, 0, 0)
        guard (1...4096).contains(count) else { throw Failure.unsafe }
        var index = Data(count: count)
        guard index.withUnsafeMutableBytes({ fgetxattr(fd, tag, $0.baseAddress, count, 0, 0) }) == count,
              let item = try? JSONDecoder().decode(Item.self, from: index), validKey(item.key),
              filename(item.key) == name, !item.title.isEmpty, item.title.utf8.count <= 512
        else { throw Failure.unsafe }
        return (item, handle, info)
    }

    private func read(_ record: Record) throws -> Data? {
        let count = Int(record.2.st_size)
        guard let data = try record.1.read(upToCount: count), data.count == count,
              digest(data) == record.0.key else { return nil }
        return data
    }

    private func sameFile(_ folder: FileHandle, name: String, fd: Int32) -> Bool {
        var original = stat(), current = stat()
        return fstat(fd, &original) == 0 && original.st_nlink == 1 &&
            fstatat(folder.fileDescriptor, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            original.st_dev == current.st_dev && original.st_ino == current.st_ino
    }
}
