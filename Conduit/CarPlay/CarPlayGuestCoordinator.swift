//
//  CarPlayGuestCoordinator.swift
//  Conduit
//
//  A guest's shared bots on CarPlay: the list to pick one from, and the
//  voice screen of the Classic call with it (Guest access, stage 7).
//
//  It knows only the guest side (GuestApp, GuestChatModel,
//  GuestClassicCall), never a dashboard, a profile or the owner's voice.
//  Nothing is sent and no microphone opens until the driver picks a bot.
//  The car's screen shows names and states, never words or chat titles.
//  Live isn't offered: its consent is asked before every call, which a
//  driver can't give. An approval or a question waits for the phone.
//

import CarPlay
import Combine
import Foundation
import OSLog
import UIKit

private let carPlayGuestLogger = Logger(subsystem: "com.milim.relay", category: "CarPlayGuest")

@MainActor
final class CarPlayGuestCoordinator {
    enum Surface: Equatable { case hidden, list, voice }

    private let app: GuestApp
    private let makeCall: @MainActor () -> GuestClassicCall
    private let readout: @MainActor (String) async -> Void
    private let stopReadout: @MainActor () -> Void
    /// Test seams, as on CarPlayVoiceCoordinator.
    var stateActivator: @MainActor (CPVoiceControlTemplate, CarPlayVoiceState) -> Void = {
        $0.activateVoiceControlState(withIdentifier: $1.identifier)
    }
    var earconPlayer: @MainActor (CarPlayEarcon) -> Void
    var resumeAfterInterruptionDelay: Duration = .milliseconds(800)

    /// Goes back to the driver's own Hermes; nil on a device that has none.
    var showOwnHome: (@MainActor () -> Void)?
    /// A call ended or the screen went: a route change that waited can go on.
    var onIdle: (@MainActor () -> Void)?

    private(set) weak var interfacing: (any CarPlayInterfacing)?
    private(set) var surface: Surface = .hidden
    /// Rotated when the car connects, disconnects or gives the screen to the
    /// owner's side: a tap or completion from before does nothing.
    private(set) var generation: UInt64 = 0
    /// Rotated by every start and end, so a late resume leaves a newer call alone.
    private var attempt: UInt64 = 0

    private(set) var picked: SharedBotListing?
    private(set) var model: GuestChatModel?
    private(set) var call: GuestClassicCall?
    private var watching: Set<AnyCancellable> = []
    private var listWatching: AnyCancellable?
    private var chatWatching: AnyCancellable?
    private var isRenderScheduled = false
    /// The call has listened once: opening the microphone for the next turn isn't "Thinking" again.
    private var hasListened = false
    /// Another app (Siri, a phone call) has the sound now.
    private var interrupted = false
    /// The call stopped for it: it listens again once iOS says so, and otherwise waits for Listen.
    private var isHeld = false
    /// iOS said not to go on while the bot still worked: its answer stops the call for good.
    private var isDeclined = false
    private var resuming: Task<Void, Never>?
    /// Mute tapped while the microphone was still opening.
    private var mutesOnceListening = false
    private var announced: String?
    private var announcement: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?

    private(set) var list: CPListTemplate?
    private var shownRows: [CarPlayGuestRow]?
    private(set) var template: CPVoiceControlTemplate?
    private var templateControls: CarPlayVoiceControls?
    /// The voice screen on the car while its replacement is on the way.
    private var replaced: (template: CPVoiceControlTemplate, controls: CarPlayVoiceControls?)?
    private(set) var isTemplatePresented = false
    private(set) var shownState: CarPlayVoiceState = .processing
    /// The call to start once the voice screen is on the car: CarPlay lets a
    /// voice app record only alongside it.
    private var startsWhenPresented = false

    init(app: GuestApp? = nil,
         makeCall: @escaping @MainActor () -> GuestClassicCall = { GuestClassicCall() },
         readout: (@MainActor (String) async -> Void)? = nil,
         stopReadout: (@MainActor () -> Void)? = nil,
         earconPlayer: (@MainActor (CarPlayEarcon) -> Void)? = nil) {
        self.app = app ?? .shared
        self.makeCall = makeCall
        let voice = GuestReadout()
        self.readout = readout ?? { _ = try? await voice.say($0) }
        self.stopReadout = stopReadout ?? { voice.stop() }
        let sounds = CarPlayEarconPlayer()
        self.earconPlayer = earconPlayer ?? { if CarPlayPreferences.shared.playsSounds { sounds.play($0) } }
    }

