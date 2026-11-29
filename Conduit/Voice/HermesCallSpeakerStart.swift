//
//  HermesCallSpeakerStart.swift
//  Conduit
//
//  "Start on the speaker" in Calls from Hermes (a Reddit tester, 2026-11-29):
//  a call from Hermes starts where a phone call does, on the earpiece
//  (#1171), and this moves an answered one to the loudspeaker once, as a
//  call that answers by itself does (issue 3421). Headphones, a car or a
//  Bluetooth speaker keep it, so CarPlay wins. Kept on this iPhone for
//  every bot: the host and the relay never hear of it. Calls the user
//  starts in Conduit already play on the speaker (`.defaultToSpeaker`),
//  and so does one started from Siri.
//

import Foundation

struct HermesCallSpeakerStart {
    static let key = "hermesCalls.startsOnSpeaker"
    var defaults: UserDefaults = .standard

    /// Off until turned on: a call starts on the earpiece like a phone call.
    var isOn: Bool {
        get { defaults.bool(forKey: Self.key) }
        nonmutating set {
            if newValue {
                defaults.set(true, forKey: Self.key)
            } else {
                defaults.removeObject(forKey: Self.key)
            }
        }
    }
}
