@_exported import AppleShims
import Foundation

open class UIResponder {
    public init() {}
}

open class UIWindow: UIResponder {}

public enum UISceneActivationState {
    case foregroundActive, foregroundInactive, background, unattached
}

/// `Hashable`, because the real `connectedScenes` is a `Set<UIScene>` and the app filters it
/// with `compactMap { $0 as? UIWindowScene }`. Modelling it as a set of some other element
/// type made that cast "always fails", which is a warning about the shim and not the app.
open class UIScene: UIResponder, Hashable {
    public var activationState: UISceneActivationState { .foregroundActive }
    public static func == (a: UIScene, b: UIScene) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

open class UIWindowScene: UIScene {
    public var windows: [UIWindow] { [] }
    public var keyWindow: UIWindow? { nil }
}

public final class UIApplication {
    public static let significantTimeChangeNotification = Notification.Name("UIApplicationSignificantTimeChangeNotification")
    public static let shared = UIApplication()
    public var connectedScenes: Set<UIScene> { [] }
    public var supportsAlternateIcons: Bool { true }
    public var alternateIconName: String?
    @MainActor public func setAlternateIconName(_ name: String?) async throws { alternateIconName = name }
}

/// Spoken messages, for results that appear without the focus moving to them.
public enum UIAccessibility {
    public struct Notification: Sendable {
        public static let announcement = Notification()
    }
    @MainActor public static func post(notification: Notification, argument: Any?) {}
}

/// The clipboard, for the device-code sign-in.
///
/// A device code has to travel from this app to a browser on the same phone, and reading it off
/// the screen to retype it is where that flow was breaking down. SwiftUI has no clipboard of its
/// own on iOS, so the copy goes through UIKit and therefore has to exist here too.
public final class UIPasteboard {
    public static let general = UIPasteboard()
    public var string: String?
}

/// A bitmap, for the inline widget's glyph: drawn with a renderer, used as a template.
public final class UIImage: @unchecked Sendable {
    public enum RenderingMode { case automatic, alwaysOriginal, alwaysTemplate }
    public init() {}
    public func withRenderingMode(_ mode: RenderingMode) -> UIImage { self }
}

public final class UIColor {
    public static let black = UIColor()
    public func setFill() {}
}

public final class UIBezierPath {
    public init(cgPath: CGPathShim) {}
    public func fill() {}
}

public final class UIGraphicsImageRendererContext {}

public final class UIGraphicsImageRenderer {
    public init(size: CGSize) {}
    public func image(actions: (UIGraphicsImageRendererContext) -> Void) -> UIImage { UIImage() }
}

extension Image {
    public init(uiImage: UIImage) { self.init("") }
}
