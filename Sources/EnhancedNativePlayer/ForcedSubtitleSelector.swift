@preconcurrency import AVFoundation
import Logging

/// Keeps the forced subtitle track for the selected audio's language on whenever no other
/// track is. AVPlayer matches FORCED renditions on the audio's LANGUAGE and the audio renditions
/// carry none, so the selection is made by hand: once the item is ready to play, and after that
/// whenever subtitles are turned off, or the audio changes while a forced track is on. A regular
/// track is left alone, and so is a forced one chosen through the API until the audio changes.
/// Nothing is selected while the item loads: a selection change then can leave AVPlayer without its track list (no Dolby Vision profile, no video info) until a seek.
///
/// AVPlayer's automatic selection criteria are on, but they don't override an explicit
/// selection: it is the player's starting tracks and whatever is selected here,
/// through the API or by the user after that. A forced track leaves the caption display type alone.
@MainActor
final class ForcedSubtitleSelector {
    private let session: EnhancedPlaybackSession
    private let logger: Logger
    private weak var player: AVPlayer?
    private var observer: NSObjectProtocol?
    private var audioName: String?
    private var task: Task<Void, Never>?
    private var isReady = false
    /// The forced track chosen through the API, on instead of the audio's until the audio
    /// changes, a regular track is selected or subtitles are turned off through the API. Kept
    /// because AVPlayer drops the selection when the caption display type changes.
    private var chosen: String?

    init(session: EnhancedPlaybackSession, player: AVPlayer, item: AVPlayerItem) {
        self.session = session
        logger = session.logger.category(.subtitles)
        self.player = player
        observer = NotificationCenter.default.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update(item) }
        }
    }

    /// Called when `item` is ready to play: the first selection is made from here on.
    func itemIsReady(_ item: AVPlayerItem) {
        guard !isReady else { return }
        isReady = true
        update(item)
    }

    /// Called when a subtitle track, or nil for off, is selected through the API.
    func choose(_ name: String?) {
        chosen = name.flatMap { session.isForcedSubtitle(named: $0) ? $0 : nil }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        task?.cancel()
    }

    private func update(_ item: AVPlayerItem) {
        guard isReady else { return }
        task?.cancel()
        task = Task { [weak self] in
            // The groups only exist once the master playlist has been read.
            guard let audible = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                  let legible = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  let self, !Task.isCancelled
            else { return }
            let selection = item.currentMediaSelection
            let current = selection.selectedMediaOption(in: legible)?.renditionName
            guard let audio = selection.selectedMediaOption(in: audible)?.renditionName else { return }
            if let audioName, audioName != audio { self.chosen = nil }
            self.audioName = audio
            if let current, !self.session.isForcedSubtitle(named: current) {
                self.chosen = nil
                return
            }
            let wanted = self.chosen ?? self.session.forcedSubtitleName(forAudioNamed: audio)
            guard wanted != current else { return }
            let option = wanted.flatMap { name in legible.options.first { $0.renditionName == name } }
            logger.info("Forced subtitles for \(audio): \(option?.renditionName ?? "none")")
            item.select(option, in: legible)
        }
    }
}
