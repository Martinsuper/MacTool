import Foundation

/// Application header is part of the ATT payload, including on MTU 23 links.
struct VoiceFrame {
    let type: UInt8
    let sequence: UInt8
    let payload: Data
}

struct VoiceFrameAssembler {
    private struct Partial {
        let total: Int
        let started: TimeInterval
        var slots: [Int: Data] = [:]
        var bytes = 0
    }

    private var partials: [UInt16: Partial] = [:]
    private(set) var dropped = 0
    var pendingCount: Int { partials.count }

    mutating func reset() { partials.removeAll() }

    mutating func consume(_ data: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> VoiceFrame? {
        let expired = partials.filter { now - $0.value.started > 2 }.map(\.key)
        for key in expired { partials.removeValue(forKey: key); dropped += 1 }
        let bytes = [UInt8](data)
        guard bytes.count > 4, bytes.count <= 244 else { dropped += 1; return nil }
        let type = bytes[0], seq = bytes[1], index = Int(bytes[2]), total = Int(bytes[3])
        guard type == 1 || type == 2, total > 0, total <= 64, index < total else {
            dropped += 1; return nil
        }
        let key = UInt16(type) << 8 | UInt16(seq)
        let limit = type == 1 ? ADPCM.blockBytes : 1024
        if partials[key] == nil && partials.count >= 8,
           let oldest = partials.min(by: { $0.value.started < $1.value.started })?.key {
            partials.removeValue(forKey: oldest); dropped += 1
        }
        var part = partials[key] ?? Partial(total: total, started: now)
        guard part.total == total else { partials.removeValue(forKey: key); dropped += 1; return nil }
        let payload = Data(bytes.dropFirst(4))
        if let old = part.slots[index] {
            if old != payload { partials.removeValue(forKey: key); dropped += 1 }
            return nil
        }
        part.bytes += payload.count
        guard part.bytes <= limit else { partials.removeValue(forKey: key); dropped += 1; return nil }
        part.slots[index] = payload
        guard part.slots.count == total else { partials[key] = part; return nil }
        partials.removeValue(forKey: key)
        guard type != 1 || part.bytes == ADPCM.blockBytes else { dropped += 1; return nil }
        var result = Data()
        for i in 0..<total {
            guard let slot = part.slots[i] else { dropped += 1; return nil }
            result.append(slot)
        }
        return VoiceFrame(type: type, sequence: seq, payload: result)
    }
}
