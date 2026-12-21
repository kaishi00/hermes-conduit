//
//  GradiumLiveAvailability.swift
//  Conduit and the Conduit Watch app
//
//  Whether the Hermes host can serve Interpreter (Gradium S2S), and the
//  seam an Interpreter session opens its connection through: the phone's
//  dashboard relay (GradiumLiveClient). The Gradium key is the host's and
//  never reaches Conduit.
//

import Foundation

enum GradiumLiveAvailability: Equatable {
    /// `targetLanguage` is one of Gradium's S2S languages; `voiceID` the
    /// host's configured voice for it.
    case available(targetLanguage: String, voiceID: String?)
    /// Reachable, but the host cannot serve Interpreter (no Gradium key…).
    /// `reason` is the host's own explanation when it gave one.
    case unavailable(reason: String?)
    /// The conduit_push plugin (or its Gradium S2S routes) is not installed.
    case pluginMissing

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    /// What Voice settings and the Interpreter sheet show.
    var userFacingReason: String? {
        switch self {
        case .available:
            return nil
        case .unavailable(let reason):
            if let reason, !reason.isEmpty {
                return AppLocalization.string("Interpreter is not available on this Hermes server: \(reason)")
            }
            return AppLocalization.string("Interpreter is not available on this Hermes server.")
        case .pluginMissing:
            return AppLocalization.string("Install or update the Hermes notifier plugin on your Hermes server.")
        }
    }
}

@MainActor
protocol GradiumLiveConnecting: AnyObject {
    func availability() async throws -> GradiumLiveAvailability
    /// The upgrade request for one relay connection, with a fresh
    /// single-use ticket: call once per WebSocket.
    func socketRequest() async throws -> URLRequest
}
