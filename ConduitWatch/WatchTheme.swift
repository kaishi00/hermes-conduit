//
//  WatchTheme.swift
//  Conduit Watch
//
//  The Watch app in the iPhone's V2 look: the accent picked in Conduit on
//  the iPhone (gold unless changed), the dark backdrop with its soft glow,
//  the gold voice button with its five bars, and the call's level bars
//  (blue while it listens, the accent while Hermes speaks, amber when the
//  call needs the user).
//

import SwiftUI
import UIKit

extension Color {
    /// Conduit's listening blue (`conduitAura` on the iPhone).
    static let watchAura = Color(red: 0.38, green: 0.58, blue: 0.98)
    /// V2's approval amber (`conduitAttention`, dark).
    static let watchAttention = Color(red: 0.96, green: 0.65, blue: 0.24)
}

/// The iPhone's accent presets (ConduitAccentChoice in Theme.swift), in
/// their dark shades: the Watch is always dark. The iPhone shares the pick
/// in its WatchPhoneContext as ConduitAccentChoice's raw value; an older
/// iPhone app shares none, and a choice this Watch app doesn't know yet
/// (a newer iPhone app's) draws gold too. A new preset goes in both lists.
/// A colour of the user's own comes as "#RRGGBB" and draws in the dark
/// shade the iPhone works out from it.
enum WatchAccent {
    static func color(_ choice: String?) -> Color {
        if let choice, let custom = CustomAccentColor(hex: choice) {
            let shade = custom.darkShade
            return Color(red: shade.red, green: shade.green, blue: shade.blue)
        }
        switch choice {
        case "blue": return Color(red: 0.33, green: 0.58, blue: 0.98)
        case "green": return Color(red: 0.30, green: 0.72, blue: 0.47)
        case "teal": return Color(red: 0.22, green: 0.70, blue: 0.75)
        case "purple": return Color(red: 0.62, green: 0.48, blue: 0.96)
        case "pink": return Color(red: 0.93, green: 0.42, blue: 0.64)
        default: return Color(red: 0.88, green: 0.67, blue: 0.28)
        }
    }

    /// Black or white, whichever has the higher WCAG 2.1 contrast ratio on
    /// `color` (matching `ConduitAccentChoice.markColor(on:)` on iPhone).
    static func foreground(on color: Color) -> Color {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return .black }
        let luminance = CustomAccentColor.luminance(.init(red: Double(red), green: Double(green), blue: Double(blue)))
        let onBlack = (luminance + 0.05) / 0.05
        let onWhite = 1.05 / (luminance + 0.05)
        return onBlack >= onWhite ? .black : .white
    }
}

/// Observes Low Power Mode and thermal state so Watch animations pause
/// immediately when either changes mid-call.
@MainActor
final class WatchDevicePower: ObservableObject {
    static let shared = WatchDevicePower()

    @Published private(set) var isLowPowerModeEnabled: Bool
    @Published private(set) var thermalState: ProcessInfo.ThermalState

    private init(processInfo: ProcessInfo = .processInfo) {
        isLowPowerModeEnabled = processInfo.isLowPowerModeEnabled
        thermalState = processInfo.thermalState
        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: processInfo, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let value = processInfo.isLowPowerModeEnabled
                if self?.isLowPowerModeEnabled != value { self?.isLowPowerModeEnabled = value }
            }
        }
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: processInfo, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let value = processInfo.thermalState
                if self?.thermalState != value { self?.thermalState = value }
            }
        }
    }
}

private struct WatchAccentKey: EnvironmentKey {
    static let defaultValue = WatchAccent.color(nil)
}

extension EnvironmentValues {
    /// The accent, set once at the root from the iPhone's pick.
    var watchAccent: Color {
        get { self[WatchAccentKey.self] }
        set { self[WatchAccentKey.self] = newValue }
    }
}

// MARK: - Backdrop

/// V2's backdrop on the Watch: near black, the accent's glow up top and a
/// faint blue one low down, still (nothing drifts on the wrist).
struct WatchBackdrop: View {
    @Environment(\.watchAccent) private var accent
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    var body: some View {
        ZStack {
            Color(red: 0.045, green: 0.052, blue: 0.072)
            if !isLuminanceReduced {
                RadialGradient(
                    colors: [accent.opacity(0.30), .clear],
                    center: UnitPoint(x: 0.2, y: 0),
                    startRadius: 0,
                    endRadius: 170
                )
                RadialGradient(
                    colors: [Color.watchAura.opacity(0.16), .clear],
                    center: UnitPoint(x: 0.9, y: 1),
                    startRadius: 0,
                    endRadius: 150
                )
            }
        }
        .ignoresSafeArea()
    }
}

