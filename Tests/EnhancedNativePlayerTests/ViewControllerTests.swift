#if canImport(UIKit) && !os(watchOS)
import Testing
import UIKit
@testable import EnhancedNativePlayer

/// When the UIKit controllers open and end the session. The media's address never answers,
/// so a running session stays `.loading`. Modal presentation isn't covered: it needs a host app.
@MainActor
@Suite(.serialized)
struct ViewControllerTests {
    enum Kind: CaseIterable {
        case system, video

        @MainActor func make(_ player: EnhancedPlayer) -> UIViewController {
            switch self {
            case .system: EnhancedPlayerViewController(player: player)
            case .video: EnhancedVideoViewController(player: player)
            }
        }
    }

    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
    private let player = loadedPlayer()

    /// Not async, so `load` is the form that returns at once.
    private static func loadedPlayer() -> EnhancedPlayer {
        let player = EnhancedPlayer()
        player.load(URL(string: "http://192.0.2.1/movie.mkv")!)
        return player
    }

    private func show(_ root: UIViewController) {
        window.rootViewController = root
        window.isHidden = false
        window.layoutIfNeeded()
    }

    private func waitFor(_ status: EnhancedPlayer.Status) async -> Bool {
        for _ in 0..<60 where player.status != status { try? await Task.sleep(for: .milliseconds(50)) }
        return player.status == status
    }

    @Test(arguments: Kind.allCases) func popEndsSessionAndCoverDoesNot(kind: Kind) async {
        let navigation = UINavigationController(rootViewController: UIViewController())
        show(navigation)
        #expect(player.status == .idle)
        let controller = kind.make(player)
        navigation.pushViewController(controller, animated: false)
        #expect(await waitFor(.loading))

        navigation.pushViewController(UIViewController(), animated: false)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(player.status == .loading)
        navigation.popViewController(animated: false)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(player.status == .loading)

        navigation.popViewController(animated: false)
        #expect(await waitFor(.idle))

        // Kept and shown again, it opens again.
        navigation.pushViewController(controller, animated: false)
        #expect(await waitFor(.loading))
        navigation.popViewController(animated: false)
        #expect(await waitFor(.idle))
    }

    @Test(arguments: Kind.allCases, [true, false]) func removingChildEndsSession(kind: Kind, viewFirst: Bool) async {
        let parent = UIViewController()
        show(parent)
        let controller = kind.make(player)
        parent.embed(controller)
        #expect(await waitFor(.loading))
        controller.willMove(toParent: nil)
        if viewFirst {
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        } else {
            controller.removeFromParent()
            controller.view.removeFromSuperview()
        }
        #expect(await waitFor(.idle))
    }

    @Test(arguments: Kind.allCases) func releasingControllerEndsSession(kind: Kind) async {
        show(kind.make(player))
        #expect(await waitFor(.loading))
        window.rootViewController = UIViewController()
        #expect(await waitFor(.idle))
    }

    @Test(arguments: Kind.allCases) func removalEndsAwaitedLoad(kind: Kind) async {
        let navigation = UINavigationController(rootViewController: UIViewController())
        show(navigation)
        navigation.pushViewController(kind.make(player), animated: false)
        let load = Task { try await player.load(URL(string: "http://192.0.2.1/other.mkv")!) }
        #expect(await waitFor(.loading))
        try? await Task.sleep(for: .milliseconds(200))
        navigation.popViewController(animated: false)
        let result = await load.result
        #expect(throws: CancellationError.self) { try result.get() }
    }

    @Test func settingPlayerMovesSession() async {
        let controller = EnhancedVideoViewController(player: player)
        show(controller)
        #expect(await waitFor(.loading))
        let other = Self.loadedPlayer()
        controller.player = other
        #expect(player.status == .idle)
        #expect(other.status == .loading)
        other.stop()
    }
}
#endif
