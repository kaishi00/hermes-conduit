//
//  OggOpusCAFRemuxer.swift
//  Conduit
//
//  Repackages Ogg Opus (`.ogg`, `.oga`, `.opus`, RFC 7845) into Apple's Core
//  Audio Format (`.caf`) with `kAudioFormatOpus` packets so `AVAudioPlayer`
//  can play it inline across all supported iOS versions (17.0+).
//
//  CoreAudio has decoded Opus inside CAF since iOS 11, whereas Ogg container
//  parsing (`'Oggf'`) did not exist before iOS 18.4, and even on iOS 26.5
//  `AVAudioPlayer(data:)` accepts Ogg Opus at init but fails `prepareToPlay()`
//  and `play()`. Remuxing copies the raw Opus packets without re-encoding and
//  returns nil for non-Opus Ogg streams (such as Ogg Vorbis) or malformed data.
//

import AVFoundation
import Foundation

enum OggOpusCAFRemuxer {
    private static let oggMagic: [UInt8] = [0x4F, 0x67, 0x67, 0x53] // "OggS"
    private static let opusHeadMagic: [UInt8] = [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64] // "OpusHead"
    private static let opusTagsMagic: [UInt8] = [0x4F, 0x70, 0x75, 0x73, 0x54, 0x61, 0x67, 0x73] // "OpusTags"
    private static let maxPacketBytes = 8 * 1024 * 1024
    private static let maxOpusPacketSamples = 5760 // 120 ms at 48 kHz (RFC 6716 §3.2.5)

    struct RemuxResult: Sendable, Equatable {
        let cafData: Data
        /// Signed Q7.8 dB output gain from `OpusHead` bytes 16–17 (RFC 7845 §5.1).
        let outputGain: Int16
    }

    enum RemuxAttempt: Sendable, Equatable {
        case unattempted
        case notOgg
        case failed
        case succeeded(RemuxResult)
    }

    /// True when `data` begins with an Ogg page capture pattern (`OggS`).
    nonisolated static func isOgg(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data.prefix(4).elementsEqual(oggMagic)
    }

    /// Repackages a single-stream mono or stereo Ogg Opus bitstream into a CAF
    /// container carrying the original Opus packets, returning a `RemuxAttempt`
    /// that distinguishes non-Ogg bytes, failed Ogg remuxing, and success.
    nonisolated static func remux(_ data: Data) -> RemuxAttempt {
        guard isOgg(data) else { return .notOgg }
        guard let result = remuxToResult(data) else { return .failed }
        return .succeeded(result)
    }

    /// Repackages a single-stream mono or stereo Ogg Opus bitstream into a CAF
    /// container carrying the original Opus packets. Returns `nil` for non-Opus
    /// Ogg codecs (Vorbis, FLAC, etc.), multistream layouts, or malformed data.
    nonisolated static func remuxToCAF(_ data: Data) -> Data? {
        remuxToResult(data)?.cafData
    }

    private nonisolated static func remuxToResult(_ data: Data) -> RemuxResult? {
        guard isOgg(data) else { return nil }
        guard let parsed = parseOggOpus(data),
              let cafData = buildCAF(parsed) else {
            return nil
        }
        return RemuxResult(cafData: cafData, outputGain: parsed.outputGain)
    }

    /// Prepares an `AVAudioPlayer` from `data` that passes both `duration > 0`
    /// and `prepareToPlay()`. `remux` may carry an off-actor `remux(_:)` result
    /// so a failed Ogg remux is not repeated synchronously on `@MainActor`.
    static func makePlayer(
        data: Data,
        fileTypeHint: String?,
        remux: RemuxAttempt = .unattempted
    ) -> AVAudioPlayer? {
        makePlayer(data: data, fileTypeHint: fileTypeHint, remux: remux, remuxOgg: { remuxToResult($0) })
    }

    static func makePlayer(
        data: Data,
        fileTypeHint: String?,
        remux: RemuxAttempt,
        remuxOgg: (Data) -> RemuxResult?
    ) -> AVAudioPlayer? {
        // Ogg Opus is remuxed to CAF first: on iOS 26.5 `AVAudioPlayer(data:)`
        // initializes from Ogg Opus with `duration > 0` yet fails `prepareToPlay()`
        // and `play()`, while iOS 17–18.3 has no Ogg demuxer at all.
        let resolved: RemuxResult?
        switch remux {
        case .unattempted:
            resolved = isOgg(data) ? remuxOgg(data) : nil
        case .notOgg, .failed:
            resolved = nil
        case .succeeded(let result):
            resolved = result
        }

        if let resolved,
           let player = preparedPlayer(data: resolved.cafData, fileTypeHint: AVFileType.caf.rawValue) {
            applyOutputGain(resolved.outputGain, to: player)
            return player
        }
        if let player = preparedPlayer(data: data, fileTypeHint: fileTypeHint) {
            return player
        }
        // Retry without the filename hint in case the bytes are a different
        // playable container (e.g. MP3 or WAV saved under a `.ogg` extension).
        if fileTypeHint != nil,
           let player = preparedPlayer(data: data, fileTypeHint: nil) {
            return player
        }
        return nil
    }

