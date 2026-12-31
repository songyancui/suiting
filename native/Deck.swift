import Foundation
import AVFoundation
import Combine

private extension Piece {
    // A favorite can be reconstructed several times in the same session.
    // Its original numeric ID survives, but a title-only row no longer
    // carries the arrangement. Decide this on the piece, not on a single
    // transient Track wrapper that is replaced by favorite playback.
    var hasOriginalRecipe: Bool {
        id < 900_000_000 && (savedTitle == nil || personalization != nil ||
            direction != Direction(sessionOnly: direction.sessionOnly))
    }

    // Same information as a favorite reopened after clearing the profile.
    var withoutRecipe: Piece {
        Piece(id: id, direction: Direction(sessionOnly: direction.sessionOnly), viaFlash: viaFlash,
              savedTitle: title, sunoID: sunoID)
    }
}

// In-memory counters for this player window only. Sum only completed takes,
// excluding retries, duplicate results and one-off startup inventory.
struct LiveTiming {
    private var recent: [(seconds: Double, elapsed: Double)] = []
    private var waitStarted: TimeInterval?
    private var total: TimeInterval = 0
    private var longest: TimeInterval = 0
    private(set) var waitCount = 0

    mutating func generated(seconds: Double, elapsed: Double) {
        guard seconds.isFinite && elapsed.isFinite && seconds > 0 && elapsed > 0 else { return }
        recent.append((seconds, elapsed))
        if recent.count > 5 { recent.removeFirst() }
    }

    // Use the ratio of totals, not the mean of the individual speeds.
    // Rounding is for display only, including on machines just below 1x.
    private var renderCost: Double? {
        let elapsed = recent.reduce(0.0) { $0 + $1.elapsed }
        let produced = recent.reduce(0.0) { $0 + $1.seconds }
        guard recent.count >= 2, elapsed >= 10, produced > 0 else { return nil }
        let cost = elapsed / produced
        return cost.isFinite && cost > 0 ? cost : nil
    }

    var secondsPerMinute: Int? {
        guard let cost = renderCost else { return nil }
        return Int(exactly: (60 / cost).rounded())
    }

    var slowerThanPlayback: Bool { (renderCost ?? 0) > 1 }

    static let renderMargin: Double = 5

    // Two successful takes are the minimum for a device-specific estimate.
    // Do not infer a fast machine from tiny cached clips or one warm-up.
    func renderEstimate(requestedSeconds: Int?) -> Double? {
        guard let cost = renderCost else { return nil }
        let seconds = min(90, Double(requestedSeconds ?? 56)) * cost + Self.renderMargin
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    func supplyHorizon(requestedSeconds: Int?) -> Double? {
        // The stock target is capped. The same cap would make us stop
        // covering a real, still-running job on a slower machine.
        renderEstimate(requestedSeconds: requestedSeconds).map { min(150, max(60, $0)) }
    }

    func regularTarget(requestedSeconds: Int?) -> Double? {
        guard let cost = renderCost, cost > 1, (requestedSeconds ?? 56) <= 90 else { return nil }
        return supplyHorizon(requestedSeconds: requestedSeconds)
    }

    mutating func update(waiting: Bool, at time: TimeInterval) {
        if waiting {
            if waitStarted == nil { waitStarted = time; waitCount += 1 }
        } else if let start = waitStarted {
            let interval = max(0, time - start)
            total += interval
            longest = max(longest, interval)
            waitStarted = nil
        }
    }

    func waits(at time: TimeInterval) -> (total: Double, longest: Double) {
        let current = max(0, time - (waitStarted ?? time))
        return (total + current, max(longest, current))
    }
}

// Plan with metadata only. At most three distinct takes are considered
// together. The output is a single index, never a committed playlist.
enum EditRelay {
    struct Option {
        let seconds: Double
        let playable: Bool
    }

    static func first(_ options: [Option], needed: Double?, live: Bool, historySlots: Int?) -> Int? {
        guard let initial = options.firstIndex(where: \.playable) else { return nil }
        guard let needed, needed.isFinite, options.count > 1 else { return initial }
        // Overlap into another bridge is at most 450 ms. The final fade
        // into a ready LIVE take can use up to 1.5 seconds.
        func span(_ index: Int, last: Bool) -> Double {
            let seconds = options[index].seconds
            return seconds - min(last && live ? 1.5 : 0.45, seconds * 0.20)
        }
        var longest = initial
        var enough: Int?
        for i in options.indices where options[i].playable {
            let length = options[i].seconds
            if length > options[longest].seconds { longest = i }
            if span(i, last: true) >= needed && (enough.map { length < options[$0].seconds } ?? true) {
                enough = i
            }
        }
        if let enough { return enough }
        let slots = min(3, historySlots ?? 3, options.count)
        guard slots >= 2 else { return longest }

        // Keep the replay limits in the forecast as well as at the actual
        // boundary. Assume no fade for eligibility so a late tick cannot
        // make the only legal continuation too long.
        func mayFollow(_ i: Int, after elapsed: Double) -> Bool {
            guard historySlots != nil else { return true }
            let left = needed - elapsed
            return left > LiveTiming.renderMargin && options[i].seconds <= left + 30
        }
        var firstIndex: Int?
        var best = Double.infinity
        func consider(_ i: Int, _ length: Double) {
            guard length >= needed else { return }
            // Permutations of the same spans can differ by a few ULPs.
            // Compare ties below one audio frame, after the coverage check.
            let tied = abs(length - best) < 1e-9
            if (!tied && length < best) || (tied && firstIndex.map { options[i].seconds > options[$0].seconds } == true) {
                best = length
                firstIndex = i
            }
        }
        // Prefer fewer changes. If two plans cover the same time, use
        // the longer first take, then the existing playback order.
        for i in options.indices where options[i].playable {
            for j in options.indices where i != j && mayFollow(j, after: options[i].seconds) {
                consider(i, span(i, last: false) + span(j, last: true))
            }
        }
        if let firstIndex { return firstIndex }
        if slots == 3 {
            for i in options.indices where options[i].playable {
                for j in options.indices where i != j && mayFollow(j, after: options[i].seconds) {
                    let elapsed = options[i].seconds + options[j].seconds
                    let paired = span(i, last: false) + span(j, last: false)
                    for k in options.indices where i != k && j != k && mayFollow(k, after: elapsed) {
                        consider(i, paired + span(k, last: true))
                    }
                }
            }
        }
        return firstIndex ?? longest
    }
}

@MainActor final class Deck: NSObject, ObservableObject {
    @Published private(set) var piece = Piece(id: 0, direction: Direction())
    private var revisedBand: (serial: Int, variation: Int)?
    @Published private(set) var direction = Direction() {
        didSet {
            if direction != oldValue { automaticLoop = nil }
            revisedBand = nil
            refreshRequestPreferences()
            if !onlyNextTrack {
                let openStyle = direction.onlyFixedControls || engine?.memory.adaptsAroundVoice(direction) == true
                let next = !direction.sessionOnly && openStyle ? direction : nil
                if next != controlledDirection {
                    controlledDirection = next
                    controlledRotation = Rotation()
                }
            }
        }
    }
    // An empty LIVE queue suspends sound without cancelling the listener's intent.
    @Published private(set) var playbackRequested = true {
        didSet {
            if !playbackRequested {
                endWatch?.cancel()
                output?.delegate = nil
                recordingDelegate = nil
            }
            trackWait()
        }
    }
    var playing: Bool {
        playbackRequested && !buffering && !(waiting && wantsFlash && !online && output == nil)
    }
    @Published private(set) var live = false { didSet { trackWait() } }
    @Published private(set) var history: [Piece] = []
    @Published private(set) var favorites: [Piece] = []
    @Published private(set) var playingFavorites = false
    @Published private(set) var favoriteNotice: String?
    // A storage retry belongs to the original heart, never to the player
    // that happens to be active when storage becomes available again.
    private struct FavoriteRetry {
        let id = UUID()
        let track: Track
        let moment: ListeningMemory.LikeMoment?
        var automatic = true
        var key: String { track.key }
    }
    @Published private var unsavedFavorites: [FavoriteRetry] = []
    private var nextFavoriteCheck: TimeInterval?
    var unsavedFavoriteCount: Int {
        unsavedFavorites.count + (pendingLike ? 1 : 0) + (finishingLike == nil ? 0 : 1)
    }
    var nextFavoriteRetry: (key: String, title: String, count: Int, id: UUID, automatic: Bool)? {
        guard let first = unsavedFavorites.first else { return nil }
        return (first.key, first.track.piece.title, unsavedFavorites.count, first.id, first.automatic)
    }
    private var noticeTask: Task<Void, Never>?
    private var favoriteLibrary: FavoriteLibrary?
    private var favoriteOrder = [String]()
    private var favoriteRead: Task<Void, Never>?
    private var favoriteSpare: (read: FavoriteLibrary.AudioRead, data: Data)?
    private var failedOriginals = Set<String>()
    @Published private(set) var error: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var waiting = false { didSet { trackWait() } }
    @Published private(set) var repeating = false
    @Published private(set) var generating = false
    struct WebSong: Identifiable {
        let id: String
        let title: String
    }
    @Published var webSong: WebSong?
    private var pendingLibrarySong: (WebSong, Data)?
    private var favoriteIssueKey: String?
    @Published var favoriteIssue: String? { didSet { favoriteIssueKey = nil } }
    @Published private(set) var preparingAhead = false
    private static let preparationLimit = 24
    private var extraBudget = 0

    // Metadata outlives the in-memory WAV only for the bounded, current
    // listening session. It never owns decoded audio or a retained lyric sheet.
    private struct TrackInfo {
        let piece: Piece
        let key: String
        let traits: Set<MusicTrait>
        let plannedBacking: Set<InstrumentPart>
        var preset: ACEControls.Preset?
        var submission: ListeningMemory.SongSettings.Recording?
        var restoredLanguage: Direction.VocalLanguage?
        var vocalLanguage: Direction.VocalLanguage? { submission?.language ?? restoredLanguage }
        var restoredBPM: Int?
        var recordedBPM: Int? { submission?.bpm ?? restoredBPM }
        var restoredRole: ListeningMemory.InstrumentRole?
        var restoredBand: Piece.BandStyle?
        var bandStyle: Piece.BandStyle? { submission?.bandStyle ?? restoredBand }
        var instrumentRole: ListeningMemory.InstrumentRole? { submission?.instrumentRole ?? restoredRole }
        var arrangement: ListeningMemory.Arrangement?
        let seconds: Double
        var savedAt: Date?
        // Session-only provenance. A favorite or a recent row naming
        // "local" cannot identify the model that produced the file.
        var source: FlashShelf.Source?
        // A short original can cover the job that made it. Once the
        // requested length changes, reuse needs the same check as disk stock.
        var lengthSuperseded = false
        var needsLengthCheck: Bool { savedAt != nil || lengthSuperseded }

        func fits(_ request: Direction) -> Bool {
            if needsLengthCheck, !FlashShelf.matchesLength(seconds, target: request.targetSeconds) { return false }
            if piece.direction == request { return true }
            // Cached tags do not encode exclusions, solo roles, a story, language
            // or numeric controls. Reuse by tags only for simple, known requests.
            guard request != Direction(), !request.requiresExactMatch,
                  !piece.direction.requiresExactMatch else { return false }
            if let piano = request.piano {
                let wanted: MusicTrait = piano == .more ? .piano : piano == .less ? .sparsePiano : .noPiano
                guard traits.contains(wanted) else { return false }
            }
            if let feel = request.feel {
                guard traits.contains(feel == .calm ? .calm : .brisk) else { return false }
            }
            return request.piano != nil || request.feel != nil
        }
    }

    @dynamicMemberLookup
    private struct Track {
        var info: TrackInfo
        let data: Data
        var lyricSheet: Direction.LyricSheet?

        init(piece: Piece, data: Data, key: String, traits: Set<MusicTrait>, seconds: Double? = nil,
             arrangement: ListeningMemory.Arrangement? = nil, plannedBacking: Set<InstrumentPart> = []) {
            self.init(info: TrackInfo(piece: piece, key: key, traits: traits, plannedBacking: plannedBacking,
                arrangement: arrangement ?? (piece.viaFlash ? ListeningMemory.arrangement(in: piece.effectiveDirection) : nil),
                seconds: seconds ?? (try? AVAudioPlayer(data: data).duration) ?? 0), data: data)
        }

        init(info: TrackInfo, data: Data) {
            self.info = info
            self.data = data
        }

        subscript<T>(dynamicMember field: KeyPath<TrackInfo, T>) -> T { info[keyPath: field] }
        subscript<T>(dynamicMember field: WritableKeyPath<TrackInfo, T>) -> T {
            get { info[keyPath: field] }
            set { info[keyPath: field] = newValue }
        }

        func fits(_ request: Direction) -> Bool { info.fits(request) }
    }
    @Published private var queue: [Track] = []
    @Published private var reserves: [Track] = []
    // Transition stock must never satisfy the new request or reduce its
    // rendering priority. At most one evicted recording can be read ahead.
    private var sessionTracks = [Int: TrackInfo]()
    private var replayRead: Task<Void, Never>?
    private var replaySpares: [(track: Track, read: FavoriteLibrary.AudioRead)] = []
    private var rotationKeys = Set<String>()
    private var historyPrefetch: Task<Void, Never>?
    private var shelfBridgeLoader: Task<Void, Never>?
    private var prefetchedBridge: (track: Track, read: FavoriteLibrary.AudioRead)?
    private var editVeto: EditVeto?
    private struct EditBuffer {
        var unheard = Set<String>()
        var history = Set<String>()
        // One explicit choice in Recents. Never mix it into the automatic
        // history pool, including when another edit supersedes this one.
        var selectedRecent: String?
        // Prior styles qualify only for a verifiable request to return to
        // that band. They are never generic fallback recordings.
        var bandOnly = Set<String>()
        // A strict intermediate edit cannot play anything from this set.
        // Keep only identities, not bytes or a new replay allowance.
        var parkedHistory = Set<String>()
        var awaitingRead = false
        var recovered = [Track]()
        var loadingShelf = false
        var allowsRefill = false
        // This belongs to the audible programme, not one generation ticket.
        // Refining the same request cannot refill the replay allowance.
        private(set) var replays = 0
        var isEmpty: Bool {
            selectedRecent == nil && unheard.isEmpty && history.isEmpty && !loadingShelf && recovered.isEmpty
        }

        mutating func consume(_ key: String) {
            if key == selectedRecent { selectedRecent = nil }
            unheard.remove(key)
            recovered.removeAll { $0.key == key }
            guard history.remove(key) != nil else { return }
            replays += 1
            if replays >= 3 { history.removeAll() }
        }
        mutating func removeAll() { self = Self() }
    }
    private var editBuffer = EditBuffer() {
        didSet {
            if editBuffer.isEmpty { editVeto = nil }
            if !editBuffer.loadingShelf {
                shelfBridgeLoader?.cancel()
                shelfBridgeLoader = nil
            }
            if (editBuffer.history.isEmpty && editBuffer.selectedRecent == nil) ||
                editBuffer.selectedRecent != oldValue.selectedRecent || editBuffer.replays != oldValue.replays {
                cancelHistoryPrefetch()
            }
        }
    }
    private var startingSeedID = 0
    @Published private(set) var playingEditBuffer = false
    private let shelf: FlashShelf
    private var savedAudio: [FlashShelf.Recording] = []
    private var cacheSerial = 900_000_000
    #if SILENT_UI_TEST
    var beforeReserveMergeForCheck: (() -> Void)?
    #endif
    private var reserveLoader: Task<Void, Never>?
    private var usesOpeningShelf = false
    private var priorModelKeys = Set<String>()
    // A privacy change rebuilds the shelf and discards history. Keep the
    // playback cursor independent: only process-local fingerprints of the last
    // 30 local takes, never persisted or used to rank, learn or block replay.
    private var consumedLocal: [Int] = []
    // Keep only the last two automatic palettes in this session. Neither
    // restored history nor private/manual plays can steer discovery.
    private struct Palette {
        let genres: Set<MusicTrait>
        let instruments: Set<MusicTrait>
        let lead: ListeningMemory.Arrangement.Part?
        let single: ListeningMemory.InstrumentRole?

        init(_ track: Track, ignoring corrected: Set<MusicTrait>) {
            let traits = track.traits.subtracting(corrected)
            genres = traits.filter { $0.group == "style" }
            instruments = traits.filter { $0.group == "instrument" || $0 == .piano }
            lead = (track.arrangement?.lead).flatMap { corrected.contains($0.trait) ? nil : $0 }
            single = track.instrumentRole.flatMap { corrected.contains($0.trait) ? nil : $0 }
        }

        // Vary one repeated detail. Missing labels or an omitted piano
        // alone aren't evidence of a different sound.
        func varies(_ last: Self, _ earlier: Self) -> Bool {
            if let lead, let previous = last.lead, previous == earlier.lead, lead != previous { return true }
            if let single, let previous = last.single, previous == earlier.single,
               single.part.trait == previous.part.trait, single != previous { return true }
            func changes(_ next: Set<MusicTrait>, _ a: Set<MusicTrait>, _ b: Set<MusicTrait>) -> Bool {
                let repeated = a.intersection(b)
                return !repeated.isEmpty && !next.isEmpty && next.isDisjoint(with: repeated)
            }
            return changes(genres, last.genres, earlier.genres) ||
                changes(instruments, last.instruments, earlier.instruments)
        }
    }
    // Rendering and listening advance independently when LIVE is ahead.
    // A song's serial identifies its take and seed, not a recommendation slot.
    private struct Rotation {
        var picks = 0
        var nextRender = 0
        var latest: Palette?
        var earlier: Palette?

        func next(after pending: Int) -> Int { max(nextRender, picks + pending) }

        mutating func heard(_ palette: Palette?) {
            picks += 1
            earlier = palette == nil ? nil : latest
            latest = palette
        }
    }

    private var automaticRotation = Rotation()
    private var controlledRotation = Rotation()
    private var controlledDirection: Direction?
    private var rotationRevision = 0

    private func rotation(for value: Direction) -> Rotation? {
        if value == Direction() { return automaticRotation }
        if wantsFlash, !online, value == controlledDirection { return controlledRotation }
        return nil
    }

    private var currentRotation: Rotation? { onlyNextTrack ? nil : rotation(for: direction) }

    private func resetRotation() {
        automaticRotation = Rotation()
        controlledRotation = Rotation()
        rotationRevision += 1
    }
    private var checkingStartup = false { didSet { trackWait() } }
    private var skipped: [String] = []
    // The short skip cooldown and manual replay must never revoke an
    // explicit recording rule. Keep this session's choices off disk.
    private var sessionExclusions = Set<String>()
    private var blockedRecordings = Set<String>()
    private var pendingRule: (ticket: Int, remember: Bool)?
    // A temporary request for the *next* take must not hide the undo
    // for a persistent rule just created on this public recording.
    private var reversibleRuleKey: String?
    private var held: [Track] = []
    private var historyKeys: [Int: String] = [:]
    private var historySerial = 1_000_000_000
    private var playedAt: [String: Date] = [:]
    // Keys only. The bounded replay history already holds the audio.
    @Published private var recentIssues: [String: RecentLibrary.WriteResult] = [:]
    // A recent entry sometimes borrows the saved favorite. Removing
    // that favorite must not recreate a disk copy. Only a subsequent
    // explicit save may rebind the still-retained listen.
    private var detachedRecent = Set<String>()
    @Published private var historyWriter: Task<Void, Never>?
    private var nextHistoryCheck: TimeInterval?
    private let historyAudioLimit: Int
    private var shouldLogPlay = false
    private var previousSession: Set<String> = []
    private var followDirection: Direction?
    private var followsPlayingTake = false
    private var retiredReference: Int?
    // Pausing memory still allows private edits to the audible track.
    // Only an explicit clear erases its recipe, including a pending master.
    private var clearedRecordingID: Int?
    private var appliedDirection = Direction()
    private(set) var fallbackCount = 0
    private(set) var gapCount = 0
    private var engine: GeneratorStore?
    private var subscriptions: Set<AnyCancellable> = []
    private var server: FlashClient?
    #if SUITING_MAGENTA
    private var magenta: MagentaSession?
    private var stream: MagentaLive?
    private var streamPCM = Data()
    private var streamTraits: Set<MusicTrait> = []
    #endif
    private var replayBeforeStream = false
    @Published private(set) var streaming = false
    @Published private(set) var queuedSeconds = 0
    private var wantsFlash = false { didSet { trackWait() } }
    private var online = false { didSet { trackWait() } }
    private var localVocalForm = Direction.VocalForm()
    private var submittedBatch: UUID?
    private var requestedReplay: Task<Void, Never>?
    // A pending local job becomes the current song only after a playable
    // prefix actually starts. Keep its identity until the final WAV arrives.
    private var incomingPCM: FlashPlayback?
    // One ordinary request may open the verified PCM transport. Its
    // authorization must never carry over to a new job or a new edit.
    private var regularPreviewTicket: Int?
    // A prefix may turn into a complete WAV while the adjoining short
    // song is still playing. Keep its identity through both transports.
    private var joinedMaster: String?
    private var deferredBandCorrections = Set<ListeningMemory.BandCorrection>()
    private var currentPCM: FlashPlayback? {
        // On admission waiting is cleared immediately after assignment.
        // Only detaching a stalled stream can end a wait on its own.
        didSet { if currentPCM == nil { trackWait() } }
    }
    // A prefix that helped a short tail reach five seconds has already
    // cleared the restart gate. Only that same preview may follow the tail.
    private weak var admittedPreview: FlashPlayback?
    private var previewLikeMoment: ListeningMemory.LikeMoment?
    @Published private var pendingLike = false {
        didSet { if !pendingLike { previewLikeMoment = nil } }
    }
    @Published private var finishingLike: (ticket: Int, id: Int, rule: Bool?, moment: ListeningMemory.LikeMoment?)?
    var favoritePending: Bool { previewing && pendingLike }
    var previewing: Bool { currentPCM?.finished == false }
    var partialPlayback: Bool { currentPCM?.end == .partial }
    private var endWatch: Task<Void, Never>?
    // Only the automatic, immediate repeat of the same local WAV may
    // yield early. Other openings and bridges can also be "repeating".
    private var loopWatch: Task<Void, Never>?
    private weak var automaticLoop: AVAudioPlayer? {
        didSet { loopWatch?.cancel(); loopWatch = nil }
    }
    private static let loopFade = 0.45
    // The audio thread can enqueue a final main-thread notification
    // before a delegate is detached. Let the receiver live through the
    // handoff. A retired run never owns the new playback cursor.
    private static func retire(_ object: AnyObject?) {
        guard let object else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            withExtendedLifetime(object) {}
        }
    }
    private var recordingDelegate: RecordingDelegate? {
        didSet { if oldValue !== recordingDelegate { Self.retire(oldValue) } }
    }
    private var output: AVAudioPlayer? {
        didSet {
            if oldValue !== output { Self.retire(oldValue) }
            automaticLoop = nil
            endWatch?.cancel()
            endWatch = nil
            if output == nil { recordingDelegate = nil }
        }
    }
    // Let submitted frames drain, then release the old recording even
    // when the player window is not ticking. AVAudioPlayer's delegate is weak.
    private lazy var tailDelegate = RecordingDelegate(self)
    private var outgoing: AVAudioPlayer? {
        didSet {
            oldValue?.delegate = nil
            if oldValue !== outgoing { Self.retire(oldValue) }
            if let outgoing { outgoing.delegate = tailDelegate }
        }
    }
    // The one-off WAV and its automatic successor can be in flight at
    // different times. Only the former can survive a wider listening scope.
    private var pendingSingle: Direction?
    private var submittedPiece: Piece?
    private var submittedIndex: Int?
    private var renderStarted: TimeInterval?
    private var renderSeconds: Int?
    private var pending: Task<Void, Never>? {
        didSet {
            if pending == nil {
                pendingSingle = nil
                submittedPiece = nil
                submittedIndex = nil
                renderStarted = nil
                renderSeconds = nil
            }
        }
    }
    private var recovery: Task<Void, Never>?
    // Waiting for storage does not consume a model retry or cancel Play.
    private static let generationReserve: Int64 = 1_500_000_000
    static let preparationReserve: Int64 = 2_000_000_000
    private var nextStorageCheck: TimeInterval = 0
    enum StorageHold: Equatable {
        case unavailable
        case shortByMB(Int)
    }
    @Published private(set) var storageHold: StorageHold?
    var storageDeficitMB: Int? {
        if case let .shortByMB(amount) = storageHold { return amount }
        return nil
    }
    private var failures = 0
    private var retriedRejectedDelivery = false
    private var revision = 0
    private var serial = 0
    private var started = false
    private var mutedForInput = false
    private var recordings: [Int: Track] = [:]
    private var favoriteKeys: [Int: String] = [:]
    private enum Edit {
        case saved(UUID)
        case temporary(String)
        case local(String)
        // Persist neither a relative request nor the player's genre choice.
        // Replay the confirmed choice, rebuilding only the borrowed context.
        case style(GenreChoice?, adjustments: String, temporary: Bool)
    }
    // Keep the tempo used for a relative edit in this session only, without
    // retaining the take's personalized recipe.
    private struct EditStep {
        let edit: Edit
        let playingBPM: Int?
        let lengthAnchor: Int?

        init(_ edit: Edit, _ playingBPM: Int?, _ lengthAnchor: Int? = nil) {
            self.edit = edit
            self.playingBPM = playingBPM
            self.lengthAnchor = lengthAnchor
        }
    }
    private var sessionNotes: [EditStep] = []
    private var borrowedContext = false
    // Exact prepared requests distinguish "爵士" from "爵士风格". Keep only a
    // whitelisted spelling and its place, never a free-form text or a recipe.
    private struct GenreChoice {
        let style: MusicTrait
        private let original: (index: Int, word: String)?

        init(_ style: MusicTrait, in request: String = "") {
            self.style = style
            let words = [style.title, style.cue, "改成" + style.title, "换成" + style.title]
            let parts = request.components(separatedBy: "，")
            if let index = parts.firstIndex(where: words.contains) {
                original = (index, parts[index])
            } else { original = nil }
        }

        func applying(to base: Direction) -> Direction {
            var value = base.adjustFlash(style.cue)
            guard let original else { return value }
            var parts = value.request.components(separatedBy: "，")
            guard parts.last == style.cue else { return value }
            parts.removeLast()
            parts.insert(original.word, at: min(original.index, parts.count))
            value.request = parts.joined(separator: "，")
            return value
        }
    }

    // Navigate only choices the listener confirmed. Never restore a previous
    // tempo, instrument, story, privacy setting or recording by accident.
    private struct StyleTrail {
        var path: [GenreChoice] = []
        var recent: [MusicTrait] = []
        var exploring = false

        mutating func confirm(_ choice: GenreChoice, from source: GenreChoice?, back: Bool, exploring: Bool) {
            if back {
                path.removeLast()
            } else {
                if let source, path.last?.style != source.style {
                    path.append(source)
                    recent.removeAll { $0 == source.style }
                    recent.insert(source.style, at: 0)
                }
                if path.last?.style == choice.style { path.removeLast() }
                path.append(choice)
                if path.count > 80 { path.removeFirst(path.count - 80) }
            }
            recent.removeAll { $0 == choice.style }
            recent.insert(choice.style, at: 0)
            self.exploring = exploring
        }
    }
    private var styleTrail = StyleTrail()

    // A single-song change is an overlay on the pending request, not a second
    // profile. Do not rewind likes, recording rules, history or the rotation.
    private struct ReturnContext {
        var direction: Direction
        let notes: [EditStep]
        let borrowed: Bool
        let follow: Direction?
        let followsPlaying: Bool
        let trail: StyleTrail
        var stock: StockSelection?
        var constraints: Preferences
        // Only overrides expressly made for this one song survive a later
        // comment about the audible mix. Do not carry profile defaults over.
        var controls = SingleControls()

        @MainActor func accepts(_ track: Track) -> Bool {
            (track.fits(direction) && constraints.accepts(track)) || stock?.accepts(track) == true
        }
    }
    private struct SingleControls {
        var tempo = false, meter = false, key = false, duration = false
        var singer = false, language = false, intensity = false

        mutating func include(_ note: String) {
            let input = Direction().adjustFlash(note)
            tempo = tempo || input.targetBPM != nil || Direction.relativeTempo(note) || Direction.holdsTempo(MusicInstruction(note).text)
            intensity = intensity || input.intensity != nil || MusicInstruction(note).text.contains(Direction.normalIntensity)
            meter = meter || input.meter != nil
            key = key || input.keyscale != nil
            duration = duration || !Direction.lengthEdits(in: note).isEmpty
            singer = singer || Direction.voice(in: MusicTrait.learnable(from: input.request)) != nil
            language = language || input.vocalLanguage != nil
        }

        func apply(_ pending: Direction, to base: inout Direction) {
            if intensity {
                base.intensity = pending.intensity
                base.intensityTempo = pending.intensityTempo
            }
            if singer, let voice = Direction.voice(in: MusicTrait.learnable(from: pending.request)) {
                base = base.adjustFlash(voice.cue)
            }
            if language, let value = pending.vocalLanguage { base.vocalLanguage = value }
            if tempo, let bpm = pending.targetBPM {
                base.targetBPM = bpm
                base.feel = pending.feel
            }
            if meter, let value = pending.meter { base.meter = value }
            if key, let value = pending.keyscale { base.keyscale = value }
            if duration, let seconds = pending.targetSeconds {
                base.targetSeconds = seconds
                base.fullEnding = pending.fullEnding
            }
        }
    }
    // Cancel and privacy changes restore the untouched request. A different
    // named return is eligible for LIVE prefetch, but is only committed
    // when the requested single actually starts playing.
    private var onceReturn: ReturnContext? {
        didSet { if onceReturn == nil { scheduledReturn = nil } }
    }
    private var scheduledReturn: (edit: String, context: ReturnContext)?
    private var continuationRequest: ReturnContext? { scheduledReturn?.context ?? onceReturn }
    var plannedAfterSingle: String? { scheduledReturn?.edit }
    private var playingSingle = false
    var onlyNextTrack: Bool { onceReturn != nil }

    private func scheduleReturn(_ edit: String?) {
        guard let edit, let prior = onceReturn, let memory = engine?.memory else {
            scheduledReturn = nil
            return
        }
        let change = memory.refineFlash(edit, from: prior.direction, temporary: true)
        var value = compatibleRecipe(change.value)
        value.sessionOnly = true
        var notes = Array(prior.notes.suffix(79))
        notes.append(EditStep(.temporary(edit), change.tempoAnchor))
        // Use exact matching here. An old tagged vocal alone cannot prove
        // that both the requested singer and original arrangement match.
        let context = ReturnContext(direction: value, notes: notes, borrowed: prior.borrowed || change.borrowed,
                                    follow: prior.follow, followsPlaying: prior.followsPlaying,
                                    trail: prior.trail, stock: nil, constraints: constraints(for: value))
        scheduledReturn = (edit, context)
    }

    private func restoreRequest(completed: Bool = false) {
        guard let prior = completed ? continuationRequest : onceReturn else { return }
        // A cancelled lyric take belongs to this one handoff. Don't park it
        // for a later visit, or leave it at the head of the ordinary queue
        // when reconnecting to a different local runtime.
        if direction.lyricSheet != nil {
            queue.removeAll { $0.piece.direction.lyricSheet != nil }
            reserves.removeAll { $0.piece.direction.lyricSheet != nil }
        }
        onceReturn = nil
        sessionNotes = prior.notes
        borrowedContext = prior.borrowed
        followDirection = prior.follow
        followsPlayingTake = prior.followsPlaying
        styleTrail = prior.trail
        direction = prior.direction
        visit.advancingToEdit = visit.advancingToEdit && pendingChange
    }

    func cancelSingleTrack() {
        guard onlyNextTrack else { return }
        restoreRequest()
        rebuildQueue(steering: true)
    }

    private func beganRequestedTrack() {
        editBuffer.removeAll()
        playingEditBuffer = false
        playingSingle = onlyNextTrack && piece.direction == direction
        guard playingSingle else { return }
        restoreRequest(completed: true)
        // The playing PCM still needs its producer, and a WAV handoff may
        // already have a render in flight for the restored request.
        arrangeLocalSupply()
    }
    // An edit can override part of a declared preference, e.g. the tempo.
    // Compute the remaining constraints once per change, never on each tick.
    private struct Preferences: Equatable {
        var required = Set<MusicTrait>()
        var excluded = Set<MusicTrait>()
        var settings = ListeningMemory.SongSettings()
        var arrangement: ListeningMemory.Arrangement?
        var instrumentRole: ListeningMemory.InstrumentRole?
        var limits = ListeningMemory.RoleLimits()
        var correctedArrangements = Set<ListeningMemory.Arrangement>()
        var isEmpty: Bool {
            required.isEmpty && excluded.isEmpty && arrangement == nil && instrumentRole == nil && limits.isEmpty &&
                correctedArrangements.isEmpty && settings == .init()
        }

        @MainActor init(_ memory: ListeningMemory? = nil, for input: Direction = Direction()) {
            guard let memory, memory.enabled, !input.sessionOnly, input.request.isEmpty else { return }
            settings = memory.declaredSettings
            if settings != .init() { settings.overlay(input) }
            let constraints = memory.declaredConstraints(for: input)
            required = constraints.traits
            arrangement = constraints.arrangement
            instrumentRole = constraints.instrumentRole
            excluded = memory.excludedTraits
            limits = memory.roleLimits
            correctedArrangements = memory.rejectedArrangements(unlessDeclared: arrangement)
        }

        @MainActor func accepts(_ track: Track) -> Bool {
            accepts(track.info)
        }

        @MainActor func accepts(_ track: TrackInfo) -> Bool {
            guard track.piece.viaFlash else { return true }
            // Saved inventory must meet both the requested and the measured
            // duration. A newly delivered short take still belongs to its job.
            if track.needsLengthCheck, !FlashShelf.matchesLength(track.seconds, target: settings.seconds) { return false }
            return accepts(track.traits, role: track.arrangement, backing: track.plannedBacking,
                           submission: track.submission, restoredRole: track.restoredRole)
        }

        // Apply a current voice choice to the selection only. Neither
        // old instrumental-only preferences nor a singer's language
        // should veto an explicit change to the other kind of recording.
        mutating func selectVoice(_ voice: MusicTrait) {
            required = required.filter {
                $0.group != "voice" || (voice == .vocal && ($0 == .femaleVoice || $0 == .maleVoice))
            }
            excluded.remove(voice)
            if voice == .instrumental {
                settings.language = nil
                settings.excluded.languages.removeAll()
            }
            if voice != .instrumental { excluded.remove(.vocal) }
            if voice == .vocal && excluded.isSuperset(of: [.femaleVoice, .maleVoice]) {
                excluded.subtract([.femaleVoice, .maleVoice])
            }
        }

        func permitsBacking(_ backing: Set<InstrumentPart>) -> Bool {
            limits.permits(backing: backing, requiring: required, excluding: excluded)
        }

        func permitsArrangement(_ role: ListeningMemory.Arrangement?, traits: Set<MusicTrait>,
                                submitted: ListeningMemory.InstrumentRole?) -> Bool {
            if let arrangement, role != arrangement { return false }
            if instrumentRole?.matches(role, submitted: submitted) == false || !limits.permits(single: submitted) { return false }
            if let role, correctedArrangements.contains(role) { return false }
            return limits.permits(role, traits: traits)
        }

        @MainActor func accepts(_ traits: Set<MusicTrait>, role: ListeningMemory.Arrangement?,
                                backing: Set<InstrumentPart>, submission: ListeningMemory.SongSettings.Recording?,
                                restoredRole: ListeningMemory.InstrumentRole? = nil) -> Bool {
            guard !isEmpty else { return true }
            guard settings.accepts(submission, traits: traits, requiring: required) else { return false }
            guard permitsBacking(backing), permitsArrangement(role, traits: traits,
                  submitted: submission?.instrumentRole ?? restoredRole) else { return false }
            return ListeningMemory.matches(traits, requiring: required, excluding: excluded)
        }

