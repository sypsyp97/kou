import AppKit
import Foundation

/// Subtle, in-memory synthesized audio cues for start, completion, and cancel.
/// Off by default; uses NSSound with short low-gain PCM buffers so it never touches audio input
/// or ducks media playback.
@MainActor final class SoundCuePlayer {
    enum Cue { case start, done, cancel }

    static let shared = SoundCuePlayer()

    private let startData: Data
    private let doneData: Data
    private let cancelData: Data

    private init() {
        startData = Self.makeWav(notes: [(freq: 587.33, duration: 0.032, gain: 0.13), (freq: 783.99, duration: 0.048, gain: 0.14)])
        doneData = Self.makeWav(notes: [(freq: 880.0, duration: 0.065, gain: 0.12)])
        cancelData = Self.makeWav(notes: [(freq: 440.0, duration: 0.030, gain: 0.11), (freq: 329.63, duration: 0.045, gain: 0.10)])
    }

    func play(_ cue: Cue, force: Bool = false) {
        guard force || UserDefaults.standard.bool(forKey: "soundFeedback") else { return }
        let data: Data
        switch cue {
        case .start: data = startData
        case .done: data = doneData
        case .cancel: data = cancelData
        }
        guard let sound = NSSound(data: data) else { return }
        sound.play()
    }

    private static func makeWav(notes: [(freq: Double, duration: Double, gain: Double)]) -> Data {
        let sampleRate = 44_100
        var samples: [Int16] = []
        for note in notes {
            let count = Int(Double(sampleRate) * note.duration)
            let attack = max(1, Int(Double(sampleRate) * 0.004))
            for i in 0..<count {
                let t = Double(i) / Double(sampleRate)
                let env: Double
                if i < attack {
                    env = Double(i) / Double(attack)
                } else {
                    let progress = Double(i - attack) / Double(max(1, count - attack))
                    env = exp(-5.0 * progress) * (1.0 - progress)
                }
                let fundamental = sin(2.0 * Double.pi * note.freq * t)
                let harmonic = 0.22 * sin(2.0 * Double.pi * note.freq * 2.0 * t)
                let value = (fundamental + harmonic) * note.gain * env
                let clamped = max(-1.0, min(1.0, value))
                samples.append(Int16(clamped * 32_767.0))
            }
        }
        let byteCount = samples.count * 2
        var data = Data(capacity: 44 + byteCount)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + byteCount))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8); u32(16)
        u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        data.append(contentsOf: "data".utf8); u32(UInt32(byteCount))
        for s in samples { u16(UInt16(bitPattern: s)) }
        return data
    }
}
