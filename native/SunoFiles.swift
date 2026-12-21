import AVFoundation
import CryptoKit
import Darwin

/// Original files obtained from Suno's official download flow, independent of
/// login and listening memory. Streaming buffers never enter this store.
@MainActor final class SunoFiles {
    struct Item: Identifiable, Equatable {
        let id: String
        let title: String
        let url: URL
    }

    private struct Index: Codable {
        let id: String
        let title: String
        let digest: Data
    }

    private enum Failure: LocalizedError {
        case invalid, unsafe, space
        var errorDescription: String? {
            switch self {
            case .invalid: return "Suno 歌曲信息或音频不完整。"
            case .unsafe: return "无法安全保存这首歌，已保留原文件。"
            case .space: return "磁盘空间不足，请腾出空间后重试。"
            }
        }
    }

    private let root: URL
    private let minimumFreeBytes: Int64
    private let tag = "local.suiting.suno.download.v1"
    private let sizes = 44...128_000_000
    private(set) var items: [Item] = []

    init(root: URL, minimumFreeBytes: Int64 = 128_000_000) {
        self.root = root
        self.minimumFreeBytes = minimumFreeBytes
        guard let folder = try? directory(create: false),
              let files = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        // Only read metadata at startup. Verify the complete original on use.
        var entries: [(Item, timespec)] = []
        for name in files where name.hasSuffix(".mp3") {
            let id = String(name.dropLast(4))
            guard let record = try? entry(folder, id: id) else { continue }
            entries.append((item(record.index), record.info.st_birthtimespec))
        }
        items = entries.sorted {
            ($0.1.tv_sec, $0.1.tv_nsec) > ($1.1.tv_sec, $1.1.tv_nsec)
        }.map(\.0)
    }

    func audio(for id: String) -> Data? {
        guard let saved = items.first(where: { $0.id == id }),
              let folder = try? directory(create: false), let record = try? entry(folder, id: id),
              item(record.index) == saved, let data = try? read(record), playable(data) else { return nil }
        return data
    }

    func save(id: String, title: String, data: Data) throws {
        guard valid(id), validTitle(title), sizes.contains(data.count), playable(data) else { throw Failure.invalid }
        let folder = try directory(create: true)
        if let existing = try? entry(folder, id: id) {
            guard try read(existing) == data else { throw Failure.unsafe }
            if !items.contains(where: { $0.id == id }) { items.insert(item(existing.index), at: 0) }
            return
        }
        let directoryFD = folder.fileDescriptor
        defer { try? folder.close() }
        var space = statfs()
        guard fstatfs(directoryFD, &space) == 0,
              Int64(space.f_bavail) * Int64(space.f_bsize) - Int64(data.count) >= minimumFreeBytes
        else { throw Failure.space }
        let index = Index(id: id, title: title, digest: Data(SHA256.hash(data: data)))
        let metadata = try JSONEncoder().encode(index)
        let temp = ".suno-" + UUID().uuidString
        let fd = openat(directoryFD, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
            guard metadata.withUnsafeBytes({ fsetxattr(fd, tag, $0.baseAddress, metadata.count, 0, XATTR_CREATE) }) == 0
            else { throw Failure.unsafe }
            try handle.synchronize()
            guard sameFile(directoryFD, temp, fd),
                  renameatx_np(directoryFD, temp, directoryFD, id + ".mp3", UInt32(RENAME_EXCL)) == 0
            else { throw Failure.unsafe }
        } catch {
            if sameFile(directoryFD, temp, fd) { _ = unlinkat(directoryFD, temp, 0) }
            throw error
        }
        items.removeAll { $0.id == id }
        items.insert(item(index), at: 0)
    }

    private func item(_ index: Index) -> Item {
        Item(id: index.id, title: index.title, url: root.appendingPathComponent(index.id + ".mp3"))
    }

    private func valid(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private func validTitle(_ title: String) -> Bool {
        title.utf8.count <= 512 && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func playable(_ data: Data) -> Bool {
        guard let audio = try? AVAudioPlayer(data: data) else { return false }
        return audio.duration.isFinite && audio.duration > 0 && audio.numberOfChannels > 0
    }

    private func directory(create: Bool) throws -> FileHandle {
        guard root.isFileURL, root.path.hasPrefix("/") else { throw Failure.unsafe }
        var parts = root.path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { throw Failure.unsafe }
        // macOS maps these two system paths to /private.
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

    private typealias Record = (index: Index, handle: FileHandle, info: stat)

    private func entry(_ folder: FileHandle, id: String) throws -> Record {
        guard valid(id) else { throw Failure.invalid }
        let fd = openat(folder.fileDescriptor, id + ".mp3", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, sizes.contains(Int(info.st_size)) else { throw Failure.unsafe }
        let count = fgetxattr(fd, tag, nil, 0, 0, 0)
        guard (1...4096).contains(count) else { throw Failure.unsafe }
        var metadata = Data(count: count)
        guard metadata.withUnsafeMutableBytes({ fgetxattr(fd, tag, $0.baseAddress, count, 0, 0) }) == count,
              let index = try? JSONDecoder().decode(Index.self, from: metadata),
              index.id == id, validTitle(index.title), index.digest.count == 32 else { throw Failure.unsafe }
        return (index, handle, info)
    }

    private func read(_ record: Record) throws -> Data {
        let count = Int(record.info.st_size)
        guard let data = try record.handle.read(upToCount: count), data.count == count,
              Data(SHA256.hash(data: data)) == record.index.digest else { throw Failure.unsafe }
        return data
    }

    private func sameFile(_ directoryFD: Int32, _ name: String, _ fd: Int32) -> Bool {
        var original = stat(), current = stat()
        return fstat(fd, &original) == 0 && original.st_nlink == 1 &&
            fstatat(directoryFD, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            original.st_dev == current.st_dev && original.st_ino == current.st_ino
    }
}
