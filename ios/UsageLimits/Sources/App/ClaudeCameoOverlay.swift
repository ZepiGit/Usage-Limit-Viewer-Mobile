import SwiftUI
import UsageLimitsKit

private struct ClaudeCameoViewportKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let bounds = nextValue() { value = bounds }
    }
}

extension View {
    /// Use Overview's actual viewport rather than guessing the tab bar and safe-area heights.
    func claudeCameoViewport(visible: Bool) -> some View {
        anchorPreference(key: ClaudeCameoViewportKey.self, value: .bounds) { visible ? $0 : nil }
    }
}

private extension ClaudeCameoVariant {
    var isWalk: Bool { self == .walkLeftToRight || self == .walkRightToLeft }
    var duration: TimeInterval { isWalk ? 3.9 : 2.5 }
}

struct ClaudeCameoOverlay: ViewModifier {
    @State private var state = ClaudeCameoState()
    @State private var hasViewport = false
    @ObservedObject var playback: HoorayPlayback
    let visible: Bool
    let animateFigure: Bool
    let openingClaimed: () -> Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.usageAppearance) private var appearance
    @Environment(\.providerIconChoices) private var iconChoices
    @ReducesMotion private var reduceMotion

    // ContinuousClock counts time asleep towards the cooldown, unlike system uptime.
    private static let origin = ContinuousClock.Instant.now
    private var now: TimeInterval { Self.origin.duration(to: .now) / .seconds(1) }

    func body(content: Content) -> some View {
        let gate = ClaudeCameoState.Gate(phase: scenePhase.openingPhase,
            visible: visible && !playback.presentation.isPendingOrPlaying,
            motionAllowed: !reduceMotion, animateFigure: animateFigure)
        content
            .onAppear { update(gate) }
            .onChange(of: gate) { update($0) }
            .onDisappear { state.stop(now: now) }
            .overlayPreferenceValue(ClaudeCameoViewportKey.self) { viewport in
                if let variant = state.selected, gate.phase == .active, gate.visible,
                   gate.motionAllowed, gate.animateFigure {
                    let activation = state.activation
                    GeometryReader { geometry in
                        if let viewport, let start = state.startedAt {
                            let bounds = geometry[viewport].intersection(CGRect(origin: .zero, size: geometry.size))
                            if !bounds.isNull && !bounds.isEmpty {
                                TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                                    figure(variant, in: bounds.size, elapsed: now - start)
                                }
                                .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
                                .clipShape(Rectangle())
                                .offset(x: bounds.origin.x, y: bounds.origin.y)
                            }
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onAppear { hasViewport = viewport != nil }
                    .onChange(of: viewport != nil) { hasViewport = $0 }
                    .task(id: activation) { await play(variant, activation: activation) }
                }
            }
    }

    private func update(_ gate: ClaudeCameoState.Gate) {
        state.update(gate, now: now, roll: Int.random(in: 0..<100))
    }

    private func play(_ variant: ClaudeCameoVariant, activation: Int) async {
        defer {
            if state.activation == activation { state.stop(now: now) }
        }
        do {
            try await Task.sleep(for: .milliseconds(600))
            // A sheet or a late Hooray claim takes precedence over the delayed cameo.
            guard !Task.isCancelled, state.activation == activation, hasViewport,
                  openingClaimed(), !playback.presentation.isPendingOrPlaying else { return }
            state.start(now: now)
            try await Task.sleep(for: .seconds(variant.duration))
        } catch { return }
    }

    private func figure(_ variant: ClaudeCameoVariant, in viewport: CGSize, elapsed: TimeInterval) -> some View {
        let size: CGFloat = 56
        let position = placement(variant, in: viewport, size: size, elapsed: elapsed)
        let monochrome = iconChoices[ProviderID.claude.rawValue] == "claudecode"
        return ClaudeCodeCanvas(mood: variant.isWalk ? .working : .idle, size: size,
            ink: monochrome ? appearance.colors.ink : UsageColors.data,
            elapsed: elapsed, amplitude: 0.7, still: false)
            .scaleEffect(CGSize(width: variant == .walkRightToLeft ? -1 : 1, height: 1))
            .rotationEffect(Angle.degrees(position.rotation))
            .offset(x: position.x, y: position.y)
    }

    private func placement(_ variant: ClaudeCameoVariant, in viewport: CGSize, size: CGFloat,
                           elapsed: TimeInterval) -> (x: CGFloat, y: CGFloat, rotation: Double) {
        if variant.isWalk {
            let progress = CGFloat(min(1, elapsed / variant.duration))
            let x = (viewport.width + size) * (variant == .walkRightToLeft ? 1 - progress : progress) - size
            let step = CGFloat(1 - cos(elapsed * 8 * .pi)) * 1.25
            return (x, viewport.height - size - step, 0)
        }

        // Half a second to enter and leave, with a single quick look during the hold.
        let t = CGFloat(max(0, min(1, min(elapsed, variant.duration - elapsed) / 0.5)))
        let reveal = t * t * (3 - 2 * t)
        let look = CGFloat(sin(min(1, max(0, (elapsed - 1.7) / 0.3)) * .pi)) * 3
        if variant == .peekBottom {
            return (viewport.width * 2 / 3 - size / 2, viewport.height - size * 0.6 * reveal - look, 0)
        }
        let inset = size * 0.55 * reveal
        let y = viewport.height * 0.6 - size / 2 - look
        return variant == .peekLeft ? (inset - size, y, 12) : (viewport.width - inset, y, -12)
    }
}
