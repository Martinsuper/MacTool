#if MACTOOL_FEATURE_SCROLL || MACTOOL_UI_TEST_HOST
import AppKit
import NativeFeatureContracts
import Observation
import PluginSDK
import QuartzCore

@MainActor
@Observable
final class ScrollController: NSObject, Feature {
    let id: FeatureID = .scroll
    let title = String(localized: "鼠标与滚动")
    let settings = InputSettings(persistent: AppRuntime.shouldRunAppStartupSideEffects)
    /// 滚动标量设置同步层（平滑/速度/反转，见 SettingsMirrorSync）：
    /// 读写直接落到 settings.configuration.wheel（didSet 持久化整份配置），
    /// 按键绑定规则经 manage 命令在宿主编辑（同一配置整份持久化）。
    var settingsSync: SettingsMirrorSync?
    private let wheel = WheelDelivery()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var activeObserver: NSObjectProtocol?
    private var pressed: Set<InputKey> = []
    private var intercepted: [InputKey: InputAction] = [:]
    private var recording: ((InputChord?) -> Void)?
    private var localRecorder: Any?
    private var recordingTimeout: Task<Void, Never>?
    private(set) var tapActive = false

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(id) }
        set { FeatureFlags.setEnabled(id, newValue) }
    }

    func boot() {}

    func start() {
        guard activeObserver == nil else { return }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconnect() }
        }
        reconnect()
    }

    /// 注入宿主设置存储并启动同步（激活时由 NativeFeatureInstance 调用）。
    func attachSettings(_ access: any SettingsAccess) async {
        let settings = self.settings
        typealias Field = SettingsMirrorSync.Field
        guard let sync = try? SettingsMirrorSync(
            access: access,
            routeRaw: NativeFeatureCatalog.scrollSettingsRouteRaw,
            fields: [
                Field(
                    shortKey: "smoothScrolling", kind: .bool, isPresent: { true },
                    read: { .bool(settings.configuration.wheel.smooth) },
                    write: { if case .bool(let value) = $0 { settings.configuration.wheel.smooth = value } }
                ),
                Field(
                    shortKey: "scrollSpeed", kind: .number, isPresent: { true },
                    read: { (try? JSONNumber(settings.configuration.wheel.gain)).map(JSONValue.number) },
                    write: { if case .number(let number) = $0 { settings.configuration.wheel.gain = number.doubleValue } }
                ),
                Field(
                    shortKey: "reverseScrolling", kind: .bool, isPresent: { true },
                    read: { .bool(settings.configuration.wheel.reverse) },
                    write: { if case .bool(let value) = $0 { settings.configuration.wheel.reverse = value } }
                )
            ],
            pollInterval: 5
        ) else { return }
        settingsSync?.stop()
        settingsSync = sync
        await sync.start()
    }

    func stop() {
        settingsSync?.stop()
        settingsSync = nil
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        activeObserver = nil
        finishRecording(nil)
        removeTap()
    }

    func applicationWillTerminate() { stop() }

    /// 打开设置改指宿主统一页输入增强 tab（滚动标量走声明式贡献，按键规则走
    /// manage，见 NativeFeatureCatalog）：生产进程发宿主激活通知；测试 harness
    /// 是单体宿主、无宿主进程，仍用插件内窗口。
    func openSettings() {
        if Bundle.main.object(forInfoDictionaryKey: "MacToolFeatureID") as? String == "test-harness" {
            UnifiedSettings.shared.showPane(.input)
            return
        }
        DistributedNotificationCenter.default().post(
            name: Notification.Name("com.mactool.MacTool.activateExistingInstance"),
            object: nil,
            userInfo: [
                "mactoolHostAction": "settings",
                "mactoolHostPluginID": "com.mactool.feature.scroll"
            ])
    }

    @objc func reconnect() {
        guard AppRuntime.shouldRunAppStartupSideEffects, isEnabled, AXIsProcessTrusted() else {
            removeTap()
            AppPermissions.shared.markInputListenerRecovered()
            return
        }
        if let eventTap, CFMachPortIsValid(eventTap) {
            CGEvent.tapEnable(tap: eventTap, enable: true)
            tapActive = CGEvent.tapIsEnabled(tap: eventTap)
            if tapActive { AppPermissions.shared.markInputListenerRecovered() }
            else { AppPermissions.shared.reportInputListenerFailure() }
            return
        }
        removeTap()
        let events: [CGEventType] = [
            .scrollWheel, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .flagsChanged, .keyDown, .keyUp
        ]
        let mask = events.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        // CGEvent 非 Sendable；事件仅由本回调（主运行循环）同步读取，
        // 以 Unmanaged 引用的 Sendable 盒子带入 MainActor 区域后立即解包。
        struct EventRefBox: @unchecked Sendable { let ref: Unmanaged<CGEvent> }
        final class ResultBox: @unchecked Sendable { var value: Unmanaged<CGEvent>? }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let box = EventRefBox(ref: Unmanaged.passUnretained(event))
            let resultBox = ResultBox()
            MainActor.assumeIsolated {
                resultBox.value = Unmanaged<ScrollController>.fromOpaque(context).takeUnretainedValue().receive(type, box.ref.takeUnretainedValue())
            }
            return resultBox.value
        }

        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                          userInfo: pointer),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            AppPermissions.shared.reportInputListenerFailure()
            return
        }
        eventTap = tap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        tapActive = CGEvent.tapIsEnabled(tap: tap)
        if tapActive { AppPermissions.shared.markInputListenerRecovered() }
        else { AppPermissions.shared.reportInputListenerFailure() }
    }

    private func removeTap() {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        if let eventTap { CFMachPortInvalidate(eventTap) }
        runLoopSource = nil
        eventTap = nil
        pressed.removeAll()
        intercepted.removeAll()
        wheel.cancel()
        tapActive = false
    }

    func recordInput(_ onChange: @escaping (InputChord?) -> Void) {
        finishRecording(nil)
        recording = onChange
        if !tapActive {
            localRecorder = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self else { return event }
                return self.captureLocal(event)
            }
        }
        recordingTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.finishRecording(nil)
        }
    }

    func cancelRecording() { finishRecording(nil) }

    private func finishRecording(_ value: InputChord?) {
        let action = recording
        recording = nil
        recordingTimeout?.cancel()
        recordingTimeout = nil
        if let localRecorder { NSEvent.removeMonitor(localRecorder) }
        localRecorder = nil
        action?(value)
    }

    private func captureLocal(_ event: NSEvent) -> NSEvent? {
        guard let cgEvent = event.cgEvent, let key = key(for: cgEvent.type, event: cgEvent) else { return event }
        let flags = cgEvent.flags.intersection(InputChord.usedModifiers)
        let chord = key.kind == .keyboard && key.code == 53 ? nil : InputChord(key: key, modifiers: flags.rawValue)
        finishRecording(chord)
        return nil
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let original = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            pressed.removeAll()
            intercepted.removeAll()
            wheel.cancel()
            reconnect()
            return original
        }
        guard !SyntheticEventPoster.isSynthetic(event) else { return original }
        if type == .scrollWheel { return scroll(event) ? nil : original }
        guard let key = key(for: type, event: event) else { return original }
        let flags = event.flags.intersection(InputChord.usedModifiers)
        let down = isDown(type, key: key, flags: flags)

        if !down {
            pressed.remove(key)
            return intercepted.removeValue(forKey: key) == nil ? original : nil
        }
        let first = pressed.insert(key).inserted
        guard first else { return intercepted[key] == nil ? original : nil }

        if recording != nil {
            // The click that starts recording has already been delivered to the settings window.
            // Subsequent non-primary input can be captured without activating another application.
            if key.kind == .mouse && key.code == 0 { return original }
            let captured = key.kind == .keyboard && key.code == 53 ? nil : InputChord(key: key, modifiers: flags.rawValue)
            if type != .flagsChanged { intercepted[key] = .shortcut }
            finishRecording(captured)
            return type == .flagsChanged ? original : nil
        }

        guard type != .flagsChanged else { return original }
        let rules = settings.configuration.rules
        guard !rules.isEmpty else { return original }
        let chord = InputChord(key: key, modifiers: flags.rawValue)
        guard let rule = rules.first(where: { $0.enabled && $0.trigger == chord }),
              perform(rule, location: event.location) else { return original }
        intercepted[key] = rule.action
        return nil
    }

    func scroll(_ event: CGEvent) -> Bool {
        let tuning = settings.configuration.wheel
        let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        if continuous {
            wheel.cancel()
            return false
        }

        var vertical = Self.vertical.value(in: event)
        let horizontal = Self.horizontal.value(in: event)

        if tuning.reverse && !continuous && vertical != 0 {
            Self.vertical.reverse(event)
            vertical = -vertical
        }
        guard tuning.smooth else {
            wheel.cancel()
            return false
        }

        let y = boosted(vertical, step: WheelTuning.minimumStep, gain: tuning.gain)
        let x = boosted(horizontal, step: WheelTuning.minimumStep, gain: tuning.gain)
        guard y != 0 || x != 0 else { return false }
        wheel.enqueue(x: x, y: y, duration: WheelTuning.duration,
                      flags: event.flags, target: targetApplication(for: event)?.processIdentifier)
        if y != 0 { Self.vertical.clear(event) }
        if x != 0 { Self.horizontal.clear(event) }
        return (vertical == 0 || y != 0) && (horizontal == 0 || x != 0)
    }

    private func boosted(_ amount: Double, step: Double, gain: Double) -> Double {
        guard amount != 0 else { return 0 }
        return min(2400, max(abs(amount), step) * gain) * (amount.sign == .minus ? -1 : 1)
    }

    private func targetApplication(for event: CGEvent) -> NSRunningApplication? {
        let pid = event.getIntegerValueField(.eventTargetUnixProcessID)
        if pid > 0, let target = NSRunningApplication(processIdentifier: pid_t(pid)) { return target }
        return NSWorkspace.shared.frontmostApplication
    }

    private func key(for type: CGEventType, event: CGEvent) -> InputKey? {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            return .keyboard(UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode)))
        case .leftMouseDown, .leftMouseUp: return .init(kind: .mouse, code: 0)
        case .rightMouseDown, .rightMouseUp: return .init(kind: .mouse, code: 1)
        case .otherMouseDown, .otherMouseUp:
            return .init(kind: .mouse, code: UInt16(clamping: event.getIntegerValueField(.mouseEventButtonNumber)))
        default: return nil
        }
    }

    private func isDown(_ type: CGEventType, key: InputKey, flags: CGEventFlags) -> Bool {
        switch type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: return true
        case .flagsChanged:
            if let flag = InputKey.modifiers[key.code], flags.contains(flag) { return !pressed.contains(key) }
            return false
        default: return false
        }
    }

    private func perform(_ rule: InputRule, location: CGPoint) -> Bool {
        if let chord = rule.action.keyboardShortcut { return post(chord, location: location) }
        switch rule.action {
        case .shortcut:
            guard let chord = rule.output else { return false }
            return post(chord, location: location)
        case .leftClick, .rightClick, .middleClick:
            let code: UInt16 = rule.action == .leftClick ? 0 : (rule.action == .rightClick ? 1 : 2)
            return post(InputChord(key: .init(kind: .mouse, code: code)), location: location)
        case .open, .script:
            guard rule.path.hasPrefix("/"), FileManager.default.fileExists(atPath: rule.path) else { return false }
            let path = URL(filePath: rule.path)
            if rule.action == .open {
                Task { @MainActor in NSWorkspace.shared.open(path) }
            } else {
                guard FileManager.default.isExecutableFile(atPath: rule.path) else { return false }
                let arguments = rule.arguments
                Task.detached(priority: .userInitiated) {
                    let process = Process()
                    process.executableURL = path
                    process.arguments = arguments
                    try? process.run()
                }
            }
            return true
        default:
            return false
        }
    }

    private func post(_ chord: InputChord, location: CGPoint) -> Bool {
        let events: [CGEvent?]
        if chord.key.kind == .keyboard {
            events = [true, false].map { CGEvent(keyboardEventSource: nil, virtualKey: chord.key.code, keyDown: $0) }
        } else {
            guard let mouseButton = CGMouseButton(rawValue: UInt32(chord.key.code)) else { return false }
            let types: [CGEventType]
            switch chord.key.code {
            case 0: types = [.leftMouseDown, .leftMouseUp]
            case 1: types = [.rightMouseDown, .rightMouseUp]
            default: types = [.otherMouseDown, .otherMouseUp]
            }
            events = types.map { CGEvent(mouseEventSource: nil, mouseType: $0, mouseCursorPosition: location, mouseButton: mouseButton) }
        }
        guard events.allSatisfy({ $0 != nil }) else { return false }
        for event in events.compactMap({ $0 }) {
            event.flags = CGEventFlags(rawValue: chord.modifiers)
            Self.postSynthetic(event)
        }
        return true
    }

    static func postSynthetic(_ event: CGEvent) {
        SyntheticEventPoster.postSynthetic(event)
    }

    private struct Axis {
        let line: CGEventField
        let fixed: CGEventField
        let point: CGEventField

        func value(in event: CGEvent) -> Double {
            let points = event.getIntegerValueField(point)
            return points == 0 ? Double(event.getIntegerValueField(line)) * 10 : Double(points)
        }

        func clear(_ event: CGEvent) {
            for field in [line, fixed, point] { event.setIntegerValueField(field, value: 0) }
        }

        func reverse(_ event: CGEvent) {
            // Writing the line delta also recalculates the fixed/point deltas.
            // Snapshot all three before writing, then restore their negated values.
            let deltas = [line, fixed, point].map { ($0, event.getIntegerValueField($0)) }
            for (field, value) in deltas {
                event.setIntegerValueField(field, value: value == .min ? .max : -value)
            }
        }
    }

    private static let vertical = Axis(line: .scrollWheelEventDeltaAxis1, fixed: .scrollWheelEventFixedPtDeltaAxis1, point: .scrollWheelEventPointDeltaAxis1)
    private static let horizontal = Axis(line: .scrollWheelEventDeltaAxis2, fixed: .scrollWheelEventFixedPtDeltaAxis2, point: .scrollWheelEventPointDeltaAxis2)
}