    /// A call is starting, on, or about to go on after an interruption, so the screen isn't taken from under it.
    var isInCall: Bool { isCallOn || (isHeld && interrupted) }

    private var isCallOn: Bool {
        guard let call else { return false }
        switch call.phase {
        case .ready, .failed: return startsWhenPresented
        case .connecting, .listening, .muted, .waiting, .speaking: return true
        }
    }

    // MARK: - Surface

    /// Puts the list of shared bots on the car.
    func show(on interfacing: any CarPlayInterfacing) {
        generation &+= 1
        self.interfacing = interfacing
        CarPlayBrowseTemplateFactory.carStyle = interfacing.carUserInterfaceStyle
        readGuests()
        observeInterruptions()
        // `objectWillChange` comes before the change.
        listWatching = app.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.guestsChanged() }
        }
        showList()
    }

    /// The owner's side takes the screen, or the car is gone: the call ends.
    /// Its chat can go on later in the same drive, never in the next one.
    func hide(endsDrive: Bool = false) {
        if endsDrive {
            picked = nil
            model = nil
        }
        guard surface != .hidden else { return }
        generation &+= 1
        surface = .hidden
        endCall()
        chatWatching = nil
        interfacing = nil
        listWatching = nil
        list = nil
        shownRows = nil
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
    }

    /// CarPlay took the voice screen off its stack, as opposed to showing Maps over it.
    func templateDidDisappear(_ disappeared: CPTemplate) {
        guard surface == .voice, isTemplatePresented, let template, disappeared === template,
              !(interfacing?.templates.contains { $0 === template } ?? false) else { return }
        showList()
    }

    /// The car can launch Conduit before the phone was unlocked, or with no phone screen to start the sessions.
    private func readGuests() { Self.read(app) }

    /// Starts the sessions, and asks each owner what they share now: with no
    /// phone screen up nothing else does. What changed reaches the list through `app`.
    static func read(_ app: GuestApp) {
        if app.store.unreadable { app.store.reload() }
        app.refresh()
        for session in app.sessions.values { Task { await session.refreshBots() } }
    }

    // MARK: - List

    /// Every bot shared with this device, each by its owner, bot and sharing.
    static func shared(in app: GuestApp) -> [SharedBotListing] {
        app.joined.flatMap { access -> [SharedBotListing] in
            guard app.session(ownerInbox: access.ownerInbox)?.isLive == true else { return [] }
            return access.bots.filter(\.isUsable).map {
                SharedBotListing(guest: ShareDraftGuest(owner: access.ownerInbox, bot: $0.id, share: access.botShares?[$0.id]),
                                 ownerName: access.ownerName, botName: $0.name)
            }
        }
    }

    private var rows: [CarPlayGuestRow] {
        CarPlayGuestRow.rows(bots: Self.shared(in: app), continuing: canGoOn ? picked : nil,
                             hasOwnHome: showOwnHome != nil, limit: CarPlayBrowse.drivingItemCap)
    }

    /// The last call's chat can take another turn.
    private var canGoOn: Bool {
        guard let model, let picked, Self.shared(in: app).contains(where: { $0.guest == picked.guest }) else { return false }
        return model.session.isLive && !model.closed && !model.sharingEnded && !model.sending && model.runningTurn == nil
    }

    private func showList() {
        endCall()
        surface = .list
        let list = CPListTemplate(title: GuestCarPlayWords.sharedWithYou, sections: [])
        self.list = list
        shownRows = nil
        refreshList()
        // An answer still on its way when the call ended: Continue comes once it's in.
        chatWatching = model?.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshList() }
        }
        interfacing?.setRootTemplate(list, animated: false, completion: nil)
        onIdle?()
    }

    private func refreshList() {
        guard surface == .list, let list else { return }
        let rows = rows
        guard rows != shownRows else { return }
        shownRows = rows
        list.updateSections(CarPlayBrowseTemplateFactory.guestSections(rows: rows) { [weak self, weak list, generation] row in
            // Only the list on the car now: an older one's Continue meant another chat.
            guard let self, let list, self.list === list, self.generation == generation, self.surface == .list else { return }
            self.tapped(row)
        })
    }

    func tapped(_ row: CarPlayGuestRow) {
        switch row {
        case .bot(let bot): start(bot, goesOn: false)
        case .goOn(let bot): start(bot, goesOn: true)
        case .ownHome: showOwnHome?()
        case .nothing: break
        }
    }

    private func guestsChanged() {
        // The call ends itself when its sharing does; its error stays up until the driver moves on.
        refreshList()
    }

    // MARK: - Call

    /// A bot picked in the list. Always the exact sharing on its row: one taken back since starts nothing.
    private func start(_ bot: SharedBotListing, goesOn: Bool) {
        guard interfacing != nil else { return }
        // Continue is that one chat's: never a new one in its place.
        if goesOn, !canGoOn || picked?.guest != bot.guest { return refreshList() }
        if !goesOn {
            guard let chat = app.callChat(bot.guest) else {
                readGuests()
                return refreshList()
            }
            model = chat
        }
        picked = bot
        prepareCall()
        chatWatching = nil
        surface = .voice
        shownState = .processing
        startsWhenPresented = true
        installVoice()
    }

    private func prepareCall() {
        endCall()
        attempt &+= 1
        hasListened = false
        mutesOnceListening = false
        announced = nil
        let call = makeCall()
        call.isSoundTaken = { [weak self] in self?.interrupted ?? false }
        self.call = call
        call.objectWillChange.sink { [weak self] _ in self?.scheduleRender() }.store(in: &watching)
        model?.objectWillChange.sink { [weak self] _ in self?.scheduleRender() }.store(in: &watching)
    }

    private func endCall() {
        attempt &+= 1
        watching = []
        startsWhenPresented = false
        silence()
        call?.end()
        call = nil
        template = nil
        templateControls = nil
        replaced = nil
        isTemplatePresented = false
        interrupted = false
        isHeld = false
        isDeclined = false
    }

    /// Listen, after an error or an interruption. The driver's own tap also works while the
    /// interruption still counts as on: iOS doesn't promise to say when one is over.
    func listen() {
        guard surface == .voice, !isCallOn, let picked else { return }
        // An answer still on its way belongs to the chat it was asked in.
        if !canGoOn {
            guard let chat = app.callChat(picked.guest) else { return showList() }
            model = chat
        }
        guard let model, let template, isTemplatePresented else { return start(picked, goesOn: canGoOn) }
        let controls = templateControls
        prepareCall()
        self.template = template
        templateControls = controls
        isTemplatePresented = true
        begin(model)
    }

    private func begin(_ model: GuestChatModel) {
        call?.start(model, asksPermission: false)
        scheduleRender()
    }

    func toggleMicrophone() {
        guard let call, let model else { return }
        switch call.phase {
        // The car refused the screen that shows it muted: Mute on the old one asks for that screen again.
        case .muted where templateControls?.isMicrophoneMuted == false: installVoice()
        case .muted: call.resume(model)
        case .connecting: mutesOnceListening = true
        default: call.mute()
        }
    }

    /// Stops the reply being read, or the turn still running; the car listens next.
    func stopReply() {
        guard let call, let model else { return }
        if call.phase == .speaking {
            call.resume(model)
        } else if model.runningTurn != nil {
            silence()
            Task { await model.stop() }
        }
    }

    func end() {
        guard surface == .voice else { return }
        showList()
    }

    // MARK: - What the car shows

    /// Everything the call and its chat publish is read a turn later, once it has landed.
    private func scheduleRender() {
        guard !isRenderScheduled else { return }
        isRenderScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isRenderScheduled = false
            self.render()
        }
    }

    private func render() {
        guard surface == .voice, let call, !startsWhenPresented else { return }
        // While another app has the sound, no microphone opens and nothing is read over it.
        // The microphone can say so before the notice does.
        if !isHeld, call.phase == .failed, call.reason == "interrupted" { interrupted = true }
        if interrupted, !isHeld { holdIfNeeded(call) }
        if isHeld { return activate(.ready) }
        if mutesOnceListening, call.phase == .listening {
            mutesOnceListening = false
            call.mute()
        }
        switch call.phase {
        case .ready:
            // Hung up by asking to.
            return showList()
        case .failed:
            if announced != "no_permission" { silence() }
            activate(.error)
            if call.reason == "no_permission" { say(Self.errorWords(call.reason), once: "no_permission") }
        case .connecting:
            if !hasListened { activate(.processing) }
        case .listening, .muted:
            hasListened = true
            activate(.listening)
        case .waiting:
            activate(.processing)
            sayPromptWaits()
        case .speaking:
            activate(.responding)
        }
        if call.phase != .waiting, call.phase != .failed { silence() }
        if call.phase == .failed { onIdle?() }
    }

    /// An approval or a question is for the phone, by hand: the car only says that it waits.
    private func sayPromptWaits() {
        guard !interrupted, let prompt = model?.waitingPrompt, let picked else { return }
        say(Self.promptWords(bot: picked.botName), once: prompt.id)
    }

    private func say(_ words: String, once key: String) {
        guard announced != key else { return }
        announced = key
        announcement?.cancel()
        announcement = Task { [readout] in await readout(words) }
    }

    private func silence() {
        guard announcement != nil else { return }
        announcement?.cancel()
        announcement = nil
        stopReadout()
    }

    static func promptWords(bot: String) -> String {
        String(format: AppLocalization.string("%@ needs your answer. When you're parked, open the chat in Conduit on your iPhone.", table: .watchCarPlay), bot)
    }

    /// Why the call stopped, as the phone says it; what needs the phone waits until the car is parked.
    static func errorWords(_ reason: String?) -> String {
        guard reason == "no_permission" else { return GuestClassicCall.overText(reason) }
        return AppLocalization.string("When you're parked, allow the microphone and speech recognition for Conduit on your iPhone.", table: .watchCarPlay)
    }

    private var controls: CarPlayVoiceControls {
        var controls = CarPlayVoiceControls(isClassic: true, isMicrophoneMuted: call?.phase == .muted)
        controls.chatTitle = picked?.botName
        controls.guest = CarPlayGuestTexts(
            error: shownState == .error ? call.map { Self.errorWords($0.reason) } : nil,
            processing: model?.waitingPrompt == nil ? nil : picked.map { Self.promptWords(bot: $0.botName) },
            canStop: call?.phase == .waiting && model?.runningTurn != nil)
        return controls
    }

    private func activate(_ state: CarPlayVoiceState) {
        let previous = shownState
        shownState = state
        if previous != state, let earcon = CarPlayEarcon.forTransition(from: previous, to: state) { earconPlayer(earcon) }
        // Buttons and titles are fixed once on the car: other ones need a new template (CarPlayVoiceTemplateFactory).
        guard controls == templateControls else { return installVoice() }
        guard isTemplatePresented, previous != state, let template else { return }
        stateActivator(template, state)
    }

    private func installVoice() {
        guard let interfacing else { return }
        let controls = controls
        let opening = shownState
        if isTemplatePresented, let template { replaced = (template, templateControls) }
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            controls: controls, presenting: opening, scale: interfacing.carDisplayScale, handlers: handlers())
        self.template = template
        templateControls = controls
        isTemplatePresented = false
        interfacing.setRootTemplate(template, animated: false) { [weak self] success, error in
            Task { @MainActor [weak self] in
                self?.voicePresented(template, opening: opening, success: success && error == nil)
            }
        }
    }

    private func voicePresented(_ template: CPVoiceControlTemplate, opening: CarPlayVoiceState, success: Bool) {
        guard surface == .voice, self.template === template else {
            carPlayGuestLogger.notice("stale guest voice screen presentation ignored")
            return
        }
        guard success else {
            carPlayGuestLogger.error("guest voice screen presentation failed")
            // The call goes on with the screen it had. Without one there's no microphone.
            guard !startsWhenPresented, let previous = replaced else { return showList() }
            replaced = nil
            self.template = previous.template
            templateControls = previous.controls
            isTemplatePresented = true
            interfacing?.setRootTemplate(previous.template, animated: false, completion: nil)
            return stateActivator(previous.template, shownState)
        }
        replaced = nil
        isTemplatePresented = true
        if shownState != opening { stateActivator(template, shownState) }
        guard startsWhenPresented, let model else { return }
        startsWhenPresented = false
        // Another app took the sound since the tap: the call starts once it's back.
        guard !interrupted else {
            isHeld = true
            if isDeclined { stopWaiting() }
            return render()
        }
        begin(model)
    }

    /// Fenced like the owner's: a tap queued across a reconnect or a newer screen does nothing.
    func handlers() -> CarPlayVoiceActionHandlers {
        let generation = generation
        func fenced(_ action: @escaping (CarPlayGuestCoordinator) -> Void) -> () -> Void {
            { [weak self] in
                guard let self, self.generation == generation, self.surface == .voice else { return }
                action(self)
            }
        }
        return CarPlayVoiceActionHandlers(
            startListening: fenced { $0.listen() }, showHome: fenced { $0.end() },
            toggleMicrophone: fenced { $0.toggleMicrophone() }, endConversation: fenced { $0.end() },
            stopReply: fenced { $0.stopReply() })
    }

    // MARK: - Interruptions

    private func observeInterruptions() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: .audioSessionInterruption, object: nil, queue: .main
        ) { [weak self] notification in
            let what = AudioSessionInterruption(notification)
            MainActor.assumeIsolated {
                switch what {
                case .began: self?.audioInterrupted()
                case .ended(let shouldResume): self?.audioGivenBack(shouldResume: shouldResume)
                case nil: break
                }
            }
        }
    }

    func audioInterrupted() {
        // Another one before the last one's resume: that waits for this one's end.
        resuming?.cancel()
        // One that failed before this isn't the interruption's to bring back, nor one Mute holds.
        guard surface == .voice, isCallOn, let call, call.phase != .muted else { return }
        interrupted = true
        silence()
        holdIfNeeded(call)
        scheduleRender()
    }

    /// Stops a call that would listen or speak now. One waiting for its answer goes on
    /// waiting, and stops here if the answer comes before the sound is back: it's in the chat.
    private func holdIfNeeded(_ call: GuestClassicCall) {
        guard !startsWhenPresented else { return }
        switch call.phase {
        case .connecting, .listening, .speaking:
            isHeld = true
            call.end()
        case .failed where call.reason == "interrupted":
            isHeld = true
        default: return
        }
        if isDeclined { stopWaiting() }
    }

    /// The call it stopped stays stopped until Listen, also after a later interruption.
    private func stopWaiting() {
        interrupted = false
        isDeclined = false
        onIdle?()
    }

    /// Siri or a phone call is over: the call it cut off listens again, unless the driver moved on.
    func audioGivenBack(shouldResume: Bool = true) {
        guard interrupted, surface == .voice else { return }
        guard isHeld else {
            // Still waiting for its answer.
            if shouldResume { interrupted = false }
            isDeclined = !shouldResume
            return scheduleRender()
        }
        guard shouldResume else { return stopWaiting() }
        let attempt = attempt
        let delay = resumeAfterInterruptionDelay
        resuming?.cancel()
        resuming = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.attempt == attempt, self.interrupted, self.isHeld, self.surface == .voice else { return }
            self.listen()
        }
    }
}

