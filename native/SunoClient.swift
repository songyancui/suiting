import AVFoundation
import Foundation

/// A playback buffer, never an export. Persist only the clip id for a Suno favorite.
struct SunoClip: Sendable {
    let id: String
    let data: Data
}

/// Only created for confirmed, completed clips. Never retain an access token,
/// an expiring delivery URL or response body when reporting a playback failure.
struct SunoPlaybackIssue: LocalizedError, Sendable {
    let ids: [String]
    let statusCode: Int?
    var explanation: String? = nil
    var errorDescription: String? {
        let code = statusCode.map { "（HTTP \($0)）" } ?? ""
        return (explanation ?? "未能获取音频") + code + "，无需重新生成。"
    }
}

// Only return allow-listed diagnoses, never the provider's raw body or URL.
private struct StreamDenial: LocalizedError {
    let message: String
    var errorDescription: String? { message + "（HTTP 403）" }

    init(_ data: Data, response: HTTPURLResponse) {
        let body = data.count <= 32_768 ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
        let fields = body?["error"] as? [String: Any] ?? body
        let codes = Set(["code", "reason", "error"].compactMap { (fields?[$0] as? String)?.lowercased() })
        let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased() ?? ""
        if !codes.isDisjoint(with: ["feature_not_on_plan", "plan_required"]) {
            message = "Suno 提示当前套餐不支持音频流"
        } else if !codes.isDisjoint(with: ["invalid_audience","invalid_target","invalid_resource"]) {
            message = "当前授权不适用于音频流接口"
        } else if codes.contains("insufficient_scope") || challenge.contains("insufficient_scope") {
            message = "Suno 提示音频流权限不足"
        } else if !codes.isDisjoint(with: ["api_key_required", "api_key_principal_required"]) {
            message = "音频流接口要求 API 密钥"
        } else if codes.contains("no_permission") {
            message = "当前账号无权直接播放这首歌"
        } else { message = "Suno 拒绝了音频流请求" }
    }
}

enum SunoFailure: LocalizedError {
    case denied(String), missingTool, login, permission, credits, busy, conflict, invalid, unavailable, failed, timeout, playback
    var errorDescription: String? {
        switch self {
        case .login: return "请重新登录 Suno。"
        case .permission: return "Suno 拒绝了本次操作。"
        case .missingTool: return "Suno 未提供生成工具，本次未提交。"
        case .denied(let action): return "Suno 拒绝了" + action + "请求（HTTP 403）。"
        case .credits: return "Suno 生成积分不足。"
        case .busy: return "Suno 正忙，请稍后再试。"
        case .conflict: return "Suno 请求标识已被使用，请先检查曲库。"
        case .invalid: return "请检查 Suno 的风格描述、歌词与时长。"
        case .unavailable: return "无法确认 Suno 的响应，请先查看 Suno 曲库。"
        case .failed: return "Suno 未能生成这首歌，请在 Suno 曲库查看详情。"
        case .timeout: return "Suno 仍在处理，请稍后查看 Suno 曲库。"
        case .playback: return "无法播放这首歌，请在 Suno 曲库查看。"
        }
    }

    static func status(_ code: Int) -> Self {
        switch code {
        case 400, 422: return .invalid
        case 401: return .login
        case 402: return .credits
        case 403: return .denied("接口")
        case 409: return .conflict
        case 429: return .busy
        default: return .unavailable
        }
    }
}

private final class SunoNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward an OAuth grant or POST to a redirected location.
        completionHandler(nil)
    }
}

/// Suno's official Streamable HTTP MCP connector. A new handshake belongs to a
/// single operation; an unsuccessful POST is never resubmitted by this client.
struct SunoClient: Sendable {
    typealias Object = [String: Any]
    private static let endpoint = URL(string: "https://api.suno.com/mcp")!
    private static let liveSession = makeSession(nil)
    private let token: String
    let session: URLSession

    init(token: String, transport: URLProtocol.Type? = nil) {
        self.token = token
        session = transport.map { Self.makeSession($0) } ?? Self.liveSession
    }