@MainActor
final class WheelDelivery {
    private struct Impulse {
        let start: TimeInterval
        let duration: TimeInterval
        let x: Double
        let y: Double
        var sent = 0.0
    }

    private var impulses: [Impulse] = []
    private var timer: DispatchSourceTimer?
    private var flags: CGEventFlags = []
    private var target: pid_t?
    private var remainderX = 0.0
    private var remainderY = 0.0
    private let now: () -> TimeInterval
    private let currentLocation: () -> CGPoint?
    private let postEvent: @MainActor (CGEvent) -> Void

    init(now: @escaping () -> TimeInterval = CACurrentMediaTime,
         currentLocation: @escaping () -> CGPoint? = { CGEvent(source: nil)?.location },
         postEvent: @escaping @MainActor (CGEvent) -> Void = { ScrollController.postSynthetic($0) }) {
        self.now = now
        self.currentLocation = currentLocation
        self.postEvent = postEvent
    }

    func enqueue(x: Double, y: Double, duration: Double, flags: CGEventFlags, target: pid_t?) {
        if self.target != target || impulses.contains(where: {
            (x != 0 && $0.x * x < 0) || (y != 0 && $0.y * y < 0)
        }) {
            cancel()
        }
        self.target = target
        self.flags = flags
        impulses.append(Impulse(start: now(), duration: min(0.8, max(0.05, duration)), x: x, y: y))
        if impulses.count > 48 {
            let oldest = impulses.removeFirst()
            remainderX += oldest.x * (1 - oldest.sent)
            remainderY += oldest.y * (1 - oldest.sent)
        }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.deliverFrame() }
        self.timer = timer
        timer.activate()
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        impulses.removeAll(keepingCapacity: true)
        remainderX = 0
        remainderY = 0
        target = nil
    }

    func deliverFrame() {
        let now = now()
        for index in impulses.indices {
            let impulse = impulses[index]
            let t = min(1, max(0, (now - impulse.start) / impulse.duration))
            let remaining = 1 - t
            let progress = 1 - remaining * remaining * remaining
            remainderX += impulse.x * (progress - impulse.sent)
            remainderY += impulse.y * (progress - impulse.sent)
            impulses[index].sent = progress
        }
        impulses.removeAll { $0.sent >= 1 }

        let x = Int32(remainderX.rounded())
        let y = Int32(remainderY.rounded())
        remainderX -= Double(x)
        remainderY -= Double(y)
        if x != 0 || y != 0, let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                                 wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) {
            // Reusing the wheel input's old location pulls the pointer back on
            // every frame, including the smoothing tail after input stops.
            if let location = currentLocation() { event.location = location }
            event.flags = flags
            postEvent(event)
        }
        if impulses.isEmpty { cancel() }
    }
}

#endif