    private static func applyOutputGain(_ outputGain: Int16, to player: AVAudioPlayer) {
        guard outputGain != 0 else { return }
        let linearGain = pow(10.0, Double(outputGain) / (20.0 * 256.0))
        player.volume = Float(min(max(linearGain, 0.0), 1.0))
    }

    private static func preparedPlayer(data: Data, fileTypeHint: String?) -> AVAudioPlayer? {
        guard let player = try? AVAudioPlayer(data: data, fileTypeHint: fileTypeHint),
              player.duration > 0,
              player.prepareToPlay() else {
            return nil
        }
        return player
    }

    // MARK: - Ogg Opus parsing (RFC 3533 + RFC 7845)

    private struct ParsedOpus {
        let channels: UInt32
        let preSkip: UInt16
        let outputGain: Int16
        let packets: [Data]
        let packetSamples: [Int]
        let totalSamples: Int64
        let initialGranuleOffset: Int64
        let lastGranulePosition: Int64?
    }

    private nonisolated static func parseOggOpus(_ data: Data) -> ParsedOpus? {
        let bytes = [UInt8](data)
        let count = bytes.count
        var offset = 0

        var targetSerial: UInt32?
        var channels: UInt32 = 0
        var preSkip: UInt16 = 0
        var outputGain: Int16 = 0
        var seenHead = false
        var seenTags = false

        var packets: [Data] = []
        var packetSamples: [Int] = []
        var totalSamples: Int64 = 0
        var initialGranuleOffset: Int64 = 0
        var seenNonEOSAudioGranule = false
        var lastGranulePosition: Int64?

        var pending = Data()
        var hasPending = false

        while offset + 27 <= count {
            // Verify "OggS" magic and version 0.
            guard bytes[offset] == 0x4F,
                  bytes[offset + 1] == 0x67,
                  bytes[offset + 2] == 0x67,
                  bytes[offset + 3] == 0x53,
                  bytes[offset + 4] == 0 else {
                return nil
            }

            let headerType = bytes[offset + 5]
            let continued = (headerType & 0x01) != 0
            let isEOS = (headerType & 0x04) != 0
            let granule = readInt64LE(bytes, at: offset + 6)
            let serial = readUInt32LE(bytes, at: offset + 14)
            let segmentCount = Int(bytes[offset + 26])

            let segmentTableStart = offset + 27
            let payloadStart = segmentTableStart + segmentCount
            guard payloadStart <= count else { return nil }

            var pagePayloadLength = 0
            for i in 0..<segmentCount {
                pagePayloadLength += Int(bytes[segmentTableStart + i])
            }
            let pageEnd = payloadStart + pagePayloadLength
            guard pageEnd <= count else { return nil }

            if let targetSerial, serial != targetSerial {
                offset = pageEnd
                continue
            }

            if continued {
                guard hasPending else { return nil }
            } else if hasPending {
                // Previous packet never terminated before a fresh page started.
                return nil
            }

            var cursor = payloadStart
            var completedAudioOnPage = false

            for i in 0..<segmentCount {
                let segLen = Int(bytes[segmentTableStart + i])
                if segLen > 0 {
                    guard pending.count + segLen <= maxPacketBytes else { return nil }
                    pending.append(contentsOf: bytes[cursor..<(cursor + segLen)])
                    cursor += segLen
                }
                hasPending = true

                if segLen < 255 {
                    let packet = pending
                    pending = Data()
                    hasPending = false

                    if !seenHead {
                        guard let head = parseOpusHead(packet) else { return nil }
                        targetSerial = serial
                        channels = head.channels
                        preSkip = head.preSkip
                        outputGain = head.outputGain
                        seenHead = true
                    } else if !seenTags {
                        guard packet.count >= 8, packet.prefix(8).elementsEqual(opusTagsMagic) else {
                            return nil
                        }
                        seenTags = true
                    } else if !packet.isEmpty {
                        guard let samples = samplesInOpusPacket(packet) else { return nil }
                        let (nextTotal, overflow) = totalSamples.addingReportingOverflow(Int64(samples))
                        guard !overflow else { return nil }
                        packets.append(packet)
                        packetSamples.append(samples)
                        totalSamples = nextTotal
                        completedAudioOnPage = true
                    }
                }
            }

            if completedAudioOnPage, granule >= 0 {
                if !seenNonEOSAudioGranule, !isEOS {
                    seenNonEOSAudioGranule = true
                    if granule >= totalSamples {
                        initialGranuleOffset = granule - totalSamples
                    }
                }
                lastGranulePosition = granule
            }

            offset = pageEnd
            if isEOS && seenHead {
                break
            }
        }

        guard seenHead, seenTags, !packets.isEmpty, !hasPending else { return nil }
        return ParsedOpus(
            channels: channels,
            preSkip: preSkip,
            outputGain: outputGain,
            packets: packets,
            packetSamples: packetSamples,
            totalSamples: totalSamples,
            initialGranuleOffset: initialGranuleOffset,
            lastGranulePosition: lastGranulePosition
        )
    }

