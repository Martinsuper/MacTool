//
// DevProfileIsolationTests.swift
// MacTool 插件平台 · MacToolPlatformTests · DevProfile
//
// T35 独立开发宿主与 profile 隔离单元测试（纯逻辑 + 临时目录，
// 严禁真实睡眠、不触碰真实偏好域/真实目录）：
// - 生产/开发命名空间派生值互不相同且互不为前缀；开发数据目录
//   位于注入基目录的开发段内，与生产目录无祖先关系；
// - 相对/空基目录结构化拒绝，错误为 PluginError.invalidState；
// - 开发 profile 标志（isDevelopment、默认假系统能力）与防误称
//   文案（含「不隔离 TCC」与「测试账户」语义）；
// - slug 校验全表、派生确定性与生产 bundle ID 逐字一致性；
// - 用例结尾资源计数归零（TemporaryPluginStorage 清理核销）。
//

import Foundation
import PlatformServices
import PluginSDK
import XCTest

final class DevProfileIsolationTests: XCTestCase {
    // MARK: - 断言辅助

    /// 断言两字符串互不为前缀（任一方向）。
    private func assertNeitherIsPrefixOfOther(
        _ lhs: String,
        _ rhs: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertNotEqual(lhs, rhs, file: file, line: line)
        XCTAssertFalse(rhs.hasPrefix(lhs), "「\(rhs)」不应以「\(lhs)」为前缀", file: file, line: line)
        XCTAssertFalse(lhs.hasPrefix(rhs), "「\(lhs)」不应以「\(rhs)」为前缀", file: file, line: line)
    }

    /// 判断 ancestor 是否为 descendant 本身或其祖先（按路径分量语义）。
    private func isEqualOrAncestor(_ ancestor: URL, _ descendant: URL) -> Bool {
        let ancestorPath = ancestor.standardizedFileURL.path
        let descendantPath = descendant.standardizedFileURL.path
        return descendantPath == ancestorPath
            || descendantPath.hasPrefix(ancestorPath + "/")
    }

