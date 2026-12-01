import Foundation
import MediaAccessibility
import Testing
@testable import EnhancedNativePlayer

@MainActor
struct CaptionDisplayTypeTests {
    private final class Setting { var value = MACaptionAppearanceDisplayType.forcedOnly }
    private let setting = Setting()
    private let captions: CaptionDisplayType
    private let owner = UUID()

    init() {
        let setting = setting
        captions = CaptionDisplayType(get: { setting.value }, set: { setting.value = $0 })
    }

    private func forever() async { try? await Task.sleep(for: .seconds(60)) }

    @Test func holdsTheChangeThenPutsItBack() async {
        let (held, release) = AsyncStream<Void>.makeStream()
        captions.change(to: .alwaysOn, owner: owner) { for await _ in held {} }
        await Task.yield()
        #expect(setting.value == .alwaysOn)
        release.finish()
        for _ in 0..<200 where setting.value != .forcedOnly { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(setting.value == .forcedOnly)
    }

    @Test func overlappingChangesPutBackTheFirstOriginal() {
        setting.value = .automatic
        captions.change(to: .alwaysOn, owner: owner, hold: forever)
        captions.change(to: .forcedOnly, owner: owner, hold: forever)
        #expect(setting.value == .forcedOnly)
        captions.restoreNow(owner: owner)
        #expect(setting.value == .automatic)
    }

    @Test func aChoiceTheUserMakesDuringTheHoldIsKept() {
        setting.value = .automatic
        captions.change(to: .alwaysOn, owner: owner, hold: forever)
        setting.value = .forcedOnly
        captions.restoreNow(owner: owner)
        #expect(setting.value == .forcedOnly)
    }

    @Test func anotherPlayersChangeIsLeftInPlace() {
        captions.change(to: .alwaysOn, owner: owner, hold: forever)
        captions.restoreNow(owner: UUID())
        #expect(setting.value == .alwaysOn)
        captions.restoreNow(owner: owner)
        #expect(setting.value == .forcedOnly)
    }
}
