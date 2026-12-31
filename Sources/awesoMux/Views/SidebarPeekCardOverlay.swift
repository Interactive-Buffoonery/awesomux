import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Draws the collapsed-rail peek card above the split, tracking the hovered
/// tile. A dedicated view so the per-frame `anchorY`/`tileHeight` reads from
/// `SidebarPeekModel` invalidate only this leaf — not `ContentView`'s body, and
/// so never the terminal pane (the same scoping `SidebarLiveWidth` buys for the
/// divider drag). Appear/disappear animates here because the model mutation
/// fires in the sidebar's separate hosting tree, whose transaction can't cross
/// the `NSHostingController` boundary into this overlay.
struct SidebarPeekCardOverlay: View {
    let model: SidebarPeekModel
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State private var cardHeight: CGFloat = 0

    private static let edgeInset: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            if let session = model.session,
                let location = model.location,
                let tint = model.tint
            {
                // The model's anchors are measured in the sidebar pane's
                // hosting root, which spans the whole window — including the
                // titlebar (the rail renders behind the transparent titlebar).
                // This overlay's local space starts *below* the titlebar, so
                // the two spaces differ by this overlay's own origin within
                // the shared window root. Subtract it instead of assuming the
                // origins coincide: measured live, so it should adapt if
                // chrome changes this overlay's inset again (INT-790 — the
                // cards drifted down by titlebar height when that happened).
                // INVARIANT this still leans on: the sidebar's hosting root
                // keeps spanning the whole window. If the sidebar ever becomes
                // titlebar-inset like this overlay, its anchors arrive already
                // corrected and this subtraction OVER-corrects — the card
                // floats titlebar-height too HIGH. Re-derive here if so.
                let overlayOrigin = proxy.frame(in: .global).origin
                // Only the multi-pane card is interactive — its rows jump. The
                // single-pane summary has no actionable content, so it stays
                // non-hittable and never steals a terminal click.
                let interactive = model.paneItems.count > 1
                SidebarSessionPeekCard(
                    session: session,
                    title: model.workspaceTitle,
                    location: location,
                    tint: tint,
                    paneItems: model.paneItems,
                    onSelectPane: { paneID in model.onSelectPane?(session.id, paneID) },
                    onHoverChanged: { over in model.setPointerOverCard(over, for: session.id) }
                )
                // The alignment is load-bearing: the single-pane summary card
                // hugs its content (no expanding Spacer, unlike the pane
                // rows), so the default `.center` alignment would float the
                // visible card away from the rail while the `.position` math
                // below assumes its rail-facing edge hugs the frame (INT-790).
                .frame(
                    width: SidebarPeekMetrics.cardWidth,
                    alignment: SidebarPeekCardAlignmentPolicy.resolve(
                        peekDirection: model.peekDirection)
                )
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    cardHeight = $0
                }
                // `.position` centers the card here: leading edge just past
                // the hovered row's right edge (`anchorX`) — the collapsed
                // rail's edge or the expanded row's edge, so it floats right
                // of the sidebar in both modes — vertically centered on the
                // tile but clamped so a near-edge tile's card doesn't clip.
                .position(
                    x: clampedCenterX(
                        containerWidth: proxy.size.width,
                        overlayOriginX: overlayOrigin.x
                    ),
                    y: clampedCenterY(containerHeight: proxy.size.height, overlayOriginY: overlayOrigin.y)
                )
                .allowsHitTesting(interactive)
                .transition(
                    reduceMotion
                        ? .identity
                        : .opacity.combined(
                            with: .scale(
                                scale: 0.98,
                                anchor: model.peekDirection == .right ? .leading : .trailing
                            )
                        )
                )
            } else if let group = model.group,
                let tint = model.tint
            {
                let overlayOrigin = proxy.frame(in: .global).origin
                SidebarGroupPeekCard(
                    group: group,
                    tint: tint,
                    items: model.groupSessionItems,
                    onSelectSession: { sessionID in model.onSelectGroupSession?(group.id, sessionID) },
                    onNewWorkspace: { model.onNewSessionInGroup?(group.id) },
                    onHoverChanged: { over in model.setPointerOverGroupCard(over, for: group.id) }
                )
                // Every group row jumps; unlike a single-pane summary, this card stays hittable.
                .frame(width: SidebarPeekMetrics.cardWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    cardHeight = $0
                }
                .position(
                    x: clampedCenterX(
                        containerWidth: proxy.size.width,
                        overlayOriginX: overlayOrigin.x
                    ),
                    y: clampedTopAlignedY(containerHeight: proxy.size.height, overlayOriginY: overlayOrigin.y)
                )
                .transition(
                    reduceMotion
                        ? .identity
                        : .opacity.combined(
                            with: .scale(
                                scale: 0.98,
                                anchor: model.peekDirection == .right ? .leading : .trailing
                            )
                        )
                )
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.session?.id)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.group?.id)
        // `cardHeight` is shared across both card kinds (session vs group),
        // so switching kinds without a fresh 0-height frame in between would
        // clamp the newly-shown card against the OLD kind's stale height for
        // one frame — a visible glitch. Reset it whenever the shown card's
        // identity changes kind.
        .onChange(of: model.session?.id) { _, _ in cardHeight = 0 }
        .onChange(of: model.group?.id) { _, _ in cardHeight = 0 }
    }

    private func clampedCenterX(containerWidth: CGFloat, overlayOriginX: CGFloat) -> CGFloat {
        let inwardOffset = SidebarPeekMetrics.cardGap + SidebarPeekMetrics.cardWidth / 2
        let rawCenter =
            model.anchorX - overlayOriginX
            + (model.peekDirection == .right ? inwardOffset : -inwardOffset)
        let halfCard = SidebarPeekMetrics.cardWidth / 2
        let lower = halfCard + Self.edgeInset
        let upper = containerWidth - halfCard - Self.edgeInset
        guard lower <= upper else { return rawCenter }
        return min(max(rawCenter, lower), upper)
    }

    private func clampedCenterY(containerHeight: CGFloat, overlayOriginY: CGFloat) -> CGFloat {
        let center = model.anchorY - overlayOriginY + model.tileHeight / 2
        // Until the card has measured its height, place it raw (corrected next frame).
        guard cardHeight > 0, containerHeight > 0 else { return center }
        let halfCard = cardHeight / 2
        let lower = halfCard + Self.edgeInset
        let upper = containerHeight - halfCard - Self.edgeInset
        guard lower <= upper else { return center }
        return min(max(center, lower), upper)
    }

    /// The group roster card anchors its TOP edge to the header instead of
    /// centering on it (unlike `clampedCenterY`) — the collapsed header is a
    /// thin 26pt row, so centering a multi-row card on it reads as floating
    /// disconnected from what triggered it; top-aligning reads like an
    /// ordinary dropdown expanding from its invoker (eD, 2026-07-13).
    private func clampedTopAlignedY(containerHeight: CGFloat, overlayOriginY: CGFloat) -> CGFloat {
        let top = model.anchorY - overlayOriginY
        // `.position` sets the view's CENTER, so the top-aligned target
        // center is the top edge plus half the card's own height. Before
        // the card has measured its real height, estimate using the
        // trigger element's own height rather than the raw top — using
        // `top` directly here would make `.position` treat it as the
        // card's CENTER, visually overshooting upward by half the card's
        // eventual height until the next frame corrects it.
        guard cardHeight > 0, containerHeight > 0 else { return top + model.tileHeight / 2 }
        let halfCard = cardHeight / 2
        let center = top + halfCard
        let lower = halfCard + Self.edgeInset
        let upper = containerHeight - halfCard - Self.edgeInset
        guard lower <= upper else { return center }
        return min(max(center, lower), upper)
    }
}

/// Geometry of the collapsed-rail hover peek card. The card renders as a
/// `ContentView` overlay above the split (see `SidebarPeekModel`); these place
/// its leading edge just right of the rail.
enum SidebarPeekMetrics {
    /// Horizontal gap between the hovered row's right edge and the card's
    /// leading edge.
    static let cardGap: CGFloat = AwSpacing.overlayGap
    static let cardWidth: CGFloat = 240
    /// Beyond this many rows a peek card's list scrolls instead of growing
    /// the card past the window — shared by the multi-pane card and the
    /// group-roster card so both cap at the same visual height.
    static let maxVisibleRows = 5
    static let rowHeight: CGFloat = 30
}
