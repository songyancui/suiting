import AVFoundation
import Foundation

enum SunoDownloadResult: Sendable {
    case requiresCredit(remaining: Int?)
    case ready(Data)
}

private enum SunoDownloadError: LocalizedError {
    case authorization, exhausted, plan, dailyLimit, unavailable, processing
    case invalid, untrusted, tooLarge, uncertain

    var errorDescription: String? {
        switch self {
        case .authorization: return "请确认歌曲归属和 Suno 下载授权。"
        case .exhausted: return "Suno 下载次数已用完。"
        case .plan: return "Suno 提示当前套餐不支持这次下载。"
        case .dailyLimit: return "已到 Suno 每日下载上限，请等待重置。"
        case .processing: return "Suno 仍在准备文件，请稍后再检查。"
        case .invalid: return "Suno 未返回可用的 MP3 文件。"
        case .untrusted: return "下载地址未通过验证，请在 Suno 原曲页下载。"
        case .tooLarge: return "Suno 下载文件过大，请在原曲页下载。"
        case .uncertain: return "无法确认下载结果，请先在 Suno 核对下载额度。"
        case .unavailable: return "未能取得 Suno 下载文件，请在原曲页查看。"
        }
    }
}

extension SunoClient {
    /// Call only after the user has granted download access. Even a confirmed
    /// request first checks whether the specific MP3 is already free to fetch.
    func fetchDownload(id: String, confirm: Bool = false) async throws -> SunoDownloadResult {
        guard Self.validID(id) else { throw SunoDownloadError.invalid }
        let connection = try await connect()
        guard let name = connection.names["audio-download"] else { throw SunoDownloadError.authorization }
        let check = try await downloadResponse(name, id: id, spend: false, on: connection)
        guard confirm, case .requiresCredit = check else { return check }
        try Task.checkCancellation()
        // No retries of a metered submission, including after timeouts.
        return try await downloadResponse(name, id: id, spend: true, on: connection)
    }

    private func downloadResponse(_ name: String, id: String, spend: Bool,
                                  on connection: Connection) async throws -> SunoDownloadResult {
        var args: Object = ["id": id, "format": "mp3"]
        if spend { args["confirm"] = true }
        let result: Object
        do {
            (result, _) = try await rpc("tools/call", ["name": name, "arguments": args], on: connection)
        } catch SunoFailure.credits { throw SunoDownloadError.exhausted }
        catch SunoFailure.denied { throw SunoDownloadError.authorization }
        catch SunoFailure.login { throw SunoFailure.login }
        catch SunoFailure.busy { throw SunoFailure.busy }
        catch {
            try Task.checkCancellation()
            throw spend ? SunoDownloadError.uncertain : .unavailable
        }

        let text = (result["content"] as? [Object] ?? []).compactMap { $0["text"] as? String }
        let body = result["structuredContent"] as? Object ?? text.lazy.compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object
        }.first
        guard let body else { throw spend ? SunoDownloadError.uncertain : .unavailable }
        let refusal = (body["error"] as? Object) ?? body
        let reason = refusal["reason"] as? String ?? refusal["code"] as? String
        switch reason {
        case "no_permission", "forbidden", "insufficient_scope": throw SunoDownloadError.authorization
        case "quota_exhausted", "insufficient_credits": throw SunoDownloadError.exhausted
        case "plan_required", "feature_not_on_plan": throw SunoDownloadError.plan
        case "daily_limit_exceeded", "quota_exceeded": throw SunoDownloadError.dailyLimit
        case "rate_limited": throw SunoFailure.busy
        case "format_unsupported", "invalid_format", "invalid_asset": throw SunoDownloadError.invalid
        default: break
        }
        guard result["isError"] as? Bool != true,
              body["error"] == nil || body["error"] is NSNull,
              body["format"] == nil || body["format"] as? String == "mp3",
              body["id"] == nil || body["id"] as? String == id,
              body["audio_id"] == nil || body["audio_id"] as? String == id else {
            throw spend ? SunoDownloadError.uncertain : .unavailable
        }

        switch body["status"] as? String {
        case "requires_credit":
            guard !spend else { throw SunoDownloadError.uncertain }
            let value = body["credits_remaining"] ?? body["download_credits_remaining"]
            let count = value as? Int ?? Int(value as? String ?? "")
            if let count, count <= 0 { throw SunoDownloadError.exhausted }
            return .requiresCredit(remaining: count)
        case "processing": throw SunoDownloadError.processing
        case "ready", "complete", "ok", "success", nil:
            guard let raw = body["url"] as? String, let url = URL(string: raw) else {
                throw spend ? SunoDownloadError.uncertain : .unavailable
            }
            return .ready(try await receiveMP3(url))
        default: throw spend ? SunoDownloadError.uncertain : .unavailable
        }
    }

    private func receiveMP3(_ initial: URL) async throws -> Data {
        var url = initial
        for _ in 0..<4 {
            try Task.checkCancellation()
            guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443, let host = url.host?.lowercased(),
                  host == "suno.com" || host.hasSuffix(".suno.com") ||
                  host == "suno.ai" || host.hasSuffix(".suno.ai") ||
                  host == "suno-data-uploads.s3.amazonaws.com" else {
                throw SunoDownloadError.untrusted
            }
            // Construct a fresh GET for each hop. OAuth is used on MCP only.
            var request = URLRequest(url: url, timeoutInterval: 100)
            request.setValue("audio/mpeg, application/octet-stream", forHTTPHeaderField: "Accept")
            let reader = SunoMP3Reader()
            let source = URLSession(configuration: session.configuration, delegate: reader, delegateQueue: nil)
            defer { source.invalidateAndCancel() }
            source.dataTask(with: request).resume()
            var iterator = reader.result.stream.makeAsyncIterator()
            let value = try await iterator.next()
            try Task.checkCancellation()
            guard let (data, response) = value, response.url == url else { throw SunoDownloadError.unavailable }
            if [301, 302, 303, 307, 308].contains(response.statusCode),
               let location = response.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: url)?.absoluteURL {
                url = next
                continue
            }
            guard response.statusCode == 200 else { throw SunoDownloadError.unavailable }
            guard let player = try? AVAudioPlayer(data: data),
                  player.settings[AVAudioFileTypeKey] as? UInt32 == kAudioFileMP3Type,
                  player.duration.isFinite, player.duration > 0, player.numberOfChannels > 0 else {
                throw SunoDownloadError.invalid
            }
            return data
        }
        throw SunoDownloadError.untrusted
    }
}

/// The session's serial delegate queue owns the buffer. Bound the transfer
/// even when Content-Length is absent, without writing a temporary file.
private final class SunoMP3Reader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let result = AsyncThrowingStream<(Data, HTTPURLResponse), Error>.makeStream()
    private let limit = 128_000_000
    private var data = Data()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if response.expectedContentLength > limit {
            result.continuation.finish(throwing: SunoDownloadError.tooLarge)
            completionHandler(.cancel)
        } else { completionHandler(.allow) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= limit - data.count else {
            result.continuation.finish(throwing: SunoDownloadError.tooLarge)
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error == nil, let response = task.response as? HTTPURLResponse else {
            // Network error strings can include expiring URLs.
            result.continuation.finish(throwing: SunoDownloadError.unavailable)
            return
        }
        result.continuation.yield((data, response))
        result.continuation.finish()
    }
}
