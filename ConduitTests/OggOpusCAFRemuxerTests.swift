import AVFoundation
import XCTest
@testable import Conduit

final class OggOpusCAFRemuxerTests: XCTestCase {

    // MARK: - Magic & TOC helpers

    func testIsOggDetectsCapturePattern() {
        XCTAssertTrue(OggOpusCAFRemuxer.isOgg(Data([0x4F, 0x67, 0x67, 0x53, 0x00])))
        XCTAssertFalse(OggOpusCAFRemuxer.isOgg(Data([0x4F, 0x67, 0x67])))
        XCTAssertFalse(OggOpusCAFRemuxer.isOgg(Data("ID3\u{03}\u{00}".utf8)))
        XCTAssertFalse(OggOpusCAFRemuxer.isOgg(Data("caff\u{00}\u{01}".utf8)))
    }

    func testSamplesInOpusPacketDecodesRFC6716TOC() {
        // Config 0 (SILK 10ms = 480), code 0 (1 frame)
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([0x00, 0x00])), 480)
        // Config 1 (SILK 20ms = 960), code 0 (1 frame)
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([0x08, 0x00])), 960)
        // Config 2 (SILK 40ms = 1920), code 0 (1 frame)
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([0x10, 0x00])), 1920)
        // Config 3 (SILK 60ms = 2880), code 0 (1 frame)
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([0x18, 0x00])), 2880)
        // Config 12 (Hybrid 10ms = 480), code 1 (2 frames) -> 960
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([(12 << 3) | 1, 0x00])), 960)
        // Config 13 (Hybrid 20ms = 960), code 2 (2 frames) -> 1920
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([(13 << 3) | 2, 0x00])), 1920)
        // Config 16 (CELT 2.5ms = 120), code 3 with 4 frames -> 480
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([(16 << 3) | 3, 4])), 480)
        // Config 19 (CELT 20ms = 960), code 0 -> 960
        XCTAssertEqual(OggOpusCAFRemuxer.samplesInOpusPacket(Data([19 << 3])), 960)

        // Invalid packets
        XCTAssertNil(OggOpusCAFRemuxer.samplesInOpusPacket(Data()))
        // Code 3 missing frame count byte
        XCTAssertNil(OggOpusCAFRemuxer.samplesInOpusPacket(Data([0x03])))
        // Code 3 with 0 frames
        XCTAssertNil(OggOpusCAFRemuxer.samplesInOpusPacket(Data([0x03, 0x00])))
        // Code 3 exceeding 120 ms (60ms * 3 = 180ms > 120ms)
        XCTAssertNil(OggOpusCAFRemuxer.samplesInOpusPacket(Data([(3 << 3) | 3, 3])))
    }

    // MARK: - CAF remuxing

    func testRemuxMonoUniformOggOpusProducesPlayableCAF() throws {
        // 50 packets * 20 ms = 1.000 s (48,000 samples); preSkip = 312; trim 200 trailing samples.
        let packet = Data([0xF8, 0xFF, 0xFE]) // CELT FB 20ms mono silent Opus frame
        let packets = Array(repeating: packet, count: 50)
        let preSkip: UInt16 = 312
        let granule: Int64 = Int64(packets.count * 960) - 200
        let ogg = Self.makeOggOpus(channels: 1, preSkip: preSkip, packets: packets, finalGranule: granule)

        let caf = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(ogg))
        XCTAssertEqual(caf.prefix(4), Data("caff".utf8))

        // Verify desc chunk
        let desc = try XCTUnwrap(Self.cafChunk("desc", in: caf))
        XCTAssertEqual(desc.count, 32)
        XCTAssertEqual(Self.readDoubleBE(desc, at: 0), 48_000.0)
        XCTAssertEqual(desc[8..<12], Data("opus".utf8))
        XCTAssertEqual(Self.readUInt32BE(desc, at: 20), 960) // uniform mFramesPerPacket
        XCTAssertEqual(Self.readUInt32BE(desc, at: 24), 1)   // mono

        // Verify chan chunk
        let chan = try XCTUnwrap(Self.cafChunk("chan", in: caf))
        XCTAssertEqual(Self.readUInt32BE(chan, at: 0), 0x0064_0001) // mono layout

        // Verify pakt chunk
        let pakt = try XCTUnwrap(Self.cafChunk("pakt", in: caf))
        XCTAssertEqual(Self.readInt64BE(pakt, at: 0), 50)                   // mNumberPackets
        XCTAssertEqual(Self.readInt64BE(pakt, at: 8), granule - Int64(preSkip)) // mNumberValidFrames
        XCTAssertEqual(Self.readInt32BE(pakt, at: 16), Int32(preSkip))      // mPrimingFrames
        XCTAssertEqual(Self.readInt32BE(pakt, at: 20), 200)                 // mRemainderFrames

        // Verify data chunk contains exact raw Opus packets after 4-byte editCount
        let dataChunk = try XCTUnwrap(Self.cafChunk("data", in: caf))
        XCTAssertEqual(dataChunk.count, 4 + packets.count * packet.count)

        // Verify AVAudioPlayer opens and prepares the remuxed clip cleanly.
        let player = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: ogg, fileTypeHint: "org.xiph.ogg-audio", remuxedCAF: caf))
        XCTAssertEqual(player.duration, Double(granule - Int64(preSkip)) / 48_000.0, accuracy: 0.02)
    }

    func testRemuxStereoMixedFrameDurationUsesVariableFramesPerPacket() throws {
        // Mix 10ms (config 18, 480 samples) and 20ms (config 19, 960 samples) stereo packets.
        let pkt10ms = Data([(18 << 3) | 0x04, 0xFF, 0xFE])
        let pkt20ms = Data([(19 << 3) | 0x04, 0xFF, 0xFE])
        let packets = Array(repeating: [pkt10ms, pkt20ms], count: 10).flatMap { $0 }
        let totalSamples: Int64 = Int64(10 * (480 + 960))
        let ogg = Self.makeOggOpus(channels: 2, preSkip: 312, packets: packets, finalGranule: totalSamples)

        let caf = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(ogg))
        let desc = try XCTUnwrap(Self.cafChunk("desc", in: caf))
        XCTAssertEqual(Self.readUInt32BE(desc, at: 20), 0) // variable mFramesPerPacket
        XCTAssertEqual(Self.readUInt32BE(desc, at: 24), 2) // stereo

        let chan = try XCTUnwrap(Self.cafChunk("chan", in: caf))
        XCTAssertEqual(Self.readUInt32BE(chan, at: 0), 0x0065_0002) // stereo layout

        let player = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: ogg, fileTypeHint: "org.xiph.ogg-audio", remuxedCAF: caf))
        XCTAssertGreaterThan(player.duration, 0.25)
    }

    func testRemuxReassemblesContinuedMultiPageAnd255BytePackets() throws {
        // Build an exact 255-byte packet (lacing [255, 0]) plus a 300-byte packet
        // split across two Ogg pages (continuation flag 0x01).
        var pkt255 = Data([0xF8])
        pkt255.append(contentsOf: [UInt8](repeating: 0x00, count: 254))
        var pkt300 = Data([0xF8])
        pkt300.append(contentsOf: [UInt8](repeating: 0x00, count: 299))

        var ogg = Data()
        ogg.append(Self.makeOggPage(headerType: 0x02, granule: 0, serial: 42, sequence: 0,
                                    segments: [Self.opusHead(channels: 1, preSkip: 312)]))
        ogg.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 42, sequence: 1,
                                    segments: [Self.opusTags()]))
        // Page 2: exact 255-byte packet ([255, 0]) followed by first 255 bytes of pkt300 ([255], unterminated)
        ogg.append(Self.makeRawOggPage(headerType: 0x00, granule: 960, serial: 42, sequence: 2,
                                       lacing: [255, 0, 255],
                                       payload: pkt255 + pkt300.prefix(255)))
        // Page 3: continuation (0x01) + EOS (0x04) carrying the remaining 45 bytes of pkt300
        ogg.append(Self.makeRawOggPage(headerType: 0x05, granule: 1920, serial: 42, sequence: 3,
                                       lacing: [45],
                                       payload: Data(pkt300.dropFirst(255))))

        let caf = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(ogg))
        let pakt = try XCTUnwrap(Self.cafChunk("pakt", in: caf))
        XCTAssertEqual(Self.readInt64BE(pakt, at: 0), 2)
        XCTAssertEqual(Self.readInt64BE(pakt, at: 8), 1920 - 312)
        let dataChunk = try XCTUnwrap(Self.cafChunk("data", in: caf))
        XCTAssertEqual(dataChunk.dropFirst(4), pkt255 + pkt300)
    }

    func testRemuxRejectsNonOpusAndMalformedOgg() {
        // Ogg Vorbis BOS page ("\x01vorbis")
        let vorbisBOS = Self.makeOggPage(headerType: 0x02, granule: 0, serial: 1, sequence: 0,
                                         segments: [Data([0x01]) + Data("vorbis".utf8) + Data(repeating: 0, count: 23)])
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(vorbisBOS))

        // Multistream Opus (6 channels, mapping family 1)
        var multiHead = Self.opusHead(channels: 2, preSkip: 312)
        multiHead[9] = 6
        multiHead[18] = 1
        var multi = Self.makeOggPage(headerType: 0x02, granule: 0, serial: 1, sequence: 0, segments: [multiHead])
        multi.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 1, sequence: 1, segments: [Self.opusTags()]))
        multi.append(Self.makeOggPage(headerType: 0x04, granule: 960, serial: 1, sequence: 2, segments: [Data([0xF8, 0xFF, 0xFE])]))
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(multi))

        // Incompatible major version (0x10)
        var badVersion = Self.opusHead(channels: 1, preSkip: 312)
        badVersion[8] = 0x10
        let badVersionOgg = Self.makeOggPage(headerType: 0x02, granule: 0, serial: 1, sequence: 0, segments: [badVersion])
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(badVersionOgg))

        // Missing OpusTags packet
        var noTags = Self.makeOggPage(headerType: 0x02, granule: 0, serial: 1, sequence: 0, segments: [Self.opusHead(channels: 1, preSkip: 312)])
        noTags.append(Self.makeOggPage(headerType: 0x04, granule: 960, serial: 1, sequence: 1, segments: [Data([0xF8, 0xFF, 0xFE])]))
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(noTags))

        // No audio packets
        var emptyAudio = Self.makeOggPage(headerType: 0x02, granule: 0, serial: 1, sequence: 0, segments: [Self.opusHead(channels: 1, preSkip: 312)])
        emptyAudio.append(Self.makeOggPage(headerType: 0x04, granule: 0, serial: 1, sequence: 1, segments: [Self.opusTags()]))
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(emptyAudio))

        // preSkip >= totalSamples (1 packet = 960 samples, preSkip = 960)
        let allTrimmed = Self.makeOggOpus(channels: 1, preSkip: 960, packets: [Data([0xF8, 0xFF, 0xFE])], finalGranule: 960)
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(allTrimmed))

        // Truncated page
        let valid = Self.makeOggOpus(channels: 1, preSkip: 312, packets: [Data([0xF8, 0xFF, 0xFE])], finalGranule: 960)
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(valid.prefix(valid.count - 3)))
    }

    // MARK: - ChatAudioClipPlayer integration

    @MainActor
    func testChatAudioClipPlayerDistinguishesTooLargeUnavailableUnsupportedAndPlaysOggOpus() async throws {
        let player = ChatAudioClipPlayer()
        defer { player.stop() }

        // 1. Too large
        player.toggle(id: "big", filename: "recording.ogg", loadResult: { .tooLarge })
        try await waitUntil { player.problems["big"] != nil }
        XCTAssertEqual(player.problems["big"], .tooLarge)
        XCTAssertEqual(player.problems["big"]?.localizedDescription, AppLocalization.string("Too large to open on this phone"))

        // 2. Unavailable
        player.toggle(id: "missing", filename: "gone.ogg", loadResult: { .unavailable })
        try await waitUntil { player.problems["missing"] != nil }
        XCTAssertEqual(player.problems["missing"], .unavailable)
        XCTAssertEqual(player.problems["missing"]?.localizedDescription, AppLocalization.string("Couldn't open this file"))

        // 3. Unsupported (Ogg Vorbis header with no decoder on iOS)
        let vorbis = Self.makeOggPage(headerType: 0x06, granule: 0, serial: 1, sequence: 0,
                                      segments: [Data([0x01]) + Data("vorbis".utf8) + Data(repeating: 0, count: 23)])
        player.toggle(id: "vorbis", filename: "song.ogg", loadResult: { .loaded(vorbis) })
        try await waitUntil { player.problems["vorbis"] != nil }
        XCTAssertEqual(player.problems["vorbis"], .unsupported)

        // 4. Valid Ogg Opus remuxes and loads with positive duration
        let oggOpus = Self.makeOggOpus(channels: 1, preSkip: 312,
                                       packets: Array(repeating: Data([0xF8, 0xFF, 0xFE]), count: 25),
                                       finalGranule: 24_000)
        player.toggle(id: "opus", filename: "voice.ogg", loadResult: { .loaded(oggOpus) })
        try await waitUntil { player.clip?.id == "opus" && (player.clip?.duration ?? 0) > 0 }
        XCTAssertNil(player.problems["opus"])
        XCTAssertGreaterThan(player.clip?.duration ?? 0, 0.4)
        player.stop(id: "opus")
        XCTAssertNil(player.clip)
    }

    // MARK: - WorkspaceFileKind coverage

    func testWorkspaceFileKindTreatsEveryGatewayAudioExtensionAsQuickLook() {
        for ext in GatewayMediaKind.audioExtensions {
            XCTAssertEqual(
                WorkspaceFileKind(name: "clip.\(ext)"),
                .quickLook,
                "Expected .\(ext) to open in Quick Look rather than the text viewer"
            )
        }
    }

    // MARK: - Test fixture builders

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2.0, condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Timed out waiting for expected player state")
    }

    private static func makeOggOpus(channels: UInt8, preSkip: UInt16, packets: [Data], finalGranule: Int64) -> Data {
        var ogg = Data()
        ogg.append(makeOggPage(headerType: 0x02, granule: 0, serial: 7, sequence: 0,
                               segments: [opusHead(channels: channels, preSkip: preSkip)]))
        ogg.append(makeOggPage(headerType: 0x00, granule: 0, serial: 7, sequence: 1,
                               segments: [opusTags()]))
        ogg.append(makeOggPage(headerType: 0x04, granule: finalGranule, serial: 7, sequence: 2,
                               segments: packets))
        return ogg
    }

    private static func opusHead(channels: UInt8, preSkip: UInt16) -> Data {
        var data = Data("OpusHead".utf8)
        data.append(1) // version
        data.append(channels)
        data.append(UInt8(preSkip & 0xFF))
        data.append(UInt8((preSkip >> 8) & 0xFF))
        data.append(contentsOf: [0x80, 0xBB, 0x00, 0x00]) // 48000 Hz LE
        data.append(contentsOf: [0x00, 0x00])             // output gain 0
        data.append(0)                                    // channel mapping family 0
        return data
    }

    private static func opusTags() -> Data {
        var data = Data("OpusTags".utf8)
        let vendor = Data("test".utf8)
        data.append(contentsOf: [UInt8(vendor.count), 0, 0, 0])
        data.append(vendor)
        data.append(contentsOf: [0, 0, 0, 0]) // 0 comments
        return data
    }

    private static func makeOggPage(headerType: UInt8, granule: Int64, serial: UInt32, sequence: UInt32, segments: [Data]) -> Data {
        var lacing: [UInt8] = []
        var payload = Data()
        for packet in segments {
            var remaining = packet.count
            while remaining >= 255 {
                lacing.append(255)
                remaining -= 255
            }
            lacing.append(UInt8(remaining))
            payload.append(packet)
        }
        return makeRawOggPage(headerType: headerType, granule: granule, serial: serial, sequence: sequence, lacing: lacing, payload: payload)
    }

    private static func makeRawOggPage(headerType: UInt8, granule: Int64, serial: UInt32, sequence: UInt32, lacing: [UInt8], payload: Data) -> Data {
        var page = Data("OggS".utf8)
        page.append(0) // version
        page.append(headerType)
        var g = granule.littleEndian
        withUnsafeBytes(of: &g) { page.append(contentsOf: $0) }
        var s = serial.littleEndian
        withUnsafeBytes(of: &s) { page.append(contentsOf: $0) }
        var seq = sequence.littleEndian
        withUnsafeBytes(of: &seq) { page.append(contentsOf: $0) }
        page.append(contentsOf: [0, 0, 0, 0]) // CRC unused by remuxer
        page.append(UInt8(lacing.count))
        page.append(contentsOf: lacing)
        page.append(payload)
        return page
    }

    private static func cafChunk(_ type: String, in data: Data) -> Data? {
        let target = Data(type.utf8)
        var offset = 8
        while offset + 12 <= data.count {
            let chunkType = data[offset..<(offset + 4)]
            let chunkSize = Int(readInt64BE(data, at: offset + 4))
            let bodyStart = offset + 12
            let bodyEnd = bodyStart + chunkSize
            guard chunkSize >= 0, bodyEnd <= data.count else { return nil }
            if chunkType == target {
                return Data(data[bodyStart..<bodyEnd])
            }
            offset = bodyEnd
        }
        return nil
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readInt32BE(_ data: Data, at offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32BE(data, at: offset))
    }

    private static func readInt64BE(_ data: Data, at offset: Int) -> Int64 {
        let base = data.startIndex + offset
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[base + i])
        }
        return Int64(bitPattern: value)
    }

    private static func readDoubleBE(_ data: Data, at offset: Int) -> Double {
        Double(bitPattern: UInt64(bitPattern: readInt64BE(data, at: offset)))
    }
}
