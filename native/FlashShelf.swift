import AVFoundation
import CryptoKit

/// A small, disposable pool of completed local recordings. The ACE library is never touched.
actor FlashShelf {
    // A single file and byte budget across engines. Existing flash- files
    // predate provenance and remain available only to the default model.
    enum Source: String, Sendable, CaseIterable {
        case flash, turbo, sft
        #if SUITING_MAGENTA
        case magenta
        #endif
        var prefix: String { self == .flash ? "flash-" : "ace-" + rawValue + "-" }

        // Eviction and reading must agree about which models own files.
        // An optional engine's recordings belong only to builds that include it.
        static func manages(_ name: String) -> Bool {
            guard name.hasSuffix(".wav"),
                  let source = allCases.first(where: { name.hasPrefix($0.prefix) }) else { return false }
            let digest = name.dropFirst(source.prefix.count).dropLast(4).utf8
            return digest.count == 64 && digest.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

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
            guard Source.manages(url.lastPathComponent) else { return nil }
            return entry(url)
        }
    }

    private func name(_ data: Data, source: Source = .flash) -> String {
        source.prefix + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".wav"
    }

    private func duration(_ data: Data) -> Double? {
        guard (44...maxBytes).contains(data.count), data.starts(with: "RIFF".utf8),
              data.dropFirst(8).starts(with: "WAVE".utf8),
              data.withUnsafeBytes({ Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian) + 8 <= data.count }),
              let player = try? AVAudioPlayer(data: data),
              player.duration.isFinite, player.duration > 0, player.numberOfChannels > 0 else { return nil }
        return player.duration
    }

    // A request's time limit and the actual WAV can differ. Use the same
    // strict one-second boundary for the disk shortlist and the player.
    nonisolated static func matchesLength(_ seconds: Double, target: Int?) -> Bool {
        guard let target else { return true }
        return seconds.isFinite && abs(seconds - Double(target)) < 1
    }

    // The model writes PCM WAVs. Reject obvious length misses from
    // the header before mapping or hashing several long recordings.
    // A header can never qualify a file on its own.
    private func hasDifferentLength(_ url: URL, target: Int) -> Bool {
        guard let file = try? AVAudioFile(forReading: url),
              file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              file.length > 0, file.fileFormat.sampleRate > 0 else { return false }
        return !Self.matchesLength(Double(file.length) / file.fileFormat.sampleRate, target: target)
    }

    struct Recording: Sendable {
        let key: String
        let data: Data
        let seconds: Double
        var savedAt: Date? = nil
        var source: Source?
    }

    func load(limit: Int? = nil, recent: Set<String> = []) -> [Data] {
        recordings(limit: limit, recent: recent).map(\.data)
    }

    /// `validated` contains the key and byte count of each shelf recording
    /// already opened in the first pass. Both passes share one inventory cap.
    func recordings(limit: Int? = nil, recent: Set<String> = [],
                    preferred: Set<String> = [], prioritizePreferred: Bool = false,
                    excluding validated: [String: Int] = [:], blocked: Set<String> = [],
                    matching keys: Set<String>? = nil, targetSeconds: Int? = nil,
                    retainedBridgeBytes: Int = 0,
                    source: Source = .flash) -> [Recording] {
        let count = min(limit ?? maxCount, maxCount - validated.count)
        guard count > 0, !Task.isCancelled, isDirectory(root) else { return [] }
        var budget = maxBytes
        for size in validated.values {
            guard size >= 0, size <= budget else { return [] }
            budget -= size
        }
        // A targeted edit should never page in the entire opening shelf.
        if keys != nil {
            // A refill shares the edit budget with the unplayed file still
            // held in RAM, even when the new file is a different length.
            guard (0..<72_000_000).contains(retainedBridgeBytes) else { return [] }
            budget = min(budget, 72_000_000 - retainedBridgeBytes)
        }
        var seen = Set(validated.keys.map { source.prefix + $0 + ".wav" })
        // Blocked recordings consume neither an opening slot nor the byte
        // budget. Check the legacy unnamed WAV by its actual digest below.
        seen.formUnion(blocked.map { source.prefix + $0 + ".wav" })
        let wanted = keys.map { Set($0.map { source.prefix + $0 + ".wav" }) }
        var files = managedFiles().filter {
            $0.url.lastPathComponent.hasPrefix(source.prefix) && wanted?.contains($0.url.lastPathComponent) != false
        }
        let oldURL = legacy
        var oldRecording: (audio: Data, name: String)?
        if wanted == nil, source == .flash, let old = entry(oldURL), old.size <= budget {
            // Only the legacy file lacks a digest in its name. Resolve its
            // identity once if ranking requires it, without rewriting it.
            if recent.isEmpty && preferred.isEmpty {
                files.append(old)
            } else if let audio = try? Data(contentsOf: oldURL, options: .mappedIfSafe),
                      audio.count == old.size {
                oldRecording = (audio, name(audio))
                files.append(old)
            }
        }
        var result: [Recording] = []
        let heard = Set(recent.map { source.prefix + $0 + ".wav" })
        let matches = Set(preferred.map { source.prefix + $0 + ".wav" })
        // A declared preference can outweigh recency. A learned taste
        // only changes the order within each group of unheard/heard takes.
        func priority(_ file: Entry) -> Int {
            let key = file.url == oldURL ? oldRecording?.name ?? "" : file.url.lastPathComponent
            let recentPenalty = heard.contains(key) ? 1 : 0
            let mismatchPenalty = matches.contains(key) ? 0 : 1
            return prioritizePreferred ? mismatchPenalty * 2 + recentPenalty : recentPenalty * 2 + mismatchPenalty
        }
        files.sort {
            let a = priority($0), b = priority($1)
            if a != b { return a < b }
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.url.lastPathComponent < $1.url.lastPathComponent
        }
        for file in files {
            guard !Task.isCancelled else { return [] }
            // Skip a verified managed file before mapping, hashing or decoding
            // it again. A legacy name never substitutes for its content hash.
            guard file.size <= budget, !seen.contains(file.url.lastPathComponent) else { continue }
            if let targetSeconds, file.url != oldURL, hasDifferentLength(file.url, target: targetSeconds) {
                continue
            }
            let old = file.url == oldURL ? oldRecording : nil
            guard let audio = old?.audio ?? (try? Data(contentsOf: file.url, options: .mappedIfSafe)),
                  audio.count == file.size else { continue }
            let key = old?.name ?? name(audio, source: source)
            guard file.url == oldURL || key == file.url.lastPathComponent,
                  !seen.contains(key), let duration = duration(audio) else { continue }
            seen.insert(key)
            // Rejected lengths still cost bytes, but never a playable slot.
            budget -= audio.count
            guard Self.matchesLength(duration, target: targetSeconds) else { continue }
            result.append(Recording(key: String(key.dropFirst(source.prefix.count).dropLast(4)),
                                    data: audio, seconds: duration, savedAt: file.date, source: source))
            if result.count >= count { break }
        }
        return result
    }

    func save(_ data: Data, source: Source = .flash) {
        guard duration(data) != nil else { return }
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            guard isDirectory(root),
                  let free = try manager.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? Int64,
                  free - Int64(data.count) >= minimumFreeBytes else { return }
            try manager.createDirectory(at: live, withIntermediateDirectories: true)
            guard isDirectory(live) else { return }
            let target = live.appendingPathComponent(name(data, source: source))
            if source == .flash, entry(legacy)?.size == data.count, (try? Data(contentsOf: legacy)) == data { return }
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
