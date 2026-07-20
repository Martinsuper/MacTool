import AppKit

/// Update handling is disabled in MacTool: the merged app has no appcast feed
/// of its own, and each source app's original feed would replace MacTool with
/// that standalone app. No Sparkle updater is created or started; the
/// "Check for Updates" buttons route here and are no-ops.
///
/// If MacTool ever ships its own signed appcast, reintroduce a single
/// SPUStandardUpdaterController here and add SUFeedURL/SUPublicEDKey to
/// project.yml's Info.plist properties.
final class SparkleUpdater: NSObject {
  static let shared = SparkleUpdater()

  private override init() { super.init() }

  var automaticallyChecksForUpdates: Bool = false

  @objc func checkForUpdates(_ sender: Any? = nil) {
    // No-op: MacTool has no update feed.
  }
}
