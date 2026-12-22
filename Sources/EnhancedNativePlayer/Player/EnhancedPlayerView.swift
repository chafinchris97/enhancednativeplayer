#if canImport(UIKit) && !os(watchOS)
import AVKit
import SwiftUI
import UIKit

/// Shows an `EnhancedPlayer` with the system player controls, the way `VideoPlayer` shows an `AVPlayer`.
/// `EnhancedVideoView` shows it without any, for an app that draws its own. In UIKit, use
/// `EnhancedPlayerViewController`.
///
/// ```swift
/// EnhancedPlayerView(player)
///     .ignoresSafeArea()
///     .task(id: media) {
///         try? await player.load(media)
///         player.play()
///     }
/// ```
///
/// What the info panel, Now Playing and the chapter list show comes from the loaded
/// `EnhancedMedia`. Showing the view opens the loaded media and going away ends its session,
/// wherever the view is: a full-screen cover, a sheet, a navigation push or a whole window.
///
/// Keep the player in `@State` (or in a model that outlives the view). A player created anew
/// each time the parent's body runs would start a new session each time.
public struct EnhancedPlayerView: View {
    private let player: EnhancedPlayer

    public init(_ player: EnhancedPlayer) {
        self.player = player
    }

    public var body: some View {
        PlayerRepresentable(player: player)
    }
}

private struct PlayerRepresentable: UIViewControllerRepresentable {
    let player: EnhancedPlayer

    func makeUIViewController(context: Context) -> PlayerHostViewController {
        PlayerHostViewController(player: player)
    }

    func updateUIViewController(_ controller: PlayerHostViewController, context: Context) {
        controller.show(player)
    }

    static func dismantleUIViewController(_ controller: PlayerHostViewController, coordinator: ()) {
        controller.dismantle()
    }
}

/// Embeds `AVPlayerViewController`, which must not be subclassed, and tells the player when
/// it is on screen. Its window is what display matching needs, and its overlay is where PGS
/// and ASS subtitles are drawn.
@MainActor
final class PlayerHostViewController: UIViewController, PlayerHost {
    let playerViewController = AVPlayerViewController()
    private var player: EnhancedPlayer
    #if os(tvOS)
    private var menuGuard = MenuDismissalGuard()
    private let menuGuardRecognizer = UITapGestureRecognizer()
    private var isGuardingMenuResponderPress = false
    private var isSwallowingMenuResponderPress = false
    private var didGuardCurrentMenuPress = false
    private var isLeaving = false
    #endif

