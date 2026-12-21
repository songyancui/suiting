import AppKit
import Combine
import CryptoKit
import Network
import Security

/// Suno MCP public client. No API key, browser cookies or persistent token store.
/// https://suno.com/mcp    https://www.rfc-editor.org/rfc/rfc8252#section-7.3
@MainActor final class SunoAuth: ObservableObject {
    enum Stage: Equatable { case connecting, registering, opening, waiting, browserFailed, exchanging }
    @Published private(set) var stage: Stage = .connecting
    @Published private(set) var signedIn = false
    private var token: String?
    private var expires = Date.distantPast
    private var grantedScopes = Set<String>()
    var canDownload: Bool { hasScope("download") }
    var playbackScopeGranted: Bool { hasScope("create:playback") }
    private var expiry: Task<Void, Never>?
    private var pending: Task<Grant, Error>?
    private var attempt: UUID?
    private let browser: ((URL) -> Bool)?
    private let pasteboard: NSPasteboard?
    private var copiedAt: Int?
    private var loginURL: URL?
    private var launch: UUID?
    private let session: URLSession

    convenience init() { self.init(transport: nil, browser: nil) }

    // Allows tests to substitute an offline URLProtocol and a simulated consent page.
    init(transport: URLProtocol.Type?, pasteboard: NSPasteboard? = nil, browser: ((URL) -> Bool)?) {
        self.browser = browser
        self.pasteboard = pasteboard
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        if let transport { config.protocolClasses = [transport] }
        session = URLSession(configuration: config, delegate: NoOAuthRedirects(), delegateQueue: nil)
    }

    private func hasScope(_ scope: String) -> Bool {
        signedIn && Date() < expires && grantedScopes.contains(scope)
    }

