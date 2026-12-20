import Testing
@testable import EnhancedNativePlayer

struct MenuDismissalGuardTests {
    @Test func allowsDismissalWhenUIIsClosed() {
        let guardState = MenuDismissalGuard()
        #expect(!guardState.isTransportBarVisible)
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }

    @Test func absorbsWheneverTransportBarIsVisible() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)

        #expect(guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }

    @Test func staysOpenDuringHideAnimationUntilCompletion() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)
        let hideToken = guardState.beginTransportBarTransition(visible: false)

        #expect(guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))

        guardState.finishTransportBarTransition(hideToken, visible: false)
        #expect(!guardState.isTransportBarVisible)
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }

    @Test func ignoresStaleHideCompletionWhenBarShowsAgain() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)
        let hideToken = guardState.beginTransportBarTransition(visible: false)
        guardState.beginTransportBarTransition(visible: true)

        // The earlier hide animation finishes after a newer show started.
        guardState.finishTransportBarTransition(hideToken, visible: false)
        #expect(guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }

    @Test func absorbsWhenPresentedOverlayIsOpenEvenIfTransportBarIsHidden() {
        let guardState = MenuDismissalGuard()
        #expect(!guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: true))
    }
}