    init(player: EnhancedPlayer) {
        self.player = player
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        #if os(tvOS)
        // The player sets the display criteria itself, and waits for the switch before playing.
        playerViewController.appliesPreferredDisplayCriteriaAutomatically = false
        playerViewController.delegate = self
        #endif
        addChild(playerViewController)
        playerViewController.view.frame = view.bounds
        playerViewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(playerViewController.view)
        playerViewController.didMove(toParent: self)
        #if os(tvOS)
        menuGuardRecognizer.allowedTouchTypes = []
        menuGuardRecognizer.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        menuGuardRecognizer.addTarget(self, action: #selector(handleGuardedMenuPress))
        menuGuardRecognizer.delegate = self
        view.addGestureRecognizer(menuGuardRecognizer)
        #endif
    }

    var playerView: UIView { playerViewController.view }
    var overlayView: UIView? { playerViewController.contentOverlayView }
    var hasSystemControls: Bool { true }
    var publishesNowPlaying: Bool { false }

    func setPlayer(_ player: AVPlayer?) {
        playerViewController.player = player
    }

    func setMenuSubtitleLanguages(_ languages: [String]?) {
        #if os(tvOS)
        playerViewController.allowedSubtitleOptionLanguages = languages
        #endif
    }

    #if os(tvOS)
    override var preferredFocusEnvironments: [any UIFocusEnvironment] {
        [playerViewController]
    }

    private var activePresentedOverlay: UIViewController? {
        playerViewController.presentedViewController ?? presentedViewController
    }

    private var shouldAbsorbMenuPress: Bool {
        menuGuard.shouldAbsorbMenuPress(hasPresentedOverlay: activePresentedOverlay != nil)
    }

    private var focusedItemDescription: String {
        let focusedItem = view.window?.windowScene?.focusSystem?.focusedItem
        if let focusedView = focusedItem as? UIView {
            let inPlayer = focusedView.isDescendant(of: playerViewController.view)
            return "\(type(of: focusedView))(inPlayer: \(inPlayer))"
        }
        if let focusedItem {
            return "\(type(of: focusedItem))(inPlayer: false)"
        }
        return "nil"
    }

    /// Whether focus is missing or parked on our host/enclosing container rather than inside
    /// `playerViewController` or a sibling overlay (such as a context menu or alert).
    private func shouldRestoreFocusToPlayer(focusedItem: (any UIFocusItem)?) -> Bool {
        guard let focusedItem else { return true }
        guard let focusedView = focusedItem as? UIView else { return false }
        if focusedView.isDescendant(of: playerViewController.view) { return false }
        return view.isDescendant(of: focusedView)
    }

    private func restoreFocusToPlayerIfNeeded(synchronously: Bool) {
        guard !isLeaving,
              !isBeingDismissed,
              !isMovingFromParent,
              activePresentedOverlay == nil,
              let focusSystem = view.window?.windowScene?.focusSystem,
              shouldRestoreFocusToPlayer(focusedItem: focusSystem.focusedItem)
        else { return }
        focusSystem.requestFocusUpdate(to: playerViewController)
        if synchronously {
            focusSystem.updateFocusIfNeeded()
        }
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        guard !isLeaving,
              activePresentedOverlay == nil,
              view.window != nil,
              shouldRestoreFocusToPlayer(focusedItem: context.nextFocusedItem)
        else { return }
        restoreFocusToPlayerIfNeeded(synchronously: false)
    }

    private func absorbMenuPress(via source: String) {
        let overlay = activePresentedOverlay
        let hasPresentedOverlay = overlay != nil
        player.logGuardedMenuPress(
            hasPresentedOverlay: hasPresentedOverlay,
            transportBarVisible: menuGuard.isTransportBarVisible,
            focused: focusedItemDescription,
            source: source
        )
        if let overlay {
            if !overlay.isBeingDismissed {
                overlay.presentingViewController?.dismiss(animated: true)
            }
        } else if let focusSystem = view.window?.windowScene?.focusSystem {
            // Defer focus recovery into `playerViewController` so we don't mutate focus
            // mid-event-dispatch. Unlike `playerViewController.setNeedsFocusUpdate()`,
            // `requestFocusUpdate(to:)` still works when focus has dropped to `nil` or
            // an enclosing container.
            focusSystem.requestFocusUpdate(to: playerViewController)
        } else {
            playerViewController.setNeedsFocusUpdate()
        }
    }

    private var canDismissEnclosingPresentation: Bool {
        if let navigationController, navigationController.viewControllers.count > 1 {
            return true
        }
        return presentingViewController != nil
    }

    /// Dismisses an enclosing navigation push or modal presentation when a `.menu` press reaches
    /// `pressesEnded` unhandled by any gesture recognizer, preventing it from walking up to
    /// `UIApplication.pressesEnded` and exiting the entire app to the Home Screen.
    private func dismissEnclosingPresentationIfPossible() -> Bool {
        if let navigationController, navigationController.viewControllers.count > 1 {
            if !isLeaving && navigationController.transitionCoordinator == nil {
                player.logFallbackMenuDismissal(
                    kind: "navigationPop",
                    focused: focusedItemDescription
                )
                navigationController.popViewController(animated: true)
            }
            return true
        }
        if let presenter = presentingViewController {
            if !isLeaving && presenter.presentedViewController?.isBeingDismissed != true {
                player.logFallbackMenuDismissal(
                    kind: "modalDismiss",
                    focused: focusedItemDescription
                )
                presenter.dismiss(animated: true)
            }
            return true
        }
        return false
    }

    @objc private func handleGuardedMenuPress() {
        guard menuGuardRecognizer.state == .ended else { return }
        didGuardCurrentMenuPress = true
        absorbMenuPress(via: "gesture")
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let menuPresses = presses.filter { $0.type == .menu }
        guard !menuPresses.isEmpty else {
            super.pressesBegan(presses, with: event)
            return
        }
        let absorb = shouldAbsorbMenuPress
        if absorb || canDismissEnclosingPresentation {
            isGuardingMenuResponderPress = absorb
            isSwallowingMenuResponderPress = true
            didGuardCurrentMenuPress = false
            // Swallow `.menu` at `pressesBegan` whenever we can dismiss or absorb it.
            // UIKit's responder chain deliverer records every responder that receives
            // `pressesBegan` and later delivers `pressesEnded` directly to each of them;
            // if `.menu` reaches `UIApplication.pressesBegan`, UIKit will invoke
            // `UIApplication.pressesEnded` and exit the app even when we swallow
            // `pressesEnded` and dismiss the modal here.
            let otherPresses = presses.subtracting(menuPresses)
            if !otherPresses.isEmpty {
                super.pressesBegan(otherPresses, with: event)
            }
        } else {
            isGuardingMenuResponderPress = false
            isSwallowingMenuResponderPress = false
            didGuardCurrentMenuPress = false
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let menuPresses = presses.filter { $0.type == .menu }
        guard !menuPresses.isEmpty, isSwallowingMenuResponderPress else {
            super.pressesChanged(presses, with: event)
            return
        }
        let otherPresses = presses.subtracting(menuPresses)
        if !otherPresses.isEmpty {
            super.pressesChanged(otherPresses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let menuPresses = presses.filter { $0.type == .menu }
        guard !menuPresses.isEmpty else {
            super.pressesEnded(presses, with: event)
            return
        }
        let wasGuarding = isGuardingMenuResponderPress
        let wasSwallowing = isSwallowingMenuResponderPress
        let alreadyHandled = didGuardCurrentMenuPress
        isGuardingMenuResponderPress = false
        isSwallowingMenuResponderPress = false
        didGuardCurrentMenuPress = false

        if wasGuarding || shouldAbsorbMenuPress {
            if !alreadyHandled {
                absorbMenuPress(via: "responder")
            }
            // Swallow `.menu` so it cannot walk up to `UIApplication.pressesEnded` and exit the app.
            let otherPresses = presses.subtracting(menuPresses)
            if !otherPresses.isEmpty {
                super.pressesEnded(otherPresses, with: event)
            }
        } else if dismissEnclosingPresentationIfPossible() || wasSwallowing {
            let otherPresses = presses.subtracting(menuPresses)
            if !otherPresses.isEmpty {
                super.pressesEnded(otherPresses, with: event)
            }
        } else {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let menuPresses = presses.filter { $0.type == .menu }
        guard !menuPresses.isEmpty else {
            super.pressesCancelled(presses, with: event)
            return
        }
        let wasSwallowing = isSwallowingMenuResponderPress
        isGuardingMenuResponderPress = false
        isSwallowingMenuResponderPress = false
        didGuardCurrentMenuPress = false
        if wasSwallowing {
            let otherPresses = presses.subtracting(menuPresses)
            if !otherPresses.isEmpty {
                super.pressesCancelled(otherPresses, with: event)
            }
        } else {
            super.pressesCancelled(presses, with: event)
        }
    }
    #endif

    #if os(tvOS)
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isLeaving = false
    }
    #endif

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The display manager belongs to the window, which viewDidLoad does not have yet.
        player.attach(self)
        #if os(tvOS)
        restoreFocusToPlayerIfNeeded(synchronously: false)
        #endif
    }

    /// Leaving starts here, while the view is still on screen. SwiftUI's navigation stack
    /// sets neither `isMovingFromParent` nor `isBeingDismissed` on a pop, and `dismantle`
    /// only comes once the view underneath is showing, so any disappearance counts.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        #if os(tvOS)
        isGuardingMenuResponderPress = false
        isSwallowingMenuResponderPress = false
        didGuardCurrentMenuPress = false
        if activePresentedOverlay == nil {
            isLeaving = true
            menuGuard.reset()
        }
        #endif
        player.willLeave(self)
    }

    /// A different player was passed to the view.
    func show(_ player: EnhancedPlayer) {
        guard player !== self.player else { return }
        self.player.detach(self)
        self.player = player
        if viewIfLoaded?.window != nil { player.attach(self) }
    }

    /// SwiftUI removed the view.
    func dismantle() {
        player.detach(self)
    }

    /// The UIKit controller around this one was removed.
    func leave() {
        player.detach(self, cancellingLoads: true)
    }
}

#if os(tvOS)
extension PlayerHostViewController: @preconcurrency AVPlayerViewControllerDelegate {
    /// A scrub or skip in the system controls: the player may move it to a nearby keyframe.
    func playerViewController(_ playerViewController: AVPlayerViewController, timeToSeekAfterUserNavigatedFrom oldTime: CMTime, to targetTime: CMTime) -> CMTime {
        player.seekTarget(afterUserNavigatedFrom: oldTime, to: targetTime)
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willTransitionToVisibilityOfTransportBar visible: Bool,
        with coordinator: any AVPlayerViewControllerAnimationCoordinator
    ) {
        menuGuard.beginTransportBarTransition(visible: visible)
        if !visible {
            coordinator.addCoordinatedAnimations(nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.menuGuard.isTransportBarVisible {
                        // Hiding the transport bar removes focus from its buttons; recover focus
                        // synchronously so an immediate Back press stays inside the player's
                        // presentation instead of falling through to `UIApplication`.
                        self.restoreFocusToPlayerIfNeeded(synchronously: true)
                    }
                }
            }
        }
    }
}

extension PlayerHostViewController: UIGestureRecognizerDelegate {
    private static let menuPressType = NSNumber(value: UIPress.PressType.menu.rawValue)

