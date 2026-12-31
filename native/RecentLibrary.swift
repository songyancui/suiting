import Foundation
import Darwin

/// A bounded history, independent of favorites. Only the caller knows whether
/// listening memory is enabled. Never pass free-form requests to this index.
@MainActor final class RecentLibrary {
    enum WriteResult { case saved, lowSpace, unavailable, outsideWindow }

    struct Item: Codable, Equatable, Identifiable {
        let key: String
        let title: String
        let viaFlash: Bool
        let date: Date
        let artwork: Int
        let traits: Set<MusicTrait>
        var plannedBacking: Set<InstrumentPart>?
        var preset: ACEControls.Preset?
        var vocalLanguage: Direction.VocalLanguage?
        var bpm: Int?
        var instrumentRole: InstrumentPart.Role?
        var bandStyle: Piece.BandStyle?
        // A general automatic band take is not evidence for hard rock.
        // Keep the marker independent from the rotating opening catalog.
        var suggestedBand: MusicTrait?
        // Optional for older local indexes. Only validated musical values
        // can be reused by a future "more like this" command.
        var meter: String?
        var keyscale: String?
        var drumPart: Direction.DrumPart?
        var requestedSeconds: Int?
        var id: String { key }
        var sunoID: String? { key.hasPrefix("suno:") ? String(key.dropFirst(5)) : nil }
    }

    private struct Entry: Codable, Equatable {
        let item: Item
        let bytes: Int
        // Only when the exact WAV is already in Favorites and a second
        // copy will not fit. Absent from all ordinary and legacy entries.
        var usesFavorite: Bool?
    }

    private let root: URL
    private let originals: FavoriteLibrary
    private let favorites: FavoriteLibrary?
    private let now: () -> Date
    private let maximumBytes: Int
    private let minimumFreeBytes: Int64
    private let indexReserve: Int64
    private let indexName = "recent-v1.json"
    private var entries: [Entry] = []
    private var damaged = false
    private(set) var items: [Item] = []
    #if SILENT_UI_TEST
    var clonedWrites: Int { originals.clonedWrites }
    var fullWrites: Int { originals.fullWrites }
    #endif

    init(root: URL, favorites: FavoriteLibrary? = nil, minimumFreeBytes: Int64? = nil,
         maximumBytes: Int = 400_000_000, minimumIndexFreeBytes: Int64? = nil,
         now: @escaping () -> Date = Date.init) {
        self.root = root
        self.favorites = favorites
        // The small JSON index can still advance for a verified existing WAV
        // or a remote reference. New recordings keep the full audio reserve.
        // An explicit storage policy applies to both kinds of writes.
        self.minimumFreeBytes = minimumFreeBytes ?? 1_500_000_000
        indexReserve = minimumIndexFreeBytes ?? minimumFreeBytes ?? 512_000_000
        self.maximumBytes = max(0, maximumBytes)
        self.now = now
        originals = FavoriteLibrary(root: root.appending(path: "Originals"), minimumFreeBytes: self.minimumFreeBytes)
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
        let liked = Set(favorites?.items.filter { $0.sessionOnly != true }.map(\.key) ?? [])
        entries = retained(decoded.filter {
            if $0.usesFavorite == true { return liked.contains($0.item.key) }
            return $0.item.sunoID != nil || available.contains($0.item.key)
        })
        items = entries.map(\.item)
        if entries != decoded, favorites != nil || !decoded.contains(where: { $0.usesFavorite == true }) {
            try? save(entries)
        }
        pruneOriginals()
    }

    private func availableBytes(create: Bool) -> Int64? {
        guard let folder = directory(create: create) else { return nil }
        var space = statfs()
        guard fstatfs(folder.fileDescriptor, &space) == 0 else { return nil }
        return Int64(space.f_bavail) * Int64(space.f_bsize)
    }

    private func hasFavorite(_ key: String) -> Bool {
        favorites?.items.contains { $0.key == key && $0.sessionOnly != true } == true
    }

