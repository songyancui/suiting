import Foundation
import Combine

/// The browser grant and the right to spend song credits are separate.
/// Every batch is explicitly authorized in the settings window and expires on quit.
@MainActor final class SunoSession: ObservableObject {
    private let auth = SunoAuth()
    let files: SunoFiles
    @Published private(set) var accountEpoch = UUID()
    @Published private(set) var authorizationIssue: String?
    var canDownload: Bool { signedIn && auth.canDownload }
    var playbackScopeGranted: Bool { signedIn && auth.playbackScopeGranted }
    var canUpgrade: Bool { signedIn && !authorizing && currentJob == nil && remaining == 0 }
    var unplayedTitle: String? { unplayedPiece?.title }
    private var grantChanges: AnyCancellable?
    private var loginChanges: AnyCancellable?
    private var loginTask: Task<Void, Never>?
    private var accountTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var unplayedPiece: Piece?
    @Published private(set) var unplayed: SunoPlaybackIssue?
    let recovered = PassthroughSubject<(Piece, [SunoClip]), Never>()
    var retrying: Bool { unplayed != nil && currentJob != nil }
    private var loginID = UUID()
    @Published private var currentJob: UUID?
    @Published private(set) var signedIn = false
    @Published private(set) var authorizing = false
    @Published private(set) var loginStage: SunoAuth.Stage = .connecting
    @Published private(set) var copiedLoginLink: Bool?
    @Published private(set) var usage = ""
    @Published private(set) var issue: String?
    @Published private(set) var progress = ""
    @Published private(set) var remaining = 0
    @Published private(set) var batchID: UUID?
    var active: Bool { batchID != nil }
    var canBegin: Bool { signedIn && !authorizing && currentJob == nil && unplayed == nil }
    var canGenerate: Bool { active && signedIn && remaining > 0 && issue == nil && currentJob == nil }

