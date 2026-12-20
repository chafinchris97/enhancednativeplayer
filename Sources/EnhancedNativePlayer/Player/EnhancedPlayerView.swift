#if canImport(UIKit) && !os(watchOS)
import AVKit
import SwiftUI
import UIKit

/// Shows an `EnhancedPlayer` with the system player controls, the way `VideoPlayer` shows an `AVPlayer`.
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
final class PlayerHostViewController: UIViewController {
    let playerViewController = AVPlayerViewController()
    private var player: EnhancedPlayer
    #if os(tvOS)
    private var menuGuard = MenuDismissalGuard()
    private let menuGuardRecognizer = UITapGestureRecognizer()
    private var isGuardingMenuResponderPress = false
    private var didGuardCurrentMenuPress = false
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

    private func absorbMenuPress(via source: String) {
        let overlay = activePresentedOverlay
        let hasPresentedOverlay = overlay != nil
        let focusedItem = view.window?.windowScene?.focusSystem?.focusedItem
        let focusedDescription: String
        if let focusedView = focusedItem as? UIView {
            let inPlayer = focusedView.isDescendant(of: playerViewController.view)
            focusedDescription = "\(type(of: focusedView))(inPlayer: \(inPlayer))"
        } else if let focusedItem {
            focusedDescription = "\(type(of: focusedItem))(inPlayer: false)"
        } else {
            focusedDescription = "nil"
        }
        player.logGuardedMenuPress(
            hasPresentedOverlay: hasPresentedOverlay,
            transportBarVisible: menuGuard.isTransportBarVisible,
            focused: focusedDescription,
            source: source
        )
        if let overlay {
            if !overlay.isBeingDismissed {
                overlay.presentingViewController?.dismiss(animated: true)
            }
        } else {
            // Defer focus recovery inside `playerViewController` so we don't mutate focus
            // mid-event-dispatch or pull focus out to `window.rootViewController`.
            playerViewController.setNeedsFocusUpdate()
        }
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
        if shouldAbsorbMenuPress {
            isGuardingMenuResponderPress = true
            didGuardCurrentMenuPress = false
            let otherPresses = presses.subtracting(menuPresses)
            if !otherPresses.isEmpty {
                super.pressesBegan(otherPresses, with: event)
            }
        } else {
            isGuardingMenuResponderPress = false
            didGuardCurrentMenuPress = false
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let menuPresses = presses.filter { $0.type == .menu }
        guard !menuPresses.isEmpty else {
            super.pressesEnded(presses, with: event)
            return
        }
        if isGuardingMenuResponderPress || shouldAbsorbMenuPress {
            let alreadyHandled = didGuardCurrentMenuPress
            isGuardingMenuResponderPress = false
            didGuardCurrentMenuPress = false
            if !alreadyHandled {
                absorbMenuPress(via: "responder")
            }
            // Swallow `.menu` so it cannot walk up to `UIApplication.pressesEnded` and exit the app.
            let otherPresses = presses.subtracting(menuPresses)
            if !otherPresses.isEmpty {
                super.pressesEnded(otherPresses, with: event)
            }
        } else {
            didGuardCurrentMenuPress = false
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let menuPresses = presses.filter { $0.type == .menu }
        guard !menuPresses.isEmpty else {
            super.pressesCancelled(presses, with: event)
            return
        }
        let wasGuarding = isGuardingMenuResponderPress
        isGuardingMenuResponderPress = false
        didGuardCurrentMenuPress = false
        if wasGuarding {
            let otherPresses = presses.subtracting(menuPresses)
            if !otherPresses.isEmpty {
                super.pressesCancelled(otherPresses, with: event)
            }
        } else {
            super.pressesCancelled(presses, with: event)
        }
    }
    #endif

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The display manager belongs to the window, which viewDidLoad does not have yet.
        player.attach(self)
    }

    /// Leaving starts here, while the view is still on screen. SwiftUI's navigation stack
    /// sets neither `isMovingFromParent` nor `isBeingDismissed` on a pop, and `dismantle`
    /// only comes once the view underneath is showing, so any disappearance counts.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        #if os(tvOS)
        isGuardingMenuResponderPress = false
        didGuardCurrentMenuPress = false
        #endif
        player.willLeave(self)
    }

    /// A different player was passed to the view.
    func show(_ player: EnhancedPlayer) {
        guard player !== self.player else { return }
        self.player.detach(self)
        self.player = player
        if view.window != nil { player.attach(self) }
    }

    /// SwiftUI removed the view.
    func dismantle() {
        player.detach(self)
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
        let token = menuGuard.beginTransportBarTransition(visible: visible)
        if !visible {
            coordinator.addCoordinatedAnimations(nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.menuGuard.finishTransportBarTransition(token, visible: false)
                }
            }
        }
    }
}

extension PlayerHostViewController: UIGestureRecognizerDelegate {
    private static let menuPressType = NSNumber(value: UIPress.PressType.menu.rawValue)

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

    /// Yield to every single-press Menu recognizer inside `playerViewController` so AVKit
    /// closes submenus, toolbars, info panels and the transport bar normally; only catch the
    /// press if AVKit leaves it unhandled while the UI is open.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === menuGuardRecognizer,
              otherGestureRecognizer !== gestureRecognizer,
              shouldAbsorbMenuPress,
              isSinglePressMenuRecognizer(otherGestureRecognizer),
              let otherView = otherGestureRecognizer.view
        else { return false }
        return otherView.isDescendant(of: playerViewController.view)
    }

    /// Hold back only strict ancestor Menu recognizers (such as an enclosing `NavigationStack`,
    /// sheet, full-screen cover or SwiftUI `.onExitCommand`) while the player UI is open.
    /// Matching strict ancestors avoids interfering with presented overlays, context menus or
    /// sibling views, and returning `false` when the UI is closed keeps continuous recognizers
    /// like SwiftUI's `UIKitGestureRecognizer` completely unobstructed.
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
