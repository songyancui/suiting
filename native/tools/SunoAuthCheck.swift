// swiftc -O native/{SunoAuth,tools/SunoAuthCheck}.swift -o /tmp/SunoAuthCheck
// Only the app's own loopback listener sees network traffic. All remote requests are mocked.
import Foundation
import CryptoKit
import AppKit
import Combine

private final class OfflineServer: URLProtocol {
    static let issuer = "https://studio-api-prod.suno.com/api/v2/external/oauth"
    static let resource = "https://api.suno.com/mcp"
    static let scopes = ["api:v0", "credits:spend", "library:read", "profile:read"]
    static let lock = NSLock()
    static var advertisedScopes = scopes + ["download", "library:write", "offline_access"]
    static var expectedScopes = scopes
    static var grantedScope: String?
    static var lifetime = 3600
    static var challenge = ""
    static var grants = 0
    static var registrations = 0
    static var timeoutSuffix = ""
    static var badMetadata = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func body() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { fatalError("Missing body") }
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = stream.read(&bytes, maxLength: bytes.count)
        precondition(count > 0)
        return Data(bytes.prefix(count))
    }

    override func startLoading() {
        let suffix = Self.lock.withLock { Self.timeoutSuffix }
        if !suffix.isEmpty && request.url!.path.hasSuffix(suffix) {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let issuer = Self.issuer
        let response: [String: Any]
        switch request.url!.absoluteString {
        case "https://api.suno.com/.well-known/oauth-protected-resource/mcp":
            let advertised = Self.lock.withLock { Self.advertisedScopes }
            response = ["authorization_servers": [issuer], "scopes_supported": advertised, "resource": Self.resource]
        case "https://studio-api-prod.suno.com/.well-known/oauth-authorization-server/api/v2/external/oauth":
            let bad = Self.lock.withLock { Self.badMetadata }
            response = ["issuer": issuer, "authorization_endpoint": issuer + "/authorize/",
                        "scopes_supported": Self.scopes + ["download", "create:playback", "create:upload"],
                        "registration_endpoint": issuer + "/register/",
                        "token_endpoint": bad ? "https://example.invalid/fake" : issuer + "/token/",
                        "code_challenge_methods_supported": ["S256"], "token_endpoint_auth_methods_supported": ["none"]]
        case issuer + "/register/":
            Self.lock.withLock { Self.registrations += 1 }
            let json = try! JSONSerialization.jsonObject(with: body()) as! [String: Any]
            precondition(json["token_endpoint_auth_method"] as? String == "none")
            let expected = Self.lock.withLock { Self.expectedScopes }
            precondition(json["scope"] as? String == expected.joined(separator: " "))
            response = ["client_id": "mock-client", "token_endpoint_auth_method": "none",
                        "redirect_uris": json["redirect_uris"]!]
        case issuer + "/token/":
            let fields = Self.fields("?" + String(decoding: body(), as: UTF8.self))
            let hash = SHA256.hash(data: Data(fields["code_verifier"]!.utf8))
            let actual = Data(hash).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            Self.lock.withLock { precondition(actual == Self.challenge); Self.grants += 1 }
            precondition(fields["code"] == "simulated+&=" && fields["resource"] == Self.resource)
            let (lifetime, returned) = Self.lock.withLock { (Self.lifetime, Self.grantedScope) }
            var grant: [String: Any] = ["access_token": "simulated", "token_type": "Bearer", "expires_in": lifetime]
            if let returned { grant["scope"] = returned }
            response = grant
        default: fatalError("Unexpected outbound URL")
        }
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: response))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func fields(_ url: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: URLComponents(string: url)!.queryItems!.map { ($0.name, $0.value!) })
    }
}

