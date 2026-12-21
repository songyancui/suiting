import AVFoundation
import Combine
import Speech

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

    private var session: UUID?
    private var recognizer: SFSpeechRecognizer?
    private var capture: VoiceCapture?
    private var recognition: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var cutoff: TimeInterval = 0
    private var transcript = ""

    /// The callback replaces the current draft, it does not append a fragment.
    func start(onText: @escaping (String) -> Void) {
        guard !busy, !listening else { return }
        let id = UUID()
        session = id
        errorMessage = nil
        transcript = ""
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
                self.begin(recognizer, id: id, onText: onText)
            }
        }
    }

    private func begin(_ speech: SFSpeechRecognizer, id: UUID, onText: @escaping (String) -> Void) {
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
                guard let self, self.session == id else { return }
                if let text, !text.isEmpty, text != self.transcript {
                    self.transcript = text
                    self.scheduleEnd(after: 1.4, id: id)
                    onText(text)
                    guard self.session == id else { return }
                }
                if final || failed {
                    self.finish(self.transcript.isEmpty ? "没听清，请重试或打字" : nil)
                }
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

    // Leave more time for the first word. New text can extend a session only up to its cutoff.
    private func scheduleEnd(after seconds: TimeInterval, id: UUID) {
        timeout?.cancel()
        let delay = max(0, min(seconds, cutoff - ProcessInfo.processInfo.systemUptime))
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.session == id else { return }
            self.finish(self.transcript.isEmpty ? "没听清，请重试或打字" : nil)
        }
    }

    /// Keep the most recent draft in the caller. Invalidate all queued callbacks immediately.
    func stop() { finish(nil) }
    func cancel() { finish(nil) }

    private func finish(_ message: String?) {
        session = nil
        timeout?.cancel()
        timeout = nil
        capture?.close()
        capture = nil
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        transcript = ""
        busy = false
        listening = false
        errorMessage = message
    }
}
