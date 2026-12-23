#if SUITING_MAGENTA
import AVFoundation

/// One continuous audio timeline. Every minute gets its own title and recording,
/// but only an explicit skip restarts the model's state.
@MainActor final class MagentaLive {
    struct Block {
        let piece: Piece
        let pcm: Data
    }

    private let session: MagentaSession
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let next: () -> Piece
    private let onAir: (Block) -> Void
    private let status: (Int, Bool) -> Void
    private let failure: (Error) -> Void
    private var scheduled: [Block] = []
    private var request: Task<Void, Never>?
    private var position = 0
    private var reset = true
    private var paused = true
    private var stopped = false
    private var primed = false
    private var observer: NSObjectProtocol?
    private(set) var recipe: Piece

    init(session: MagentaSession, first: Piece, next: @escaping () -> Piece,
         onAir: @escaping (Block) -> Void, status: @escaping (Int, Bool) -> Void,
         failure: @escaping (Error) -> Void) {
        self.session = session
        self.recipe = first
        self.next = next
        self.onAir = onAir
        self.status = status
        self.failure = failure
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    func steer(_ piece: Piece) { recipe = piece }

    func skip() {
        recipe = next()
        reset = true
        position = 0
        fill()
    }

    func setVolume(_ value: Float) { node.volume = value }

    func pause() {
        paused = true
        if primed { node.pause() }
    }

    func resume() {
        guard !stopped, paused else { return }
        paused = false
        if primed { node.play() }
        else { startIfReady() }
        fill()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        request?.cancel()
        request = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        node.stop()
        engine.stop()
        scheduled.removeAll()
    }

    private func fill() {
        guard !paused, !stopped, request == nil, scheduled.count < 3 else { return }
        if position == 60 {
            recipe = next()
            position = 0
        }
        let current = recipe
        let restart = reset
        reset = false
        position += 1
        request = Task { [weak self, session] in
            do {
                let pcm = try await session.second(prompt: current.magentaPrompt, reset: restart)
                guard let self, !self.stopped, !Task.isCancelled else { return }
                self.request = nil
                try self.schedule(Block(piece: current, pcm: pcm))
                self.fill()
            } catch {
                guard let self, !self.stopped, !Task.isCancelled else { return }
                self.failure(error)
            }
        }
    }

    private func schedule(_ block: Block) throws {
        guard block.pcm.count == MagentaSession.bytesPerSecond,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000),
              let channels = buffer.floatChannelData else { throw MagentaFailure.output }
        buffer.frameLength = 48_000
        block.pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<48_000 {
                channels[0][i] = Float(samples[2 * i]) / 32768
                channels[1][i] = Float(samples[2 * i + 1]) / 32768
            }
        }
        scheduled.append(block)
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in self?.played() }
        }
        status(scheduled.count, false)
        startIfReady()
    }

    private func startIfReady() {
        guard !stopped, !paused, !primed, scheduled.count >= 2 else { return }
        do {
            if !engine.isRunning { try engine.start() }
            if observer == nil {
                observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                    object: engine, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, !self.stopped else { return }
                        self.failure(MagentaFailure.output)
                    }
                }
            }
            primed = true
            node.play()
            onAir(scheduled[0])
        } catch { failure(MagentaFailure.output) }
    }

    private func played() {
        guard !stopped, !scheduled.isEmpty else { return }
        scheduled.removeFirst()
        if let head = scheduled.first {
            onAir(head)
        } else {
            primed = false
            node.pause()
        }
        status(scheduled.count, scheduled.isEmpty && !paused)
        fill()
    }
}
#endif