        // Ranking changes and stricter constraints cannot make a discarded
        // recording eligible. Only a released or replaced constraint can.
        func admitsMore(than old: Preferences) -> Bool {
            !old.required.isSubset(of: required) || !old.excluded.isSubset(of: excluded) ||
                (old.settings != .init() && settings != old.settings) ||
                (old.arrangement != nil && old.arrangement != arrangement) ||
                (old.instrumentRole != nil && old.instrumentRole != instrumentRole) ||
                !old.limits.leads.isSubset(of: limits.leads) ||
                !old.limits.backings.isSubset(of: limits.backings) ||
                !old.correctedArrangements.isSubset(of: correctedArrangements)
        }
    }
    private var preferences = Preferences()
    private var requestPreferences = Preferences()
    // Unheard local defaults can satisfy a simple voice choice, or a
    // fully typed request whose every field can be checked against the
    // actual submission. A role, subject, section, veto, exact seed or
    // experiment cannot be reconstructed from this metadata.
    private struct StockSelection {
        let voice: MusicTrait?
        var verifiedControls = false
        var targetLength: Int?
        var remaining: Preferences

        init?(_ choice: MusicTrait?, _ preferences: Preferences, controls input: Direction?) {
            remaining = preferences
            if let choice {
                voice = choice
            } else {
                guard let input, input.excluded == .init(), input.lyricSheet == nil else { return nil }
                var typed = ListeningMemory.SongSettings()
                typed.overlay(input)
                let rest = Direction(request: input.request, sessionOnly: input.sessionOnly)
                guard typed != .init(), typed.applying(to: rest) == input,
                      input.request.isEmpty || rest.simpleVoiceChoice != nil else { return nil }
                verifiedControls = true
                targetLength = input.targetSeconds
                remaining.settings.overlay(input)
                voice = rest.simpleVoiceChoice ?? (input.vocalLanguage == nil ? nil : .vocal)
            }
            guard let voice else { return }
            remaining.selectVoice(voice)
        }

        @MainActor func accepts(_ track: Track) -> Bool {
            accepts(track.info)
        }

        @MainActor func accepts(_ track: TrackInfo) -> Bool {
            guard track.piece.viaFlash, track.piece.sunoID == nil, track.piece.direction == Direction(),
                  track.piece.personalization?.sessionOnly != true else { return false }
            if verifiedControls && track.submission == nil { return false }
            // Even a voice-only selection may inherit a declared duration.
            guard FlashShelf.matchesLength(track.seconds, target: targetLength ?? remaining.settings.seconds) else { return false }
            if let voice {
                let voices = track.traits.filter { $0.group == "voice" }
                guard voices.count == 1, let known = voices.first,
                      known == voice || (voice == .vocal && known != .instrumental) else { return false }
            }
            return remaining.accepts(track)
        }
    }
    private var stockSelection: StockSelection?
    private var visit = ListeningVisit()
    // One reference across a real song boundary. Do not search the
    // listening history: it is deduplicated and can include older visits.
    private struct Departure {
        let id: Int
        let key: String?
        let time: TimeInterval
        var vote: ListeningMemory.VisitReceipt?
    }
    private var departure: Departure?

    // Don't reinterpret a stale command after a long pause. This is also
    // the maximum target length of a local track.
    private var previousLocalVisit: Departure? {
        guard let prior = departure, remembersHistory, prior.id != piece.id, !online,
              piece.viaFlash, piece.sunoID == nil, hasOutput, !waiting,
              prior.key == nil || prior.key != identity(piece),
              (0...600).contains(uptime() - prior.time) else { return nil }
        return prior
    }

    var canCorrectPrevious: Bool { previousLocalVisit != nil }

    func reportAudioIssue(for currentID: Int, previous: Bool) {
        guard piece.id == currentID else { return }
        let words = previous ? "上一首录音有问题" : "这首录音有问题"
        guard let action = recordingFeedback(words, temporary: true), action.issue == nil,
              action.rule == (previous ? .previousQuality : .quality) else { return }
        applyRecordingFeedback(action)
        if !previous { advance() }
    }
    private var openingKey: String?
    private let liveCapacity = 5
    private let targetSeconds: Double = 21 * 60
    static let resumeSeconds = 5
    private static let minimumFadeSeconds = 0.08
    private let uptime: () -> TimeInterval
    private(set) var timing = LiveTiming()
    var liveWaits: (total: Double, longest: Double) { timing.waits(at: uptime()) }

    private func trackWait() {
        timing.update(waiting: started && buffering && playbackRequested, at: uptime())
    }

    private var localLive: Bool {
        #if SUITING_MAGENTA
        if magenta != nil { return false }
        #endif
        return live && !online && (wantsFlash || checkingStartup)
    }
    var buffering: Bool { waiting && (localLive || currentPCM != nil) }
    // Normal mode keeps its own score, sampler and requested duration.
    // Ask for the running job's prefix only near a real shortage. After
    // admission, pause/seek may defer playback but must not drop frame zero.
    private func needsRegularPreview(for item: Piece, ticket: Int) -> Bool {
        guard !live, wantsFlash, !online, !checkingStartup, engine?.selected == .flash,
              server?.supportsLiveSampler == true, item.viaFlash, item.sunoID == nil,
              !streaming, currentPCM == nil, direction == item.direction, liveSupply.isEmpty else { return false }
        if !waiting, let player = output {
            guard player.isPlaying, player === automaticLoop ||
                    player.duration - player.currentTime <= 2 * Double(Self.resumeSeconds) else {
                return false
            }
        }
        regularPreviewTicket = ticket
        return true
    }

    private var regularPreviewReady: Bool {
        !live && regularPreviewTicket == revision &&
            (playablePreview?.remaining ?? 0) >= Double(Self.resumeSeconds) && liveSupply.isEmpty
    }

    private var playablePreview: FlashPlayback? {
        preview(for: direction, constraints: requestPreferences)
    }
    private func preview(for direction: Direction, constraints requestPreferences: Preferences) -> FlashPlayback? {
        guard let next = incomingPCM, next.ticket == revision, pending != nil,
              localLive || regularPreviewTicket == next.ticket, wantsFlash, !online, !checkingStartup,
              next.item.direction == direction, next.remaining > 0 else { return nil }
        if !requestPreferences.isEmpty,
           !requestPreferences.accepts(next.traits, role: ListeningMemory.arrangement(in: next.item.effectiveDirection),
                                       backing: next.plannedBacking, submission: next.submission) { return nil }
        return next
    }
    private func availableToResume(_ stock: [Track], admitting: Bool = false) -> Double {
        let tail = currentPCM?.remaining ?? 0
        // Until the current job closes we cannot join a different source
        // across a missing middle section. Afterwards preserve playback order.
        if currentPCM?.finished == false { return tail }
        let known = (stock + continuation(after: stock)).reduce(tail) { $0 + $1.seconds }
        let next: FlashPlayback?
        if let prior = continuationRequest, !stock.isEmpty {
            next = preview(for: prior.direction, constraints: prior.constraints)
        } else { next = playablePreview }
        guard let next else { return known }
        let total = known + next.remaining
        if admitting && known < Double(Self.resumeSeconds) && total >= Double(Self.resumeSeconds) {
            admittedPreview = next
        }
        return total
    }
    var resumeBuffer: Int {
        if localLive { return Int(availableToResume(liveSupply)) }
        return currentPCM.map { Int($0.remaining) } ?? bufferedSeconds
    }

    // The service publishes complete recordings. Count playable audio, never
    // generation time, a partial download, a duplicate or a previous direction.
    private var unavailableKeys: Set<String> {
        var keys = previousSession.union(historyKeys.values).union(skipped).union(blockedRecordings)
        if let current = recordings[piece.id] { keys.insert(current.key) }
        return keys
    }
    private var liveSupply: [Track] {
        var seen = unavailableKeys
        let eligible = (queue + reserves).filter {
            $0.seconds.isFinite && $0.seconds > 0 && fitsCurrent($0) && seen.insert($0.key).inserted
        }
        if onlyNextTrack, let target = nextLocal(from: eligible) { return [target] }
        return eligible
    }

    // Snapshot the previous *audible* programme, not the render that a
    // second edit just superseded. Do not preload or duplicate any WAVs.
    private func captureEditBuffer() -> EditBuffer {
        // Pausing an audible track to type or dictate should not discard
        // its programme. The handoff still requires playbackRequested.
        guard wantsFlash, !online, !waiting, hasOutput, !onlyNextTrack,
              piece.viaFlash, piece.sunoID == nil else { return EditBuffer() }
        if pendingChange && !playingSingle {
            // A voice-only turn can park all of the original stock. If the
            // listener changes their mind before hearing it, reconsider only
            // untouched defaults, never a superseded custom request.
            var prior = editBuffer
            for track in queue + reserves where track.piece.direction == Direction() {
                prior.unheard.insert(track.key)
            }
            return prior
        }
        var keys = Set(liveSupply.map(\.key))
        // After the first edit, unplayed default takes may still be parked
        // behind the current arrangement. They can cover another long edit.
        keys.formUnion(reserves.lazy.filter { $0.piece.direction == Direction() }.map(\.key))
        // The new constraints have not been resolved yet. Defer the
        // choice until the boundary, even if the oldest take is vetoed.
        let current = identity(piece)
        var result = EditBuffer(unheard: keys)
        for item in history where item.id != piece.id && item.id != clearedRecordingID {
            guard let track = sessionTracks[item.id], historyKeys[item.id] == track.key,
                  track.key != current,
                  item.viaFlash, item.sunoID == nil, track.key != openingKey,
                  !item.direction.sessionOnly, !track.piece.effectiveDirection.sessionOnly,
                  !skipped.contains(track.key), !priorModelKeys.contains(track.key) else { continue }
            if !fitsCurrent(track) {
                guard let style = track.submission?.bandStyle, style.matches(track.traits) else { continue }
                result.bandOnly.insert(track.key)
            }
            result.history.insert(track.key)
        }
        return result
    }

    // Recompute against this request at every handoff. Never reserve a
    // second bridge when a newly eligible take can start instead.
    private var remainingRender: Double? {
        guard let began = renderStarted, let item = submittedPiece, item.direction == direction,
              let estimate = timing.renderEstimate(requestedSeconds: renderSeconds ?? item.effectiveDirection.targetSeconds)
        else { return nil }
        return max(0, estimate - max(0, uptime() - began))
    }

    private func bridgeChoice(_ choices: [TrackInfo], prefetch: Bool = false,
                              historySlots: Int? = nil, playable: (TrackInfo) -> Bool = { _ in true }) -> TrackInfo? {
        guard !choices.isEmpty else { return nil }
        var remaining = remainingRender
        if prefetch, let player = output, player.isPlaying, let estimate = remaining {
            remaining = max(0, estimate - max(0, player.duration - player.currentTime - 0.45))
        }
        let options = choices.map { EditRelay.Option(seconds: $0.seconds, playable: playable($0)) }
        guard let index = EditRelay.first(options, needed: remaining, live: live, historySlots: historySlots)
        else { return nil }
        return choices[index]
    }

    // Recheck bans and playback state at the actual boundary. A newly
    // available WAV or eligible LIVE prefix always has priority.
    // The first local job may still be warming. An unheard verified
    // recording can cover that interval without creating a generation job.
    private var warmingFlash: Bool {
        guard server == nil, let engine, engine.selected == .flash, engine.flashSelected,
              engine.starting || engine.warming, error == nil else { return false }
        return true
    }

    // A known write shortfall leaves existing recordings readable. Never
    // infer this from an unavailable volume, a disconnected model or a
    // provider change. This does not authorize a render or a history search.
    private var coveringStorageWait: Bool {
        storageDeficitMB != nil && server != nil && error == nil && wantsFlash && !online &&
            engine?.flashSelected == true && engine?.suno.active == false
    }

    private var mayReadStyleStock: Bool {
        storageHold == nil ? (pending != nil || warmingFlash) : coveringStorageWait
    }

    private var awaitingLocalRender: Bool {
        storageHold == nil ? (generating || recovery != nil || warmingFlash) : coveringStorageWait
    }

    private var editBridge: Track? {
        guard !editBuffer.isEmpty, pendingChange, !onlyNextTrack, wantsFlash, !online,
              playbackRequested, canReadBridge, awaitingLocalRender, liveSupply.isEmpty else { return nil }
        if let pcm = playablePreview, pcm.remaining >= Double(Self.resumeSeconds) || admittedPreview === pcm {
            return nil
        }
        if let key = editBuffer.selectedRecent {
            guard direction == followDirection,
                  let ready = prefetchedBridge, ready.track.key == key,
                  canRelayRecent(ready.track.piece), engine?.recent.contains(ready.read) == true,
                  permitsOpening(ready.track.info, respecting: requestPreferences) else { return nil }
            return ready.track
        }
        return chooseEditBridge(loading: false).flatMap { choice in
            if let restored = editBuffer.recovered.first(where: { $0.key == choice.key }) { return restored }
            if editBuffer.unheard.contains(choice.key),
               let fresh = reserves.first(where: { $0.key == choice.key }) { return fresh }
            if let cached = recordings[choice.piece.id], cached.key == choice.key { return cached }
            guard let ready = prefetchedBridge, ready.track.key == choice.key else { return nil }
            return ready.track
        }
    }

    // Use the same musical constraints before spending either disk slot
    // and at handoff. Only a decoded recording can prove playable duration.
    private func editBridgeFilter() -> ((TrackInfo) -> Bool)? {
        guard direction.singing == nil else { return nil }
        let parsed = MusicTrait.parse(MusicTrait.globalClauses(in: direction.request))
        let voice = Direction.voice(in: parsed.traits)
        let band = MusicTrait.band(in: parsed.traits)
        let color = band == nil ? nil : Piece.namedBandColor(in: direction.request)
        let changedStyle = parsed.traits.contains { $0.group == "style" }
        if band != nil && !Piece.verifiableBandEdit(direction) { return nil }
        let genre = changedStyle && band == nil ? Self.simpleGenre(direction) : nil
        if changedStyle && band == nil && genre == nil { return nil }
        let players = band == nil ? [] : Piece.bandPlayers(direction.request)
        // Overriding a standing style for this handoff must not discard
        // unrelated constraints or mutate the saved opening preferences.
        var bridgePreferences = preferences
        let vetoes = Piece.BandColor.vetoes(in: direction.request)
        if changedStyle || bridgePreferences.settings.bandColor.map(vetoes.contains) == true {
            bridgePreferences.required = bridgePreferences.required.filter { $0.group != "style" }
            bridgePreferences.settings.bandColor = color
            bridgePreferences.settings.intensity = nil
            bridgePreferences.excluded.subtract(parsed.traits.filter { $0.group == "style" })
            if let color { bridgePreferences.settings.excludedColors.remove(color) }
        }
        bridgePreferences.settings.excludedColors.formUnion(vetoes)
        if changedStyle {
            bridgePreferences.settings.overlay(direction)
            if let voice { bridgePreferences.selectVoice(voice) }
            if let drums = direction.drumPart { bridgePreferences.settings.drums = drums }
        }
        var incompatible: Set<MusicTrait> = [.folk, .ambient, .classical]
        if let companion = color?.companion { incompatible.remove(companion) }
        let drums = direction.drumPart ?? (parsed.excluded.contains(.drums) ? .off : nil)
        let requiredPair = ListeningMemory.arrangement(in: Direction(request: direction.request))
        let requiredRole = ListeningMemory.InstrumentRole(direction)
        let current = identity(piece)
        func allowed(_ track: TrackInfo) -> Bool {
            // A genre tag cannot prove the requested change in playing
            // intensity. Nor should hard rock bridge a return to folk.
            if editBuffer.bandOnly.contains(track.key) {
                guard let band, let stored = track.submission?.bandStyle,
                      stored.family == band, stored.matches(track.traits) else { return false }
            }
            if !players.isEmpty {
                guard players.isSubset(of: track.traits), let record = track.submission,
                      record.bandStyle?.matches(track.traits) == true || record.suggestedBand == band else { return false }
            }
            let recorded = track.bandStyle?.intensity ?? track.piece.effectiveDirection.intensity
            if direction.intensity != recorded { return false }
            if band != nil && color != track.submission?.bandColor { return false }
            if band != nil && direction.suggestedBand != track.submission?.suggestedBand { return false }
            if let genre {
                guard track.traits.filter({ $0.group == "style" }) == [genre],
                      let submitted = track.submission, submitted.bandColor == nil,
                      submitted.bandStyle == nil, submitted.suggestedBand == nil else { return false }
                // Missing drum labels on a jazz or folk take cannot prove
                // a specific request for a drum-free performance.
                if drums == .off && submitted.drumPart != .off { return false }
            }
            if changedStyle {
                guard bridgePreferences.settings.accepts(track.submission, traits: track.traits) else { return false }
                // Metadata-only preflight has no decoded duration yet.
                if track.seconds > 0 && !FlashShelf.matchesLength(track.seconds, target: bridgePreferences.settings.seconds) {
                    return false
                }
            }
            // A quiet folk recording would make the requested switch sound
            // ineffective, even when correctly labelled as a transition.
            if let band, !track.traits.contains(band) || !track.traits.isDisjoint(with: incompatible) { return false }
            if band != nil, track.traits.contains(.calm), direction.feel != .calm,
               (direction.targetBPM ?? 120) > 84 { return false }
            let named = track.instrumentRole
            if let requiredPair, track.arrangement != requiredPair { return false }
            if requiredRole?.matches(track.arrangement, submitted: named) == false { return false }
            let lead = track.arrangement?.lead ?? (named?.lead == true ? named?.part : nil)
            let backing = track.arrangement?.backing ?? (named?.lead == false ? named?.part : nil)
            guard track.key != current, track.piece.viaFlash,
                  track.piece.sunoID == nil, !track.piece.effectiveDirection.sessionOnly,
                  !priorModelKeys.contains(track.key),
                  !skipped.contains(track.key), !blockedRecordings.contains(track.key),
                  !fitsCurrent(track), permitsOpening(track, respecting: bridgePreferences),
                  ListeningMemory.matches(track.traits, requiring: voice.map { [$0] } ?? []),
                  editVeto?.permits(traits: track.traits, lead: lead, backing: backing,
                                    planned: track.plannedBacking) == true
            else { return false }
            if let language = direction.vocalLanguage, track.vocalLanguage != language { return false }
            if let drums, !ListeningMemory.SongSettings.permits(drums, on: track.submission, traits: track.traits) {
                return false
            }
            if !changedStyle && direction.vocalForm.resolved != .init() {
                let settings = ListeningMemory.SongSettings(vocalForm: direction.vocalForm)
                guard settings.accepts(track.submission, traits: track.traits) else { return false }
            }
            return true
        }
        return allowed
    }

    // All of these takes already satisfy the latest edit. Only equal
    // durations can be exchanged without changing predicted coverage.
    // Never rerank a private choice or cast a vote for playing a bridge.
    private func preferredBridge(_ plan: TrackInfo, among options: [TrackInfo]) -> TrackInfo {
        guard !direction.sessionOnly, let memory = engine?.memory, memory.enabled else { return plan }
        let tied = options.filter { $0.seconds == plan.seconds }
        guard tied.count > 1 else { return plan }
        let roles = Dictionary(uniqueKeysWithValues: tied.compactMap { item in
            item.instrumentRole.map { (item.key, $0) }
        })
        let styles = Dictionary(uniqueKeysWithValues: tied.compactMap { item in
            item.bandStyle.map { (item.key, $0) }
        })
        let ranks = memory.recordingRanks(tied.map { ($0.key, $0.traits, $0.arrangement) },
            input: direction, index: nil, currentExclusions: nil, submittedRoles: roles, submittedBands: styles)
        var best = 0
        for index in tied.indices.dropFirst() {
            let a = ranks[index], b = ranks[best]
            if a.cooling != b.cooling {
                if !a.cooling { best = index }
            } else if a.score != b.score {
                if a.score > b.score { best = index }
            } else if a.roleMatch != b.roleMatch {
                if a.roleMatch { best = index }
            } else if a.bandMatch != b.bandMatch {
                if a.bandMatch { best = index }
            } else if a.performanceMatch && !b.performanceMatch { best = index }
        }
        return tied[best]
    }

    private func chooseEditBridge(loading: Bool, failed: Set<String> = []) -> TrackInfo? {
        guard let matchesEdit = editBridgeFilter() else { return nil }
        func allowed(_ track: TrackInfo) -> Bool {
            track.seconds.isFinite && track.seconds > 0 &&
                (!waiting || !localLive || track.seconds >= Double(Self.resumeSeconds)) && matchesEdit(track)
        }
        let unavailable = unavailableKeys
        let candidates = reserves.filter { editBuffer.unheard.contains($0.key) } + editBuffer.recovered
        var seen = unavailable
        let unheard = candidates.compactMap { track -> TrackInfo? in
            guard track.key != openingKey, !consumedLocal.contains(track.key.hashValue),
                  allowed(track.info), seen.insert(track.key).inserted else { return nil }
            return track.info
        }
        if let fresh = bridgeChoice(unheard) {
            return loading ? fresh : preferredBridge(fresh, among: unheard)
        }
        // An idle model has no delivery estimate. Never rotate through
        // listening history to cover warm-up or a storage shortage.
        guard storageHold == nil, generating || recovery != nil,
              remembersHistory, !editBuffer.history.isEmpty else { return nil }
        // One familiar song is enough until we have measured this machine.
        // Spend up to two more only for a real, still-outstanding shortfall.
        // The estimate includes five seconds of safety margin. Do not replay
        // for that margin alone, or strand a nearly ready edit behind a long song.
        let canExtend = timing.slowerThanPlayback && !direction.sessionOnly && pending != nil &&
            generating && recovery == nil
        let slots = canExtend ? 3 - editBuffer.replays : 1
        var maximum = Double.infinity
        if editBuffer.replays > 0 {
            guard canExtend, let remaining = remainingRender, remaining > LiveTiming.renderMargin else { return nil }
            maximum = remaining + 30
        }
        let eligible = history.reversed().compactMap { item -> TrackInfo? in
            guard let track = sessionTracks[item.id], historyKeys[item.id] == track.key,
                  track.seconds <= maximum, editBuffer.history.contains(track.key),
                  !failed.contains(track.key), allowed(track) else { return nil }
            return track
        }
        // Disk-only tracks can influence a future choice. The current
        // boundary still needs verified bytes from RAM or our one read slot.
        func playable(_ track: TrackInfo) -> Bool {
            if loading || recordings[track.piece.id]?.key == track.key { return true }
            guard let ready = prefetchedBridge, ready.track.key == track.key else { return false }
            return engine?.recent.contains(ready.read) == true
        }
        guard let plan = bridgeChoice(eligible, prefetch: loading, historySlots: slots, playable: playable)
            else { return nil }
        // Preserve predicted coverage and disk availability. A tie can
        // follow a like or deliberate replay, but never a private request.
        return preferredBridge(plan, among: eligible.filter { $0.seconds == plan.seconds && playable($0) })
    }

    private func cancelHistoryPrefetch() {
        historyPrefetch?.cancel()
        historyPrefetch = nil
        prefetchedBridge = nil
    }

    private var canReadBridge: Bool { !waiting || editBuffer.awaitingRead }

    // Read only when there isn't another unheard bridge, and only if
    // the best eligible take is missing from RAM. A failed file may fall
    // through to another candidate, never to a different listener session.
    private func prepareHistoryBridge() {
        guard historyPrefetch == nil, prefetchedBridge == nil, !editBuffer.history.isEmpty,
              !onlyNextTrack, remembersHistory, pendingChange, wantsFlash, !online,
              canReadBridge, storageHold == nil, liveSupply.isEmpty else { return }
        historyPrefetch = Task { @MainActor [weak self] in
            var failed = Set<String>()
            defer { if !Task.isCancelled { self?.historyPrefetch = nil } }
            while !Task.isCancelled {
                guard let choice = self?.chooseEditBridge(loading: true, failed: failed),
                      self?.editBuffer.history.contains(choice.key) == true,
                      self?.recordings[choice.piece.id] == nil,
                      self?.liveSupply.isEmpty == true, self?.canReadBridge == true else { return }
                failed.insert(choice.key)
                guard let read = self?.engine?.recent.prepareRead(choice.key) else { continue }
                let worker = Task.detached(priority: .utility) { read.load() }
                let data = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: { worker.cancel() }
                guard !Task.isCancelled, let self, self.started, self.remembersHistory,
                      self.editBuffer.history.contains(choice.key), self.pendingChange,
                      self.sessionTracks[choice.piece.id]?.key == choice.key,
                      self.liveSupply.isEmpty, self.canReadBridge else { return }
                guard let data, self.engine?.recent.contains(read) == true else { continue }
                // Crossing the natural boundary changes the minimum duration.
                if self.waiting && self.localLive && choice.seconds < Double(Self.resumeSeconds) { continue }
                self.prefetchedBridge = (Track(info: choice, data: data), read)
                if self.waiting { self.resumeIfReady() }
                return
            }
        }
    }

    // No credit for later audio until the requested recording actually
    // exists. The same key cannot count towards both sides of the handoff.
    private func continuation(after stock: [Track]) -> [Track] {
        guard let prior = continuationRequest, let target = stock.first else { return [] }
        var seen = unavailableKeys
        seen.insert(target.key)
        return (queue + reserves).filter {
            $0.piece.viaFlash && $0.seconds.isFinite && $0.seconds > 0 &&
                prior.accepts($0) && seen.insert($0.key).inserted
        }
    }

    // liveSupply already enforces exact controls (tempo, meter, key, etc.).
    // Rank only within those matches, under the same scope as personalization.
    // A standalone voice choice keeps its separate, constrained reuse policy.
    private var ranksLocalSupply: Bool {
        wantsFlash && !online && (stockSelection != nil ||
            (!direction.sessionOnly && direction.request.isEmpty && !direction.retainsInstrumental))
    }

    // Decide at the playback boundary. Likes can be withdrawn and a skip can
    // arrive long after the queue was filled. Never mutate the listening order
    // just to compute a recommendation, or interrupt a job already in flight.
    private func nextLocal(from stock: [Track]) -> Track? {
        // A fresh result can end early. When a complete, equally constrained
        // take already exists, honour the requested length before ranking.
        // Never discard short originals or interrupt an admitted preview.
        let length = direction.targetSeconds ?? stockSelection?.targetLength ?? requestPreferences.settings.seconds
        if let length, stock.count > 1 {
            let complete = stock.filter { FlashShelf.matchesLength($0.seconds, target: length) }
            if !complete.isEmpty && complete.count < stock.count { return nextLocal(from: complete) }
        }
        // A private numeric edit permits exact inventory matching, but
        // the user's listening profile must not reorder that private set.
        if direction.sessionOnly && stockSelection?.verifiedControls == true { return stock.first }
        guard let first = stock.first, stock.count > 1, ranksLocalSupply,
              let memory = engine?.memory, memory.enabled else { return stock.first }
        let rotation = currentRotation
        let ranks = memory.recordingRanks(stock.map { ($0.key, $0.traits, $0.arrangement) }, input: direction,
                                          index: rotation?.picks,
                                          currentExclusions: stockSelection?.remaining.excluded,
                                          submittedRoles: Self.submittedRoles(stock), submittedBands: Self.submittedBands(stock))
        let choice = direction == Direction() && automaticRotation.picks % 5 != 4 &&
            stock.contains(where: { $0.preset != first.preset }) &&
            engine?.selected == .flash && server?.supportsLiveSampler == true && !memory.declaredSampling
            ? memory.inferredPreset : nil
        // Startup shortlists and sorts recordings using the profile at open.
        // Break ties by the original shelf order, not that stale preference.
        func precedes(_ a: Track, _ b: Track) -> Bool {
            guard let left = a.savedAt, let right = b.savedAt else { return false }
            if left != right { return left > right }
            return left == .distantPast ? a.piece.id < b.piece.id : a.key < b.key
        }
        func preferred(_ a: Int, _ b: Int) -> Bool {
            // A past heart is still useful within a matching group. It
            // must not cancel the listener's more recent direction.
            if ranks[a].focusMatches != ranks[b].focusMatches { return ranks[a].focusMatches > ranks[b].focusMatches }
            if ranks[a].score != ranks[b].score { return ranks[a].score > ranks[b].score }
            if ranks[a].roleMatch != ranks[b].roleMatch { return ranks[a].roleMatch }
            if ranks[a].bandMatch != ranks[b].bandMatch { return ranks[a].bandMatch }
            if ranks[a].performanceMatch != ranks[b].performanceMatch { return ranks[a].performanceMatch }
            // A tentative sampling preference is only a tie-breaker. Never
            // outrank an intentional choice, a cooldown or a discovery slot.
            if choice != nil, ranks[a].cooling != ranks[b].cooling { return !ranks[a].cooling }
            if let choice, !ranks[a].cooling,
               (stock[a].preset == choice) != (stock[b].preset == choice) {
                return stock[a].preset == choice
            }
            return precedes(stock[a], stock[b])
        }
        // The opening scan already sorted the shelf by affinity. Taking
        // its head every fifth time can repeat the same style indefinitely.
        // Prefer a familiar alternative within the eligible supply. A cooled
        // genre cannot buy its way back through an unrelated positive tag.
        if let rotation, rotation.picks % 5 == 4 {
            let eligible = stock.indices.filter { !ranks[$0].cooling && ranks[$0].score >= 0 }
            if let latestPalette = rotation.latest, let earlierPalette = rotation.earlier {
                let corrected = memory.correctedTraits
                let choices = eligible.filter {
                    Palette(stock[$0], ignoring: corrected).varies(latestPalette, earlierPalette)
                }
                if let choice = choices.min(by: preferred) { return stock[choice] }
            }
            if let safe = eligible.first { return stock[safe] }
        }
        // liveSupply already contains only unheard, compatible takes.
        // A matching instrument or singer must not put a style on a
        // temporary break back ahead of a known, fresh alternative.
        let canRotate = ranks.contains { $0.rotation == .alternative }
        let candidates = stock.indices.filter { !canRotate || ranks[$0].rotation != .resting }
        var best = candidates.min(by: preferred) ?? 0
        guard !ranks[best].cooling, (rotation?.picks ?? automaticRotation.picks) % 5 != 4 else { return stock[best] }
        if let language = preferredLanguage, stock[best].vocalLanguage != language {
            let peers = stock.indices.filter {
                ranks[$0].focusMatches == ranks[best].focusMatches &&
                    ranks[$0].score == ranks[best].score && !ranks[$0].cooling && ranks[$0].roleMatch == ranks[best].roleMatch &&
                    ranks[$0].bandMatch == ranks[best].bandMatch &&
                    ranks[$0].performanceMatch == ranks[best].performanceMatch &&
                    (choice == nil || stock[$0].preset == stock[best].preset) &&
                    matchesLanguage(stock[$0], like: stock[best], language: language)
            }
            best = peers.min(by: preferred) ?? best
        }
        let index = tempoTieBreak(stock, startingAt: best) {
            !ranks[$0].cooling && ranks[$0].focusMatches == ranks[best].focusMatches &&
                ranks[$0].score == ranks[best].score && ranks[$0].roleMatch == ranks[best].roleMatch &&
                ranks[$0].bandMatch == ranks[best].bandMatch &&
                ranks[$0].performanceMatch == ranks[best].performanceMatch
        }
        return stock[index]
    }

    // Tempo only breaks ties within the already chosen voice, language,
    // instrumentation and sampler. Never use the estimate as a hard filter.
    private func tempoTieBreak(_ tracks: [Track], startingAt start: Int,
                               peer: (Int) -> Bool) -> Int {
        let first = tracks[start]
        guard tracks.count > 1, wantsFlash, !online, (currentRotation?.picks ?? automaticRotation.picks) % 5 != 4,
              first.piece.viaFlash, !first.piece.direction.sessionOnly, !first.traits.isEmpty,
              let center = engine?.memory.tempoPreference(for: direction)?.bpm else { return start }
        let distance = { (track: Track) -> Int in
            ListeningMemory.TempoInsight.distance(track.recordedBPM, from: center)
        }
        var best = start
        for i in tracks.indices where i != start {
            let other = tracks[i]
            guard peer(i), other.piece.viaFlash, !other.piece.direction.sessionOnly,
                  other.traits == first.traits, other.arrangement == first.arrangement,
                  other.plannedBacking == first.plannedBacking, other.preset == first.preset,
                  other.vocalLanguage == first.vocalLanguage else { continue }
            if distance(other) < distance(tracks[best]) { best = i }
        }
        return best
    }

    private var preferredLanguage: Direction.VocalLanguage? {
        guard wantsFlash, !online, !direction.sessionOnly, direction.vocalLanguage == nil,
              direction.excluded.languages.isEmpty, !Direction.hasSections(direction.request),
              let memory = engine?.memory, memory.enabled
        else { return nil }
        let settings = memory.declaredSettings
        if let explicit = settings.language { return explicit }
        return settings.excluded.languages.isEmpty ? memory.inferredLanguage?.language : nil
    }

    private func matchesLanguage(_ candidate: Track, like first: Track, language: Direction.VocalLanguage) -> Bool {
        guard candidate.vocalLanguage == language, candidate.piece.viaFlash, first.piece.viaFlash,
              !first.piece.direction.sessionOnly, !candidate.piece.direction.sessionOnly,
              candidate.traits == first.traits, candidate.arrangement == first.arrangement,
              candidate.plannedBacking == first.plannedBacking else { return false }
        let voices = first.traits.filter { $0.group == "voice" }
        return voices.count == 1 && !voices.contains(.instrumental)
    }

    init(shelf: FlashShelf = FlashShelf(), historyAudioLimit: Int = 400_000_000,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.shelf = shelf
        self.historyAudioLimit = max(0, historyAudioLimit)
        self.uptime = uptime
        super.init()
    }

    private var candidateIndex: Int {
        guard let rotation = currentRotation else { return serial }
        guard wantsFlash, !online else { return rotation.picks + queue.count }
        // Count all matching, unheard takes, including the overflow shelf.
        // The production cursor keeps advancing even after the RAM cap.
        return rotation.next(after: liveSupply.count)
    }

    #if SILENT_UI_TEST
    // Test-only observability for the provider-agnostic exploration cursor.
    // The app UI never exposes or persists this counter.
    var automaticPicksForCheck: Int { automaticRotation.picks }
    var controlledPicksForCheck: Int { controlledRotation.picks }
    var candidateIndexForCheck: Int { candidateIndex }
    var currentKeyForCheck: String? { recordings[piece.id]?.key }
    var recordingForCheck: AVAudioPlayer? { output }
    func setFirstTakeForCheck(_ id: Int) {
        precondition(serial == 0 && id > 0 && id < 900_000_000)
        serial = id
    }
    // Capture playable seconds at the decision, before the track leaves stock.
    var onLiveResumeForCheck: ((Double, String) -> Void)?
    #endif

    private func makeCandidate(index: Int? = nil, for input: Direction? = nil) -> Piece {
        let direction = input ?? self.direction
        let position = index ?? candidateIndex
        var recipe = engine?.memory.personalized(direction, index: position,
                                                 flash: wantsFlash || online, local: !online)
        if direction == Direction(), !online, wantsFlash, engine?.selected == .flash,
           server?.supportsLiveSampler == true, recipe?.ace.needsFlash != true,
           let edit = engine?.memory.presetToTry(index: position)?.edit {
            if recipe == nil { recipe = direction }
            recipe?.ace.apply(edit)
        }
        // A seed selects the first take. Keep the same value for retries
        // but advance the series after a real take, even during LIVE.
        if let seed = direction.ace.seed, serial > startingSeedID {
            if recipe == nil { recipe = direction }
            recipe?.ace.seed = (seed + serial - startingSeedID) % 2_147_483_647
        }
        if let value = recipe { recipe = compatibleRecipe(value) }
        let variation = revisedBand.flatMap {
            $0.serial == serial && direction == self.direction && wantsFlash && !online ? $0.variation : nil
        }
        return Piece(id: serial, direction: direction, viaFlash: wantsFlash && !online,
                     personalization: recipe, bandVariation: variation)
    }

