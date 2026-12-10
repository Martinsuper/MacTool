//
// SemanticVersion.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 语义化版本（docs/plugin-sdk-protocol.md 第 2.1 节；SemVer 2.0.0 规则）：
// - 主/次/修订号与预发布优先级、构建元数据规则全部按 SemVer 实现：
//   · 构建元数据不参与优先级比较；
//   · 无预发布 > 有预发布；预发布标识按点分段比较，数字段按数值比较
//     且小于字母数字段，字母数字段按 ASCII 字节序比较，前缀相等时
//     段多者优先级高。
// - 非法版本（空串、缺段、多余段、前导零、非法字符、数值溢出）与
//   负数主/次/修订号全部抛错，绝不静默截断或按字符串排序。
//

/// 语义化版本解析/构造错误。
public enum SemanticVersionError: Error, Equatable, Sendable {
    /// 空字符串。
    case empty
    /// 主/次/修订号不足或超过三段。
    case invalidCoreComponentCount
    /// 核心段非法（空段、非数字字符或前导零）。
    case invalidCoreComponent(String)
    /// 核心段数值溢出。
    case coreComponentOverflow(String)
    /// 主/次/修订号为负数（组件式构造）。
    case negativeComponent
    /// 预发布标识非法（空段、非法字符、数字段前导零）。
    case invalidPrerelease
    /// 构建元数据非法（空段或非法字符）。
    case invalidBuild
    /// 出现多个 "+" 或多个 "-" 引起结构歧义。
    case malformedStructure
}

