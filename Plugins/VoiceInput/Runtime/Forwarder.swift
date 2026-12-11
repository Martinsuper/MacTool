import Foundation

/// One recursive lock owns session state AND all key operations, including shutdown.
final class Forwarder: @unchecked Sendable {
    private var config: AppConfig
    private var injector: KeyInjector?, enterInjector: KeyInjector?
    private var sink: AudioSink
    private var sinkOutputSubstr: String
    private let keyboard: KeyboardOutput
    private let passwordInput: PasswordInputHandling
    private let frontmostApplication: () -> ShortcutApplication?
    private var sessionApplication: ShortcutApplication?
    private var sessionShortcut: AppShortcut?
    private let injectedSink: AudioSink?
    private let makeConnection: (VoiceCallbacks) -> VoiceConnection
    private let lock = NSRecursiveLock()
    private var link: VoiceConnection?
    private var engineTask: Task<Void, Never>?
    private var epoch = UUID()
    private var stopped = false, reconnectRequested = false, linkLost = false, active = false
    private var pendingApply: AppConfig?
    private var sleepActivity: NSObjectProtocol?
    private var audioGeneration: UInt64 = 0
    private var audioBlocks = 0
    private var lastAudioAt: TimeInterval = 0
    private var lastSeq: UInt8?
    private var lastEnterAt = -Double.infinity
    private var lastError = ""
    private var cycleCount = 0
    private var lowPowerHeartbeat = false
    private var supportsQuota = false
    private var supportsQuotaV2 = false
    private var latestQuotaPayloads: QuotaFirmwarePayloads?
    private var lastSentQuotaPackets: [Data] = []
    var onPhase: ((BLELink.Phase) -> Void)?
    var onRecording: ((Bool) -> Void)?
    var onDiagnostics: ((AudioHealth, String) -> Void)?

    init(config: AppConfig, keyboard: KeyboardOutput = QuartzKeyboard(), sink: AudioSink? = nil,
         passwordInput: PasswordInputHandling = PasswordInput(),
         frontmostApplication: @escaping () -> ShortcutApplication? = ShortcutApplication.current,
         makeConnection: ((VoiceCallbacks) -> VoiceConnection)? = nil) {
        self.config = config
        self.makeConnection = makeConnection ?? { callbacks in
            let expectedName = config.bleName.trimmingCharacters(in: .whitespacesAndNewlines)
            return BLELink(onEvent: callbacks.event, onAudio: callbacks.audio,
                           onLinkLost: callbacks.lost, onPhase: callbacks.phase,
                           expectedDeviceName: expectedName.isEmpty ? nil : expectedName)
        }
        self.frontmostApplication = frontmostApplication
        self.keyboard = keyboard; injectedSink = sink
        self.passwordInput = passwordInput
        sinkOutputSubstr = config.outputSubstr
        injector = try? KeyInjector(spec: config.hotkeyKey, mode: config.hotkeyMode, keyboard: keyboard)
        enterInjector = try? KeyInjector(spec: "enter", mode: "tap", keyboard: keyboard)
        self.sink = sink ?? AudioSink(outputSubstr: config.outputSubstr)
        if injector == nil { lastError = "快捷键配置无效" }
    }

    /// 配置热生效：空闲时立即重建组件；录音或按键进行中则挂起，到周期边界再换。
    func apply(_ newConfig: AppConfig) {
        locked {
            guard newConfig != (pendingApply ?? config) else { return }
            guard !active, injector?.active != true else { pendingApply = newConfig; return }
            config = newConfig
            rebuildComponents()
        }
    }

    private func rebuildComponents() {
        if let pendingApply { config = pendingApply }
        pendingApply = nil
        injector = try? KeyInjector(spec: config.hotkeyKey, mode: config.hotkeyMode, keyboard: keyboard)
        if injector == nil {
            lastError = "快捷键配置无效"
        } else if lastError.hasPrefix("快捷键配置无效") {
            lastError = ""
            onDiagnostics?(sink.health, "")
        }
        Log.line("[config] 已热生效：\(config.inputSource.globalTitle)，快捷键 \(config.hotkeyKey)/\(config.hotkeyMode)")
        guard injectedSink == nil, sinkOutputSubstr != config.outputSubstr else { return }
        let old = sink
        sinkOutputSubstr = config.outputSubstr
        sink = AudioSink(outputSubstr: config.outputSubstr)
        old.shutdown()
        Log.line("[config] 声卡已切换为「\(config.outputSubstr)」")
    }