/// One row of the car's list of shared bots.
enum CarPlayGuestRow: Equatable {
    /// Goes on in the last call's chat.
    case goOn(SharedBotListing)
    case bot(SharedBotListing)
    case nothing
    /// Back to the driver's own Hermes.
    case ownHome

    /// The rows, within what CarPlay shows of a list while driving.
    static func rows(bots: [SharedBotListing], continuing: SharedBotListing?, hasOwnHome: Bool, limit: Int) -> [CarPlayGuestRow] {
        let last: [CarPlayGuestRow] = hasOwnHome ? [.ownHome] : []
        let first: [CarPlayGuestRow] = continuing.map { [.goOn($0)] } ?? []
        guard !bots.isEmpty else { return [.nothing] + last }
        return first + bots.prefix(max(1, limit - first.count - last.count)).map { .bot($0) } + last
    }
}

/// What a guest call's screen says instead of the owner's titles.
struct CarPlayGuestTexts: Equatable {
    var error: String?
    /// While the bot works: that it waits for an answer on the phone.
    var processing: String?
    /// A turn is running that Stop can stop.
    var canStop = false
}

/// Decides whose side the car shows: the driver's own Hermes when this
/// device has one, else the bots shared with it. The owner's side is
/// CarPlayVoiceCoordinator, unchanged by this.
@MainActor
final class CarPlaySceneRouter {
    static let shared = CarPlaySceneRouter()

