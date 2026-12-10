//
// VersionRange.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 版本范围语法（docs/plugin-development.md 第 5.1 节已审阅示例
// `">=1.0.0 <2.0.0"`；docs/plugin-sdk-protocol.md 第 2.1 节）：
// - 范围表达式为空格分隔的比较器 AND 组合，支持 >=、>、<=、<、=
//   与裸版本（等价于 =）。
// - 预发布需显式匹配：带预发布的版本只有在某个比较器与它同属
//   [major, minor, patch] 且该比较器版本自身带预发布时才可能命中；
//   否则一律排除，绝不静默放宽。
// - 不支持的语法（^、~、*、||、逗号等）明确拒绝，不做字符串排序，
//   不做通配或区间推断。
//

/// 版本范围解析错误。
public enum VersionRangeError: Error, Equatable, Sendable {
    /// 空表达式。
    case empty
    /// 出现不支持的语法（如 ^、~、*、||、逗号）。
    case unsupportedSyntax(String)
    /// 比较器令牌非法；携带底层版本解析错误。
    case invalidComparator(token: String, underlying: SemanticVersionError)
}

/// 版本范围：一组比较器的 AND 组合。
public struct VersionRange: Sendable, Hashable, CustomStringConvertible {
    /// 比较运算符。
    public enum Operator: String, Sendable, CaseIterable, Hashable {
        case lt = "<"
        case le = "<="
        case gt = ">"
        case ge = ">="
        case eq = "="
    }

    /// 单个比较器：运算符 + 语义化版本（其预发布参与显式匹配规则，
    /// 构建元数据忽略）。
    public struct Comparator: Sendable, Hashable {
        public let op: Operator
        public let version: SemanticVersion

        public init(op: Operator, version: SemanticVersion) {
            self.op = op
            self.version = version
        }
    }

    private let comparators: [Comparator]

    /// 由比较器列表构造；至少需要一个比较器。
    public init(comparators: [Comparator]) throws {
        guard !comparators.isEmpty else { throw VersionRangeError.empty }
        self.comparators = comparators
    }

    /// 解析式构造：接受 `">=1.0.0 <2.0.0"` 等表达式；
    /// 空表达式、不支持语法与非法比较器均抛错。
    public init(parsing raw: String) throws {
        let trimmed = Self.trimSpacesAndTabs(raw)
        guard !trimmed.isEmpty else { throw VersionRangeError.empty }
        let tokens = trimmed.split(omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
        guard !tokens.isEmpty else { throw VersionRangeError.empty }
        var parsed: [Comparator] = []
        parsed.reserveCapacity(tokens.count)
        for token in tokens {
            parsed.append(try Self.parseComparator(String(token)))
        }
        self.comparators = parsed
    }

    /// 版本是否命中整个范围（所有比较器都满足，且预发布通过显式匹配）。
    public func contains(_ version: SemanticVersion) -> Bool {
        for comparator in comparators where !Self.satisfies(version, comparator: comparator) {
            return false
        }
        // 预发布需显式匹配：必须存在一个比较器，其版本带预发布且
        // 核心三元组与待测版本一致。
        if version.isPrerelease {
            return comparators.contains { comparator in
                comparator.version.isPrerelease
                    && comparator.version.major == version.major
                    && comparator.version.minor == version.minor
                    && comparator.version.patch == version.patch
            }
        }
        return true
    }

    public var description: String {
        comparators
            .map { comparator in "\(comparator.op.rawValue)\(comparator.version)" }
            .joined(separator: " ")
    }

    // MARK: - 解析与判定

    /// 仅裁剪首尾的空格与制表符（不依赖 Foundation）。
    private static func trimSpacesAndTabs(_ raw: String) -> String {
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end, raw[start] == " " || raw[start] == "\t" {
            start = raw.index(after: start)
        }
        while end > start {
            let previous = raw.index(before: end)
            guard raw[previous] == " " || raw[previous] == "\t" else { break }
            end = previous
        }
        return String(raw[start..<end])
    }

    private static func parseComparator(_ token: String) throws -> Comparator {
        for forbidden in ["^", "~", "*", "|", ","] where token.contains(forbidden) {
            throw VersionRangeError.unsupportedSyntax(token)
        }
        // 最长前缀优先：先判双字符运算符。
        var op: Operator?
        var versionPart = token
        if token.hasPrefix(">=") {
            op = .ge
        } else if token.hasPrefix("<=") {
            op = .le
        } else if token.hasPrefix(">") {
            op = .gt
        } else if token.hasPrefix("<") {
            op = .lt
        } else if token.hasPrefix("=") {
            op = .eq
        }
        if let matched = op {
            versionPart = String(token.dropFirst(matched.rawValue.count))
        } else {
            op = .eq
        }
        guard !versionPart.isEmpty else {
            throw VersionRangeError.invalidComparator(token: token, underlying: .empty)
        }
        do {
            let version = try SemanticVersion(parsing: versionPart)
            return Comparator(op: op ?? .eq, version: version)
        } catch let error as SemanticVersionError {
            throw VersionRangeError.invalidComparator(token: token, underlying: error)
        }
    }

    /// 单个比较器判定；完全基于 SemanticVersion 的优先级比较。
    private static func satisfies(_ version: SemanticVersion, comparator: Comparator) -> Bool {
        switch comparator.op {
        case .lt: return version < comparator.version
        case .le: return !(comparator.version < version)
        case .gt: return comparator.version < version
        case .ge: return !(version < comparator.version)
        case .eq: return version == comparator.version
        }
    }
}

extension VersionRange: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        do {
            try self.init(parsing: raw)
        } catch let error as VersionRangeError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "版本范围被拒绝：\(error)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
