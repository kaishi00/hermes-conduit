//
//  DashboardStreamTests.swift
//  Conduit
//
//  Dashboard videos and sounds play as they arrive (DashboardStream.swift):
//  the probe's reading of a range answer, the ranges asked for, the type
//  AVFoundation is told, and which files stream at all.
//

import AVFoundation
import XCTest
@testable import Conduit

final class DashboardStreamTests: XCTestCase {
    func testARangeAnswerGivesTheWholeFilesSize() {
        XCTAssertEqual(DashboardStreamProbe.length(status: 206, contentRange: "bytes 0-1/52428800"), 52_428_800)
        XCTAssertEqual(DashboardStreamProbe.length(status: 206, contentRange: " bytes 0-1/7 "), 7)
    }

    func testAWholeAnswerOrAnUnknownSizeDoesNotStream() {
        XCTAssertNil(DashboardStreamProbe.length(status: 200, contentRange: nil))
        XCTAssertNil(DashboardStreamProbe.length(status: 200, contentRange: "bytes 0-1/10"))
        XCTAssertNil(DashboardStreamProbe.length(status: 206, contentRange: "bytes 0-1/*"))
        XCTAssertNil(DashboardStreamProbe.length(status: 206, contentRange: nil))
        XCTAssertNil(DashboardStreamProbe.length(status: 206, contentRange: "bytes 0-1/0"))
    }

    func testARangeStopsAtTheFilesEnd() {
        XCTAssertEqual(DashboardStreamProbe.range(offset: 0, count: 2, length: 100), "bytes=0-1")
        XCTAssertEqual(DashboardStreamProbe.range(offset: 90, count: 64, length: 100), "bytes=90-99")
        XCTAssertNil(DashboardStreamProbe.range(offset: 100, count: 1, length: 100))
        XCTAssertNil(DashboardStreamProbe.range(offset: 5, count: 0, length: 100))
        XCTAssertNil(DashboardStreamProbe.range(offset: -1, count: 1, length: 100))
    }

    func testThePlayerIsToldTheFilesType() {
        XCTAssertEqual(DashboardStreamProbe.contentType(mimeType: "video/quicktime", filename: "x"), "com.apple.quicktime-movie")
        // a route that names no media type: the file's extension
        XCTAssertEqual(DashboardStreamProbe.contentType(mimeType: "application/octet-stream", filename: "take.m4a"), "com.apple.m4a-audio")
        XCTAssertEqual(DashboardStreamProbe.contentType(mimeType: nil, filename: "clip"), "public.mpeg-4")
    }

    func testOnlyWhatThePlayerOpensStreams() {
        XCTAssertTrue(DashboardStreamLoader.playsOnPhone("/home/me/out/clip.MP4"))
        XCTAssertTrue(DashboardStreamLoader.playsOnPhone("song.mp3?x=1"))
        XCTAssertFalse(DashboardStreamLoader.playsOnPhone("take.webm"))
        XCTAssertFalse(DashboardStreamLoader.playsOnPhone("song.flac"))
        XCTAssertFalse(DashboardStreamLoader.playsOnPhone("notes.md"))
    }

    func testTheAssetUsesConduitsOwnSchemeSoEveryAskIsSigned() {
        let loader = DashboardStreamLoader(sign: { _ in URLRequest(url: URL(string: "https://example.invalid/a")!) },
                                           session: .shared,
                                           probe: DashboardStreamProbe(length: 10, mimeType: "video/mp4"),
                                           filename: "clip.mp4")
        let asset = loader.asset(filename: "clip.mp4")
        XCTAssertEqual(asset.url.scheme, DashboardStreamLoader.scheme)
        XCTAssertEqual(asset.url.lastPathComponent, "clip.mp4")
        XCTAssertTrue(asset.resourceLoader.delegate === loader)
    }

    /// A streamed video turns with the phone while it's up and gives the
    /// hold back once; a sound keeps the app in portrait (issue 4641).
    @MainActor
    func testAStreamedVideoHoldsTheTurningOnceAndASoundNever() {
        let before = InterfaceOrientationGate.landscapeHolders
        // by the file's own name: a title may have lost its extension
        let video = StreamedMediaController(asset: AVURLAsset(url: URL(fileURLWithPath: "/tmp/x/clip.mp4")), title: "Clip", download: nil)
        video.beginTurning()
        video.beginTurning()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before + 1, "One hold, however often it appears")
        video.endTurning()
        video.endTurning()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before)
        let sound = StreamedMediaController(asset: AVURLAsset(url: URL(fileURLWithPath: "/tmp/x/song.mp3")), title: "Recording", download: nil)
        sound.beginTurning()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before, "A sound stays in portrait")
        sound.endTurning()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before)
    }
}