    let owner: CarPlayVoiceCoordinator
    let guest: CarPlayGuestCoordinator
    private let app: GuestApp
    private let appState: @MainActor () -> AppState
    private weak var interfacing: (any CarPlayInterfacing)?
    private(set) var route: GuestRootRoute?
    /// A car shows Conduit, whichever side.
    var isConnected: Bool { route != nil }
    private var watching: Set<AnyCancellable> = []

    init(owner: CarPlayVoiceCoordinator? = nil, guest: CarPlayGuestCoordinator? = nil, app: GuestApp? = nil,
         appState: @escaping @MainActor () -> AppState = { AppStateRuntimeRegistry.shared.appState }) {
        self.owner = owner ?? .shared
        self.app = app ?? .shared
        self.guest = guest ?? CarPlayGuestCoordinator(app: app)
        self.appState = appState
    }

    /// The phone's sign-in screen over the guest app (`wantsOwnLogin`) doesn't take the bots off the car.
    private var wanted: GuestRootRoute {
        .choose(hasDashboard: !appState().savedDashboardRegistry.dashboards.isEmpty,
                hasGuestAccess: !app.joined.isEmpty, wantsOwnLogin: false)
    }

    func connect(_ interfacing: any CarPlayInterfacing) {
        disconnect()
        self.interfacing = interfacing
        // Before anything is shown: a car can launch Conduit with no phone screen to start the guest's sessions.
        CarPlayGuestCoordinator.read(app)
        guest.onIdle = { [weak self] in Task { @MainActor [weak self] in self?.follow() } }
        owner.showSharedBots = { [weak self] in self?.showSharedBots() }
        owner.hasSharedBots = { [app] in !CarPlayGuestCoordinator.shared(in: app).isEmpty }
        owner.takesScreen = { [weak self] in self?.guest.hide() }
        owner.isScreenShared = { [weak self] in self.map { $0.guest.surface != .hidden } ?? false }
        present(wanted, establishes: true)
        app.objectWillChange.map { _ in () }
            .merge(with: appState().$savedDashboardRegistry.map { _ in () }.dropFirst())
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.follow() } }
            .store(in: &watching)
        // Connected before the phone's first unlock: the guest records can be read from then on.
        NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.readAgain() } }
            .store(in: &watching)
    }

    func disconnect() {
        watching = []
        guest.onIdle = nil
        guest.hide(endsDrive: true)
        if route != nil, route != .guestApp { owner.handleDisconnect() }
        route = nil
        interfacing = nil
    }

    func sceneWillEnterForeground() {
        readAgain()
        if route != .guestApp { owner.handleSceneWillEnterForeground() }
    }

    private func readAgain() {
        CarPlayGuestCoordinator.read(app)
        follow()
    }

    func templateDidAppear(_ template: CPTemplate) {
        if route != .guestApp { owner.handleTemplateDidAppear(template) }
    }

    func templateDidDisappear(_ template: CPTemplate) {
        guest.templateDidDisappear(template)
        if route != .guestApp { owner.handleTemplateDidDisappear(template) }
    }

    /// A sign-in, a sign-out or a sharing changed during the drive. A guest call goes on until it ends.
    private func follow() {
        guard interfacing != nil else { return }
        owner.sharedBotsChanged()
        let wanted = wanted
        guard wanted != route, wanted == .guestApp || route == .guestApp, !guest.isInCall else { return }
        // Never opens the microphone for a change made on the phone.
        present(wanted, establishes: false)
    }

    private func present(_ next: GuestRootRoute, establishes: Bool) {
        guard let interfacing else { return }
        if let route, route != .guestApp, next == .guestApp { owner.handleDisconnect() }
        guest.hide()
        route = next
        if next == .guestApp {
            guest.showOwnHome = nil
            guest.show(on: interfacing)
        } else {
            guest.showOwnHome = { [weak self] in
                self?.guest.hide()
                self?.owner.showHomeAfterSharedBots()
            }
            owner.handleConnect(interfacing, establishes: establishes)
        }
    }

    private func showSharedBots() {
        guard route != .guestApp, let interfacing else { return }
        guest.show(on: interfacing)
    }
}