    private func isSingleTapMenuRecognizer(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let tap = recognizer as? UITapGestureRecognizer,
              tap.numberOfTapsRequired == 1
        else { return false }
        return tap.allowedPressTypes == [Self.menuPressType]
    }

    private func isSinglePressMenuRecognizer(_ recognizer: UIGestureRecognizer) -> Bool {
        guard !(recognizer is UILongPressGestureRecognizer),
              recognizer.allowedPressTypes.contains(Self.menuPressType)
        else { return false }
        if let tap = recognizer as? UITapGestureRecognizer {
            return tap.numberOfTapsRequired == 1
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === menuGuardRecognizer else { return true }
        return shouldAbsorbMenuPress
    }

    /// Yield to every single-tap Menu recognizer inside `playerViewController` while the
    /// playback UI is open so AVKit always gets first shot at closing submenus, toolbars,
    /// info panels, scrubs and the transport bar without waiting on non-tap recognizers.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === menuGuardRecognizer,
              otherGestureRecognizer !== gestureRecognizer,
              shouldAbsorbMenuPress,
              isSingleTapMenuRecognizer(otherGestureRecognizer),
              let otherView = otherGestureRecognizer.view
        else { return false }
        return otherView.isDescendant(of: playerViewController.view)
    }

    /// Hold back strict ancestor Menu recognizers (such as an enclosing `NavigationStack`,
    /// sheet, full-screen cover or SwiftUI `.onExitCommand`) while the player UI is open.
    /// Returning `false` as soon as the UI starts hiding keeps continuous recognizers like
    /// SwiftUI's `UIKitGestureRecognizer` unobstructed and lets immediate Back presses exit
    /// playback cleanly.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === menuGuardRecognizer,
              otherGestureRecognizer !== gestureRecognizer,
              shouldAbsorbMenuPress,
              isSinglePressMenuRecognizer(otherGestureRecognizer),
              let otherView = otherGestureRecognizer.view
        else { return false }
        return otherView !== view && view.isDescendant(of: otherView)
    }
}
#endif
#endif
