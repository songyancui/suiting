import AVFoundation
import Combine
import Speech

/// Typed text and partial dictation share a single editor. A partial result is
/// visible immediately, but cannot be sent until recognition settles. If only
/// a partial survives, require a correction or a separate confirmation first.
struct MusicDraft {
    static let limit = MusicInstruction.limit
    private var saved = ""
    // A retry can start on a different song. Keep the old text and its
    // reference together until a replacement transcript is accepted.
    private var savedReferenceID: Int?
    private var captureReferenceID: Int?
    private(set) var session: UUID?
    private(set) var transcript = ""
    private(set) var awaitingFinal = false
    private(set) var needsReview = false

    var text: String { transcript.isEmpty ? saved : transcript }
    var referenceID: Int? { transcript.isEmpty ? savedReferenceID : captureReferenceID }
    var tooLong: Bool { text.count > Self.limit }
    var submission: String? {
        guard session == nil, !needsReview, !tooLong else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    mutating func begin(referenceID: Int? = nil) -> UUID {
        let id = UUID()
        session = id
        captureReferenceID = referenceID
        transcript = ""
        awaitingFinal = false
        return id
    }

    mutating func stopInput(id: UUID) -> Bool {
        guard session == id, !awaitingFinal else { return false }
        awaitingFinal = true
        return true
    }

    mutating func receive(_ words: String, id: UUID) -> Bool {
        guard id == session, !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              words != transcript else { return false }
        transcript = words
        return true
    }

    mutating func end(failed: Bool = false) {
        if !transcript.isEmpty && (!failed || saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            saved = transcript
            savedReferenceID = captureReferenceID
            needsReview = failed
        }
        session = nil
        captureReferenceID = nil
        awaitingFinal = false
        transcript = ""
    }

    mutating func edit(_ value: String, referenceID: Int? = nil) {
        // A typed correction or explicit confirmation belongs to the words
        // on screen, even if playback advanced in the meantime.
        let starting = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let clearing = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        savedReferenceID = clearing ? nil : (starting ? referenceID : self.referenceID)
        session = nil
        captureReferenceID = nil
        awaitingFinal = false
        needsReview = false
        transcript = ""
        saved = value
    }
}

/// Each press owns its own audio stream. A late tap must never feed a new request.
private final class VoiceCapture: @unchecked Sendable {
    private enum InputError: Error { case noMicrophone }
    let request = SFSpeechAudioBufferRecognitionRequest()
    private let engine = AVAudioEngine()
    private let gate = NSLock()
    private var closed = false
    private var tapped = false

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw InputError.noMicrophone
        }
        if #available(macOS 27, *) {
            try input.installAudioTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
                self?.append(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
                self?.append(buffer)
            }
        }
        tapped = true
        engine.prepare()
        try engine.start()
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        // Do not block the audio callback during shutdown.
        guard gate.try() else { return }
        defer { gate.unlock() }
        if !closed { request.append(buffer) }
    }

    func close() {
        gate.lock()
        guard !closed else { gate.unlock(); return }
        closed = true
        gate.unlock()
        if tapped { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
        request.endAudio()
    }

    deinit { close() }
}

@MainActor
final class VoiceInput: ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var busy = false
    @Published private(set) var errorMessage: String?

    @Published private(set) var draft = MusicDraft()
    private var session: UUID? { draft.session }
    private var recognizer: SFSpeechRecognizer?
    private var capture: VoiceCapture?
    private var recognition: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var cutoff: TimeInterval = 0

    func start(referenceID: Int) {
        guard session == nil else { return }
        let id = draft.begin(referenceID: referenceID)
        errorMessage = nil
        busy = true

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self, self.session == id else { return }
                guard status == .authorized else {
                    self.finish("未授权语音识别，可以直接打字")
                    return
                }
                guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
                      recognizer.locale.identifier.hasPrefix("zh"),
                      recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
                    self.finish("本机中文识别不可用，可以直接打字")
                    return
                }
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                guard self.session == id else { return }
                guard allowed else {
                    self.finish("麦克风未授权，可以直接打字")
                    return
                }
                self.begin(recognizer, id: id)
            }
        }
    }

    private func begin(_ speech: SFSpeechRecognizer, id: UUID) {
        guard speech.supportsOnDeviceRecognition, speech.isAvailable else {
            finish("本机中文识别不可用，可以直接打字")
            return
        }
        let stream = VoiceCapture()
        let request = stream.request
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.contextualStrings = ["钢琴", "舒缓", "木吉他", "鼓点", "纯音乐", "人声", "弦乐"]
        capture = stream
        recognizer = speech
        recognition = speech.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor in
                self?.receive(text, final: final, failed: failed, id: id)
            }
        }
        do {
            try stream.start()
        } catch {
            finish("无法打开麦克风，可以直接打字")
            return
        }
        listening = true
        busy = false
        cutoff = ProcessInfo.processInfo.systemUptime + 16
        scheduleEnd(after: 7, id: id)
    }

    private func receive(_ text: String?, final: Bool, failed: Bool, id: UUID) {
        guard session == id else { return }
        let changed = draft.receive(text ?? "", id: id)
        if final || failed {
            if final, let text, !text.isEmpty { finish(nil) }
            else { finishIncomplete() }
        } else if changed && !draft.awaitingFinal {
            scheduleEnd(after: 1.4, id: id)
        }
    }

    // Leave more time for the first word. New text can extend a session only up to its cutoff.
    private func scheduleEnd(after seconds: TimeInterval, id: UUID) {
        timeout?.cancel()
        let delay = max(0, min(seconds, cutoff - ProcessInfo.processInfo.systemUptime))
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.session == id else { return }
            self.stop()
        }
    }

    func edit(_ value: String, referenceID: Int) {
        let interrupted = session != nil
        draft.edit(value, referenceID: referenceID)
        if interrupted || errorMessage != nil { finish(nil) }
    }

    func stop() {
        guard let id = session else { return }
        if busy { finish(nil); return }
        guard draft.stopInput(id: id) else { return }
        timeout?.cancel()
        // Stop capturing and restore the music immediately. endAudio() asks
        // Speech to finish the words already captured. Cancelling here would
        // discard a final correction, including a late negation.
        listening = false
        capture?.close()
        capture = nil
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.session == id, self.draft.awaitingFinal else { return }
            self.finishIncomplete()
        }
    }

    private func finishIncomplete() {
        finish(draft.transcript.isEmpty ? "没听清，请重试或打字" : "识别中断，请核对文字")
    }

    func cancel() {
        draft = MusicDraft()
        finish(nil)
    }

    private func finish(_ message: String?) {
        draft.end(failed: message != nil)
        timeout?.cancel()
        timeout = nil
        capture?.close()
        capture = nil
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        busy = false
        listening = false
        errorMessage = message
    }
}