    func signIn(requestDownload: Bool = false) async throws {
        guard pending == nil else { throw AuthIssue.busy }
        stage = .connecting
        let id = UUID()
        attempt = id
        let task = Task { try await authorize(id, requestDownload: requestDownload) }
        pending = task
        defer { if attempt == id { discardLink(); pending = nil; attempt = nil } }
        let grant: Grant
        do {
            grant = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
        } catch {
            if Task.isCancelled || attempt != id { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
        guard attempt == id else { throw CancellationError() }
        expiry?.cancel()
        let lifetime = min(86_400, max(1, grant.lifetime - 5))
        // Keep the previous login intact if supplemental consent is cancelled.
        token = grant.token
        grantedScopes = grant.scopes
        expires = Date().addingTimeInterval(TimeInterval(lifetime))
        signedIn = true
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(lifetime)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    func accessToken() async throws -> String {
        try Task.checkCancellation()
        guard let token, Date() < expires else { clear(); throw AuthIssue.expired }
        return token
    }

    func cancel() {
        discardLink()
        attempt = nil
        pending?.cancel()
        pending = nil
    }

    func signOut() { cancel(); clear() }

    // Reuse the same verifier, state and loopback listener on every browser retry.
    func reopenBrowser() {
        guard let url = loginURL, launch == nil else { return }
        let ticket = UUID()
        launch = ticket
        stage = .opening
        if let browser {
            didOpen(browser(url), ticket: ticket)
            return
        }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = true
        NSWorkspace.shared.open(url, configuration: options) { [weak self] app, error in
            let success = app != nil && error == nil
            Task { @MainActor in self?.didOpen(success, ticket: ticket) }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            self?.didOpen(false, ticket: ticket)
        }
    }

    private func didOpen(_ success: Bool, ticket: UUID) {
        guard launch == ticket, loginURL != nil else { return }
        launch = nil
        stage = success ? .waiting : .browserFailed
    }

    @discardableResult func copyLoginLink() -> Bool {
        guard let url = loginURL else { return false }
        let item = NSPasteboardItem()
        guard item.setString(url.absoluteString, forType: .string),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { return false }
        let board = pasteboard ?? .general
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { return false }
        copiedAt = board.changeCount
        return true
    }

    private func discardLink() {
        loginURL = nil
        launch = nil
        if let copiedAt {
            let board = pasteboard ?? .general
            if board.changeCount == copiedAt { board.clearContents() }
            self.copiedAt = nil
        }
    }

    private func clear() {
        expiry?.cancel()
        expiry = nil
        token = nil
        grantedScopes.removeAll()
        expires = .distantPast
        signedIn = false
    }

    private static let resource = "https://api.suno.com/mcp"
    private static let issuer = "https://studio-api-prod.suno.com/api/v2/external/oauth"
    private static let baseScopes = ["api:v0", "credits:spend", "library:read", "profile:read"]
    private static func requestedScopes(for resource: Resource, requestDownload: Bool) throws -> [String] {
        // The issuer also serves other products. Only use capabilities advertised
        // by this MCP protected resource, never the broader issuer catalog.
        let supported = Set(resource.scopes_supported)
        guard supported.isSuperset(of: baseScopes) else { throw AuthIssue.metadata }
        var requested = baseScopes
        if supported.contains("create:playback") { requested.append("create:playback") }
        if requestDownload {
            guard supported.contains("download") else { throw AuthIssue.downloadUnavailable }
            requested.append("download")
        }
        return requested
    }

    private struct Resource: Decodable {
        let resource: String
        let authorization_servers, scopes_supported: [String]
    }
    private struct Issuer: Decodable {
        let issuer, registration_endpoint, authorization_endpoint, token_endpoint: String
        let code_challenge_methods_supported, token_endpoint_auth_methods_supported: [String]
    }
    private struct Registration: Decodable {
        let client_id: String
        let redirect_uris: [String]?
        let token_endpoint_auth_method: String?
    }
    private struct TokenResponse: Decodable {
        let access_token, token_type: String
        let expires_in: Int?
        let scope: String?
    }
    private struct Grant {
        let token: String
        let lifetime: Int
        let scopes: Set<String>
    }

    private func authorize(_ id: UUID, requestDownload: Bool) async throws -> Grant {
        // Check both discovery documents before opening the browser or transmitting a code.
        async let protectedResource: Resource = request("https://api.suno.com/.well-known/oauth-protected-resource/mcp")
        async let authorizationServer: Issuer = request("https://studio-api-prod.suno.com/.well-known/oauth-authorization-server/api/v2/external/oauth")
        let (resource, server) = try await (protectedResource, authorizationServer)
        try Task.checkCancellation()
        let issuer = Self.issuer
        guard resource.resource == Self.resource, resource.authorization_servers.contains(issuer)
        else { throw AuthIssue.metadata }
        guard server.issuer == issuer,
              server.registration_endpoint == issuer + "/register/",
              server.authorization_endpoint == issuer + "/authorize/",
              server.token_endpoint == issuer + "/token/",
              server.code_challenge_methods_supported.contains("S256"),
              server.token_endpoint_auth_methods_supported.contains("none")
        else { throw AuthIssue.metadata }

        let requested = try Self.requestedScopes(for: resource, requestDownload: requestDownload)
        let scope = requested.joined(separator: " ")
        let state = try Self.random()
        let verifier = try Self.random()
        let challenge = Self.base64(Data(SHA256.hash(data: Data(verifier.utf8))))
        stage = .registering
        let callback = SunoCallback(state: state) { [weak self] in
            guard let self, self.attempt == id else { return }
            self.discardLink()
        }
        defer { callback.stop() }
        return try await withTaskCancellationHandler {
            let redirect = try await callback.start()
            let registration: [String: Any] = [
                "client_name": "随听 (Suiting)", "application_type": "native",
                "redirect_uris": [redirect], "response_types": ["code"],
                "grant_types": ["authorization_code"], "token_endpoint_auth_method": "none",
                "scope": scope
            ]
            let client: Registration = try await request(server.registration_endpoint,
                body: JSONSerialization.data(withJSONObject: registration), type: "application/json")
            guard !client.client_id.isEmpty, client.client_id.utf8.count < 2048,
                  client.redirect_uris?.contains(redirect) != false,
                  client.token_endpoint_auth_method == nil || client.token_endpoint_auth_method == "none"
            else { throw AuthIssue.registration }
            let common = ["client_id": client.client_id, "redirect_uri": redirect, "resource": Self.resource]
            let query = common.merging([
                "response_type": "code", "scope": scope, "state": state,
                "code_challenge": challenge, "code_challenge_method": "S256"
            ]) { _, new in new }
            guard let url = URL(string: server.authorization_endpoint + "?" + Self.form(query)) else {
                throw AuthIssue.metadata
            }
            let code = try await callback.wait {
                loginURL = url
                reopenBrowser()
            }
            try Task.checkCancellation()
            stage = .exchanging
            if browser == nil { NSApp?.activate() }
            let form = common.merging(["grant_type": "authorization_code", "code": code,
                                        "code_verifier": verifier]) { _, new in new }
            let grant: TokenResponse = try await request(server.token_endpoint,
                body: Data(Self.form(form).utf8), type: "application/x-www-form-urlencoded")
            guard grant.token_type.lowercased() == "bearer", (grant.expires_in ?? 1) > 0,
                  !grant.access_token.isEmpty, grant.access_token.utf8.allSatisfy({ (33...126).contains($0) })
            else { throw AuthIssue.grant }
            // RFC 6749 §5.1 allows scope to be omitted for a matching grant.
            // Extra scopes cannot authorize actions the user didn't request.
            let returned = (grant.scope ?? scope).split(separator: " ").map(String.init)
            return Grant(token: grant.access_token, lifetime: grant.expires_in ?? 3600,
                         scopes: Set(requested).intersection(returned))
        } onCancel: {
            Task { @MainActor in callback.stop() }
        }
    }

    private static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw AuthIssue.metadata
        }
        return base64(Data(bytes))
    }

    private static func form(_ fields: [String: String]) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: safe) ?? "") }
            .joined(separator: "&")
    }

    private func request<T: Decodable>(_ path: String, body: Data? = nil, type: String? = nil) async throws -> T {
        try Task.checkCancellation()
        guard let url = URL(string: path) else { throw AuthIssue.metadata }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        let response: (Data, URLResponse)
        do { response = try await session.data(for: req) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            let operation: String
            if path.hasSuffix("/register/") { operation = "注册 Suno 登录请求" }
            else if path.hasSuffix("/token/") { operation = "确认 Suno 授权" }
            else { operation = "连接 " + (url.host ?? "Suno") }
            throw AuthIssue.network(operation, (error as? URLError)?.code == .timedOut)
        }
        try Task.checkCancellation()
        guard let http = response.1 as? HTTPURLResponse, http.url == url,
              (200...299).contains(http.statusCode), response.0.count <= 256_000,
              let value = try? JSONDecoder().decode(T.self, from: response.0) else {
            if path.hasSuffix("/register/") { throw AuthIssue.registration }
            if path.hasSuffix("/token/") { throw AuthIssue.grant }
            throw AuthIssue.metadata
        }
        return value
    }
}

