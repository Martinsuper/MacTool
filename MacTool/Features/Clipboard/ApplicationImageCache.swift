import Foundation

class ApplicationImageCache {
  static let shared = ApplicationImageCache()

  private let universalClipboardIdentifier: String =
  "com.apple.finder.Open-iCloudDrive"
  private let fallback = ApplicationImage(bundleIdentifier: nil)
  private let cache: NSCache<NSString, ApplicationImage> = {
    let cache = NSCache<NSString, ApplicationImage>()
    cache.countLimit = 64
    return cache
  }()

  func getImage(item: HistoryItem) -> ApplicationImage {
    guard let bundleIdentifier = bundleIdentifier(for: item) else {
      return fallback
    }

    if let image = cache.object(forKey: bundleIdentifier as NSString) {
      return image
    }

    let image = ApplicationImage(bundleIdentifier: bundleIdentifier)
    cache.setObject(image, forKey: bundleIdentifier as NSString)

    return image
  }

  private func bundleIdentifier(for item: HistoryItem) -> String? {
    if item.universalClipboard {
      return universalClipboardIdentifier
    }

    if let bundleIdentifier = item.application {
      return bundleIdentifier
    }

    return nil
  }
}
