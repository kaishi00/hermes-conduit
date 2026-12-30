//
//  AudioTapFormat.swift
//  Conduit and the Conduit Watch app
//
//  The format to tap a microphone with. An audio engine can still hold the
//  format of a route that has just gone, and `installTap` at a rate the
//  hardware no longer runs at raises an Objective-C exception Swift can't
//  catch: the app closes.
//

import AVFAudio

enum AudioTapFormat {
    /// The hardware's own format where the node's output rate disagrees
    /// with it, or nil where the node's is fine. Sample rate is what
    /// AVAudioEngine asserts on; channel layout is left to the converter. Hardware with no rate or channels is no format to
    /// tap with either.
    static func correction(nodeOutput: AVAudioFormat, hardware: AVAudioFormat) -> AVAudioFormat? {
        guard nodeOutput.sampleRate > 0, hardware.sampleRate > 0, hardware.channelCount > 0,
              abs(nodeOutput.sampleRate - hardware.sampleRate) >= 0.5 else { return nil }
        return hardware
    }
}
