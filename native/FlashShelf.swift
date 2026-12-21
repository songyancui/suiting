import AVFoundation
import CryptoKit

/// A small, disposable pool of completed Flash recordings. The ACE library is never touched.
actor FlashShelf {
    private let root: URL
    private let minimumFreeBytes: Int64
    private let manager = FileManager.default
    private let maxCount: Int
    private let maxBytes = 480_000_000
    private var live: URL { root.appendingPathComponent("Live", isDirectory: true) }
    private var legacy: URL { root.appendingPathComponent("next-flash.wav") }

    init(root: URL = URL.cachesDirectory.appendingPathComponent("local.suiting.VoicePreview"),
         minimumFreeBytes: Int64 = 2_000_000_000, maxCount: Int = 24) {
        self.root = root
        self.minimumFreeBytes = minimumFreeBytes
        self.maxCount = max(1, maxCount)
    }

    private struct Entry {
        let url: URL
        let date: Date
        let size: Int
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    private func entry(_ url: URL) -> Entry? {
        guard let attrs = try? manager.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? Int, let date = attrs[.modificationDate] as? Date else { return nil }
        return Entry(url: url, date: date, size: size)
    }

    private func managedFiles() -> [Entry] {
        guard isDirectory(live), let urls = try? manager.contentsOfDirectory(at: live, includingPropertiesForKeys: nil)
        else { return [] }
        return urls.compactMap { url in
            guard url.lastPathComponent.range(of: #"^flash-[a-f0-9]{64}\.wav$"#, options: .regularExpression) != nil
            else { return nil }
            return entry(url)
        }
    }

    private func name(_ data: Data) -> String {
        "flash-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".wav"
    }

    private func duration(_ data: Data) -> Double? {
        guard (44...maxBytes).contains(data.count), data.starts(with: "RIFF".utf8),
              data.dropFirst(8).starts(with: "WAVE".utf8),
              data.withUnsafeBytes({ Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian) + 8 <= data.count }),
              let player = try? AVAudioPlayer(data: data),
              player.duration.isFinite, player.duration > 0, player.numberOfChannels > 0 else { return nil }
        return player.duration
    }

    struct Recording: Sendable {
        let key: String
        let data: Data
        let seconds: Double
    }

    func load(limit: Int? = nil, recent: Set<String> = []) -> [Data] {
        recordings(limit: limit, recent: recent).map(\.data)
    }

    func recordings(limit: Int? = nil, recent: Set<String> = []) -> [Recording] {
        guard isDirectory(root) else { return [] }
        var files = managedFiles()
        if let old = entry(legacy) { files.append(old) }
        var result: [Recording] = []
        var seen = Set<String>()
        var budget = maxBytes
        let heard = Set(recent.map { "flash-" + $0 + ".wav" })
        files.sort {
            let a = heard.contains($0.url.lastPathComponent), b = heard.contains($1.url.lastPathComponent)
            return a == b ? $0.date > $1.date : !a
        }
        for file in files {
            guard file.size <= budget, let audio = try? Data(contentsOf: file.url, options: .mappedIfSafe),
                  audio.count == file.size else { continue }
            let key = name(audio)
            guard file.url == legacy || key == file.url.lastPathComponent,
                  !seen.contains(key), let duration = duration(audio) else { continue }
            result.append(Recording(key: String(key.dropFirst(6).dropLast(4)), data: audio, seconds: duration))
            seen.insert(key)
            budget -= audio.count
            if result.count >= min(limit ?? maxCount, maxCount) { break }
        }
        return result
    }

    func save(_ data: Data) {
        guard duration(data) != nil else { return }
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            guard isDirectory(root),
                  let free = try manager.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? Int64,
                  free - Int64(data.count) >= minimumFreeBytes else { return }
            try manager.createDirectory(at: live, withIntermediateDirectories: true)
            guard isDirectory(live) else { return }
            let target = live.appendingPathComponent(name(data))
            if entry(legacy)?.size == data.count, (try? Data(contentsOf: legacy)) == data { return }
            if let attrs = try? manager.attributesOfItem(atPath: target.path),
               attrs[.type] as? FileAttributeType != .typeRegular { return }
            if entry(target)?.size == data.count, (try? Data(contentsOf: target)) == data { return }
            try data.write(to: target, options: .atomic)
            var bytes = 0
            for (index, file) in managedFiles().sorted(by: { $0.date > $1.date }).enumerated() {
                bytes += file.size
                if index >= maxCount || bytes > maxBytes { try? manager.removeItem(at: file.url) }
            }
        } catch {
            // The in-memory queue remains playable even if the cache is unavailable.
        }
    }
}