    private func makeInjector(_ shortcut: AppShortcut) throws -> KeyInjector {
        try KeyInjector(spec: shortcut.hotkeyKey, mode: shortcut.hotkeyMode,
                        keyboard: keyboard, stopSpec: shortcut.stopHotkeyKey)
    }

    var hotkeyReady: Bool {
        locked {
            if active { return injector?.ready ?? false }
            return (try? makeInjector(config.shortcut(for: frontmostApplication())))?.ready ?? false
        }
    }

    var shortcutDescription: String {
        locked { (sessionShortcut ?? config.shortcut(for: frontmostApplication())).description }
    }

    var currentShortcut: AppShortcut {
        locked { sessionShortcut ?? config.shortcut(for: frontmostApplication()) }
    }

    var hotkeyIssue: String {
        locked {
            guard keyboard.permitted else { return "辅助功能权限未就绪：请在系统设置中开启 AI语音输入" }
            do { _ = try makeInjector(sessionShortcut ?? config.shortcut(for: frontmostApplication())) }
            catch { return "快捷键配置无效：\(error)" }
            return ""
        }
    }

    var isRecording: Bool { locked { active } }
    var errorMessage: String { locked { lastError } }
    func setQuotaPayload(_ data: Data?) {
        locked {
            latestQuotaPayloads = data.map { QuotaFirmwarePayloads(legacy: $0, v2Items: [$0]) }
        }
    }

    func setQuotaPayloads(_ payloads: QuotaFirmwarePayloads?) {
        locked { latestQuotaPayloads = payloads }
    }

    func start() {
        locked {
            guard engineTask == nil, !stopped else { return }
            engineTask = Task { await self.runLoop() }
        }
    }

    func reconnect() {
        locked {
            guard !stopped else { return }
            Log.line("[link] 手动重连（用户点击）")
            reconnectRequested = true; onPhase?(.lost)
            finish(drain: false); link?.shutdown()
        }
    }

    func shutdown() {
        locked {
            guard !stopped else { return }
            stopped = true; epoch = UUID(); engineTask?.cancel()
            onPhase?(.lost)
            finish(drain: false) // Synchronous key-up before process termination.
            link?.shutdown(); link = nil; sink.shutdown()
        }
    }

