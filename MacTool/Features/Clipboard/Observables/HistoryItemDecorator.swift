import AppKit.NSWorkspace
import Defaults
import Foundation
import Observation
import Sauce

@Observable
final class HistoryItemDecorator: Identifiable, Hashable, HasVisibility, @unchecked Sendable {
  static func == (lhs: HistoryItemDecorator, rhs: HistoryItemDecorator) -> Bool {
    return lhs.id == rhs.id
  }

  static var previewImageSize: NSSize { NSScreen.forPopup?.visibleFrame.size ?? NSSize(width: 2048, height: 1536) }
  static var thumbnailImageSize: NSSize { NSSize(width: 340, height: Defaults[.imageMaxHeight]) }

  let id = UUID()

  var title: String = "" {
    didSet {
      // Title drives the color swatch; drop the cache so it recomputes lazily.
      colorSwatchComputed = false
      // Title (and the contents behind it) also drive the link/text facet.
      // Every path that mutates contents also reassigns title, so this is the
      // single invalidation point for the cached link-detection result.
      cachedIsLink = nil
      // Same reasoning applies to the previewable text cache: previewableText
      // is derived from item.text/rtf/html/fileURLs/title, and all of those
      // change together with title. Invalidate here so the next read reparses.
      cachedText = nil
    }
  }
  var attributedTitle: AttributedString?

  // Cached color swatch (nil for non-color titles). `ColorImage.from` allocates
  // an NSColor on every call even for non-color text, so caching avoids that
  // cost on every row re-render. Recomputed lazily when `title` changes.
  @ObservationIgnored
  private var colorSwatchComputed = false
  @ObservationIgnored
  private var cachedColorSwatch: NSImage?

  var colorSwatch: NSImage? {
    if !colorSwatchComputed {
      cachedColorSwatch = ColorImage.from(title)
      colorSwatchComputed = true
    }
    return cachedColorSwatch
  }

  // Cached link-detection result used by the filter bar's Link/Text facets.
  // `ClipboardItemType.isLink` runs an NSDataDetector over the title, so caching
  // avoids re-running it for every visible row on each filter-tab switch.
  // Invalidated in `title.didSet` (the single point every content mutation flows
  // through). Kept as a plain bool cache so the (possibly overlapping) facet
  // semantics in `ClipboardItemType.matches` stay byte-for-byte identical.
  @ObservationIgnored
  private var cachedIsLink: Bool?

  var isLinkContent: Bool {
    if let cachedIsLink {
      return cachedIsLink
    }
    let resolved = ClipboardItemType.isLink(self)
    cachedIsLink = resolved
    return resolved
  }

  var isVisible: Bool = true
  var selectionIndex: Int = -1
  var isSelected: Bool {
    return selectionIndex != -1
  }
  var isMarkedForMerge: Bool = false
  var shortcuts: [KeyShortcut] = []

  var application: String? {
    if item.universalClipboard {
      return "iCloud"
    }

    guard let bundle = item.application,
      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    else {
      return nil
    }

    return url.deletingPathExtension().lastPathComponent
  }

  var hasImage: Bool { item.hasImageData }

  var previewImageGenerationTask: Task<Void, Never>?
  var thumbnailImageGenerationTask: Task<Void, Never>?
  var previewImage: NSImage?
  var thumbnailImage: NSImage?
  var imagePixelSize: NSSize?
  var applicationImage: ApplicationImage

  // 10k characters seems to be more than enough on large displays
  // Cached previewable text used by PreviewItemView. Resolving it can walk
  // HistoryItem.previewableText's fallback chain into `html.getter`, which
  // synchronously constructs NSAttributedString(html:) — that in turn issues
  // a main-thread XPC call to UIFoundation and blocks. Sampling showed this
  // path taking 487 of 528 samples in PreviewItemView.body during scroll,
  // matching the observed 400ms+ stalls. Cache the resolved string on the
  // decorator; `title.didSet` (the single content-mutation point) invalidates.
  @ObservationIgnored
  private var cachedText: String?

  var text: String {
    if let cachedText { return cachedText }
    let value = (item.text ?? title).shortened(to: 10_000)
    cachedText = value
    return value
  }

