// swiftc -swift-version 5 -target arm64-apple-macosx14.0 native/{SunoWebPlayer,tools/SunoWebPlayerCheck}.swift -o /tmp/SunoWebPlayerCheck
// Offline by default. Optional: --embed <clip-id> to render Suno's page without pressing Play.
import SwiftUI
import WebKit

@main @MainActor struct SunoWebPlayerCheck {
    static func main() {
        let valid = SunoEmbedPage(id: "abc-123_X")!
        precondition(valid.embed.absoluteString == "https://suno.com/embed/abc-123_X")
        precondition(valid.song.absoluteString == "https://suno.com/song/abc-123_X")
        for id in ["", "../abc", "a/b", "abc?play=1", "foo#bar", "%20", "abc\n", String(repeating: "a", count: 129)] {
            precondition(SunoEmbedPage(id: id) == nil)
        }
        print("Suno embed and song URLs validated.")
        guard CommandLine.arguments.count > 1 else { return }
        precondition(CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--embed")
        NSApplication.shared.setActivationPolicy(.prohibited)
        let page = SunoEmbedPage(id: CommandLine.arguments[2])!
        let player = SunoEmbedController()
        let web = player.makeWebView(page)
        precondition(!web.configuration.websiteDataStore.isPersistent)
        precondition(web.configuration.mediaTypesRequiringUserActionForPlayback == .all)
        precondition(!web.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        let frame = NSRect(x: -24000, y: -24000, width: 464, height: 240)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        window.alphaValue = 0
        window.setFrameOrigin(frame.origin)
        precondition(window.frame.maxX < -10000)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let deadline = Date(timeIntervalSinceNow: 40)
        while player.phase != .failed && (player.phase == .loading || web.isLoading || web.title == nil) && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        precondition(player.phase == .ready && web.url == page.embed && web.title?.isEmpty == false)
        var observed: WKMediaPlaybackState?
        web.requestMediaPlaybackState { observed = $0 }
        let checkUntil = Date(timeIntervalSinceNow: 5)
        while observed == nil && Date() < checkUntil {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        precondition(observed != nil && observed != .playing)
        player.stop()
        player.stop()
        precondition(web.navigationDelegate == nil && web.uiDelegate == nil)
        print("Official Suno page loaded. Ephemeral data, playback gesture requirement, silent state and cleanup passed.")
    }
}
