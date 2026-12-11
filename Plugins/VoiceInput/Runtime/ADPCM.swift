import Foundation

/// IMA ADPCM 解码（与固件 main/voice_input/adpcm.c 及 Python adpcm.py 逐位一致）。
///
/// 块格式（804 字节 = 100ms @16kHz）：
/// `[int16 LE predictor][uint8 index][uint8 rsv]` + 1600 个半字节（低 nibble 先）。
/// 每块自带头，块间无状态：丢块只损失该 100ms。
enum ADPCM {
    static let headerBytes = 4
    static let blockSamples = 1600
    static let blockBytes = 804

    /// 标准 IMA step 表（89 项）
    static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21,
        23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66,
        73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209,
        230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484,
        7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350,
        22385, 24623, 27086, 29794, 32767,
    ]
    static let indexDelta = [-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8]

    /// 解码一个 804 字节块 → 1600 个 Int16 样本。长度不足返回 nil。
    static func decode(block data: Data) -> [Int16]? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 + blockSamples / 2 else { return nil }

        // 块头：predictor 为 int16 小端（二补码）
        var raw = Int(bytes[0]) | (Int(bytes[1]) << 8)
        if raw > 32767 { raw -= 0x10000 }
        var predictor = raw
        var index = min(max(Int(bytes[2]), 0), 88)
        // bytes[3] 保留字段，忽略

        var samples = [Int16](repeating: 0, count: blockSamples)
        samples[0] = Int16(clamping: predictor)

        var r = headerBytes
        for i in 1..<blockSamples {
            // 低 nibble 先：奇数序号样本取当前字节低位，偶数序号取高位并推进
            let code = (i & 1) == 1 ? (bytes[r] & 0x0F) : ((bytes[r] >> 4) & 0x0F)
            if (i & 1) == 0 { r += 1 }

            let step = stepTable[index]
            var diffq = step >> 3
            if code & 4 != 0 { diffq += step }
            if code & 2 != 0 { diffq += step >> 1 }
            if code & 1 != 0 { diffq += step >> 2 }
            predictor += (code & 8) != 0 ? -diffq : diffq
            predictor = min(max(predictor, -32768), 32767)
            index = min(max(index + indexDelta[Int(code)], 0), 88)
            samples[i] = Int16(clamping: predictor)
        }
        return samples
    }
}