    private func runLoop() async {
        while !Task.isCancelled && !locked({ stopped }) {
            let id = UUID()
            let connection: VoiceConnection = locked {
                cycleCount += 1
                if pendingApply != nil { rebuildComponents() }
                Log.line("[link] 周期 #\(cycleCount) 开始")
                epoch = id; linkLost = false; lastSeq = nil; lowPowerHeartbeat = false
                supportsQuota = false; supportsQuotaV2 = false; lastSentQuotaPackets = []
                let cb = VoiceCallbacks(
                    event: { [weak self] data in self?.inSession(id) { self?.handleEvent(data) } },
                    audio: { [weak self] data in self?.inSession(id) { self?.handleAudio(data) } },
                    lost: { [weak self] in self?.inSession(id) { self?.linkLost = true; self?.finish(drain: false) } },
                    phase: { [weak self] phase in self?.inSession(id) { self?.onPhase?(phase) } })
                let result = makeConnection(cb); link = result; return result
            }
            var failed = false
            do {
                try await connection.connectAndSubscribe(scanTimeout: 10)
                // 新周期连接成功：清掉上一周期的旧错误记录，避免横幅滞留历史报错。
                locked {
                    if !lastError.isEmpty { lastError = ""; onDiagnostics?(sink.health, "") }
                }
                Log.line("[link] 就绪：按住 ▲ 说话")
                await runSession(connection)
            } catch {
                failed = true
                locked { if !stopped && !reconnectRequested { report("蓝牙连接：\(error)") } }
            }
            connection.shutdown()
            locked { if epoch == id { link = nil; finish(drain: false) } }
            let delay: TimeInterval = locked {
                if reconnectRequested { reconnectRequested = false; return 0.1 }
                return failed ? 1 : 0.2
            }
            Log.line("[link] 周期 #\(cycleCount) 结束 failed=\(failed)，\(delay)s 后重试")
            let deadline = now() + delay
            while now() < deadline && !Task.isCancelled && !locked({ stopped || reconnectRequested }) {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private func runSession(_ connection: VoiceConnection) async {
        var statusAt = -Double.infinity
        var lastReadiness: [Bool] = []
        while !Task.isCancelled && !locked({ stopped || linkLost }) {
            checkHealth()
            let health = sink.health
            let readiness = [health.ready, hotkeyReady]
            // Legacy firmware disconnects after 6s: use slow idle reports only
            // after a 1.3+ device announces support. Readiness changes send now.
            let interval: TimeInterval = locked { lowPowerHeartbeat && !active ? 10 : 1 }
            if readiness != lastReadiness || now() - statusAt >= interval {
                statusAt = now()
                lastReadiness = readiness
                let payload: [String: Any] = ["type": "pc.status", "audioReady": health.ready,
                    "hotkeyReady": readiness[1], "appVersion": "1.6.0"]
                locked { onDiagnostics?(health, lastError) }
                do { try await connection.writeCMD(JSONSerialization.data(withJSONObject: payload)) }
                catch { locked { report("PC 状态回报失败：\(error)"); finish(drain: false) }; return }
            }
            let (packetsToSend, prevPackets): ([Data], [Data]) = locked {
                guard supportsQuota, !active, let payloads = latestQuotaPayloads else { return ([], []) }
                let target = supportsQuotaV2 ? payloads.v2Items : [payloads.legacy]
                guard target != lastSentQuotaPackets else { return ([], []) }
                return (target, lastSentQuotaPackets)
            }
            if !packetsToSend.isEmpty {
                for (idx, packet) in packetsToSend.enumerated() {
                    if prevPackets.count == packetsToSend.count && idx < prevPackets.count && prevPackets[idx] == packet {
                        continue
                    }
                    do {
                        try await connection.writeCMD(packet)
                        Log.line("[quota] 已推送固件 \(String(data: packet, encoding: .utf8) ?? "")")
                    } catch {
                        locked { report("AI 额度推送失败：\(error)"); finish(drain: false) }
                        return
                    }
                }
                locked { lastSentQuotaPackets = packetsToSend }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private func inSession(_ id: UUID, _ body: () -> Void) {
        locked { if !stopped && epoch == id { body() } }
    }

    private func report(_ message: String) {
        if lastError != message { Log.line("[error] \(message)") }
        lastError = message; onDiagnostics?(sink.health, message)
    }

    // Internal test entry points; tests inject a keyboard and audio output, no permissions.
    func handleEvent(_ data: Data) {
        locked {
            guard !stopped, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = obj["event"] as? String else { return }
            switch event {
            case "device.hello":
                handleDeviceHello(obj)
            case "voice.start":
                handleVoiceStart()
            case "voice.end":
                handleVoiceEnd(obj)
            case "key.action":
                handleKeyAction(obj)
            default: break
            }
        }
    }

    // MARK: - 事件分发（自 handleEvent 拆分以守复杂度门禁）

    private func handleDeviceHello(_ obj: [String: Any]) {
          let version = obj["firmware"] as? String ?? "0"
          lowPowerHeartbeat = version.compare("1.3.0", options: .numeric) != .orderedAscending
          supportsQuota = version.compare("1.5.0", options: .numeric) != .orderedAscending
          supportsQuotaV2 = version.compare("1.6.0", options: .numeric) != .orderedAscending
          Log.line("[evt] 设备上线(device.hello) firmware=\(obj["firmware"] ?? "legacy") proto=\(obj["proto"] ?? 2)")
    }

    private func handleVoiceStart() {
          guard !active else { return }
          guard boundDeviceMatches() else {
              report("已拒绝未绑定设备的语音操作")
              return
          }
          let application = frontmostApplication()
          let shortcut = config.shortcut(for: application)
          do { injector = try makeInjector(shortcut) }
          catch { report("快捷键配置无效：\(error)"); return }
          guard let injector, injector.ready else { report("辅助功能权限或快捷键未就绪"); finish(drain: false); return }
          guard sink.ready else { report(sink.health.fault); finish(drain: false); return }
          sink.beginSession()
          do { try injector.start() }
          catch { report("快捷键注入失败：\(error)"); finish(drain: false); return }
          sessionApplication = shortcut.bundleID.isEmpty ? nil : application
          sessionShortcut = shortcut
          Log.line("[key] \(shortcut.description)")
          audioGeneration = sink.health.generation
          audioBlocks = 0; lastSeq = nil; lastAudioAt = now(); active = true
          sleepActivity = ProcessInfo.processInfo.beginActivity(
              options: .idleSystemSleepDisabled, reason: "语音录入中")
          onRecording?(true); Log.line("[evt] 设备开始说话(voice.start)")
    }

    private func handleVoiceEnd(_ obj: [String: Any]) {
          guard active else { return }
          if let expected = obj["blocks"] as? Int, expected != audioBlocks {
              report("音频块缺失：设备 \(expected)，电脑 \(audioBlocks)")
          }
          finish(drain: true)
          let s = sink.health
          Log.line("[evt] 设备结束说话(voice.end),收到音频块=\(audioBlocks) decoded=\(s.decoded) scheduled=\(s.scheduled) played=\(s.played) dropped=\(s.dropped)")
    }

    private func handleKeyAction(_ obj: [String: Any]) {
          if obj["action"] as? String == "password" {
              Log.line("[password] 收到设备长按事件")
              guard !active, injector?.active != true else {
                  Log.line("[password] 录音中，忽略密码操作")
                  return
              }
              do {
                  let filled = try passwordInput.trigger(config: config.passwordInput, deviceID: link?.deviceIdentifier)
                  if filled, lastError.hasPrefix("密码填充：") {
                      lastError = ""; onDiagnostics?(sink.health, "")
                  }
              } catch {
                  // Log every attempt, even if report() deduplicates the banner.
                  Log.line("[password] 操作失败：\(error.localizedDescription)")
                  report("密码填充：\(error.localizedDescription)")
              }
              return
          }
          guard boundDeviceMatches() else {
              report("已拒绝未绑定设备的按键操作")
              return
          }
          guard obj["action"] as? String == "enter", now() - lastEnterAt >= 0.35 else { return }
          if active || injector?.active == true { finish(drain: false) }
          guard enterInjector?.ready == true else { report("辅助功能权限未就绪，无法发送回车"); return }
          do { try enterInjector?.click(); lastEnterAt = now() }
          catch { report("回车注入失败：\(error)") }
    }

    /// 已在密码设置中绑定设备时，所有设备动作（语音/回车/密码）只接受该设备；
    /// 未绑定时维持发现即连的兼容行为（BLE 广播名校验在 BLELink 连接层把关）。
    private func boundDeviceMatches() -> Bool {
        let bound = config.passwordInput.deviceID?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !bound.isEmpty else { return true }
        return link?.deviceIdentifier == bound
    }

    func handleAudio(_ payload: Data) {
        locked {
            let bytes = [UInt8](payload)
            guard !stopped, active, bytes.count == 806, bytes[1] == 0x80 else { return }
            let seq = bytes[0]
            if let old = lastSeq {
                let delta = (Int(seq) - Int(old)) & 255
                guard delta > 0 && delta < 128 else { return }
            }
            lastSeq = seq; lastAudioAt = now(); audioBlocks += 1
            if audioBlocks == 1 { Log.line("[audio] 已收到设备首个音频块，入队解码") }
            sink.writeBlock(Data(bytes.dropFirst(2)))
        }
    }

    func checkHealth() {
        locked {
            guard active else { return }
            let health = sink.health
            if now() - lastAudioAt > 2.5 || !health.ready || health.generation != audioGeneration || !hotkeyReady {
                report("语音通道中断，已停止传音并释放快捷键"); finish(drain: false)
            }
        }
    }

    private func finish(drain: Bool) {
        active = false
        if let token = sleepActivity { ProcessInfo.processInfo.endActivity(token); sleepActivity = nil }
        if drain { sink.drain(timeout: 0.8) } else { sink.clear() }
        let focusChanged = sessionApplication != nil && sessionApplication != frontmostApplication()
        injector?.stop(sendTap: !focusChanged)
        if focusChanged && sessionShortcut?.hotkeyMode == "tap" {
            report("前台软件已切换，未发送结束快捷键；请回到原软件结束语音输入")
        }
        sessionApplication = nil; sessionShortcut = nil
        if pendingApply != nil { rebuildComponents() }
        onRecording?(false)
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
}