    // One directory walk and one volume query for the whole pending list.
    // Recheck space, metadata and actual bytes in remember at write time.
    func retryableAfterLowSpace(_ pending: [(key: String, bytes: Int)]) -> Set<String> {
        guard !pending.isEmpty, !damaged, let available = availableBytes(create: false),
              available >= indexReserve else { return [] }
        return Set(pending.compactMap { key, bytes in
            if key.hasPrefix("suno:") { return validClipID(String(key.dropFirst(5))) ? key : nil }
            guard validRecording(key, bytes: bytes) else { return nil }
            if available - Int64(bytes) >= minimumFreeBytes || hasFavorite(key) ||
                originals.items.contains(where: { $0.key == key }) { return key }
            return nil
        })
    }

    @discardableResult
    func remember(key: String, title: String, viaFlash: Bool, artwork: Int,
                  traits: Set<MusicTrait>, data: Data, playedAt: Date? = nil,
                  plannedBacking: Set<InstrumentPart> = [], preset: ACEControls.Preset? = nil,
                  vocalLanguage: Direction.VocalLanguage? = nil, bpm: Int? = nil,
                  instrumentRole: InstrumentPart.Role? = nil, bandStyle: Piece.BandStyle? = nil,
                  suggestedBand: MusicTrait? = nil, meter: String? = nil, keyscale: String? = nil,
                  drumPart: Direction.DrumPart? = nil, sectionDrums: Bool = false,
                  requestedSeconds: Int? = nil) -> WriteResult {
        let remote = key.hasPrefix("suno:")
        // Pausing tempo learning cannot change the original request of
        // an identical recording. Never infer a new BPM from a title.
        let previous = entries.first(where: { $0.item.key == key })?.item
        let retainedBPM = Direction.recordedTempo(bpm) ?? Direction.recordedTempo(previous?.bpm)
        let role = instrumentRole ?? previous?.instrumentRole
        let style = bandStyle ?? (suggestedBand == nil ? previous?.bandStyle : nil)
        let general = suggestedBand ?? (bandStyle == nil ? previous?.suggestedBand : nil)
        let local = viaFlash && !remote
        let kit = sectionDrums ? nil : drumPart ?? previous?.drumPart
        let keepGeneral = local && style == nil && general == MusicTrait.band(in: traits)
        let item = Item(key: key, title: title, viaFlash: !remote && viaFlash, date: playedAt ?? now(),
                        artwork: artwork, traits: traits,
                        plannedBacking: viaFlash && !remote && !plannedBacking.isEmpty ? plannedBacking : nil,
                        preset: viaFlash && !remote ? preset : nil,
                        vocalLanguage: viaFlash && !remote ? vocalLanguage : nil,
                        bpm: viaFlash && !remote ? retainedBPM : nil,
                        instrumentRole: viaFlash && !remote && role.map({ traits.contains($0.trait) }) == true ? role : nil,
                        bandStyle: viaFlash && !remote && style?.matches(traits) == true ? style : nil,
                        suggestedBand: keepGeneral ? general : nil,
                        meter: local ? Direction.recordedMeter(meter) ?? Direction.recordedMeter(previous?.meter) : nil,
                        keyscale: local ? Direction.recordedKey(keyscale) ?? Direction.recordedKey(previous?.keyscale) : nil,
                        drumPart: local && kit?.isConsistent(with: traits) == true ? kit : nil,
                        requestedSeconds: local ? Direction.recordedDurationTarget(requestedSeconds ?? previous?.requestedSeconds) : nil)
        var entry = Entry(item: item, bytes: remote ? 0 : data.count)
        guard !damaged, valid(entry) else { return .unavailable }
        // A retry is storage work, not a new listen. Keep the original time,
        // never displace a newer listen and never resurrect an expired item.
        var candidates = entries.filter { $0.item.key != key }
        if let playedAt, entries.contains(where: { $0.item.key == key && $0.item.date > playedAt }) {
            return .outsideWindow
        }
        let position = playedAt == nil ? 0 : candidates.firstIndex { $0.item.date <= item.date } ?? candidates.count
        guard position < 30, item.date > cutoff else { return .outsideWindow }
        guard let available = availableBytes(create: true) else { return .unavailable }
        guard available >= indexReserve else { return .lowSpace }
        if !remote, !originals.items.contains(where: { $0.key == key }),
           available - Int64(entry.bytes) < minimumFreeBytes {
            guard hasFavorite(key) else { return .lowSpace }
            // A damaged source cannot be repaired by polling capacity. Avoid
            // repeatedly loading the same bad recording on the playback timer.
            guard favorites?.audio(for: key) == data else { return .unavailable }
            entry.usesFavorite = true
        }
        // Decide whether an original is needed before charging the history
        // budget. A borrowed recording only costs an index row.
        candidates.insert(entry, at: position)
        let next = retained(candidates)
        guard next.contains(entry) else { return .outsideWindow }
        do {
            if !remote && entry.usesFavorite != true {
                try originals.add(key: key, title: title, viaFlash: viaFlash, data: data,
                                  cloningFrom: favorites)
            }
            try save(next)
            entries = next
            items = next.map(\.item)
        } catch {
            // A failed history update must not interrupt the current song.
            pruneOriginals()
            if FavoriteLibrary.isSpaceError(error) { return .lowSpace }
            return .unavailable
        }
        pruneOriginals()
        return .saved
    }