extension View {
    /// Draws the V2 backdrop behind a screen in a NavigationStack.
    func watchBackdrop() -> some View {
        containerBackground(for: .navigation) { WatchBackdrop() }
    }
}

// MARK: - Card

/// V2's card on the Watch: a soft raised panel over the backdrop.
struct WatchCard: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.white.opacity(0.10))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
    }
}

// MARK: - Voice button

/// The iPhone's V2 voice button: an accent circle with five dark bars.
struct WatchVoiceButtonFace: View {
    var size: CGFloat = 76

    @Environment(\.watchAccent) private var accent
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private static let heights: [CGFloat] = [0.34, 0.62, 0.9, 0.62, 0.34]

    var body: some View {
        HStack(spacing: size * 0.055) {
            ForEach(0..<5, id: \.self) { index in
                Capsule()
                    .fill(Color.black.opacity(0.82))
                    .frame(width: size * 0.065, height: size * 0.4 * Self.heights[index])
            }
        }
        .frame(width: size, height: size)
        .background(accent, in: Circle())
        .shadow(color: accent.opacity(isLuminanceReduced ? 0 : 0.35), radius: 10)
        .accessibilityHidden(true)
    }
}

// MARK: - Call level

/// V2's call level on the Watch: thin bars in an arch over a soft glow,
/// coloured and moving by what the call is doing. No engine feeds a common
/// audio level, so the bars move with the phase, as on the iPhone. Nothing
/// moves in always-on, with Reduce Motion on, in Low Power Mode or when hot.
struct WatchLevelBars: View {
    enum Mood: Equatable {
        case working
        case listening
        case muted
        case speaking
        case attention
        case done
    }

    let mood: Mood
    var barCount = 15

    @Environment(\.watchAccent) private var accent
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var power = WatchDevicePower.shared

    private var tint: Color {
        switch mood {
        case .working, .listening: return .watchAura
        case .speaking: return accent
        case .muted, .done: return .gray
        case .attention: return .watchAttention
        }
    }

    /// Scale swing and speed, as the iPhone's orb motion.
    private var motion: (amplitude: Double, speed: Double, opacity: Double) {
        switch mood {
        case .working: return (0.05, 1.4, 0.65)
        case .listening: return (0.035, 1.9, 1)
        case .speaking: return (0.06, 4.6, 1)
        case .attention: return (0.02, 1, 1)
        case .muted: return (0, 0, 0.8)
        case .done: return (0, 0, 0.6)
        }
    }

    /// Also still in Low Power Mode or when the Watch runs hot, as the
    /// iPhone's bars are: a call already works the battery hard.
    private var moves: Bool {
        motion.amplitude > 0 && !isLuminanceReduced && !reduceMotion
            && !power.isLowPowerModeEnabled && power.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    var body: some View {
        // One drawing a frame, with nothing to lay out: this runs all call
        // long, and an older Watch has little to spare for it.
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !moves)) { context in
            let t = moves ? context.date.timeIntervalSinceReferenceDate : 0
            Canvas { drawing, size in
                let spacing: CGFloat = 3
                let width = max(1, (size.width - spacing * CGFloat(barCount - 1)) / CGFloat(barCount))
                var bars = Path()
                for index in 0..<barCount {
                    let height = max(3, size.height * level(index, time: t))
                    let bar = CGRect(x: CGFloat(index) * (width + spacing), y: (size.height - height) / 2, width: width, height: height)
                    bars.addRoundedRect(in: bar, cornerSize: CGSize(width: min(width, height) / 2, height: min(width, height) / 2))
                }
                drawing.fill(bars, with: .color(tint))
            }
        }
        .background {
            // Still, so it stays out of the frames above. A gradient: a
            // blur is drawn off screen first, which costs far more.
            if !isLuminanceReduced {
                EllipticalGradient(colors: [tint.opacity(0.26), .clear], center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
                    .padding(-14)
            }
        }
        .opacity(motion.opacity)
        .animation(.easeInOut(duration: 0.4), value: mood)
        .accessibilityHidden(true)
    }

    /// A bar's height, 0...1: taller in the middle, rippling faster and
    /// higher while Hermes speaks.
    private func level(_ index: Int, time: TimeInterval) -> CGFloat {
        let position = Double(index) / Double(max(1, barCount - 1))
        let arch = 0.25 + 0.5 * sin(position * .pi)
        guard moves else { return CGFloat(mood == .muted || mood == .done ? 0.08 : arch * 0.6) }
        let swing = motion.amplitude * 8
        let ripple = 0.6 * sin(time * motion.speed * 2 + position * 9) + 0.4 * sin(time * motion.speed * 3.1 + position * 23)
        return CGFloat(max(0.06, min(1, arch + ripple * swing * arch)))
    }
}