    init(downloadFolder: URL = URL.applicationSupportDirectory.appending(path: "Suiting/Suno Downloads")) {
        files = SunoFiles(root: downloadFolder)
        loginChanges = auth.$stage.sink { [weak self] stage in
            self?.loginStage = stage
            self?.copiedLoginLink = nil
        }
        grantChanges = auth.$signedIn.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self, !connected, self.signedIn, !self.auth.signedIn else { return }
                self.accountTask?.cancel()
                self.stop()
                self.signedIn = false
                self.accountEpoch = UUID()
                self.usage = ""
                self.issue = "授权已过期，请重新登录 Suno。"
            }
    }

    func login(requestDownload: Bool = false) {
        guard !authorizing, !signedIn || (requestDownload && canUpgrade && !canDownload) else { return }
        let upgrade = signedIn
        authorizationIssue = nil
        if !upgrade { issue = nil }
        loginStage = .connecting
        copiedLoginLink = nil
        authorizing = true
        loginID = UUID()
        let ticket = loginID
        loginTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if ticket == self.loginID {
                    self.authorizing = false
                    self.loginTask = nil
                }
            }
            do {
                try await self.auth.signIn(requestDownload: requestDownload)
                guard ticket == self.loginID, !Task.isCancelled else { return }
                if upgrade {
                    // The browser may have selected a different Suno account.
                    self.stop()
                    self.signedIn = false
                }
                self.accountEpoch = UUID()
                self.signedIn = self.auth.signedIn
                if requestDownload && !self.auth.canDownload {
                    self.authorizationIssue = "Suno 未授予下载权限，仍可使用官方播放器。"
                }
                if self.signedIn { self.refreshUsage() }
            } catch {
                if ticket == self.loginID && !Task.isCancelled {
                    if upgrade { self.authorizationIssue = error.localizedDescription }
                    else { self.issue = error.localizedDescription }
                }
            }
        }
    }

    func reopenBrowser() {
        guard authorizing else { return }
        auth.reopenBrowser()
    }

    func copyLoginLink() {
        guard authorizing else { return }
        copiedLoginLink = auth.copyLoginLink()
    }

    func cancelLogin() {
        loginID = UUID()
        loginTask?.cancel()
        loginTask = nil
        authorizing = false
        auth.cancel()
    }

    func logout() {
        stop()
        cancelLogin()
        accountTask?.cancel()
        auth.signOut()
        signedIn = false
        accountEpoch = UUID()
        authorizationIssue = nil
        usage = ""
        issue = nil
    }

    func refreshUsage() {
        guard signedIn else { return }
        accountTask?.cancel()
        accountTask = Task { [weak self] in
            guard let self else { return }
            do {
                let client = try await self.client()
                let status = try await client.usage()
                guard !Task.isCancelled, self.signedIn else { return }
                self.usage = status
            } catch {
                guard !Task.isCancelled else { return }
                self.usage = "暂时无法查询积分"
            }
        }
    }

    func begin(limit: Int) {
        guard canBegin, [1, 3, 5].contains(limit) else { return }
        remaining = limit
        issue = nil
        progress = "准备生成"
        batchID = UUID()
    }

    func stop() {
        retryTask?.cancel()
        retryTask = nil
        unplayedPiece = nil
        unplayed = nil
        remaining = 0
        issue = nil
        currentJob = nil
        progress = ""
        if active { batchID = nil }
    }

    func client() async throws -> SunoClient {
        let token = try await auth.accessToken()
        try Task.checkCancellation()
        return SunoClient(token: token)
    }

    func replay(id: String) async throws -> Data {
        if let saved = files.audio(for: id) { return saved }
        let api = try await client()
        return try await api.stream(id: id)
    }

    // This is a read-only operation on completed clips. It must never call
    // render(), reserve an attempt or resume any unused part of a Live batch.
    func retryPlayback() {
        guard let batchID, signedIn, currentJob == nil, let unplayed, let piece = unplayedPiece else { return }
        let job = UUID()
        currentJob = job
        progress = "正在重新获取原曲"
        retryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.currentJob == job {
                    self.currentJob = nil
                    self.retryTask = nil
                }
            }
            var clips: [SunoClip] = []
            var reason = "仍无法获取音频，请在 Suno 收听原曲。"
            for id in unplayed.ids {
                guard !Task.isCancelled, self.currentJob == job, self.batchID == batchID, self.signedIn else { return }
                do {
                    let audio = try await self.replay(id: id)
                    clips.append(SunoClip(id: id, data: audio))
                } catch { reason = error.localizedDescription }
            }
            guard !Task.isCancelled, self.currentJob == job, self.batchID == batchID, self.signedIn else { return }
            guard !clips.isEmpty else {
                self.issue = reason
                self.progress = "可在 Suno 收听原曲"
                return
            }
            self.unplayed = nil
            self.unplayedPiece = nil
            self.issue = nil
            self.progress = "原曲已就绪"
            self.recovered.send((piece, clips))
        }
    }

    /// Invalidate late progress without restoring a request that may have been charged.
    func cancelJob() {
        if currentJob != nil {
            retryTask?.cancel()
            retryTask = nil
            currentJob = nil
            progress = remaining == 0 ? "本次次数已用完" : "正在调整"
        }
    }

    // Discard the unused authorization and leave the local queue intact.
    // A later switch must be confirmed again, including a one-song edit.
    func rejectLocalHumming() {
        guard active else { return }
        stop()
        issue = "无词哼唱仅在本地试用。请先改成有词演唱或纯音乐，再确认生成。"
        progress = "未提交哼唱请求"
    }

    func render(_ piece: Piece) async throws -> [SunoClip] {
        guard let batchID, canGenerate else { throw CancellationError() }
        // A previously selected local experiment is not an authorization
        // to spend a request on placeholder syllables after switching.
        guard !piece.effectiveDirection.isHumming else {
            rejectLocalHumming()
            throw CancellationError()
        }
        let job = UUID()
        currentJob = job
        progress = "连接 Suno"
        defer { if currentJob == job { currentJob = nil } }
        do {
            let api = try await client()
            guard self.batchID == batchID, currentJob == job, remaining > 0 else { throw CancellationError() }
            let prompt = piece.flashPrompt(localVocalPlan: false)
            // Reserve the attempt before sending. A disconnected request might have been billed.
            remaining -= 1
            let clips = try await api.generate(style: prompt.caption, lyrics: prompt.lyrics, title: piece.title,
                duration: prompt.duration, idempotencyKey: job.uuidString) { [weak self] message in
                    Task { @MainActor [weak self] in
                        if self?.currentJob == job { self?.progress = message }
                    }
                }
            guard self.batchID == batchID, currentJob == job, !Task.isCancelled else { throw CancellationError() }
            guard !clips.isEmpty else { throw URLError(.cannotDecodeContentData) }
            progress = remaining == 0 ? "本轮生成完成" : "新曲已就绪"
            refreshUsage()
            return clips
        } catch {
            if self.batchID == batchID, currentJob == job, !Task.isCancelled {
                issue = error.localizedDescription
                remaining = 0
                if let problem = error as? SunoPlaybackIssue {
                    unplayedPiece = piece
                    unplayed = problem
                    progress = "播放受阻 · 已停止提交"
                } else {
                    progress = "已暂停生成"
                }
                // The service may already have charged a successfully created
                // song, even when the final playback request failed.
                refreshUsage()
            }
            throw error
        }
    }
}