    func saveFavorite(to library: FavoriteLibrary, key: String, title: String, viaFlash: Bool,
                      data: Data, sessionOnly: Bool) throws {
        let source = !sessionOnly && entries.contains {
            $0.item.key == key && $0.item.sunoID == nil && $0.usesFavorite != true &&
                $0.item.date > cutoff && $0.bytes == data.count
        }
        try library.add(key: key, title: title, viaFlash: viaFlash, data: data,
                        sessionOnly: sessionOnly, cloningFrom: source ? originals : nil)
    }

    func audio(for key: String) -> Data? {
        guard let entry = entries.first(where: { $0.item.key == key }), entry.item.sunoID == nil,
              entry.item.date > cutoff else { return nil }
        let source = entry.usesFavorite == true ? favorites : originals
        if entry.usesFavorite == true && !hasFavorite(key) { return nil }
        guard let data = source?.audio(for: key),
              data.count == entry.bytes else { return nil }
        return data
    }

    // Automatic bridges may use only an unexpired, local Recent entry.
    // A favorite is not an additional pool of recordings to browse.
    private func localEntry(_ key: String) -> (FavoriteLibrary, Int)? {
        guard let entry = entries.first(where: { $0.item.key == key }),
              entry.item.viaFlash, entry.item.sunoID == nil, entry.item.date > cutoff else { return nil }
        if entry.usesFavorite == true {
            guard let favorites, hasFavorite(key) else { return nil }
            return (favorites, entry.bytes)
        }
        return (originals, entry.bytes)
    }

    func prepareRead(_ key: String) -> FavoriteLibrary.AudioRead? {
        guard let (source, bytes) = localEntry(key) else { return nil }
        return source.prepareRead(key, bytes: bytes)
    }

    func contains(_ read: FavoriteLibrary.AudioRead) -> Bool {
        localEntry(read.key)?.0.contains(read) == true
    }

    // Removing a favorite invalidates only rows borrowing that exact file.
    // An independent recent copy is still playable.
    @discardableResult func favoriteRemoved(_ key: String) -> Bool {
        guard entries.contains(where: { $0.item.key == key && $0.usesFavorite == true }) else { return false }
        entries.removeAll { $0.item.key == key }
        items = entries.map(\.item)
        try? save(entries)
        return true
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
            let cost = entry.usesFavorite == true ? 0 : entry.bytes
            guard kept.count < 30, cost <= remaining else { break }
            kept.append(entry)
            remaining -= cost
        }
        return kept
    }

    private func valid(_ entry: Entry) -> Bool {
        let item = entry.item
        guard !item.title.isEmpty, item.title.utf8.count <= 512, item.artwork >= 0 else { return false }
        if let id = item.sunoID {
            return entry.usesFavorite != true && !item.viaFlash && entry.bytes == 0 && validClipID(id)
        }
        return validRecording(item.key, bytes: entry.bytes)
    }

    private func validClipID(_ id: String) -> Bool {
        id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil
    }

    private func validRecording(_ key: String, bytes: Int) -> Bool {
        (44...200_000_000).contains(bytes) &&
            key.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil
    }

    private func pruneOriginals() {
        let keep = Set(entries.compactMap { $0.usesFavorite == true ? nil : $0.item.key })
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