    private nonisolated static func parseOpusHead(_ packet: Data) -> (channels: UInt32, preSkip: UInt16, outputGain: Int16)? {
        guard packet.count >= 19,
              packet.prefix(8).elementsEqual(opusHeadMagic) else {
            return nil
        }
        let base = packet.startIndex
        let version = packet[base + 8]
        // RFC 7845 §5.1: major version (upper 4 bits) must be 0.
        guard (version & 0xF0) == 0 else { return nil }
        let channelCount = packet[base + 9]
        let mappingFamily = packet[base + 18]
        // CoreAudio's single-stream Opus layout supports mono and stereo (family 0).
        guard (channelCount == 1 || channelCount == 2), mappingFamily == 0 else { return nil }
        let preSkip = UInt16(packet[base + 10]) | (UInt16(packet[base + 11]) << 8)
        let rawOutputGain = UInt16(packet[base + 16]) | (UInt16(packet[base + 17]) << 8)
        let outputGain = Int16(bitPattern: rawOutputGain)
        return (UInt32(channelCount), preSkip, outputGain)
    }

    /// Exact number of 48 kHz samples decoded from one RFC 6716 Opus packet.
    nonisolated static func samplesInOpusPacket(_ packet: Data) -> Int? {
        guard !packet.isEmpty else { return nil }
        let base = packet.startIndex
        let toc = packet[base]
        let config = Int((toc >> 3) & 0x1F)
        let samplesPerFrame: Int
        switch config {
        case 0...11: // SILK-only
            let durations = [480, 960, 1920, 2880]
            samplesPerFrame = durations[config & 3]
        case 12...15: // Hybrid
            samplesPerFrame = (config & 1) == 0 ? 480 : 960
        default: // CELT-only (16...31)
            let durations = [120, 240, 480, 960]
            samplesPerFrame = durations[config & 3]
        }

        let code = toc & 0x03
        let frameCount: Int
        switch code {
        case 0:
            frameCount = 1
        case 1, 2:
            frameCount = 2
        default: // code == 3: arbitrary frame count in byte 1 (bits 0..5)
            guard packet.count >= 2 else { return nil }
            let count = Int(packet[base + 1] & 0x3F)
            guard (1...48).contains(count) else { return nil }
            frameCount = count
        }

        let total = samplesPerFrame * frameCount
        guard total <= maxOpusPacketSamples else { return nil }
        return total
    }

    // MARK: - CAF muxing (Apple Core Audio Format)