@main struct SunoAuthCheck {
    @MainActor static func main() async throws {
        var denied = false, waiting = false, opened = false
        var failOpen = true
        var original: URL?
        // Never read from or write to the user's clipboard.
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let auth = SunoAuth(transport: OfflineServer.self, pasteboard: clipboard) { authURL in
            opened = true
            precondition(authURL.absoluteString.hasPrefix(OfflineServer.issuer + "/authorize/?"))
            if failOpen {
                failOpen = false
                original = authURL
                return false
            }
            if let url = original { precondition(url == authURL); original = nil }
            if waiting { return true }
            let fields = OfflineServer.fields(authURL.absoluteString)
            precondition(fields["code_challenge_method"] == "S256" && fields["state"]!.count == 43)
            let expected = OfflineServer.lock.withLock { OfflineServer.expectedScopes }
            precondition(fields["scope"] == expected.joined(separator: " "))
            precondition(fields["resource"] == OfflineServer.resource)
            OfflineServer.lock.withLock { OfflineServer.challenge = fields["code_challenge"]! }
            let redirect = fields["redirect_uri"]!
            precondition(URL(string: redirect)?.host == "127.0.0.1" && URL(string: redirect)?.port != nil)
            let state = fields["state"]!
            let final = denied ? "error=access_denied" : "code=simulated%2B%26%3D"
            Task {
                do {
                    let local = URLSession(configuration: .ephemeral)
                    for query in ["state=incorrect&code=unknown", "state=\(state)&state=\(state)&code=unused",
                                  "state=\(state)&\(final)"] {
                        let (body, reply) = try await local.data(from: URL(string: redirect + "?" + query)!)
                        let expected = query.hasSuffix(final) ? 200 : 400
                        precondition((reply as? HTTPURLResponse)?.statusCode == expected)
                        precondition(!String(decoding: body, as: UTF8.self).contains(state))
                    }
                } catch { fatalError("Loopback response failed") }
            }
            return true
        }
        var stages: [SunoAuth.Stage] = []
        let changes = auth.$stage.dropFirst().sink { stages.append($0) }
        defer { changes.cancel() }
        precondition(!auth.copyLoginLink())
        let first = Task { try await auth.signIn() }
        for _ in 0..<200 where auth.stage != .browserFailed { try await Task.sleep(for: .milliseconds(10)) }
        precondition(auth.stage == .browserFailed && !auth.signedIn)
        precondition(auth.copyLoginLink())
        precondition(clipboard.string(forType: .string) == original?.absoluteString)
        precondition(clipboard.types?.contains(.init("org.nspasteboard.TransientType")) == true)
        auth.reopenBrowser()
        try await first.value
        precondition(stages == [.connecting, .registering, .opening, .browserFailed, .opening, .waiting, .exchanging])
        precondition(clipboard.string(forType: .string) == nil && !auth.copyLoginLink())
        OfflineServer.lock.withLock { precondition(OfflineServer.registrations == 1) }
        opened = false
        auth.reopenBrowser()
        precondition(!opened)
        let value = try await auth.accessToken()
        precondition(auth.signedIn && value == "simulated")
        precondition(!auth.canDownload && !auth.playbackScopeGranted)
        auth.signOut()
        do { _ = try await auth.accessToken(); fatalError("Token retained") } catch {}
        denied = true
        do { try await auth.signIn(); fatalError("Denial ignored") } catch {}
        precondition(!auth.signedIn)
        waiting = true
        opened = false
        let login = Task { try await auth.signIn() }
        while !opened { try await Task.sleep(for: .milliseconds(10)) }
        precondition(auth.stage == .waiting && auth.copyLoginLink())
        clipboard.clearContents()
        clipboard.setString("unrelated", forType: .string)
        auth.cancel()
        opened = false
        auth.reopenBrowser()
        precondition(!auth.copyLoginLink() && !opened && clipboard.string(forType: .string) == "unrelated")
        do { try await login.value; fatalError("Cancellation ignored") } catch is CancellationError {}
        OfflineServer.lock.withLock { precondition(OfflineServer.grants == 1); OfflineServer.badMetadata = true }
        opened = false
        do { try await auth.signIn(); fatalError("Unknown issuer accepted") } catch {}
        precondition(!opened && !auth.signedIn)
        OfflineServer.lock.withLock { OfflineServer.badMetadata = false }
        for (suffix, hint) in [("/mcp", "api.suno.com"), ("/oauth", "studio-api-prod.suno.com"),
                               ("/register", "注册 Suno 登录请求")] {
            OfflineServer.lock.withLock { OfflineServer.timeoutSuffix = suffix }
            do { try await auth.signIn(); fatalError("Expected timeout") }
            catch { precondition(error.localizedDescription.contains(hint) && error.localizedDescription.contains("超时")) }
            precondition(!opened && !auth.signedIn && !auth.copyLoginLink())
        }
        print("Offline OAuth stages, retry, private pasteboard, PKCE, callback, denial, cancellation, logout, timeouts and host checks passed.")

        waiting = false
        denied = false
        let base = OfflineServer.scopes
        OfflineServer.lock.withLock {
            OfflineServer.timeoutSuffix = ""
            OfflineServer.grantedScope = (base + ["download", "create:playback"]).joined(separator: " ")
        }
        // Neither issuer-only capabilities nor unrequested grants enable user actions.
        try await auth.signIn()
        precondition(auth.signedIn && !auth.canDownload && !auth.playbackScopeGranted)

        OfflineServer.lock.withLock {
            OfflineServer.expectedScopes = base + ["download"]
            OfflineServer.grantedScope = nil
        }
        denied = true
        do { try await auth.signIn(requestDownload: true); fatalError("Supplemental denial ignored") }
        catch { precondition(error.localizedDescription.contains("未授权")) }
        let previousToken = try await auth.accessToken()
        precondition(previousToken == value && auth.signedIn && !auth.canDownload)
        denied = false
        try await auth.signIn(requestDownload: true)
        precondition(auth.canDownload && !auth.playbackScopeGranted)

        // An explicit narrowed grant revokes any capabilities of the old grant.
        OfflineServer.lock.withLock { OfflineServer.grantedScope = base.joined(separator: " ") }
        try await auth.signIn(requestDownload: true)
        precondition(auth.signedIn && !auth.canDownload && !auth.playbackScopeGranted)
        OfflineServer.lock.withLock { OfflineServer.advertisedScopes = base }
        opened = false
        do { try await auth.signIn(requestDownload: true); fatalError("Unsupported scope requested") }
        catch { precondition(error.localizedDescription.contains("下载授权")) }
        precondition(!opened && auth.signedIn && !auth.canDownload)

        // A future MCP resource may advertise create:playback. Check it is
        // included in both registration and browser consent, independently of download.
        let withPlayback = base + ["create:playback"]
        OfflineServer.lock.withLock {
            OfflineServer.advertisedScopes = withPlayback + ["offline_access", "download"]
            OfflineServer.expectedScopes = withPlayback
            OfflineServer.grantedScope = nil
        }
        try await auth.signIn()
        precondition(!auth.canDownload && auth.playbackScopeGranted)
        auth.signOut()
        precondition(!auth.signedIn && !auth.canDownload && !auth.playbackScopeGranted)

        OfflineServer.lock.withLock {
            OfflineServer.expectedScopes = withPlayback + ["download"]
            OfflineServer.grantedScope = (base + ["download", "create:playback-extra"]).joined(separator: " ")
        }
        try await auth.signIn(requestDownload: true)
        precondition(auth.canDownload && !auth.playbackScopeGranted)
        OfflineServer.lock.withLock {
            OfflineServer.grantedScope = (["download"] + withPlayback).joined(separator: " ")
            OfflineServer.lifetime = 6 // The client retires grants five seconds early.
        }
        try await auth.signIn(requestDownload: true)
        precondition(auth.canDownload && auth.playbackScopeGranted)
        for _ in 0..<250 where auth.signedIn { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!auth.signedIn && !auth.canDownload && !auth.playbackScopeGranted)
        do { _ = try await auth.accessToken(); fatalError("Expired token retained") } catch {}
        print("Optional download, resource-specific playback, narrowed grants, denied upgrade and expiry passed.")
    }
}
