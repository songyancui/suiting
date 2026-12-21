import SwiftUI
import WebKit

/// Suno's own web controls stay separate from the native audio queue and OAuth session.
struct SunoWebPlayer: View {
    let id: String
    let title: String
    let onClose: () -> Void
    @StateObject private var player = SunoEmbedController()
    @Environment(\.colorScheme) private var scheme

    private var pine: Color {
        scheme == .dark ? Color(red: 0.57, green: 0.85, blue: 0.73)
                         : Color(red: 0.125, green: 0.42, blue: 0.35)
    }

    private func close() {
        player.stop()
        onClose()
    }

    var body: some View {
        let page = SunoEmbedPage(id: id)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").foregroundStyle(pine).accessibilityHidden(true)
                Text(title.isEmpty ? "Suno" : title)
                    .font(.system(size: 14, weight: .medium)).lineLimit(1)
                Spacer()
                if let page {
                    Button("在浏览器打开 ↗") {
                        player.pause()
                        NSWorkspace.shared.open(page.song)
                    }
                    .buttonStyle(.plain).foregroundStyle(pine).font(.system(size: 12))
                    .help("在默认浏览器中打开 Suno 原曲")
                }
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭播放器").help("关闭播放器  Esc")
            }.padding(.leading, 17).padding(.trailing, 10).frame(height: 46)
            ZStack {
                if let page {
                    SunoEmbedView(page: page, player: player)
                        .id(page.embed)
                        .opacity(player.phase == .ready ? 1 : 0)
                        .allowsHitTesting(player.phase == .ready)
                    switch player.phase {
                    case .loading:
                        ProgressView("正在载入 Suno 播放器…").controlSize(.small)
                    case .failed, .mediaFailed:
                        VStack(spacing: 13) {
                            Image(systemName: "waveform.slash").font(.system(size: 22, weight: .light))
                                .foregroundStyle(pine)
                            Text(player.phase == .mediaFailed ? "Suno 播放器未能载入这首歌" : "未能载入 Suno 播放器")
                                .font(.system(size: 14, weight: .medium))
                            Text("可在已登录的浏览器中打开原曲，无需重新生成。")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                            HStack(spacing: 20) {
                                Button("重新载入") { player.reload() }
                                Button("打开原曲 ↗") {
                                    player.pause()
                                    NSWorkspace.shared.open(page.song)
                                }
                            }.buttonStyle(.plain).foregroundStyle(pine)
                        }
                    case .ready: EmptyView()
                    }
                } else {
                    Text("无法识别这首 Suno 歌曲。").foregroundStyle(.secondary)
                }
            }.frame(width: 464, height: 240)
        }
        .onDisappear { player.stop() }
    }
}

struct SunoEmbedPage {
    let embed: URL
    let song: URL
    init?(id: String) {
        guard id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil,
              let embed = URL(string: "https://suno.com/embed/" + id),
              let song = URL(string: "https://suno.com/song/" + id) else { return nil }
        self.embed = embed
        self.song = song
    }
}

private struct SunoEmbedView: NSViewRepresentable {
    let page: SunoEmbedPage
    let player: SunoEmbedController

    func makeNSView(context: Context) -> WKWebView { player.makeWebView(page) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {
        SunoEmbedController.dispose(view)
    }
}

@MainActor final class SunoEmbedController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Phase { case loading, ready, failed, mediaFailed }
    @Published private(set) var phase: Phase = .loading
    private weak var webView: WKWebView?
    private var location: URL?

    func makeWebView(_ page: SunoEmbedPage) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsAirPlayForMediaPlayback = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // A successful HTML navigation does not mean the media was playable.
        // Observe only failed playback in an isolated world. Do not read the
        // source URL, page credentials or any audio data.
        let events = WKUserScript(source: """
            let requested = false
            document.addEventListener("play", e => { if (e.target instanceof HTMLMediaElement) requested = true }, true)
            document.addEventListener("error", e => {
              const audio = e.target
              if (!(audio instanceof HTMLMediaElement) || !requested) return
              setTimeout(() => {
                if (audio.isConnected && audio.error && audio.paused)
                  window.webkit.messageHandlers.failedPlayback.postMessage(true)
              }, 900)
            }, true)
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
        config.userContentController.addUserScript(events)
        config.userContentController.add(self, contentWorld: .defaultClient, name: "failedPlayback")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        location = page.embed
        view.load(URLRequest(url: page.embed, timeoutInterval: 25))
        return view
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame, message.name == "failedPlayback",
              message.body as? Bool == true, phase == .ready else { return }
        phase = .mediaFailed
        pause()
    }

    func reload() {
        guard let location, let webView else { return }
        phase = .loading
        webView.load(URLRequest(url: location, timeoutInterval: 25))
    }

    func pause() { webView?.pauseAllMediaPlayback(completionHandler: nil) }

    func stop() {
        if let webView { Self.dispose(webView) }
        webView = nil
        location = nil
    }

    static func dispose(_ view: WKWebView) {
        guard view.navigationDelegate != nil else { return }
        view.configuration.userContentController.removeScriptMessageHandler(forName: "failedPlayback", contentWorld: .defaultClient)
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = action.targetFrame?.isMainFrame == true && action.request.url == location &&
                      action.request.httpMethod == "GET" && !action.shouldPerformDownload
        if !allowed && action.targetFrame?.isMainFrame == true && phase == .loading { phase = .failed }
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard let http = response.response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url == location, http.mimeType == "text/html", response.canShowMIMEType else {
            phase = .failed
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { phase = .ready }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as? URLError)?.code != .cancelled { phase = .failed }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if phase == .loading { phase = .failed }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { phase = .failed }
}
