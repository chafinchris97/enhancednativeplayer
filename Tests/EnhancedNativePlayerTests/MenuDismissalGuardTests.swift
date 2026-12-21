import Testing
@testable import EnhancedNativePlayer

struct MenuDismissalGuardTests {
    @Test func allowsDismissalWhenUIIsClosed() {
        let guardState = MenuDismissalGuard()
        #expect(!guardState.isTransportBarVisible)
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }

    @Test func absorbsWhileTransportBarIsVisible() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)

        #expect(guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }

    @Test func stopsAbsorbingImmediatelyWhenHideStarts() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)
        guardState.beginTransportBarTransition(visible: false)

        #expect(!guardState.isTransportBarVisible)
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }

    @Test func alwaysAbsorbsWhilePresentedOverlayIsOpen() {
        let guardState = MenuDismissalGuard()
        #expect(!guardState.isTransportBarVisible)
        #expect(guardState.shouldAbsorbMenuPress(hasPresentedOverlay: true))
    }

    @Test func resetClearsVisibilityState() {
        var guardState = MenuDismissalGuard()
        guardState.beginTransportBarTransition(visible: true)
        guardState.reset()

        #expect(!guardState.isTransportBarVisible)
        #expect(!guardState.shouldAbsorbMenuPress(hasPresentedOverlay: false))
    }
}