    private static func makeSession(_ transport: URLProtocol.Type?) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 150
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let transport { configuration.protocolClasses = [transport] }
        return URLSession(configuration: configuration, delegate: SunoNoRedirect(), delegateQueue: nil)
    }

    func usage() async throws -> String {
        let connection = try await connect()
        let result = try await call("account-usage", [:], on: connection)
        guard let account = result["suno_account"] as? Object else { throw SunoFailure.permission }
        let value = account["credits_remaining"]
        guard let credits = (value as? NSNumber)?.intValue ?? Int(value as? String ?? "") else {
            throw SunoFailure.unavailable
        }
        let text = "剩余 \(max(0, credits)) 积分"
        if let downloads = account["download_credits_remaining"] as? Int {
            return text + " · 可下载 \(max(0, downloads)) 首"
        }
        return text
    }

    func generate(style: String, lyrics: String, title: String, duration: Int,
                  idempotencyKey: String = UUID().uuidString,
                  progress: @escaping @Sendable (String) -> Void) async throws -> [SunoClip] {
        guard (15...360).contains(duration), (1...255).contains(idempotencyKey.utf8.count),
              !style.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SunoFailure.invalid }
        let connection = try await connect()
        guard connection.names["audio-wait"] != nil, connection.names["audio-create"] != nil else {
            throw SunoFailure.missingTool
        }
        var args: Object = ["style": style, "title": title, "duration": duration, "idempotency_key": idempotencyKey]
        if lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args["instrumental"] = true }
        else { args["lyrics"] = lyrics }
        progress("正在提交给 Suno")
        let created = try await call("audio-create", args, on: connection)
        let ids = created["clip_ids"] as? [String] ?? [created["id"] as? String].compactMap { $0 }
        guard (1...2).contains(ids.count), Set(ids).count == ids.count, ids.allSatisfy(Self.validID) else {
            throw SunoFailure.unavailable
        }

        // audio-wait waits up to ~50 seconds and returns one entry per take.
        let start = ContinuousClock.now
        var ready: [String: Object] = [:]
        var failed = Set<String>()
        while ready.count + failed.count < ids.count {
            let seconds = start.duration(to: .now).components.seconds
            if seconds >= 600 {
                if ready.isEmpty { throw SunoFailure.timeout }
                break
            }
            progress("Suno 正在生成 · \(seconds) 秒")
            let result = try await call("audio-wait", ["ids": ids, "until": "complete"], on: connection)
            for take in result["clips"] as? [Object] ?? [result] {
                guard let id = take["id"] as? String, ids.contains(id), ready[id] == nil, !failed.contains(id) else {
                    continue
                }
                let status = take["status"] as? String
                if status == "complete" { ready[id] = take }
                else if status == "error" || status == "failed" || take["error"] is String { failed.insert(id) }
            }
            if ready.count + failed.count < ids.count { try await Task.sleep(for: .seconds(2)) }
        }
        guard !ready.isEmpty else { throw SunoFailure.failed }
        progress("正在准备播放")
        var clips: [SunoClip] = []
        var statusCode: Int?
        var explanation: String?
        for id in ids where ready[id] != nil {
            do {
                let data = try await playback(id: id, take: ready[id])
                clips.append(SunoClip(id: id, data: data))
            } catch {
                try Task.checkCancellation()
                if let denial = error as? StreamDenial {
                    statusCode = 403
                    explanation = denial.message
                }
                if case SunoFailure.denied = error { statusCode = 403 }
                if case SunoFailure.login = error, statusCode == nil { statusCode = 401 }
            }
        }
        guard !clips.isEmpty else {
            throw SunoPlaybackIssue(ids: ids.filter { ready[$0] != nil }, statusCode: statusCode, explanation: explanation)
        }
        return clips
    }

    /// Retrieve an authorized playback URL for an existing song. This never
    /// invokes audio-download, requests download scope or spends download credits.
    func stream(id: String) async throws -> Data {
        guard Self.validID(id) else { throw SunoFailure.invalid }
        let connection = try await connect()
        let take = try await call("audio-retrieve", ["id": id], on: connection)
        guard take["id"] as? String == id else { throw SunoFailure.unavailable }
        return try await playback(id: id, take: take)
    }

    static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func mediaURL(_ input: String) -> URL? {
        guard let url = URL(string: input), url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased(),
              host != "api.suno.com", host.hasSuffix(".suno.com") || host.hasSuffix(".suno.ai") else { return nil }
        return url
    }

    private func playback(id: String, take: Object?) async throws -> Data {
        let direct = ((take?["audio_url"] as? String) ?? (take?["stream_url"] as? String)).flatMap(Self.mediaURL)
        let route = URL(string: "https://api.suno.com/v0/audio/\(id)/stream")!
        for first in [direct, route].compactMap({ $0 }) {
            do {
                var url = first
                for _ in 0..<4 {
                    var request = URLRequest(url: url, timeoutInterval: 100)
                    request.setValue("audio/*, application/octet-stream", forHTTPHeaderField: "Accept")
                    let (data, response) = try await send(request, authenticated: url == route)
                    if (300...399).contains(response.statusCode),
                       let location = response.value(forHTTPHeaderField: "Location"),
                       let next = Self.mediaURL(location) {
                        url = next
                        continue
                    }
                    guard response.statusCode == 200, data.count < 128_000_000,
                          let player = try? AVAudioPlayer(data: data), player.duration.isFinite,
                          player.duration > 0, player.numberOfChannels > 0 else { throw SunoFailure.playback }
                    return data
                }
            } catch {
                try Task.checkCancellation()
                if first == route {
                    if case SunoFailure.denied = error { throw SunoFailure.denied("音频播放") }
                    throw error
                }
            }
        }
        throw SunoFailure.playback
    }

    private func send(_ request: URLRequest, authenticated: Bool = true) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = request
        if authenticated {
            guard !token.isEmpty, !token.contains(where: { $0.isWhitespace || $0.isNewline }),
                  request.url?.host == Self.endpoint.host else { throw SunoFailure.login }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.url == request.url else { throw SunoFailure.unavailable }
            if http.statusCode == 403 && request.httpMethod == "GET" {
                throw StreamDenial(data, response: http)
            }
            guard (200...399).contains(http.statusCode) else { throw SunoFailure.status(http.statusCode) }
            return (data, http)
        } catch let failure as StreamDenial { throw failure }
        catch let failure as SunoFailure { throw failure }
        catch {
            try Task.checkCancellation()
            throw SunoFailure.unavailable
        }
    }

    struct Connection {
        var version = "2025-11-25"
        var sessionID: String?
        var names: [String: String] = [:]
    }

    func connect() async throws -> Connection {
        var connection = Connection()
        let info: Object = ["name": "Suiting", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"]
        let (result, response) = try await rpc("initialize", ["protocolVersion": connection.version,
            "capabilities": Object(), "clientInfo": info], on: connection)
        guard let version = result["protocolVersion"] as? String,
              ["2025-11-25", "2025-06-18", "2025-03-26"].contains(version) else { throw SunoFailure.unavailable }
        connection.version = version
        connection.sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id")
        _ = try await rpc("notifications/initialized", [:], on: connection)

        // Resolve the declared tool names, allowing the common hyphen/underscore spellings.
        var cursor: String?
        for _ in 0..<8 {
            let (page, _) = try await rpc("tools/list", cursor.map { ["cursor": $0] } ?? [:], on: connection)
            for tool in page["tools"] as? [Object] ?? [] {
                guard let name = tool["name"] as? String else { continue }
                let key = name.replacingOccurrences(of: "_", with: "-")
                connection.names[key.hasPrefix("suno-") ? String(key.dropFirst(5)) : key] = name
            }
            cursor = page["nextCursor"] as? String
            if cursor?.isEmpty != false { break }
        }
        return connection
    }

    func call(_ name: String, _ arguments: Object, on connection: Connection) async throws -> Object {
        guard let spelling = connection.names[name] else { throw SunoFailure.permission }
        let result: Object
        do {
            (result, _) = try await rpc("tools/call", ["name": spelling, "arguments": arguments], on: connection)
        } catch SunoFailure.denied {
            switch name {
            case "audio-create": throw SunoFailure.denied("创作")
            case "audio-wait", "audio-retrieve": throw SunoFailure.denied("歌曲查询")
            default: throw SunoFailure.denied("接口")
            }
        }
        let strings = (result["content"] as? [Object] ?? []).compactMap { $0["text"] as? String }
        let body = result["structuredContent"] as? Object ?? strings.compactMap { Self.object(Data($0.utf8)) }.first
        // audio-wait mirrors its first take at the top level; that take can
        // fail while a second one in clips is ready and already paid for.
        let hasTakes = name == "audio-wait" && body?["clips"] is [Object]
        if (result["isError"] as? Bool) == true || (body?["error"] is String && !hasTakes) {
            let details = ((body?["code"] as? String ?? "") + " " + strings.joined()).lowercased()
            if details.contains("insufficient_credits") || details.contains("402") { throw SunoFailure.credits }
            if details.contains("unauthorized") { throw SunoFailure.login }
            if details.contains("forbidden") { throw SunoFailure.permission }
            if details.contains("rate_limited") { throw SunoFailure.busy }
            throw SunoFailure.failed
        }
        guard let body else { throw SunoFailure.unavailable }
        return body
    }

    private static func object(_ data: Data) -> Object? {
        (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    func rpc(_ method: String, _ params: Object, on connection: Connection) async throws -> (Object, HTTPURLResponse) {
        let id = UUID().uuidString
        let notification = method == "notifications/initialized"
        var payload: Object = ["jsonrpc": "2.0", "method": method, "params": params]
        if !notification { payload["id"] = id }
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 85)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if method != "initialize" {
            request.setValue(connection.sessionID, forHTTPHeaderField: "Mcp-Session-Id")
            request.setValue(connection.version, forHTTPHeaderField: "MCP-Protocol-Version")
        }
        let (data, response) = try await send(request)
        guard (200...299).contains(response.statusCode) else { throw SunoFailure.unavailable }
        if notification { return ([:], response) }
        let reply: Object?
        if response.mimeType == "text/event-stream" {
            let events = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            reply = events.components(separatedBy: "\n\n").lazy.compactMap { event -> Object? in
                let json = event.components(separatedBy: "\n").filter { $0.hasPrefix("data:") }
                    .map { $0.dropFirst(5) }.joined(separator: "\n")
                return Self.object(Data(json.utf8))
            }.first { $0["id"] as? String == id }
        } else { reply = Self.object(data) }
        guard reply?["id"] as? String == id, let result = reply?["result"] as? Object else {
            throw SunoFailure.unavailable
        }
        return (result, response)
    }
}