  @MainActor
  func asyncGetPreviewText() async -> String {
    if let cachedText { return cachedText }
    if let plainText = item.text, !plainText.isEmpty {
      let value = plainText.shortened(to: 10_000)
      cachedText = value
      return value
    }

    let fileText = item.fileURLs
      .compactMap { $0.absoluteString.removingPercentEncoding }
      .joined(separator: "\n")
    if !fileText.isEmpty {
      let value = fileText.shortened(to: 10_000)
      cachedText = value
      return value
    }

    let rtfData = item.rtfData
    let htmlData = item.htmlData
    let fallback = title
    let value = await Task.detached(priority: .utility) {
      HistoryTextRenderer.render(rtfData: rtfData, htmlData: htmlData, fallback: fallback)
    }.value.shortened(to: 10_000)
    guard !Task.isCancelled else { return fallback }
    cachedText = value
    return value
  }

  var isPinned: Bool { item.pin != nil }
  var isUnpinned: Bool { item.pin == nil }

  func hash(into hasher: inout Hasher) {
    // We need to hash title and attributedTitle, so SwiftUI knows it needs to update the view if they chage
    hasher.combine(id)
    hasher.combine(title)
    hasher.combine(attributedTitle)
  }

  private(set) var item: HistoryItem

  init(_ item: HistoryItem, shortcuts: [KeyShortcut] = []) {
    self.item = item
    self.shortcuts = shortcuts
    self.title = item.title
    self.applicationImage = ApplicationImageCache.shared.getImage(item: item)

    synchronizeItemPin()
    synchronizeItemTitle()
  }

  @MainActor
  func ensureThumbnailImage() {
    // 廉价的缓存/任务判空必须排在图片判空之前。图片存在性用 `hasImageData`
    // (只查是否有图片类型 content, 不构造 NSImage), 而非 `item.image != nil`
    // (后者每次都 `NSImage(data:)` 整图解码)。LazyVStack 回收行滚动时同一图片行
    // 反复 onAppear, 旧写法即使缩略图已就绪也会先整图解码一次才短路。
    guard thumbnailImage == nil else {
      return
    }
    guard thumbnailImageGenerationTask == nil else {
      return
    }
    guard item.hasImageData else {
      return
    }
    let imageData = item.imageData
    let targetSize = HistoryItemDecorator.thumbnailImageSize
    thumbnailImageGenerationTask = Task { [weak self] in
      guard let imageData else { return }
      let rendered = await Task.detached(priority: .utility) {
        HistoryImageRenderer.render(data: imageData, targetSize: targetSize)
      }.value
      guard !Task.isCancelled, let self else { return }
      thumbnailImage = rendered.image
      imagePixelSize = rendered.pixelSize
      thumbnailImageGenerationTask = nil
    }
  }

  @MainActor
  func ensurePreviewImage() {
    guard previewImage == nil else {
      return
    }
    guard previewImageGenerationTask == nil else {
      return
    }
    guard item.hasImageData else {
      return
    }
    let imageData = item.imageData
    let targetSize = HistoryItemDecorator.previewImageSize
    previewImageGenerationTask = Task { [weak self] in
      guard let imageData else { return }
      let rendered = await Task.detached(priority: .userInitiated) {
        HistoryImageRenderer.render(data: imageData, targetSize: targetSize)
      }.value
      guard !Task.isCancelled, let self else { return }
      previewImage = rendered.image
      imagePixelSize = rendered.pixelSize
      previewImageGenerationTask = nil
    }
  }

  @MainActor
  func asyncGetPreviewImage() async -> NSImage? {
    if let image = previewImage {
      return image
    }
    ensurePreviewImage()
    _ = await previewImageGenerationTask?.result
    return previewImage
  }

  @MainActor
  func cleanupImages() {
    thumbnailImageGenerationTask?.cancel()
    previewImageGenerationTask?.cancel()
    thumbnailImage?.recache()
    previewImage?.recache()
    thumbnailImage = nil
    previewImage = nil
    imagePixelSize = nil
    thumbnailImageGenerationTask = nil
    previewImageGenerationTask = nil
  }

  func highlight(_ query: String, _ ranges: [Range<String.Index>]) {
    guard !query.isEmpty, !title.isEmpty else {
      attributedTitle = nil
      return
    }

    var attributedString = AttributedString(title.shortened(to: 500))
    for range in ranges {
      if let lowerBound = AttributedString.Index(range.lowerBound, within: attributedString),
         let upperBound = AttributedString.Index(range.upperBound, within: attributedString) {
        switch Defaults[.highlightMatch] {
        case .bold:
          attributedString[lowerBound..<upperBound].font = .bold(.body)()
        case .italic:
          attributedString[lowerBound..<upperBound].font = .italic(.body)()
        case .underline:
          attributedString[lowerBound..<upperBound].underlineStyle = .single
        default:
          attributedString[lowerBound..<upperBound].backgroundColor = .findHighlightColor
          attributedString[lowerBound..<upperBound].foregroundColor = .black
        }
      }
    }

    attributedTitle = attributedString
  }