private final class NoOAuthRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

private enum AuthIssue: LocalizedError {
    case network(String, Bool), metadata, downloadUnavailable, registration, grant, expired, busy, denied, listener, timeout
    var errorDescription: String? {
        switch self {
        case .network(let operation, let timedOut):
            return operation + (timedOut ? "超时" : "失败") + "，请检查网络后重试。"
        case .metadata: return "无法确认 Suno 的官方授权服务。"
        case .downloadUnavailable: return "Suno 当前未向此连接提供下载授权，可在 Suno 曲库收听。"
        case .registration: return "Suno 暂未接受随听的登录请求。"
        case .grant: return "Suno 授权未完成，请重新登录。"
        case .expired: return "请重新登录 Suno。"
        case .busy: return "正在等待 Suno 登录。"
        case .denied: return "你未授权随听使用 Suno。"
        case .listener: return "无法在本机接收 Suno 登录结果。"
        case .timeout: return "Suno 登录已超时，请重试。"
        }
    }
}

@MainActor private final class SunoCallback {
    private let state: String
    private var onStop: (() -> Void)?
    private var listener: NWListener?
    private var ready: CheckedContinuation<String, Error>?
    private var result: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var host = ""
    private let path = "/oauth/suno/callback"

    init(state: String, onStop: @escaping () -> Void) {
        self.state = state
        self.onStop = onStop
    }

