/// Tracks `AVPlayerViewController`'s transport bar visibility on tvOS and decides whether a
/// Menu (Back) press that AVKit did not handle should be absorbed instead of leaving the player.
///
/// When `AVPlayerViewController` is embedded in a container view controller (as
/// `EnhancedPlayerView` does), AVKit's own dismissal recognizer stays off, so nothing orders
/// AVKit's control-closing recognizers ahead of an enclosing `NavigationStack`, sheet or
/// full-screen presentation's Menu recognizer. A Menu guard recognizer on `PlayerHostViewController`
/// sits between AVKit's single-tap Menu recognizers and strict ancestor Menu recognizers:
/// - While a presented overlay or the transport bar is visible (playing or paused), it yields
///   to AVKit's own recognizers first and absorbs any unhandled Menu press instead of leaving
///   playback.
/// - Once a hide transition begins, `isTransportBarVisible` clears immediately so pressing Back
///   as the UI closes exits playback cleanly without locking during the fade-out animation.
struct MenuDismissalGuard: Sendable {
    private(set) var isTransportBarVisible = false

    /// Records the start of a transport bar visibility transition.
    mutating func beginTransportBarTransition(visible: Bool) {
        isTransportBarVisible = visible
    }

    /// Resets transient transport bar state when the host view leaves the screen.
    mutating func reset() {
        isTransportBarVisible = false
    }

    /// Whether a Menu press that AVKit did not handle should be absorbed instead of leaving the
    /// player.
    func shouldAbsorbMenuPress(hasPresentedOverlay: Bool) -> Bool {
        hasPresentedOverlay || isTransportBarVisible
    }
}