// MARK: - Bot face

/// A bot's picture as a circle, or its initial on the accent when it has
/// none (WatchPhoneContext.WatchAgent).
struct WatchAgentPicture: View {
    let agent: WatchPhoneContext.WatchAgent
    var size: CGFloat = 36

    @Environment(\.watchAccent) private var accent

    var body: some View {
        Group {
            if let data = agent.picture, let image = WatchAgentPictures.image(data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Text(verbatim: String(agent.name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                    .font(.system(size: size * 0.45, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.black.opacity(0.82))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(accent)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// The bots' pictures, decoded once each: a view's body runs far more often
/// than a picture changes.
@MainActor
enum WatchAgentPictures {
    private static let decoded: NSCache<NSData, UIImage> = {
        let cache = NSCache<NSData, UIImage>()
        cache.countLimit = WatchPhoneContext.WatchAgent.limit * 2
        return cache
    }()

    static func image(_ data: Data) -> UIImage? {
        let key = data as NSData
        if let image = decoded.object(forKey: key) { return image }
        guard let read = UIImage(data: data) else { return nil }
        let image = read.preparingForDisplay() ?? read
        decoded.setObject(image, forKey: key)
        return image
    }
}

/// The call's bot in a state ring, as in CarPlay: blue while it listens or
/// sets up, the accent while it speaks, amber when the call needs the user,
/// grey muted or ending. The ring breathes with the mood where the level
/// bars would move, and stays still where they would.
struct WatchAgentRing: View {
    let agent: WatchPhoneContext.WatchAgent
    let mood: WatchLevelBars.Mood
    var size: CGFloat = 44

    @Environment(\.watchAccent) private var accent
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var power = WatchDevicePower.shared

    private var tint: Color {
        switch mood {
        case .working, .listening: return .watchAura
        case .speaking: return accent
        case .muted, .done: return .gray
        case .attention: return .watchAttention
        }
    }

    /// How far the ring swells and how fast, as the bars' motion.
    private var motion: (amplitude: Double, speed: Double) {
        switch mood {
        case .working: return (0.5, 1.4)
        case .listening: return (0.35, 1.9)
        case .speaking: return (1, 4.6)
        case .attention: return (0.2, 1)
        case .muted, .done: return (0, 0)
        }
    }

    private var moves: Bool {
        motion.amplitude > 0 && !isLuminanceReduced && !reduceMotion
            && !power.isLowPowerModeEnabled && power.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    var body: some View {
        ZStack {
            // Only the ring and its glow move, in one drawing a frame; the
            // picture stays out of it. The glow is a gradient: a blur of a
            // new size each frame is the dearest thing a Watch can draw.
            TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !moves)) { context in
                let t = moves ? context.date.timeIntervalSinceReferenceDate : 0
                let swell = moves ? motion.amplitude * (0.5 + 0.5 * sin(t * motion.speed * 2)) : 0
                Canvas { drawing, canvas in
                    let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                    if !isLuminanceReduced {
                        let edge = (size + 8) / 2
                        let reach = edge + 10 + 4 * swell
                        let glow = Gradient(stops: [
                            .init(color: tint.opacity(0.22 + 0.18 * swell), location: 0),
                            .init(color: tint.opacity(0.22 + 0.18 * swell), location: (edge - 4) / reach),
                            .init(color: tint.opacity(0), location: 1),
                        ])
                        drawing.fill(
                            Path(ellipseIn: CGRect(x: center.x - reach, y: center.y - reach, width: reach * 2, height: reach * 2)),
                            with: .radialGradient(glow, center: center, startRadius: 0, endRadius: reach)
                        )
                    }
                    let line = 2.5 + 1.5 * swell
                    let radius = (size + 8 - line) / 2
                    drawing.stroke(
                        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                        with: .color(tint), lineWidth: line
                    )
                }
            }
            // Room for the glow, which the frame below leaves out.
            .frame(width: size + 36, height: size + 36)
            WatchAgentPicture(agent: agent, size: size)
                .opacity(mood == .done ? 0.6 : 1)
        }
        .frame(width: size + 18, height: size + 18)
        .animation(.easeInOut(duration: 0.4), value: mood)
        .accessibilityHidden(true)
    }
}
