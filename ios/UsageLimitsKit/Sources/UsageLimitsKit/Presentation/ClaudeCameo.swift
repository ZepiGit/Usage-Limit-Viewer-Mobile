import Foundation

public enum ClaudeCameoVariant: String, Sendable {
    case peekLeft, peekRight, peekBottom, walkLeftToRight, walkRightToLeft

    /// One roll in 0...99 per foreground. The cooldown starts when the last cameo ended.
    public static func decide(roll: Int, coldStart: Bool, motionAllowed: Bool, animateFigure: Bool,
                              minutesSinceLast: Int?) -> Self? {
        guard !coldStart, motionAllowed, animateFigure, (0..<20).contains(roll) else { return nil }
        if let minutesSinceLast, minutesSinceLast < 20 { return nil }
        switch roll % 5 {
        case 0: return .peekLeft
        case 1: return .peekRight
        case 2: return .peekBottom
        case 3: return .walkLeftToRight
        default: return .walkRightToLeft
        }
    }
}

/// Times are seconds on the same monotonic clock, including time spent in the background.
public struct ClaudeCameoState: Sendable {
    public struct Gate: Equatable, Sendable {
        public let phase: AppOpeningCoordinator.Phase
        public let visible: Bool
        public let motionAllowed: Bool
        public let animateFigure: Bool

        public init(phase: AppOpeningCoordinator.Phase, visible: Bool, motionAllowed: Bool, animateFigure: Bool) {
            self.phase = phase
            self.visible = visible
            self.motionAllowed = motionAllowed
            self.animateFigure = animateFigure
        }
    }

    public private(set) var activation = 0
    public private(set) var selected: ClaudeCameoVariant?
    public private(set) var startedAt: TimeInterval?
    private var lastEndedAt: TimeInterval?
    private var needsOpening = true

    public init() {}

    /// A transient inactive interruption stops the figure but doesn't earn another roll.
    public mutating func update(_ gate: Gate, now: TimeInterval, roll: @autoclosure () -> Int) {
        if gate.phase == .background { needsOpening = true }
        if gate.phase != .active || !gate.visible || !gate.motionAllowed || !gate.animateFigure {
            stop(now: now)
        }
        guard gate.phase == .active, needsOpening else { return }
        needsOpening = false
        activation += 1
        guard gate.visible else { return }
        let minutes = lastEndedAt.map { Int((now - $0) / 60) }
        selected = ClaudeCameoVariant.decide(roll: roll(), coldStart: activation == 1,
            motionAllowed: gate.motionAllowed, animateFigure: gate.animateFigure,
            minutesSinceLast: minutes)
    }

    public mutating func start(now: TimeInterval) {
        guard selected != nil, startedAt == nil else { return }
        startedAt = now
    }

    /// Cancelling a visible cameo starts cooldown; cancelling during the opening delay does not.
    public mutating func stop(now: TimeInterval) {
        if startedAt != nil { lastEndedAt = now }
        startedAt = nil
        selected = nil
    }
}