    // Recheck inherited choices at model boundaries. A Step or external
    // session can use the musical profile without Flash-only sampling.
    private func compatibleRecipe(_ value: Direction) -> Direction {
        guard value.ace.needsFlash, server?.supportsLiveSampler != true ||
                engine?.selected != .flash || online else { return value }
        var adjusted = value
        adjusted.ace = ACEControls(seed: online ? nil : value.ace.seed)
        return adjusted
    }
    private var candidate: Piece { makeCandidate() }
    var nextPiece: Piece {
        if wantsFlash, !online, let next = nextLocal(from: liveSupply) { return selectedTrack(next).piece }
        if let ready = queue.first { return ready.piece }
        // A new heart may change the next decision while an earlier
        // recording is still rendering. Never relabel a submitted take
        // or show a currently audible preview as the following song.
        if wantsFlash, !online, let submittedPiece, submittedPiece.id == serial,
           submittedPiece.direction == direction { return submittedPiece }
        return candidate
    }
    var ready: Bool { wantsFlash && !online ? !liveSupply.isEmpty : !queue.isEmpty }
    var buffered: Int { queue.count }
    var backupCount: Int { reserves.count }
    var isFavorite: Bool { isFavorite(piece) }
    var bufferedSeconds: Int {
        let stock = wantsFlash && !online ? liveSupply : queue
        return Int((stock + continuation(after: stock)).reduce(0.0) { $0 + $1.seconds })
    }

    // Regular playback still prepares one song by default. When renders
    // consistently take longer than the music lasts, use spare time to
    // cover one more render. Never start a second producer or count the
    // current track, old arrangements, or a preview as prepared audio.
    private var needsRegularReserve: Bool {
        guard !live, wantsFlash, !online, server != nil, !onlyNextTrack,
              playbackRequested, hasOutput, !waiting, queue.count < 3 else { return false }
        let length = direction.targetSeconds ?? requestPreferences.settings.seconds
        let stock = liveSupply
        // Use the remaining play time to start the next normal take even
        // before we have two speed samples. Keep the short take playable.
        // A second miss must not start a chain of length retries.
        if let length, length <= 90, engine?.selected == .flash, server?.supportsLiveSampler == true,
           direction.ace.seed == nil, direction.lyricSheet == nil,
           stock.count == 1, let first = stock.first, !first.info.needsLengthCheck,
           first.piece.direction == direction, first.piece.effectiveDirection.ace.seed == nil,
           first.seconds <= Double(length - 1) { return true }
        guard let target = timing.regularTarget(requestedSeconds: length) else { return false }
        return stock.count < 3 && stock.reduce(0.0) { $0 + $1.seconds } < target
    }

    // Only the amount of time we can actually play can hide a slow render.
    // Do not credit an old arrangement, a pending preview or unsent frames.
    private func needsEarlySupply(for item: Piece) -> Bool {
        let stock = liveSupply
        let ordered = stock + continuation(after: stock)
        guard let horizon = timing.supplyHorizon(requestedSeconds: item.effectiveDirection.targetSeconds) else {
            return ordered.reduce(0.0) { $0 + $1.seconds } < 60
        }
        var available = 0.0
        if !waiting {
            if let pcm = currentPCM, pcm.running {
                available = pcm.remaining
            } else if let player = output, player.isPlaying {
                let overlap = min(1.5, player.duration * 0.2)
                available = max(0, player.duration - player.currentTime - overlap)
            }
        }
        for track in ordered {
            available += track.seconds - min(1.5, track.seconds * 0.2)
        }
        return available < horizon
    }
    var remembersHistory: Bool { engine?.memory.enabled == true }
    // Only count unheard default Flash tracks for a one-off local top-up.
    var unheardSeconds: Int {
        let heard = previousSession.union(historyKeys.values)
        var seen = Set<String>()
        return Int((queue + reserves).reduce(0.0) { sum, track in
            guard track.piece.viaFlash, track.piece.direction == Direction(), preferences.accepts(track),
                  !heard.contains(track.key), !blockedRecordings.contains(track.key),
                  seen.insert(track.key).inserted else { return sum }
            return sum + track.seconds
        })
    }
    var canPrepareAhead: Bool {
        started && !playingFavorites && live && !playbackRequested && !online && engine?.suno.active == false &&
            wantsFlash && server != nil && direction == Direction() && error == nil &&
            engine?.generationError == nil && (engine?.freeBytes ?? 0) >= Self.preparationReserve && unheardSeconds < 20 * 60
    }
    func togglePreparation() {
        if preparingAhead {
            preparingAhead = false
            if queue.count >= liveCapacity { cancelProducer() }
        } else if canPrepareAhead {
            extraBudget = Self.preparationLimit
            preparingAhead = true
            pump()
        }
    }
    var isFollowing: Bool { followDirection != nil }
    var pendingChange: Bool { appliedDirection != direction }
    var hasOutput: Bool { output != nil || currentPCM != nil || streaming }
    private var volume: Float {
        #if SILENT_UI_TEST
        0
        #else
        mutedForInput ? 0.08 : 0.72
        #endif
    }

    /// Play from a short list immediately. Probe the model and validate the rest
    /// of the disk inventory independently of first sound.
    private func bundledOpening() -> FlashShelf.Recording? {
        guard let url = Bundle.main.url(forResource: "Opening", withExtension: "wav"),
              let audio = try? Data(contentsOf: url, options: .mappedIfSafe),
              let player = try? AVAudioPlayer(data: audio), player.duration > 0 else { return nil }
        return .init(key: ListeningMemory.recordingKey(audio), data: audio, seconds: player.duration)
    }

    func open(_ store: GeneratorStore, live: Bool) async {
        guard !started else { return }
        async let service: Void = store.bootstrap()
        let preferLocal = store.useFlashOnOpen
        if serial == 0 && preferLocal { serial = Int.random(in: 0..<Piece.names.count) }
        var songs: [FlashShelf.Recording] = []
        var recent = recentKeys(store)
        if preferLocal {
            // Settings are usable while the actor validates WAVs. A pause or
            // correction may arrive before begin() subscribes to memory changes.
            repeat {
                recent = recentKeys(store)
                let preferred = store.memory.preferredOpeningKeys
                let blocked = store.memory.excludedRecordingKeys
                let declared = Preferences(store.memory)
                let model = store.selected
                guard let source = FlashShelf.Source(rawValue: model.rawValue) else { break }
                songs = await shelf.recordings(limit: 4, recent: recent, preferred: preferred,
                                               prioritizePreferred: !declared.isEmpty, blocked: blocked,
                                               targetSeconds: declared.settings.seconds, source: source)
                guard !Task.isCancelled, !started else { return }
                if model == store.selected, recent == recentKeys(store), declared == Preferences(store.memory),
                   preferred == store.memory.preferredOpeningKeys, blocked == store.memory.excludedRecordingKeys { break }
                songs.removeAll()
            } while true
        }
        guard !Task.isCancelled, !started else { return }
        usesOpeningShelf = preferLocal
        let checked = Dictionary(uniqueKeysWithValues: songs.map { ($0.key, $0.data.count) })
        openingKey = nil
        // The bundled demo can bridge a cold start. Don't add a Flash sample
        // to another model's queue when it has its own opening recordings.
        if preferLocal, songs.isEmpty || store.selected == .flash, let opening = bundledOpening() {
            openingKey = opening.key
            if !songs.contains(where: { $0.key == opening.key }) { songs.append(opening) }
        }
        checkingStartup = preferLocal && !songs.isEmpty
        begin(store, live: live, saved: songs)
        if checked.count >= 4 { loadReserves(recent: recent, excluding: checked) }
        await service
        guard started, !Task.isCancelled else { return }
        checkingStartup = false
        syncEngine()
        pump()
    }

    private func loadReserves(recent: Set<String>, excluding checked: [String: Int] = [:], recovering: Bool = false) {
        reserveLoader?.cancel()
        guard let engine, let source = FlashShelf.Source(rawValue: engine.selected.rawValue) else { return }
        let preferred = engine.memory.preferredOpeningKeys
        let blocked = blockedRecordings
        let declared = !preferences.isEmpty
        reserveLoader = Task { [weak self, shelf] in
            let library = await shelf.recordings(recent: recent, preferred: preferred, prioritizePreferred: declared,
                                                  excluding: checked, blocked: blocked, source: source)
            guard let self, self.started, !Task.isCancelled, self.engine?.selected.rawValue == source.rawValue else { return }
            #if SILENT_UI_TEST
            self.beforeReserveMergeForCheck?()
            #endif
            var used = Set((self.reserves + self.queue + Array(self.recordings.values)).map(\.key))
            if recovering { used.formUnion(self.unavailableKeys) }
            self.savedAudio = library.filter {
                !used.contains($0.key) && !self.consumedLocal.contains($0.key.hashValue)
            }
            self.seedReserves()
            if self.stockSelection != nil, !self.online, self.wantsFlash {
                self.arrangeLocalSupply()
                if !self.hasOutput { self.waiting = true }
                self.pump()
                return
            }
            if !self.hasOutput, !self.waiting, !self.online, self.wantsFlash,
               let slot = self.reserves.firstIndex(where: self.fitsCurrent) {
                // A delayed scan is not a request to play or consume a song.
                // Leave the take available until the user resumes.
                guard self.playbackRequested else { self.waiting = true; return }
                self.playReserve(slot, overlap: false)
            }
            if self.waiting && !self.online { self.pump() }
        }
    }

    func start(_ store: GeneratorStore? = nil, live: Bool = false, saved: [Data] = [],
               library: FavoriteLibrary? = nil) {
        begin(store, live: live, saved: saved.map { audio in
            .init(key: ListeningMemory.recordingKey(audio), data: audio,
                  seconds: (try? AVAudioPlayer(data: audio).duration) ?? 0)
        }, library: library)
    }