  @MainActor
  func togglePin() {
    if item.pin != nil {
      item.pin = nil
    } else {
      let pin = HistoryItem.randomAvailablePin
      item.pin = pin
    }
  }

  private func synchronizeItemPin() {
    _ = withObservationTracking {
      item.pin
    } onChange: {
      DispatchQueue.main.async {
        if let pin = self.item.pin {
          self.shortcuts = KeyShortcut.create(character: pin)
        }
        self.synchronizeItemPin()
      }
    }
  }

  private func synchronizeItemTitle() {
    _ = withObservationTracking {
      item.title
    } onChange: {
      DispatchQueue.main.async {
        self.title = self.item.title
        self.synchronizeItemTitle()
      }
    }
  }
}

private struct RenderedHistoryImage: @unchecked Sendable {
  let image: NSImage?
  let pixelSize: NSSize?
}

private enum HistoryImageRenderer {
  static func render(data: Data, targetSize: NSSize) -> RenderedHistoryImage {
    guard let image = NSImage(data: data) else {
      return RenderedHistoryImage(image: nil, pixelSize: nil)
    }
    return RenderedHistoryImage(
      image: image.resized(to: targetSize),
      pixelSize: image.pixelSize
    )
  }
}

private enum HistoryTextRenderer {
  static func render(rtfData: Data?, htmlData: Data?, fallback: String) -> String {
    if let rtfData,
       let attributedString = NSAttributedString(rtf: rtfData, documentAttributes: nil),
       !attributedString.string.isEmpty {
      return attributedString.string
    }
    if let htmlData,
       let attributedString = NSAttributedString(html: htmlData, documentAttributes: nil),
       !attributedString.string.isEmpty {
      return attributedString.string
    }
    return fallback
  }
}

#if DEBUG
import os

/// DEBUG-only file logger for perf probes. Writes to /tmp/mactool_stall.log so
/// findings survive unified-log filtering of NSLog for third-party processes.
/// Remove along with the probes once scroll jank is fixed.
func probeLog(_ message: String) {
  let line = "\(Date().timeIntervalSince1970) \(message)\n"
  let url = URL(fileURLWithPath: "/tmp/mactool_stall.log")
  if let data = line.data(using: .utf8) {
    if let handle = try? FileHandle(forWritingTo: url) {
      handle.seekToEndOfFile()
      handle.write(data)
      try? handle.close()
    } else {
      try? data.write(to: url)
    }
  }
}

/// DEBUG-only diagnostic: detects main-thread stalls and logs how long the
/// main thread was blocked. Used to pin down scroll jank. Remove once fixed.
///
/// A background watchdog stamps a time then hops to the main thread; if the
/// main thread can't service that hop within `threshold`, it was busy, and we
/// log the gap. Pair it with the per-call timers (e.g. generateThumbnailImage)
/// to see *what* the main thread was stuck doing during the stall.
final class MainThreadStallProbe {
  static let shared = MainThreadStallProbe()

  private let threshold: TimeInterval = 0.016  // one 60fps frame
  private var timer: DispatchSourceTimer?
  private let queue = DispatchQueue(label: "com.mactool.stallprobe", qos: .utility)
  private var pingInFlight = false
  private var pingSentAt = Date()

  func start() {
    // Truncate any previous run's log.
    try? "".data(using: .utf8)?.write(to: URL(fileURLWithPath: "/tmp/mactool_stall.log"))
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(20))
    timer.setEventHandler { [weak self] in
      self?.tick()
    }
    self.timer = timer
    timer.resume()
    probeLog("[StallProbe] started (threshold=\(Int(threshold * 1000))ms)")
  }

  // Background queue fires every 20ms. It sends at most ONE ping to the main
  // thread at a time: while a ping is unanswered (main thread busy) it skips,
  // so a single 250ms stall yields ONE log line, not 60. The ping measures how
  // long the main thread took to service it — that gap IS the stall duration.
  private func tick() {
    guard !pingInFlight else { return }
    pingInFlight = true
    pingSentAt = Date()
    DispatchQueue.main.async {
      let waited = Date().timeIntervalSince(self.pingSentAt)
      if waited > self.threshold {
        probeLog("[StallProbe] stalled \(Int(waited * 1000))ms")
      }
      self.queue.async { self.pingInFlight = false }
    }
  }
}
#endif
