import Foundation
import MediaAccessibility

/// Changes the system caption display type, a setting every app shares, for one playback. AVKit's
/// subtitles switch follows the display type, so a selection made through the API sets it the way
/// the switch would. It stays until the playback ends or the app leaves, and the user's value is
/// put back then: a selection made by code is for that playback only, and doesn't become the
/// user's setting for later ones. Put back during playback instead, it makes AVPlayer redo its
/// selection and can drop the one just made.
///
/// Shared by all players, so that overlapping changes put back the user's value and not each
/// other's. The user's value is also saved, so a launch after the app was killed during a
/// playback puts it back.
@MainActor
final class CaptionDisplayType {
    static let shared = CaptionDisplayType(
        get: { MACaptionAppearanceGetDisplayType(.user) },
        set: { MACaptionAppearanceSetDisplayType(.user, $0) },
        defaults: .standard
    )

    private struct Change {
        var owner: UUID
        var original: MACaptionAppearanceDisplayType
        var changed: MACaptionAppearanceDisplayType
    }

    private let get: () -> MACaptionAppearanceDisplayType
    private let set: (MACaptionAppearanceDisplayType) -> Void
    private let defaults: UserDefaults
    private var change: Change? {
        didSet { save() }
    }
    /// The type a change was at when the app left, for `resume(owner:)` to set again.
    private var suspended: (owner: UUID, type: MACaptionAppearanceDisplayType)?

    private static let originalKey = "EnhancedNativePlayer.captionDisplayType.original"
    private static let changedKey = "EnhancedNativePlayer.captionDisplayType.changed"

    /// Puts back a change left by a run that ended during a playback, unless the user changed
    /// the type since.
    init(get: @escaping () -> MACaptionAppearanceDisplayType, set: @escaping (MACaptionAppearanceDisplayType) -> Void, defaults: UserDefaults) {
        self.get = get
        self.set = set
        self.defaults = defaults
        if let original = defaults.object(forKey: Self.originalKey) as? Int,
           let changed = defaults.object(forKey: Self.changedKey) as? Int,
           let original = MACaptionAppearanceDisplayType(rawValue: original),
           let changed = MACaptionAppearanceDisplayType(rawValue: changed) {
            if get() == changed, original != changed { set(original) }
        }
        save()
    }

    /// Changes the type until `restore(owner:)`. A change while another is in place takes over
    /// from it, and what is put back is still what was there before the first.
    func change(to type: MACaptionAppearanceDisplayType, owner: UUID) {
        suspended = nil
        let current = get()
        // Something other than `changed` is the user's choice, in AVKit's menu or Settings.
        let original = change.flatMap { $0.changed == current ? $0.original : nil } ?? current
        change = Change(owner: owner, original: original, changed: type)
        if current != type { set(type) }
    }

    /// Puts the type back, if the change in place is `owner`'s.
    func restore(owner: UUID) {
        if suspended?.owner == owner { suspended = nil }
        guard let change, change.owner == owner else { return }
        self.change = nil
        if get() == change.changed, change.original != change.changed { set(change.original) }
    }

    /// Puts the type back while the app is away, to be set again by `resume(owner:)`. A type
    /// the user chose in the meantime is theirs, and isn't set again.
    func suspend(owner: UUID) {
        guard let change, change.owner == owner else { return }
        let kept = get() == change.changed
        restore(owner: owner)
        if kept { suspended = (owner, change.changed) }
    }

    /// Sets the type `suspend(owner:)` put back again.
    func resume(owner: UUID) {
        guard let suspended, suspended.owner == owner else { return }
        change(to: suspended.type, owner: owner)
    }

    private func save() {
        if let change {
            defaults.set(change.original.rawValue, forKey: Self.originalKey)
            defaults.set(change.changed.rawValue, forKey: Self.changedKey)
        } else {
            defaults.removeObject(forKey: Self.originalKey)
            defaults.removeObject(forKey: Self.changedKey)
        }
    }
}
