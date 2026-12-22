#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Shows an `EnhancedPlayer`'s picture and subtitles and nothing else, as `EnhancedVideoView`
/// does in SwiftUI: no controls and no `AVPlayerViewController`. For a UIKit app that draws
/// its own.
///
/// Put the controls in its `view`, which holds the video at the bottom, or add it as a child
/// of the controller that has them:
///
/// ```swift
/// let video = EnhancedVideoViewController(player: player)
/// addChild(video)
/// video.view.frame = view.bounds
/// video.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
/// view.insertSubview(video.view, at: 0)
/// video.didMove(toParent: self)
/// ```
///
/// Opens and ends the session as `EnhancedPlayerViewController` does. The picture takes no
/// touches or focus and handles no button of the Siri Remote; that is up to the controls,
/// through UIKit's focus engine, gesture recognizers and `pressesBegan(_:with:)`.
@MainActor
public final class EnhancedVideoViewController: UIViewController {
    /// The player showing. Setting another ends the session of the one before.
    public var player: EnhancedPlayer {
        didSet { host.show(player, publishesNowPlaying: publishesNowPlaying) }
    }

    /// Whether the player fills in the system's Now Playing info from the loaded
    /// `EnhancedMedia` and answers its play, pause, skip and position commands, as the system
    /// controls do. Set to false when the app does that itself.
    public var publishesNowPlaying: Bool {
        didSet { host.show(player, publishesNowPlaying: publishesNowPlaying) }
    }

    private let host: VideoHostViewController
    private var wasRemovedFromParent = false

    public init(player: EnhancedPlayer, publishesNowPlaying: Bool = true) {
        self.player = player
        self.publishesNowPlaying = publishesNowPlaying
        host = VideoHostViewController(player: player, publishesNowPlaying: publishesNowPlaying)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        // See `EnhancedPlayerViewController`.
        let host = host
        Task { @MainActor in host.leave() }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        embed(host)
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if wasRemovedFromParent || isLeavingHierarchy { host.leave() }
    }

    public override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        wasRemovedFromParent = parent == nil
        // See `EnhancedPlayerViewController`.
        if parent == nil, viewIfLoaded?.window == nil { host.leave() }
    }
}
#endif
