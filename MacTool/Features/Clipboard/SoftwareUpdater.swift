import Observation

// In MacTool the auto-update path is disabled: the merged app has no appcast
// feed of its own, and the original upstream feed would replace MacTool with the
// standalone upstream app. Kept as a no-op shim so GeneralSettingsPane's toggle
// still binds without changes.
@Observable
class SoftwareUpdater {
  var automaticallyChecksForUpdates = false

  init() {}

  func checkForUpdates() {
    // No-op: MacTool has no update feed.
  }
}
