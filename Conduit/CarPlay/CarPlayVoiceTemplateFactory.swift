//
//  CarPlayVoiceTemplateFactory.swift
//  Conduit
//
//  Builds the CPVoiceControlTemplate that presents the shared Voice
//  conversation on CarPlay, taking turns with the home's tabs. Exactly five states
//  (the template's documented maximum), each with its state icon. Action
//  buttons (iOS 26.4+, at most two): Listen and Browse at Ready/Error, Mute
//  or Unmute (Listen for the classic mode's paused microphone) next to End
//  while the conversation is active. CarPlay draws the buttons' icons
//  without their titles, so each button has a shape of its own. Handlers
//  arrive from the coordinator and converge on the existing shared teardown/listen/mute
//  paths — CarPlay adds no parallel Voice business logic.
//
//  A voice state's action buttons are never changed once the template is
//  on the car's screen. Replacing them in place left the car with buttons
//  the app no longer held, so Mute did nothing (#361). New controls get a
//  new template instead, built to open on the state the car is showing. The same goes
//  for the Error state's title, which names what to fix.
//

import CarPlay
import os
import UIKit

/// Handlers the template's buttons invoke. MainActor-facing; the coordinator
/// bridges them into the shared AppState/controller.
@MainActor
struct CarPlayVoiceActionHandlers {
    /// Start (or restart) a listening turn through the shared controller.
    var startListening: () -> Void
    /// Put the voice screen away and show the home's tabs.
    var showHome: () -> Void
    /// Mute or unmute the microphone of the running conversation.
    var toggleMicrophone: () -> Void
    /// Set, it takes the toggle's place: what the button says, true for Mute and false for Listen. The car can
    /// send a tap again, or late, from a screen whose microphone has changed since, and a toggle would undo it.
    var setMicrophoneMuted: ((Bool) -> Void)?
    /// End the conversation through the authoritative Close teardown.
    var endConversation: () -> Void
    /// Stop Hermes' spoken reply and listen (Stop).
    var stopReply: () -> Void

    init(
        startListening: @escaping () -> Void,
        showHome: @escaping () -> Void = {},
        toggleMicrophone: @escaping () -> Void = {},
        setMicrophoneMuted: ((Bool) -> Void)? = nil,
        endConversation: @escaping () -> Void,
        stopReply: @escaping () -> Void = {}
    ) {
        self.startListening = startListening
        self.showHome = showHome
        self.toggleMicrophone = toggleMicrophone
        self.setMicrophoneMuted = setMicrophoneMuted
        self.endConversation = endConversation
        self.stopReply = stopReply
    }
}

/// What the buttons depend on besides the state: the Voice mode and the
/// microphone. A state's action buttons are fixed once on the car, so the
/// coordinator installs a new template when this changes (#361).
struct CarPlayVoiceControls: Equatable {
    /// The classic voice mode, as opposed to a live call.
    var isClassic: Bool
    var isMicrophoneMuted: Bool
    /// What the Error state names as the thing to fix; nil shows the
    /// generic Error title. A state's title is as fixed as its buttons, so
    /// a new issue also needs a new template.
    var errorIssue: VoiceSetupIssue? = nil
    /// The chat Listen talks in, which the Ready title names; nil when
    /// Listen starts a new one. Fixed like the other titles, so a different
    /// chat also needs a new template.
    var chatTitle: String? = nil
    /// Hermes' spoken reply can be stopped with one tap (Stop): classic
    /// Voice, Gemini Live and Grok Live. GPT-Live stops when the driver
    /// speaks.
    var canStopReply = true
    /// The picture of the agent Voice talks to, drawn in each state's icon
    /// (`CarPlayVoiceArtwork`); nil shows the orb. Icons are as fixed as
    /// titles, so another agent's picture also needs a new template.
    var picture: CarPlayVoicePicture? = nil
    /// Set for a guest's call with a shared bot (CarPlayGuestCoordinator).
    var guest: CarPlayGuestTexts? = nil

    static let initial = CarPlayVoiceControls(isClassic: true, isMicrophoneMuted: false)
}

/// An agent's picture file, named by where it is and when it last
/// changed, so a picture replaced under the same name is drawn again.
struct CarPlayVoicePicture: Hashable {
    let url: URL
    let modified: Date?

    /// The picture at `url`, or nil without a file there.
    static func at(_ url: URL?) -> CarPlayVoicePicture? {
        guard let url, url.isFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return CarPlayVoicePicture(url: url, modified: attributes[.modificationDate] as? Date)
    }
}

enum CarPlayVoiceButton: Equatable {
    case listen
    /// Puts the voice screen away, back to the home's tabs.
    case home
    case mute
    case unmute
    /// Reopens the classic mode's paused microphone.
    case resume
    /// Stops Hermes' spoken reply and listens.
    case stop
    case end

    /// The buttons for one state, in display order.
    static func buttons(for state: CarPlayVoiceState, controls: CarPlayVoiceControls) -> [CarPlayVoiceButton] {
        switch state {
        case .ready, .error:
            // New voice chat is on the home's Talk and Chats tabs.
            return [.listen, .home]
        case .responding where !controls.isMicrophoneMuted && controls.canStopReply:
            // The microphone is closed while Hermes speaks in the car, so
            // the useful button is the one that stops it.
            return [.stop, .end]
        // A guest's call has no microphone open while the bot works, and
        // nothing to stop until its turn runs.
        case .processing where controls.guest != nil:
            return controls.guest?.canStop == true ? [.stop, .end] : [.end]
        case .listening, .processing, .responding:
            guard controls.isMicrophoneMuted else { return [.mute, .end] }
            // The classic microphone also pauses itself after a long
            // silence, so a paused one offers Listen rather than an Unmute
            // the driver never asked for.
            return [controls.isClassic ? .resume : .unmute, .end]
        }
    }