    private func begin(_ store: GeneratorStore?, live: Bool, saved: [FlashShelf.Recording],
                       library: FavoriteLibrary? = nil) {
        guard !started else { return }
        started = true
        self.live = live
        savedAudio = saved
        engine = store
        blockedRecordings = store?.memory.excludedRecordingKeys ?? []
        preferences = Preferences(store?.memory)
        refreshRequestPreferences()
        server = store?.client
        #if SUITING_MAGENTA
        magenta = store?.magenta
        #endif
        wantsFlash = store?.flashSelected ?? false
        online = store?.suno.active ?? false
        // The collection must work before a generator has been selected,
        // and also when the standalone player has no generator at all.
        let originals = store?.memory.library ?? library ?? FavoriteLibrary(
            root: URL.applicationSupportDirectory.appending(path: "Suiting/Favorites"))
        favoriteLibrary = originals
        favoriteKeys.removeAll()
        favorites = originals.items.enumerated().map { index, saved in
            // Restored versions live outside this session's generation sequence.
            let id = 1_200_000_000 + index
            favoriteKeys[id] = saved.key
            return Piece(id: id, direction: Direction(sessionOnly: saved.sessionOnly == true), viaFlash: saved.viaFlash,
                         savedTitle: saved.title, sunoID: saved.sunoID)
        }
        if let store {
            restoreHistory(store)
            store.suno.$batchID.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncProvider() }.store(in: &subscriptions)
            store.suno.recovered.sink { [weak self] result in
                guard let self, self.started, self.online, self.engine?.suno.active == true else { return }
                self.enqueueSuno(result.1, for: result.0)
            }.store(in: &subscriptions)
            store.suno.$signedIn.dropFirst().sink { [weak self] connected in
                if !connected { self?.discardSunoAudio() }
            }.store(in: &subscriptions)
            store.memory.changes.sink { [weak self] event in self?.memoryChanged(event) }
                .store(in: &subscriptions)
            store.$selected.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncEngine(switchedModel: true) }.store(in: &subscriptions)
            #if SUITING_MAGENTA
            let outputChanges = store.$client.combineLatest(store.$flashSelected, store.$magenta)
            #else
            let outputChanges = store.$client.combineLatest(store.$flashSelected)
            #endif
            outputChanges.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncEngine() }.store(in: &subscriptions)
            store.$retryID.dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.retry() }.store(in: &subscriptions)
        }
        seedReserves(opening: true)
        if let (song, audio) = pendingLibrarySong {
            pendingLibrarySong = nil
            playFromLibrary(id: song.id, title: song.title, data: audio)
        } else if let slot = reserves.firstIndex(where: { $0.fits(direction) }) {
            playReserve(slot, overlap: false)
        }
        pump()
    }

    private func requestedStock(for direction: Direction, borrowed: Bool, followsPlaying: Bool,
                                last: EditStep?, single: Bool = false) -> StockSelection? {
        guard direction.lyricSheet == nil, direction.instrumentalRepair == nil, direction.singing == nil else { return nil }
        func selection(_ value: Direction) -> StockSelection? {
            StockSelection(value.simpleVoiceChoice, preferences, controls: single || followsPlaying ? nil : value)
        }
        if let match = selection(direction) { return match }
        // Refining "switch to female vocals" can inherit "no drums" or
        // "jazz" from the profile. Only the original stand-alone command
        // and canonical constraints checked by StockSelection may qualify.
        guard borrowed, !preferences.isEmpty, !followsPlaying, let last else { return nil }
        let raw: String
        switch last.edit {
        case .temporary(let text), .local(let text): raw = text
        case .style: return nil
        case .saved(let id):
            guard let note = engine?.memory.notes.first(where: { $0.id == id }) else { return nil }
            raw = note.text
        }
        var rest = direction
        let required = preferences.required.filter { $0.group != "voice" }.map(\.cue)
        let inherited = Set(required + preferences.excluded.map { "不要" + $0.title })
        rest.request = rest.request.components(separatedBy: "，").filter { !inherited.contains($0) }.joined(separator: "，")
        guard let voice = rest.voiceWithControls,
              Direction.setsOnlyFixedControls(MusicInstruction(raw).text, voice: voice) else { return nil }
        // The remaining settings still need proof from the actual recording.
        // A matching singer alone cannot authorize a different BPM or key.
        return selection(rest)
    }

    private func constraints(for direction: Direction) -> Preferences {
        direction == Direction() || preferences.isEmpty
            ? preferences : Preferences(engine?.memory, for: direction)
    }

    private func refreshRequestPreferences() {
        stockSelection = requestedStock(for: direction, borrowed: borrowedContext,
                                        followsPlaying: followsPlayingTake, last: sessionNotes.last, single: onlyNextTrack)
        requestPreferences = constraints(for: direction)
    }

    // Two takes can both say "slower" but carry opposite instruments or
    // different leads from their respective profiles. Manual replay is separate.
    private func fitsCurrent(_ track: Track) -> Bool {
        fitsCurrent(track.info)
    }

    private func fitsCurrent(_ track: TrackInfo) -> Bool {
        !blockedRecordings.contains(track.key) &&
            ((track.fits(direction) && requestPreferences.accepts(track)) ||
                (wantsFlash && !online && stockSelection?.accepts(track) == true))
    }

    private func matchesStockChoice(_ track: Track) -> Bool {
        wantsFlash && !online && stockSelection?.accepts(track) == true
    }

    // Copy only at presentation and handoff. The queued original stays
    // neutral if the listener changes their mind. A private choice must
    // follow the take through likes, listening history and manual replay.
    private func selectedTrack(_ track: Track) -> Track {
        guard matchesStockChoice(track) else { return track }
        var recipe = track.piece.personalization
        if track.savedAt == nil { recipe = track.piece.effectiveDirection }
        recipe?.sessionOnly = direction.sessionOnly
        let song = Piece(id: track.piece.id, direction: direction, viaFlash: true,
                         personalization: recipe, savedTitle: track.piece.title)
        var selected = Track(piece: song, data: track.data, key: track.key, traits: track.traits,
                             seconds: track.seconds, arrangement: track.arrangement, plannedBacking: track.plannedBacking)
        selected.savedAt = track.savedAt
        selected.source = track.source
        selected.lyricSheet = track.lyricSheet
        if !direction.sessionOnly {
            selected.preset = track.preset
            selected.submission = track.submission
            selected.restoredRole = track.restoredRole
            selected.restoredBand = track.restoredBand
            selected.restoredLanguage = track.restoredLanguage
            selected.restoredBPM = track.restoredBPM
        }
        return selected
    }

    private func permitsOpening(_ track: Track) -> Bool {
        permitsOpening(track.info, respecting: preferences)
    }

    private func permitsOpening(_ track: TrackInfo, respecting preferences: Preferences) -> Bool {
        // A pleasant cold start is still useful for a positive preference.
        // Never pick a known conflict as an opening, even for one song.
        if let intensity = preferences.settings.intensity, track.bandStyle?.intensity != intensity { return false }
        if track.savedAt != nil, track.submission?.seconds != nil,
           !FlashShelf.matchesLength(track.seconds, target: preferences.settings.seconds) { return false }
        if let band = MusicTrait.band(in: preferences.required), !track.traits.contains(band) { return false }
        guard preferences.permitsBacking(track.plannedBacking),
              preferences.permitsArrangement(track.arrangement, traits: track.traits, submitted: track.instrumentRole) else { return false }
        if let drums = preferences.settings.drums,
           drums == .off || track.submission != nil || !track.traits.isDisjoint(with: [.drums, .restrainedRhythm]),
           !ListeningMemory.SongSettings.permits(drums, on: track.submission, traits: track.traits) { return false }
        if !preferences.settings.accepts(track.submission, traits: track.traits, requiring: preferences.required) {
            if preferences.settings.bandColor != nil { return false }
            // An unlabelled intro may bridge a positive request, but never
            // guess how many times an unknown recording sings its chorus.
            guard track.submission == nil, preferences.settings.excluded == .init(),
                  track.traits.isEmpty || track.traits.contains(.instrumental) else { return false }
            if preferences.settings.vocalForm.resolved != .init() {
                guard track.traits.contains(.instrumental),
                      track.traits.isDisjoint(with: [.vocal, .femaleVoice, .maleVoice]) else { return false }
            }
        }
        if preferences.required.contains(.noPiano) && !track.traits.isDisjoint(with: [.piano, .sparsePiano]) { return false }
        if preferences.required.contains(.instrumental) && !track.traits.isDisjoint(with: [.femaleVoice, .maleVoice, .vocal]) { return false }
        return ListeningMemory.matches(track.traits, requiring: [], excluding: preferences.excluded)
    }

    private func refreshPreferences(recoverShelf: Bool = true) {
        let latest = Preferences(engine?.memory)
        guard preferences != latest else { return }
        let released = latest.admitsMore(than: preferences)
        preferences = latest
        refreshRequestPreferences()
        func stale(_ track: Track) -> Bool {
            if track.piece.direction == Direction() { return !preferences.accepts(track) && !matchesStockChoice(track) }
            return track.piece.direction == direction && !requestPreferences.accepts(track)
        }
        queue.removeAll(where: stale)
        held.removeAll(where: stale)
        reserves.removeAll(where: stale)

        // The opening scan intentionally kept only matches. Revisit the
        // model's verified WAVs when a correction allows one of them again.
        // loadReserves checks current preferences and played keys on return;
        // the pending render and the song being heard stay untouched.
        if recoverShelf && released {
            restoreOpening()
            recoverReserves()
        }
    }

    private func recoverReserves() {
        guard usesOpeningShelf, wantsFlash, !online, let engine else { return }
        var checked: [String: Int] = [:]
        for track in queue + reserves where track.savedAt != nil && track.key != openingKey {
            checked[track.key] = track.data.count
        }
        loadReserves(recent: recentKeys(engine), excluding: checked, recovering: true)
    }

    private func savedBacking(for key: String) -> Set<InstrumentPart> {
        guard let engine, engine.memory.enabled else { return [] }
        return engine.recent.items.first(where: { $0.key == key })?.plannedBacking ??
            engine.memory.plannedBacking(for: key)
    }

    private func savedPreset(for key: String) -> ACEControls.Preset? {
        guard let engine, engine.memory.learnsPresets, key != openingKey else { return nil }
        return engine.recent.items.first(where: { $0.key == key })?.preset ?? engine.memory.preset(for: key)
    }

    private func savedLanguage(for key: String) -> Direction.VocalLanguage? {
        guard let engine, engine.memory.enabled, key != openingKey, !key.hasPrefix("suno:") else { return nil }
        return engine.recent.items.first(where: { $0.key == key })?.vocalLanguage ??
            engine.memory.knownLanguage(for: key)
    }

    private func savedBPM(for key: String) -> Int? {
        guard let engine, engine.memory.enabled, key != openingKey, !key.hasPrefix("suno:") else { return nil }
        return engine.recent.items.first(where: { $0.key == key })?.bpm ?? engine.memory.knownBPM(for: key)
    }

    private func savedRole(for key: String) -> ListeningMemory.InstrumentRole? {
        guard let engine, engine.memory.enabled, key != openingKey, !key.hasPrefix("suno:") else { return nil }
        return engine.recent.items.first(where: { $0.key == key })?.instrumentRole ??
            engine.memory.knownInstrumentRole(for: key)
    }

    private func savedBand(for key: String) -> Piece.BandStyle? {
        guard let engine, engine.memory.enabled, key != openingKey, !key.hasPrefix("suno:") else { return nil }
        let recent = engine.recent.items.first { $0.key == key && $0.viaFlash }
        if recent?.suggestedBand != nil { return nil }
        return recent?.bandStyle ?? engine.memory.knownBandStyle(for: key)
    }

    private func savedSubmission(for key: String, traits: Set<MusicTrait>) -> ListeningMemory.SongSettings.Recording? {
        guard let engine, engine.memory.enabled, key != openingKey, !key.hasPrefix("suno:") else { return nil }
        let known = engine.memory.cachedControls(for: key)
        let recent = engine.recent.items.first { $0.key == key && $0.viaFlash }
        let style = MusicTrait.band(in: traits) == nil ? nil : savedBand(for: key)
        return .restoring(known, traits: traits, style: style, suggestedBand: recent?.suggestedBand,
                          bpm: recent?.bpm, meter: recent?.meter, key: recent?.keyscale,
                          language: recent?.vocalLanguage, drumPart: recent?.drumPart,
                          requestedSeconds: recent?.requestedSeconds)
    }

    private static func submittedBands(_ tracks: [Track]) -> [String: Piece.BandStyle] {
        var styles = [String: Piece.BandStyle]()
        for track in tracks where !track.piece.direction.sessionOnly && track.piece.viaFlash && track.piece.sunoID == nil {
            styles[track.key] = track.bandStyle
        }
        return styles
    }

    private static func submittedRoles(_ tracks: [Track]) -> [String: ListeningMemory.InstrumentRole] {
        var roles = [String: ListeningMemory.InstrumentRole]()
        for track in tracks where !track.piece.direction.sessionOnly && track.piece.viaFlash {
            roles[track.key] = track.instrumentRole
        }
        return roles
    }

    // A style word alone cannot prove a recording matches a subject,
    // passage, timbre or solo. Only reuse audio for whole, known clauses.
    private static let genreClause = try! NSRegularExpression(pattern:
        #"^(?:请)?(?:给我|帮我)?(?:我?想听|我要听|换回|换成|改成|改为|换个|听|来一?首|来点|放点|播放|play |switch to )?"# +
        #"(?:爵士乐?|民谣|古典(?:音乐)?|电子(?:乐|音乐)?|电音|氛围(?:音乐|乐)|环境音乐|(?:jazz|folk|classical|electronic|edm|ambient)(?: music)?)"# +
        #"(?:风格)?(?:吧|谢谢)?$"#, options: .caseInsensitive)

    private static func simpleGenre(_ d: Direction) -> MusicTrait? {
        guard d.ace == .init(), d.lyricSheet == nil, d.piano == nil, d.feel == nil,
              d.intensity == nil, d.vocalOpening == nil, !Direction.hasSections(d.request) else { return nil }
        let clauses = MusicInstruction.clauses(d.request, separatedBy: CharacterSet(charactersIn: "，。；,;！!\n"))
        var genre: MusicTrait?
        for raw in clauses {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || Direction(request: text).simpleVoiceChoice != nil ||
                Direction.DrumPart.parse(text) != nil { continue }
            guard genre == nil, genreClause.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
                  let style = MusicTrait.parse(text).traits.first(where: { $0.group == "style" }) else { return nil }
            genre = style
        }
        return genre
    }

    // A cold start may have filtered out exactly the style now being
    // requested. Hold at most two verified WAVs only for this edit. They
    // never enter the ready queue or change generation priority.
    private func styleBridgeKeys() -> Set<String> {
        guard direction.singing == nil else { return [] }
        guard usesOpeningShelf, started, wantsFlash, !online, !onlyNextTrack,
              (hasOutput && !waiting) || (waiting && editBuffer.awaitingRead),
              piece.viaFlash, piece.sunoID == nil,
              let engine, engine.selected == .flash, remembersHistory else { return [] }
        let eligible: Set<String>
        if Direction.requestsBand(direction.request) {
            eligible = engine.memory.bandRecordingKeys(for: direction)
        } else if let style = Self.simpleGenre(direction) {
            eligible = engine.memory.submittedKeys(forGenre: style)
        } else { return [] }
        let used = unavailableKeys.union(priorModelKeys).union((queue + reserves).map(\.key))
        return eligible.subtracting(used).filter {
            !consumedLocal.contains($0.hashValue) && $0 != openingKey
        }
    }

    private func refillStyleBridges() {
        guard editBuffer.allowsRefill, !editBuffer.loadingShelf, pendingChange,
              editBuffer.recovered.count < 2, mayReadStyleStock, liveSupply.isEmpty else { return }
        let held = editBuffer.recovered
        let keys = styleBridgeKeys().subtracting(held.map(\.key))
        guard !keys.isEmpty else { return }
        editBuffer.loadingShelf = true
        if editVeto == nil { refreshEditVeto() }
        guard let matches = editBridgeFilter() else { editBuffer.loadingShelf = false; return }
        let wanted = keys.filter { matches(savedInfo(for: $0)) }
        guard !wanted.isEmpty else { editBuffer.loadingShelf = false; return }
        let slots = 2 - held.count
        let bytes = held.reduce(0) { $0 + $1.data.count }
        // A producer ticket changes on warm-up completion. The lookup is
        // owned by the edit instead. A new edit, model, skip or privacy
        // boundary cancels its task even if the same words return later.
        let request = direction
        var settings = preferences.settings
        settings.overlay(request)
        let length = settings.seconds
        var checked: [String: Int] = [:]
        for track in queue + reserves + held { checked[track.key] = track.data.count }
        shelfBridgeLoader = Task { [weak self, shelf] in
            var remaining = wanted
            var files = [FlashShelf.Recording]()
            while !remaining.isEmpty {
                files = await shelf.recordings(limit: slots, excluding: checked, matching: remaining,
                                               targetSeconds: length, retainedBridgeBytes: bytes, source: .flash)
                guard let self, !Task.isCancelled else { return }
                // If the read crossed the boundary, a pair of sub-five-second
                // clips cannot unlock LIVE. Free both slots before reading on.
                guard self.waiting, self.localLive, self.editBuffer.awaitingRead,
                      !files.isEmpty, files.allSatisfy({ $0.seconds < Double(Self.resumeSeconds) }) else { break }
                remaining.subtract(files.map(\.key))
                files.removeAll()
            }
            guard let self, !Task.isCancelled else { return }
            defer {
                self.editBuffer.loadingShelf = false
                if self.waiting && self.editBuffer.awaitingRead { self.resumeIfReady() }
            }
            guard self.editBuffer.loadingShelf, self.direction == request, self.pendingChange,
                  self.mayReadStyleStock, self.liveSupply.isEmpty else { return }
            // The second opening scan can return between request and read.
            // Reuse its already-verified bytes instead of losing both copies.
            let arrived = self.reserves.compactMap { track in
                track.savedAt != nil && wanted.contains(track.key) ? track.key : nil
            }
            self.editBuffer.unheard.formUnion(arrived)
            let stillWanted = self.styleBridgeKeys()
            let verified = files.filter { stillWanted.contains($0.key) }.map { self.savedTrack($0) }
            self.editBuffer.recovered.append(contentsOf: verified)
        }
    }

    private func savedTrack(_ saved: FlashShelf.Recording) -> Track {
        var info = savedInfo(for: saved.key, seconds: saved.seconds, savedAt: saved.savedAt ?? .distantPast)
        info.source = saved.source
        cacheSerial += 1
        return Track(info: info, data: saved.data)
    }

    private func savedInfo(for key: String, seconds: Double = 0, savedAt: Date? = nil) -> TrackInfo {
        var traits: Set<MusicTrait> = key == openingKey ? [.piano, .calm, .instrumental] :
            engine?.memory.tags(for: key) ?? []
        if traits.isEmpty, let engine, engine.memory.enabled,
           let recent = engine.recent.items.first(where: { $0.key == key && $0.viaFlash }) {
            traits = recent.traits
        }
        let nameIndex = key.utf8.reduce(0) { ($0 * 31 + Int($1)) % Piece.names.count }
        let savedTitle = engine?.memory.library.items.first { $0.key == key }?.title ??
            history.first(where: { historyKeys[$0.id] == key })?.title ??
            (key == openingKey ? "初见" : Piece.names[nameIndex])
        let song = Piece(id: cacheSerial, direction: Direction(), viaFlash: true, savedTitle: savedTitle)
        var track = TrackInfo(piece: song, key: key, traits: traits, plannedBacking: savedBacking(for: key),
                              arrangement: engine?.memory.arrangement(for: key), seconds: seconds, savedAt: savedAt)
        track.preset = savedPreset(for: key)
        if key != openingKey {
            track.submission = savedSubmission(for: key, traits: traits)
            if track.submission?.instrumentRole == nil { track.restoredRole = savedRole(for: key) }
            if track.submission?.bpm == nil { track.restoredBPM = savedBPM(for: key) }
        }
        return track
    }

    private func seedReserves(opening: Bool = false) {
        guard wantsFlash || checkingStartup else { return }
        var ranked: [(Track, Double)] = []
        for saved in savedAudio {
            let key = saved.key
            guard !blockedRecordings.contains(key) else { continue }
            let track = savedTrack(saved)
            let recentIndex = history.firstIndex { historyKeys[$0.id] == key }
            let cooldown = recentIndex.map { 100.0 - 2.0 * Double($0) } ?? (previousSession.contains(key) ? 40 : 0)
            ranked.append((track, -cooldown - (key == openingKey ? 1 : 0)))
        }
        var preferredRole = Set<String>()
        var preferredBand = Set<String>()
        var preferredPerformance = Set<String>()
        var resting = Set<String>()
        var alternatives = Set<String>()
        var focus = [String: Int]()
        if let memory = engine?.memory {
            let ranks = memory.recordingRanks(ranked.map { ($0.0.key, $0.0.traits, $0.0.arrangement) },
                input: Direction(), index: nil, currentExclusions: nil, submittedRoles: Self.submittedRoles(ranked.map(\.0)),
                submittedBands: Self.submittedBands(ranked.map(\.0)))
            for i in ranked.indices {
                ranked[i].1 += ranks[i].score
                let key = ranked[i].0.key
                if opening && ranks[i].focusMatches > 0 && !previousSession.contains(key) && key != openingKey {
                    focus[key] = ranks[i].focusMatches
                }
                switch ranks[i].rotation {
                case .resting: resting.insert(key)
                case .alternative where !previousSession.contains(key) && key != openingKey:
                    alternatives.insert(key)
                default: break
                }
                if ranks[i].roleMatch { preferredRole.insert(ranked[i].0.key) }
                if ranks[i].bandMatch { preferredBand.insert(ranked[i].0.key) }
                if ranks[i].performanceMatch { preferredPerformance.insert(ranked[i].0.key) }
            }
        }
        // Resolve a role tie only for the opening. Reordering the entire
        // shelf here would silently bias later exploration and corrections.
        let ordered = ranked.sorted { $0.1 > $1.1 }.map(\.0)
        var matching = ordered.filter { preferences.accepts($0) || matchesStockChoice($0) }
        if opening, matching.count > 1 {
            // Promote just the opener. The next handoff can see a new
            // replay, a retracted skip or an explicit request to return.
            let rotate = direction == Direction() && !resting.isEmpty &&
                matching.contains { alternatives.contains($0.key) }
            let bestFocus = focus.isEmpty ? nil : matching.compactMap { focus[$0.key] }.max()
            let original = rotate || bestFocus != nil ? matching : []
            // A current match is always fresh and outside cooldown.
            if let bestFocus { matching.removeAll { focus[$0.key] != bestFocus } }
            else if rotate { matching.removeAll { resting.contains($0.key) } }
            let scores = Dictionary(ranked.map { ($0.0.key, $0.1) }, uniquingKeysWith: max)
            if !preferredRole.isEmpty, let first = matching.first,
               let i = matching.firstIndex(where: { scores[$0.key] == scores[first.key] && preferredRole.contains($0.key) }),
               i != 0 {
                let opening = matching.remove(at: i)
                matching.insert(opening, at: 0)
            }
            let firstRole = preferredRole.contains(matching[0].key)
            if !preferredBand.isEmpty, let i = matching.firstIndex(where: {
                preferredBand.contains($0.key) && preferredRole.contains($0.key) == firstRole &&
                    scores[$0.key] == scores[matching[0].key]
            }), i != 0 { matching.swapAt(0, i) }
            let best = matching[0]
            func peer(_ track: Track) -> Bool {
                scores[track.key] == scores[best.key] && preferredRole.contains(track.key) == preferredRole.contains(best.key) &&
                    preferredBand.contains(track.key) == preferredBand.contains(best.key)
            }
            if !preferredPerformance.isEmpty, let i = matching.firstIndex(where: {
                peer($0) && preferredPerformance.contains($0.key)
            }), i != 0 { matching.swapAt(0, i) }
            let matched = preferredPerformance.contains(matching[0].key)
            func tied(_ track: Track) -> Bool { peer(track) && preferredPerformance.contains(track.key) == matched }
            if let language = preferredLanguage, matching[0].vocalLanguage != language,
               let i = matching.firstIndex(where: { tied($0) &&
                matchesLanguage($0, like: matching[0], language: language) }) {
                matching.swapAt(0, i)
            }
            let index = tempoTieBreak(matching, startingAt: 0) { tied(matching[$0]) }
            if index != 0 { matching.swapAt(0, index) }
            if !original.isEmpty {
                let first = matching[0]
                matching = [first] + original.filter { $0.key != first.key }
            }
        }
        if opening, matching.isEmpty, let first = ordered.first(where: permitsOpening) {
            // One opening recording may bridge cold startup. Do not count a
            // whole shelf of mismatched recordings as personalized supply.
            reserves.append(first)
        } else {
            reserves += matching
        }
        trimReserves()
        savedAudio.removeAll()
    }

    // Keep the next few local tracks in playback order. Surplus takes, including
    // those for a previous edit, can be used again within this session. They
    // don't add to playable seconds until the direction actually matches.
    private func arrangeLocalSupply() {
        var seen = unavailableKeys
        var stock = (queue + reserves).filter { $0.piece.viaFlash && seen.insert($0.key).inserted }
        // A one-song overlay suspends its parent programme. Cancelling it
        // or returning after the song must preserve the original fallback.
        // Rebalancing instruments with the same duration still permits
        // undoing a mix change and returning to that exact unheard take.
        let length = direction.targetSeconds ?? requestPreferences.settings.seconds
        for i in stock.indices where stock[i].piece.effectiveDirection.targetSeconds != length &&
            stock[i].piece.direction != onceReturn?.direction && stock[i].piece.direction != continuationRequest?.direction {
            stock[i].info.lengthSuperseded = true
        }
        // Verified reserves remain in liveSupply. Leave space in the
        // production queue for a fresh take, even in regular playback.
        let eligible = stock.filter {
            fitsCurrent($0) && !(stockSelection?.verifiedControls == true && $0.piece.direction == Direction())
        }
        if onlyNextTrack {
            queue = nextLocal(from: eligible).map { [$0] } ?? []
        } else {
            queue = Array(eligible.prefix(live ? liveCapacity : 1))
        }
        let front = Set(queue.map(\.key))
        reserves = stock.filter { !front.contains($0.key) }
        trimReserves()
    }

    private func trimReserves() {
        guard !reserves.isEmpty else { return }
        var bytes = reserves.reduce(0) { $0 + $1.data.count }
        var seconds = (queue + reserves).reduce(0.0) { $0 + $1.seconds }
        let heard = unavailableKeys
        while !reserves.isEmpty && (reserves.count > 24 || bytes > 480_000_000 || seconds > targetSeconds) {
            let index = reserves.lastIndex { heard.contains($0.key) }
                ?? reserves.lastIndex { !fitsCurrent($0) && onceReturn?.accepts($0) != true &&
                    scheduledReturn?.context.accepts($0) != true }
                ?? reserves.index(before: reserves.endIndex)
            let dropped = reserves.remove(at: index)
            bytes -= dropped.data.count
            seconds -= dropped.seconds
        }
    }

    private func playReserve(_ index: Int, overlap: Bool) {
        let track = reserves.remove(at: index)
        play(track, overlap: overlap, repeatPlay: previousSession.contains(track.key))
    }

    // A real listen may outlive its WAV. Cool down those openings without
    // manufacturing a replayable row from a behavior or a catalog entry.
    private func recentKeys(_ store: GeneratorStore) -> Set<String> {
        guard store.memory.enabled else { return [] }
        return store.memory.recentlyHeardKeys.union(store.recent.items.map(\.key))
    }

    private func restoreHistory(_ store: GeneratorStore) {
        guard store.memory.enabled else { return }
        previousSession = recentKeys(store)
        history = store.recent.items.map { item in
            let id = historySerial
            historySerial += 1
            historyKeys[id] = item.key
            playedAt[item.key] = item.date
            return Piece(id: id, direction: Direction(), viaFlash: item.viaFlash,
                         savedTitle: item.title, sunoID: item.sunoID)
        }
    }

    func close() {
        interruptPendingFavorite()
        nextFavoriteCheck = nil
        if !unsavedFavorites.isEmpty { favoriteIssue = nil }
        unsavedFavorites.removeAll()
        endCollection()
        noticeTask?.cancel()
        noticeTask = nil
        favoriteNotice = nil
        failedOriginals.removeAll()
        departure = nil
        localVocalForm = .init()
        webSong = nil
        pendingLibrarySong = nil
        guard started else { return }
        sampleBeforeLeaving()
        started = false
        joinedMaster = nil
        deferredBandCorrections.removeAll()
        editBuffer.removeAll()
        playingEditBuffer = false
        engine?.memory.clearPreviewSkips()
        stopPCM()
        subscriptions.removeAll()
        requestedReplay?.cancel()
        reserveLoader?.cancel()
        reserveLoader = nil
        usesOpeningShelf = false
        openingKey = nil
        priorModelKeys.removeAll()
        sessionTracks.removeAll()
        resetReplayRotation()
        consumedLocal.removeAll()
        sessionExclusions.removeAll()
        blockedRecordings.removeAll()
        reversibleRuleKey = nil
        pendingRule = nil
        resetRotation()
        checkingStartup = false
        engine?.suno.stop()
        cancelProducer()
        #if SUITING_MAGENTA
        magenta = nil
        #endif
        replayBeforeStream = false
        output?.delegate = nil
        output?.stop()
        output = nil
        stopTail()
        queue.removeAll()
        reserves.removeAll()
        savedAudio.removeAll()
        held.removeAll()
        skipped.removeAll()
        previousSession.removeAll()
        history.removeAll()
        historyKeys.removeAll()
        playedAt.removeAll()
        detachedRecent.removeAll()
        cancelHistoryWrites()
        recentIssues.removeAll()
        recordings.removeAll()
        followDirection = nil
        followsPlayingTake = false
        retiredReference = nil
        clearedRecordingID = nil
        styleTrail = StyleTrail()
        onceReturn = nil
        sessionNotes.removeAll()
        borrowedContext = false
        direction = Direction()
        appliedDirection = Direction()
        playbackRequested = true
        repeating = false
        waiting = false
        progress = 0
        error = nil
        mutedForInput = false
        shouldLogPlay = false
        fallbackCount = 0
        gapCount = 0
        timing = LiveTiming()
        visit = ListeningVisit()
        engine?.generation = ""
        favoriteLibrary = nil
        engine = nil
    }

    private func syncEngine(switchedModel: Bool = false) {
        #if SUITING_MAGENTA
        guard started, let engine, switchedModel || server != engine.client ||
                magenta !== engine.magenta || wantsFlash != engine.flashSelected else { return }
        let changedSource = switchedModel || wantsFlash != engine.flashSelected
        server = engine.client
        magenta = engine.magenta
        #else
        guard started, let engine, switchedModel || server != engine.client || wantsFlash != engine.flashSelected else { return }
        let changedSource = switchedModel || wantsFlash != engine.flashSelected
        server = engine.client
        #endif
        if changedSource {
            resetReplayRotation()
            departure = nil
            editBuffer.removeAll()
            playingEditBuffer = false
            restoreRequest()
        }
        let lostReprise = direction.lyricSheet != nil && server?.supportsLiveSampler == false
        if lostReprise { restoreRequest() }
        wantsFlash = engine.flashSelected
        if switchedModel || server != nil, direction.ace.needsFlash {
            direction = compatibleRecipe(direction)
        }
        if switchedModel {
            openingKey = nil
            styleTrail = StyleTrail()
            resetRotation()
            timing = LiveTiming()
            trackWait()
            // Keep the current recording and manual replay history. A queued
            // overflow track or a late startup scan still belongs to the old
            // model. A reconnect to the same model keeps its supply.
            reserveLoader?.cancel()
            reserveLoader = nil
            priorModelKeys = Set(historyKeys.values).union(recordings.values.map(\.key))
            sessionTracks.removeAll()
            savedAudio.removeAll()
            reserves.removeAll()
            if usesOpeningShelf, wantsFlash, !online {
                loadReserves(recent: recentKeys(engine))
            }
        }
        guard !online else { return }
        let wasStreaming = streaming
        cancelProducer()
        #if SUITING_MAGENTA
        if magenta == nil { replayBeforeStream = false }
        #endif
        // A transient disconnect keeps every buffered Flash song available.
        if changedSource {
            styleTrail = StyleTrail()
            queue.removeAll()
            held.removeAll()
            if !wantsFlash { direction = previewDirection }
            seedReserves()
        } else if lostReprise {
            arrangeLocalSupply()
        }
        if wasStreaming { bridgeFromLive() }
        if !hasOutput && !waiting && wantsFlash,
           let index = reserves.firstIndex(where: fitsCurrent) { playReserve(index, overlap: false) }
        pump()
    }

    private func discardSunoAudio() {
        webSong = nil
        pendingLibrarySong = nil
        requestedReplay?.cancel()
        requestedReplay = nil
        queue.removeAll { $0.piece.sunoID != nil }
        held.removeAll { $0.piece.sunoID != nil }
        // A user-selected, officially saved file has no login dependency.
        recordings = recordings.filter { $0.value.piece.sunoID == nil || (playingFavorites && $0.key == piece.id) }
        recentIssues = recentIssues.filter { !$0.key.hasPrefix("suno:") }
        guard !playingFavorites else { return }
        stopTail()
        guard piece.sunoID != nil else { return }
        replayBeforeStream = false
        output?.delegate = nil
        output?.stop()
        output = nil
        visit = ListeningVisit()
        shouldLogPlay = false
        waiting = true
        repeating = false
        progress = 0
        if !online && !queue.isEmpty { play(queue.removeFirst()) }
        if !online { pump() }
    }

    private func syncProvider() {
        guard started, let engine else { return }
        if online != engine.suno.active {
            // Check both sides before restoreRequest can erase the local
            // one-song edit or expose a previous humming request.
            if engine.suno.active && (direction.isHumming || onceReturn?.direction.isHumming == true) {
                engine.suno.rejectLocalHumming()
                return
            }
            resetReplayRotation()
            departure = nil
            editBuffer.removeAll()
            playingEditBuffer = false
            restoreRequest()
            styleTrail = StyleTrail()
            let wasStreaming = streaming
            cancelProducer()
            replayBeforeStream = false
            online = engine.suno.active
            queue.removeAll()
            held.removeAll()
            if online {
                // Keep a local performance choice out of a new online batch.
                // An explicit edit inside that batch can still shape its lyrics.
                localVocalForm = direction.vocalForm
                direction.vocalForm = .init()
            } else {
                if wantsFlash && borrowedContext { replayEdits() }
                // Replaying a borrowed context can include a request made
                // online. Restore the local count and outro after that replay.
                direction.vocalForm = localVocalForm
                localVocalForm = .init()
                seedReserves()
                if !wantsFlash { direction = previewDirection }
            }
            if wasStreaming { bridgeFromLive() }
        }
        pump()
    }

    func setLive(_ enabled: Bool) {
        guard enabled != live else { return }
        automaticLoop = nil
        live = enabled
        if !enabled { preparingAhead = false }
        #if SUITING_MAGENTA
        if magenta != nil && !online {
            let wasStreaming = streaming
            cancelProducer()
            replayBeforeStream = false
            queue.removeAll()
            held.removeAll()
            if wasStreaming { bridgeFromLive() }
            pump()
            return
        }
        #endif
        if !enabled && !online {
            if wantsFlash { arrangeLocalSupply() }
            else if queue.count > 1 { queue.removeSubrange(1...) }
            // Leaving LIVE can immediately consume a short take that was
            // below the restart threshold. Keep its successor in flight.
            let consumingLast = wantsFlash && waiting && playbackRequested && liveSupply.count == 1
            // Ordinary playback still needs this exact in-flight take.
            // Cancelling here would immediately submit it again in pump().
            let keepReserve = pending != nil && submittedPiece?.direction == direction && needsRegularReserve
            // LIVE may already be preparing the first song after a one-off.
            // Keep that exact successor when there is no usable copy yet.
            let keepSuccessor = wantsFlash && onlyNextTrack && pending != nil && pendingSingle == nil &&
                submittedPiece?.direction == continuationRequest?.direction && continuation(after: liveSupply).isEmpty
            if !previewing && ((ready && !consumingLast && !keepReserve && !keepSuccessor) || recovery != nil) {
                cancelProducer()
            }
        } else if localLive && wantsFlash {
            arrangeLocalSupply()
        } else if waiting && playing && !localLive {
            transition(automatic: true)
        }
        pump()
    }

    private var previewDirection: Direction {
        Direction(piano: direction.piano, feel: direction.feel, sessionOnly: direction.sessionOnly)
    }

    // A broad tag such as "strings" is not enough to infer a violin.
    // Only reuse an exact, standalone instrument from a known local recipe.
    private func namedPlayers(_ parts: [String], matching tags: Set<MusicTrait>) -> [InstrumentPart] {
        var result = [InstrumentPart]()
        for line in parts {
            let name = line.hasPrefix("加入") ? String(line.dropFirst(2)) : line
            guard let part = InstrumentPart(name), tags.contains(part.trait),
                  [.violin, .cello, .viola, .electricGuitar].contains(part),
                  !result.contains(part) else { continue }
            result.append(part)
        }
        return result
    }

    // Only an in-session take has an authoritative recipe. Reconstruct
    // controls from known values, never from the title, lyrics or saved prose.
    // This also keeps a private duet editable without saving its roles.
    private func inheritControls(from source: Piece, into base: inout Direction) {
        let recipe = source.effectiveDirection
        let plan = source.flashPrompt()
        base.targetBPM = plan.bpm
        base.meter = recipe.renderedMeter
        base.keyscale = recipe.renderedKey
        base.targetSeconds = recipe.targetSeconds
        base.fullEnding = recipe.fullEnding
        base.vocalForm = recipe.vocalForm
        base.vocalLanguage = plan.lyrics.isEmpty ? nil : recipe.lyricLanguage
        base.leadLevel = recipe.leadLevel
        base.backingLevel = recipe.backingLevel
        base.pianoTouch = recipe.pianoTouch
        base.intensity = recipe.intensity
        base.suggestedBand = recipe.suggestedBand
        let parts = MusicInstruction.clauses(recipe.request, separatedBy: CharacterSet(charactersIn: "，"))
            .filter { !Direction.isSubject($0) }
        let global = parts.filter { !Direction.hasSections($0) }
        let parsed = MusicTrait.parse(global.joined(separator: "，"))
        var remaining = traits(for: source)
        var cues = [String]()
        preserveBand(of: source, remaining: &remaining, cues: &cues)
        // A deliberately soft kit has a restraint tag. Carry its actual
        // role so a subsequent "louder" replaces that instruction too.
        if let drum = recipe.drumPart, drum != .off {
            cues.append(drum.cue)
            remaining.subtract(drum.traits)
        }
        for part in namedPlayers(global, matching: remaining) {
            cues.append(part.rawValue)
            remaining.remove(part.trait)
        }
        for line in global {
            if MusicTrait.isSolo(line), let solo = ListeningMemory.arrangement(in: Direction(request: line)) {
                cues.append(solo.cue)
                remaining.subtract(solo.traits)
                continue
            }
            for lead in [true, false] {
                guard let name = Direction.roleInstrument(in: line, lead: lead),
                      let part = ListeningMemory.Arrangement.Part(name) else { continue }
                cues.append(part.rawValue + (lead ? "主奏" : "伴奏"))
                remaining.remove(part.trait)
                if !lead && part == .piano && base.backingLevel == nil {
                    // Earlier piano adjustments stored dynamics on the role.
                    switch Direction.PianoBacking.level(in: line) {
                    case .light: base.backingLevel = .soft
                    case .full: base.backingLevel = .firm
                    case .regular: break
                    }
                }
            }
        }
        let sections = parts.compactMap(Direction.SectionCue.init)
        if sections.contains(where: { $0.sung }) {
            // A section singer is not an invitation to sing throughout.
            remaining = remaining.filter { $0.group != "voice" }
            if let voice = Direction.voice(in: parsed.traits) { remaining.insert(voice) }
        }
        let omitted = parsed.excluded.subtracting(parsed.traits).union(parsed.rejectedSingers)
        remaining.subtract(omitted)
        if let other = Direction.fromTraits(remaining), !other.request.isEmpty { cues.append(other.request) }
        cues += omitted.map(\.title).sorted().map { "不要" + $0 }
        for cue in sections {
            // A broad tag cannot identify the replaced part, its role, or
            // which member of the strings family should take its place.
            if let replacement = cue.replacement {
                if !replacement.cancelled { cues.append(replacement.text) }
                continue
            }
            let name = cue.section.name
            let singing = (cue.language?.rawValue ?? "") + (cue.voice?.cue ?? "")
            if !singing.isEmpty { cues.append((cue.exclusive ? "只在" : "") + name + singing) }
            cues += cue.excluded.map(\.rawValue).sorted().map { name + "不要" + $0 }
            cues += cue.rejectedSingers.union(cue.omitted).map(\.title).sorted().map { name + "不要" + $0 }
            for part in MusicTrait.allCases where cue.traits.contains(part) &&
                (part.group == "instrument" || part.group == "piano") {
                cues.append(name + (cue.namedPlayer?.rawValue ?? part.cue))
            }
        }
        base.request = cues.joined(separator: "，")
        base.excluded = recipe.excluded
        base.vocalOpening = recipe.vocalOpening
        base.retainsInstrumental = recipe.retainsInstrumental
    }

    // A lyric reprise is a single private re-performance, never a request
    // to learn the song text. The input must be the actual submitted verse,
    // not something reconstructed from the current title, id or profile.
    private func repriseIssue(_ value: Direction, sheet: Direction.LyricSheet) -> String? {
        guard wantsFlash, !online, engine?.suno.active != true, engine?.selected == .flash,
              server?.supportsLiveSampler == true else { return "请等本地 Flash 连接后再改原词演唱" }
        guard hasOutput, !waiting, piece.id != retiredReference, sheet.sourceID == piece.id,
              sheet == (currentPCM?.lyricSheet ?? recordings[piece.id]?.lyricSheet) else {
            return "原曲已切换，请取消单次调整后重新选歌"
        }
        guard value.lyricSheet == sheet, value.sessionOnly else { return "请重新指定要沿用的原词" }
        guard Direction.voice(in: MusicTrait.fromNote(value.request)) != .instrumental else {
            return "纯音乐不演唱歌词，请只选一种要求"
        }
        guard value.vocalLanguage == sheet.language, !value.excluded.languages.contains(sheet.language),
              !value.retainsInstrumental, value.vocalOpening != .instrumentalIntro,
              !Direction.hasSections(value.request) else { return "保留原词时请保持原语种和演唱段落" }
        let continuous = value.lyricDelivery == .continuous
        if continuous {
            guard value.vocalForm == .init() else {
                return "原词连唱不能同时指定副歌次数或尾奏，请先取消单次调整"
            }
            guard sheet.connectedWords != nil else {
                return "原词连唱需要两句主歌和两句副歌，可以改用「按原词重唱」"
            }
        }
        if value.vocalForm.chorus == .twice, !sheet.words.split(separator: "\n").contains("[Chorus]") {
            return "这首的原词没有副歌，无法把副歌唱两遍"
        }
        // Reapply the current performance choices to the actual submitted
        // words. A later correction must not reuse a previous edit's text.
        let test = Piece(id: 0, direction: value, viaFlash: true).flashPrompt()
        let expected = continuous ? sheet.connectedWords : value.vocalForm.applying(to: sheet.words)
        return test.lyrics == expected ? nil : "保留原词需要人声，请先取消单次调整再换成纯音乐"
    }

    // A free-form instruction may change the story or the words. Do not
    // promise to preserve them while also sending contrary instructions.
    private func lyricEditIssue(_ edit: String) -> String? {
        if edit.isEmpty { return nil }
        let clauses = MusicInstruction.clauses(edit, separatedBy: CharacterSet(charactersIn: "，,。；;！!\n"))
        for clause in clauses {
            let part = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            if part.isEmpty || Direction.VocalForm.parse(part) != nil { continue }
            guard !Direction.isSubject(part), !Direction.hasSections(part),
                  MusicInstruction.memoryCommandStatus(part) == nil,
                  part.range(of: #"歌词|原词|写词|改词|填词|换词|翻译|记忆|学习|(?i:\b(?:lyrics?|translate|rewrite|topic|theme|memory)\b)"#,
                             options: .regularExpression) == nil,
                  Direction.refinesMusic(part) || Direction.relativeTempo(part) ||
                    Direction.LengthEdit(part) != nil || MusicInstruction(part).styleChange != nil else {
                return "保留原词时可改歌手、速度或配器。换词或改主题请取消单次调整"
            }
        }
        return nil
    }

    private func lyricRevision(_ instruction: MusicInstruction, edit: String) -> (value: Direction, issue: String?) {
        guard wantsFlash, !online, engine?.selected == .flash, server?.supportsLiveSampler == true else {
            return (direction, "保留原词需要随听自带的本地 Flash")
        }
        guard instruction.scope != .preference, instruction.mixed == nil, !Direction.resets(edit) else {
            return (direction, "原词只用于下一首，请单独说想改的音乐细节")
        }
        if let issue = lyricEditIssue(edit) { return (direction, issue) }
        let sheet = currentPCM?.lyricSheet ?? recordings[piece.id]?.lyricSheet
        guard hasOutput, !waiting, piece.viaFlash, piece.sunoID == nil, piece.id != retiredReference,
              let sheet, sheet.sourceID == piece.id, var base = similarDirection(piece) else {
            return (direction, "请在播放本次生成的单语人声歌曲时使用「保留歌词」")
        }
        if direction.lyricSheet == sheet {
            base = direction
        } else {
            inheritControls(from: piece, into: &base)
            // A BPM-derived tag is evidence for ranking, not a request to
            // add "bright and buoyant" during a singer-only change.
            base.feel = piece.effectiveDirection.feel
            base.vocalLanguage = sheet.language
            let voice = Direction.voice(in: MusicTrait.fromNote(base.request))
            if voice != .femaleVoice && voice != .maleVoice {
                base = base.adjustFlash(sheet.female ? "女声" : "男声")
            }
            base.sessionOnly = true
            base.lyricSheet = sheet
        }
        // Resolve "another style" against this recording, just as we
        // would for an independent follow-up. Don't send the relative
        // words to a model with no access to our listening history.
        let style = edit.isEmpty ? nil : styleRevision(edit, temporary: true, from: base)
        if let issue = style?.issue { return (direction, issue) }
        var value = style?.value ?? (edit.isEmpty ? base : base.adjustFlash(edit, playingSeconds: playingLength))
        if let choice = instruction.lyricDelivery { value.lyricDelivery = choice }
        return (value, repriseIssue(value, sheet: sheet))
    }

    // Never pull the old song over a pending direction or a one-song edit.
    func referencesAutomaticSinger(_ instruction: MusicInstruction) -> Bool {
        wantsFlash && !online && !pendingChange && !onlyNextTrack && !playingSingle &&
            direction == Direction() && instruction.changesPassageSinger
    }

    // A reference to "this track" means the audible take, even while a
    // different request is queued. Copy only structured musical attributes.
    private func playingReference(_ text: String, temporary: Bool) -> (value: Direction, issue: String?)? {
        let instruction = MusicInstruction(text)
        if let edit = instruction.lyricEdit { return lyricRevision(instruction, edit: edit) }
        if let comment = instruction.mixFeedback {
            if let issue = comment.issue { return (direction, issue) }
            guard wantsFlash, !online else { return (direction, "调整这首的配器需要本地 ACE") }
            // A drum-only reaction can arrive while a change of band
            // is still being rendered. Apply it to that request instead
            // of silently replacing the band with the audible song.
            // A named part to keep still needs the recording as evidence.
            let parts = comment.edits.components(separatedBy: "，")
            let localTake = hasOutput && !waiting && piece.viaFlash && piece.sunoID == nil && piece.id != retiredReference
            let queuedOnly = waiting && !hasOutput && !text.contains("这首") && !text.contains("这一首") &&
                !text.localizedCaseInsensitiveContains("this ")
            if pendingChange, localTake || queuedOnly, comment.keep == nil, instruction.mixed == nil,
               baseBeforeSingle(for: text) == nil, Direction.requestsBand(direction.request),
               parts.contains(where: { Direction.DrumPart.parse($0) != nil }),
               parts.allSatisfy({ Direction.DrumPart.parse($0) != nil || Direction.relativeTempo($0) ||
                   ["男声", "女声", "纯音乐"].contains($0) ||
                   Direction.LengthEdit($0) != nil || $0.range(of: #"^\d{2,3}\s*bpm$"#, options: .regularExpression) != nil }) {
                return nil
            }
        }
        guard wantsFlash, !online, let memory = engine?.memory else { return nil }
        // Automatic playback has no explicit direction. A dynamics comment
        // still belongs to the band we can identify in the audible recording.
        let followsBand = direction.request.isEmpty && !pendingChange && !onlyNextTrack &&
            Direction.changesIntensity(instruction.text) && !Direction.requestsBand(text) &&
            (singleStyle(playingStyles).map { $0 == .rock || $0 == .metal } == true ||
             recordedColor(of: piece, tags: playingStyles) != nil)
        let followsSinger = referencesAutomaticSinger(instruction) && hasOutput && !waiting &&
            !playingFavorites && !playingEditBuffer && !partialPlayback && piece.viaFlash && piece.sunoID == nil &&
            piece.id != retiredReference && piece.id != clearedRecordingID &&
            !traits(for: piece).isDisjoint(with: [.femaleVoice, .maleVoice])
        guard instruction.scope != .preference, instruction.mixed == nil || instruction.mixFeedback != nil,
              let edit = instruction.currentAdjustment ?? (followsBand || followsSinger ? text : nil),
              !Direction.resets(edit) else { return nil }
        guard hasOutput, !waiting, piece.viaFlash, piece.sunoID == nil,
              piece.id != retiredReference, var base = similarDirection(piece) else {
            return (direction, "暂时读不到这首的配器，请直接说想听的变化")
        }
        if piece.hasOriginalRecipe {
            inheritControls(from: piece, into: &base)
        }
        else if let recording = recordings[piece.id] {
            if let bpm = recording.recordedBPM, (1...300).contains(bpm) { base.targetBPM = bpm }
            if let submitted = recording.submission {
                base.meter = submitted.meter
                base.keyscale = submitted.key
                base.targetSeconds = submitted.requestedSeconds ?? submitted.seconds
                base.fullEnding = submitted.fullEnding
                if submitted.language != nil { base.vocalLanguage = submitted.language }
            }
        }
        if followsBand && base.drumPart == .clear && piece.effectiveDirection.drumPart == nil &&
            recordings[piece.id]?.submission?.drumPart != .clear &&
            identity(piece).flatMap({ key in engine?.recent.items.first { $0.key == key }?.drumPart }) != .clear {
            // Hearing a drum kit in an automatic arrangement is not an
            // instruction to promote it over a quieter performance.
            base.request = base.request.components(separatedBy: "，").filter { $0 != MusicTrait.drums.cue }
                .joined(separator: "，")
        }
        if let kept = instruction.mixFeedback?.keep {
            let tags = traits(for: piece)
            let known: Bool
            if let part = InstrumentPart(kept) {
                if part == .piano { known = base.piano == .more || base.piano == .less }
                else if part.trait == .strings || part.trait == .guitar {
                    known = base.request.contains(kept) && !(kept == "吉他" && base.request.contains("电吉他"))
                } else { known = tags.contains(part.trait) }
            } else {
                switch kept {
                case "主奏", "主旋律": known = base.request.contains("主奏") || base.piano == .more
                case "伴奏": known = base.request.contains("伴奏") || base.piano == .less
                case "人声", "vocals", "vocal": known = !tags.isDisjoint(with: [.vocal, .maleVoice, .femaleVoice])
                default: known = tags.contains(.drums) || base.drumPart == .soft
                }
            }
            guard known else { return (direction, "这首没有明确的\(kept)记录，请直接说想要的配器") }
        }
        // A part-level comment can refine a pending one-song exception.
        // Preserve its changed controls, not the unrelated programme
        // underneath it. The edits in this turn are applied last.
        if instruction.mixFeedback != nil, let prior = onceReturn, targetsSingleTrack(text) {
            prior.controls.apply(direction, to: &base)
        }
        if case .offset = Direction.lengthEdits(in: edit).first {
            guard let seconds = playingLength else { return (direction, "暂时没有时长记录，请直接指定秒数") }
            base.targetSeconds = seconds
        }
        if base.targetBPM == nil && Direction.relativeTempo(edit) {
            return (direction, "这首没有速度记录，请直接指定 BPM")
        }
        base.sessionOnly = temporary || !memory.enabled || instruction.scope == .session ||
            piece.direction.sessionOnly || direction.sessionOnly
        let value = edit.isEmpty ? base : memory.refineFlash(edit, from: base, temporary: base.sessionOnly,
                                                              playingSeconds: playingLength).value
        return (value, nil)
    }

    private struct StyleRevision {
        let value: Direction
        var edit: Edit? = nil
        var bpm: Int? = nil
        var back = false
        var issue: String? = nil
    }

    private func singleStyle(_ traits: Set<MusicTrait>) -> MusicTrait? {
        let styles = traits.filter { $0.group == "style" }
        return styles.count == 1 ? styles.first : nil
    }

    private var playingStyles: Set<MusicTrait> {
        guard hasOutput, !waiting, piece.viaFlash, piece.sunoID == nil, piece.id != retiredReference,
              !piece.direction.sessionOnly || direction.sessionOnly else { return [] }
        return traits(for: piece).filter { $0.group == "style" }
    }

    struct RecordingFeedback {
        let rule: MusicInstruction.RecordingRule
        let hint: String
        var issue: String? = nil
        var edit: (text: String, value: Direction, temporary: Bool)?
        var cancelReprise = false
        var canLimitToSession = false
        var scopeLabel: String {
            if rule == .previousQuality { return "只纠正上一首" }
            if edit?.temporary == false { return rule == .remember ? "记住两项" : "记住偏好" }
            if rule == .allow { return "恢复这首" }
            return rule == .remember ? "记住这首" : "仅本次"
        }
    }

    func recordingFeedback(_ text: String, temporary: Bool) -> RecordingFeedback? {
        guard let turn = MusicInstruction.recordingTurn(text) else { return nil }
        let intent = turn.rule
        func unavailable(_ message: String) -> RecordingFeedback {
            RecordingFeedback(rule: intent, hint: message, issue: message)
        }
        if let issue = turn.issue { return unavailable(issue) }
        // A bundled or replayed local WAV can outlive a model connection.
        guard !online, !playingFavorites, piece.viaFlash, piece.sunoID == nil else {
            return unavailable("仅支持正在播放的本地生成录音")
        }
        if intent == .previousQuality {
            guard let prior = previousLocalVisit else {
                return unavailable("没有可纠正的上一首本地录音")
            }
            let hint = prior.key == nil ? "上一段试听的跳过不计入偏好" :
                "本次避开上一首，只纠正那次收听"
            return RecordingFeedback(rule: intent, hint: hint)
        }
        guard hasOutput, !waiting, !partialPlayback, previewing || identity(piece) != nil else {
            return unavailable("请在播放本地音乐时调整这一首")
        }
        let key = identity(piece)
        let canRemember = remembersHistory && !piece.direction.sessionOnly &&
            !direction.sessionOnly && piece.id != retiredReference
        let persistent = canRemember && !turn.privateFeedback && !temporary
        var feedback: RecordingFeedback
        if intent == .allow {
            guard pendingRule != nil || key.map(blockedRecordings.contains) == true else {
                return unavailable("这首歌已经允许自动播放")
            }
            let undoCurrent = key != nil && key == reversibleRuleKey && remembersHistory &&
                !piece.direction.sessionOnly && piece.id != retiredReference && !turn.privateFeedback && !temporary
            if let key, engine?.memory.excludedRecordingKeys.contains(key) == true, !persistent && !undoCurrent {
                return unavailable("请在听歌画像中恢复这首歌")
            }
            feedback = RecordingFeedback(rule: .allow, hint: "允许以后自动播放这首歌")
        } else if intent == .quality {
            feedback = RecordingFeedback(rule: .quality, hint: "本次避开这版，不计入口味偏好")
        } else {
            let save = intent == .remember && persistent
            let hint = save ? "以后不自动播放这首" : "本次不再自动播放这首"
            feedback = RecordingFeedback(rule: save ? .remember : .avoid, hint: (previewing ? "整首生成后，" : "") + hint)
            feedback.canLimitToSession = intent == .remember && canRemember && !turn.privateFeedback
        }
        guard let edit = turn.adjustment else { return feedback }
        if intent == .quality, MusicInstruction.cancelsReprise(edit) {
            if onlyNextTrack && direction.lyricSheet != nil {
                return RecordingFeedback(rule: .quality, hint: "本次避开这版，取消重唱", cancelReprise: true)
            }
            return feedback
        }
        // "Why is there still singing?" is about the audible take. An
        // explicit vocal order already in flight belongs to a different
        // take. Only override that order for an explicit instrumental edit.
        if turn.currentTakeOnly && pendingChange {
            let voice = Direction.voice(in: MusicTrait.parse(MusicTrait.globalClauses(in: direction.request)).traits)
            if direction.vocalLanguage != nil || direction.lyricSheet != nil ||
                (voice != nil && voice != .instrumental) {
                return RecordingFeedback(rule: .quality, hint: "本次避开这版，保留下一首的人声要求")
            }
        }
        // Resolve both halves against the same playing take and old request.
        // Neither half can commit while the other still needs clarification.
        guard wantsFlash else { return unavailable("请先启用本地模型，再一起调整下一首") }
        let privateEdit = temporary || turn.privateAdjustment || !canRemember
        guard MusicInstruction.recordingTurn(edit) == nil,
              MusicInstruction.memoryCommandStatus(edit) == nil else {
            return unavailable("请分开发送单首反馈和记忆指令")
        }
        guard var value = editorRevision(edit, useGenerator: true, temporary: privateEdit, sessionOnly: privateEdit)
        else { return unavailable(revisionIssue(edit) ?? "请再确认下一首的调整") }
        if turn.unexpectedVoice {
            guard direction.lyricSheet == nil, value.lyricSheet == nil else {
                return unavailable("下一首正在保留原词，请先取消这次单曲调整")
            }
            value.instrumentalRepair = piece.id
            value.sessionOnly = true
            if direction == value && pendingChange {
                return unavailable("已在准备新的纯音乐")
            }
        }
        feedback.edit = (edit, value, privateEdit)
        feedback.canLimitToSession = feedback.canLimitToSession ||
            (!turn.privateAdjustment && canRemember && intent != .allow)
        return feedback
    }

    private func applyRecordingFeedback(_ feedback: RecordingFeedback) {
        guard feedback.issue == nil else { return }
        if feedback.rule == .previousQuality {
            guard let prior = previousLocalVisit else { return }
            departure = nil
            if let vote = prior.vote { engine?.memory.correctVisit(vote) }
            if let key = prior.key { exclude(key, remember: false) }
            objectWillChange.send()
            return
        }
        if feedback.rule == .allow {
            pendingRule = nil
            reversibleRuleKey = nil
            if let key = identity(piece) {
                sessionExclusions.remove(key)
                if remembersHistory { engine?.memory.allowRecording(key) }
                refreshRecordingRules()
            }
            return
        }
        // A complaint about one take must not turn into a genre skip or a
        // completion vote while the current audio continues playing.
        visit = ListeningVisit()
        let remember = feedback.rule == .remember
        if previewing, let pcm = currentPCM {
            let keepBan = feedback.rule == .quality && pendingRule?.ticket == pcm.ticket && pendingRule?.remember == true
            pendingRule = (pcm.ticket, remember || keepBan)
        } else if let key = identity(piece) {
            exclude(key, remember: remember)
        }
    }

    private func exclude(_ key: String, remember: Bool, title: String? = nil) {
        if remember, let memory = engine?.memory, memory.enabled {
            sessionExclusions.remove(key)
            let newlyExcluded = !memory.excludedRecordingKeys.contains(key)
            memory.excludeRecording(key: key, title: title ?? piece.title)
            if memory.excludedRecordingKeys.contains(key) {
                if newlyExcluded { reversibleRuleKey = key }
                return
            }
        }
        if !blockedRecordings.contains(key) {
            sessionExclusions.insert(key)
            refreshRecordingRules()
        }
    }

    // The bundled opening isn't in FlashShelf. It may have been filtered
    // by an instrument, arrangement or recording veto during startup.
    // Re-admit it through the normal filters. Only pump may resume playback.
    private func restoreOpening() {
        guard usesOpeningShelf, wantsFlash, !online, waiting, !hasOutput,
              let key = openingKey, !blockedRecordings.contains(key),
              !skipped.contains(key), !localLive || !unavailableKeys.contains(key),
              !consumedLocal.contains(key.hashValue),
              !(queue + reserves).contains(where: { $0.key == key }),
              let opening = bundledOpening(), opening.key == key else { return }
        savedAudio = [opening]
        seedReserves(opening: true)
    }

    private func refreshRecordingRules() {
        let next = sessionExclusions.union(engine?.memory.excludedRecordingKeys ?? [])
        guard next != blockedRecordings else { return }
        let previous = blockedRecordings
        blockedRecordings = next
        if let key = editBuffer.selectedRecent, next.contains(key) { editBuffer.removeAll() }
        if let key = reversibleRuleKey, !next.contains(key) { reversibleRuleKey = nil }
        if let key = identity(piece), next.contains(key) { visit = ListeningVisit() }
        let prior = queue.count + reserves.count
        queue.removeAll { next.contains($0.key) }
        reserves.removeAll { next.contains($0.key) }
        held.removeAll { next.contains($0.key) }
        if !previous.isSubset(of: next) {
            if let key = openingKey, previous.contains(key) { restoreOpening() }
            recoverReserves()
        }
        if editBuffer.allowsRefill {
            // Vetoes can invalidate either slot during an asynchronous read.
            editBuffer.loadingShelf = false
            editBuffer.recovered.removeAll { next.contains($0.key) }
            refillStyleBridges()
        }
        if !editBuffer.history.isEmpty {
            // The previously preferred disk candidate may have become
            // ineligible, or another take may have just been readmitted.
            cancelHistoryPrefetch()
            prepareHistoryBridge()
        }
        if !online && (prior != queue.count + reserves.count || waiting) { pump() }
        objectWillChange.send()
    }

    private func styleRevision(_ text: String, temporary: Bool, from source: Direction? = nil) -> StyleRevision? {
        let instruction = MusicInstruction(text)
        guard instruction.lyricEdit == nil, let change = instruction.styleChange else { return nil }
        let prior = baseBeforeSingle(for: text)
        let direction = source ?? prior?.direction ?? self.direction
        let styleTrail = prior?.trail ?? self.styleTrail
        guard wantsFlash, !online, let memory = engine?.memory else {
            return change.action == .avoidPlaying ? StyleRevision(value: direction, issue: "仅支持正在播放的本地曲风") : nil
        }
        let avoided = change.action == .avoidPlaying ? singleStyle(playingStyles) : nil
        if change.action == .avoidPlaying && avoided == nil {
            return StyleRevision(value: direction, issue: "不确定这首的曲风，请直接说想避开哪种")
        }
        let changes = avoided.map { "不要" + $0.title } ?? change.adjustments
        let privateTurn = temporary || instruction.scope == .session || !memory.enabled || avoided != nil
        let bpm = currentTempo(for: changes, base: direction)
        if change.action == .cancel {
            var value = direction.adjustFlash(changes)
            if privateTurn && value != Direction() && value != direction { value.sessionOnly = true }
            return StyleRevision(value: value, edit: value.sessionOnly ? .temporary(changes) : .local(changes), bpm: bpm)
        }
        if change.action == .again || change.action == .previous {
            guard let current = styleTrail.path.last, singleStyle(MusicTrait.learnable(from: direction.request)) == current.style else {
                return StyleRevision(value: direction, issue: change.action == .again
                    ? "想换曲风？试试说「换个风格」" : "还没有可换回的曲风，请直接指定")
            }
        }
        var base = memory.styleContext(from: direction, adjustments: changes, playingBPM: bpm)
        var chosen: GenreChoice?
        if change.action == .previous {
            guard let prior = styleTrail.path.dropLast().last else {
                return StyleRevision(value: direction, issue: "已是最初的曲风")
            }
            let excluded = MusicTrait.parse(MusicTrait.globalClauses(in: base.request)).excluded
            guard !excluded.contains(prior.style), !memory.excludedTraits.contains(prior.style) else {
                return StyleRevision(value: direction, issue: prior.style.title + "已被排除，请指定其他曲风")
            }
            chosen = prior
        } else if change.action == .choose || change.action == .again ||
                    (avoided != nil && singleStyle(MusicTrait.learnable(from: base.request)) == nil) {
            var avoid = MusicTrait.learnable(from: direction.request)
            avoid.formUnion(MusicTrait.learnable(from: changes))
            avoid.formUnion(playingStyles)
            if !avoid.contains(where: { $0.group == "style" }) {
                avoid.formUnion(MusicTrait.learnable(from: base.request))
            }
            guard let style = memory.differentStyle(for: base, avoiding: avoid, recent: styleTrail.recent) else {
                return StyleRevision(value: direction, issue: "没有合适的其他曲风，请直接说想听哪一种")
            }
            chosen = GenreChoice(style)
        }
        if let chosen { base = chosen.applying(to: base) }
        base.sessionOnly = base.sessionOnly || privateTurn
        return StyleRevision(value: base, edit: .style(chosen, adjustments: changes, temporary: base.sessionOnly),
                             bpm: bpm, back: change.action == .previous)
    }

    private func singleTrackIssue(_ text: String) -> String? {
        if let reason = MusicInstruction.clarification(text) { return reason }
        if MusicInstruction.cancelsReprise(text) {
            return onlyNextTrack && direction.lyricSheet != nil ? nil : "目前没有待取消的重唱"
        }
        if MusicInstruction.cancelsSingleTrack(text) {
            return onlyNextTrack ? nil : "没有待取消的单次调整"
        }
        guard let edit = MusicInstruction.singleTrack(text) else { return nil }
        guard wantsFlash, !online, engine?.suno.active != true else { return "只改下一首需要本地 ACE" }
        guard !edit.isEmpty, !Direction.resets(edit), !MusicInstruction.cancelsSingleTrack(edit) else {
            return "请单独说下一首要怎么改"
        }
        return nil
    }

    func targetsSingleTrack(_ text: String) -> Bool {
        if MusicInstruction.cancelsReprise(text) { return false }
        if MusicInstruction.singleTrack(text) != nil { return true }
        let instruction = MusicInstruction(text)
        if instruction.lyricEdit != nil { return true }
        guard onlyNextTrack, !MusicInstruction.cancelsSingleTrack(text) else { return false }
        guard instruction.scope != .preference, instruction.mixed == nil, !Direction.resets(instruction.text) else { return false }
        return !instruction.specifiesSession
    }

    // A broader replacement ("tonight", "remember…") must be previewed
    // and committed against the same base, without the one-song overrides.
    private func baseBeforeSingle(for text: String) -> ReturnContext? {
        onlyNextTrack && !targetsSingleTrack(text) ? onceReturn : nil
    }

    func revisionIssue(_ text: String) -> String? {
        if let feedback = recordingFeedback(text, temporary: false) { return feedback.issue }
        if let issue = singleTrackIssue(text) { return issue }
        let parsed = MusicInstruction(text)
        let performance = parsed.mixed.map { MusicInstruction($0.temporary) } ?? parsed
        if performance.bandChoice, let memory = engine?.memory,
           performance.bandSelection(from: baseBeforeSingle(for: text)?.direction ?? direction,
                                     preferred: memory.declaredTraits, excluding: memory.excludedTraits) == nil {
            return "摇滚和重金属都已排除，请明确指定这次想听哪一种"
        }
        if let issue = performance.singingIssue { return issue }
        if performance.singing == .humming {
            if !wantsFlash || online || engine?.suno.active == true { return "无词哼唱仅可在本地 ACE 试用" }
            let prior = baseBeforeSingle(for: text)?.direction ?? direction
            if direction.lyricSheet != nil { return "正在保留原词，请先取消重唱再改为哼唱" }
            if Direction.hasSections(performance.singingDetails) || Direction.hasSections(prior.request) ||
                prior.vocalOpening == .instrumentalIntro ||
                prior.vocalForm != .init() {
                return "暂时只能整首哼唱，请先清除分段、前奏或副歌设置"
            }
        }
        if let message = lengthIssue(text) { return message }
        let edits = Direction.controlEdits(in: text)
        if !edits.isEmpty {
            var controls = direction.ace
            for edit in edits {
                if case .invalid(let reason) = edit { return reason }
                if case .quickRender(.some) = edit, controls.sampler != nil || controls.steps != nil {
                    return "已指定采样器或步数，请先恢复默认采样器和步数"
                }
                controls.apply(edit)
            }
            if controls != ACEControls() && (!wantsFlash || online) { return "生成参数需要本地 ACE 模型" }
            if controls.needsFlash && (server?.supportsLiveSampler != true || engine?.selected != .flash) {
                return "这些参数需要随听自带的 ACE Music V1 Flash"
            }
        }
        if let sheet = direction.lyricSheet, targetsSingleTrack(text), MusicInstruction(text).lyricEdit == nil {
            if let issue = lyricEditIssue(MusicInstruction(text).text) { return issue }
            return repriseIssue(flashRevision(text), sheet: sheet)
        }
        if let style = styleRevision(text, temporary: false) {
            return style.issue
        }
        if wantsFlash && !online && Direction.holdsTempo(MusicInstruction(text).text) {
            let base = baseBeforeSingle(for: text)?.direction ?? direction
            if base.targetBPM == nil, currentTempo(for: text, base: base) == nil,
               Direction().adjustFlash(text).targetBPM == nil {
                return "暂时读不到原速度，请直接指定 BPM"
            }
        }
        return playingReference(text, temporary: false)?.issue
    }

    // Use the actual WAV length, including for a restored recording. While
    // playing an unmastered preview only the submitted estimate is known.
    private var audioDuration: Double? {
        guard hasOutput, !waiting, !streaming,
              let seconds = currentPCM?.duration ?? output?.duration, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private var playingLength: Int? { audioDuration.map { Int($0.rounded()) } }

    // A duration edit follows the listener's target. Only a reference to
    // the audible take ("like this one") uses the measured WAV instead.
    private func lengthBase(_ input: Direction) -> Int? {
        if let explicit = input.targetSeconds { return explicit }
        guard wantsFlash, !online, input.request.isEmpty, !input.sessionOnly,
              input.automaticDuration else { return playingLength }
        return engine?.memory.declaredSettings.seconds ?? playingLength
    }

    var progressDescription: String {
        if buffering { return "LIVE 缓冲" }
        let percent = "\(Int(progress * 100))%"
        guard let seconds = audioDuration else { return percent }
        func clock(_ interval: Double) -> String {
            let n = Int(interval.rounded())
            return String(format: "%d:%02d", n / 60, n % 60)
        }
        let prefix = previewing ? "预计 " : partialPlayback ? "已收到 " : ""
        var value = "\(clock(seconds * progress)) / \(prefix)\(clock(seconds)) · \(percent)"
        if !previewing, let requested = piece.effectiveDirection.targetSeconds,
           abs(Double(requested) - seconds) >= 1 {
            value += " · 目标 \(clock(Double(requested)))"
        }
        return value
    }

    private func lengthIssue(_ text: String) -> String? {
        if Direction.hasTimedOutro(in: text) {
            return "暂时不能单独设定尾奏秒数，可以说『唱完留给乐器』"
        }
        let edits = Direction.lengthEdits(in: text)
        guard !edits.isEmpty else { return nil }
        let instruction = MusicInstruction(text)
        let reference = Direction.currentEdit(instruction.text) != nil
        var target = reference ? playingLength : lengthBase(baseBeforeSingle(for: text)?.direction ?? direction)
        if instruction.lyricEdit != nil, direction.lyricSheet == nil {
            target = piece.effectiveDirection.targetSeconds ?? playingLength
        }
        for edit in edits {
            switch edit {
            case .invalid: return "时长范围是 10 秒到 10 分钟，分秒请写成 1:30"
            case .offset(let delta):
                guard let current = target ?? playingLength else { return "请先指定时长，例如 1:30" }
                guard (10...600).contains(current + delta) else { return "调整后的时长需在 10 秒到 10 分钟之间" }
                target = current + delta
            case .set(let seconds): target = seconds
            case .avoid(let seconds): if seconds == target { target = nil }
            case .automatic: target = nil
            case .fullEnding, .cancelled: break
            }
        }
        return nil
    }

    // Both dictated and typed edits use this same interpretation. A generated
    // take knows its actual plan. A legacy cache ID is not a tempo measurement.
    private var bandBeingEdited: Piece? {
        guard pendingChange, wantsFlash, !online,
              direction.intensity != nil || Direction.requestsBand(direction.request) else { return nil }
        if let next = nextLocal(from: liveSupply), next.piece.direction == direction { return next.piece }
        if let submittedPiece, submittedPiece.direction == direction { return submittedPiece }
        return nil
    }

    private func currentTempo(for text: String, base: Direction? = nil) -> Int? {
        let direction = base ?? self.direction
        guard piece.viaFlash, piece.sunoID == nil else { return nil }
        let normalized = MusicInstruction(text).text
        if Direction.correctsTempo(normalized), hasOutput, !waiting {
            if let bpm = recordings[piece.id]?.recordedBPM, (1...300).contains(bpm) { return bpm }
            if piece.hasOriginalRecipe { return piece.flashPrompt().bpm }
        }
        guard direction.targetBPM == nil else { return nil }
        let holding = Direction.holdsTempo(normalized)
        let shaping = Direction.changesIntensity(normalized) &&
            (direction.intensity != nil || Direction.requestsBand(direction.request))
        guard (direction.feel == nil || holding || shaping),
              holding || shaping || Direction.relativeTempo(text) else { return nil }
        // While a band change is queued, refine the new song at its own
        // BPM instead of starting from the preceding ballad or a default.
        if direction == self.direction, let selected = bandBeingEdited, selected.id < 900_000_000 {
            return selected.flashPrompt().bpm
        }
        guard piece.direction == direction, hasOutput, !waiting else { return nil }
        if let bpm = recordings[piece.id]?.recordedBPM, (1...300).contains(bpm) { return bpm }
        return piece.hasOriginalRecipe ? piece.flashPrompt().bpm : nil
    }

    private func flashEdit(_ text: String, temporary: Bool) -> (value: Direction, borrowed: Bool, playingBPM: Int?, lengthAnchor: Int?) {
        let direction = baseBeforeSingle(for: text)?.direction ?? self.direction
        guard wantsFlash, !online, let memory = engine?.memory else {
            return (direction.adjustFlash(text), false, nil, nil)
        }
        let lengths = Direction.lengthEdits(in: text)
        var anchor: Int?
        if let offset = lengths.firstIndex(where: { if case .offset = $0 { return true }; return false }) {
            let prior = lengths[..<offset]
            let base = lengthBase(direction)
            let cancelled = prior.contains(.automatic) || base.map { prior.contains(.avoid($0)) } == true
            anchor = cancelled ? playingLength : base
        }
        let result = memory.refineFlash(text, from: direction, temporary: temporary,
                                        playingBPM: currentTempo(for: text, base: direction), playingSeconds: anchor)
        return (compatibleRecipe(result.value), result.borrowed, result.tempoAnchor, anchor)
    }

    func flashRevision(_ text: String, temporary: Bool = false) -> Direction {
        if let feedback = recordingFeedback(text, temporary: temporary) { return feedback.edit?.value ?? direction }
        if MusicInstruction.cancelsReprise(text) {
            return direction.lyricSheet == nil ? direction : onceReturn?.direction ?? direction
        }
        if MusicInstruction.cancelsSingleTrack(text) { return onceReturn?.direction ?? direction }
        if singleTrackIssue(text) != nil { return direction }
        return styleRevision(text, temporary: temporary)?.value ??
            playingReference(text, temporary: temporary)?.value ?? flashEdit(text, temporary: temporary).value
    }

    // The editor can manage memory even when the offline sketch cannot
    // render the words. A memory command never becomes a music request.
    func editorRevision(_ text: String, useGenerator: Bool, temporary: Bool, sessionOnly: Bool) -> Direction? {
        if MusicInstruction.memoryCommandStatus(text) != nil { return direction }
        if let feedback = recordingFeedback(text, temporary: temporary) {
            return feedback.issue == nil ? (feedback.edit?.value ?? direction) : nil
        }
        if MusicInstruction.cancelsSingleTrack(text) { return onceReturn?.direction }
        if MusicInstruction.cancelsReprise(text) { return direction.lyricSheet == nil ? nil : onceReturn?.direction }
        guard singleTrackIssue(text) == nil else { return nil }
        if revisionIssue(text) != nil { return nil }
        if useGenerator, let style = styleRevision(text, temporary: temporary || sessionOnly) {
            return style.edit == nil ? nil : style.value
        }
        let instruction = MusicInstruction(text)
        guard !instruction.text.isEmpty || instruction.mixFeedback?.keep != nil else { return nil }
        guard var result = useGenerator ? flashRevision(text, temporary: temporary) : direction.applying(text)
        else { return nil }
        // "Only the next track" and "tonight" can preview the very same
        // mix. A scope change still changes what follows that recording.
        if result == direction, Direction.onlyRoleEdits(instruction.text),
           baseBeforeSingle(for: text) == nil { return nil }
        if result != Direction(), temporary || sessionOnly { result.sessionOnly = true }
        return result
    }

    // Called only after an edit has been accepted. Repeated editor previews
    // and cancelling the editor never move the cursor or change the queue.
    private func confirmStyle(_ revision: StyleRevision?, note: String?, next: Direction) {
        guard wantsFlash, !online, let note, next != Direction() else {
            styleTrail = StyleTrail()
            return
        }
        let instruction = MusicInstruction(note)
        if Direction.resets(instruction.text) || Direction.currentEdit(instruction.text) != nil ||
            (direction.sessionOnly && (!next.sessionOnly || instruction.mixed != nil)) {
            styleTrail = StyleTrail()
            return
        }
        guard let nextStyle = singleStyle(MusicTrait.learnable(from: next.request)) else {
            styleTrail = StyleTrail()
            return
        }
        let relative: Bool
        if case .style = revision?.edit { relative = true }
        else { relative = false }
        guard relative || MusicTrait.learnable(from: instruction.text).contains(nextStyle) else {
            if styleTrail.path.last?.style != nextStyle { styleTrail = StyleTrail() }
            return
        }
        let source = singleStyle(MusicTrait.learnable(from: direction.request)) ?? singleStyle(playingStyles)
        styleTrail.confirm(GenreChoice(nextStyle, in: next.request),
                           from: source.map { GenreChoice($0, in: direction.request) },
                           back: revision?.back == true, exploring: relative)
    }

    func update(_ requested: Direction, note: String? = nil, temporary: Bool = false) {
        if let note, let feedback = recordingFeedback(note, temporary: temporary) {
            guard feedback.issue == nil else { return }
            applyRecordingFeedback(feedback)
            if feedback.cancelReprise { cancelSingleTrack() }
            if let edit = feedback.edit {
                update(edit.value, note: edit.text, temporary: edit.temporary)
            }
            return
        }
        // memoryChanged owns the same invalidation as the profile controls.
        // Discarding the entire edit log here would make a second "forget"
        // leave the removed preference in the next song.
        if let note, MusicInstruction.memoryCommandStatus(note) != nil {
            _ = engine?.memory.addNote(note)
            return
        }
        if let note, MusicInstruction.cancelsReprise(note) {
            if direction.lyricSheet != nil { cancelSingleTrack() }
            return
        }
        if let note, MusicInstruction.cancelsSingleTrack(note) {
            cancelSingleTrack()
            return
        }
        if let note, singleTrackIssue(note) != nil { return }
        if let note, lengthIssue(note) != nil { return }
        if requested.isHumming {
            guard wantsFlash, !online, engine?.suno.active != true else { return }
            if let note, revisionIssue(note) != nil { return }
        }
        if let note, !Direction.controlEdits(in: note).isEmpty, revisionIssue(note) != nil { return }
        let single = note.map(targetsSingleTrack) == true
        let wasSingle = onlyNextTrack
        let oldContinuation = continuationRequest?.direction
        let wideningSingle = wasSingle && !single
        var newValue = requested
        var borrowed = false
        var playingBPM: Int?
        var lengthAnchor: Int?
        let style = note.flatMap { styleRevision($0, temporary: temporary || requested.sessionOnly) }
        let reference = note.flatMap { playingReference($0, temporary: temporary) }
        if let sheet = requested.lyricSheet {
            guard single, let note, revisionIssue(note) == nil,
                  repriseIssue(requested, sheet: sheet) == nil else { return }
        }
        if let style, style.edit == nil || (style.value == direction && !wideningSingle) { return }
        if reference?.issue != nil { return }
        if single && !onlyNextTrack {
            onceReturn = ReturnContext(direction: direction, notes: sessionNotes, borrowed: borrowedContext,
                                       follow: followDirection, followsPlaying: followsPlayingTake, trail: styleTrail,
                                       stock: stockSelection, constraints: requestPreferences)
        } else if !single && note != nil {
            restoreRequest()
        } else if !single {
            onceReturn = nil
        }
        let previousStock = note != nil && !single ? captureEditBuffer() : EditBuffer()
        if let style {
            guard let edit = style.edit else { return }
            newValue = style.value
            borrowedContext = true
            sessionNotes.append(EditStep(edit, style.bpm))
        } else if let reference {
            newValue = reference.value
        } else if let note, wantsFlash, !online {
            let edit = flashEdit(note, temporary: temporary)
            playingBPM = edit.playingBPM
            lengthAnchor = edit.lengthAnchor
            if edit.borrowed {
                newValue = edit.value
                newValue.instrumentalRepair = requested.instrumentalRepair
                borrowed = true
            }
        }
        if onlyNextTrack {
            newValue.sessionOnly = true
            if let note {
                onceReturn?.controls.include(note)
                if MusicInstruction.singleTrack(note) != nil {
                    scheduleReturn(MusicInstruction(note).afterSingle)
                }
            }
        }
        if newValue == Direction() || reference != nil {
            if let note, reference != nil, !temporary, remembersHistory {
                let instruction = MusicInstruction(note)
                if instruction.mixFeedback != nil, let split = instruction.mixed,
                   engine?.memory.addNote(split.preference) != nil { refreshPreferences() }
            }
            // Replace all pending turns in one operation, without saving a
            // reference as a new preference or starting an intermediate take.
            sessionNotes.removeAll()
            followsPlayingTake = reference != nil && newValue != Direction()
            followDirection = followsPlayingTake ? newValue : nil
            borrowedContext = false
        } else if let note, style == nil {
            let instruction = MusicInstruction(note)
            let split = temporary || engine?.memory.enabled != true ? nil : instruction.mixed
            if direction.sessionOnly && (!newValue.sessionOnly || split != nil) || Direction.resets(instruction.text) {
                sessionNotes.removeAll()
                followDirection = nil
                followsPlayingTake = false
                borrowedContext = false
            }
            borrowedContext = borrowedContext || borrowed
            if let split, let id = engine?.memory.addNote(split.preference) {
                newValue.sessionOnly = true
                sessionNotes.append(EditStep(.saved(id), nil))
                sessionNotes.append(EditStep(.temporary(split.temporary), playingBPM, lengthAnchor))
                refreshPreferences()
            } else if temporary || newValue.sessionOnly || instruction.scope == .session || engine?.memory.enabled == false {
                newValue.sessionOnly = true
                sessionNotes.append(EditStep(.temporary(note), playingBPM, lengthAnchor))
            } else if instruction.scope == .automatic &&
                (Direction.onlyRoleEdits(instruction.text) || direction.appliesNamedMix(instruction.text) ||
                    (borrowed && newValue.appliesNamedMix(instruction.text))) {
                if newValue != direction { sessionNotes.append(EditStep(.local(note), playingBPM, lengthAnchor)) }
            } else if let id = engine?.memory.addNote(note) {
                sessionNotes.append(EditStep(.saved(id), playingBPM, lengthAnchor))
                refreshPreferences()
            } else if borrowedContext {
                // A swap has meaning only in context. It is not a standalone
                // preference and must never be persisted as one.
                sessionNotes.append(EditStep(.local(note), playingBPM, lengthAnchor))
            }
        }
        if sessionNotes.count > 80 { sessionNotes.removeFirst(sessionNotes.count - 80) }
        newValue = compatibleRecipe(newValue)
        // A new instruction may leave the same normalized recipe. It still
        // supersedes the previous choice of a particular recording.
        if editBuffer.selectedRecent != nil { editBuffer.removeAll() }
        guard newValue != direction || wasSingle != onlyNextTrack else {
            // The caller may have changed only what comes *after* the
            // single. Keep its in-flight producer or completed take.
            if onlyNextTrack, oldContinuation != continuationRequest?.direction {
                objectWillChange.send()
                if pendingSingle == nil { rebuildQueue(steering: true) }
            }
            return
        }
        let previousBand: Piece?
        if let note, newValue.intensity != direction.intensity || Direction.holdsTempo(MusicInstruction(note).text) || Direction.relativeTempo(note),
           let candidate = bandBeingEdited, candidate.id < 900_000_000,
           MusicTrait.band(in: MusicTrait.learnable(from: newValue.request)) ==
            MusicTrait.band(in: MusicTrait.learnable(from: direction.request)) {
            previousBand = candidate
        } else { previousBand = nil }
        playingSingle = false
        confirmStyle(style, note: note, next: newValue)
        if newValue.ace.seed != direction.ace.seed { startingSeedID = serial }
        direction = newValue
        if let previousBand {
            revisedBand = (serial, previousBand.bandVariation ?? previousBand.id)
        }
        let canBridge = note != nil && !single && newValue.instrumentalRepair == nil && newValue.singing == nil
        resetEditBuffer(canBridge ? previousStock : EditBuffer(), allowShelf: canBridge)
        // Mark only a committed change on the current visit. A preview,
        // an abandoned draft or a later automatic restoration is not one.
        visit.advancingToEdit = onlyNextTrack || pendingChange
        #if SUITING_MAGENTA
        if let stream {
            // Keep the decoder history and all already-scheduled audio intact.
            stream.steer(candidate)
            return
        }
        #endif
        rebuildQueue(steering: true, wideningSingle: wideningSingle)
        refillStyleBridges()
        prepareHistoryBridge()
    }

    private func resetEditBuffer(_ previousStock: EditBuffer, allowShelf: Bool) {
        // A literal next-song request, a reset, a solo or an explicit
        // exclusion cannot be safely filled by a different arrangement.
        let strict = direction == Direction() || direction.excluded != .init() ||
            direction.simpleVoiceChoice != nil || direction.request.components(separatedBy: "，").contains(where: MusicTrait.isSolo)
        cancelHistoryPrefetch()
        shelfBridgeLoader?.cancel()
        var buffer = pendingChange && !onlyNextTrack ? previousStock : EditBuffer()
        buffer.selectedRecent = nil
        if strict {
            buffer.parkedHistory.formUnion(buffer.history)
            buffer.history.removeAll()
            buffer.unheard.removeAll()
        }
        buffer.recovered.removeAll()
        buffer.loadingShelf = false
        buffer.allowsRefill = allowShelf && !strict && pendingChange && !onlyNextTrack &&
            ((Direction.requestsBand(direction.request) && Piece.verifiableBandEdit(direction)) ||
             Self.simpleGenre(direction) != nil)
        if buffer.allowsRefill && Direction.requestsBand(direction.request) {
            buffer.history.formUnion(buffer.parkedHistory)
            buffer.bandOnly.formUnion(buffer.parkedHistory)
            buffer.parkedHistory.removeAll()
        }
        editBuffer = buffer
        if !editBuffer.isEmpty { refreshEditVeto() }
    }

    private func refreshEditVeto() {
        let notes = sessionNotes.compactMap { step -> String? in
            switch step.edit {
            case .temporary(let text), .local(let text): return text
            case .saved(let id): return engine?.memory.notes.first { $0.id == id }?.text
            case .style(_, let adjustments, _): return adjustments
            }
        }
        editVeto = EditVeto(direction, notes: notes)
    }

    private var hasSessionVeto: Bool {
        guard let memory = engine?.memory else { return false }
        let vetoes = Set(memory.notes.filter { !$0.excluded.isEmpty || !$0.excludedColors.isEmpty }.map(\.id))
        return !vetoes.isEmpty && sessionNotes.contains {
            if case .saved(let id) = $0.edit { return vetoes.contains(id) }
            return false
        }
    }

    // Removing a standing ban must also release that clause from the active
    // edit, without forcing the singer or discarding a later temporary edit.
    private func replayText(_ note: ListeningMemory.Note) -> String {
        guard !note.excluded.isEmpty || !note.excludedColors.isEmpty, let memory = engine?.memory else { return note.text }
        let newer = memory.notes.prefix { $0.id != note.id }
        let released = Set(newer.flatMap(\.permitted))
        let variants = Set(newer.compactMap(\.permittedColor))
        guard !released.isDisjoint(with: note.excluded) || !variants.isDisjoint(with: note.excludedColors) else { return note.text }
        return MusicInstruction(note.text).text.components(separatedBy: CharacterSet(charactersIn: "，,；;。！!\n"))
            .flatMap { clause -> [String] in
                if let color = Piece.BandColor.veto(clause), variants.contains(color) { return [] }
                let parsed = MusicTrait.parse(clause)
                let bans = parsed.excluded.union(parsed.rejectedSingers)
                guard !bans.isDisjoint(with: released), !Direction.hasSections(clause),
                      !Direction.isSubject(clause) else { return [clause] }
                let retained = MusicTrait.allCases.filter(parsed.traits.contains).map(\.cue)
                return retained + bans.subtracting(released).map(\.title).sorted().map { "不要" + $0 }
            }.joined(separator: "，")
    }

    private func replayEdits() {
        direction = compatibleRecipe(resolvedEdits(sessionNotes, from: followDirection))
    }

    private func resolvedEdits(_ edits: [EditStep], from base: Direction?) -> Direction {
        var value = base ?? Direction()
        for step in edits {
            let remaining = step.edit, playingBPM = step.playingBPM
            let text: String
            let temporary: Bool
            switch remaining {
            case .style(let genre, let changes, let privateTurn):
                guard let memory = engine?.memory else { continue }
                value = memory.styleContext(from: value, adjustments: changes, playingBPM: playingBPM)
                if let genre, !memory.excludedTraits.contains(genre.style) { value = genre.applying(to: value) }
                if privateTurn, value != Direction() { value.sessionOnly = true }
                continue
            case .saved(let key):
                guard let original = engine?.memory.notes.first(where: { $0.id == key }) else { continue }
                text = replayText(original)
                if text.isEmpty { continue }
                temporary = false
            case .temporary(let original):
                text = original
                temporary = true
            case .local(let original):
                text = original
                temporary = false
            }
            if wantsFlash, !online, let memory = engine?.memory {
                value = memory.refineFlash(text, from: value, temporary: temporary,
                                           playingBPM: playingBPM, playingSeconds: step.lengthAnchor).value
            } else {
                value = online ? value.adjustFlash(text) : value.applying(text) ?? value
            }
            if temporary, value != Direction() { value.sessionOnly = true }
        }
        return value
    }

    private func resetForPrivacyChange() {
        nextFavoriteCheck = nil
        detachedRecent.removeAll()
        if finishingLike != nil || pendingLike || !unsavedFavorites.isEmpty { favoriteMessage("待保存的收藏已取消") }
        if !unsavedFavorites.isEmpty {
            unsavedFavorites.removeAll()
            favoriteIssue = nil
        }
        finishingLike = nil
        departure = nil
        localVocalForm = .init()
        pendingRule = nil
        reversibleRuleKey = nil
        styleTrail = StyleTrail()
        retiredReference = piece.id
        if followsPlayingTake {
            followsPlayingTake = false
            followDirection = nil
            // Rebuild only subsequent edits, dropping the inherited recipe.
            borrowedContext = true
        }
        cancelHistoryWrites()
        shouldLogPlay = false
        recentIssues = recentIssues.mapValues { _ in .outsideWindow }
        // A partial song can keep playing, but may not restore personalized
        // metadata after a pause, deletion, or reset.
        currentPCM?.keepHistory = false
        pendingLike = false
        // Never interpret a partial play across a privacy boundary.
        visit = ListeningVisit()
        #if SUITING_MAGENTA
        if streaming {
            // Never persist a partial recording across a privacy boundary.
            streamPCM.removeAll()
            streaming = false
        }
        #endif
        // Never submit another billable request as a side effect of a privacy control.
        if online { engine?.suno.stop() }
        // A delayed cache scan or a take kept for an earlier edit must not
        // bring a forgotten instruction back into the active queue.
        reserveLoader?.cancel()
        reserveLoader = nil
        savedAudio.removeAll()
        // Even a default recording can carry old catalog tags and ranking.
        // Rebuild from the neutral file list instead of keeping that order.
        reserves.removeAll()
    }

    private func refreshBandLearning(_ change: ListeningMemory.BandCorrection, inPump: Bool = false) {
        guard started, wantsFlash, !online, let engine, !engine.suno.active, engine.memory.enabled else { return }
        defer { objectWillChange.send() }
        if (admittedPreview != nil && incomingPCM === admittedPreview) || joinedMaster != nil {
            deferredBandCorrections.insert(change)
            return
        }

        // Relative edits borrow a concrete arrangement. Replay with their
        // original anchors, including the direction behind a one-song edit.
        let previous = direction
        let returning = continuationRequest?.direction
        if borrowedContext {
            let updated = compatibleRecipe(resolvedEdits(sessionNotes, from: followDirection))
            if change.affects(direction, updated) { direction = updated }
        }
        if var prior = onceReturn, prior.borrowed {
            let updated = compatibleRecipe(resolvedEdits(prior.notes, from: prior.follow))
            if change.affects(prior.direction, updated) {
                prior.direction = updated
                prior.stock = requestedStock(for: updated, borrowed: prior.borrowed,
                                             followsPlaying: prior.followsPlaying, last: prior.notes.last)
                prior.constraints = constraints(for: updated)
                onceReturn = prior
            }
        }
        if let after = plannedAfterSingle { scheduleReturn(after) }
        let edited = previous != direction || returning != continuationRequest?.direction
        if edited {
            arrangeLocalSupply()
            if previous != direction && editBuffer.allowsRefill {
                resetEditBuffer(editBuffer, allowShelf: true)
            }
        }

        // The generator can be ahead of playback. Compare its exact slot,
        // not the next cursor, and never retag a WAV or stop audible PCM.
        var replace = false
        if !previewing, let item = submittedPiece, let index = submittedIndex {
            let target = pendingSingle == nil ? continuationRequest?.direction ?? direction : direction
            if item.direction != target {
                replace = edited
            } else if !target.sessionOnly && (target.request.isEmpty || engine.memory.adaptsAroundVoice(target)) {
                let next = makeCandidate(index: index, for: target)
                replace = change.affects(item.effectiveDirection, next.effectiveDirection)
            }
        }
        if replace {
            let topUp = preparingAhead
            cancelProducer()
            if topUp {
                preparingAhead = true
                extraBudget = min(Self.preparationLimit, extraBudget + 1)
            }
        }
        if !inPump && (edited || replace) { pump() }
        if edited { refillStyleBridges() }
    }

    private func memoryChanged(_ event: ListeningMemory.Change) {
        cancelReplayRead()
        defer { prepareReplay() }
        switch event {
        case .bandLearning(let change):
            refreshBandLearning(change)
            return
        case .languageLearning, .tempoLearning:
            // A soft tie-breaker doesn't change eligibility or the cursor.
            objectWillChange.send()
            return
        case .recordingRules:
            refreshRecordingRules()
            return
        default: break
        }
        // Corrections keep compatible stock and the existing replay count.
        // Privacy changes always drop both stock and prefetches.
        if case .correction = event {
            if editBuffer.selectedRecent != nil { editBuffer.removeAll() }
            cancelHistoryPrefetch()
        } else {
            editBuffer.removeAll()
            playingEditBuffer = false
        }
        // A privacy change must operate on the saved edits themselves.
        // Never resurrect a forgotten preference at a later handoff.
        switch event {
        case .forget, .enabled, .clear: restoreRequest()
        case .correction, .recordingRules, .languageLearning, .tempoLearning, .bandLearning: break
        }
        switch event {
        case .recordingRules, .languageLearning, .tempoLearning, .bandLearning: return
        case .correction:
            // Keep likes, visits, current audio and the prepared recordings.
            // nextLocal scores them again at the boundary. Complete pairs
            // explicitly marked as wrong are also removed from automatic
            // stock, while the current song and manual replay remain intact.
            guard !online, engine?.memory.enabled == true else { return }
            styleTrail = StyleTrail()
            resetRotation()
            let previous = direction
            let returning = continuationRequest?.direction
            let release = hasSessionVeto
            if (borrowedContext || release) && wantsFlash { replayEdits() }
            refreshPreferences()
            // A profile correction is not a cancellation. Re-evaluate the
            // one-song request and its return independently. Don't restore
            // stale constraints or replace a compatible take already queued.
            if var prior = onceReturn {
                if prior.borrowed || release {
                    prior.direction = resolvedEdits(prior.notes, from: prior.follow)
                }
                prior.stock = requestedStock(for: prior.direction, borrowed: prior.borrowed,
                                             followsPlaying: prior.followsPlaying, last: prior.notes.last)
                prior.constraints = constraints(for: prior.direction)
                onceReturn = prior
            }
            if previous != direction && (!editBuffer.isEmpty || editBuffer.allowsRefill) {
                resetEditBuffer(editBuffer, allowShelf: editBuffer.allowsRefill)
            }
            if let after = plannedAfterSingle { scheduleReturn(after) }
            if previous != direction || returning != continuationRequest?.direction { rebuildQueue(steering: true) }
            else { arrangeLocalSupply(); pump() }
            refillStyleBridges()
            prepareHistoryBridge()
            objectWillChange.send()
            return
        case .clear:
            sessionExclusions.removeAll()
            resetForPrivacyChange()
            // A LIVE skip can detach the exhausted player while the current
            // recording is still accessible from Favorites.
            clearedRecordingID = hasOutput || recordings[piece.id] != nil ? piece.id : nil
            favorites = favorites.map(\.withoutRecipe)
            direction = Direction()
            followDirection = nil
            sessionNotes.removeAll()
            borrowedContext = false
            clearHistory()
            skipped.removeAll()
        case .forget(let id):
            resetForPrivacyChange()
            trimHistory()
            let before = sessionNotes.count
            sessionNotes.removeAll { if case .saved(id) = $0.edit { return true }; return false }
            if borrowedContext || sessionNotes.count != before || hasSessionVeto { replayEdits() }
        case .enabled:
            resetForPrivacyChange()
            if borrowedContext { replayEdits() }
            clearHistory()
            if let engine, engine.memory.enabled { restoreHistory(engine) }
        }
        blockedRecordings = sessionExclusions.union(engine?.memory.excludedRecordingKeys ?? [])
        resetRotation()
        refreshPreferences(recoverShelf: false)
        restoreOpening()
        rebuildQueue()
        if usesOpeningShelf, !online, let engine {
            loadReserves(recent: recentKeys(engine))
        }
    }

    private func clearHistory() {
        resetReplayRotation()
        sessionTracks.removeAll()
        cancelHistoryPrefetch()
        shouldLogPlay = false
        recentIssues.removeAll()
        requestedReplay?.cancel()
        history.removeAll()
        historyKeys.removeAll()
        playedAt.removeAll()
        previousSession.removeAll()
        recordings = recordings.filter { $0.key == piece.id }
        if let current = recordings[piece.id] { recordings[piece.id] = retainedAudio(current) }
    }

    private func retainedAudio(_ track: Track) -> Track {
        if track.piece.id == clearedRecordingID {
            return Track(piece: track.piece.withoutRecipe, data: track.data, key: track.key,
                         traits: [], seconds: track.seconds)
        }
        var retained = track
        retained.lyricSheet = nil
        retained.arrangement = nil
        retained.preset = nil
        retained.submission = nil
        retained.restoredRole = nil
        retained.restoredBand = nil
        retained.restoredLanguage = nil
        retained.restoredBPM = nil
        return retained
    }

    private func rebuildQueue(steering: Bool = false, wideningSingle: Bool = false) {
        // A paid submission can finish in its original direction. Keep its
        // takes available, without claiming the new request was fulfilled.
        let keepSingle = wideningSingle && pendingSingle == direction
        if !previewing && finishingLike == nil && !keepSingle && (!online || !steering) { cancelProducer() }
        if steering && wantsFlash && !online {
            arrangeLocalSupply()
            // The initial scan discards tracks excluded by the regular
            // profile. A temporary voice change may need one of them.
            if stockSelection != nil && !preferences.isEmpty && liveSupply.isEmpty { recoverReserves() }
        } else if steering && online {
            let prepared = queue + held
            queue = Array(prepared.filter { $0.fits(direction) }.prefix(liveCapacity))
            let keep = Set(queue.map(\.key))
            held = Array(prepared.filter { !keep.contains($0.key) }.prefix(10))
        } else {
            // Only reuse IDs when no recording in that range was retained or heard.
            if !wantsFlash && !online, let first = queue.first { serial = first.piece.id }
            queue.removeAll()
            held.removeAll()
        }
        pump()
    }

    func setRecording(_ recording: Bool) {
        mutedForInput = recording
        currentPCM?.volume = volume
        if recording { stopTail() }
        output?.setVolume(volume, fadeDuration: recording ? 0.08 : 0.30)
        if !recording { scheduleLoopExit() }
        #if SUITING_MAGENTA
        stream?.setVolume(volume)
        #endif
    }

    func tick() {
        if storageHold != nil, uptime() >= nextStorageCheck { pump() }
        if let nextFavoriteCheck, uptime() >= nextFavoriteCheck { recheckFavoriteSpace() }
        if let nextHistoryCheck, uptime() >= nextHistoryCheck { recheckHistorySpace() }
        if outgoing?.isPlaying == false { outgoing = nil }
        if streaming { return }
        if let pcm = currentPCM {
            if pcm.running {
                let time = pcm.seconds
                if let signal = visit.sample(time, duration: pcm.duration) { learn(signal) }
                progress = min(1, time / max(0.1, pcm.duration))
            }
            return
        }
        guard let player = output, player.isPlaying else { return }
        let time = player.currentTime
        if let signal = visit.sample(time, duration: player.duration) { learn(signal) }
        progress = time / max(0.1, player.duration)
        if playingFavorites { return }
        #if SUITING_MAGENTA
        if replayBeforeStream, live, playing, magenta != nil, !online, player.duration - time <= 1.6 {
            replayBeforeStream = false
            pump()
        }
        if stream != nil { return }
        #endif
        // A late UI tick must not stop the last notes when there's no
        // room to fade. The end watch can hand off at the actual boundary.
        let remaining = player.duration - time
        if piece.viaFlash, piece.sunoID == nil, wantsFlash, !online,
           remaining <= Self.minimumFadeSeconds { return }
        // Use a short overlap into/out of a bridge, giving a late new
        // take nearly the full tail.
        guard playing, time > 0.25, live || playingEditBuffer || !editBuffer.isEmpty,
              remaining <= min(live ? 1.5 : 0.45, player.duration * 0.20) else { return }
        if localLive || (!live && wantsFlash && !online) {
            let stock = liveSupply
            if stock.isEmpty {
                guard remaining <= 0.45, editBridge != nil else { return }
            } else if localLive {
                // A pair of short WAVs can supply exactly five seconds.
                // Don't spend the last part of that buffer on a crossfade.
                // The end observer still advances on the real last frame.
                if stock.contains(where: { $0.seconds < Double(Self.resumeSeconds) }) {
                    // The portion already played also counts. Requiring
                    // five new seconds at every boundary would suppress
                    // fades even when several short tracks cover the gap.
                    guard time + availableToResume(stock) >= Double(Self.resumeSeconds) else { return }
                    // Keep the same 20% limit on the incoming side. A
                    // millisecond-long item cannot carry a long fade.
                    if stock.contains(where: { $0.seconds * 0.20 < remaining }),
                       let next = nextLocal(from: stock), next.seconds * 0.20 < remaining { return }
                }
            } else if !playingEditBuffer { return }
        } else if !live && !playingEditBuffer { return }
        transition(automatic: true)
    }

    // The last playback tick can predate the eight-second replay boundary.
    // Sample the old player before pausing, replacing it or moving its
    // cursor. A pause or a library selection is not a natural completion.
    private func sampleBeforeLeaving() {
        guard playing, !waiting else { return }
        if let pcm = currentPCM {
            if pcm.running, let signal = visit.sample(pcm.seconds, duration: pcm.duration) { learn(signal) }
        } else if let player = output, player.isPlaying,
                  let signal = visit.sample(player.currentTime, duration: player.duration) {
            learn(signal)
        }
    }

    func seek(_ value: Double) {
        automaticLoop = nil
        if let pcm = currentPCM {
            guard pcm.finished, !waiting, let track = recordings[piece.id] else { return }
            sampleBeforeLeaving()
            resumeWAV(track, at: min(0.999, max(0, value)) * track.seconds, seeking: true)
            return
        }
        guard let player = output, !waiting, error == nil else { return }
        sampleBeforeLeaving()
        #if SUITING_MAGENTA
        if stream != nil, !streaming, (1 - value) * player.duration > 1.6 {
            stopStream()
            replayBeforeStream = true
        }
        #endif
        stopTail()
        player.volume = volume
        progress = min(0.999, max(0, value))
        let target = progress * player.duration
        if playbackRequested {
            observeRecording(player)
            if player.isPlaying { player.currentTime = target }
            if !player.isPlaying, let track = recordings[piece.id] {
                resumeWAV(track, at: target, seeking: true)
                return
            }
        } else {
            player.currentTime = target
        }
        visit.seek(to: target)
        watchRecordingEnd()
    }

    // At a real end, AVFoundation can still deliver the previous run's
    // completion to a newly installed delegate on the same player. Retire
    // that player before a same-turn resume. Ordinary pauses stay in place.
    private func pauseRecording() {
        guard let player = output else { return }
        if !player.isPlaying, !waiting, error == nil, let track = recordings[piece.id] {
            resumeWAV(track, at: player.currentTime, seeking: true)
            return
        }
        player.pause()
        player.volume = volume
    }

    func toggle() {
        webSong = nil
        if error != nil { playbackRequested = true; retry(); return }
        if playbackRequested { sampleBeforeLeaving() }
        playbackRequested.toggle()
        #if SUITING_MAGENTA
        if playing { stream?.resume() } else { stream?.pause() }
        #endif
        if playbackRequested { preparingAhead = false }
        if !playbackRequested {
            loopWatch?.cancel()
            loopWatch = nil
            requestedReplay?.cancel()
            stopTail()
            currentPCM?.pause()
            pauseRecording()
        } else if let pcm = currentPCM {
            resumePCM(pcm)
            if pcm.finished { notePlayback() }
        } else if let output {
            observeRecording(output)
            guard output.play() else { fail(); return }
            notePlayback()
        }
        pump()
    }

    private func retry() {
        if storageHold != nil, error == nil {
            recheckStorage()
            return
        }
        if error != nil, !waiting, output != nil, let track = recordings[piece.id] {
            // Retrying this recording is neither an automatic pick nor a
            // new visit. Keep the next render and any pending edit intact.
            error = nil
            visit.interrupted = true
            resumeWAV(track, at: 0, seeking: true)
            pump()
            return
        }
        cancelProducer()
        if error != nil {
            error = nil
            if !waiting, let track = recordings[piece.id] { play(track) }
        }
        pump()
    }

    private func identity(_ item: Piece) -> String? {
        recordings[item.id]?.key ?? historyKeys[item.id] ?? favoriteKeys[item.id]
    }

    // In file order, starting at Covers/00.jpg. A LIVE minute has a title
    // before it has recorded audio. Use that same title on saved snapshots.
    static let coverTitles = [
        ["日落之前", "白帆远去", "初见"], ["雨季以后", "透明的伞"],
        ["夜航", "借一点星光"], ["靠窗的位置", "木窗框"],
        ["岛屿来信", "海平面以北"], ["月光停留", "河湾过夜"],
        ["晨间列车", "电车转弯", "旧车票"], ["山外的云", "昨天的天气"],
        ["深海来电", "浮标"], ["星期天的海", "潮汐表", "空白明信片"],
        ["绿荫", "三月小径"], ["风吹过站台", "月台尽头"],
        ["石阶上的猫", "青苔巷口"], ["青梅时节", "初霜"],
        ["风筝线", "起风的屋顶"], ["蓝色邮筒", "一封慢信"],
        ["空椅子", "漫长的午休"], ["小满", "春天的回声"],
        ["橘子汽水", "半杯晚霞"], ["上弦月", "小小天文馆"],
        ["檐下的燕子", "候鸟南飞"], ["旧书摊", "橱窗倒影"],
        ["松针与雪", "雪地脚印"], ["留声机", "黄昏照相馆"],
        ["野草莓", "路过你的花园"], ["夜市散场", "第一盏路灯"],
        ["雾里的桥", "雾散一刻"], ["风铃借宿", "雨滴练习曲"],
        ["落叶圆舞曲", "晚风散步"], ["末班渡轮", "遥远的汽笛"],
        ["玻璃温室", "栀子初开"], ["无人公路"],
        ["午后收音机", "六点零五"], ["桂花落在肩上", "再过一条街"],
        ["岸边来客"], ["铅笔画", "未完的拼图"],
    ]
    private static let coverByTitle = Dictionary(uniqueKeysWithValues:
        coverTitles.enumerated().flatMap { index, titles in titles.map { ($0, index) } }
    )

    func artwork(for item: Piece) -> Int {
        // A Suno clip can later be loaded from the catalog under a different title.
        if item.sunoID == nil {
            let title = item.title
            let base = title.range(of: " · ").map { String(title[..<$0.lowerBound]) } ?? title
            if let index = Self.coverByTitle[base] { return index }
        }
        let key = item.sunoID ?? identity(item) ?? item.title
        return key.utf8.reduce(0) { ($0 * 31 + Int($1)) % Self.coverTitles.count }
    }

    private func traits(for item: Piece) -> Set<MusicTrait> {
        if item.id == clearedRecordingID { return [] }
        if previewing && item.id == piece.id, let currentPCM { return currentPCM.traits }
        #if SUITING_MAGENTA
        if streaming && item.id == piece.id { return streamTraits }
        #endif
        if let track = recordings[item.id] { return track.traits }
        guard let engine, engine.memory.enabled, let key = identity(item) else { return [] }
        return engine.recent.items.first(where: { $0.key == key })?.traits ?? engine.memory.tags(for: key)
    }

    func subtitle(for item: Piece, inFavorites: Bool = false, compact: Bool = false) -> String {
        var parts: [String] = []
        if item.direction.sessionOnly { parts.append("仅本次") }
        else if !inFavorites, let key = historyKeys[item.id], recentIssues[key] != nil {
            let retained = engine?.recent.items.contains { $0.key == key } == true || isFavorite(item)
            parts.append(retained ? "记录未更新" : "本次可回听")
        }
        let hasNotice = !parts.isEmpty
        if let key = identity(item), let date = playedAt[key] {
            let day = Calendar.current
            let stamp = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(Locale(identifier: "zh_CN")))
            if day.isDateInToday(date) { parts.append(stamp) }
            else if day.isDateInYesterday(date) { parts.append("昨天 " + stamp) }
            else { parts.append(date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "zh_CN")))) }
        }
        if compact && hasNotice { return parts.joined(separator: " · ") }
        if item.sunoID != nil { parts.append("Suno") }
        let tags = traits(for: item)
        let order: [MusicTrait] = [.jazz, .rock, .metal, .folk, .electronic, .classical, .ambient, .piano, .guitar,
                                 .flute, .strings, .drums, .bass, .femaleVoice, .maleVoice, .vocal,
                                 .calm, .brisk, .instrumental, .sparsePiano, .noPiano,
                                 .melodic, .restrainedRhythm]
        parts += order.filter(tags.contains).prefix(2).map(\.title)
        return parts.isEmpty ? (item.viaFlash ? "本机生成" : "内置试听") : parts.joined(separator: " · ")
    }

    private func recordedColor(of item: Piece, tags: Set<MusicTrait>) -> Piece.BandColor? {
        guard item.viaFlash, item.sunoID == nil, !item.direction.sessionOnly, remembersHistory,
              let key = identity(item), let style = recordings[item.id]?.bandStyle ?? savedBand(for: key),
              style.matches(tags) else { return nil }
        return style.color
    }

    private func preserveBand(of item: Piece, remaining: inout Set<MusicTrait>, cues: inout [String]) {
        guard let color = recordedColor(of: item, tags: remaining) else { return }
        cues.append(color.rawValue)
        remaining.remove(color.family)
        if let companion = color.companion { remaining.remove(companion) }
    }

    private func similarDirection(_ item: Piece, restoringSections: Bool = false) -> Direction? {
        let tags = traits(for: item)
        guard var next = Direction.fromTraits(tags) else { return nil }
        // A violin and cello share the same broad tag. Only use roles
        // actually bound to this local recording, never its title or text.
        if wantsFlash, !online, item.viaFlash, item.sunoID == nil, !item.direction.sessionOnly,
           let memory = engine?.memory, memory.enabled, let key = identity(item) {
            var remaining = tags
            var cues = [String]()
            let metadata = recordings[item.id]?.submission ?? savedSubmission(for: key, traits: tags)
            next.suggestedBand = metadata?.suggestedBand
            next.targetSeconds = Direction.recordedDurationTarget(metadata?.requestedSeconds)
            // Follow the selected recording, not the language of a newer
            // song, its title, or a guess about this listener. A section
            // singer is not evidence for a whole-song language.
            let voices = tags.filter { $0.group == "voice" }
            if voices.count == 1, !voices.contains(.instrumental) {
                next.vocalLanguage = recordings[item.id]?.vocalLanguage ?? metadata?.language ?? savedLanguage(for: key)
            }
            if metadata?.sectionDrums != true, let part = metadata?.drumPart,
               part.isConsistent(with: tags) {
                cues.append(part.cue)
                remaining.remove(.drums)
                remaining.subtract(part.traits)
            }
            if let style = metadata?.bandStyle, style.matches(tags) { next.intensity = style.intensity }
            next.targetBPM = Direction.recordedTempo(metadata?.bpm) ??
                Direction.recordedTempo(recordings[item.id]?.recordedBPM) ?? Direction.recordedTempo(savedBPM(for: key))
            next.meter = Direction.recordedMeter(metadata?.meter)
            next.keyscale = Direction.recordedKey(metadata?.key)
            preserveBand(of: item, remaining: &remaining, cues: &cues)
            if let roles = recordings[item.id]?.arrangement ?? memory.arrangement(for: key),
               roles.traits.isSubset(of: tags) {
                cues.append(roles.cue)
                remaining.subtract(roles.traits)
            } else if let role = recordings[item.id]?.instrumentRole ?? savedRole(for: key),
                      tags.contains(role.trait) {
                cues.append(role.cue)
                remaining.remove(role.trait)
            }
            // A saved WAV alone has no precise tempo, metre or named player.
            if let track = recordings[item.id], track.savedAt == nil, track.piece.hasOriginalRecipe,
               !track.piece.effectiveDirection.sessionOnly {
                let recipe = track.piece.effectiveDirection
                next.intensity = recipe.intensity
                // The selected row can differ from the audible take. Resolve
                // its structured passages only on an explicit follow action.
                if restoringSections, item.id != retiredReference, Direction.hasSections(recipe.request) {
                    inheritControls(from: track.piece, into: &next)
                    return next
                }
                if next.targetBPM == nil, recipe.targetBPM != nil { next.targetBPM = recipe.bpm }
                next.meter = next.meter ?? recipe.renderedMeter
                next.keyscale = next.keyscale ?? recipe.renderedKey
                let parts = MusicInstruction.clauses(recipe.request, separatedBy: CharacterSet(charactersIn: "，"))
                for part in namedPlayers(parts, matching: remaining) {
                    cues.append(part.rawValue)
                    remaining.remove(part.trait)
                }
            }
            if !cues.isEmpty {
                if let other = Direction.fromTraits(remaining)?.request, !other.isEmpty { cues.append(other) }
                next.request = cues.joined(separator: "，")
            }
        }
        if wantsFlash || online { return next }
        let preview = Direction(piano: next.piano, feel: next.feel)
        return preview == Direction() ? nil : preview
    }

    func canFollow(_ item: Piece) -> Bool { similarDirection(item) != nil }

    func canRelayRecent(_ item: Piece) -> Bool {
        guard wantsFlash, !online, remembersHistory, !playingFavorites,
              item.viaFlash, item.sunoID == nil, !item.direction.sessionOnly,
              !item.effectiveDirection.sessionOnly, item.id != retiredReference,
              item.id != clearedRecordingID, item.id != piece.id,
              let key = historyKeys[item.id], key == identity(item), key != identity(piece),
              key != openingKey, !priorModelKeys.contains(key), !blockedRecordings.contains(key),
              !skipped.contains(key) else { return false }
        return engine?.recent.items.contains { $0.key == key && $0.viaFlash && $0.sunoID == nil } == true
    }

    // Only the exact, selected original can bridge a slow follow. Use the
    // existing read slot and recheck the descriptor at the actual handoff.
    // A favorite without a recent row is never searched as a substitute.
    private func prepareSelectedRecent(_ item: Piece) {
        // The listener can explicitly choose a recording while already
        // waiting, including before the first take. Do not interrupt an
        // attached preview or infer that a pause is an instruction to play.
        let emptyWait = waiting && !hasOutput && awaitingLocalRender && error == nil
        guard pendingChange, !onlyNextTrack, !direction.sessionOnly, direction == followDirection,
              emptyWait || (!waiting && hasOutput && piece.viaFlash),
              piece.sunoID == nil, !piece.direction.sessionOnly,
              storageHold == nil || coveringStorageWait, liveSupply.isEmpty, canRelayRecent(item),
              let key = historyKeys[item.id], let read = engine?.recent.prepareRead(key) else { return }
        editBuffer = EditBuffer(selectedRecent: key, awaitingRead: emptyWait)
        let minimum = Double(Self.resumeSeconds)
        historyPrefetch = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self?.historyPrefetch = nil } }
            let worker = Task.detached(priority: .utility) { () -> (Data, Double)? in
                guard let data = read.load(maximumBytes: 64_000_000), !Task.isCancelled,
                      let seconds = try? AVAudioPlayer(data: data).duration,
                      seconds.isFinite, seconds >= minimum else { return nil }
                return (data, seconds)
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.started, self.editBuffer.selectedRecent == key else { return }
            guard let (data, seconds) = result, self.canRelayRecent(item), self.pendingChange,
                  self.direction == self.followDirection, self.canReadBridge, self.liveSupply.isEmpty,
                  self.engine?.recent.contains(read) == true else {
                self.editBuffer.removeAll()
                return
            }
            let original = self.restoredTrack(item, key: key, data: data, seconds: seconds)
            self.prefetchedBridge = (original, read)
            if self.waiting { self.resumeIfReady() }
        }
    }

    func follow(_ item: Piece, replayIfNeeded: Bool = true) {
        guard var next = similarDirection(item, restoringSections: true) else { return }
        endCollection()
        styleTrail = StyleTrail()
        next.sessionOnly = item.direction.sessionOnly || engine?.memory.enabled == false
        sessionNotes.removeAll()
        borrowedContext = false
        // Drop borrowed passages on the same privacy boundaries as a
        // voice reference, even when the listener selected a previous row.
        followsPlayingTake = Direction.hasSections(next.request)
        followDirection = next
        update(next)
        if replayIfNeeded { prepareSelectedRecent(item) }
    }

    func isFavorite(_ item: Piece) -> Bool {
        if previewing && item.id == piece.id { return pendingLike }
        guard let key = identity(item) else { return false }
        return favoriteKeys.values.contains(key)
    }

    func waitingForFavoriteSpace(_ item: Piece) -> Bool {
        guard !unsavedFavorites.isEmpty, let key = identity(item) else { return false }
        return unsavedFavorites.contains { $0.key == key }
    }

    func isCurrent(_ item: Piece) -> Bool {
        guard let key = identity(item) else { return false }
        return key == identity(piece)
    }

    private func favoriteMessage(_ text: String) {
        noticeTask?.cancel()
        favoriteNotice = text
        noticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            self?.favoriteNotice = nil
        }
    }

    var offlineFavorites: [Piece] { favorites.filter(isOfflineFavorite) }

    func isOfflineFavorite(_ item: Piece) -> Bool {
        favoriteFileURL(item) != nil
    }

    func favoriteFileURL(_ item: Piece) -> URL? {
        guard let key = identity(item), isFavorite(item), !failedOriginals.contains(key) else { return nil }
        if let id = item.sunoID {
            guard let url = engine?.suno.files.items.first(where: { $0.id == id })?.url,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({
                      $0.isRegularFile == true && $0.isSymbolicLink != true
                  }) == true else { return nil }
            return url
        }
        return favoriteLibrary?.originalURL(for: key)
    }

    private func cancelFavoriteRead() {
        favoriteRead?.cancel()
        favoriteRead = nil
        favoriteSpare = nil
    }

    private func endCollection() {
        cancelFavoriteRead()
        favoriteOrder.removeAll()
        playingFavorites = false
    }

    func leaveFavorites() {
        guard playingFavorites else { return }
        endCollection()
        // Finish the audible song while the former programme resumes.
        if playbackRequested { pump() }
    }

    // Only one upcoming WAV is read ahead. Never fetch a missing song.
    private func prepareFavorite() {
        cancelFavoriteRead()
        guard playingFavorites, let key = favoriteOrder.first,
              key != identity(piece), !key.hasPrefix("suno:"),
              let read = favoriteLibrary?.prepareFavorite(key) else { return }
        favoriteRead = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .utility) { read.load() }
            let audio = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.playingFavorites, self.favoriteOrder.first == key,
                  let audio, self.favoriteLibrary?.contains(read) == true else { return }
            self.favoriteSpare = (read, audio)
        }
    }

    private func favoriteTrack(_ item: Piece, key: String) -> Track? {
        guard let favoriteLibrary, !failedOriginals.contains(key) else { return nil }
        let audio: Data?
        if let id = item.sunoID {
            audio = engine?.suno.files.audio(for: id)
        } else if let spare = favoriteSpare, spare.read.key == key, favoriteLibrary.contains(spare.read) {
            audio = spare.data
        } else {
            audio = favoriteLibrary.audio(for: key)
        }
        guard let audio, let player = try? AVAudioPlayer(data: audio),
              player.duration.isFinite, player.duration > 0 else { return nil }
        let tags = traits(for: item)
        var track = Track(piece: item, data: audio, key: key, traits: tags, seconds: player.duration,
                          plannedBacking: savedBacking(for: key))
        if !item.direction.sessionOnly {
            track.submission = savedSubmission(for: key, traits: tags)
            track.restoredLanguage = savedLanguage(for: key)
            track.restoredBPM = savedBPM(for: key)
            track.restoredRole = savedRole(for: key)
            track.restoredBand = savedBand(for: key)
        }
        return track
    }

    func playFavorites(startingAt selection: Piece? = nil) {
        guard started else { return }
        var order = offlineFavorites.compactMap(identity)
        if let selection {
            guard let key = identity(selection), let i = order.firstIndex(of: key) else {
                favoriteIssue = "这首收藏没有可用的本机原件。"
                return
            }
            order = Array(order[i...]) + Array(order[..<i])
        }
        guard !order.isEmpty else { favoriteIssue = "还没有可离线播放的收藏。"; return }
        playNextFavorite(order: order, starting: true, selected: selection != nil)
    }

    private func playNextFavorite(order: [String], starting: Bool = false, selected: Bool = false) {
        var remaining = order
        // One pass only, including for a folder full of invalid files.
        while !remaining.isEmpty {
            let key = remaining.removeFirst()
            guard let song = favorites.first(where: { favoriteKeys[$0.id] == key }) else { continue }
            guard let track = favoriteTrack(song, key: key) else {
                failedOriginals.insert(key)
                if selected { favoriteIssue = "收藏原件缺失或校验失败，已保留原文件。"; return }
                continue
            }
            if starting {
                cancelReplayRead()
                requestedReplay?.cancel()
                webSong = nil
                preparingAhead = false
                automaticLoop = nil
                if !online && !previewing && finishingLike == nil { cancelProducer() }
                playbackRequested = true
                playingFavorites = true
                error = nil
                noticeTask?.cancel()
                favoriteNotice = nil
            }
            favoriteOrder = remaining + [key]
            sampleBeforeLeaving()
            departure = nil
            play(track, manualReplay: selected)
            prepareFavorite()
            return
        }
        if !starting {
            // The final favorite can be removed (or its file lost) while
            // it plays. Settle a deliberate replay up to the actual cursor
            // even if the UI hasn't ticked. Leaving this collection is
            // neither a taste skip nor a new automatic completion.
            sampleBeforeLeaving()
            visit = ListeningVisit()
            departure = nil
            endCollection()
            playbackRequested = false
            // Retire this player. Play should resume the underlying
            // programme, never extend the abandoned visit past its cutoff.
            output?.stop()
            output = nil
            stopTail()
            progress = 0
            repeating = false
            waiting = true
        }
        if order.isEmpty || favorites.isEmpty {
            favoriteMessage("收藏播放已结束")
        } else { favoriteIssue = "没有可用的收藏原件，请检查本机文件。" }
    }

    private func localRecording(_ item: Piece, key: String) -> Data? {
        if let data = recordings[item.id]?.data { return data }
        if let data = favoriteLibrary?.audio(for: key) { return data }
        guard let engine, engine.memory.enabled else { return nil }
        return engine.recent.audio(for: key)
    }

    func like() { like(piece) }

    func like(_ item: Piece, moment: ListeningMemory.LikeMoment? = nil) {
        defer { cancelReplayRead(); prepareReplay() }
        if partialPlayback && item.id == piece.id {
            favoriteIssue = "没有收到完整录音，无法收藏这一首。"
            return
        }
        if previewing && item.id == piece.id {
            pendingLike.toggle()
            if pendingLike, !item.direction.sessionOnly { previewLikeMoment = engine?.memory.pendingLikeMoment() }
            favoriteMessage(pendingLike ? "生成完成后自动保存到本机" : "已取消待保存的收藏")
            return
        }
        #if SUITING_MAGENTA
        if streaming && item.id == piece.id && !isFavorite(item) {
            // Save exactly the music heard up to the tap, never a regenerated take.
            let snapshot = streamTrack()
            recordings[item.id] = snapshot
        }
        #endif
        guard let key = identity(item), let favoriteLibrary else { favoriteIssue = "当前录音还不能保存。"; return }
        let adding = !isFavorite(item)
        let tags = traits(for: item)
        if adding, let entry = unsavedFavorites.first(where: { $0.key == key }) {
            saveFinishedPreview(entry.track, rule: nil, moment: entry.moment, retry: true)
            return
        }
        var attempted: Data?
        do {
            if adding {
                if let id = item.sunoID {
                    try favoriteLibrary.bookmark(id: id, title: item.title, sessionOnly: item.direction.sessionOnly)
                } else if let data = localRecording(item, key: key) {
                    attempted = data
                    try writeFavorite(item, key: key, data: data, into: favoriteLibrary)
                } else {
                    favoriteIssue = "无法读取原版录音。"
                    return
                }
                favoriteKeys[item.id] = key
                favorites.insert(item, at: 0)
                removeFavoriteRetry(key)
                failedOriginals.remove(key)
                favoriteMessage(item.sunoID == nil || isOfflineFavorite(item) ? "已收藏到本机 · 可离线播放" : "已收藏在线地址 · 需联网播放")
                if playingFavorites, !favoriteOrder.contains(key) { favoriteOrder.append(key) }
                if let track = recordings[item.id], track.key == key { restoreRecentAfterSave(track) }
            } else {
                try favoriteLibrary.remove(key: key)
                favorites.removeAll { favoriteKeys[$0.id] == key }
                favoriteKeys = favoriteKeys.filter { $0.value != key }
                if engine?.recent.favoriteRemoved(key) == true, remembersHistory,
                   !item.direction.sessionOnly, playedAt[key] != nil {
                    detachedRecent.insert(key)
                }
                failedOriginals.remove(key)
                favoriteOrder.removeAll { $0 == key }
                if playingFavorites { prepareFavorite() }
                favoriteMessage("已取消收藏")
                trimHistory()
            }
            // An intentional save keeps the recording. It need not be a vote
            // for the recipe. Removing a favorite always withdraws its vote.
            if !adding || !item.direction.sessionOnly {
                engine?.memory.setLiked(adding, key: key, traits: tags, arrangement: recordings[item.id]?.arrangement,
                                        plannedBacking: recordings[item.id]?.plannedBacking ?? savedBacking(for: key),
                                        preset: recordings[item.id]?.preset ?? savedPreset(for: key),
                                        language: recordings[item.id]?.vocalLanguage ?? savedLanguage(for: key),
                                        bpm: item.viaFlash ? recordings[item.id]?.recordedBPM ?? savedBPM(for: key) : nil,
                                        instrumentRole: item.viaFlash ? recordings[item.id]?.instrumentRole ?? savedRole(for: key) : nil,
                                        bandStyle: item.viaFlash ? recordings[item.id]?.bandStyle ?? savedBand(for: key) : nil,
                                        moment: moment)
            }
        } catch {
            if adding, let data = attempted, FavoriteLibrary.isSpaceError(error) {
                // A cold Recent entry has a disk master but may never have
                // had an in-memory player. Keep the exact validated bytes.
                let track = recordings[item.id] ?? Track(piece: item, data: data, key: key, traits: tags,
                    seconds: 0, arrangement: engine?.memory.arrangement(for: key), plannedBacking: savedBacking(for: key))
                failedFavoriteSave(track, error, moment: moment)
            } else { favoriteIssue = error.localizedDescription }
        }
    }

    private func writeFavorite(_ item: Piece, key: String, data: Data, into library: FavoriteLibrary) throws {
        if let engine {
            try engine.recent.saveFavorite(to: library, key: key, title: item.title, viaFlash: item.viaFlash,
                                          data: data, sessionOnly: item.direction.sessionOnly)
        } else {
            try library.add(key: key, title: item.title, viaFlash: item.viaFlash, data: data,
                            sessionOnly: item.direction.sessionOnly)
        }
    }

    private func restoreRecentAfterSave(_ track: Track) {
        let key = track.key
        guard recentIssues[key] == .lowSpace || detachedRecent.contains(key),
              let engine, engine.memory.enabled, !track.piece.direction.sessionOnly,
              historyKeys[track.piece.id] == key, let date = playedAt[key] else { return }
        // Reuse the original date and let RecentLibrary enforce its age,
        // count and size limits. A late, unheard preview has no such date.
        storeRecent(track, in: engine, at: date)
        trimHistory()
    }

    private func failedFavoriteSave(_ track: Track, _ error: Error,
                                    moment: ListeningMemory.LikeMoment?, automatic: Bool = false) {
        guard FavoriteLibrary.isSpaceError(error) else {
            if let i = unsavedFavorites.firstIndex(where: { $0.key == track.key }) {
                unsavedFavorites[i].automatic = false
            }
            if !automatic { favoriteIssue = error.localizedDescription }
            else { favoriteMessage("自动保存失败，请在「我的收藏」重试") }
            return
        }
        if let i = unsavedFavorites.firstIndex(where: { $0.key == track.key }) {
            unsavedFavorites[i].automatic = true
        } else {
            guard unsavedFavorites.count < 3,
                  unsavedFavorites.reduce(track.data.count, { $0 + $1.track.data.count }) <= 64_000_000 else {
                favoriteIssue = "空间不足，未保存《\(track.piece.title)》。临时保留已达上限，请先处理「我的收藏」中的待保存录音。"
                return
            }
            let item = track.piece, key = track.key
            // No editor text, lyric sheet, or inferred recipe is needed
            // after a failed write, including when saving a lyric retake.
            let retained = item.withoutRecipe
            let learn = !item.direction.sessionOnly && remembersHistory
            var info = TrackInfo(piece: retained, key: key, traits: learn ? track.traits : [],
                                 plannedBacking: learn ? track.plannedBacking : [],
                                 arrangement: learn ? track.arrangement : nil, seconds: track.seconds)
            if learn {
                info.submission = track.submission
                info.preset = track.preset ?? savedPreset(for: key)
                info.restoredLanguage = track.vocalLanguage ?? savedLanguage(for: key)
                if item.viaFlash {
                    info.restoredBPM = track.recordedBPM ?? savedBPM(for: key)
                    info.restoredRole = track.instrumentRole ?? savedRole(for: key)
                    info.restoredBand = track.bandStyle ?? savedBand(for: key)
                }
            }
            let tap = learn ? moment ?? engine?.memory.pendingLikeMoment() : nil
            unsavedFavorites.append(FavoriteRetry(track: Track(info: info, data: track.data), moment: tap))
        }
        if nextFavoriteCheck == nil { nextFavoriteCheck = uptime() + 5 }
        guard !automatic else { return }
        favoriteIssue = "空间不足，《\(track.piece.title)》尚未收藏。原件暂留在内存中，空间恢复后自动保存。退出或更改记忆设置前，请在「我的收藏」确认保存结果。"
        favoriteIssueKey = track.key
    }

    private func removeFavoriteRetry(_ key: String) {
        if let i = unsavedFavorites.firstIndex(where: { $0.key == key }) {
            unsavedFavorites.remove(at: i)
            if favoriteIssueKey == key { favoriteIssue = nil }
            if unsavedFavorites.isEmpty { nextFavoriteCheck = nil }
        }
    }

    func discardFavoriteSave(_ key: String, id: UUID? = nil) {
        guard let first = unsavedFavorites.first, first.key == key, id == nil || first.id == id else { return }
        removeFavoriteRetry(key)
        trimHistory()
        favoriteMessage("已取消这首待保存的收藏")
    }

    func retryFavoriteSave(_ key: String, id: UUID? = nil) {
        guard started, let entry = unsavedFavorites.first, entry.key == key, id == nil || entry.id == id else { return }
        // Retry by immutable WAV identity. Never toggle like() on the
        // current song, even if the two recordings have the same title.
        saveFinishedPreview(entry.track, rule: nil, moment: entry.moment, retry: true)
    }

    private func recheckFavoriteSpace() {
        nextFavoriteCheck = nil
        guard started, let library = favoriteLibrary, unsavedFavorites.contains(where: \.automatic) else { return }
        nextFavoriteCheck = uptime() + 5
        // Do not read or hash the WAV every tick. Younger, smaller songs
        // can fit before the first one. Recheck actual free space per file.
        guard let bytes = library.retryBudget(),
              let entry = unsavedFavorites.first(where: { $0.automatic && $0.track.data.count <= bytes })
        else { return }
        saveFinishedPreview(entry.track, rule: nil, moment: entry.moment, retry: true, automatic: true)
        if !unsavedFavorites.contains(where: { $0.id == entry.id }), !unsavedFavorites.isEmpty {
            nextFavoriteCheck = uptime() + 0.5
        }
    }

    func pauseForWebPlayer() {
        requestedReplay?.cancel()
        guard playbackRequested else { return }
        sampleBeforeLeaving()
        playbackRequested = false
        currentPCM?.pause()
        #if SUITING_MAGENTA
        stream?.pause()
        #endif
        stopTail()
        pauseRecording()
    }

    // Library playback is always user-initiated. Do not start a paid request.
    func playFromLibrary(id: String, title: String, data: Data) {
        guard started else {
            pendingLibrarySong = (WebSong(id: id, title: title), data)
            return
        }
        endCollection()
        webSong = nil
        requestedReplay?.cancel()
        preparingAhead = false
        let favorite = favorites.first(where: { $0.sunoID == id })
        let song = favorite.flatMap { $0.direction.sessionOnly ? $0 : nil }
            ?? history.first(where: { $0.sunoID == id }) ?? favorite
            ?? Piece(id: historySerial, direction: Direction(), savedTitle: title, sunoID: id)
        historySerial += 1
        playbackRequested = true
        play(Track(piece: song, data: data, key: "suno:" + id, traits: traits(for: song)), manualReplay: true)
    }

    private func restoredTrack(_ item: Piece, key: String, data: Data, seconds: Double? = nil) -> Track {
        // Provenance is available only for the same verified session take.
        if let known = sessionTracks[item.id], known.key == key, !priorModelKeys.contains(key),
           !item.direction.sessionOnly {
            return Track(info: known, data: data)
        }
        var restored = Track(piece: item, data: data, key: key, traits: traits(for: item),
                             seconds: seconds, plannedBacking: savedBacking(for: key))
        if !item.direction.sessionOnly {
            restored.preset = savedPreset(for: key)
            restored.submission = savedSubmission(for: key, traits: restored.traits)
            restored.restoredLanguage = savedLanguage(for: key)
            restored.restoredBPM = savedBPM(for: key)
            restored.restoredRole = savedRole(for: key)
            restored.restoredBand = savedBand(for: key)
        }
        return restored
    }

    func replay(_ item: Piece) {
        requestedReplay?.cancel()
        preparingAhead = false
        webSong = nil
        if let id = item.sunoID, let data = engine?.suno.files.audio(for: id) {
            playFromLibrary(id: id, title: item.title, data: data)
            return
        }
        if item.sunoID != nil && engine?.suno.signedIn != true {
            favoriteIssue = "请先在设置的「线上」页登录 Suno，再回听这首歌。"
            return
        }
        let track: Track
        if let found = recordings[item.id] { track = found }
        else if let id = item.sunoID, let engine {
            requestedReplay = Task { [weak self] in
                do {
                    let data = try await engine.suno.replay(id: id)
                    guard let self, self.started, !Task.isCancelled, engine.suno.signedIn else { return }
                    self.endCollection()
                    self.playbackRequested = true
                    self.play(Track(piece: item, data: data, key: "suno:" + id,
                                    traits: self.traits(for: item)), manualReplay: true)
                    self.pump()
                } catch {
                    guard let self, self.started, !Task.isCancelled, engine.suno.signedIn else { return }
                    self.pauseForWebPlayer()
                    self.webSong = WebSong(id: id, title: item.title)
                }
            }
            return
        }
        else if let key = identity(item), let data = localRecording(item, key: key) {
            track = restoredTrack(item, key: key, data: data)
        } else { favoriteIssue = "这首歌的原版录音已不可用。"; return }
        endCollection()
        playbackRequested = true
        play(track, manualReplay: true)
        pump()
    }

    func advance() {
        if playingFavorites {
            playNextFavorite(order: favoriteOrder)
            return
        }
        guard !buffering || currentPCM != nil else { return }
        requestedReplay?.cancel()
        #if SUITING_MAGENTA
        if let stream {
            if !playing {
                stopStream()
                pump()
                return
            }
            stream.skip()
            return
        }
        if replayBeforeStream {
            replayBeforeStream = false
            pump()
            if stream != nil { return }
        }
        #endif
        transition(automatic: false)
    }

    private func learn(_ signal: ListeningMemory.Signal) {
        guard let track = recordings[piece.id], !track.piece.direction.sessionOnly,
              !blockedRecordings.contains(track.key) else { return }
        if signal == .replay { resetRotation() }
        let vote = engine?.memory.record(signal, key: track.key, traits: track.traits, arrangement: track.arrangement,
                                         plannedBacking: track.plannedBacking, preset: track.preset,
                                         language: track.vocalLanguage ?? savedLanguage(for: track.key),
                                         bpm: piece.viaFlash ? track.recordedBPM ?? savedBPM(for: track.key) : nil,
                                         instrumentRole: piece.viaFlash ? track.instrumentRole : nil,
                                         bandStyle: piece.viaFlash ? track.bandStyle ?? savedBand(for: track.key) : nil)
        if signal != .replay, departure?.id == piece.id { departure?.vote = vote }
    }

    private func playFromSupply(_ track: Track, overlap: Bool) {
        queue.removeAll { $0.key == track.key }
        reserves.removeAll { $0.key == track.key }
        play(track, overlap: overlap)
    }

    private func resumeIfReady() {
        if let pcm = currentPCM {
            if waiting { resumePCM(pcm) }
            return
        }
        guard waiting, !online else { return }
        if wantsFlash {
            // A skip can leave the old player attached. Detach it in either
            // mode so pressing Play cannot restart the skipped recording.
            if let old = output {
                old.delegate = nil
                old.stop()
                output = nil
                stopTail()
                repeating = false
            }
            guard playbackRequested else { return }
        }
        // A read can cross a natural boundary, or the listener can
        // explicitly pick a recent recording while waiting.
        // Check again on byte delivery and on resume. New WAVs or admitted
        // PCM still win, even if the disk read started first.
        if editBuffer.awaitingRead, error == nil, let bridge = editBridge {
            #if SILENT_UI_TEST
            if localLive { onLiveResumeForCheck?(bridge.seconds, "bridge") }
            #endif
            playBridge(bridge, overlap: false)
            return
        }
        if localLive {
            let supply = liveSupply
            if supply.isEmpty, incomingPCM != nil {
                _ = startPCMIfReady()
                return
            }
            let available = availableToResume(supply, admitting: true)
            guard available >= Double(Self.resumeSeconds),
                  let next = nextLocal(from: supply) else { return }
            #if SILENT_UI_TEST
            onLiveResumeForCheck?(available, "wav")
            #endif
            playFromSupply(next, overlap: false)
        } else if wantsFlash, let next = nextLocal(from: liveSupply) {
            // A complete WAV in ordinary mode still plays immediately.
            playFromSupply(next, overlap: false)
        } else if regularPreviewReady && startPCMIfReady() {
            return
        } else if wantsFlash, !onlyNextTrack, consumedLocal.isEmpty, let key = openingKey, previousSession.contains(key),
                  !skipped.contains(key),
                  let slot = reserves.firstIndex(where: { $0.key == key && fitsCurrent($0) }) {
            // A restored cold opening in regular mode can be last session's
            // only recording, just as on a normal cold start. Never count it
            // as unheard LIVE supply or treat it as a new preference vote.
            playReserve(slot, overlap: false)
        } else if output == nil && !queue.isEmpty && !wantsFlash {
            play(queue.removeFirst())
        }
    }

    private func beginDeparture() {
        departure = nil
        if remembersHistory, !online, piece.viaFlash, piece.sunoID == nil,
           !piece.direction.sessionOnly, piece.id != retiredReference, !partialPlayback {
            departure = Departure(id: piece.id, key: identity(piece), time: uptime())
        }
    }

    private func transition(automatic: Bool, draining: Bool = false) {
        if !automatic { editBuffer.removeAll() }
        if replayBeforeStream { replayBeforeStream = false }
        if !waiting && hasOutput { beginDeparture() }
        if let player = output, !waiting, playing {
            if player.isPlaying, let signal = visit.sample(player.currentTime, duration: player.duration) {
                learn(signal)
            }
            if let signal = visit.end(automatic: automatic, duration: player.duration) { learn(signal) }
        }
        if draining {
            // The last frame has been submitted. Leave its output buffer alone
            // and detach the old delegate before a new song can be registered.
            output?.delegate = nil
            output = nil
        }
        if let pcm = currentPCM {
            // A manual skip can arrive between UI ticks, before a recording
            // key exists. Only a normal, audible, eligible visit can count.
            if playing && (pcm.running || automatic), let signal = visit.sample(pcm.seconds, duration: pcm.duration) {
                learn(signal)
            }
            if playing, let signal = visit.end(automatic: automatic, duration: pcm.duration) {
                if pcm.finished { learn(signal) }
                else if signal == .skipped, pcm.keepHistory, !piece.direction.sessionOnly, !pendingLike {
                    let vote = engine?.memory.skipPreview(traits: pcm.traits)
                    if departure?.id == piece.id { departure?.vote = vote }
                }
            }
            leavePreview()
        }
        let current = recordings[piece.id]?.key
        if departure?.key == nil && departure?.vote == nil { departure = nil }
        if !automatic, let current {
            skipped = [current] + skipped.filter { $0 != current }.prefix(4)
            sessionTracks.removeValue(forKey: piece.id)
        }
        // Only a verified new prefix may preempt fallback or repetition.
        // Manual Next first detaches the old output in resumeIfReady.
        if regularPreviewReady && playbackRequested {
            if !automatic {
                waiting = true
                pump()
                return
            }
            if !waiting && startPCMIfReady(atBoundary: true) {
                pump()
                return
            }
        }
        let fade = (live || playingEditBuffer) && automatic
        if automatic, let bridge = editBridge {
            playBridge(bridge, overlap: true)
        } else if onlyNextTrack && !playbackRequested {
            waiting = true
        } else if localLive {
            if !automatic { admittedPreview = nil; joinedMaster = nil }
            if let next = nextLocal(from: liveSupply) {
                playFromSupply(next, overlap: fade)
            } else {
                // A prefix ready before the last note should not produce
                // another wait at the playback boundary.
                let continued = automatic && !waiting && startPCMIfReady(atBoundary: true)
                if !continued {
                    if automatic { gapCount += 1 }
                    waiting = true
                    progress = automatic ? 1 : 0
                }
            }
        } else if onlyNextTrack || (storageHold != nil && wantsFlash && !online) {
            // A full WAV can start immediately in regular mode, but a
            // storage wait must not promote last session's audio to
            // unheard stock through the unranked queue or reserve paths.
            if let next = nextLocal(from: liveSupply) {
                playFromSupply(next, overlap: fade)
            } else {
                if automatic { gapCount += 1 }
                waiting = true
                progress = automatic ? 1 : 0
            }
        } else if ranksLocalSupply || (wantsFlash && !online && direction.targetSeconds != nil),
                  let next = nextLocal(from: liveSupply) {
            playFromSupply(next, overlap: fade)
        } else if let slot = queue.firstIndex(where: { $0.key != current && !skipped.contains($0.key) }) {
            play(queue.remove(at: slot), overlap: fade)
        } else if !online && (wantsFlash || checkingStartup),
                  let index = reserves.firstIndex(where: { fitsCurrent($0) && !skipped.contains($0.key) && $0.key != current }) {
            playReserve(index, overlap: fade)
        } else if automatic, let alternate = sessionReplay() {
            // This repeat is never new stock or a new preference vote.
            if rotationKeys.contains(alternate.key) { rotationKeys.removeAll() }
            rotationKeys.insert(alternate.key)
            play(alternate, repeatPlay: true)
            if repeating, error == nil { automaticLoop = output }
        } else if let next = fallback(automatic: automatic, current: current) {
            let heard = previousSession.contains(next.key) || historyKeys.values.contains(next.key) || next.key == current
            let looping = automatic && !live && wantsFlash && !online && next.piece.viaFlash &&
                next.piece.sunoID == nil && !pendingChange && !onlyNextTrack &&
                !playingEditBuffer && next.key == current
            play(next, overlap: fade, repeatPlay: heard)
            if looping, repeating, error == nil { automaticLoop = output }
        } else if storageHold == nil, let index = queue.firstIndex(where: {
            mayRepeat($0, current: current) && (online || !wantsFlash || (fitsCurrent($0) && !skipped.contains($0.key)))
        }) {
            play(queue.remove(at: index), overlap: fade, repeatPlay: true)
        } else {
            if automatic && output?.isPlaying != true {
                gapCount += 1
                if wantsFlash && !online {
                    // The old recording does not fit. Toggling pause while waiting
                    // for the new direction must never restart that recording.
                    output?.delegate = nil
                    output = nil
                    repeating = false
                    progress = 1
                }
            }
            waiting = true
        }
        if automatic && waiting && pendingChange && !onlyNextTrack &&
            (editBuffer.loadingShelf || historyPrefetch != nil) {
            editBuffer.awaitingRead = true
        }
        pump()
    }

    private enum BridgeKind { case stock, selectedRecent }

    private func playBridge(_ bridge: Track, overlap: Bool) {
        let kind: BridgeKind = editBuffer.selectedRecent == bridge.key ? .selectedRecent : .stock
        editBuffer.awaitingRead = false
        editBuffer.consume(bridge.key)
        let heard = historyKeys.values.contains(bridge.key)
        reserves.removeAll { $0.key == bridge.key }
        play(bridge, overlap: overlap, repeatPlay: heard, bridge: kind)
        // Refill only after registration so this track cannot be reused.
        if playingEditBuffer { refillStyleBridges() }
    }

    // Let a song spanning a memory clear finish. Retaining its audio for
    // the last notes or a manual replay must not repopulate cleared history.
    private func mayRepeat(_ track: Track, current: String?) -> Bool {
        guard wantsFlash && !online else { return true }
        // Only editBridge may authorize a replay while a change is pending.
        // Going from 80 to 96 and back to 80 must not let the first, possibly
        // skipped recording pose as the new take and clear the pending edit.
        return !pendingChange && (piece.id != clearedRecordingID || track.key != current)
    }

    // Select only from the bounded session history. Never browse old
    // favorites or the recent index looking for additional recordings.
    private var canRotateHistory: Bool {
        started && playbackRequested && !live && wantsFlash && !online && remembersHistory &&
            !pendingChange && !onlyNextTrack && !playingEditBuffer && !playingSingle &&
            !direction.sessionOnly && direction.ace.seed == nil && direction.lyricSheet == nil &&
            !styleTrail.exploring && stockSelection?.verifiedControls != false &&
            engine?.selected == .flash && server?.supportsLiveSampler == true &&
            pending != nil && submittedPiece?.direction == direction && storageHold == nil &&
            error == nil && !waiting && !previewing && !checkingStartup &&
            liveSupply.isEmpty && !regularPreviewReady
    }

    private func replayOptions() -> [TrackInfo] {
        guard canRotateHistory, let memory = engine?.memory, piece.id != clearedRecordingID,
              let current = recordings[piece.id]?.key else { return [] }
        let length = direction.targetSeconds ?? requestPreferences.settings.seconds
        let eligible = history.reversed().compactMap { item -> TrackInfo? in
            guard let info = sessionTracks[item.id], info.source == .flash,
                  info.piece.direction == direction, info.piece.sunoID == nil,
                  !info.piece.effectiveDirection.sessionOnly, info.submission != nil,
                  historyKeys[item.id] == info.key, info.key != current, info.key != openingKey,
                  !previousSession.contains(info.key), !priorModelKeys.contains(info.key),
                  !skipped.contains(info.key), fitsCurrent(info),
                  FlashShelf.matchesLength(info.seconds, target: length) else { return nil }
            return info
        }
        guard eligible.count > 1 else { return eligible }
        let roles = Dictionary(uniqueKeysWithValues: eligible.compactMap { track in
            track.instrumentRole.map { (track.key, $0) }
        })
        let bands = Dictionary(uniqueKeysWithValues: eligible.compactMap { track in
            track.bandStyle.map { (track.key, $0) }
        })
        let ranks = memory.recordingRanks(eligible.map { ($0.key, $0.traits, $0.arrangement) },
            input: direction, index: nil, currentExclusions: requestPreferences.excluded,
            submittedRoles: roles, submittedBands: bands)
        // Give each recording a turn before choosing a favorite again.
        // Equal choices stay in least-recently-played order.
        return eligible.indices.sorted { i, j in
            let a = rotationKeys.contains(eligible[i].key), b = rotationKeys.contains(eligible[j].key)
            if a != b { return !a }
            if ranks[i].cooling != ranks[j].cooling { return !ranks[i].cooling }
            if ranks[i].score != ranks[j].score { return ranks[i].score > ranks[j].score }
            return i < j
        }.map { eligible[$0] }
    }

    private func cancelReplayRead() {
        replayRead?.cancel()
        replayRead = nil
        replaySpares.removeAll()
    }

    private func resetReplayRotation() {
        cancelReplayRead()
        rotationKeys.removeAll()
    }

    private func prepareReplay() {
        guard canRotateHistory else { cancelReplayRead(); return }
        guard replayRead == nil, replaySpares.isEmpty else { return }
        let options = replayOptions()
        guard let first = options.first, recordings[first.piece.id] == nil else { return }
        replayRead = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.replayRead = nil } }
            // A file can disappear between validation and the boundary.
            // Keep one alternate only if the next eligible take is also
            // off disk. Bound both rejected reads and resident audio.
            var remaining = 64 * 1024 * 1024
            for info in options.prefix(4) {
                guard !Task.isCancelled, self?.canRotateHistory == true,
                      self?.recordings[info.piece.id] == nil else { return }
                guard let read = self?.engine?.recent.prepareRead(info.key) else { continue }
                let worker = Task.detached(priority: .utility) { [remaining] in read.load(maximumBytes: remaining) }
                let data = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: { worker.cancel() }
                guard !Task.isCancelled, let self, self.canRotateHistory else { return }
                guard let data, self.engine?.recent.contains(read) == true,
                      self.sessionTracks[info.piece.id]?.key == info.key else { continue }
                remaining -= data.count
                self.replaySpares.append((Track(info: info, data: data), read))
                if self.replaySpares.count == 2 { return }
            }
        }
    }

    private func sessionReplay() -> Track? {
        // Re-evaluate after feedback, revocation, or a file replacement.
        // A slow read must never delay a handoff or displace fresh audio.
        for info in replayOptions() {
            if let local = recordings[info.piece.id], local.key == info.key { return local }
            if let spare = replaySpares.first(where: { $0.track.key == info.key }),
               engine?.recent.contains(spare.read) == true { return spare.track }
        }
        return nil
    }

    private func fallback(automatic: Bool, current: String?) -> Track? {
        // Unheard, matching stock is tried by transition first. A long
        // storage wait must not loop the same recording or teach a replay.
        if storageHold != nil { return nil }
        // The new choice does not entitle a replay of an already consumed
        // recording. Only genuinely unused local stock may satisfy it.
        if !online && wantsFlash && (stockSelection?.verifiedControls == false || styleTrail.exploring) { return nil }
        let noMore = online && !generating && engine?.suno.remaining == 0
        guard live || noMore || (automatic && (online || wantsFlash || checkingStartup)) else { return nil }
        let instrumentOnly = Direction.voice(in: MusicTrait.learnable(from: direction.request)) == .instrumental
        func allowed(_ track: Track) -> Bool {
            if blockedRecordings.contains(track.key) || !mayRepeat(track, current: current) { return false }
            if !online && track.piece.viaFlash &&
                (priorModelKeys.contains(track.key) || skipped.contains(track.key)) { return false }
            // A completed online batch can arrive after the listener has
            // submitted a newer direction. Keep that late clip available for
            // an explicit replay, but never use it as an automatic bridge.
            // `requestPreferences` only describes local learned constraints
            // and intentionally does not validate Suno tracks.
            if online && !track.fits(direction) { return false }
            if !requestPreferences.accepts(track) { return false }
            if direction.sessionOnly || track.piece.direction.sessionOnly { return track.fits(direction) }
            if wantsFlash && !online { return track.piece.viaFlash && track.fits(direction) }
            return !instrumentOnly || track.traits.contains(.instrumental)
        }
        // Do not spend another request just because the user skipped. A ready,
        // unheard bridge is preferable to restarting the song they just left.
        let bridgeIndex = held.firstIndex { allowed($0) && $0.key != current && !skipped.contains($0.key) }
        let prior = history.reversed().compactMap { recordings[$0.id] }.filter { track in
            allowed(track) && (online ? track.piece.sunoID != nil :
                track.piece.sunoID == nil && track.piece.viaFlash == wantsFlash)
        }
        let freshEnough = prior.filter { $0.key != current && !skipped.contains($0.key) }
        if direction != Direction(), let match = freshEnough.first(where: { $0.fits(direction) }) { return match }
        if let bridgeIndex { return held.remove(at: bridgeIndex) }
        if live && !online, let slot = reserves.firstIndex(where: { allowed($0) && $0.key != current && !skipped.contains($0.key) }) {
            return reserves.remove(at: slot)
        }
        // Restore previously played originals lazily. Cloud bookmarks must
        // never trigger network activity simply to fill a gap.
        if live, !online, let engine, engine.memory.enabled {
            for item in history.reversed() where item.sunoID == nil && item.viaFlash == wantsFlash && recordings[item.id] == nil {
                guard let key = historyKeys[item.id], key != current, !skipped.contains(key) else { continue }
                let tags = traits(for: item)
                guard !instrumentOnly || tags.contains(.instrumental),
                      let audio = engine.recent.audio(for: key) else { continue }
                var track = Track(piece: item, data: audio, key: key, traits: tags,
                                  plannedBacking: savedBacking(for: key))
                if item.viaFlash && !item.direction.sessionOnly {
                    track.submission = savedSubmission(for: key, traits: tags)
                    track.restoredBand = savedBand(for: key)
                }
                if allowed(track) { return track }
            }
        }
        if let other = freshEnough.first { return other }
        if let oldest = prior.first(where: { $0.key != current }) { return oldest }
        if let only = prior.first { return only }
        if let track = recordings[piece.id], allowed(track), live || automatic { return track }
        return nil
    }

    // Estimate a bar from the submitted tempo and meter. This is a
    // scheduling hint, never a claim about the detected audio tempo.
    private func loopDelay(_ time: Double) -> Double {
        let track = recordings[piece.id]
        let meter = track?.submission?.meter ?? piece.effectiveDirection.renderedMeter ?? "4/4"
        let parts = meter.split(separator: "/").compactMap { Double($0) }
        let bpm = Double(track?.recordedBPM ?? piece.effectiveDirection.targetBPM ?? 96)
        let beats = parts.count == 2 && parts[1] > 0 ? 4 * parts[0] / parts[1] : 4
        let bar = min(4, max(1, 60 * beats / max(1, bpm)))
        return (floor(time / bar) + 1) * bar - time
    }

    private func canEndLoop(_ player: AVAudioPlayer) -> Bool {
        started && player === output && player === automaticLoop && player.isPlaying &&
            playing && repeating && !live && wantsFlash && !online && !waiting &&
            !mutedForInput && !playingEditBuffer && !pendingChange && !onlyNextTrack &&
            currentPCM == nil && !streaming && error == nil
    }

    private func scheduleLoopExit() {
        guard loopWatch == nil, let player = automaticLoop, canEndLoop(player),
              ready || regularPreviewReady else { return }
        let time = player.currentTime
        let delay = loopDelay(time)
        guard time.isFinite, delay.isFinite, delay > 0,
              time + delay + Self.loopFade < player.duration else { return }
        loopWatch = Task { @MainActor [weak self, weak player] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self, let player, self.automaticLoop === player else { return }
            self.loopWatch = nil
            guard self.canEndLoop(player), player.duration - player.currentTime > Self.loopFade else { return }
            // A veto or a new master can arrive before the bar. Recompute
            // the same choice that the next-song preview now advertises.
            if let track = self.nextLocal(from: self.liveSupply) {
                guard track.piece.direction == self.direction, track.submission != nil,
                      !track.info.needsLengthCheck, track.seconds >= 5 * Self.loopFade else { return }
                self.beginDeparture()
                self.playFromSupply(track, overlap: true)
            } else {
                guard self.regularPreviewReady, self.startPCMIfReady(replacing: player) else { return }
            }
            self.pump()
        }
    }

    // An old loop can have minutes left. Release only this outgoing
    // player after the fade, even with the window hidden.
    private func fadeLoop(_ player: AVAudioPlayer) {
        outgoing = player
        player.setVolume(0, fadeDuration: Self.loopFade)
        Task { @MainActor [weak self, weak player] in
            try? await Task.sleep(for: .seconds(Self.loopFade + 0.05))
            guard let self, let player, self.outgoing === player else { return }
            self.stopTail()
        }
    }

    // MARK: Local playback before the WAV is ready

    private func receivePCM(_ start: Int, _ data: Data, running: Bool, item: Piece, ticket: Int,
                            plan: Piece.FlashPrompt, backing: Set<InstrumentPart>, submittedSeconds: Int) {
        guard started, revision == ticket, pending != nil, finishingLike == nil,
              !playingFavorites, !online, wantsFlash else { return }
        if let pcm = currentPCM, pcm.ticket == ticket {
            if pcm.append(start: start, data: data) { resumePCM(pcm) }
            return
        }
        // Cache frame zero of the return render while the requested WAV
        // waits. Only the matching order can admit or start this prefix.
        // The transport sends a contiguous prefix only once. If a mode
        // switch kept the producer, keep its already-started prefix too.
        // preview(for:constraints:) independently gates playback by mode.
        let continuing = start > 0 && incomingPCM?.ticket == ticket
        guard localLive || regularPreviewTicket == ticket || continuing,
              item.direction == direction || item.direction == continuationRequest?.direction else {
            incomingPCM = nil
            return
        }
        if start == 0 && running {
            incomingPCM = FlashPlayback(item: item, ticket: ticket, plan: plan, plannedBacking: backing,
                                        submittedSeconds: submittedSeconds)
        }
        // A completed page may extend a running prefix that had already
        // cleared the five-second gate, alone or alongside an admitted tail.
        // Test before appending: completion alone must never qualify it.
        guard let pcm = incomingPCM, pcm.ticket == ticket,
              running || admittedPreview === pcm || pcm.remaining >= Double(Self.resumeSeconds),
              pcm.append(start: start, data: data) else { incomingPCM = nil; return }
        if !hasOutput && liveSupply.isEmpty { waiting = true }
        if waiting { resumeIfReady() }
        else { scheduleLoopExit() }
    }

    private func startPCMIfReady(atBoundary: Bool = false, replacing loop: AVAudioPlayer? = nil) -> Bool {
        guard playbackRequested, currentPCM == nil, !streaming,
              output == nil || (atBoundary && output?.isPlaying == false) || loop.map(canEndLoop) == true,
              let pcm = playablePreview, liveSupply.isEmpty,
              pcm.remaining >= Double(Self.resumeSeconds) || (atBoundary && admittedPreview === pcm)
        else { return false }
        incomingPCM = nil
        admittedPreview = nil
        pcm.onDrain = { [weak self, weak pcm] in
            guard let self, let pcm, self.currentPCM === pcm else { return }
            if pcm.finished {
                self.transition(automatic: true)
            } else {
                self.visit.interrupted = true
                self.waiting = true
                self.gapCount += 1
            }
        }
        do { try pcm.play(volume: volume, fadeIn: loop == nil ? 0 : Self.loopFade) }
        catch { pcm.stop(); return false } // An unavailable audio route can still use the WAV.
        if loop != nil { beginDeparture() }
        output?.delegate = nil
        output = nil
        stopTail()
        if let loop { fadeLoop(loop) }
        #if SILENT_UI_TEST
        if waiting { onLiveResumeForCheck?(Double(pcm.received) / 48_000, "preview") }
        #endif
        currentPCM = pcm
        piece = pcm.item
        serial += 1
        appliedDirection = piece.direction
        pendingLike = false
        visit = ListeningVisit(eligible: !piece.direction.sessionOnly && remembersHistory)
        shouldLogPlay = false
        repeating = false
        progress = 0
        waiting = false
        beganRequestedTrack()
        return true
    }

    private func resumePCM(_ pcm: FlashPlayback) {
        guard currentPCM === pcm, playbackRequested, !pcm.running, pcm.remaining > 0 else { return }
        // Underflow must not restart on each tiny page. Once the master
        // is available, even a short remaining tail can finish normally.
        if waiting && !localLive && !pcm.finished && pcm.remaining < Double(Self.resumeSeconds) { return }
        if waiting && localLive {
            let available = availableToResume(liveSupply, admitting: true)
            guard available >= Double(Self.resumeSeconds) else { return }
            #if SILENT_UI_TEST
            onLiveResumeForCheck?(available, pcm.needsWAV ? "tail" : "pcm")
            #endif
        }
        if pcm.needsWAV, let track = recordings[pcm.item.id] {
            resumeWAV(track, at: pcm.seconds)
            return
        }
        do {
            try pcm.play(volume: volume)
            waiting = false
        } catch {
            if let track = recordings[pcm.item.id] { resumeWAV(track, at: pcm.seconds) }
            else if pcm.end == .partial {
                // No WAV can rescue this failed audio route. Release the
                // partial player so a healthy successor can take over.
                stopPCM()
                waiting = true
                resumeIfReady()
            }
            else { waiting = true }
        }
    }

    // The user can start another recording while the liked preview is
    // being mastered. Keep its single existing job and never play its
    // late packets or treat its WAV as the newly requested song.
    private func leavePreview() {
        let unfinished = previewing
        if unfinished, pendingLike, let pcm = currentPCM, pending != nil, pcm.ticket == revision {
            finishingLike = (pcm.ticket, pcm.item.id, pendingRule?.ticket == pcm.ticket ? pendingRule?.remember : nil,
                             previewLikeMoment)
            favoriteMessage("正在保存上一首的完整录音")
        }
        stopPCM()
        if unfinished && finishingLike == nil { cancelProducer() }
    }

    private func interruptPendingFavorite() {
        if finishingLike != nil || pendingLike {
            favoriteIssue = "生成已中断，未收到完整录音，这首歌没有保存到收藏。"
        }
        finishingLike = nil
        pendingLike = false
    }

    private func saveFinishedPreview(_ track: Track, rule: Bool?, moment: ListeningMemory.LikeMoment?,
                                     retry: Bool = false, automatic: Bool = false) {
        guard let favoriteLibrary else { return }
        let item = track.piece, key = track.key
        if let rule { exclude(key, remember: rule, title: item.title) }
        do {
            if !favoriteKeys.values.contains(key) {
                try writeFavorite(item, key: key, data: track.data, into: favoriteLibrary)
                favoriteKeys[item.id] = key
                favorites.insert(item, at: 0)
                failedOriginals.remove(key)
                if playingFavorites { favoriteOrder.append(key) }
                if let engine, !item.direction.sessionOnly && remembersHistory && (!retry || moment != nil) {
                    engine.memory.setLiked(true, key: key, traits: track.traits, arrangement: track.arrangement,
                        plannedBacking: track.plannedBacking, preset: track.preset,
                        language: track.vocalLanguage, bpm: track.recordedBPM,
                        instrumentRole: track.instrumentRole, bandStyle: track.bandStyle, moment: moment)
                }
            }
            removeFavoriteRetry(key)
            if retry { restoreRecentAfterSave(track) }
            favoriteMessage(automatic ? "已自动收藏《\(item.title)》" :
                            retry ? "已收藏到本机 · 可离线播放" : "上一首已收藏到本机")
        } catch { failedFavoriteSave(track, error, moment: moment, automatic: automatic) }
    }

    private func stopPCM() {
        currentPCM?.stop()
        currentPCM = nil
        pendingRule = nil
        pendingLike = false
    }

    // Commit exactly once, under the real recording key. Retain the same
    // player clock when all the immutable preview frames have arrived.
    private func finishPCM(_ pcm: FlashPlayback, track: Track) {
        let save = pendingLike, moment = previewLikeMoment
        pendingLike = false
        pcm.end = .mastered
        pcm.duration = track.seconds
        register(track, remember: pcm.keepHistory)
        if let rule = pendingRule, rule.ticket == pcm.ticket {
            pendingRule = nil
            exclude(track.key, remember: rule.remember && pcm.keepHistory)
        }
        if save && !isFavorite { like(piece, moment: moment) }
        let cursor = pcm.seconds
        if cursor >= track.seconds - 1 / 48_000 {
            if waiting && !pcm.running && visit.interrupted {
                // The output drained before this same job supplied its
                // master. Count only frames actually heard, never time
                // spent waiting or an unverified, shorter preview.
                if pcm.keepHistory, abs(cursor * 48_000 - Double(pcm.received)) < 0.5,
                   abs(track.seconds * 48_000 - Double(pcm.received)) <= 1 {
                    notePlayback()
                    beginDeparture()
                    _ = visit.sample(cursor, duration: track.seconds)
                    if let signal = visit.end(automatic: true, duration: track.seconds) { learn(signal) }
                }
                // onDrain already recorded the gap. Stay in the same wait
                // and let the normal pump enforce the five-second gate.
                stopPCM()
                return
            }
            transition(automatic: true)
        } else if abs(Double(pcm.received) / 48_000 - track.seconds) > 1 / 48_000 {
            pcm.needsWAV = true
            if waiting { resumePCM(pcm) }
            else { resumeWAV(track, at: cursor) }
        } else {
            resumePCM(pcm)
            if playing { notePlayback() }
        }
    }

    // Recover from a preview, a stopped player or a failed playback attempt.
    // The current visit, song identity and history stay intact.
    private func resumeWAV(_ track: Track, at time: Double, seeking: Bool = false) {
        do {
            let player = try AVAudioPlayer(data: track.data)
            player.volume = volume
            guard player.prepareToPlay() else {
                if currentPCM != nil { stopPCM() }
                fail()
                return
            }
            let at = seeking ? time : max(time, currentPCM?.seconds ?? time)
            player.currentTime = min(at, track.seconds)
            if currentPCM != nil { stopPCM() }
            output?.delegate = nil
            output?.stop()
            output = player
            if seeking { visit.seek(to: player.currentTime) }
            progress = player.currentTime / track.seconds
            waiting = false
            if playbackRequested {
                observeRecording(player)
                guard player.play() else { fail(); return }
                notePlayback()
            }
        } catch {
            if currentPCM != nil { stopPCM() }
            fail()
        }
    }

    // One producer, independent from playback. Only direction/source changes,
    // explicit stops and retries can invalidate the in-flight generation.
    private func cancelProducer() {
        interruptPendingFavorite()
        cancelReplayRead()
        loopWatch?.cancel()
        loopWatch = nil
        incomingPCM = nil
        if previewing {
            stopPCM()
            waiting = true
        }
        #if SUITING_MAGENTA
        stopStream()
        #endif
        preparingAhead = false
        revision += 1
        pending?.cancel()
        if online { engine?.suno.cancelJob() }
        pending = nil
        recovery?.cancel()
        recovery = nil
        if storageHold != nil { storageHold = nil }
        failures = 0
        retriedRejectedDelivery = false
        generating = false
        engine?.generation = ""
        engine?.generationError = nil
    }

    func recheckStorage() {
        if nextFavoriteCheck != nil { recheckFavoriteSpace() }
        if storageHold != nil { pump() }
        if nextHistoryCheck != nil { recheckHistorySpace() }
    }

    private func hasGenerationSpace(_ engine: GeneratorStore) -> Bool {
        let hold: StorageHold
        if let free = engine.generationFreeBytes {
            if free >= Self.generationReserve {
                if storageHold != nil {
                    storageHold = nil
                    engine.generationError = nil
                }
                return true
            }
            hold = .shortByMB(Int((Self.generationReserve - max(0, free) + 999_999) / 1_000_000))
        } else {
            hold = .unavailable
        }
        nextStorageCheck = uptime() + 5
        if storageHold != hold {
            let firstShortfall = storageDeficitMB == nil
            storageHold = hold
            engine.generation = ""
            switch hold {
            case .shortByMB(let missing):
                let available = Int(Self.generationReserve / 1_000_000) - missing
                engine.generationError = "歌曲所在磁盘可立即写入约 \(available) MB，生成需 1.5 GB，还差约 \(missing) MB。每 5 秒复查。"
                // The client can connect after the edit. Check the bounded
                // shelf once on entry, never on each free-space fluctuation.
                if firstShortfall { refillStyleBridges() }
            case .unavailable:
                engine.generationError = "暂时无法读取音乐目录的可用空间，稍后自动重试"
            }
        }
        preparingAhead = false
        if !hasOutput && !waiting { waiting = true }
        return false
    }

    // Reject before consuming a queue slot, saving a recipe or advancing
    // rotation. Allow one replacement, then use the normal failure backoff.
    private func rejectDelivery(_ message: String) {
        if retriedRejectedDelivery {
            generationFailed(message)
        } else {
            retriedRejectedDelivery = true
            pump()
        }
    }

    private func pump() {
        guard started, error == nil, !playingFavorites else { return }
        defer { prepareReplay() }
        if (historyPrefetch != nil || prefetchedBridge != nil) &&
            (!canReadBridge || !pendingChange || !liveSupply.isEmpty) {
            cancelHistoryPrefetch()
        }
        if storageHold != nil { nextStorageCheck = uptime() + 5 }
        // This also covers an empty shelf, vetoed openings and a local
        // service selected after begin(). Wait for real playable audio.
        // A pause before the first WAV must not consume it as a play.
        if wantsFlash && !online && !hasOutput && !waiting { waiting = true }
        resumeIfReady()
        scheduleLoopExit()
        if let key = joinedMaster, !localLive || !liveSupply.contains(where: { $0.key == key }) {
            joinedMaster = nil
        }
        if !deferredBandCorrections.isEmpty {
            // Don't take back music already counted toward the five seconds.
            // Once the join starts (or is abandoned), apply corrections
            // before submitting another take for the borrowed arrangement.
            if joinedMaster != nil || (admittedPreview != nil && incomingPCM === admittedPreview) { return }
            let changes = deferredBandCorrections
            deferredBandCorrections.removeAll()
            for change in changes { refreshBandLearning(change, inPump: true) }
        }
        guard pending == nil, recovery == nil, error == nil,
              !checkingStartup || (wantsFlash && server != nil) else { return }
        if online || engine?.suno.active == true {
            if online { pumpSuno() }
            return
        }
        #if SUITING_MAGENTA
        let hasStreamSource = magenta != nil
        if live, let magenta {
            if output == nil { replayBeforeStream = false }
            if !replayBeforeStream && stream == nil { startStream(magenta) }
            return
        }
        #else
        let hasStreamSource = false
        #endif
        if wantsFlash && server == nil && !hasStreamSource {
            if engine?.starting != true && engine?.warming != true {
                engine?.generationError = "本机服务已断开，等待重新连接"
            }
            return
        }
        // Pausing limits work to the immediate queue unless the listener
        // explicitly asked for one local top-up while paused.
        if preparingAhead && (extraBudget <= 0 || !canPrepareAhead) { preparingAhead = false }
        let continuous = live && wantsFlash && (playbackRequested || preparingAhead)
        let target = onlyNextTrack ? liveSupply : []
        let returning = live && !target.isEmpty ? continuationRequest : nil
        let later = returning == nil ? 0 : continuation(after: target).count
        let needsTrack = continuous || (onlyNextTrack ? target.count + later : queue.count) < (live ? liveCapacity : 1)
            || needsRegularReserve
        // Recheck even when Pause just capped the queue. A full queue
        // otherwise leaves a stale warning and prevents manual top-ups.
        if wantsFlash, let engine, (needsTrack || storageHold != nil),
           !hasGenerationSpace(engine) { return }
        guard needsTrack else {
            engine?.generation = live ? "已备好 \(buffered) 首" : "下一首已就绪"
            return
        }
        if preparingAhead { extraBudget -= 1 }
        // Fill exactly one slot for the overlay. LIVE can already render the
        // following song without waiting for the current player to finish.
        let preparingReturn = returning != nil
        let index = returning.map { self.rotation(for: $0.direction)?.next(after: later) ?? serial }
            ?? candidateIndex
        let rotation = rotationRevision
        let item = makeCandidate(index: index, for: returning?.direction)
        let client = server
        // Freeze the sampler at submission. A retry uses the normal sampler.
        let lowSupply = localLive && playbackRequested && failures == 0 && needsEarlySupply(for: item)
        let cacheSource = engine.flatMap { FlashShelf.Source(rawValue: $0.selected.rawValue) }
        // Capture the recipe at submission. A late master, a replay or a
        // heart can refer to an entirely different request from today's edit.
        let submittedPreset = client?.supportsLiveSampler == true && cacheSource == .flash &&
            item.viaFlash && !item.effectiveDirection.sessionOnly && engine?.memory.learnsPresets == true
            ? item.effectiveDirection.ace.feedbackPreset : nil
        #if SUITING_MAGENTA
        let renderer = magenta
        #endif
        revision += 1
        let ticket = revision
        engine?.generationError = nil
        generating = true
        let began = uptime()
        renderStarted = item.viaFlash ? began : nil
        pendingSingle = onlyNextTrack && !preparingReturn ? item.direction : nil
        submittedPiece = item.viaFlash ? item : nil
        submittedIndex = item.viaFlash ? index : nil
        pending = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let onUpdate: @Sendable (String) -> Void = { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self, self.revision == ticket, self.pending != nil else { return }
                        self.engine?.generation = text
                    }
                }
                // Derive metadata from the exact request that can be sent by
                // this client. A regenerated caption from a cache ID is wrong.
                let prompt = await Task.detached { () -> Piece.FlashPrompt? in
                    guard let client, item.viaFlash else { return nil }
                    return item.flashPrompt(localVocalPlan: client.supportsLiveSampler)
                }.value
                let backing: Set<InstrumentPart>
                if let prompt, !prompt.plannedBacking.isEmpty,
                   client?.acceptedPlanCaption(prompt.planCaption, lyrics: prompt.lyrics) == true {
                    backing = prompt.plannedBacking
                } else { backing = [] }
                let submittedSeconds = prompt.map { prompt in
                    let recipe = item.effectiveDirection
                    return recipe.ace.renderSettings(supported: client?.supportsLiveSampler == true,
                        shortage: lowSupply, automatic: recipe.automaticDuration,
                        instrumental: prompt.lyrics.isEmpty, bpm: prompt.bpm, beats: recipe.timesignature, duration: prompt.duration).seconds
                }
                // The automatic LIVE sampler can shorten a take. Use the
                // actual submitted duration, even if the mode changes later.
                try Task.checkCancellation()
                guard self?.revision == ticket else { return }
                self?.renderSeconds = submittedSeconds
                let preview: @Sendable (Int, Data, Bool) async -> Void = { [weak self] start, data, running in
                    guard let prompt, let submittedSeconds else { return }
                    await self?.receivePCM(start, data, running: running, item: item, ticket: ticket,
                                           plan: prompt, backing: backing, submittedSeconds: submittedSeconds)
                }
                // Keep the sampler, requested length and score chosen at
                // submission. A later LIVE switch, skip or resume can still
                // use this job's PCM without cancelling or resubmitting it.
                let streaming = item.effectiveDirection.ace.streaming
                let regularPreview = client?.supportsLiveSampler == true && cacheSource == .flash &&
                    streaming != false && (24...90).contains(submittedSeconds ?? 0)
                let instrumental = prompt?.lyrics.isEmpty == true
                let demand: @Sendable () async -> Bool = { @MainActor [weak self] in
                    guard let self, self.started, self.revision == ticket, self.pending != nil,
                          self.finishingLike == nil, !self.playingFavorites,
                          self.playbackRequested, self.failures == 0,
                          item.direction == self.direction || item.direction == self.continuationRequest?.direction
                    else { return false }
                    if self.localLive { return self.needsEarlySupply(for: item) }
                    // Respect explicit streaming for sung takes, too. During
                    // a local edit, a previous audible take distinguishes a
                    // real handoff from an automatic vocal on a cold start.
                    guard regularPreview else { return false }
                    let handoff = self.pendingChange && item.direction != Direction() && !self.consumedLocal.isEmpty
                    return (instrumental || streaming == true || handoff) &&
                        self.needsRegularPreview(for: item, ticket: ticket)
                }
                let data: Data
                #if SUITING_MAGENTA
                if let renderer, item.viaFlash {
                    data = try await renderer.render(item, progress: onUpdate)
                } else {
                    data = try await Self.render(item, client: client, prompt: prompt, lowSupply: lowSupply,
                                                 previewRequested: demand, onPCM: preview, onUpdate: onUpdate)
                }
                #else
                data = try await Self.render(item, client: client, prompt: prompt, lowSupply: lowSupply,
                                             previewRequested: demand, onPCM: preview, onUpdate: onUpdate)
                #endif
                try Task.checkCancellation()
                var fresh = await Task.detached {
                    #if SUITING_MAGENTA
                    Track(piece: item, data: data, key: ListeningMemory.recordingKey(data),
                          traits: renderer == nil ? MusicTrait.fromPiece(item, submitted: prompt) : item.magentaTraits,
                          plannedBacking: renderer == nil ? backing : [])
                    #else
                    Track(piece: item, data: data, key: ListeningMemory.recordingKey(data),
                          traits: MusicTrait.fromPiece(item, submitted: prompt), plannedBacking: backing)
                    #endif
                }.value
                guard let self, self.revision == ticket, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                let joined = self.admittedPreview != nil && self.incomingPCM === self.admittedPreview
                self.incomingPCM = nil
                guard fresh.seconds.isFinite, fresh.seconds > 0 else {
                    self.generationFailed("生成的音频无法播放")
                    return
                }
                let active = self.currentPCM.flatMap { $0.ticket == ticket ? $0 : nil }
                if let prompt, let submittedSeconds, !self.online {
                    fresh.source = cacheSource
                    fresh.submission = .init(item.effectiveDirection, prompt: prompt, duration: submittedSeconds)
                    if client?.supportsLiveSampler == true, cacheSource == .flash {
                        fresh.lyricSheet = prompt.lyricSheet(for: item)
                    }
                }
                if active?.keepHistory != false, self.engine?.memory.learnsPresets == true {
                    fresh.preset = submittedPreset
                }
                if let waiting = self.finishingLike, waiting.ticket == ticket, waiting.id == item.id {
                    self.finishingLike = nil
                    self.saveFinishedPreview(fresh, rule: waiting.rule, moment: waiting.moment)
                    self.pump()
                    return
                }
                if active == nil { self.serial += 1 }
                if active == nil, self.blockedRecordings.contains(fresh.key) {
                    self.rejectDelivery("连续返回已排除的录音，请稍后重试")
                    return
                }
                let parked = preparingReturn && self.onlyNextTrack
                let limits = parked ? self.continuationRequest?.constraints ?? self.requestPreferences : self.requestPreferences
                let target = parked ? self.continuationRequest?.direction ?? self.direction : self.direction
                // Recheck the whole plan just like an unplayed PCM preview.
                // A corrected pairing can change without changing Direction.
                // A preview already being heard must still finish normally.
                let eligible = limits.accepts(fresh) && (!item.viaFlash || !self.wantsFlash || item.direction == target)
                if active == nil && !eligible {
                    self.rejectDelivery("新录音与当前偏好不符，请稍后重试")
                    return
                }
                if active == nil && item.viaFlash && client != nil && (self.unavailableKeys.contains(fresh.key) ||
                    self.queue.contains(where: { $0.key == fresh.key }) ||
                    self.reserves.contains(where: { $0.key == fresh.key })) {
                    self.rejectDelivery("连续返回重复录音，请稍后重试")
                    return
                }
                self.retriedRejectedDelivery = false
                self.failures = 0
                if item.viaFlash && client != nil {
                    // Only successful distinct renders advance their own
                    // programme. A superseded take cannot restore its phase.
                    if self.rotationRevision == rotation, self.remembersHistory {
                        if item.direction == Direction() { self.automaticRotation.nextRender = index + 1 }
                        else if item.direction == self.controlledDirection { self.controlledRotation.nextRender = index + 1 }
                    }
                    self.timing.generated(seconds: fresh.seconds, elapsed: self.uptime() - began)
                }
                if eligible, active?.keepHistory != false, item.viaFlash && item.direction == Direction(), let cacheSource {
                    self.engine?.memory.rememberCached(fresh.key, traits: fresh.traits, direction: item.effectiveDirection,
                                                       plannedBacking: fresh.plannedBacking, preset: fresh.preset,
                                                       recording: fresh.submission)
                    Task(priority: .utility) { [shelf = self.shelf] in await shelf.save(data, source: cacheSource) }
                }
                if joined { self.joinedMaster = fresh.key }
                if let active {
                    self.finishPCM(active, track: fresh)
                } else if parked {
                    self.reserves.append(fresh)
                    self.trimReserves()
                } else if self.onlyNextTrack {
                    self.queue.append(fresh)
                    self.arrangeLocalSupply()
                    if !self.hasOutput { self.waiting = true }
                } else if self.currentPCM == nil && !self.buffering && (self.output == nil || self.waiting) &&
                            (!self.wantsFlash || !self.waiting || self.playbackRequested) {
                    self.play(fresh)
                } else {
                    if self.queue.count >= self.liveCapacity {
                        // An adjusted take stays in RAM only. Do not replace
                        // an already prepared song every time one finishes.
                        self.reserves.append(fresh)
                        self.trimReserves()
                    } else { self.queue.append(fresh) }
                }
                self.pump()
            } catch {
                guard let self, self.revision == ticket, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                self.incomingPCM = nil
                // LiveCheck builds Deck with its isolated mock FlashClient, so
                // keep this boundary independent of the concrete client type.
                let hardPlanFailure = ["本机生成计划没有遵循明确的速度", "请检查音乐生成参数", "这些生成参数需要"]
                    .contains(where: error.localizedDescription.hasPrefix)
                self.generationFailed(error.localizedDescription, retry: !hardPlanFailure)
            }
        }
    }

    private func enqueueSuno(_ clips: [SunoClip], for item: Piece) {
        var template = item
        template.sunoID = clips.first?.id
        let traits = MusicTrait.fromPiece(template)
        for clip in clips {
            let song = Piece(id: self.serial, direction: item.direction,
                             personalization: item.personalization, sunoID: clip.id)
            let fresh = Track(piece: song, data: clip.data, key: "suno:" + clip.id, traits: traits)
            self.serial += 1
            if !fresh.fits(self.direction) {
                self.held = Array(([fresh] + self.held).prefix(10))
            } else if !self.hasOutput || self.waiting { self.play(fresh) }
            else { self.queue.append(fresh) }
        }
    }

    private func pumpSuno() {
        guard let session = engine?.suno, let batch = session.batchID, session.canGenerate,
              playing || submittedBatch != batch else { return }
        // Keep both takes from a Suno call. Pausing never starts a second paid request.
        guard queue.isEmpty || (live && playing && queue.count <= liveCapacity - 2) else { return }
        submittedBatch = batch
        let item = candidate
        revision += 1
        let ticket = revision
        generating = true
        pending = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let clips = try await session.render(item)
                guard let self, self.revision == ticket, session.active, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                self.enqueueSuno(clips, for: item)
                self.pump()
            } catch {
                guard let self, self.revision == ticket, !Task.isCancelled else { return }
                self.pending = nil
                self.generating = false
                // The service may already have billed the user. No timed retries.
            }
        }
    }

    private func generationFailed(_ message: String, retry: Bool = true) {
        if finishingLike != nil { interruptPendingFavorite() }
        let lostPreview = previewing && currentPCM?.ticket == revision
        if lostPreview, let pcm = currentPCM {
            // Keep scheduled frames and their clock. The normal drain callback
            // will hand off without cancelling the new producer. Do not write
            // an incomplete recording, listening vote or pending favorite.
            pcm.end = .partial
            pendingRule = nil
            pcm.duration = Double(pcm.received) / Double(FlashPlayback.rate)
            visit = ListeningVisit()
            if pendingLike { favoriteIssue = "没有收到完整录音，这一首未能保存到喜欢。" }
            pendingLike = false
            if !pcm.running && pcm.remaining == 0 {
                // The drain already ran while the request was in flight.
                stopPCM()
                waiting = true
            }
        }
        engine?.generation = ""
        engine?.generationError = message
        preparingAhead = false
        guard live, retry else {
            if !hasOutput { playbackRequested = false; error = "生成失败，点击播放重试" }
            return
        }
        failures += 1
        // Use the remaining audio to start one immediate local retry with
        // the standard sampler. Sustained errors retain the normal backoff.
        let delay = lostPreview && failures == 1 ? 0 : [5, 15, 30][min(failures - 1, 2)]
        let ticket = revision
        recovery = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.started, self.revision == ticket else { return }
            self.recovery = nil
            self.pump()
        }
    }

    private func stopTail() {
        outgoing?.stop()
        outgoing = nil
    }

    private func play(_ track: Track, overlap: Bool = false, repeatPlay: Bool = false,
                      manualReplay: Bool = false, bridge: BridgeKind? = nil) {
        let bridging = bridge != nil
        var track = playingFavorites || manualReplay || repeatPlay ? track : selectedTrack(track)
        if bridging, direction.sessionOnly {
            // Keep the real identity and controls. The private visit must
            // stay private even if saved, followed or replayed later.
            var original = track.piece.direction
            original.sessionOnly = true
            var recipe = track.piece.personalization
            recipe?.sessionOnly = true
            let item = Piece(id: track.piece.id, direction: original, viaFlash: true, personalization: recipe,
                             savedTitle: track.piece.title)
            let stamp = track.savedAt
            track = Track(piece: item, data: track.data, key: track.key, traits: track.traits, seconds: track.seconds,
                          arrangement: track.arrangement, plannedBacking: track.plannedBacking)
            track.savedAt = stamp
        }
        #if SUITING_MAGENTA
        if manualReplay, magenta != nil && live && !online {
            stopStream()
            replayBeforeStream = true
        }
        #endif
        do {
            let player = try AVAudioPlayer(data: track.data)
            let old = output
            let leavingLoop = old != nil && old === automaticLoop
            let remaining = (old?.duration ?? 0) - (old?.currentTime ?? 0)
            let fade = overlap && old?.isPlaying == true && remaining > Self.minimumFadeSeconds
            player.volume = fade ? 0 : volume
            guard player.prepareToPlay() else { fail(); return }
            if playbackRequested {
                observeRecording(player)
                guard player.play() else { fail(); return }
            }
            if manualReplay {
                departure = nil
                sampleBeforeLeaving()
                editBuffer.removeAll()
            }
            if currentPCM != nil {
                leavePreview()
            }
            old?.delegate = nil
            stopTail()
            if fade, leavingLoop, let old {
                fadeLoop(old)
                player.setVolume(volume, fadeDuration: Self.loopFade)
            } else if fade {
                outgoing = old
                let duration = min(1.45, remaining)
                old?.setVolume(0, fadeDuration: duration)
                player.setVolume(volume, fadeDuration: duration)
            } else { old?.stop() }
            output = player
            playingEditBuffer = bridging
            playingSingle = false
            if bridge != .selectedRecent {
                appliedDirection = track.fits(direction) ? direction : track.piece.direction
            }
            visit = ListeningVisit(eligible: !bridging && !repeatPlay && (!playingFavorites || manualReplay) &&
                                   !track.piece.direction.sessionOnly && remembersHistory,
                                   replay: manualReplay)
            repeating = repeatPlay
            waiting = false
            error = nil
            progress = 0
            register(track, repeatPlay: repeatPlay, manualReplay: manualReplay, selectedRecent: bridge == .selectedRecent)
            if playbackRequested && !playingFavorites && !manualReplay && !repeatPlay && !bridging { beganRequestedTrack() }
        } catch { fail() }
    }

    private func register(_ track: Track, repeatPlay: Bool = false, manualReplay: Bool = false,
                          remember: Bool = true, selectedRecent: Bool = false) {
        cancelReplayRead()
        if !repeatPlay && !manualReplay && !playingEditBuffer { rotationKeys.removeAll() }
        reversibleRuleKey = nil
        piece = track.piece
        if selectedRecent {
            // Leave order, timestamps, prior-session exclusions and votes
            // untouched. Keep the genuine original available for a heart.
            recordings[piece.id] = track
            shouldLogPlay = false
            fallbackCount += 1
            if playing { notePlayback() } else { trimHistory() }
            return
        }
        if piece.viaFlash && piece.sunoID == nil {
            if manualReplay || playingFavorites {
                // All collection entries, including automatic advances,
                // use the original recording even when its piece ID differs.
                // Consume its queued copies without inventing a replay vote.
                queue.removeAll { $0.key == track.key }
                reserves.removeAll { $0.key == track.key }
            }
            let fingerprint = track.key.hashValue
            consumedLocal = [fingerprint] + consumedLocal.filter { $0 != fingerprint }.prefix(29)
        }
        if !remember {
            recordings[piece.id] = retainedAudio(track)
            shouldLogPlay = false
            return
        }
        if !playingFavorites, !playingEditBuffer, !repeatPlay, !manualReplay, remembersHistory,
           piece.direction == Direction() || (piece.viaFlash && piece.direction == controlledDirection),
           piece.viaFlash || piece.sunoID != nil {
            let palette = piece.viaFlash ? engine.map { Palette(track, ignoring: $0.memory.correctedTraits) } : nil
            if piece.direction == Direction() { automaticRotation.heard(palette) }
            else { controlledRotation.heard(palette) }
        }
        history = [piece] + history.filter { $0.id != piece.id && historyKeys[$0.id] != track.key }.prefix(29)
        historyKeys[piece.id] = track.key
        recordings[piece.id] = track
        if piece.direction.sessionOnly { recentIssues[track.key] = nil }
        let heardPreviously = previousSession.remove(track.key) != nil
        shouldLogPlay = (!repeatPlay || heardPreviously) && remembersHistory &&
            !(playingEditBuffer && direction.sessionOnly)
        if repeatPlay { fallbackCount += 1 }
        if manualReplay { skipped.removeAll { $0 == track.key } }
        if playing { notePlayback() } else { trimHistory() }
    }

    // Reconcile after writing. An entry evicted from the on-disk history
    // must not leave an unplayable row. Keep a bounded set of actual takes
    // for immediate replay when disk space is scarce.
    private func trimHistory() {
        let stored = Set(remembersHistory ? engine?.recent.items.map(\.key) ?? [] : [])
        let saved = Set(favoriteKeys.values)
        var remaining = historyAudioLimit
        var keepAudio = Set<Int>()
        var retained = [Piece]()
        for item in history {
            guard let key = historyKeys[item.id] else { continue }
            let onDisk = stored.contains(key)
            let backed = onDisk || saved.contains(key) || item.sunoID != nil
            if let track = recordings[item.id],
               item.id == piece.id ||
                (track.data.count <= remaining && (retained.count < 6 || !onDisk || item.sunoID != nil)) {
                keepAudio.insert(item.id)
                remaining = max(0, remaining - track.data.count)
            }
            // Keep a playable recent row while this exact original is
            // already retained by the bounded favorite queue. Use its
            // sanitized snapshot, never a second copy or a lyric sheet.
            if !backed && !keepAudio.contains(item.id) && remembersHistory && !item.direction.sessionOnly,
               (recentIssues[key] == .lowSpace || detachedRecent.contains(key)), playedAt[key] != nil,
               let pending = unsavedFavorites.first(where: { $0.key == key && $0.track.piece.id == item.id }) {
                recordings[item.id] = pending.track
                keepAudio.insert(item.id)
            }
            guard backed || keepAudio.contains(item.id) else { continue }
            retained.append(item)
            if !onDisk && !item.direction.sessionOnly && remembersHistory && playedAt[key] != nil &&
                recentIssues[key] == nil {
                recentIssues[key] = .outsideWindow
            }
        }
        if retained.count != history.count { history = retained }
        let ids = Set(retained.map(\.id))
        historyKeys = historyKeys.filter { ids.contains($0.key) }
        sessionTracks = sessionTracks.filter { ids.contains($0.key) }
        let keys = Set(historyKeys.values)
        playedAt = playedAt.filter { keys.contains($0.key) }
        detachedRecent.formIntersection(keys)
        if engine == nil { keepAudio.formUnion(favoriteKeys.keys) }
        recordings = recordings.filter { keepAudio.contains($0.key) || $0.key == piece.id }
        if playingEditBuffer { prepareHistoryBridge() }
        let issues = recentIssues.filter { keys.contains($0.key) }
        if issues != recentIssues { recentIssues = issues }
    }

    private func notePlayback() {
        watchRecordingEnd()
        defer { trimHistory() }
        if !playingFavorites, remembersHistory, !playingEditBuffer, !repeating, !online, piece.viaFlash, piece.sunoID == nil,
           !piece.direction.sessionOnly, !piece.effectiveDirection.sessionOnly,
           piece.id != clearedRecordingID, let track = recordings[piece.id] {
            sessionTracks[piece.id] = track.info
        }
        guard shouldLogPlay, !piece.direction.sessionOnly, let engine, engine.memory.enabled,
              let track = recordings[piece.id] else { return }
        shouldLogPlay = false
        let date = Date()
        playedAt[track.key] = date
        storeRecent(track, in: engine, at: date)
    }

    private func storeRecent(_ track: Track, in store: GeneratorStore, at date: Date) {
        let item = track.piece
        detachedRecent.remove(track.key)
        let result = store.recent.remember(key: track.key, title: item.title, viaFlash: item.viaFlash,
            artwork: artwork(for: item), traits: track.traits, data: track.data, playedAt: date,
            plannedBacking: track.plannedBacking, preset: store.memory.learnsPresets ? track.preset : nil,
            vocalLanguage: store.memory.learnsLanguage ? track.vocalLanguage : nil,
            bpm: store.memory.learnsTempo ? track.recordedBPM : nil, instrumentRole: track.instrumentRole,
            bandStyle: track.bandStyle, suggestedBand: track.submission?.suggestedBand,
            meter: track.submission?.meter, keyscale: track.submission?.key,
            drumPart: track.submission?.drumPart, sectionDrums: track.submission?.sectionDrums == true,
            requestedSeconds: track.submission?.requestedSeconds)
        recentIssues[track.key] = result == .saved ? nil : result
        if result == .lowSpace && nextHistoryCheck == nil { nextHistoryCheck = uptime() + 5 }
    }

    private var pendingHistory: [Int] {
        guard remembersHistory else { return [] }
        return history.compactMap { item in
            guard !item.direction.sessionOnly, let key = historyKeys[item.id],
                  let issue = recentIssues[key], issue == .lowSpace || issue == .unavailable,
                  recordings[item.id]?.key == key else { return nil }
            return item.id
        }
    }

    var retryingHistory: Bool { historyWriter != nil }

    var historyRetryTitle: String? {
        if retryingHistory { return "正在保存…" }
        guard !pendingHistory.isEmpty else { return nil }
        return recentIssues.values.contains(.lowSpace) ? "空间不足 · 重试保存" : "未存入记录 · 重试"
    }

    var historyRetryHint: String {
        let pending = pendingHistory
        let low = pending.filter { id in historyKeys[id].map { recentIssues[$0] == .lowSpace } ?? false }.count
        var hint = "重新保存最近听过的 \(pending.count) 首歌，保留原播放时间。"
        if low > 0 { hint += "腾出空间后自动补存其中 \(low) 首。" }
        if pending.count > low { hint += "另有 \(pending.count - low) 首需手动重试。" }
        return hint
    }

    private func cancelHistoryWrites() {
        historyWriter?.cancel()
        historyWriter = nil
        nextHistoryCheck = nil
    }

    func retryHistory() {
        writeHistory(pendingHistory)
    }

    private func recheckHistorySpace() {
        nextHistoryCheck = nil
        guard started, let engine, remembersHistory else { return }
        let pending = pendingHistory.compactMap { id -> (id: Int, key: String, bytes: Int)? in
            guard let track = recordings[id], recentIssues[track.key] == .lowSpace else { return nil }
            return (id, track.key, track.data.count)
        }
        guard !pending.isEmpty else { return }
        nextHistoryCheck = uptime() + 5
        guard !retryingHistory else { return }
        // Do not run a write loop every five seconds or open WAVs just
        // to test space. Other errors still require an explicit retry.
        let ready = engine.recent.retryableAfterLowSpace(pending.map { ($0.key, $0.bytes) })
        writeHistory(pending.compactMap { ready.contains($0.key) ? $0.id : nil }, automatic: true)
    }

    private func writeHistory(_ ids: [Int], automatic: Bool = false) {
        guard !retryingHistory, !ids.isEmpty else { return }
        // Keep a retry separate from playback and preference feedback.
        // Never capture audio or a private recipe across a suspension.
        historyWriter = Task { @MainActor [weak self] in
            for id in ids {
                guard !Task.isCancelled, let self, self.started, let store = self.engine,
                      store.memory.enabled else { return }
                if self.pendingHistory.contains(id), let track = self.recordings[id],
                   !automatic || self.recentIssues[track.key] == .lowSpace,
                   let date = self.playedAt[track.key] {
                    self.storeRecent(track, in: store, at: date)
                    self.trimHistory()
                }
                try? await Task.sleep(for: .milliseconds(90))
            }
            if !Task.isCancelled { self?.historyWriter = nil }
        }
    }

    private nonisolated static func render(_ item: Piece, client: FlashClient?, prompt: Piece.FlashPrompt?, lowSupply: Bool,
                                           previewRequested: @escaping @Sendable () async -> Bool,
                                           onPCM: @escaping @Sendable (Int, Data, Bool) async -> Void,
                                           onUpdate: @escaping @Sendable (String) -> Void) async throws -> Data {
        if let client, let prompt {
            let recipe = item.effectiveDirection
            try Task.checkCancellation()
            let score = prompt.scoreForPlayback(shortage: lowSupply,
                accepted: client.supportsLiveSampler &&
                    client.acceptedPlanCaption(prompt.planCaption, lyrics: prompt.lyrics), controls: recipe.ace)
            return try await client.generate(caption: prompt.caption, lyrics: prompt.lyrics,
                bpm: prompt.bpm, duration: prompt.duration, seed: prompt.seed,
                keyscale: recipe.renderedKey, timesignature: recipe.timesignature,
                language: prompt.language, liveShortage: lowSupply,
                automaticDuration: recipe.automaticDuration,
                planCaption: prompt.planCaption, useScore: score, controls: recipe.ace,
                previewRequested: previewRequested, onPCM: onPCM, progress: onUpdate)
        }
        return await Task.detached(priority: .userInitiated) { item.audio() }.value
    }

    private func fail() {
        stopTail()
        output?.pause()
        error = "未能播放，按播放键重试"
        playbackRequested = false
    }

    // On some devices currentTime reaches the exact end well before the
    // delegate fires. Sleep until the expected boundary, then consult the
    // actual player. A timer alone cannot prove a song was heard.
    private func watchRecordingEnd() {
        endWatch?.cancel()
        guard !playingFavorites, let player = output, player.isPlaying, player.duration.isFinite, player.duration > 0,
              piece.viaFlash, piece.sunoID == nil else { return }
        let remaining = player.duration - player.currentTime
        endWatch = Task { @MainActor [weak self, weak player] in
            var delay = remaining
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(max(0.004, delay)), tolerance: .milliseconds(1)) }
                catch { return }
                guard !Task.isCancelled, let self, self.started, let player, self.output === player,
                      self.playing, !self.waiting, !self.online, self.wantsFlash,
                      self.currentPCM == nil, self.error == nil, player.isPlaying else { return }
                delay = player.duration - player.currentTime
                guard delay.isFinite else { return }
                if delay > 0 { continue }
                // LIVE must resolve even an empty queue at the last frame.
                // Otherwise a short delivery during the delegate delay can
                // bypass the five-second restart gate. The transition ranks
                // current stock after feedback and can admit a PCM prefix.
                guard self.localLive || (!self.live && (!self.liveSupply.isEmpty || self.regularPreviewReady ||
                       self.editBridge != nil)) else { return }
                self.endWatch = nil
                self.finishRecording(player, draining: true)
                return
            }
        }
    }

    private func finishRecording(_ player: AVAudioPlayer, draining: Bool) {
        // The delegate can arrive after the cursor has reset to zero.
        if playing, !waiting, let signal = visit.sample(player.duration, duration: player.duration) {
            learn(signal)
        }
        if playingFavorites {
            playNextFavorite(order: favoriteOrder)
            return
        }
        transition(automatic: true, draining: draining)
        if draining {
            stopTail()
            outgoing = player
        }
    }

    // A seek or resume reuses AVAudioPlayer. Scope both success and failure
    // to the uninterrupted run that scheduled them, not just the player.
    private func observeRecording(_ player: AVAudioPlayer) {
        let observer = RecordingDelegate(self)
        recordingDelegate = observer
        player.delegate = observer
    }

    private final class RecordingDelegate: NSObject, AVAudioPlayerDelegate {
        private weak var deck: Deck?

        init(_ deck: Deck) { self.deck = deck }

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            Task { @MainActor [weak self, weak player] in
                guard let self, let deck = self.deck, let player else { return }
                if deck.outgoing === player {
                    if !player.isPlaying { deck.outgoing = nil }
                    return
                }
                guard deck.recordingDelegate === self, deck.output === player, deck.playbackRequested,
                      !deck.waiting, deck.error == nil else { return }
                guard flag else { deck.fail(); return }
                guard !player.isPlaying else { return }
                deck.finishRecording(player, draining: false)
            }
        }
    }
}

