#if canImport(UIKit) && !os(watchOS)
import AVFoundation
import MediaPlayer
import UIKit

/// The system's Now Playing info and remote commands for a player shown without
/// `AVPlayerViewController`, which otherwise does this itself.
@MainActor
final class NowPlaying {
    enum Command: Sendable {
        case play
        case pause
        case skip(TimeInterval)
        /// Seconds on the player item's clock.
        case seek(TimeInterval)
    }

    private nonisolated static let skipInterval: TimeInterval = 10
    private let session: MPNowPlayingSession
    private var targets: [(command: MPRemoteCommand, target: Any)] = []

    init(player: AVPlayer, handler: @escaping @MainActor @Sendable (Command) -> Void) {
        session = MPNowPlayingSession(players: [player])
        // Position, duration and rate come from the player, the rest from `nowPlayingInfo` on its item.
        session.automaticallyPublishesNowPlayingInfo = true
        let center = session.remoteCommandCenter
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipInterval)]
        // No togglePlayPause: play and pause do no harm if the app's own controls have
        // already answered the same press, and a second toggle would undo the first.
        add(center.playCommand, handler) { _ in .play }
        add(center.pauseCommand, handler) { _ in .pause }
        add(center.skipForwardCommand, handler) { .skip(($0 as? MPSkipIntervalCommandEvent)?.interval ?? Self.skipInterval) }
        add(center.skipBackwardCommand, handler) { .skip(-(($0 as? MPSkipIntervalCommandEvent)?.interval ?? Self.skipInterval)) }
        add(center.changePlaybackPositionCommand, handler) { ($0 as? MPChangePlaybackPositionCommandEvent).map { .seek($0.positionTime) } }
        session.becomeActiveIfPossible()
    }

    func stop() {
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        session.automaticallyPublishesNowPlayingInfo = false
        session.nowPlayingInfoCenter.nowPlayingInfo = nil
    }

    private func add(
        _ command: MPRemoteCommand,
        _ handler: @escaping @MainActor @Sendable (Command) -> Void,
        _ parse: @escaping @Sendable (MPRemoteCommandEvent) -> Command?
    ) {
        command.isEnabled = true
        // Which thread commands arrive on isn't documented.
        let target = command.addTarget { @Sendable event in
            guard let parsed = parse(event) else { return .commandFailed }
            Task { @MainActor in handler(parsed) }
            return .success
        }
        targets.append((command, target))
    }

    /// What `AVPlayerItem.nowPlayingInfo` takes.
    static func info(_ metadata: PlayerMetadata?, artwork: Data?) -> [String: Any] {
        var info: [String: Any] = [MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue]
        info[MPMediaItemPropertyTitle] = metadata?.title
        info[MPMediaItemPropertyArtist] = metadata?.subtitle
        info[MPMediaItemPropertyGenre] = metadata?.genre
        info[MPMediaItemPropertyReleaseDate] = metadata?.releaseDate
        if let image = artwork.flatMap(UIImage.init) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
        }
        return info
    }
}
#endif
