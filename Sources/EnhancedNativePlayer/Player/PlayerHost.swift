#if canImport(UIKit) && !os(watchOS)
import AVFoundation
import UIKit

/// What `EnhancedPlayer` is shown in: with the system controls (`PlayerHostViewController`)
/// or without any (`VideoHostViewController`). Its window is what display matching needs.
@MainActor
protocol PlayerHost: UIViewController {
    /// The view whose layers hold the `AVPlayerLayer`.
    var playerView: UIView { get }
    /// Above the picture and below any controls, always the player's size: where PGS and ASS
    /// subtitles are drawn.
    var overlayView: UIView? { get }
    /// Whether AVKit's controls are there, which also run Now Playing.
    var hasSystemControls: Bool { get }
    /// Whether the player runs Now Playing itself.
    var publishesNowPlaying: Bool { get }
    func setPlayer(_ player: AVPlayer?)
    /// Which subtitle languages the system's menu lists; nil lists all.
    func setMenuSubtitleLanguages(_ languages: [String]?)
}

extension UIViewController {
    /// Adds `child` below everything else in the view, always the view's size.
    func embed(_ child: UIViewController) {
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(child.view, at: 0)
        child.didMove(toParent: self)
    }

    /// While disappearing: whether this controller, or one it is in or presented from, is
    /// being dismissed, popped or removed, rather than covered.
    var isLeavingHierarchy: Bool {
        sequence(first: self) { $0.parent ?? $0.presentingViewController }
            .contains { $0.isBeingDismissed || $0.isMovingFromParent }
    }
}
#endif
