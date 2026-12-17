import Foundation

/// Cached server feature flags (`"feature_flags.v1"` in `UserDefaults`).
/// The dictionary is replaced by every successful feed-sync response and
/// cleared immediately on sign-out or account switch.
public struct FeatureFlags: @unchecked Sendable {
    public static let storageKey = "feature_flags.v1"
    public static let ownerKey = "feature_flags.v1.owner"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func all() -> [String: Bool] {
        guard let raw = defaults.dictionary(forKey: Self.storageKey) else { return [:] }
        var flags: [String: Bool] = [:]
        for (name, value) in raw {
            if let bool = value as? Bool {
                flags[name] = bool
            } else if let number = value as? NSNumber {
                flags[name] = number.boolValue
            }
        }
        return flags
    }

    public func isEnabled(_ name: String) -> Bool {
        all()[name] ?? false
    }

    public static func isEnabled(_ name: String) -> Bool {
        FeatureFlags().isEnabled(name)
    }

    public static func isEnabled(_ name: String, defaults: UserDefaults) -> Bool {
        FeatureFlags(defaults: defaults).isEnabled(name)
    }

    public func replace(_ flags: [String: Bool], ownerUID: String? = nil) {
        defaults.set(flags, forKey: Self.storageKey)
        if let ownerUID, !ownerUID.isEmpty {
            defaults.set(ownerUID, forKey: Self.ownerKey)
        }
    }

    public func clear() {
        defaults.removeObject(forKey: Self.storageKey)
        defaults.removeObject(forKey: Self.ownerKey)
    }

    /// Sign-out (`nil`) clears the cache immediately; a different signed-in
    /// UID is an account switch and also clears. Restoring the same UID keeps
    /// the cached flags until the next sync response replaces them.
    public func handleIdentityChange(uid: String?) {
        guard let uid, !uid.isEmpty else {
            clear()
            return
        }
        if let owner = defaults.string(forKey: Self.ownerKey),
           !owner.isEmpty,
           owner != uid {
            clear()
        }
        defaults.set(uid, forKey: Self.ownerKey)
    }
}
