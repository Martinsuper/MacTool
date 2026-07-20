import Foundation

/// Enable/disable flags for each merged feature, stored in plain UserDefaults.
/// Uses UserDefaults directly (not sindresorhus Defaults) so it can be shared by
/// feature code that has its own `defaults` global without import
/// ambiguity. Defaults to enabled when unset.
enum FeatureFlags {
  static func isEnabled(_ id: FeatureID) -> Bool {
    let key = id.enabledDefaultsKey
    if UserDefaults.standard.object(forKey: key) == nil {
      return true
    }
    return UserDefaults.standard.bool(forKey: key)
  }

  static func setEnabled(_ id: FeatureID, _ value: Bool) {
    UserDefaults.standard.set(value, forKey: id.enabledDefaultsKey)
  }
}