/// 语义化版本：主/次/修订号 + 可选预发布 + 可选构建元数据。
/// 优先级比较忽略构建元数据；`Equatable`/`Hashable` 与优先级一致。
public struct SemanticVersion:
    Sendable, Comparable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    /// 预发布标识：已规范化的分段（数字段无前导零）。
    public let major: Int
    public let minor: Int
    public let patch: Int
    /// 预发布分段；空数组表示正式版。
    public let prerelease: [String]
    /// 构建元数据分段；不参与优先级与相等判断。
    public let buildMetadata: [String]

    /// 组件式构造：预发布与构建以原始字符串传入（空串表示缺失），
    /// 校验规则与解析构造一致。
    public init(
        major: Int,
        minor: Int,
        patch: Int,
        prerelease: String = "",
        build: String = ""
    ) throws {
        guard major >= 0, minor >= 0, patch >= 0 else {
            throw SemanticVersionError.negativeComponent
        }
        let core = try Self.parseCoreComponents(major: major, minor: minor, patch: patch)
        self.major = core.major
        self.minor = core.minor
        self.patch = core.patch
        self.prerelease = try Self.parsePrerelease(prerelease)
        self.buildMetadata = try Self.parseBuildMetadata(build)
    }

    /// 解析式构造：接受形如 `1.2.3-rc.1+build.5` 的完整字符串，
    /// 拒绝一切非法形式（含空白、前导零、溢出与结构歧义）。
    public init(parsing raw: String) throws {
        guard !raw.isEmpty else { throw SemanticVersionError.empty }
        guard !raw.contains(where: { $0 == " " || $0 == "\t" }) else {
            throw SemanticVersionError.invalidCoreComponent(raw)
        }
        // 构建元数据：最多一个 "+"，且不能在核心段之前出现。
        let plusParts = raw.split(separator: "+", omittingEmptySubsequences: false)
        guard plusParts.count <= 2 else { throw SemanticVersionError.malformedStructure }
        if plusParts.count == 2, plusParts[1].isEmpty {
            throw SemanticVersionError.invalidBuild
        }
        let buildPart = plusParts.count == 2 ? String(plusParts[1]) : ""
        let coreAndPre = String(plusParts[0])
        guard !coreAndPre.isEmpty else { throw SemanticVersionError.malformedStructure }

        // 预发布：核心段后的第一个 "-"；"1.0.0-" 的空预发布非法。
        let dashParts = coreAndPre.split(
            separator: "-", maxSplits: 1, omittingEmptySubsequences: false
        )
        let corePart = String(dashParts[0])
        if dashParts.count == 2, dashParts[1].isEmpty {
            throw SemanticVersionError.invalidPrerelease
        }
        let prereleasePart = dashParts.count == 2 ? String(dashParts[1]) : ""

        let coreSegments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard coreSegments.count == 3 else {
            throw SemanticVersionError.invalidCoreComponentCount
        }
        let major = try Self.parseCoreSegment(String(coreSegments[0]), error: .invalidCoreComponent(corePart))
        let minor = try Self.parseCoreSegment(String(coreSegments[1]), error: .invalidCoreComponent(corePart))
        let patch = try Self.parseCoreSegment(String(coreSegments[2]), error: .invalidCoreComponent(corePart))

        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = try Self.parsePrerelease(prereleasePart)
        self.buildMetadata = try Self.parseBuildMetadata(buildPart)
    }

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public var description: String {
        var text = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty { text += "-" + prerelease.joined(separator: ".") }
        if !buildMetadata.isEmpty { text += "+" + buildMetadata.joined(separator: ".") }
        return text
    }

    public var debugDescription: String { "SemanticVersion(\(description))" }

    // MARK: - 优先级比较（SemVer 2.0.0）

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return comparePrerelease(lhs.prerelease, rhs.prerelease) < 0
    }

    /// 相等语义与优先级一致：构建元数据不参与。
    public static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.major == rhs.major
            && lhs.minor == rhs.minor
            && lhs.patch == rhs.patch
            && lhs.prerelease == rhs.prerelease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(prerelease)
    }

    /// 预发布比较：空（正式版）大于任何预发布；
    /// 逐段比较——数字段按数值（无前导零，先比长度再比字节序）、
    /// 字母数字段按 ASCII 字节序、数字段小于字母数字段；
    /// 前缀相等时段多者优先级高。返回 -1 / 0 / 1。
    private static func comparePrerelease(
        _ lhs: [String], _ rhs: [String]
    ) -> Int {
        switch (lhs.isEmpty, rhs.isEmpty) {
        case (true, true): return 0
        case (true, false): return 1
        case (false, true): return -1
        case (false, false): break
        }
        let commonCount = min(lhs.count, rhs.count)
        for index in 0..<commonCount {
            let result = comparePrereleaseIdentifier(lhs[index], rhs[index])
            if result != 0 { return result }
        }
        if lhs.count == rhs.count { return 0 }
        return lhs.count < rhs.count ? -1 : 1
    }

    private static func comparePrereleaseIdentifier(
        _ lhs: String, _ rhs: String
    ) -> Int {
        let leftNumeric = isNumericIdentifier(lhs)
        let rightNumeric = isNumericIdentifier(rhs)
        switch (leftNumeric, rightNumeric) {
        case (true, true):
            // 无前导零保证：先比位数，再比字节序。
            if lhs.count != rhs.count {
                return lhs.count < rhs.count ? -1 : 1
            }
            return compareASCIIBytes(lhs, rhs)
        case (true, false):
            return -1
        case (false, true):
            return 1
        case (false, false):
            // SemVer 要求 ASCII 字典序；用 UTF-8 字节序避免本地化比较。
            return compareASCIIBytes(lhs, rhs)
        }
    }

    /// ASCII 字节序比较（Swift 字符串比较是本地化感知的，不适用）。
    private static func compareASCIIBytes(_ lhs: String, _ rhs: String) -> Int {
        if lhs == rhs { return 0 }
        return lhs.utf8.lexicographicallyPrecedes(rhs.utf8) ? -1 : 1
    }

    private static func isNumericIdentifier(_ identifier: String) -> Bool {
        !identifier.isEmpty && identifier.allSatisfy { character in
            guard let ascii = character.asciiValue else { return false }
            return ascii >= 0x30 && ascii <= 0x39
        }
    }

    // MARK: - 解析辅助

    private struct CoreComponents {
        let major: Int
        let minor: Int
        let patch: Int
    }

    private static func parseCoreComponents(major: Int, minor: Int, patch: Int) throws -> CoreComponents {
        CoreComponents(major: major, minor: minor, patch: patch)
    }

    /// 核心段：非空、纯数字、无前导零且不溢出 Int。
    private static func parseCoreSegment(
        _ segment: String, error: SemanticVersionError
    ) throws -> Int {
        if segment.isEmpty { throw error }
        for character in segment {
            guard let ascii = character.asciiValue, ascii >= 0x30, ascii <= 0x39 else {
                throw error
            }
        }
        if segment.count > 1, segment.first == "0" {
            throw SemanticVersionError.invalidCoreComponent(segment)
        }
        guard let value = Int(segment) else {
            throw SemanticVersionError.coreComponentOverflow(segment)
        }
        return value
    }

    /// 预发布：按 "." 分段；每段非空、字符限于 [0-9A-Za-z-]；
    /// 数字段不得有前导零。空预发布（无 "-"）合法。
    private static func parsePrerelease(_ raw: String) throws -> [String] {
        guard !raw.isEmpty else { return [] }
        let identifiers = raw.split(separator: ".", omittingEmptySubsequences: false)
        var parsed: [String] = []
        parsed.reserveCapacity(identifiers.count)
        for identifier in identifiers {
            let text = String(identifier)
            guard !text.isEmpty else { throw SemanticVersionError.invalidPrerelease }
            for character in text {
                guard isPrereleaseOrBuildCharacter(character) else {
                    throw SemanticVersionError.invalidPrerelease
                }
            }
            if isNumericIdentifier(text), text.count > 1, text.first == "0" {
                throw SemanticVersionError.invalidPrerelease
            }
            parsed.append(text)
        }
        return parsed
    }

    /// 构建元数据：按 "." 分段；每段非空、字符限于 [0-9A-Za-z-]；
    /// 允许前导零。空构建（无 "+"）合法。
    private static func parseBuildMetadata(_ raw: String) throws -> [String] {
        guard !raw.isEmpty else { return [] }
        let identifiers = raw.split(separator: ".", omittingEmptySubsequences: false)
        var parsed: [String] = []
        parsed.reserveCapacity(identifiers.count)
        for identifier in identifiers {
            let text = String(identifier)
            guard !text.isEmpty else { throw SemanticVersionError.invalidBuild }
            for character in text {
                guard isPrereleaseOrBuildCharacter(character) else {
                    throw SemanticVersionError.invalidBuild
                }
            }
            parsed.append(text)
        }
        return parsed
    }

    private static func isPrereleaseOrBuildCharacter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        switch ascii {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: return true
        default: return false
        }
    }
}

extension SemanticVersion: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        do {
            try self.init(parsing: raw)
        } catch let error as SemanticVersionError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "语义化版本被拒绝：\(error)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