    func start() async throws -> String {
        try Task.checkCancellation()
        let config = NWParameters.tcp
        config.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        config.requiredInterfaceType = .loopback
        guard let server = try? NWListener(using: config) else { throw AuthIssue.listener }
        listener = server
        server.newConnectionHandler = { [weak self] client in
            Task { @MainActor in self?.accept(client) }
        }
        server.stateUpdateHandler = { [weak self] event in
            Task { @MainActor in
                guard let self, let listener = self.listener else { return }
                switch event {
                case .ready:
                    guard let port = listener.port else { self.stop(AuthIssue.listener); return }
                    self.host = "127.0.0.1:\(port.rawValue)"
                    self.ready?.resume(returning: "http://" + self.host + self.path)
                    self.ready = nil
                case .failed, .cancelled: self.stop(AuthIssue.listener)
                default: break
                }
            }
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            self?.stop(AuthIssue.timeout)
        }
        return try await withCheckedThrowingContinuation {
            ready = $0
            server.start(queue: .main)
        }
    }

    func wait(open: () -> Void) async throws -> String {
        try Task.checkCancellation()
        guard listener != nil else { throw AuthIssue.listener }
        return try await withCheckedThrowingContinuation {
            result = $0
            open()
        }
    }

    func stop(_ error: Error = CancellationError()) {
        onStop?()
        onStop = nil
        timeout?.cancel()
        listener?.cancel()
        listener = nil
        clients.values.forEach { $0.cancel() }
        clients.removeAll()
        ready?.resume(throwing: error)
        ready = nil
        result?.resume(throwing: error)
        result = nil
    }

    private func accept(_ client: NWConnection) {
        guard result != nil, clients.count < 8 else { client.cancel(); return }
        clients[ObjectIdentifier(client)] = client
        client.start(queue: .main)
        receive(client, buffer: Data())
        Task { [weak self, weak client] in
            try? await Task.sleep(for: .seconds(10))
            if let client, let self { self.clients.removeValue(forKey: ObjectIdentifier(client))?.cancel() }
        }
    }

    private func receive(_ client: NWConnection, buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384 - buffer.count) { [weak self] chunk, _, end, error in
            Task { @MainActor in
                guard let self, self.clients[ObjectIdentifier(client)] != nil else { return }
                var bytes = buffer
                if let chunk { bytes.append(chunk) }
                if let header = bytes.range(of: Data("\r\n\r\n".utf8)) {
                    self.respond(client, header: String(decoding: bytes[..<header.lowerBound], as: UTF8.self))
                } else if error != nil || end || bytes.count >= 16_384 {
                    self.clients.removeValue(forKey: ObjectIdentifier(client))?.cancel()
                } else { self.receive(client, buffer: bytes) }
            }
        }
    }

    private func respond(_ client: NWConnection, header: String) {
        let answer = parse(header)
        let message = answer == nil ? "无效的登录请求。" : "登录结果已送回随听。请回到播放器查看连接状态。"
        let body = Data(message.utf8)
        let response = "HTTP/1.1 " + (answer == nil ? "400 Bad Request" : "200 OK")
            + "\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer"
            + "\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n"
        clients.removeValue(forKey: ObjectIdentifier(client))
        client.send(content: Data(response.utf8) + body, completion: .contentProcessed { _ in client.cancel() })
        guard let answer else { return }
        result?.resume(with: answer)
        result = nil
        stop()
    }

    private func parse(_ header: String) -> Result<String, Error>? {
        let lines = header.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard first.count == 3, first[0] == "GET", hosts.count == 1,
              hosts.first?.dropFirst(5).trimmingCharacters(in: .whitespaces) == host,
              let target = URLComponents(string: String(first[1])), target.host == nil, target.scheme == nil,
              target.percentEncodedPath == path, target.fragment == nil, let query = target.queryItems else { return nil }
        func values(_ key: String) -> [String] { query.filter { $0.name == key }.map { $0.value ?? "" } }
        guard values("state") == [state] else { return nil }
        if !values("error").isEmpty { return .failure(AuthIssue.denied) }
        let codes = values("code")
        guard codes.count == 1, !codes[0].isEmpty else { return .failure(AuthIssue.grant) }
        return .success(codes[0])
    }
}
