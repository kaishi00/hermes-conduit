//
//  SynthesizedTone.swift
//  Conduit
//
//  Short status sounds made in code, so the app ships no sound files for
//  them: CarPlay's earcons and the tone an answered call from Hermes plays
//  while it opens.
//

import Foundation

enum SynthesizedTone {
    static let sampleRate = 44_100.0

    /// A mono 16-bit PCM WAV of `notes`, each (frequency in Hz, duration in
    /// seconds); a frequency of 0 is a rest. Each note has a short fade in
    /// and out so it never clicks.
    static func wav(notes: [(Double, Double)], level: Double = 0.6) -> Data {
        var samples: [Int16] = []
        for (frequency, duration) in notes {
            let count = Int(sampleRate * duration)
            guard frequency > 0 else {
                samples.append(contentsOf: repeatElement(0, count: count))
                continue
            }
            let fade = max(1, Int(sampleRate * 0.012))
            for index in 0..<count {
                let envelope = min(1, Double(index) / Double(fade), Double(count - 1 - index) / Double(fade))
                let value = sin(2 * .pi * frequency * Double(index) / sampleRate) * envelope * level
                samples.append(Int16(value * Double(Int16.max)))
            }
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate) * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(byteCount)
        for sample in samples { append(sample) }
        return data
    }
}
