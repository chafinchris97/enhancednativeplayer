#if canImport(UIKit) && !os(watchOS)
import AVFoundation
import SwiftUI
import UIKit

/// Shows an `EnhancedPlayer`'s picture and subtitles and nothing else: no controls and no
/// `AVPlayerViewController`. For an app that draws its own. In UIKit, use
/// `EnhancedVideoViewController`.
///
/// ```swift
/// EnhancedVideoView(player)
///     .ignoresSafeArea()
///     .overlay { MyControls(player: player) }
///     .task(id: media) {
///         try? await player.load(media)
///         player.play()
///     }
/// ```
///
/// Everything else is as with `EnhancedPlayerView`: showing the view opens the loaded media,
/// going away ends its session, and the display mode, HDR fallback and every subtitle format
/// work the same. The view takes no focus and handles no button of the Siri Remote; what they
/// do is up to the controls, through SwiftUI's `focusable()`, `onPlayPauseCommand`,
/// `onMoveCommand` and `onExitCommand`.
public struct EnhancedVideoView: View {
    private let player: EnhancedPlayer
    private let publishesNowPlaying: Bool

    /// - Parameter publishesNowPlaying: Whether the player fills in the system's Now Playing
    ///   info from the loaded `EnhancedMedia` and answers its play, pause, skip and position
    ///   commands, as the system controls do. Pass false when the app does that itself.
    public init(_ player: EnhancedPlayer, publishesNowPlaying: Bool = true) {
        self.player = player
        self.publishesNowPlaying = publishesNowPlaying
    }

    public var body: some View {
        VideoRepresentable(player: player, publishesNowPlaying: publishesNowPlaying)
            // The UIKit view takes no touches, so gestures put on this view need a shape.
            .contentShape(Rectangle())
    }
}

private struct VideoRepresentable: UIViewControllerRepresentable {
    let player: EnhancedPlayer
    let publishesNowPlaying: Bool

    func makeUIViewController(context: Context) -> VideoHostViewController {
        VideoHostViewController(player: player, publishesNowPlaying: publishesNowPlaying)
    }

    func updateUIViewController(_ controller: VideoHostViewController, context: Context) {
        controller.show(player, publishesNowPlaying: publishesNowPlaying)
    }

    static func dismantleUIViewController(_ controller: VideoHostViewController, coordinator: ()) {
        controller.dismantle()
    }
}

/// Holds a bare `AVPlayerLayer` and, above it, the overlay PGS and ASS subtitles are drawn in.
@MainActor
final class VideoHostViewController: UIViewController, PlayerHost {
    private let layerView = PlayerLayerView()
    private let overlay = UIView()
    private var player: EnhancedPlayer
    private(set) var publishesNowPlaying: Bool

    init(player: EnhancedPlayer, publishesNowPlaying: Bool) {
        self.player = player
        self.publishesNowPlaying = publishesNowPlaying
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var playerView: UIView { layerView }
    var overlayView: UIView? { overlay }
    var hasSystemControls: Bool { false }

    func setPlayer(_ player: AVPlayer?) {
        layerView.playerLayer.player = player
    }

    func setMenuSubtitleLanguages(_ languages: [String]?) {}

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        layerView.playerLayer.videoGravity = .resizeAspect
        for subview in [layerView, overlay] {
            subview.frame = view.bounds
            subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(subview)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        player.attach(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // A full-screen sheet the app's controls put up, such as a track picker, covers the
        // video; it isn't left, and the display stays in its mode.
        if let presentedViewController, !presentedViewController.isBeingDismissed { return }
        player.willLeave(self)
    }

    func show(_ player: EnhancedPlayer, publishesNowPlaying: Bool) {
        let changed = publishesNowPlaying != self.publishesNowPlaying
        self.publishesNowPlaying = publishesNowPlaying
        if player !== self.player {
            self.player.detach(self)
            self.player = player
        } else if !changed {
            return
        }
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

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
#endif
