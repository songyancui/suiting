import AVFoundation
import Accelerate

/// Match Flash's 48 kHz stereo listening target from the available opening.
/// The rest of the track does not exist yet. Never boost a quiet introduction,
/// and never ride the volume as later PCM pages arrive.
enum FlashPreviewLevel {
    // BS.1770 K-weighting at 48 kHz: shelf, then high pass. vDSP uses
    // b0, b1, b2, a1, a2 per section, with a separate state per channel.
    private static let weights = [
        1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585,
        1.0, -2.0, 1.0, -1.99004745483398, 0.99007225036621
    ]
    private static let hop = 4_800
    private static let gate = pow(10.0, (-70 + 0.691) / 10)
    private static let target = pow(10.0, (-16 + 0.691) / 10)

    static func openingGain(_ buffers: [AVAudioPCMBuffer]) -> Float {
        // Up to 20 s, in 100 ms hops. A transport boundary is not a
        // musical boundary: both filter and partial hops span packets.
        let count = min(200, buffers.reduce(0) { $0 + Int($1.frameLength) } / hop)
        guard count >= 4, let filter = vDSP_biquad_CreateSetupD(weights, 2) else { return 1 }
        defer { vDSP_biquad_DestroySetupD(filter) }
        var energy = [Double](repeating: 0, count: count)
        var filtered = [Double](repeating: 0, count: hop)
        let n = vDSP_Length(hop)
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: hop) { scratch in
            guard let input = scratch.baseAddress else { return 1 }
            for channel in 0..<2 {
                var delay = [Double](repeating: 0, count: 6)
                var filled = 0, block = 0
                for buffer in buffers {
                    guard buffer.format.channelCount == 2, !buffer.format.isInterleaved,
                          buffer.format.sampleRate == 48_000, let samples = buffer.floatChannelData else { return 1 }
                    var start = 0
                    while start < Int(buffer.frameLength) && block < count {
                        let take = min(hop - filled, Int(buffer.frameLength) - start)
                        vDSP_vspdp(samples[channel] + start, 1, input + filled, 1, vDSP_Length(take))
                        filled += take
                        start += take
                        if filled == hop {
                            vDSP_biquadD(filter, &delay, input, 1, &filtered, 1, n)
                            var sum = 0.0
                            vDSP_svesqD(filtered, 1, &sum, n)
                            energy[block] += sum / Double(hop)
                            block += 1
                            filled = 0
                        }
                    }
                    if block == count { break }
                }
            }
            // Gate overlapping 400 ms windows first at -70 LUFS, then
            // at 10 dB below the preliminary mean, like the WAV export.
            let audible = (3..<count).compactMap { i -> Double? in
                let power = (energy[i-3] + energy[i-2] + energy[i-1] + energy[i]) * 0.25
                return power.isFinite && power > gate ? power : nil
            }
            guard !audible.isEmpty else { return 1 }
            let relative = audible.reduce(0, +) / Double(audible.count) * 0.1
            let accepted = audible.filter { $0 >= relative }
            guard !accepted.isEmpty else { return 1 }
            return Float(min(1, sqrt(target * Double(accepted.count) / accepted.reduce(0, +))))
        }
    }

    /// Apply once to the player's private buffer, never to transport bytes,
    /// the WAV or node volume. Keep stereo balance on unexpected late peaks.
    static func prepare(_ buffer: AVAudioPCMBuffer, gain: Float) {
        guard buffer.frameLength > 0, buffer.format.channelCount == 2, !buffer.format.isInterleaved,
              let planes = buffer.floatChannelData else { return }
        let n = vDSP_Length(buffer.frameLength)
        var factor = gain, peak: Float = 0
        for ch in 0..<2 {
            if factor != 1 { vDSP_vsmul(planes[ch], 1, &factor, planes[ch], 1, n) }
            var maximum: Float = 0
            vDSP_maxmgv(planes[ch], 1, &maximum, n)
            peak = max(peak, maximum)
        }
        // Continuous knee with unit slope at onset. This is a sample
        // ceiling for playback, not a mastering or true-peak limiter.
        let knee: Float = 0.95, room: Float = 0.04
        guard peak > knee else { return }
        for i in 0..<Int(buffer.frameLength) {
            let magnitude = max(abs(planes[0][i]), abs(planes[1][i]))
            if magnitude > knee {
                let scale = (knee + room * (1 - expf(-(magnitude - knee) / room))) / magnitude
                planes[0][i] *= scale
                planes[1][i] *= scale
            }
        }
    }
}

