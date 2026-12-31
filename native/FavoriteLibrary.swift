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
        // Retain only the opt-out, never the request or its traits. Older
        // favorites and ordinary saves omit this field.
        let sessionOnly: Bool?
        var id: String { key }
        var sunoID: String? { key.hasPrefix("suno:") ? String(key.dropFirst(5)) : nil }
    }

    private enum Failure: LocalizedError {
        case invalid, unsafe, space, unavailable
        var errorDescription: String? {
            switch self {
            case .invalid: return "收藏音频不完整或校验失败。"
            case .unsafe: return "收藏目录或文件异常，已保留原文件。"
            case .space: return "磁盘空间不足，暂时无法保存收藏。"
            case .unavailable: return "暂时无法读取收藏目录的可用空间。"
            }
        }
    }

    static func isSpaceError(_ error: Error) -> Bool {
        if let failure = error as? Failure { return failure == .space }
        let detail = error as NSError
        return (detail.domain == NSPOSIXErrorDomain && detail.code == Int(ENOSPC)) ||
            (detail.domain == NSCocoaErrorDomain && detail.code == NSFileWriteOutOfSpaceError)
    }

    private let root: URL
    private let minimumFreeBytes: Int64
    private let tag = "local.suiting.favorite.v1"
    private let maxSize = 200_000_000
    private(set) var items: [Item] = []
    #if SILENT_UI_TEST
    var simulatedAvailableBytes: Int64?
    private(set) var clonedWrites = 0
    private(set) var fullWrites = 0
    var failAfterClone = false
    #endif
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
    func bookmark(id: String, title: String, sessionOnly: Bool = false) throws {
        guard !damagedBookmarks, id.range(of: #"^[a-zA-Z0-9_-]{1,200}$"#,
                                          options: .regularExpression) != nil else { throw Failure.unsafe }
        let song = Item(key: "suno:" + id, title: title, viaFlash: false,
                        sessionOnly: sessionOnly ? true : nil)
        guard !items.contains(where: { $0.key == song.key }) else { return }
        _ = try directory(create: true)
        try JSONEncoder().encode([song] + items.filter { $0.sunoID != nil }).write(to: bookmarks, options: .atomic)
        items.insert(song, at: 0)
    }

    // Read capacity from the destination descriptor rather than the model
    // or history volume. The write itself always rechecks this budget.
    private func writableBytes(in folder: FileHandle) throws -> Int64 {
        var space = statfs()
        guard fstatfs(folder.fileDescriptor, &space) == 0 else { throw Failure.unavailable }
        var available = Int64(space.f_bavail) * Int64(space.f_bsize)
        #if SILENT_UI_TEST
        available = simulatedAvailableBytes ?? available
        #endif
        return available >= minimumFreeBytes ? available - minimumFreeBytes : 0
    }

    func retryBudget() -> Int64? {
        guard let folder = try? directory(create: true) else { return nil }
        return try? writableBytes(in: folder)
    }

    func add(key: String, title: String, viaFlash: Bool, data: Data, sessionOnly: Bool = false,
             cloningFrom source: FavoriteLibrary? = nil) throws {
        guard validKey(key), !title.isEmpty, title.utf8.count <= 512,
              (44...maxSize).contains(data.count), Self.digest(data) == key,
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
        guard try writableBytes(in: folder) >= Int64(data.count)
        else { throw Failure.space }
        let item = Item(key: key, title: title, viaFlash: viaFlash, sessionOnly: sessionOnly ? true : nil)
        let index = try JSONEncoder().encode(item)
        // Keep the full space reserve even on APFS. Clones share blocks only
        // until one of the files changes. Each copy owns its own index.
        if !sessionOnly, let source, clone(from: source, into: folder, key: key, data: data, index: index) {
            #if SILENT_UI_TEST
            clonedWrites += 1
            #endif
        } else {
            try write(data, index: index, into: folder, name: name)
            #if SILENT_UI_TEST
            fullWrites += 1
            #endif
        }
        items.removeAll { $0.key == key }
        items.insert(item, at: 0)
    }

    private func write(_ data: Data, index: Data, into folder: FileHandle, name: String) throws {
        let temp = ".favorite-" + UUID().uuidString
        let fd = openat(folder.fileDescriptor, temp, O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw errno == ENOSPC ? Failure.space : Failure.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
            guard index.withUnsafeBytes({ fsetxattr(fd, tag, $0.baseAddress, index.count, 0, XATTR_CREATE) }) == 0
            else { throw errno == ENOSPC ? Failure.space : Failure.unsafe }
            guard sameFile(folder, name: temp, fd: fd) else { throw Failure.unsafe }
            guard renameatx_np(folder.fileDescriptor, temp, folder.fileDescriptor, name, UInt32(RENAME_EXCL)) == 0
            else { throw errno == ENOSPC ? Failure.space : Failure.unsafe }
        } catch {
            if sameFile(folder, name: temp, fd: fd) { _ = unlinkat(folder.fileDescriptor, temp, 0) }
            throw error
        }
    }

    // The caller has already verified the digest of data. Compare in bounded
    // chunks instead of allocating two more full-length WAVs on the main actor.
    private func matches(_ handle: FileHandle, data: Data) -> Bool {
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + 256 * 1024, data.endIndex)
            guard let bytes = try? handle.read(upToCount: end - offset),
                  bytes == data[offset..<end] else { return false }
            offset = end
        }
        return true
    }

    // fclonefileat also copies extended attributes. Permit only our one tag
    // and the system provenance attribute macOS may add to new files.
    private func plainRecording(_ fd: Int32, info: stat, bytes: Int) -> Bool {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_flags == 0,
              info.st_size == bytes else { return false }
        var names = [CChar](repeating: 0, count: 128)
        let count = flistxattr(fd, &names, 128, 0)
        guard count > 0 else { return false }
        let fields = Set(names.prefix(count).split(separator: 0).map {
            String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        })
        return fields == [tag] || fields == [tag, "com.apple.provenance"]
    }

    private func clone(from source: FavoriteLibrary, into folder: FileHandle, key: String,
                       data: Data, index: Data) -> Bool {
        let name = filename(key)
        guard let item = source.items.first(where: { $0.key == key }), item.sessionOnly != true,
              let origin = try? source.directory(create: false),
              let (record, file, info) = try? source.entry(origin, name: name), record == item,
              plainRecording(file.fileDescriptor, info: info, bytes: data.count),
              matches(file, data: data), sameFile(origin, name: name, fd: file.fileDescriptor)
        else { return false }
        let temp = ".favorite-" + UUID().uuidString
        guard fclonefileat(file.fileDescriptor, folder.fileDescriptor, temp, UInt32(CLONE_NOOWNERCOPY)) == 0
        else { return false }
        let fd = openat(folder.fileDescriptor, temp, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let copy = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer {
            if !published, sameFile(folder, name: temp, fd: fd) { _ = unlinkat(folder.fileDescriptor, temp, 0) }
            try? copy.close()
        }
        #if SILENT_UI_TEST
        if failAfterClone { return false }
        #endif
        var cloned = stat()
        guard fstat(fd, &cloned) == 0, cloned.st_dev == info.st_dev, cloned.st_ino != info.st_ino,
              plainRecording(fd, info: cloned, bytes: data.count), matches(copy, data: data),
              index.withUnsafeBytes({ fsetxattr(fd, tag, $0.baseAddress, index.count, 0, XATTR_REPLACE) }) == 0,
              sameFile(folder, name: temp, fd: fd),
              renameatx_np(folder.fileDescriptor, temp, folder.fileDescriptor, name, UInt32(RENAME_EXCL)) == 0
        else { return false }
        published = true
        return true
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

    // List availability from the independent favorite, never a recent,
    // a generator cache entry, or an in-memory copy. Audio is verified on
    // use. Explicit playback also permits a private, user-saved original.
    func originalURL(for key: String) -> URL? {
        guard validKey(key), let folder = try? directory(create: false),
              let file = try? entry(folder, name: filename(key)), file.0.key == key,
              sameFile(folder, name: filename(key), fd: file.1.fileDescriptor) else { return nil }
        return root.appendingPathComponent(filename(key))
    }

    func prepareFavorite(_ key: String) -> AudioRead? {
        guard validKey(key), let item = items.first(where: { $0.key == key }),
              let folder = try? directory(create: false),
              let record = try? entry(folder, name: filename(key)), record.0 == item else { return nil }
        return AudioRead(key: key, file: record.1, size: Int(record.2.st_size), modified: record.2.st_mtimespec)
    }

    // Only the index lookup and opening the validated descriptor need
    // the owner. Read and hash the large WAV off the main actor.
    struct AudioRead: Sendable {
        let key: String
        fileprivate let file: FileHandle
        fileprivate let size: Int
        fileprivate let modified: timespec

        nonisolated func load(maximumBytes: Int = .max) -> Data? {
            guard size <= maximumBytes, !Task.isCancelled else { return nil }
            var data = Data()
            data.reserveCapacity(size)
            while data.count < size {
                guard !Task.isCancelled,
                      let block = try? file.read(upToCount: min(1_048_576, size - data.count)),
                      !block.isEmpty else { return nil }
                data.append(block)
            }
            guard !Task.isCancelled, FavoriteLibrary.digest(data) == key else { return nil }
            return data
        }
    }

    func prepareRead(_ key: String, bytes: Int) -> AudioRead? {
        guard validKey(key), let item = items.first(where: { $0.key == key }),
              item.viaFlash, item.sessionOnly != true,
              let folder = try? directory(create: false),
              let record = try? entry(folder, name: filename(key)), record.0 == item,
              record.2.st_size == bytes else { return nil }
        return AudioRead(key: key, file: record.1, size: bytes, modified: record.2.st_mtimespec)
    }

    func contains(_ read: AudioRead) -> Bool {
        var info = stat()
        let fd = read.file.fileDescriptor
        guard fstat(fd, &info) == 0, info.st_size == read.size, info.st_nlink == 1,
              info.st_mtimespec.tv_sec == read.modified.tv_sec,
              info.st_mtimespec.tv_nsec == read.modified.tv_nsec,
              let folder = try? directory(create: false) else { return false }
        return sameFile(folder, name: filename(read.key), fd: fd)
    }

    private func validKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func filename(_ key: String) -> String { "favorite-\(key).wav" }

    nonisolated private static func digest(_ data: Data) -> String {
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
            if next < 0 && errno == ENOENT && create {
                if mkdirat(fd, part, 0o700) == 0 {
                    next = openat(fd, part, flags)
                } else if errno == ENOSPC {
                    _ = Darwin.close(fd)
                    throw Failure.space
                }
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
              Self.digest(data) == record.0.key else { return nil }
        return data
    }

    private func sameFile(_ folder: FileHandle, name: String, fd: Int32) -> Bool {
        var original = stat(), current = stat()
        return fstat(fd, &original) == 0 && original.st_nlink == 1 &&
            fstatat(folder.fileDescriptor, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            original.st_dev == current.st_dev && original.st_ino == current.st_ino
    }
}
