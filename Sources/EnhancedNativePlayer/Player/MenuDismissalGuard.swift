/// Tracks whether `AVPlayerViewController`'s playback UI is open on tvOS and decides whether
/// a Menu (Back) press that AVKit failed to handle should be absorbed instead of leaving the
/// player.
///
/// When `AVPlayerViewController` is embedded in a container view controller (as
/// `EnhancedPlayerView` does), AVKit has two failure modes:
///
/// 1. `AVPlayerViewController` is neither the directly presented view controller nor the
///    navigation controller's top view controller, so its own dismissal recognizer stays off
///    and never orders AVKit's control-closing recognizers ahead of the enclosing
///    `NavigationStack`, sheet or full-screen cover's Menu recognizer.
/// 2. After navigating submenus (for example, pausing while a context menu is open, or focus
///    landing outside the controls view on dismissal), AVKit can decline to handle Menu even
///    while the transport bar is still on screen.
///
/// A Menu recognizer on the host view sits between AVKit's recognizers and the enclosing
/// presentation's Menu recognizer: it yields to every Menu recognizer inside the player, and
/// absorbs the press when none of them handles it while the playback UI is open.
struct MenuDismissalGuard: Sendable {
    private(set) var isTransportBarVisible = false
    private var transitionID = 0
    /// The transport bar transition for which a leaked Menu press was already absorbed while
    /// playback was not running. While playing, the transport bar auto-hides so absorbing can
    /// never trap the user; while paused, loading or ended, letting a second unconsumed Back
    /// press through avoids trapping the user if AVKit refuses to hide the transport bar.
    private var absorbedWhileNotPlayingTransitionID: Int?

    /// Records the start of a transport bar visibility transition. Returns a token to pass to
    /// `finishTransportBarTransition(_:visible:)` when the transition animation finishes.
    @discardableResult
    mutating func beginTransportBarTransition(visible: Bool) -> Int {
        transitionID += 1
        absorbedWhileNotPlayingTransitionID = nil
        if visible {
            isTransportBarVisible = true
        }
        return transitionID
    }

    /// Completes the transport bar visibility transition identified by `token`. Stale tokens
    /// from transitions superseded by a newer one are ignored.
    mutating func finishTransportBarTransition(_ token: Int, visible: Bool) {
        guard token == transitionID else { return }
        isTransportBarVisible = visible
    }

    /// Whether a Menu press that AVKit did not handle should be absorbed instead of reaching
    /// the enclosing presentation.
    func shouldAbsorbMenuPress(hasPresentedOverlay: Bool, isPlaying: Bool) -> Bool {
        if hasPresentedOverlay { return true }
        guard isTransportBarVisible else { return false }
        if isPlaying { return true }
        return absorbedWhileNotPlayingTransitionID != transitionID
    }

    /// Records that a leaked Menu press was absorbed.
    mutating func didAbsorbMenuPress(hasPresentedOverlay: Bool, isPlaying: Bool) {
        guard !hasPresentedOverlay, !isPlaying else { return }
        absorbedWhileNotPlayingTransitionID = transitionID
    }
}
