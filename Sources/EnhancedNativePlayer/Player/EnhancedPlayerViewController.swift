#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Shows an `EnhancedPlayer` with the system player controls in a UIKit app, as
/// `EnhancedPlayerView` does in SwiftUI. `EnhancedVideoViewController` shows it without any,
/// for an app that draws its own.
///
/// ```swift
/// let player = EnhancedPlayer()
/// player.load(media)
/// player.play()
/// present(EnhancedPlayerViewController(player: player), animated: true)
/// ```
///
/// Present it, push it, make it a window's root or add it as a child. Appearing opens the
/// loaded media. Its session ends when it, or a container it is in, is dismissed, popped or
/// removed from its parent, and at the latest when it is deallocated. Covering it, with a
/// pushed controller or another tab, doesn't end the session or pause; call `pause()` or
/// `stop()` for that. An awaited `load` still waiting for the file to open when the session
/// ends throws `CancellationError`.
@MainActor
public final class EnhancedPlayerViewController: UIViewController {
    /// The player showing. Setting another ends the session of the one before.
    public var player: EnhancedPlayer {
        didSet { host.show(player) }
    }

    private let host: PlayerHostViewController
    private var wasRemovedFromParent = false

    public init(player: EnhancedPlayer) {
        self.player = player
        host = PlayerHostViewController(player: player)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        // For the ways out UIKit doesn't report, such as being popped from under another
        // controller or a window getting a new root.
        let host = host
        Task { @MainActor in host.leave() }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        embed(host)
    }

    #if os(tvOS)
    public override var preferredFocusEnvironments: [any UIFocusEnvironment] { [host] }
    #endif

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if wasRemovedFromParent || isLeavingHierarchy { host.leave() }
    }

    public override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        wasRemovedFromParent = parent == nil
        // The view was taken out first; otherwise `viewDidDisappear` is still to come, or
        // the controller is only changing parents.
        if parent == nil, viewIfLoaded?.window == nil { host.leave() }
    }
}
#endif
