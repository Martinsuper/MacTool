//  OptionsBindable.swift
//  MacTool
//  把 MacTool 的 Options.shared 暴露为 SwiftUI 可绑定的适配器。
//  逻辑层(Options / ScrollCore)完全复用:每个属性的 didSet 已负责 markChanged
//  (持久化 + 通知滚动引擎),这里只做「读当前值 / 写回」的桥接,不复制任何业务逻辑。
//  所有读写都在主线程(SwiftUI 保证),满足 Options.markChanged 的主线程断言。

import SwiftUI

@MainActor
final class OptionsBindable: ObservableObject {
  static let shared = OptionsBindable()

  private var scroll: OPTIONS_SCROLL_DEFAULT { Options.shared.scroll }

  /// 通用的 Binding 工厂:读 Options 当前值,写回时触发其 didSet → markChanged。
  private func bind<T>(_ keyPath: ReferenceWritableKeyPath<OPTIONS_SCROLL_DEFAULT, T>) -> Binding<T> {
    Binding(
      get: { Options.shared.scroll[keyPath: keyPath] },
      set: { newValue in
        Options.shared.scroll[keyPath: keyPath] = newValue
        self.objectWillChange.send()
      }
    )
  }

  // 滚动开关
  var smooth: Binding<Bool> { bind(\.smooth) }
  var reverse: Binding<Bool> { bind(\.reverse) }
  var reverseVertical: Binding<Bool> { bind(\.reverseVertical) }
  var reverseHorizontal: Binding<Bool> { bind(\.reverseHorizontal) }
  var smoothSimTrackpad: Binding<Bool> { bind(\.smoothSimTrackpad) }
  var smoothVertical: Binding<Bool> { bind(\.smoothVertical) }
  var smoothHorizontal: Binding<Bool> { bind(\.smoothHorizontal) }

  // 数值
  var step: Binding<Double> { bind(\.step) }
  var speed: Binding<Double> { bind(\.speed) }
  var duration: Binding<Double> { bind(\.duration) }
  var deadZone: Binding<Double> { bind(\.deadZone) }

  // 热键(滚轮修饰键 —— 保留自制引擎,仅供 UI 展示/清除)
  var dash: Binding<ScrollHotkey?> { bind(\.dash) }
  var toggle: Binding<ScrollHotkey?> { bind(\.toggle) }
  var block: Binding<ScrollHotkey?> { bind(\.block) }

  // 只读快照(供视图判断分区可见性)
  var smoothValue: Bool { scroll.smooth }
  var reverseValue: Bool { scroll.reverse }

  var scrollAllowlist: Binding<Bool> {
    Binding(get: { Options.shared.application.allowlist }, set: { value in
      Options.shared.application.allowlist = value
      self.objectWillChange.send()
    })
  }

  var scrollApplications: [Application] {
    let applications = Options.shared.application.applications
    return (0..<applications.count).compactMap { applications.get(by: $0) }
  }

  func inheritScrollSettings(_ application: Application) -> Binding<Bool> {
    Binding(get: { application.inherit }, set: { value in
      application.inherit = value
      self.objectWillChange.send()
    })
  }

  // MARK: 按键绑定

  var buttonBindings: [ButtonBinding] {
    Options.shared.buttons.binding
  }

  func hasBinding(for triggerEvent: RecordedEvent) -> Bool {
    Options.shared.buttons.binding.contains { $0.triggerEvent == triggerEvent }
  }

  /// Adds a new trigger → system action binding. The backing Options value is
  /// reassigned so its existing persistence and runtime-refresh path remains
  /// the single source of truth.
  @discardableResult
  func addBinding(triggerEvent: RecordedEvent, systemShortcutName: String) -> Bool {
    guard SystemShortcut.getShortcut(named: systemShortcutName) != nil,
          !hasBinding(for: triggerEvent) else {
      return false
    }

    var bindings = Options.shared.buttons.binding
    bindings.append(ButtonBinding(
      triggerEvent: triggerEvent,
      systemShortcutName: systemShortcutName
    ))
    Options.shared.buttons.binding = bindings
    objectWillChange.send()
    return true
  }

  /// 切换某条绑定的启用状态(重新赋值数组以触发 didSet → markChanged)。
  func setBindingEnabled(id: UUID, enabled: Bool) {
    var bindings = Options.shared.buttons.binding
    guard let idx = bindings.firstIndex(where: { $0.id == id }) else { return }
    bindings[idx].isEnabled = enabled
    Options.shared.buttons.binding = bindings
    objectWillChange.send()
  }

  /// 删除某条绑定。
  func deleteBinding(id: UUID) {
    var bindings = Options.shared.buttons.binding
    bindings.removeAll { $0.id == id }
    Options.shared.buttons.binding = bindings
    objectWillChange.send()
  }
}
