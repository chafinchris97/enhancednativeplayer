import Foundation
import MediaAccessibility

/// Changes the system caption display type, a setting every app shares, for a moment. Shared
/// by all players, so that overlapping changes put back the user's value and not each other's.
@MainActor
final class CaptionDisplayType {
    static let shared = CaptionDisplayType(
        get: { MACaptionAppearanceGetDisplayType(.user) },
        set: { MACaptionAppearanceSetDisplayType(.user, $0) }
    )

    private struct Change {
        var owner: UUID
        var original: MACaptionAppearanceDisplayType
        var changed: MACaptionAppearanceDisplayType
    }

    private let get: () -> MACaptionAppearanceDisplayType
    private let set: (MACaptionAppearanceDisplayType) -> Void
    private var change: Change?
    private var restoring: Task<Void, Never>?

    init(get: @escaping () -> MACaptionAppearanceDisplayType, set: @escaping (MACaptionAppearanceDisplayType) -> Void) {
        self.get = get
        self.set = set
    }

    /// Changes the type and puts it back once `hold` returns. A change during another's hold
    /// takes over from it, and what is put back is still what was there before the first.
    func change(to type: MACaptionAppearanceDisplayType, owner: UUID, hold: @escaping @MainActor () async -> Void) {
        restoring?.cancel()
        let current = get()
        // Something other than `changed` is the user's choice, in AVKit's menu or Settings.
        let original = change.flatMap { $0.changed == current ? $0.original : nil } ?? current
        change = Change(owner: owner, original: original, changed: type)
        if current != type { set(type) }
        restoring = Task {
            await hold()
            if !Task.isCancelled { self.restore() }
        }
    }

    /// Puts the type back without waiting, if the change in place is `owner`'s.
    func restoreNow(owner: UUID) {
        guard change?.owner == owner else { return }
        restoring?.cancel()
        restore()
    }

    private func restore() {
        restoring = nil
        guard let change else { return }
        self.change = nil
        if get() == change.changed, change.original != change.changed { set(change.original) }
    }
}