/// The immutable, 48 kHz stereo preview of one local Flash job. Nothing is
/// written to disk here. Only the finished WAV can enter history or favorites.
@MainActor final class FlashPlayback {
    static let rate = 48_000
    let item: Piece
    let ticket: Int
    let traits: Set<MusicTrait>
    let plannedBacking: Set<InstrumentPart>
    let submission: ListeningMemory.SongSettings.Recording
    let lyricSheet: Direction.LyricSheet?
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private var pending: [AVAudioPCMBuffer] = []
    private var connected = false
    private(set) var previewGain: Float = 1
    private var origin = 0
    private var scheduled = 0
    private var generation = 0
    private var pausedFrame: Int?
    private(set) var received = 0
    private(set) var running = false
    // "finished" means no more frames can arrive for this ticket. A failed
    // request can still have playable frames, but never a saveable recording.
    enum End { case mastered, partial }
    var end: End?
    var finished: Bool { end != nil }
    var keepHistory = true
    var needsWAV = false
    var onDrain: (() -> Void)?
    var duration: Double

    init(item: Piece, ticket: Int, plan: Piece.FlashPrompt, plannedBacking: Set<InstrumentPart>,
         submittedSeconds: Int) {
        self.item = item
        self.ticket = ticket
        self.traits = MusicTrait.fromPiece(item, submitted: plan)
        self.plannedBacking = plannedBacking
        self.submission = .init(item.effectiveDirection, prompt: plan, duration: submittedSeconds)
        self.lyricSheet = plan.lyricSheet(for: item)
        // Use the duration sent to the service until the exact WAV arrives.
        duration = Double(submittedSeconds)
    }

    var volume: Float {
        get { node.volume }
        set { node.volume = newValue }
    }
    private var position: Int {
        if let pausedFrame { return pausedFrame }
        // A newly started node can report a non-nil render time with
        // neither clock populated. AVAudioPlayerNode raises an exception
        // if asked to convert that timestamp before the first frame.
        guard running, let time = node.lastRenderTime,
              time.isSampleTimeValid || time.isHostTimeValid,
              let cursor = node.playerTime(forNodeTime: time), cursor.isSampleTimeValid
        else { return origin }
        return origin + min(scheduled - origin, max(0, Int(cursor.sampleTime)))
    }
    var seconds: Double { Double(position) / Double(Self.rate) }
    var remaining: Double {
        needsWAV ? max(0, duration - seconds) : Double(received - position) / Double(Self.rate)
    }

    // The transport has already checked sequence, sample rate and finite values.
    func append(start: Int, data: Data) -> Bool {
        let count = data.count / 8
        guard !finished, start == received, data.count % 8 == 0, (1...480_000).contains(count),
              received + count <= 90 * Self.rate,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channels = buffer.floatChannelData else { return false }
        buffer.frameLength = buffer.frameCapacity
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                channels[0][i] = raw.loadUnaligned(fromByteOffset: 8*i, as: Float.self)
                channels[1][i] = raw.loadUnaligned(fromByteOffset: 8*i + 4, as: Float.self)
            }
        }
        // A late main-actor callback can race a newly arrived block. Never
        // count the silence after exhaustion as heard audio.
        if running && position == scheduled { drained() }
        received += count
        if running { schedule(buffer) } else { pending.append(buffer) }
        return true
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        FlashPreviewLevel.prepare(buffer, gain: previewGain)
        scheduled += Int(buffer.frameLength)
        let end = scheduled, epoch = generation
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == epoch, self.scheduled == end else { return }
                self.drained()
            }
        }
    }

    private func drained() {
        generation += 1
        node.stop()
        origin = scheduled
        pausedFrame = nil
        running = false
        onDrain?()
    }

    // Ramp only playback copies, across packet boundaries. Keep the
    // node volume independent for pause, dictation and the silent tests.
    static func fadeOpening(_ buffers: [AVAudioPCMBuffer], seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        let frames = Int((min(seconds, 1) * Double(rate)).rounded())
        guard frames > 0 else { return }
        var offset = 0
        for buffer in buffers {
            guard offset < frames, let channels = buffer.floatChannelData else { break }
            let count = min(Int(buffer.frameLength), frames - offset)
            for i in 0..<count {
                let gain = Float(offset + i) / Float(frames)
                channels[0][i] *= gain
                channels[1][i] *= gain
            }
            offset += count
        }
    }

    func play(volume: Float, fadeIn: Double = 0) throws {
        self.volume = volume
        if running { return }
        if !connected {
            previewGain = FlashPreviewLevel.openingGain(pending)
            engine.attach(node)
            #if compiler(>=6.4)
            if #available(macOS 27, *) { try engine.connectNode(node, to: engine.mainMixerNode, format: format) }
            else { engine.connect(node, to: engine.mainMixerNode, format: format) }
            #else
            engine.connect(node, to: engine.mainMixerNode, format: format)
            #endif
            connected = true
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        if origin == 0 && scheduled == 0 { Self.fadeOpening(pending, seconds: fadeIn) }
        for buffer in pending { schedule(buffer) }
        pending.removeAll()
        #if compiler(>=6.4)
        if #available(macOS 27, *) { try node.playAudio() } else { node.play() }
        #else
        node.play()
        #endif
        pausedFrame = nil
        running = true
    }

    func pause() {
        guard running else { return }
        pausedFrame = position
        node.pause()
        running = false
    }

    func stop() {
        onDrain = nil
        generation += 1
        running = false
        pending.removeAll()
        if connected { node.stop(); engine.stop() }
    }
}
