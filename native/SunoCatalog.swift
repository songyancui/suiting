import Combine
import Foundation

struct SunoSong: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    var details: String = ""
}

struct SunoPage: Sendable {
    let songs: [SunoSong]
    let cursor: String?
}

extension SunoClient {
    func songs(cursor: String? = nil) async throws -> SunoPage {
        let connection = try await connect()
        var args: Object = ["limit": 20]
        if let cursor { args["cursor"] = cursor }
        let result = try await call("library-list", args, on: connection)
        guard let rows = result["items"] as? [Object] else { throw SunoFailure.unavailable }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let compact = ISO8601DateFormatter()
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "zh_CN")
        clock.dateFormat = "M/d HH:mm"
        var seen = Set<String>()
        let songs = rows.compactMap { item -> SunoSong? in
            guard let id = item["id"] as? String, Self.validID(id),
                  item["status"] as? String == "complete", seen.insert(id).inserted else { return nil }
            let title = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var details: [String] = []
            if let stamp = item["created_at"] as? String,
               let date = parser.date(from: stamp) ?? compact.date(from: stamp) { details.append(clock.string(from: date)) }
            if let meta = item["metadata"] as? Object, let duration = meta["duration"] as? Double,
               duration.isFinite, (0...86400).contains(duration) {
                let seconds = Int(duration.rounded())
                details.append(String(format: "%d:%02d", seconds / 60, seconds % 60))
            }
            return SunoSong(id: id, title: title.isEmpty ? "未命名" : String(title.prefix(120)),
                            details: details.joined(separator: " · "))
        }
        let next = result["next_cursor"] as? String
        return SunoPage(songs: songs, cursor: next != cursor && next?.isEmpty == false ? next : nil)
    }
}

/// One user action, one song and one login. Confirmation is never persisted
/// or transferred across a tab switch, a sign-out or a new authorization.
@MainActor final class SunoCatalog: ObservableObject {
    struct Consent: Identifiable {
        let id = UUID()
        let epoch: UUID
        let song: SunoSong
        let remaining: Int?
    }

    @Published var offline = false
    @Published private(set) var songs: [SunoSong] = []
    @Published private(set) var cursor: String?
    @Published private(set) var fetching = false
    @Published private(set) var busyID: String?
    @Published private(set) var confirmingCharge = false
    @Published private(set) var consent: Consent?
    @Published var web: SunoSong?
    @Published var notice: String?
    @Published var askToAuthorize = false
    private var work: Task<Void, Never>?
    private var pageTask: Task<Void, Never>?
    private var operation = UUID()
    private var pageID = UUID()
    private var sessionID: UUID?

    func reset(_ session: SunoSession) {
        cancel()
        sessionID = session.accountEpoch
        songs = []
        cursor = nil
        notice = nil
        offline = !session.signedIn
        if session.signedIn { load(session) }
    }

    func cancel() {
        pageID = UUID()
        operation = UUID()
        work?.cancel()
        pageTask?.cancel()
        work = nil
        pageTask = nil
        fetching = false
        busyID = nil
        confirmingCharge = false
        consent = nil
        askToAuthorize = false
        web = nil
    }

    func load(_ session: SunoSession, more: Bool = false) {
        guard session.signedIn, !fetching, !more || cursor != nil else { return }
        let ticket = UUID()
        let epoch = session.accountEpoch
        let cursor = more ? self.cursor : nil
        pageID = ticket
        fetching = true
        notice = nil
        pageTask = Task { [weak self] in
            defer { if self?.pageID == ticket { self?.fetching = false } }
            do {
                let api = try await session.client()
                let page = try await api.songs(cursor: cursor)
                guard let self, !Task.isCancelled, ticket == self.pageID, session.signedIn,
                      session.accountEpoch == epoch else { return }
                let existing = Set(self.songs.map(\.id))
                self.songs = more ? self.songs + page.songs.filter { !existing.contains($0.id) } : page.songs
                self.cursor = page.cursor
            } catch {
                if self?.pageID == ticket && !Task.isCancelled && epoch == session.accountEpoch {
                    self?.notice = "曲库暂时无法读取，请刷新或在 Suno 查看。"
                }
            }
        }
    }

    func stream(_ song: SunoSong, session: SunoSession,
                ready: @escaping (Data) -> Void, fallback: @escaping () -> Void) {
        guard busyID == nil, consent == nil, session.signedIn, sessionID == session.accountEpoch else { return }
        let ticket = UUID()
        operation = ticket
        notice = nil
        busyID = song.id
        work = Task { [weak self] in
            defer { if self?.operation == ticket { self?.busyID = nil } }
            do {
                let data = try await session.replay(id: song.id)
                guard !Task.isCancelled, self?.operation == ticket,
                      self?.sessionID == session.accountEpoch && session.signedIn else { return }
                ready(data)
            } catch {
                guard !Task.isCancelled, self?.operation == ticket,
                      self?.sessionID == session.accountEpoch && session.signedIn else { return }
                self?.notice = error.localizedDescription
                fallback()
            }
        }
    }

    func download(_ song: SunoSong, session: SunoSession) {
        guard busyID == nil, consent == nil, session.signedIn, sessionID == session.accountEpoch else { return }
        guard session.canDownload else { askToAuthorize = true; return }
        start(song, session: session, confirmed: false)
    }

    func decline() { consent = nil }

    func approve(_ ticket: Consent, session: SunoSession) {
        guard ticket.id == consent?.id else { return }
        consent = nil
        guard ticket.epoch == session.accountEpoch, sessionID == ticket.epoch, session.canDownload else { return }
        start(ticket.song, session: session, confirmed: true)
    }

    private func start(_ song: SunoSong, session: SunoSession, confirmed: Bool) {
        guard busyID == nil, !session.authorizing, session.canDownload,
              !session.files.items.contains(where: { $0.id == song.id }) else { return }
        let epoch = session.accountEpoch
        let ticket = UUID()
        operation = ticket
        busyID = song.id
        confirmingCharge = confirmed
        notice = nil
        work = Task { [weak self] in
            defer {
                if self?.operation == ticket {
                    self?.confirmingCharge = false
                    self?.busyID = nil
                }
                if confirmed && session.accountEpoch == epoch { session.refreshUsage() }
            }
            do {
                let api = try await session.client()
                guard !Task.isCancelled, epoch == session.accountEpoch, session.canDownload else { return }
                let response = try await api.fetchDownload(id: song.id, confirm: confirmed)
                guard let self, !Task.isCancelled, self.operation == ticket,
                      epoch == session.accountEpoch, session.canDownload else { return }
                switch response {
                case .requiresCredit(let remaining):
                    guard !confirmed else { self.notice = "请先在 Suno 核对下载额度。"; return }
                    self.consent = Consent(epoch: epoch, song: song, remaining: remaining)
                case .ready(let data):
                    try session.files.save(id: song.id, title: song.title, data: data)
                    self.notice = "已保存到「已下载」，可以离线播放。"
                }
            } catch {
                guard !Task.isCancelled, self?.operation == ticket, epoch == session.accountEpoch else { return }
                self?.notice = error.localizedDescription
            }
        }
    }
}
