import Testing
@testable import EnhancedNativePlayer

struct MenuDismissalGuardTests {
    @Test func allowsDismissalWhenUIIsClosed() {
        let guardState = MenuDismissalGuard()
        #expect(!guardState.isTransportBarVisible)
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true))
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: false))
    }

    @Test func absorbsWhileTransportBarIsVisibleAndPlaying() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)

        #expect(guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true))

        // While playing, the transport bar auto-hides, so repeated Menu presses stay absorbed.
        guardState.didAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true))
    }

    @Test func staysOpenDuringHideAnimationUntilCompletion() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)
        let hideToken = guardState.beginTransportBarTransition(visible: false)

        #expect(guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true))

        guardState.finishTransportBarTransition(hideToken, visible: false)
        #expect(!guardState.isTransportBarVisible)
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true))
    }

    @Test func ignoresStaleHideCompletionWhenBarShowsAgain() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)
        let hideToken = guardState.beginTransportBarTransition(visible: false)
        guardState.beginTransportBarTransition(visible: true)

        // The earlier hide animation finishes after a newer show started.
        guardState.finishTransportBarTransition(hideToken, visible: false)
        #expect(guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true))
    }

    @Test func absorbsWhenPresentedOverlayIsOpenEvenIfTransportBarIsHidden() {
        let guardState = MenuDismissalGuard()
        #expect(!guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: true, isPlaying: false))
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: true, isPlaying: true))
    }

    @Test func allowsSecondPressWhileNotPlayingIfAVKitRefusesToHideBar() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)

        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: false))
        guardState.didAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: false)

        // Still paused on the same open bar: allow the next Menu press so the user isn't trapped.
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: false))
        // If playback resumes, keep protecting while the bar is visible.
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: true))
        // Once the bar hides and opens again, protection resets.
        let hideToken = guardState.beginTransportBarTransition(visible: false)
        guardState.finishTransportBarTransition(hideToken, visible: false)
        guardState.beginTransportBarTransition(visible: true)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false, isPlaying: false))
    }
}