    /// 断言抛错为 PluginError.invalidState（结构化拒绝）。
    private func assertThrowsInvalidState<T>(
        _ expression: @autoclosure () throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            _ = try expression()
            XCTFail("期望抛 PluginError.invalidState，但未抛错", file: file, line: line)
        } catch let pluginError as PluginError {
            XCTAssertEqual(pluginError.kind, .invalidState, file: file, line: line)
        } catch {
            XCTFail("期望 PluginError，实际：\(error)", file: file, line: line)
        }
    }

    // MARK: - 命名空间派生互异且互不为前缀

    func testProductionAndDevelopmentDerivedValuesAreDistinctAndNotPrefixRelated() {
        let production = HostInstallNamespace.production
        let development = HostInstallNamespace.developmentHost

        assertNeitherIsPrefixOfOther(production.preferenceDomain, development.preferenceDomain)
        assertNeitherIsPrefixOfOther(
            production.credentialServiceName,
            development.credentialServiceName
        )
        assertNeitherIsPrefixOfOther(production.dataDirectoryName, development.dataDirectoryName)

        // 派生值确由各自 bundle ID 派生（以 bundle ID 加分隔后缀开头）。
        XCTAssertTrue(production.preferenceDomain.hasPrefix(production.bundleIdentifier))
        XCTAssertTrue(development.preferenceDomain.hasPrefix(development.bundleIdentifier))
        XCTAssertTrue(production.credentialServiceName.hasPrefix(production.bundleIdentifier))
        XCTAssertTrue(development.credentialServiceName.hasPrefix(development.bundleIdentifier))

        // 偏好域/凭据服务名仅为标识符：不含路径分隔符，不落盘为路径。
        XCTAssertFalse(production.preferenceDomain.contains("/"))
        XCTAssertFalse(development.preferenceDomain.contains("/"))
        XCTAssertFalse(production.credentialServiceName.contains("/"))
        XCTAssertFalse(development.credentialServiceName.contains("/"))
        XCTAssertFalse(production.dataDirectoryName.contains("/"))
        XCTAssertFalse(development.dataDirectoryName.contains("/"))
    }

    func testProductionBundleIdentifierLiteralAndDevelopmentBundleIdentifierLiteral() {
        XCTAssertEqual(HostInstallNamespace.productionBundleIdentifier, "com.mactool.MacTool")
        XCTAssertEqual(
            HostInstallNamespace.developmentBundleIdentifier,
            "com.mactool.MacToolDevHost"
        )
        XCTAssertEqual(HostInstallNamespace.production.bundleIdentifier, "com.mactool.MacTool")
        XCTAssertEqual(
            HostInstallNamespace.developmentHost.bundleIdentifier,
            "com.mactool.MacToolDevHost"
        )
    }

    // MARK: - 数据目录派生位置与祖先关系

    func testDevelopmentDataDirectoryIsInsideInjectedBaseAndSiblingOfProduction() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }

        let base = storage.rootDirectoryURL
        let developmentURL = try HostInstallNamespace.developmentHost
            .dataDirectoryURL(baseDirectory: base)
        let productionURL = try HostInstallNamespace.production
            .dataDirectoryURL(baseDirectory: base)

        // 开发目录位于注入基目录的开发段内，直接子目录即开发段名。
        XCTAssertEqual(
            developmentURL.lastPathComponent,
            HostInstallNamespace.developmentHost.dataDirectoryName
        )
        XCTAssertEqual(
            developmentURL.deletingLastPathComponent().standardizedFileURL.path,
            base.standardizedFileURL.path
        )
        XCTAssertTrue(isEqualOrAncestor(base, developmentURL))
        XCTAssertNotEqual(developmentURL, base)

        // 与生产目录互不相等、互不为祖先（同为基目录直接子目录的兄弟段）。
        XCTAssertNotEqual(developmentURL, productionURL)
        XCTAssertFalse(isEqualOrAncestor(developmentURL, productionURL))
        XCTAssertFalse(isEqualOrAncestor(productionURL, developmentURL))
        XCTAssertEqual(
            productionURL.deletingLastPathComponent().standardizedFileURL.path,
            base.standardizedFileURL.path
        )

        storage.cleanup()
        assertNoLeaks(counter)
    }

    func testDevelopmentProfileDataDirectoryMatchesNamespaceDerivation() throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }

        let base = storage.rootDirectoryURL
        let profile = DevelopmentProfile(slug: try DevelopmentProfileSlug("dev"))
        let viaProfile = try profile.dataDirectoryURL(baseDirectory: base)
        let viaNamespace = try HostInstallNamespace.developmentHost
            .dataDirectoryURL(baseDirectory: base)
        XCTAssertEqual(viaProfile, viaNamespace)
        XCTAssertEqual(viaProfile.lastPathComponent, profile.dataDirectoryName)
        XCTAssertEqual(profile.preferenceDomain, HostInstallNamespace.developmentHost.preferenceDomain)
        XCTAssertEqual(
            profile.credentialServiceName,
            HostInstallNamespace.developmentHost.credentialServiceName
        )

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 基目录校验（相对/空拒绝）

    func testRelativeAndEmptyBaseDirectoriesAreRejected() throws {
        let counter = ResourceCounter()
        let relativeBase = URL(string: "relative/base")!
        let emptyPathBase = URL(string: "file://")!

        assertThrowsInvalidState(
            try HostInstallNamespace.developmentHost.dataDirectoryURL(baseDirectory: relativeBase)
        )
        assertThrowsInvalidState(
            try HostInstallNamespace.production.dataDirectoryURL(baseDirectory: relativeBase)
        )
        assertThrowsInvalidState(
            try HostInstallNamespace.developmentHost.dataDirectoryURL(baseDirectory: emptyPathBase)
        )
        assertThrowsInvalidState(
            try HostInstallNamespace.production.dataDirectoryURL(baseDirectory: emptyPathBase)
        )

        let profile = DevelopmentProfile(slug: try DevelopmentProfileSlug("dev"))
        assertThrowsInvalidState(try profile.dataDirectoryURL(baseDirectory: relativeBase))
        assertThrowsInvalidState(try profile.dataDirectoryURL(baseDirectory: emptyPathBase))

        assertNoLeaks(counter)
    }

    // MARK: - 开发 profile 语义声明

    func testDevelopmentProfileFlagsAndBoundaryNotice() throws {
        let profile = DevelopmentProfile(slug: try DevelopmentProfileSlug("dev-profile-1"))

        XCTAssertTrue(profile.isDevelopment)
        XCTAssertTrue(profile.usesFakeSystemCapabilities)
        XCTAssertEqual(profile.namespace, HostInstallNamespace.developmentHost)
        XCTAssertEqual(profile.slug.rawValue, "dev-profile-1")

        let notice = DevelopmentProfile.permissionBoundaryNotice
        XCTAssertTrue(notice.contains("不隔离 TCC"))
        XCTAssertTrue(notice.contains("测试账户"))
        XCTAssertTrue(notice.contains("模拟权限通过不代表系统授权通过"))
        XCTAssertEqual(profile.permissionBoundaryNoticeText, notice)
        XCTAssertEqual(
            notice,
            "开发 profile 不隔离 TCC 系统权限，真实权限须使用测试账户，"
                + "模拟权限通过不代表系统授权通过。"
        )
    }

    // MARK: - slug 校验全表

    func testSlugValidValuesPass() throws {
        for raw in ["dev", "a", "0", "profile-1", "a1-b2", "dev-host-2"] {
            XCTAssertTrue(
                DevelopmentProfileSlug.isValid(raw),
                "合法 slug 应通过：\(raw)"
            )
            let slug = try DevelopmentProfileSlug(raw)
            XCTAssertEqual(slug.rawValue, raw)
            let profile = try DevelopmentProfile(validatingSlug: raw)
            XCTAssertEqual(profile.slug, slug)
        }
    }

    func testSlugInvalidValuesAreRejected() {
        let invalid = [
            "", // 空
            "Dev", // 大写开头
            "DEV-PROFILE", // 全大写
            "my_profile", // 下划线
            "my profile", // 空格
            " profile", // 前导空格
            "profile ", // 尾随空格
            "a/b", // 路径分隔符
            "../escape", // 路径段（点号与斜杠）
            "a..b", // 连续点号
            "a.b", // 点号段
            "pro!file", // 标点
            "proﬁle" // 非 ASCII 连字
        ]
        for raw in invalid {
            XCTAssertFalse(
                DevelopmentProfileSlug.isValid(raw),
                "非法 slug 应拒绝：\(raw.debugDescription)"
            )
            assertThrowsInvalidState(try DevelopmentProfileSlug(raw))
            assertThrowsInvalidState(try DevelopmentProfile(validatingSlug: raw))
        }
    }

    // MARK: - 派生确定性

    func testDerivationIsDeterministic() throws {
        let first = try HostInstallNamespace(bundleIdentifier: "com.mactool.MacTool")
        let second = try HostInstallNamespace(bundleIdentifier: "com.mactool.MacTool")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first, HostInstallNamespace.production)

        let devFirst = try HostInstallNamespace(bundleIdentifier: "com.mactool.MacToolDevHost")
        let devSecond = try HostInstallNamespace(bundleIdentifier: "com.mactool.MacToolDevHost")
        XCTAssertEqual(devFirst, devSecond)
        XCTAssertEqual(devFirst, HostInstallNamespace.developmentHost)
        XCTAssertNotEqual(first, devFirst)

        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }

        let base = storage.rootDirectoryURL
        XCTAssertEqual(
            try first.dataDirectoryURL(baseDirectory: base),
            try second.dataDirectoryURL(baseDirectory: base)
        )
        XCTAssertEqual(
            try DevelopmentProfile(slug: try DevelopmentProfileSlug("dev"))
                .dataDirectoryURL(baseDirectory: base),
            try DevelopmentProfile(slug: try DevelopmentProfileSlug("dev"))
                .dataDirectoryURL(baseDirectory: base)
        )

        storage.cleanup()
        assertNoLeaks(counter)
    }

    func testInvalidBundleIdentifiersAreRejected() {
        for raw in ["", "com/example", "com mactool", ".com.mactool", "com.mactool.", "com..mactool"] {
            assertThrowsInvalidState(try HostInstallNamespace(bundleIdentifier: raw))
        }
    }
}
