//
//  FloatingLiveCardOverlay.swift
//  Conduit
//
//  In-app draggable, resizable floating live card overlay and hidden
//  AVSampleBufferDisplayLayer host for system Picture in Picture
//  (hermes-conduit#4702).
//

import AVFoundation
import SwiftUI
import UIKit

/// Floating live card overlay mounted above the app's navigation stack in
/// `RootView`. Stays on screen across chats, tabs, and settings; drags to any
/// corner, resizes between compact and expanded, jumps back to its chat on tap,
/// and hands off to system Picture in Picture on supported devices.
struct FloatingLiveCardOverlay: View {
    @ObservedObject var controller: FloatingLiveCardController
    let onOpenChat: (FloatingLiveCardState) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGSize = .zero
    @State private var dragStartCenter: CGPoint?
    @State private var cardFrame: CGRect = .zero

    var body: some View {
        ZStack {
            if controller.active != nil {
                // Keep the display layer in the active window hierarchy so iOS
                // permits both manual and automatic background PiP handover.
                FloatingLiveCardPiPHostView(displayLayer: controller.displayLayer)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            if let state = controller.active, !controller.isPiPActive {
                GeometryReader { proxy in
                    let horizontalMargin: CGFloat = 12
                    let topMargin: CGFloat = 10
                    let bottomMargin: CGFloat = 16
                    let availableWidth = max(200, proxy.size.width - horizontalMargin * 2)
                    let targetWidth = min(controller.expanded ? 336 : 252, availableWidth)
                    let maxCardHeight = min(controller.expanded ? 420 : 250, max(160, proxy.size.height * 0.56))

                    floatingCard(state: state, width: targetWidth, maxBodyHeight: maxCardHeight)
                        .background(
                            GeometryReader { cardGeo in
                                Color.clear
                                    .onAppear { cardFrame = cardGeo.frame(in: .named("floating-live-space")) }
                                    .onChange(of: cardGeo.frame(in: .named("floating-live-space"))) { _, frame in
                                        cardFrame = frame
                                    }
                            }
                        )
                        .offset(dragOffset)
                        .gesture(
                            DragGesture(minimumDistance: 6, coordinateSpace: .named("floating-live-space"))
                                .onChanged { value in
                                    if dragStartCenter == nil {
                                        dragStartCenter = CGPoint(x: cardFrame.midX, y: cardFrame.midY)
                                    }
                                    dragOffset = value.translation
                                }
                                .onEnded { value in
                                    let origin = dragStartCenter ?? CGPoint(
                                        x: cardFrame.midX - dragOffset.width,
                                        y: cardFrame.midY - dragOffset.height
                                    )
                                    dragStartCenter = nil
                                    let projected = CGPoint(
                                        x: origin.x + value.predictedEndTranslation.width,
                                        y: origin.y + value.predictedEndTranslation.height
                                    )
                                    let snapped = FloatingCardCorner.nearest(to: projected, in: proxy.size)
                                    withAnimation(reduceMotion ? .none : .spring(response: 0.32, dampingFraction: 0.84)) {
                                        dragOffset = .zero
                                        controller.corner = snapped
                                    }
                                }
                        )
                        .padding(.horizontal, horizontalMargin)
                        .padding(.top, topMargin)
                        .padding(.bottom, bottomMargin)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: controller.corner.alignment)
                        .animation(reduceMotion ? .none : .spring(response: 0.3, dampingFraction: 0.85), value: controller.expanded)
                }
                .coordinateSpace(name: "floating-live-space")
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
    }

    private func floatingCard(state: FloatingLiveCardState, width: CGFloat, maxBodyHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar(state: state)
            Divider()
            let cardBody = RichCardView(card: state.card)
                .environment(\.gatewayMediaFiles, controller.gatewayResolver)
                .environment(\.richChecklistContext, controller.checklistContext)
                .environment(\.richChecklistInChat, true)
                .padding(10)

            MaxHeightBox(maxHeight: maxBodyHeight) {
                ViewThatFits(in: .vertical) {
                    cardBody
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        cardBody
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture { onOpenChat(state) }
        }
        .frame(width: width)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.32), radius: 18, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("floating-live-card")
    }

    private func headerBar(state: FloatingLiveCardState) -> some View {
        HStack(spacing: 6) {
            Button {
                onOpenChat(state)
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.isPaused ? Color.secondary : Color.green)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(verbatim: state.card.title ?? state.chatTitle ?? state.liveName)
                        .scaledFont(.caption.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Open Chat"))
            .accessibilityValue(Text(verbatim: state.card.title ?? state.liveName))

            Button {
                controller.togglePause()
            } label: {
                Image(systemName: controller.isPaused ? "play.fill" : "pause.fill")
                    .scaledFont(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.isPaused ? Text("Resume") : Text("Pause"))

            Button {
                controller.expanded.toggle()
            } label: {
                Image(systemName: controller.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .scaledFont(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.expanded ? Text("Collapse") : Text("Expand"))

            if controller.isPiPPossible {
                Button {
                    controller.startPiP()
                } label: {
                    Image(systemName: "pip.enter")
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Picture in Picture"))
            }

            Button {
                controller.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .scaledFont(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

/// Caps a child's height at `maxHeight` without expanding shorter children to
/// fill `maxHeight` (unlike `.frame(maxHeight:)`, which is a flexible frame).
private struct MaxHeightBox: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let capped = ProposedViewSize(
            width: proposal.width,
            height: proposal.height.map { min($0, maxHeight) } ?? maxHeight
        )
        let size = subview.sizeThatFits(capped)
        return CGSize(width: size.width, height: min(size.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Hosts `AVSampleBufferDisplayLayer` inside the active UIKit view hierarchy so
/// `AVPictureInPictureController` can detach into system Picture in Picture.
private struct FloatingLiveCardPiPHostView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    final class LayerHostView: UIView {
        var displayLayer: AVSampleBufferDisplayLayer? {
            didSet {
                oldValue?.removeFromSuperlayer()
                if let displayLayer {
                    layer.addSublayer(displayLayer)
                    setNeedsLayout()
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            displayLayer?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> LayerHostView {
        let view = LayerHostView()
        view.isUserInteractionEnabled = false
        view.displayLayer = displayLayer
        return view
    }

    func updateUIView(_ uiView: LayerHostView, context: Context) {
        if uiView.displayLayer !== displayLayer {
            uiView.displayLayer = displayLayer
        }
    }
}

/// Offscreen SwiftUI canvas rendered into pixel buffers for system PiP.
struct FloatingLiveCardPiPCanvas: View {
    let state: FloatingLiveCardState
    let isPaused: Bool
    let gatewayResolver: GatewayMediaDataURLResolver?
    let checklistContext: RichChecklistContext?
    let size: CGSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isPaused ? Color.secondary : Color.green)
                    .frame(width: 8, height: 8)
                Text(verbatim: state.card.title ?? state.liveName)
                    .scaledFont(.headline)
                    .lineLimit(1)
                Spacer()
                if isPaused {
                    Text("Paused")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            RichCardView(card: state.card)
                .environment(\.gatewayMediaFiles, gatewayResolver)
                .environment(\.richChecklistContext, checklistContext)
                .environment(\.richChecklistInChat, true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(Color(.systemBackground))
        .environment(\.colorScheme, .dark)
    }
}

/// Small, accessible pop-out button shown in the top-trailing corner of `live`
/// cards inside an active chat (#4702). Observes `FloatingLiveCardController`
/// directly so toggling float state never invalidates the parent transcript row.
struct RichCardFloatButton: View {
    let liveName: String
    let controller: FloatingLiveCardController?
    let action: () -> Void

    var body: some View {
        if let controller {
            RichCardFloatButtonObserved(liveName: liveName, controller: controller, action: action)
        } else {
            RichCardFloatButtonLabel(liveName: liveName, isFloating: false, action: action)
        }
    }
}

private struct RichCardFloatButtonObserved: View {
    let liveName: String
    @ObservedObject var controller: FloatingLiveCardController
    let action: () -> Void

    @Environment(\.richCardActions) private var cardActions
    @Environment(\.richCardHostDashboard) private var hostDashboard

    private var isFloating: Bool {
        guard let active = controller.active, active.liveName == liveName else { return false }
        if let hostDashboard, let activeDash = active.dashboardID, hostDashboard != activeDash {
            return false
        }
        guard let cardActions, !cardActions.sessionIDs.isEmpty else { return false }
        let parts = RichCardActionContext.parts(cardActions.chat)
        return controller.isFloating(
            liveName: liveName,
            dashboardID: hostDashboard ?? active.dashboardID,
            sessionIDs: cardActions.sessionIDs,
            sameChat: parts.map { chatParts in
                { known, incoming in
                    guard let lhs = RichCardActionContext.chat(dashboard: chatParts.dashboard, profile: chatParts.profile, sessionID: known),
                          let rhs = RichCardActionContext.chat(dashboard: chatParts.dashboard, profile: chatParts.profile, sessionID: incoming) else {
                        return known == incoming
                    }
                    return cardActions.sameChat(lhs, rhs)
                }
            }
        )
    }

    var body: some View {
        RichCardFloatButtonLabel(liveName: liveName, isFloating: isFloating, action: action)
    }
}

private struct RichCardFloatButtonLabel: View {
    let liveName: String
    let isFloating: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isFloating ? "pip.fill" : "pip.enter")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(isFloating ? Color.conduitAccent : Color.secondary)
                .frame(width: 30, height: 30)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFloating ? Text("Stop floating") : Text("Float card"))
        .accessibilityIdentifier("rich-card-float-\(liveName)")
    }
}
