import Foundation
import NativeFeatureContracts
@testable import NativeFeatureRuntime
import PluginSDK
import XCTest

/// 宿主管理清单与字段转换：四插件清单均声明 manage 命令且不进菜单；
/// 热键/输入组合的 JSON 往返与插件内部模型一致。
final class PluginManagementCatalogTests: XCTestCase {
    func testEveryNativeManifestDeclaresManageCommandOutsideMenus() throws {
        for kind in NativeFeatureKind.allCases {
            let manifest = try NativeFeatureCatalog.manifest(for: kind)
            let manageID = try kind.pluginID.rawValue + "." + NativeFeatureCatalog.manageActionID
            XCTAssertTrue(
                manifest.contributions.commands.contains { $0.id.rawValue == manageID },
                "\(kind.rawValue) 清单缺少 manage 命令"
            )
            XCTAssertFalse(
                manifest.contributions.menus.contains { $0.command.rawValue == manageID },
                "\(kind.rawValue) 的 manage 不应进菜单"
            )
        }
    }

    func testHotkeyJSONRoundTrip() throws {
        let hotkey = Hotkey.imported(key: 8, modifiers: 256)
        let json = PluginManagementSupport.hotkeyJSON(hotkey)
        XCTAssertEqual(PluginManagementSupport.hotkey(from: json), .some(hotkey))
        XCTAssertEqual(PluginManagementSupport.hotkey(from: .null), .some(nil))
        XCTAssertNil(PluginManagementSupport.hotkey(from: .string("x")))
    }

    func testChordJSONRoundTrip() {
        let chord = InputChord(key: .keyboard(0), modifiers: 1 << 20)
        let json = PluginManagementSupport.chordJSON(chord)
        XCTAssertEqual(PluginManagementSupport.chord(from: json), .some(chord))
        XCTAssertEqual(PluginManagementSupport.chord(from: .null), .some(nil))
        XCTAssertNil(PluginManagementSupport.chord(from: .object(["key": .string("x")])))
    }
}
