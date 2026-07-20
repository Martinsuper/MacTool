import AppKit.NSEvent
import Defaults

@Observable
class ModifierFlags {
  var flags: NSEvent.ModifierFlags = []

  @ObservationIgnored
  private var eventMonitor: Any?

  init() {
    eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
      self?.flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      return event
    }
  }

  deinit {
    if let eventMonitor {
      NSEvent.removeMonitor(eventMonitor)
    }
  }
}
