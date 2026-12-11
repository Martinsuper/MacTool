import Foundation

// MARK: - 账户作用域

/// 账户标识：插件内由宿主/用户选择的账户引用，与插件 ID 共同构成
/// 凭据与文件根目录的作用域键。不透明、可比较、可发送；非法值一律拒绝。
public struct PluginAccountID: Sendable, Hashable, CustomStringConvertible {
    /// 账户标识最大字节数。
    public static let maximumBytes = 128

    /// 传输用原始字符串。
    public let rawValue: String

    /// 公开构造：非空、可见 ASCII、无路径分隔符与控制字符。
    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw PluginError.permissionDenied("账户标识不能为空")
        }
        guard rawValue.utf8.count <= Self.maximumBytes else {
            throw PluginError.permissionDenied("账户标识超过 \(Self.maximumBytes) 字节上限")
        }
        for scalar in rawValue.unicodeScalars {
            let value = scalar.value
            let visibleASCII = value >= 0x21 && value <= 0x7E
            let pathSeparator = value == 0x2F || value == 0x5C
            guard visibleASCII, !pathSeparator else {
                throw PluginError.permissionDenied("账户标识含非法字符")
            }
        }
        self.rawValue = rawValue
    }

    public var description: String { "PluginAccountID(\(rawValue))" }
}
