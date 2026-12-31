import Foundation

/// A deterministic instrumental sketch for auditioning changes before a model is connected.
/// No MIDI assets, output device or microphone are needed. Call off the main thread.
enum MusicPreview {
    private static let rate = 32_000
    private enum Voice: Int { case felt, reed, air, bass, kick, brush, tick }

    static func render(seed: Int, bpm: Int, piano: Double, energy: Double, duration: Double) -> Data {
        let seconds = duration.isFinite ? min(120, max(1, duration)) : 30
        var mix = Mix(frames: Int((seconds * Double(rate)).rounded()), seed: seed)
        mix.arrange(beat: 60 / Double(min(116, max(54, bpm))),
                    piano: min(1, max(0, piano)), energy: min(1, max(0, energy)))
        return mix.wav()
    }

    private struct Mix {
        let frames: Int
        var left: [Float], right: [Float]
        var samples: [Int: [Float]] = [:]
        var state: UInt64

        init(frames: Int, seed: Int) {
            self.frames = frames
            left = .init(repeating: 0, count: frames)
            right = left
            state = UInt64(truncatingIfNeeded: seed) &+ 0x12345678
        }

        mutating func random() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 32) / 4294967296
        }

        mutating func arrange(beat: Double, piano: Double, energy: Double) {
            let scale = [0, 2, 4, 5, 7, 9, 11]
            let tonic = [48, 50, 51, 53, 55, 46][Int(random() * 6)]
            func pitch(_ step: Int) -> Int { tonic + scale[step % 7] + 12 * (step / 7) }
            let chords = [
                [3, 2, 5, 0, 1, 4, 0, 0], [0, 2, 3, 4, 5, 2, 1, 4],
                [3, 4, 2, 5, 1, 4, 0, 0], [5, 2, 3, 0, 1, 5, 3, 4]
            ]
            let progression = chords[Int(random() * Double(chords.count))]
            let bars = max(1, Int((Double(frames) / Double(rate) - 2.3) / (beat * 4)) + 1)
            let swing = 0.54 + 0.05 * random()
            let answer = random() < 0.5 ? [2, 1, 0, 3] : [1, 3, 2, 1]
            let question = random() < 0.5 ? [0, 1, 2, 1] : [1, 0, 2, 3]
            let keyLevel = 0.18 + piano * 0.54
            for bar in 0..<bars {
                let last = bar == bars - 1
                let opening = bar == 0
                let bridge = bars > 8 && bar >= bars / 2 && bar < bars / 2 + 2
                let degree = last ? 0 : bar == bars - 2 ? 4 : progression[bar % 8]
                var root = pitch(degree)
                if root > 51 { root -= 12 }
                let start = Double(bar * 4) * beat
                let accent = bridge ? 0.45 : (opening || last ? 0.0 : 1.0)
                let groove = accent * (0.24 + 0.76 * energy)
                let chord = [0, 2, 4, 6].map { interval -> Int in
                    var note = pitch(degree + interval)
                    if note < 53 { note += 12 }
                    return note
                }.sorted()
                let hold = last ? 5.5 : 4 * beat
                // Stagger attacks slightly. The felt piano takes over from the reed keys.
                for (i, note) in chord.enumerated() {
                    let t = start + Double(i) * (0.014 + 0.012 * random())
                    let pan = Double(i) * 0.26 - 0.39
                    add(.air, note, t, hold + 0.14, 0.097 - 0.042 * piano, -pan)
                    if piano > 0 { add(.felt, note, t, hold, 0.23 * piano, pan) }
                    if piano < 1 { add(.reed, note, t, hold, 0.18 * (1 - piano), pan) }
                }
                add(.bass, root - 12, start, hold * 0.95, 0.27, 0)
                if last {
                    add(piano > 0.3 ? .felt : .reed, tonic + 24, start + 0.12, 5, 0.22, 0.13)
                    break
                }
                if energy > 0.4 && !bridge && !opening {
                    add(.bass, root - (bar % 2 == 0 ? 5 : 0), start + (2 + swing) * beat, beat, 0.14, 0)
                }
                // An answering phrase uses the same rhythmic shape but a different contour.
                let pattern = (bar % 4 >= 2) != bridge ? answer : question
                let offsets = bar % 2 == 0 ? [0.04, 1 + swing, 2, 3 + swing] : [swing, 1, 2 + swing, 3]
                for i in 0..<4 {
                    if (opening || bridge) && i % 2 != 0 { continue }
                    if i == 3 && (energy < 0.3 || random() < 0.53) { continue }
                    var note = chord[pattern[i]] + 12
                    if note > 76 { note -= 12 }
                    let t = start + beat * offsets[i] + 0.017 * random()
                    let velocity = i == 0 ? 0.40 : 0.22 + random() * 0.12
                    if piano > 0 { add(.felt, note, t, 1.6 * beat, velocity * piano, 0.16) }
                    if piano < 1 { add(.reed, note, t, 1.6 * beat, velocity * (1 - piano), 0.13) }
                }
                if piano > 0.42 && !bridge {
                    for i in 0..<3 where i != 1 || energy > 0.45 {
                        add(.felt, chord[(bar + i) % 4], start + (Double(i) + swing) * beat, beat * 1.2, 0.21 * keyLevel, -0.28)
                    }
                }
                if groove == 0 { continue }
                for j in 0..<4 {
                    let t = start + Double(j) * beat
                    if j % 2 == 0 {
                        add(.kick, 0, t + (j == 2 && bar % 3 == 1 ? swing * beat : 0), 0.45, groove * 0.4, 0)
                    } else {
                        add(.brush, 0, t + 0.016, 0.24, groove * 0.21, 0.12)
                    }
                    if energy > 0.22 {
                        add(.tick, 0, t + beat * swing + 0.01 * random(), 0.11, groove * (0.04 + 0.025 * random()), -0.24)
                    }
                }
            }
        }

        mutating func add(_ voice: Voice, _ pitch: Int, _ time: Double, _ length: Double, _ gain: Double, _ pan: Double) {
            let key = voice.rawValue * 128 + pitch
            if samples[key] == nil { samples[key] = MusicPreview.sample(voice, pitch) }
            guard let sample = samples[key] else { return }
            let start = Int(time * Double(rate))
            let n = min(sample.count, frames - start, Int(length * Double(rate)))
            guard n > 0 else { return }
            let releaseFrames = min(n, voice == .air ? rate / 3 : rate / 12)
            let release = Float(releaseFrames)
            let l = Float(gain * sqrt(1 - pan)), r = Float(gain * sqrt(1 + pan))
            // Only the release needs an envelope. Avoid the per-frame
            // division on the sustained portion of every layered note.
            let tail = n - releaseFrames
            var i = 0
            while i < n {
                let v = i < tail ? sample[i] : sample[i] * (Float(n - i) / release)
                left[start + i] += v * l
                right[start + i] += v * r
                i += 1
            }
        }

        mutating func wav() -> Data {
            // A quiet stereo room. Normalize the entire take, preserving musical dynamics.
            var sum = 0.0, peak: Float = 0
            for i in 0..<frames {
                if i >= 4753 {
                    left[i] += 0.128 * right[i - 3137] + 0.092 * left[i - 4733]
                    right[i] += 0.116 * left[i - 2947] + 0.108 * right[i - 4753]
                }
                let fade = min(1, Float(i) / 1200, Float(frames - 1 - i) / 48000)
                left[i] *= fade
                right[i] *= fade
                sum += Double(left[i] * left[i] + right[i] * right[i])
                peak = max(peak, abs(left[i]), abs(right[i]))
            }
            let rms = Float(sqrt(sum / Double(frames * 2)))
            let gain = min(0.92 / max(peak, 0.001), 0.12 / max(rms, 0.001)) * 32767
            var pcm = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                pcm[2*i] = Int16(left[i] * gain).littleEndian
                pcm[2*i+1] = Int16(right[i] * gain).littleEndian
            }
            var data = Data(capacity: 44 + 4 * frames)
            func put<T: FixedWidthInteger>(_ x: T) {
                withUnsafeBytes(of: x.littleEndian) { data.append(contentsOf: $0) }
            }
            data.append(contentsOf: "RIFF".utf8)
            put(UInt32(36 + 4 * frames))
            data.append(contentsOf: "WAVEfmt ".utf8)
            put(UInt32(16)); put(UInt16(1)); put(UInt16(2)); put(UInt32(rate))
            put(UInt32(rate * 4)); put(UInt16(4)); put(UInt16(16))
            data.append(contentsOf: "data".utf8)
            put(UInt32(4 * frames))
            pcm.withUnsafeBytes { data.append(contentsOf: $0) }
            return data
        }
    }

    /// Cache the complete decaying spectrum once per distinct note in the arrangement.
    private static func sample(_ voice: Voice, _ pitch: Int) -> [Float] {
        let seconds: Double
        switch voice {
        case .kick, .brush, .tick: seconds = 0.45
        case .air, .bass: seconds = 5.5
        default: seconds = 4.5
        }
        let sr = Double(rate)
        let hz = 440 * pow(2, Double(pitch - 69) / 12)
        var wave = [Float](repeating: 0, count: Int(sr * seconds))
        // Damped sinusoid by second-order recurrence, with one trig call per partial.
        func partial(_ frequency: Double, _ gain: Double, _ decay: Double) {
            let omega = 2 * Double.pi * frequency / sr
            let r = exp(-decay / sr)
            let a = 2 * r * cos(omega), b = r * r
            var x = 0.0, y = -gain * sin(omega) / r
            let limit = min(wave.count, Int(10 * sr / decay))
            var i = 0
            while i < limit {
                wave[i] += Float(x)
                let next = a * x - b * y
                y = x
                x = next
                i += 1
            }
        }
        var attack = 0.009
        switch voice {
        case .felt:
            attack = 0.003
            let decay = 1.23 + hz / 700
            for (index, level) in [0.64, 0.31, 0.17, 0.069, 0.05, 0.025, 0.021, 0.011].enumerated() {
                let n = Double(index + 1)
                let frequency = hz * n * sqrt(1 + 0.00012 * n * n)
                partial(frequency, level, decay * (1 + Double(index * index) * 0.11))
            }
            partial(hz * 1.0017, 0.19, 1.22)
            partial(hz * 2.004, 0.09, 2.55)
            partial(1250 + hz, 0.036, 42)
        case .reed:
            attack = 0.021
            partial(hz, 0.78, 1.69)
            partial(hz * 2.002, 0.082, 3.6)
            partial(hz * 3.008, 0.127, 6.1)
            partial(hz * 5.05, 0.04, 13)
        case .air:
            attack = 0.48
            partial(hz * 0.9967, 0.48, 0.37)
            partial(hz * 1.0033, 0.45, 0.38)
            partial(hz * 2, 0.19, 0.5)
        case .bass:
            attack = 0.032
            partial(hz, 0.82, 0.96)
            partial(hz * 2, 0.32, 1.8)
            partial(hz * 3, 0.084, 3.8)
        case .kick:
            attack = 0.003
            for i in wave.indices {
                let t = Double(i) / sr
                wave[i] = Float(sin(2 * Double.pi * (49 * t + 1.7 * (1 - exp(-43 * t)))) * exp(-14 * t))
            }
        case .brush, .tick:
            attack = 0.003
            var noise: UInt32 = 1111, low = 0.0, prev = 0.0
            for i in wave.indices {
                noise = noise &* 1664525 &+ 1013904223
                let x = Double(noise) / 2147483648 - 1
                low += (x - low) * 0.47
                let out = voice == .brush ? low : (x - prev) * 0.62
                wave[i] = Float(out * exp(-(voice == .brush ? 21 : 46) * Double(i) / sr))
                prev = x
            }
            if voice == .brush { partial(182, 0.34, 34) }
        }
        let n = Int(attack * sr)
        for i in 0..<n { wave[i] *= Float(i) / Float(n) }
        return wave
    }
}