    private nonisolated static func buildCAF(_ opus: ParsedOpus) -> Data? {
        let totalSamples = opus.totalSamples
        guard totalSamples > 0 else { return nil }

        let priming = Int64(opus.preSkip)
        guard priming < totalSamples else { return nil }

        let validFrames: Int64
        let remainder: Int64
        if let lastGranule = opus.lastGranulePosition,
           lastGranule >= opus.initialGranuleOffset {
            let normalizedGranule = lastGranule - opus.initialGranuleOffset
            if normalizedGranule > priming,
               normalizedGranule <= totalSamples {
                validFrames = normalizedGranule - priming
                remainder = totalSamples - normalizedGranule
            } else {
                validFrames = totalSamples - priming
                remainder = 0
            }
        } else {
            validFrames = totalSamples - priming
            remainder = 0
        }
        guard validFrames > 0,
              priming <= Int64(Int32.max),
              remainder <= Int64(Int32.max) else {
            return nil
        }

        let firstFrameCount = opus.packetSamples[0]
        let isUniformFrameCount = opus.packetSamples.allSatisfy { $0 == firstFrameCount }
        let framesPerPacket: UInt32 = isUniformFrameCount ? UInt32(firstFrameCount) : 0

        // Build `pakt` body first so its exact size is known.
        var paktBody = Data()
        paktBody.reserveCapacity(24 + opus.packets.count * (isUniformFrameCount ? 2 : 4))
        appendInt64BE(Int64(opus.packets.count), to: &paktBody)
        appendInt64BE(validFrames, to: &paktBody)
        appendInt32BE(Int32(priming), to: &paktBody)
        appendInt32BE(Int32(remainder), to: &paktBody)
        for i in 0..<opus.packets.count {
            appendCAFVarInt(opus.packets[i].count, to: &paktBody)
            if !isUniformFrameCount {
                appendCAFVarInt(opus.packetSamples[i], to: &paktBody)
            }
        }

        let audioPayloadBytes = opus.packets.reduce(0) { $0 + $1.count }
        var out = Data()
        out.reserveCapacity(8 + 44 + 24 + 12 + paktBody.count + 16 + audioPayloadBytes)

        // CAF file header: 'caff', version 1, flags 0
        out.append(contentsOf: [0x63, 0x61, 0x66, 0x66])
        appendUInt16BE(1, to: &out)
        appendUInt16BE(0, to: &out)

        // 'desc' chunk (32 bytes)
        out.append(contentsOf: [0x64, 0x65, 0x73, 0x63])
        appendInt64BE(32, to: &out)
        appendUInt64BE(Double(48_000.0).bitPattern, to: &out) // mSampleRate
        out.append(contentsOf: [0x6F, 0x70, 0x75, 0x73])       // mFormatID = 'opus'
        appendUInt32BE(0, to: &out)                            // mFormatFlags
        appendUInt32BE(0, to: &out)                            // mBytesPerPacket (variable)
        appendUInt32BE(framesPerPacket, to: &out)              // mFramesPerPacket
        appendUInt32BE(opus.channels, to: &out)                // mChannelsPerFrame
        appendUInt32BE(0, to: &out)                            // mBitsPerChannel

        // 'chan' chunk (12 bytes): kAudioChannelLayoutTag_Mono or _Stereo
        let channelLayoutTag: UInt32 = opus.channels == 1 ? 0x0064_0001 : 0x0065_0002
        out.append(contentsOf: [0x63, 0x68, 0x61, 0x6E])
        appendInt64BE(12, to: &out)
        appendUInt32BE(channelLayoutTag, to: &out)
        appendUInt32BE(0, to: &out)
        appendUInt32BE(0, to: &out)

        // 'pakt' chunk
        out.append(contentsOf: [0x70, 0x61, 0x6B, 0x74])
        appendInt64BE(Int64(paktBody.count), to: &out)
        out.append(paktBody)

        // 'data' chunk
        out.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
        appendInt64BE(Int64(4 + audioPayloadBytes), to: &out)
        appendUInt32BE(0, to: &out) // mEditCount
        for packet in opus.packets {
            out.append(packet)
        }

        return out
    }

    // MARK: - Binary helpers

    private nonisolated static func readUInt32LE(_ bytes: [UInt8], at index: Int) -> UInt32 {
        UInt32(bytes[index])
            | (UInt32(bytes[index + 1]) << 8)
            | (UInt32(bytes[index + 2]) << 16)
            | (UInt32(bytes[index + 3]) << 24)
    }

    private nonisolated static func readInt64LE(_ bytes: [UInt8], at index: Int) -> Int64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[index + i]) << UInt64(i * 8)
        }
        return Int64(bitPattern: value)
    }

    private nonisolated static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private nonisolated static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private nonisolated static func appendInt32BE(_ value: Int32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private nonisolated static func appendUInt64BE(_ value: UInt64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private nonisolated static func appendInt64BE(_ value: Int64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    /// Big-endian 7-bit variable-length integer used in CAF `pakt` tables.
    private nonisolated static func appendCAFVarInt(_ value: Int, to data: inout Data) {
        var remaining = UInt64(max(0, value))
        var encoded: [UInt8] = [UInt8(remaining & 0x7F)]
        remaining >>= 7
        while remaining > 0 {
            encoded.append(UInt8((remaining & 0x7F) | 0x80))
            remaining >>= 7
        }
        for byte in encoded.reversed() {
            data.append(byte)
        }
    }
}