    var title: String {
        switch self {
        case .listen: return AppLocalization.string("Listen")
        case .home: return AppLocalization.string("Browse", table: .watchCarPlay)
        case .mute: return AppLocalization.string("Mute")
        case .unmute: return AppLocalization.string("Unmute")
        case .resume: return AppLocalization.string("Listen")
        case .stop: return AppLocalization.string("Stop")
        case .end: return AppLocalization.string("End")
        }
    }

    /// What the button does, since CarPlay draws no title beside it: a
    /// mic that was the microphone's state looked like Listen, so Mute is
    /// the struck-through mic it turns the microphone into, and End the
    /// hang-up every call screen has.
    var symbol: String {
        switch self {
        case .listen: return "mic.fill"
        case .home: return "house.fill"
        case .mute: return "mic.slash.fill"
        case .unmute: return "mic.fill"
        case .resume: return "mic.fill"
        case .stop: return "stop.fill"
        case .end: return "phone.down.fill"
        }
    }
}

/// Runs a CarPlay template handler on the main thread. CarPlay can call
/// handlers from its connection's queue rather than the main thread: the
/// voice template's End came on a 512 KB dispatch worker on iOS 26, where
/// ending the call ran SwiftUI's update off the main thread and overflowed
/// that stack (eight crash reports, builds 223 to 246). Every template
/// handler, voice and browse, goes through here. On the main thread with
/// nothing queued it runs at once, so a tap acts in the same turn it always
/// did; otherwise it waits its turn on the main queue, so taps keep the
/// order they came in (a main-thread Listen never overtakes a queued End).
enum CarPlayMainThread {
    private static let queued = OSAllocatedUnfairLock(initialState: 0)

    nonisolated static func run(_ action: @escaping @MainActor () -> Void) {
        // Counting and queueing are one step under the lock, so a tap that
        // has entered here is ordered before any that check after it.
        let runsNow = queued.withLockUnchecked { count -> Bool in
            if Thread.isMainThread, count == 0 { return true }
            count += 1
            DispatchQueue.main.async {
                queued.withLock { $0 -= 1 }
                action()
            }
            return false
        }
        if runsNow { MainActor.assumeIsolated { action() } }
    }
}

@MainActor
enum CarPlayVoiceTemplateFactory {
    static func makeVoiceControlState(
        for state: CarPlayVoiceState,
        controls: CarPlayVoiceControls = .initial,
        scale: CGFloat = CarPlayVoiceArtwork.defaultScale,
        handlers: CarPlayVoiceActionHandlers
    ) -> CPVoiceControlState {
        let voiceControlState = CPVoiceControlState(
            identifier: state.identifier,
            titleVariants: state.titleVariants(controls: controls),
            image: CarPlayVoiceArtwork.image(for: state, scale: scale, picture: controls.picture),
            repeats: CarPlayVoiceArtwork.isAnimated(state)
        )
        if #available(iOS 26.4, *) {
            voiceControlState.actionButtons = actionButtons(for: state, controls: controls, handlers: handlers)
        }
        return voiceControlState
    }

    /// The template, opening on `initialState`: the template presents its
    /// first state, so that state goes first and a replacement template
    /// shows the conversation where it is instead of flashing Ready.
    static func makeTemplate(
        controls: CarPlayVoiceControls = .initial,
        presenting initialState: CarPlayVoiceState = .ready,
        scale: CGFloat = CarPlayVoiceArtwork.defaultScale,
        handlers: CarPlayVoiceActionHandlers
    ) -> CPVoiceControlTemplate {
        let ordered = [initialState] + CarPlayVoiceState.allCases.filter { $0 != initialState }
        let states = ordered.map {
            makeVoiceControlState(for: $0, controls: controls, scale: scale, handlers: handlers)
        }
        return CPVoiceControlTemplate(voiceControlStates: states)
    }

    private static func actionButtons(
        for state: CarPlayVoiceState,
        controls: CarPlayVoiceControls,
        handlers: CarPlayVoiceActionHandlers
    ) -> [CPButton] {
        CarPlayVoiceButton.buttons(for: state, controls: controls).map { button in
            makeButton(title: button.title, symbol: button.symbol) { _ in tapped(button, handlers: handlers) }
        }
    }

    /// What a tap on `button` does.
    static func tapped(_ button: CarPlayVoiceButton, handlers: CarPlayVoiceActionHandlers) {
        switch button {
        case .listen: handlers.startListening()
        case .home: handlers.showHome()
        case .mute, .unmute, .resume:
            if let set = handlers.setMicrophoneMuted { set(button == .mute) } else { handlers.toggleMicrophone() }
        case .stop: handlers.stopReply()
        case .end: handlers.endConversation()
        }
    }

    private static func makeButton(
        title: String,
        symbol: String,
        handler: @escaping (CPButton) -> Void
    ) -> CPButton {
        let button = CPButton(
            image: UIImage(systemName: symbol) ?? UIImage(systemName: "circle.fill") ?? UIImage(),
            handler: { button in CarPlayMainThread.run { handler(button) } }
        )
        button.title = title
        return button
    }
}
