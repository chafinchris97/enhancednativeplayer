import Foundation
import MediaAccessibility
import Testing
@testable import EnhancedNativePlayer

@MainActor
struct CaptionDisplayTypeTests {
    private final class Setting { var value = MACaptionAppearanceDisplayType.forcedOnly }
    private let setting = Setting()
    private let defaults: UserDefaults
    private let captions: CaptionDisplayType
    private let owner = UUID()

    init() {
        let setting = setting
        let suite = "CaptionDisplayTypeTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        captions = CaptionDisplayType(get: { setting.value }, set: { setting.value = $0 }, defaults: defaults)
    }

    private func relaunch() -> CaptionDisplayType {
        let setting = setting
        return CaptionDisplayType(get: { setting.value }, set: { setting.value = $0 }, defaults: defaults)
    }

    @Test func keepsTheChangeUntilPutBack() {
        captions.change(to: .alwaysOn, owner: owner)
        #expect(setting.value == .alwaysOn)
        captions.restore(owner: owner)
        #expect(setting.value == .forcedOnly)
    }

    @Test func overlappingChangesPutBackTheFirstOriginal() {
        setting.value = .automatic
        captions.change(to: .alwaysOn, owner: owner)
        captions.change(to: .forcedOnly, owner: owner)
        #expect(setting.value == .forcedOnly)
        captions.restore(owner: owner)
        #expect(setting.value == .automatic)
    }

    @Test func aChoiceTheUserMakesDuringPlaybackIsKept() {
        setting.value = .automatic
        captions.change(to: .alwaysOn, owner: owner)
        setting.value = .forcedOnly
        captions.restore(owner: owner)
        #expect(setting.value == .forcedOnly)
    }

    @Test func anotherPlayersChangeIsLeftInPlace() {
        captions.change(to: .alwaysOn, owner: owner)
        captions.restore(owner: UUID())
        #expect(setting.value == .alwaysOn)
        captions.restore(owner: owner)
        #expect(setting.value == .forcedOnly)
    }

    @Test func leavingPutsItBackAndReturningSetsItAgain() {
        captions.change(to: .alwaysOn, owner: owner)
        captions.suspend(owner: owner)
        #expect(setting.value == .forcedOnly)
        captions.resume(owner: owner)
        #expect(setting.value == .alwaysOn)
        captions.restore(owner: owner)
        #expect(setting.value == .forcedOnly)
    }

    @Test func aChoiceTheUserMadeBeforeLeavingIsNotSetAgain() {
        captions.change(to: .alwaysOn, owner: owner)
        setting.value = .automatic
        captions.suspend(owner: owner)
        captions.resume(owner: owner)
        #expect(setting.value == .automatic)
    }

    @Test func aLaunchAfterAKilledPlaybackPutsItBack() {
        captions.change(to: .alwaysOn, owner: owner)
        _ = relaunch()
        #expect(setting.value == .forcedOnly)
    }

    @Test func aLaunchKeepsWhatTheUserChoseAfterAKilledPlayback() {
        captions.change(to: .alwaysOn, owner: owner)
        setting.value = .automatic
        _ = relaunch()
        #expect(setting.value == .automatic)
    }

    @Test func aLaunchAfterAnEndedPlaybackChangesNothing() {
        captions.change(to: .alwaysOn, owner: owner)
        captions.restore(owner: owner)
        setting.value = .alwaysOn
        _ = relaunch()
        #expect(setting.value == .alwaysOn)
    }
}