// MARK: - Real-time local instrumental playback
private extension Deck {
    #if SUITING_MAGENTA
    func startStream(_ session: MagentaSession) {
        revision += 1
        let ticket = revision
        generating = true
        engine?.generationError = nil
        engine?.generation = "Magenta · 正在准备音乐"
        let first = makeCandidate(index: serial)
        let radio = MagentaLive(session: session, first: first, next: { [weak self] in
            guard let self else { return first }
            self.serial += 1
            return self.makeCandidate(index: self.serial)
        }, onAir: { [weak self] block in
            guard let self, self.revision == ticket else { return }
            self.receive(block)
        }, status: { [weak self] count, gap in
            guard let self, self.revision == ticket else { return }
            self.queuedSeconds = count
            if gap { self.gapCount += 1; self.waiting = true }
        }, failure: { [weak self] error in
            guard let self, self.revision == ticket else { return }
            self.stopStream()
            self.bridgeFromLive()
            self.generationFailed(error.localizedDescription)
        })
        stream = radio
        radio.setVolume(volume)
        if playing { radio.resume() }
    }

    func receive(_ block: MagentaLive.Block) {
        if !streaming {
            output?.delegate = nil
            stopTail()
            outgoing = output
            output = nil
            outgoing?.setVolume(0, fadeDuration: 0.5)
            streaming = true
            failures = 0
            error = nil
            repeating = false
            shouldLogPlay = false
            engine?.generation = "Magenta · 边听边生成"
        }
        if !streamPCM.isEmpty && piece.id != block.piece.id {
            finishStreamTrack()
        }
        if streamPCM.isEmpty {
            piece = block.piece
            streamPCM.reserveCapacity(60 * MagentaSession.bytesPerSecond)
        }
        if appliedDirection != block.piece.direction || streamPCM.isEmpty {
            appliedDirection = block.piece.direction
            streamTraits = block.piece.magentaTraits
        }
        streamPCM.append(block.pcm)
        waiting = false
        progress = Double(streamPCM.count) / Double(60 * MagentaSession.bytesPerSecond)
    }

