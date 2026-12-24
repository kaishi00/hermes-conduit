import SwiftUI

/// What a bot is doing, as a small dotted orb (thinking-orbs, vendored beside
/// this file): its shape names the activity, in the working blue, since gold
/// is for buttons. The app waiting on a tap keeps a ProgressView
/// (docs/design/animation-libraries.md, Eric 2026-11-29; the desktop's Orb.tsx
/// draws the same frames).
///
/// Always beside words that say the same, so VoiceOver skips it. Under Reduce
/// Motion, in Low Power Mode and while the phone runs hot it draws one still
/// frame, as the rest of the app's motion stops (ConduitBackdropMotionPolicy),
/// and off screen SwiftUI stops its clock.
struct ConduitOrb: View {
    var state: OrbState = .working
    /// 20 for a line of text, 64 for a block of its own.
    var size: OrbSize = .px20
    /// Drawn at this many points with the preset's geometry, for Dynamic Type.
    var displaySize: Double? = nil
    /// False where the screen holding it is hidden but kept (a tab not
    /// showing, a page pushed over it): it draws its still frame then.
    var moving = true
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var devicePower = DevicePowerState.shared

    var body: some View {
        ThinkingOrb(
            state: state,
            size: size,
            paused: !moving || !Self.moves(lowPowerMode: devicePower.isLowPowerModeEnabled, thermalState: devicePower.thermalState),
            displaySize: displaySize,
            tint: Self.workingBlue(colorScheme)
        )
    }

    /// Whether the orb moves: not in Low Power Mode or while the phone runs
    /// hot, as Bots Home's portraits and the backdrop hold still then.
    static func moves(lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState) -> Bool {
        !lowPowerMode && (thermalState == .nominal || thermalState == .fair)
    }

    /// The system blue Conduit's working marks use, light and dark.
    static func workingBlue(_ scheme: ColorScheme) -> OrbTint {
        scheme == .dark ? OrbTint(r: 10, g: 132, b: 255) : OrbTint(r: 0, g: 122, b: 255)
    }

    /// The orb for a running tool, by its Hermes name: looking things up,
    /// running or writing code, or reaching another bot or person.
    static func state(forTool name: String?) -> OrbState {
        let tool = (name ?? "").lowercased()
        // The task list, not a listing: as under its older name, `todo`.
        if tool.isEmpty || tool == "todo_list" { return .working }
        func has(_ words: [String]) -> Bool { words.contains { tool.contains($0) } }
        if has(["search", "read", "extract", "browser", "fetch", "recall", "lookup", "find", "grep", "list", "vision"]) { return .searching }
        if has(["terminal", "exec", "code", "patch", "write", "edit", "shell", "process", "run"]) { return .solving }
        if has(["delegate", "message", "send", "mcp_", "handoff"]) { return .connecting }
        return .working
    }

    /// Whether a step waits on the person (an approval, an answer): the app
    /// waiting on a tap shows a ProgressView, not an orb.
    static func waitsOnPerson(_ step: BotLiveStep?) -> Bool {
        guard let step else { return false }
        switch step.phase {
        case .approval, .input: return true
        default: return false
        }
    }

    /// The orb for a background chat's step, by the category the plugin notes
    /// (GET /live-steps): thinking composes, a tool by its kind. A caller
    /// checks `waitsOnPerson` first: a step waiting on the person draws the
    /// app's ProgressView or a symbol, never an orb.
    static func state(for step: BotLiveStep?) -> OrbState {
        guard let step else { return .working }
        switch step.phase {
        case .thinking: return .composing
        // Waiting on the person: the dock shows a ProgressView instead.
        case .approval, .input: return .working
        case .tool:
            switch step.tool {
            case .terminal, .code: return .solving
            case .files, .web, .browser: return .searching
            case .agents, .messages: return .connecting
            default: return .working
            }
        }
    }
}
