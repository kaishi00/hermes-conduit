import SwiftUI

/// What a bot is doing, as a small dotted orb (thinking-orbs, vendored beside
/// this file): its shape names the activity, in the working blue, since gold
/// is for buttons. The app waiting on a tap keeps a ProgressView
/// (docs/design/animation-libraries.md, Eric 2026-11-29; the desktop's Orb.tsx
/// draws the same frames).
///
/// Always beside words that say the same, so VoiceOver skips it. Under Reduce
/// Motion it draws one still frame, and off screen SwiftUI stops its clock.
struct ConduitOrb: View {
    var state: OrbState = .working
    /// 20 for a line of text, 64 for a block of its own.
    var size: OrbSize = .px20
    /// Drawn at this many points with the preset's geometry, for Dynamic Type.
    var displaySize: Double? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ThinkingOrb(state: state, size: size, displaySize: displaySize, tint: Self.workingBlue(colorScheme))
    }

    /// The system blue Conduit's working marks use, light and dark.
    static func workingBlue(_ scheme: ColorScheme) -> OrbTint {
        scheme == .dark ? OrbTint(r: 10, g: 132, b: 255) : OrbTint(r: 0, g: 122, b: 255)
    }

    /// The orb for a running tool, by its Hermes name: looking things up,
    /// running or writing code, or reaching another bot or person.
    static func state(forTool name: String?) -> OrbState {
        let tool = (name ?? "").lowercased()
        if tool.isEmpty { return .working }
        func has(_ words: [String]) -> Bool { words.contains { tool.contains($0) } }
        if has(["search", "read", "extract", "browser", "fetch", "recall", "lookup", "find", "grep", "list", "vision"]) { return .searching }
        if has(["terminal", "exec", "code", "patch", "write", "edit", "shell", "process", "run"]) { return .solving }
        if has(["delegate", "message", "send", "mcp_", "handoff"]) { return .connecting }
        return .working
    }

    /// The orb for a background chat's step, by the category the plugin notes
    /// (GET /live-steps): thinking composes, a tool by its kind.
    static func state(for step: BotLiveStep?) -> OrbState {
        guard let step else { return .working }
        switch step.phase {
        case .thinking: return .composing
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
