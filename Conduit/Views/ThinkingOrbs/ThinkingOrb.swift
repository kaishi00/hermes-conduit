// Vendored from thinking-orbs' official SwiftUI port, ThinkingOrbsKit
// (github.com/Jakubantalik/Libraries.dev, packages/thinking-orbs/ports/ios).
// Changed to sit in the app module (no public, Dot/Line named OrbDot/OrbLine)
// and to take a tint, as the web build's paintFrame does; the snapshot
// harness's frozen-time environment is left out.
//
// MIT License
//
// Copyright (c) 2026 Jakub Antalik
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

// The SwiftUI ThinkingOrb.
//
// TimelineView(.animation) drives the clock and Canvas does the drawing —
// no timers, no Metal, no CADisplayLink to tear down. SwiftUI stops
// servicing a TimelineView that is off-screen, which is the equivalent of
// the web build's IntersectionObserver pause and comes for free.

import SwiftUI

/// Theme mode. `.auto` follows the environment's colour scheme.
enum OrbTheme: Sendable {
    case auto, dark, light
}

/// A colour the ink ramps through instead of grey, in 0...255 sRGB: dark ink
/// is the colour itself on light paper and fades toward white, and on dark
/// paper light ink is the colour fading toward black (the web build's tint).
struct OrbTint: Equatable, Sendable {
    var r: Double, g: Double, b: Double
}

@available(iOS 15.0, macOS 12.0, *)
struct ThinkingOrb: View {
    private let state: OrbState
    private let size: OrbSize
    private let theme: OrbTheme
    private let speed: Double
    private let paused: Bool
    private let displaySize: Double?
    private let tint: OrbTint?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `displaySize` renders the orb at an arbitrary point size while keeping
    /// the tuned `size` preset's geometry — the drawing is scaled inside the
    /// Canvas, so it stays vector-crisp at any factor (a `scaleEffect` would
    /// rasterise the layer first). Mirrors the React Native port's prop.
    init(
        state: OrbState = .working,
        size: OrbSize = .px64,
        theme: OrbTheme = .auto,
        speed: Double = 1,
        paused: Bool = false,
        displaySize: Double? = nil,
        tint: OrbTint? = nil
    ) {
        self.state = state
        self.size = size
        self.theme = theme
        self.speed = speed
        self.paused = paused
        self.displaySize = displaySize
        self.tint = tint
    }

    private var isDark: Bool {
        switch theme {
        case .dark: return true
        case .light: return false
        case .auto: return colorScheme == .dark
        }
    }

    /// The largest orb, in points, that draws at most 30 frames a second.
    static let cappedSide: Double = 48
    /// The fastest a capped orb draws: 30 frames a second.
    static let cappedInterval: Double = 1.0 / 30

    /// The timeline's minimum interval for an orb `side` points across:
    /// capped for a small one, the display's rate (nil) for a larger one.
    static func frameInterval(side: Double) -> Double? {
        side <= cappedSide ? cappedInterval : nil
    }

    var body: some View {
        let preset = resolvePreset(state, size)
        let effSpeed = preset.speed * speed
        let side = displaySize ?? size.value

        Group {
            if reduceMotion || paused {
                // one static, deterministic frame — same instant as the web
                canvas(preset: preset, t: OrbSpec.reducedMotionT * effSpeed)
            } else {
                // Conduit: a small orb (a pill's, a working line's) morphs
                // too slowly for more than 30 frames a second to show, so it
                // runs the engine at most that often, not at the display's
                // 120 (issue 4584); a large one keeps every frame.
                TimelineView(.animation(minimumInterval: Self.frameInterval(side: side), paused: paused)) { timeline in
                    // One shared clock, so several orbs on screen stay in
                    // phase exactly as they do on the web.
                    let t = timeline.date.timeIntervalSinceReferenceDate * effSpeed
                    canvas(preset: preset, t: t)
                }
            }
        }
        .frame(width: side, height: side)
        // Conduit always shows an orb beside words that say the same.
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func canvas(preset: ResolvedPreset, t: Double) -> some View {
        Canvas(rendersAsynchronously: false) { context, _ in
            var context = context
            let zoom = (displaySize ?? size.value) / size.value
            if zoom != 1 { context.scaleBy(x: zoom, y: zoom) }
            let frame = orbFrame(preset, size: size.value, t: t)
            // lines first, so nodes sit on top of their edges
            for l in frame.lines {
                var path = Path()
                path.move(to: CGPoint(x: l.x1, y: l.y1))
                path.addLine(to: CGPoint(x: l.x2, y: l.y2))
                context.stroke(
                    path,
                    with: .color(ink(l.white, l.a)),
                    lineWidth: l.w
                )
            }
            // dots are already z-sorted into draw order by the engine
            for d in frame.dots {
                let rect = CGRect(x: d.x - d.r, y: d.y - d.r, width: d.r * 2, height: d.r * 2)
                context.fill(Path(ellipseIn: rect), with: .color(ink(d.white, d.a)))
            }
        }
    }

    /// Quantise to 8-bit exactly as the canvas painter does, so the platforms
    /// land on identical greys rather than merely close ones.
    private func ink(_ white: Double, _ alpha: Double) -> Color {
        let w = Swift.min(1, Swift.max(0, white))
        if let tint {
            func ramp(_ c: Double) -> Double {
                (isDark ? c * (1 - w) : c + (255 - c) * w).rounded(.toNearestOrAwayFromZero) / 255
            }
            return Color(.sRGB, red: ramp(tint.r), green: ramp(tint.g), blue: ramp(tint.b), opacity: alpha)
        }
        let g = ((isDark ? 1 - w : w) * 255).rounded(.toNearestOrAwayFromZero) / 255
        return Color(.sRGB, red: g, green: g, blue: g, opacity: alpha)
    }
}
