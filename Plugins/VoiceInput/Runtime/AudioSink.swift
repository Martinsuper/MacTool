import Foundation

struct AudioHealth {
    var ready = false
    var fault = ""
    var route = ""
    var generation: UInt64 = 0
    var received = 0, decoded = 0, scheduled = 0, played = 0, dropped = 0
    var peak = 0.0, rms = 0.0, clipping = 0.0
}

/// The queue owns output lifecycle, buffers, counters, and session generation.
final class AudioSink: @unchecked Sendable {
    private let fifo = DispatchQueue(label: "aivoice.sink")
    private let output: AudioOutput
    private let outputName: String
    private let clock: () -> TimeInterval
    private var pending: [[Int16]] = []
    private var scheduled: [UInt64: TimeInterval] = [:]
    private var nextToken: UInt64 = 0
    private var state = AudioHealth()
    private var stopped = false
    private var retryAt: TimeInterval = 0
    private var validatedAt: TimeInterval = -.infinity
    private var scheduler: DispatchSourceTimer?

    init(outputSubstr: String, output: AudioOutput? = nil, startScheduler: Bool = true,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.outputName = outputSubstr
        self.output = output ?? EngineAudioOutput()
        self.clock = clock
        fifo.sync { maintain() }
        if startScheduler {
            let timer = DispatchSource.makeTimerSource(queue: fifo)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10))
            timer.setEventHandler { [weak self] in self?.pump() }
            timer.resume(); scheduler = timer
        }
    }

    var health: AudioHealth {
        fifo.sync {
            if state.ready && !output.isRunning { invalidate("音频引擎已停止，正在恢复") }
            return state
        }
    }

    var ready: Bool { health.ready }

    private func cancelBuffers() {
        state.generation &+= 1
        state.dropped += pending.count + scheduled.count
        pending.removeAll(); scheduled.removeAll()
        output.abortPlayback()
    }

    private func invalidate(_ message: String) {
        cancelBuffers(); output.shutdown()
        state.ready = false
        if state.fault != message { Log.line("[audio] \(message)") }
        state.fault = message
        retryAt = clock() + 2
    }

    private func maintain() {
        guard !stopped else { return }
        let now = clock()
        if state.ready {
            if !output.isRunning { invalidate("音频引擎已停止，正在恢复"); return }
            if let oldest = scheduled.values.min(), now - oldest > 2 {
                invalidate("音频播放无进展，正在恢复"); return
            }
            if now - validatedAt >= 2 {
                do { try output.validate(); validatedAt = now }
                catch { invalidate(String(describing: error)) }
            }
        } else if now >= retryAt {
            do {
                try output.start(matching: outputName)
                guard output.isRunning else { throw SinkError.bindFailed("音频引擎未启动") }
                state.generation &+= 1
                state.ready = true; state.fault = ""; state.route = output.route
                validatedAt = now
                Log.line("[audio] 麦克风路由就绪 → \(state.route)")
            } catch { invalidate(String(describing: error)) }
        }
    }

    /// Public health tick is also used by the regression tests with a fake clock/output.
    func tick() { fifo.sync { pump() } }
    private func pump() {
        maintain()
        guard !stopped, state.ready, scheduled.count < 5, !pending.isEmpty else { return }
        let samples = pending.removeFirst()
        nextToken &+= 1
        let token = nextToken, generation = state.generation
        scheduled[token] = clock()
        do {
            try output.schedule(samples) { [weak self] in
                guard let self else { return }
                self.fifo.async {
                    guard self.state.generation == generation,
                          self.scheduled.removeValue(forKey: token) != nil else { return }
                    self.state.played += 1
                }
            }
            state.scheduled += 1
        } catch { invalidate(String(describing: error)) }
    }

    func writeBlock(_ block: Data) {
        fifo.async { [self] in
            guard !stopped, state.ready else { return }
            state.received += 1
            guard block.count == ADPCM.blockBytes, let samples = ADPCM.decode(block: block) else {
                state.dropped += 1; return
            }
            state.decoded += 1
            var sum = 0.0, peak = 0.0, clipped = 0
            for sample in samples {
                let value = Double(sample)
                sum += value * value; peak = max(peak, abs(value))
                if sample == .min || sample == .max { clipped += 1 }
            }
            state.peak = peak / 32768
            state.rms = sqrt(sum / Double(samples.count)) / 32768
            state.clipping = Double(clipped) / Double(samples.count)
            if pending.count >= 5 { pending.removeFirst(); state.dropped += 1 }
            pending.append(samples)
        }
    }

    func beginSession() {
        fifo.sync {
            cancelBuffers()
            let generation = state.generation, ready = state.ready, fault = state.fault, route = state.route
            state = AudioHealth(ready: ready, fault: fault, route: route, generation: generation)
        }
    }

    func clear() { fifo.sync { cancelBuffers() } }
    func drain(timeout: TimeInterval = 0.8) {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if fifo.sync(execute: { pending.isEmpty && scheduled.isEmpty }) { return }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            Thread.sleep(forTimeInterval: 0.01)
        } while true
        clear() // Includes buffers already scheduled in the player.
    }

    func shutdown() {
        fifo.sync {
            guard !stopped else { return }
            stopped = true; scheduler?.cancel(); scheduler = nil
            cancelBuffers(); output.shutdown(); state.ready = false
        }
    }
}