    private func streamTrack() -> Track {
        let audio = MagentaSession.wav(streamPCM)
        return Track(piece: piece, data: audio, key: ListeningMemory.recordingKey(audio), traits: streamTraits,
                     seconds: Double(streamPCM.count / MagentaSession.bytesPerSecond))
    }

    func finishStreamTrack() {
        guard !streamPCM.isEmpty else { return }
        let length = streamPCM.count / MagentaSession.bytesPerSecond
        defer { streamPCM = Data() }
        // A heart saves a playable snapshot immediately, keeping its key stable.
        let track = (isFavorite(piece) ? recordings[piece.id] : nil) ?? streamTrack()
        history = [piece] + history.filter { $0.id != piece.id && historyKeys[$0.id] != track.key }.prefix(29)
        historyKeys[piece.id] = track.key
        recordings[piece.id] = track
        if length >= 60 { learn(.finished) }
        shouldLogPlay = remembersHistory
        notePlayback()
    }

    func stopStream() {
        guard let stream else { return }
        stream.stop()
        self.stream = nil
        if streaming { finishStreamTrack() }
        serial += 1
        queuedSeconds = 0
        streaming = false
        generating = false
        waiting = false
        stopTail()
        engine?.generation = ""
    }
    #endif

    func bridgeFromLive() {
        guard started, output == nil else { return }
        // Source changes may happen after a direction edit. Bridge only a
        // recording that still satisfies the current request. Explicit replay
        // remains available through `replay`, while automatic handoff must not
        // resurrect a stale local track when entering the online provider.
        func allowed(_ track: Track) -> Bool { track.fits(direction) }
        if let index = reserves.firstIndex(where: allowed) { playReserve(index, overlap: false) }
        else if let previous = history.lazy.compactMap({ self.recordings[$0.id] })
            .first(where: { $0.piece.sunoID == nil && $0.seconds >= 15 && allowed($0) }) {
            play(previous, repeatPlay: true)
        }
        else if let song = recordings[piece.id], allowed(song) { play(song, repeatPlay: true) }
    }
}
