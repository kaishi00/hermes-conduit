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
    private var isRenderScheduled = false
    /// The call has listened once: opening the microphone for the next turn isn't "Thinking" again.
    private var hasListened = false
    /// Another app (Siri, a phone call) has the sound: the call it ended listens again after.
    /// The call says so itself only when that took its microphone.
    private var interrupted = false
    private var isInterrupted: Bool { interrupted || call?.reason == "interrupted" }
    private var announced: String?
    private var announcement: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?

    private(set) var list: CPListTemplate?
    private var shownRows: [CarPlayGuestRow]?
    private(set) var template: CPVoiceControlTemplate?
    private var templateControls: CarPlayVoiceControls?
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

    /// A call is starting or on, so the screen isn't taken from under it.
    var isInCall: Bool {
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

    /// The owner's side takes the screen, or the car is gone: the call ends
    /// and nothing of it is kept for the next drive.
    func hide() {
        guard surface != .hidden else { return }
        generation &+= 1
        surface = .hidden
        endCall()
        picked = nil
        model = nil
        interfacing = nil
        listWatching = nil
        list = nil
        shownRows = nil
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
    }

    func sceneWillEnterForeground() {
        guard surface != .hidden else { return }
        readGuests()
        refreshList()
    }

    /// CarPlay took the voice screen off its stack, as opposed to showing Maps over it.
    func templateDidDisappear(_ disappeared: CPTemplate) {
        guard surface == .voice, isTemplatePresented, let template, disappeared === template,
              !(interfacing?.templates.contains { $0 === template } ?? false) else { return }
        showList()
    }

    /// The car can launch Conduit before the phone was unlocked, or with no phone screen to start the sessions.
    private func readGuests() {
        if app.store.unreadable { app.store.reload() }
        app.refresh()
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
        interfacing?.setRootTemplate(list, animated: false, completion: nil)
        onIdle?()
    }

    private func refreshList() {
        guard surface == .list, let list else { return }
        let rows = rows
        guard rows != shownRows else { return }
        shownRows = rows
        list.updateSections(CarPlayBrowseTemplateFactory.guestSections(rows: rows) { [weak self, generation] row in
            guard let self, self.generation == generation, self.surface == .list else { return }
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
        if !(goesOn && canGoOn && picked?.guest == bot.guest) {
            guard let chat = app.callChat(bot.guest) else { return refreshList() }
            model = chat
        }
        picked = bot
        prepareCall()
        surface = .voice
        shownState = .processing
        startsWhenPresented = true
        installVoice()
    }

    private func prepareCall() {
        endCall()
        attempt &+= 1
        hasListened = false
        interrupted = false
        announced = nil
        let call = makeCall()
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
        isTemplatePresented = false
    }

    /// Listen, after an error or an interruption.
    func listen() {
        guard surface == .voice, !isInCall, let picked else { return }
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
        if call.phase == .muted { call.resume(model) } else { call.mute() }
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
        switch call.phase {
        case .ready:
            // Hung up by asking to.
            return showList()
        case .failed:
            activate(isInterrupted ? .ready : .error)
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
        if call.phase != .waiting { silence() }
        if call.phase == .failed { onIdle?() }
    }

    /// An approval or a question is for the phone, by hand: the car only says that it waits.
    private func sayPromptWaits() {
        guard let prompt = model?.waitingPrompt, announced != prompt.id, let picked else { return }
        announced = prompt.id
        let words = Self.promptWords(bot: picked.botName)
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
            processing: model?.waitingPrompt == nil ? nil : picked.map { Self.promptWords(bot: $0.botName) })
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
        guard surface == .voice, self.template === template else { return }
        // No voice screen, no microphone.
        guard success else { return showList() }
        isTemplatePresented = true
        if shownState != opening { stateActivator(template, shownState) }
        guard startsWhenPresented, let model else { return }
        startsWhenPresented = false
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
        // One that failed before this isn't the interruption's to bring back.
        guard surface == .voice, isInCall else { return }
        interrupted = true
        scheduleRender()
    }

    /// Siri or a phone call is over: the call it cut off listens again, unless the driver moved on.
    func audioGivenBack(shouldResume: Bool = true) {
        guard isInterrupted, surface == .voice else { return }
        // Without iOS's advice to go on, a call it ended waits for Listen.
        guard shouldResume else {
            if isInCall { interrupted = false }
            return
        }
        let attempt = attempt
        let delay = resumeAfterInterruptionDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.attempt == attempt, self.isInterrupted, self.surface == .voice else { return }
            self.interrupted = false
            if self.call?.phase == .failed { self.listen() }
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
        if app.store.unreadable { app.store.reload() }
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
    }

    func disconnect() {
        watching = []
        guest.onIdle = nil
        guest.hide()
        if route != nil, route != .guestApp { owner.handleDisconnect() }
        route = nil
        interfacing = nil
    }

    func sceneWillEnterForeground() {
        // Connected before the phone's first unlock: the guest records can be read by now.
        if app.store.unreadable { app.store.reload() }
        follow()
        if route != .guestApp { owner.handleSceneWillEnterForeground() }
        guest.sceneWillEnterForeground()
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
