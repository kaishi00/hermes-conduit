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
        let remux = OggOpusCAFRemuxer.remux(ogg)
        guard case .succeeded(let result) = remux else {
            return XCTFail("Expected succeeded remux result")
        }
        XCTAssertEqual(result.cafData, caf)
        XCTAssertEqual(result.outputGain, 0)
        let player = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: ogg, fileTypeHint: "org.xiph.ogg-audio", remux: remux))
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

        let player = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: ogg, fileTypeHint: "org.xiph.ogg-audio", remux: OggOpusCAFRemuxer.remux(ogg)))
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

    func testMakePlayerDoesNotRepeatFailedRemux() throws {
        let packet = Data([0xF8, 0xFF, 0xFE])
        let ogg = Self.makeOggOpus(channels: 1, preSkip: 312, packets: Array(repeating: packet, count: 10), finalGranule: 9600)
        let caf = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(ogg))

        // Verify remux(_:) classifies non-Ogg, invalid Ogg, and valid Ogg Opus.
        XCTAssertEqual(OggOpusCAFRemuxer.remux(caf), .notOgg)
        let vorbis = Self.makeOggPage(headerType: 0x06, granule: 0, serial: 1, sequence: 0,
                                      segments: [Data([0x01]) + Data("vorbis".utf8) + Data(repeating: 0, count: 23)])
        XCTAssertEqual(OggOpusCAFRemuxer.remux(vorbis), .failed)
        guard case .succeeded(let result) = OggOpusCAFRemuxer.remux(ogg) else {
            return XCTFail("Expected .succeeded for valid Ogg Opus")
        }
        XCTAssertEqual(result.cafData, caf)

        // With `.failed`, `.notOgg`, and `.succeeded`, makePlayer must not re-run
        // Ogg->CAF remuxing on @MainActor; only `.unattempted` on Ogg bytes runs it.
        var remuxCalls = 0
        let countAndRemux: (Data) -> OggOpusCAFRemuxer.RemuxResult? = { input in
            remuxCalls += 1
            return OggOpusCAFRemuxer.remuxToCAF(input).map {
                OggOpusCAFRemuxer.RemuxResult(cafData: $0, outputGain: 0)
            }
        }

        _ = OggOpusCAFRemuxer.makePlayer(data: ogg, fileTypeHint: "org.xiph.ogg-audio", remux: .failed, remuxOgg: countAndRemux)
        XCTAssertEqual(remuxCalls, 0)

        XCTAssertNil(OggOpusCAFRemuxer.makePlayer(data: vorbis, fileTypeHint: "org.xiph.ogg-audio", remux: .failed, remuxOgg: countAndRemux))
        XCTAssertEqual(remuxCalls, 0)

        XCTAssertNotNil(OggOpusCAFRemuxer.makePlayer(data: caf, fileTypeHint: AVFileType.caf.rawValue, remux: .notOgg, remuxOgg: countAndRemux))
        XCTAssertEqual(remuxCalls, 0)

        XCTAssertNotNil(OggOpusCAFRemuxer.makePlayer(data: ogg, fileTypeHint: "org.xiph.ogg-audio", remux: .succeeded(result), remuxOgg: countAndRemux))
        XCTAssertEqual(remuxCalls, 0)

        XCTAssertNotNil(OggOpusCAFRemuxer.makePlayer(data: caf, fileTypeHint: AVFileType.caf.rawValue, remux: .unattempted, remuxOgg: countAndRemux))
        XCTAssertEqual(remuxCalls, 0)

        XCTAssertNotNil(OggOpusCAFRemuxer.makePlayer(data: ogg, fileTypeHint: "org.xiph.ogg-audio", remux: .unattempted, remuxOgg: countAndRemux))
        XCTAssertEqual(remuxCalls, 1)
    }

    func testRemuxRejectsUnfinishedTrailingPackets() {
        let validPkt = Data([0xF8, 0xFF, 0xFE])
        let partial255 = Data(repeating: 0xAA, count: 255)

        // 1. Non-EOS final page ending mid-packet (segLen == 255)
        var noEOS = Data()
        noEOS.append(Self.makeOggPage(headerType: 0x02, granule: 0, serial: 9, sequence: 0,
                                      segments: [Self.opusHead(channels: 1, preSkip: 312)]))
        noEOS.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 9, sequence: 1,
                                      segments: [Self.opusTags()]))
        noEOS.append(Self.makeRawOggPage(headerType: 0x00, granule: 960, serial: 9, sequence: 2,
                                         lacing: [UInt8(validPkt.count), 255],
                                         payload: validPkt + partial255))
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(noEOS))

        // 2. EOS final page ending mid-packet (segLen == 255, hits `if isEOS && seenHead { break }`)
        var withEOS = Data()
        withEOS.append(Self.makeOggPage(headerType: 0x02, granule: 0, serial: 9, sequence: 0,
                                        segments: [Self.opusHead(channels: 1, preSkip: 312)]))
        withEOS.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 9, sequence: 1,
                                        segments: [Self.opusTags()]))
        withEOS.append(Self.makeRawOggPage(headerType: 0x04, granule: 960, serial: 9, sequence: 2,
                                           lacing: [UInt8(validPkt.count), 255],
                                           payload: validPkt + partial255))
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(withEOS))

        // 3. Continued + EOS empty page leaving previous page's unfinished packet open
        var continuedEmptyEOS = noEOS
        continuedEmptyEOS.append(Self.makeRawOggPage(headerType: 0x05, granule: 960, serial: 9, sequence: 3,
                                                     lacing: [], payload: Data()))
        XCTAssertNil(OggOpusCAFRemuxer.remuxToCAF(continuedEmptyEOS))
    }

    func testMakePlayerAppliesOpusHeadOutputGain() throws {
        let packets = Array(repeating: Data([0xF8, 0xFF, 0xFE]), count: 25)
        let finalGranule: Int64 = 24_000

        // Negative gain: -6.0 dB = -1536 in Q7.8 -> pow(10, -1536 / (20 * 256)) ~= 0.501187
        let negGain: Int16 = -1536
        let negOgg = Self.makeOggOpus(channels: 1, preSkip: 312, outputGain: negGain, packets: packets, finalGranule: finalGranule)
        let expectedNegVolume = Float(pow(10.0, Double(negGain) / (20.0 * 256.0)))
        let negSyncPlayer = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: negOgg, fileTypeHint: "org.xiph.ogg-audio"))
        XCTAssertEqual(negSyncPlayer.volume, expectedNegVolume, accuracy: 1e-4)

        let negPrecomputedPlayer = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(
            data: negOgg,
            fileTypeHint: "org.xiph.ogg-audio",
            remux: OggOpusCAFRemuxer.remux(negOgg)
        ))
        XCTAssertEqual(negPrecomputedPlayer.volume, expectedNegVolume, accuracy: 1e-4)

        // Zero gain: leaves volume at unity (1.0)
        let zeroOgg = Self.makeOggOpus(channels: 1, preSkip: 312, outputGain: 0, packets: packets, finalGranule: finalGranule)
        let zeroPlayer = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: zeroOgg, fileTypeHint: "org.xiph.ogg-audio"))
        XCTAssertEqual(zeroPlayer.volume, 1.0, accuracy: 1e-6)

        // Positive gain: +6.0 dB (+1536) clamps to AVAudioPlayer nominal max 1.0
        let posOgg = Self.makeOggOpus(channels: 1, preSkip: 312, outputGain: 1536, packets: packets, finalGranule: finalGranule)
        let posPlayer = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: posOgg, fileTypeHint: "org.xiph.ogg-audio"))
        XCTAssertEqual(posPlayer.volume, 1.0, accuracy: 1e-6)

        // Extreme negative gain (Int16.min = -128 dB): finite, non-negative, near silence
        let minOgg = Self.makeOggOpus(channels: 1, preSkip: 312, outputGain: Int16.min, packets: packets, finalGranule: finalGranule)
        let minPlayer = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(data: minOgg, fileTypeHint: "org.xiph.ogg-audio"))
        XCTAssertGreaterThanOrEqual(minPlayer.volume, 0.0)
        XCTAssertLessThan(minPlayer.volume, 0.001)
    }

    func testRemuxNormalizesNonzeroInitialGranuleOffset() throws {
        let packet = Data([0xF8, 0xFF, 0xFE]) // 960 samples
        let preSkip: UInt16 = 312

        // 1. Multi-page stream with nonzero initial granule offset (1_000_000) and 200-sample end trim
        let initialOffset: Int64 = 1_000_000
        let page2Packets = Array(repeating: packet, count: 10) // 9,600 samples
        let page3Packets = Array(repeating: packet, count: 40) // 38,400 samples (total 48,000)
        var multiPage = Data()
        multiPage.append(Self.makeOggPage(headerType: 0x02, granule: 0, serial: 11, sequence: 0,
                                          segments: [Self.opusHead(channels: 1, preSkip: preSkip)]))
        multiPage.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 11, sequence: 1,
                                          segments: [Self.opusTags()]))
        multiPage.append(Self.makeOggPage(headerType: 0x00, granule: initialOffset + 9_600, serial: 11, sequence: 2,
                                          segments: page2Packets))
        multiPage.append(Self.makeOggPage(headerType: 0x04, granule: initialOffset + 47_800, serial: 11, sequence: 3,
                                          segments: page3Packets))

        let caf = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(multiPage))
        let pakt = try XCTUnwrap(Self.cafChunk("pakt", in: caf))
        XCTAssertEqual(Self.readInt64BE(pakt, at: 0), 50)
        XCTAssertEqual(Self.readInt64BE(pakt, at: 8), 47_800 - Int64(preSkip))
        XCTAssertEqual(Self.readInt32BE(pakt, at: 16), Int32(preSkip))
        XCTAssertEqual(Self.readInt32BE(pakt, at: 20), 200)
        let player = try XCTUnwrap(OggOpusCAFRemuxer.makePlayer(
            data: multiPage,
            fileTypeHint: "org.xiph.ogg-audio",
            remux: OggOpusCAFRemuxer.remux(multiPage)
        ))
        XCTAssertEqual(player.duration, Double(47_800 - Int64(preSkip)) / 48_000.0, accuracy: 0.02)

        // 2. Early audio page has granule == -1 (unfinished multi-page packet) before first non-EOS granule
        var pkt300 = Data([0xF8])
        pkt300.append(contentsOf: [UInt8](repeating: 0x00, count: 299))
        var spanning = Data()
        spanning.append(Self.makeOggPage(headerType: 0x02, granule: 0, serial: 12, sequence: 0,
                                         segments: [Self.opusHead(channels: 1, preSkip: preSkip)]))
        spanning.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 12, sequence: 1,
                                         segments: [Self.opusTags()]))
        spanning.append(Self.makeRawOggPage(headerType: 0x00, granule: -1, serial: 12, sequence: 2,
                                            lacing: [255], payload: pkt300.prefix(255)))
        spanning.append(Self.makeRawOggPage(headerType: 0x01, granule: initialOffset + 960, serial: 12, sequence: 3,
                                            lacing: [45], payload: Data(pkt300.dropFirst(255))))
        spanning.append(Self.makeOggPage(headerType: 0x04, granule: initialOffset + 1_720, serial: 12, sequence: 4,
                                         segments: [packet]))

        let spanningCAF = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(spanning))
        let spanningPakt = try XCTUnwrap(Self.cafChunk("pakt", in: spanningCAF))
        XCTAssertEqual(Self.readInt64BE(spanningPakt, at: 0), 2)
        XCTAssertEqual(Self.readInt64BE(spanningPakt, at: 8), 1_720 - Int64(preSkip))
        XCTAssertEqual(Self.readInt32BE(spanningPakt, at: 20), 200)

        // 3. Large initial offset near Int64.max does not overflow
        let hugeOffset = Int64.max - 50_000
        var huge = Data()
        huge.append(Self.makeOggPage(headerType: 0x02, granule: 0, serial: 13, sequence: 0,
                                     segments: [Self.opusHead(channels: 1, preSkip: preSkip)]))
        huge.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 13, sequence: 1,
                                     segments: [Self.opusTags()]))
        huge.append(Self.makeOggPage(headerType: 0x00, granule: hugeOffset + 9_600, serial: 13, sequence: 2,
                                     segments: page2Packets))
        huge.append(Self.makeOggPage(headerType: 0x04, granule: hugeOffset + 47_800, serial: 13, sequence: 3,
                                     segments: page3Packets))

        let hugeCAF = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(huge))
        let hugePakt = try XCTUnwrap(Self.cafChunk("pakt", in: hugeCAF))
        XCTAssertEqual(Self.readInt64BE(hugePakt, at: 8), 47_800 - Int64(preSkip))
        XCTAssertEqual(Self.readInt32BE(hugePakt, at: 20), 200)

        // 4. Decreasing EOS granule (< initialGranuleOffset) falls back safely with remainder 0
        var backwards = Data()
        backwards.append(Self.makeOggPage(headerType: 0x02, granule: 0, serial: 14, sequence: 0,
                                          segments: [Self.opusHead(channels: 1, preSkip: preSkip)]))
        backwards.append(Self.makeOggPage(headerType: 0x00, granule: 0, serial: 14, sequence: 1,
                                          segments: [Self.opusTags()]))
        backwards.append(Self.makeOggPage(headerType: 0x00, granule: initialOffset + 9_600, serial: 14, sequence: 2,
                                          segments: page2Packets))
        backwards.append(Self.makeOggPage(headerType: 0x04, granule: 500_000, serial: 14, sequence: 3,
                                          segments: page3Packets))

        let backwardsCAF = try XCTUnwrap(OggOpusCAFRemuxer.remuxToCAF(backwards))
        let backwardsPakt = try XCTUnwrap(Self.cafChunk("pakt", in: backwardsCAF))
        XCTAssertEqual(Self.readInt64BE(backwardsPakt, at: 8), 48_000 - Int64(preSkip))
        XCTAssertEqual(Self.readInt32BE(backwardsPakt, at: 20), 0)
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

        // 5. Drawn twice (a sent file, and a reply's card of it), the clip
        // goes on until both have left the screen.
        let sent = UUID(), card = UUID()
        player.shown(id: "opus", by: sent)
        player.shown(id: "opus", by: card)
        player.shown(id: "opus", by: card)
        player.hidden(id: "opus", by: sent)
        XCTAssertEqual(player.clip?.id, "opus", "the card still shows its controls")
        player.hidden(id: "opus", by: card)
        XCTAssertNil(player.clip)
    }

    @MainActor
    func testChatAudioClipPlayerPrunesOldestProblemsPastCap() async throws {
        let player = ChatAudioClipPlayer(maxProblems: 3)
        defer { player.stop() }

        for id in ["a", "b", "c", "d"] {
            player.toggle(id: id, filename: "\(id).ogg", loadResult: { .unavailable })
            try await waitUntil { player.problems[id] != nil }
        }

        XCTAssertEqual(player.problems.count, 3)
        XCTAssertNil(player.problems["a"])
        XCTAssertEqual(player.problems["b"], .unavailable)
        XCTAssertEqual(player.problems["c"], .unavailable)
        XCTAssertEqual(player.problems["d"], .unavailable)
    }

    @MainActor
    func testChatAudioClipPlayerRefreshesRecencyAndClearsProblem() async throws {
        let player = ChatAudioClipPlayer(maxProblems: 3)
        defer { player.stop() }

        for id in ["a", "b", "c"] {
            player.toggle(id: id, filename: "\(id).ogg", loadResult: { .unavailable })
            try await waitUntil { player.problems[id] != nil }
        }

        // Re-failing "a" refreshes its recency, so "b" becomes the oldest and is evicted by "d".
        player.toggle(id: "a", filename: "a.ogg", loadResult: { .tooLarge })
        try await waitUntil { player.problems["a"] == .tooLarge }

        player.toggle(id: "d", filename: "d.ogg", loadResult: { .unavailable })
        try await waitUntil { player.problems["d"] != nil }

        XCTAssertEqual(player.problems.count, 3)
        XCTAssertNil(player.problems["b"])
        XCTAssertEqual(player.problems["a"], .tooLarge)
        XCTAssertEqual(player.problems["c"], .unavailable)
        XCTAssertEqual(player.problems["d"], .unavailable)

        player.clearProblem(for: "a")
        XCTAssertNil(player.problems["a"])
        XCTAssertEqual(player.problems.count, 2)

        // Successful playback also clears any prior problem for that id.
        let oggOpus = Self.makeOggOpus(channels: 1, preSkip: 312,
                                       packets: Array(repeating: Data([0xF8, 0xFF, 0xFE]), count: 25),
                                       finalGranule: 24_000)
        player.toggle(id: "c", filename: "c.ogg", loadResult: { .loaded(oggOpus) })
        try await waitUntil { player.clip?.id == "c" && (player.clip?.duration ?? 0) > 0 }
        XCTAssertNil(player.problems["c"])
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

    private static func makeOggOpus(channels: UInt8, preSkip: UInt16, outputGain: Int16 = 0, packets: [Data], finalGranule: Int64) -> Data {
        var ogg = Data()
        ogg.append(makeOggPage(headerType: 0x02, granule: 0, serial: 7, sequence: 0,
                               segments: [opusHead(channels: channels, preSkip: preSkip, outputGain: outputGain)]))
        ogg.append(makeOggPage(headerType: 0x00, granule: 0, serial: 7, sequence: 1,
                               segments: [opusTags()]))
        ogg.append(makeOggPage(headerType: 0x04, granule: finalGranule, serial: 7, sequence: 2,
                               segments: packets))
        return ogg
    }

    private static func opusHead(channels: UInt8, preSkip: UInt16, outputGain: Int16 = 0) -> Data {
        var data = Data("OpusHead".utf8)
        data.append(1) // version
        data.append(channels)
        data.append(UInt8(preSkip & 0xFF))
        data.append(UInt8((preSkip >> 8) & 0xFF))
        data.append(contentsOf: [0x80, 0xBB, 0x00, 0x00]) // 48000 Hz LE
        let gainBits = UInt16(bitPattern: outputGain)
        data.append(UInt8(gainBits & 0xFF))
        data.append(UInt8((gainBits >> 8) & 0xFF))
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
