//
// DeclarativeUIFormTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// 声明式设置与工具界面单元测试（T41）：
// - 解码：合法树全组件往返、未知 kind、远程图像源、缺 id、
//   超深度、超节点数、未知字段、重复标识分别拒绝，错误不回显原文；
// - 表单生成：schema 各类型字段推导、缺省值、当前值优先于缺省；
// - 草稿校验：逐字段错误映射；提交净化（未知键剔除计数）、
//   revision 捕获与基线刷新；
// - 保存缝隙（假实现）：冲突映射且草稿保留、提交值与 schema 一致；
// - 合并器：快速连续提交只渲染最新、慢渲染期间多次提交合并；
// - 全部经手动 flush/门控确定性驱动，严禁真实 Task.sleep；
//   每个用例结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginSDK
import PluginUI
import XCTest

// MARK: - 测试替身（T41 前缀）

/// 非结构化哨兵错误：验证类别兜底 unknown 且不回显原文。
private struct T41SentinelError: Error, Equatable {
    let marker: String
}

/// 假设置保存缝隙：内存快照 + revision 条件写入 + 故障注入。
private final class T41FakeSettingsSaver: DeclarativeSettingsSaving,
    @unchecked Sendable {
    private let lock = NSLock()
    private let route: SettingsRoute
    private var storedValues: [String: JSONValue]
    private var storedRevision: Int64
    private var injectedError: Error?
    private var saveCallCountStorage = 0
    private var expectedRevisionsStorage: [Int64] = []
    private var savedValuesStorage: [[String: JSONValue]] = []

    init(route: SettingsRoute, values: [String: JSONValue], revision: Int64) {
        self.route = route
        self.storedValues = values
        self.storedRevision = revision
    }

    /// 当前存储 revision。
    var currentRevision: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return storedRevision
    }

    /// save 调用次数。
    var saveCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return saveCallCountStorage
    }

    /// 历史期望 revision（按序）。
    var expectedRevisions: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return expectedRevisionsStorage
    }

    /// 历史已写入对象（按序）。
    var savedValuesHistory: [[String: JSONValue]] {
        lock.lock()
        defer { lock.unlock() }
        return savedValuesStorage
    }

    /// 注入下一次保存错误（nil 清除）。
    func setInjectedError(_ error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        injectedError = error
    }

    /// 模拟并发外部写入：整份替换并递增 revision。
    func simulateExternalWrite(values: [String: JSONValue]) {
        lock.lock()
        defer { lock.unlock() }
        storedValues = values
        storedRevision += 1
    }

    func loadSnapshot() async throws -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return try SettingsSnapshot(
            route: route, revision: storedRevision, values: .object(storedValues)
        )
    }

    func save(expectedRevision: Int64, values: JSONValue) async throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        saveCallCountStorage += 1
        expectedRevisionsStorage.append(expectedRevision)
        if let injectedError {
            throw injectedError
        }
        guard expectedRevision == storedRevision else {
            throw PluginError.revisionConflict(
                "配置版本冲突（假存储）",
                details: .object([
                    "expectedRevision": .number(.int(expectedRevision)),
                    "currentRevision": .number(.int(storedRevision))
                ])
            )
        }
        guard case .object(let object) = values else {
            throw PluginError.invalidState("values 必须为对象（假存储）")
        }
        savedValuesStorage.append(object)
        storedValues = object
        storedRevision += 1
        return storedRevision
    }
}

// MARK: - 夹具

/// JSON 对象快捷构造。
private func t41Object(_ pairs: (String, JSONValue)...) -> JSONValue {
    .object(Dictionary(uniqueKeysWithValues: pairs))
}

/// 测试用设置贡献：覆盖全部字段种类（字符串/布尔/整数/数值/
/// 枚举/数组/对象/任意），name 必填且最短 2 码点，interval ∈ [1, 60]。
private func t41Contribution() throws -> SettingsContribution {
    let schemaJSON = t41Object(
        ("type", .string("object")),
        ("additionalProperties", .bool(false)),
        ("required", .array([.string("name")])),
        ("properties", t41Object(
            ("name", t41Object(
                ("type", .string("string")),
                ("minLength", .number(.int(2))),
                ("default", .string("工具"))
            )),
            ("enabled", t41Object(
                ("type", .string("boolean")),
                ("default", .bool(true))
            )),
            ("interval", t41Object(
                ("type", .string("integer")),
                ("minimum", .number(.int(1))),
                ("maximum", .number(.int(60))),
                ("default", .number(.int(5)))
            )),
            ("ratio", t41Object(
                ("type", .string("number")),
                ("default", .number(.double(0.5)))
            )),
            ("mode", t41Object(
                ("type", .string("string")),
                ("enum", .array([.string("fast"), .string("slow")])),
                ("default", .string("fast"))
            )),
            ("tags", t41Object(
                ("type", .string("array")),
                ("items", t41Object(("type", .string("string"))))
            )),
            ("prefs", t41Object(
                ("type", .string("object"))
            )),
            ("free", t41Object())
        ))
    )
    return try SettingsContribution(
        json: t41Object(
            ("route", .string("com.example.declarative.general")),
            ("title", .string("声明式工具")),
            ("schema", schemaJSON)
        ),
        path: .root
    )
}

/// 嵌套表单 JSON（depth 层；最内层为文本节点）。
private func t41NestedJSON(depth: Int) -> JSONValue {
    if depth <= 1 {
        return t41Object(
            ("kind", .string("text")),
            ("id", .string("leaf")),
            ("text", .string("叶"))
        )
    }
    return t41Object(
        ("kind", .string("form")),
        ("id", .string("level-\(depth)")),
        ("children", .array([t41NestedJSON(depth: depth - 1)]))
    )
}

/// 列表 JSON（根 + count 个文本子节点，总节点数 = count + 1）。
private func t41ListJSON(childCount: Int) -> JSONValue {
    var children: [JSONValue] = []
    children.reserveCapacity(childCount)
    for index in 0..<childCount {
        children.append(t41Object(
            ("kind", .string("text")),
            ("id", .string("child-\(index)")),
            ("text", .string("行"))
        ))
    }
    return t41Object(
        ("kind", .string("list")),
        ("id", .string("root")),
        ("children", .array(children))
    )
}

/// 断言解码抛出期望类别错误（仅类别与路径摘要，不回显原文另行断言）。
private func t41AssertDecodeFails(
    _ json: JSONValue,
    code expectedCode: DeclarativeComponentDecodeError.Code,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertThrowsError(
        try DeclarativeComponent(json: json), file: file, line: line
    ) { error in
        guard let decodeError = error as? DeclarativeComponentDecodeError else {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(decodeError.code, expectedCode, file: file, line: line)
    }
}

// MARK: - 测试用例

@MainActor
final class DeclarativeUIFormTests: XCTestCase {
    // MARK: 组件解码

    /// 合法树全组件往返：表单/列表/表格/文本/图像（三类来源）/按钮
    /// 经 jsonRepresentation 编码后解码全等，标识与种类可读。
    func testComponentTreeRoundTripAllKinds() throws {
        let counter = ResourceCounter()
        let tree = DeclarativeComponent.form(
            id: "root", title: "工具", children: [
                .text(id: "title-text", text: "你好"),
                .list(id: "rows", children: [
                    .text(id: "row-1", text: "甲"),
                    .text(id: "row-2", text: "乙")
                ]),
                .table(
                    id: "grid",
                    columns: [
                        DeclarativeTableColumn(id: "name", title: "名称"),
                        DeclarativeTableColumn(id: "value", title: "值")
                    ],
                    rows: [
                        DeclarativeTableRow(id: "r1", cells: ["a", "1"]),
                        DeclarativeTableRow(id: "r2", cells: ["b", "2"])
                    ]
                ),
                .image(
                    id: "icon", source: .symbolName("photo.fill"),
                    accessibilityLabel: "图标"
                ),
                .image(
                    id: "res", source: .resourceReference("Assets/icon.png"),
                    accessibilityLabel: nil
                ),
                .image(
                    id: "data-img", source: .dataReference("res-42"),
                    accessibilityLabel: nil
                ),
                .button(
                    id: "go", title: "执行",
                    commandID: try CommandID("com.example.declarative.run")
                )
            ]
        )

        let decoded = try DeclarativeComponent(json: tree.jsonRepresentation)
        XCTAssertEqual(decoded, tree)
        XCTAssertEqual(decoded.id, "root")
        XCTAssertEqual(decoded.kindToken, "form")
        XCTAssertEqual(decoded.children.count, 7)
        assertNoLeaks(counter)
    }

    /// 未知 kind、远程图像源、HTML 内容、缺 id、未知字段分别拒绝，
    /// 且错误描述不回显输入原文。
    func testComponentDecodeRejectsInvalidNodes() throws {
        let counter = ResourceCounter()

        // 未知组件种类（webview 承载任意 HTML 的入口被显式拒绝）。
        t41AssertDecodeFails(
            t41Object(
                ("kind", .string("webview")),
                ("id", .string("w")),
                ("html", .string("<script>alert(1)</script>"))
            ),
            code: .unknownKind
        )

        // 远程图像源：https 显式拒绝，错误不回显 URL 原文。
        let remoteJSON = t41Object(
            ("kind", .string("image")),
            ("id", .string("img")),
            ("source", t41Object(
                ("kind", .string("resource")),
                ("value", .string("https://example.com/secret.png"))
            ))
        )
        t41AssertDecodeFails(remoteJSON, code: .remoteImageSourceForbidden)
        XCTAssertThrowsError(try DeclarativeComponent(json: remoteJSON)) { error in
            let described = String(describing: error)
            XCTAssertFalse(described.contains("example.com"))
            XCTAssertFalse(described.contains("secret.png"))
        }

        // HTML 内容冒充图像数据引用：含标记字符拒绝。
        t41AssertDecodeFails(
            t41Object(
                ("kind", .string("image")),
                ("id", .string("img")),
                ("source", t41Object(
                    ("kind", .string("data")),
                    ("value", .string("<div>html</div>"))
                ))
            ),
            code: .invalidValue("source.value")
        )

        // 缺 id。
        t41AssertDecodeFails(
            t41Object(
                ("kind", .string("text")),
                ("text", .string("无标识"))
            ),
            code: .missingField("id")
        )

        // 缺 kind。
        t41AssertDecodeFails(
            t41Object(
                ("id", .string("t")),
                ("text", .string("无种类"))
            ),
            code: .missingKind
        )

        // 未知字段（额外 html 字段）拒绝，错误不回显字段值原文。
        let unknownFieldJSON = t41Object(
            ("kind", .string("text")),
            ("id", .string("t")),
            ("text", .string("正文")),
            ("html", .string("<script>evil</script>"))
        )
        t41AssertDecodeFails(unknownFieldJSON, code: .unknownField("html"))
        XCTAssertThrowsError(try DeclarativeComponent(json: unknownFieldJSON)) { error in
            XCTAssertFalse(String(describing: error).contains("evil"))
        }

        // 非法命令 ID（按钮只携带合法 CommandID）。
        t41AssertDecodeFails(
            t41Object(
                ("kind", .string("button")),
                ("id", .string("b")),
                ("title", .string("执行")),
                ("command", .string("BAD ID"))
            ),
            code: .invalidValue("command")
        )

        // 同树重复标识拒绝。
        t41AssertDecodeFails(
            t41Object(
                ("kind", .string("list")),
                ("id", .string("root")),
                ("children", .array([
                    t41Object(
                        ("kind", .string("text")),
                        ("id", .string("dup")),
                        ("text", .string("一"))
                    ),
                    t41Object(
                        ("kind", .string("text")),
                        ("id", .string("dup")),
                        ("text", .string("二"))
                    )
                ]))
            ),
            code: .duplicateID
        )
        assertNoLeaks(counter)
    }

    /// 深度与节点数边界：恰达上限通过，超上限拒绝；
    /// 文本长度恰达上限通过，超上限拒绝。
    func testComponentDecodeLimitsBoundaries() throws {
        let counter = ResourceCounter()

        // 深度恰达上限通过，超一层拒绝。
        _ = try DeclarativeComponent(
            json: t41NestedJSON(depth: DeclarativeComponentLimits.maxDepth)
        )
        t41AssertDecodeFails(
            t41NestedJSON(depth: DeclarativeComponentLimits.maxDepth + 1),
            code: .depthLimitExceeded(limit: DeclarativeComponentLimits.maxDepth)
        )

        // 节点总数恰达上限通过（根 + max-1 子），超一拒绝。
        _ = try DeclarativeComponent(
            json: t41ListJSON(childCount: DeclarativeComponentLimits.maxNodeCount - 1)
        )
        t41AssertDecodeFails(
            t41ListJSON(childCount: DeclarativeComponentLimits.maxNodeCount),
            code: .nodeLimitExceeded(limit: DeclarativeComponentLimits.maxNodeCount)
        )

        // 文本长度恰达上限通过，超一拒绝。
        let atLimit = String(
            repeating: "a", count: DeclarativeComponentLimits.maxTextScalars
        )
        _ = try DeclarativeComponent(
            json: t41Object(
                ("kind", .string("text")),
                ("id", .string("t")),
                ("text", .string(atLimit))
            )
        )
        t41AssertDecodeFails(
            t41Object(
                ("kind", .string("text")),
                ("id", .string("t")),
                ("text", .string(atLimit + "a"))
            ),
            code: .invalidValue("text")
        )
        assertNoLeaks(counter)
    }

    // MARK: 表单生成

    /// 字段推导：各 schema 类型映射到对应字段种类（枚举优先）、
    /// 属性名排序、required 标记、数值界与枚举值保留。
    func testFormFieldDerivationFromSchema() throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let form = DeclarativeSettingsFormModel(contribution: contribution)

        XCTAssertEqual(form.route, "com.example.declarative.general")
        XCTAssertEqual(form.title, "声明式工具")
        XCTAssertEqual(
            form.fields.map(\.name),
            ["enabled", "free", "interval", "mode", "name", "prefs", "ratio", "tags"]
        )
        let kinds = Dictionary(uniqueKeysWithValues: form.fields.map { ($0.name, $0.kind) })
        XCTAssertEqual(kinds["name"], .string)
        XCTAssertEqual(kinds["enabled"], .boolean)
        XCTAssertEqual(kinds["interval"], .integer)
        XCTAssertEqual(kinds["ratio"], .number)
        XCTAssertEqual(kinds["mode"], .enumeration)
        XCTAssertEqual(kinds["tags"], .array)
        XCTAssertEqual(kinds["prefs"], .object)
        XCTAssertEqual(kinds["free"], .unconstrained)

        let byName = Dictionary(uniqueKeysWithValues: form.fields.map { ($0.name, $0) })
        XCTAssertTrue(byName["name"]?.isRequired ?? false)
        XCTAssertFalse(byName["interval"]?.isRequired ?? true)
        XCTAssertEqual(byName["mode"]?.enumValues, [.string("fast"), .string("slow")])
        XCTAssertEqual(byName["interval"]?.minimum, 1)
        XCTAssertEqual(byName["interval"]?.maximum, 60)
        XCTAssertEqual(byName["name"]?.id, "name")
        assertNoLeaks(counter)
    }

    /// 草稿初值：当前值优先于缺省，缺省次之，无值则缺席；
    /// 基线 revision 由构造参数捕获。
    func testFormDraftDefaultsAndCurrentPriority() throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let form = DeclarativeSettingsFormModel(
            contribution: contribution,
            currentValues: .object([
                "name": .string("当前名"),
                "interval": .number(.int(10))
            ]),
            baselineRevision: 7
        )

        XCTAssertEqual(form.value(for: "name"), .string("当前名"))
        XCTAssertEqual(form.value(for: "interval"), .number(.int(10)))
        XCTAssertEqual(form.value(for: "enabled"), .bool(true))
        XCTAssertEqual(form.value(for: "mode"), .string("fast"))
        XCTAssertEqual(form.value(for: "ratio"), .number(.double(0.5)))
        XCTAssertNil(form.value(for: "tags"))
        XCTAssertEqual(form.baselineRevision, 7)
        XCTAssertFalse(form.isDirty)
        assertNoLeaks(counter)
    }

    /// 呈现提示（x-group/x-widget/x-density/x-icon/x-visibleWhen）：
    /// 字段承载、草稿求值显隐（隐藏字段值保留入净化草稿）、分组连续段切分、
    /// 根密度传播；程序化构造的不兼容控件降级 default。
    func testPresentationHintsCarriedAndVisibilityEvaluated() throws {
        let counter = ResourceCounter()
        func hintedFieldOrder() -> JSONValue {
            .array(["toggle", "dependent", "grouped1", "grouped2", "mode", "level", "note"].map { .string($0) })
        }
        func hintedContribution(rootDensity: String?) throws -> SettingsContribution {
            var schemaObject: [String: JSONValue] = [
                "type": .string("object"),
                "x-fieldOrder": hintedFieldOrder(),
                "properties": t41Object(
                    ("toggle", t41Object(
                        ("type", .string("boolean")),
                        ("default", .bool(false))
                    )),
                    ("dependent", t41Object(
                        ("type", .string("string")),
                        ("default", .string("x")),
                        ("x-visibleWhen", t41Object(
                            ("field", .string("toggle")),
                            ("equals", .bool(true))
                        ))
                    )),
                    ("grouped1", t41Object(
                        ("type", .string("boolean")),
                        ("x-group", .string("第一组"))
                    )),
                    ("grouped2", t41Object(
                        ("type", .string("integer")),
                        ("x-group", .string("第一组")),
                        ("x-density", .string("compact"))
                    )),
                    ("mode", t41Object(
                        ("type", .string("string")),
                        ("enum", .array([.string("a"), .string("b")])),
                        ("x-widget", .string("segmented"))
                    )),
                    ("level", t41Object(
                        ("type", .string("integer")),
                        ("minimum", .number(.int(0))),
                        ("maximum", .number(.int(10))),
                        ("x-widget", .string("slider")),
                        ("x-icon", .string("gauge"))
                    )),
                    ("note", t41Object(
                        ("type", .string("string")),
                        ("x-widget", .string("textarea"))
                    ))
                ),
            ]
            if let rootDensity {
                schemaObject["x-density"] = .string(rootDensity)
            }
            return try SettingsContribution(
                json: t41Object(
                    ("route", .string("com.example.hints.general")),
                    ("title", .string("提示表单")),
                    ("schema", .object(schemaObject))
                ),
                path: .root
            )
        }

        let form = DeclarativeSettingsFormModel(contribution: try hintedContribution(rootDensity: nil))
        let byName = Dictionary(uniqueKeysWithValues: form.fields.map { ($0.name, $0) })
        XCTAssertEqual(byName["grouped1"]?.group, "第一组")
        XCTAssertEqual(byName["mode"]?.widget, .segmented)
        XCTAssertEqual(byName["level"]?.widget, .slider)
        XCTAssertEqual(byName["level"]?.iconName, "gauge")
        XCTAssertEqual(byName["note"]?.widget, .textarea)
        XCTAssertEqual(
            byName["dependent"]?.visibility,
            DeclarativeFieldVisibility(field: "toggle", equals: .bool(true))
        )
        // 渲染防御：不兼容控件降级 default。
        let mismatched = DeclarativeSettingsField(name: "s", kind: .string, isRequired: false, widget: .slider)
        XCTAssertEqual(mismatched.widget, .default)

        // 根密度缺省时仅字段级紧凑生效；根密度 compact 时全表紧凑。
        XCTAssertFalse(form.usesCompactDensity)
        let grouped2 = try XCTUnwrap(byName["grouped2"])
        XCTAssertTrue(form.isCompactRow(grouped2))
        XCTAssertFalse(form.isCompactRow(try XCTUnwrap(byName["toggle"])))
        let compactForm = DeclarativeSettingsFormModel(contribution: try hintedContribution(rootDensity: "compact"))
        XCTAssertTrue(compactForm.usesCompactDensity)

        // 显隐：toggle 为 false 时 dependent 不可见；隐藏期间设值仍保留入草稿。
        let dependent = try XCTUnwrap(byName["dependent"])
        XCTAssertFalse(form.isFieldVisible(dependent))
        form.setValue(.string("保留"), for: "dependent")
        XCTAssertEqual(form.sanitizedDraft().values["dependent"], .string("保留"))
        XCTAssertEqual(form.visibleGroups().flatMap(\.fields).map(\.name).contains("dependent"), false)

        // toggle 打开后 dependent 可见，分组按连续段切分（nil 段无标题）。
        form.setValue(.bool(true), for: "toggle")
        XCTAssertTrue(form.isFieldVisible(dependent))
        let groups = form.visibleGroups()
        XCTAssertEqual(groups.map { $0.title ?? "" }, ["", "第一组", ""])
        XCTAssertEqual(groups.map { $0.fields.map(\.name) }, [
            ["toggle", "dependent"],
            ["grouped1", "grouped2"],
            ["mode", "level", "note"],
        ])
        assertNoLeaks(counter)
    }

    // MARK: 草稿校验

    /// 逐字段错误映射：过短字符串、越界整数、枚举外值、类型不符
    /// 分别映射到对应类别令牌（同一 schema validate）。
    func testDraftValidationPerFieldErrors() throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let form = DeclarativeSettingsFormModel(
            contribution: contribution,
            currentValues: .object([
                "name": .string("x"),
                "interval": .number(.int(0)),
                "mode": .string("missing"),
                "enabled": .string("yes")
            ])
        )

        let errors = form.refreshFieldErrors()
        XCTAssertEqual(errors, [
            "name": .stringTooShort,
            "interval": .belowMinimum,
            "mode": .notInEnum,
            "enabled": .typeMismatch
        ])
        XCTAssertEqual(form.fieldErrors, errors)

        // 编辑该字段后其错误清除，其余保留。
        form.setValue(.string("合法名"), for: "name")
        XCTAssertNil(form.fieldErrors["name"])
        XCTAssertEqual(form.fieldErrors["interval"], .belowMinimum)

        // 修复全部后校验干净。
        form.setValue(.number(.int(5)), for: "interval")
        form.setValue(.string("fast"), for: "mode")
        form.setValue(.bool(true), for: "enabled")
        XCTAssertTrue(form.validateDraft().isEmpty)
        assertNoLeaks(counter)
    }

    /// 缺失必填字段映射 missingRequired。
    func testDraftValidationMissingRequired() throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let form = DeclarativeSettingsFormModel(contribution: contribution)
        form.setValue(nil, for: "name")

        XCTAssertEqual(form.validateDraft(), ["name": .missingRequired])
        assertNoLeaks(counter)
    }

    // MARK: 保存缝隙提交

    /// 提交成功：未知键剔除计数可观测、按基线 revision 写入、
    /// 提交值仅含 schema 内属性且通过 schema、成功后基线刷新
    /// （第二次提交使用新基线）；草稿与基线同步不再 dirty。
    func testSubmitSanitizesAndRefreshesBaseline() async throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let route = try SettingsRoute("com.example.declarative.general")
        let fake = T41FakeSettingsSaver(
            route: route,
            values: [
                "name": .string("旧名"),
                "interval": .number(.int(10))
            ],
            revision: 3
        )
        let form = try await DeclarativeSettingsFormModel.load(
            contribution: contribution, using: fake
        )
        XCTAssertEqual(form.baselineRevision, 3)
        XCTAssertEqual(form.value(for: "name"), .string("旧名"))

        form.setValue(.string("新名"), for: "name")
        form.setValue(.string("杂值"), for: "bogus")
        XCTAssertTrue(form.isDirty)

        let first = await form.submit()
        XCTAssertEqual(
            first, .success(newRevision: 4, droppedUnknownKeyCount: 1)
        )
        XCTAssertEqual(fake.expectedRevisions, [3])
        XCTAssertEqual(fake.savedValuesHistory.count, 1)
        let submitted = fake.savedValuesHistory[0]
        XCTAssertNil(submitted["bogus"])
        XCTAssertEqual(submitted["name"], .string("新名"))
        XCTAssertTrue(
            contribution.schema.validate(.object(submitted)).isEmpty
        )
        XCTAssertEqual(form.baselineRevision, 4)
        XCTAssertEqual(form.droppedUnknownKeyCount, 1)
        XCTAssertNil(form.value(for: "bogus"))
        XCTAssertFalse(form.isDirty)
        XCTAssertNil(form.lastErrorCategory)

        // 基线刷新后第二次提交使用新 revision（4）。
        form.setValue(.number(.int(20)), for: "interval")
        let second = await form.submit()
        XCTAssertEqual(
            second, .success(newRevision: 5, droppedUnknownKeyCount: 0)
        )
        XCTAssertEqual(fake.expectedRevisions, [3, 4])
        XCTAssertEqual(form.baselineRevision, 5)
        assertNoLeaks(counter)
    }

    /// revision 捕获：纯构造基线 revision 原样用于首次提交期望值。
    func testSubmitUsesCapturedBaselineRevision() async throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let route = try SettingsRoute("com.example.declarative.general")
        let fake = T41FakeSettingsSaver(
            route: route,
            values: ["name": .string("工具")],
            revision: 7
        )
        let form = DeclarativeSettingsFormModel(
            contribution: contribution,
            currentValues: .object(["name": .string("工具")]),
            baselineRevision: 7
        )

        let result = await form.submit(using: fake)
        XCTAssertEqual(result, .success(newRevision: 8, droppedUnknownKeyCount: 0))
        XCTAssertEqual(fake.expectedRevisions, [7])
        assertNoLeaks(counter)
    }

    /// 冲突映射：revisionConflict 类别化错误、草稿保留、基线不变；
    /// reload 后取外部新快照覆盖草稿与基线。
    func testSubmitConflictKeepsDraftAndBaseline() async throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let route = try SettingsRoute("com.example.declarative.general")
        let fake = T41FakeSettingsSaver(
            route: route,
            values: ["name": .string("旧名")],
            revision: 3
        )
        let form = try await DeclarativeSettingsFormModel.load(
            contribution: contribution, using: fake
        )

        // 并发外部写入使基线过期。
        fake.simulateExternalWrite(values: ["name": .string("外部名")])
        form.setValue(.string("冲突名"), for: "name")

        let result = await form.submit()
        XCTAssertEqual(result, .saveFailed(category: .revisionConflict))
        XCTAssertEqual(form.value(for: "name"), .string("冲突名"))
        XCTAssertEqual(form.baselineRevision, 3)
        XCTAssertEqual(form.lastErrorCategory, .revisionConflict)
        XCTAssertTrue(form.isDirty)
        XCTAssertEqual(fake.saveCallCount, 1)

        // reload 覆盖为外部快照（新基线）。
        let reloaded = await form.reload()
        XCTAssertTrue(reloaded)
        XCTAssertEqual(form.baselineRevision, 4)
        XCTAssertEqual(form.value(for: "name"), .string("外部名"))
        XCTAssertFalse(form.isDirty)
        XCTAssertNil(form.lastErrorCategory)
        assertNoLeaks(counter)
    }

    /// 校验失败阻断提交：保存缝隙零调用，返回逐字段映射且草稿保留。
    func testSubmitValidationFailureSkipsSaver() async throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let route = try SettingsRoute("com.example.declarative.general")
        let fake = T41FakeSettingsSaver(
            route: route,
            values: ["name": .string("旧名")],
            revision: 0
        )
        let form = try await DeclarativeSettingsFormModel.load(
            contribution: contribution, using: fake
        )
        form.setValue(.string("x"), for: "name")

        let result = await form.submit()
        XCTAssertEqual(
            result, .validationFailed(fieldErrors: ["name": .stringTooShort])
        )
        XCTAssertEqual(fake.saveCallCount, 0)
        XCTAssertEqual(form.value(for: "name"), .string("x"))
        XCTAssertEqual(form.fieldErrors, ["name": .stringTooShort])
        assertNoLeaks(counter)
    }

    /// 保存缝隙注入错误映射：类别令牌正确且草稿保留。
    func testSubmitSaverErrorMapsToCategory() async throws {
        let counter = ResourceCounter()
        let contribution = try t41Contribution()
        let route = try SettingsRoute("com.example.declarative.general")
        let fake = T41FakeSettingsSaver(
            route: route,
            values: ["name": .string("旧名")],
            revision: 0
        )
        let form = try await DeclarativeSettingsFormModel.load(
            contribution: contribution, using: fake
        )
        form.setValue(.string("新名"), for: "name")
        fake.setInjectedError(T41SentinelError(marker: "secret-marker"))

        let result = await form.submit()
        XCTAssertEqual(result, .saveFailed(category: .unknown))
        XCTAssertEqual(form.value(for: "name"), .string("新名"))
        XCTAssertEqual(form.baselineRevision, 0)
        XCTAssertFalse(String(describing: result).contains("secret-marker"))
        assertNoLeaks(counter)
    }

    /// 错误类别映射：结构化类别直取、取消归 cancelled、非结构化兜底。
    func testErrorCategoryTokenMapping() throws {
        let counter = ResourceCounter()
        XCTAssertEqual(
            DeclarativeSettingsErrorCategory.token(
                for: PluginError.revisionConflict("冲突正文")
            ),
            .revisionConflict
        )
        XCTAssertEqual(
            DeclarativeSettingsErrorCategory.token(for: CancellationError()),
            .cancelled
        )
        XCTAssertEqual(
            DeclarativeSettingsErrorCategory.token(
                for: T41SentinelError(marker: "x")
            ),
            .unknown
        )
        assertNoLeaks(counter)
    }

    // MARK: 流式合并器

    /// 快速连续提交：flush 后仅渲染最新快照，渲染/丢弃计数断言；
    /// 空 flush 返回 nil 且不计数。
    func testCoalescerRapidSubmitsKeepLatest() throws {
        let counter = ResourceCounter()
        let coalescer = DeclarativeRenderCoalescer()
        let first = DeclarativeComponent.text(id: "t", text: "一")
        let second = DeclarativeComponent.text(id: "t", text: "二")
        let third = DeclarativeComponent.text(id: "t", text: "三")

        XCTAssertNil(coalescer.flush())
        XCTAssertEqual(coalescer.renderedCount, 0)

        coalescer.submit(first)
        coalescer.submit(second)
        coalescer.submit(third)
        XCTAssertEqual(coalescer.submittedCount, 3)
        XCTAssertTrue(coalescer.hasPending)

        XCTAssertEqual(coalescer.flush(), third)
        XCTAssertEqual(coalescer.renderedCount, 1)
        XCTAssertEqual(coalescer.droppedCount, 2)
        XCTAssertFalse(coalescer.hasPending)
        XCTAssertNil(coalescer.flush())
        XCTAssertEqual(coalescer.renderedCount, 1)
        assertNoLeaks(counter)
    }

    /// 慢渲染期间多次提交合并：已渲染快照不受后续合并影响，
    /// 累计计数满足 submitted == rendered + dropped 不变式。
    func testCoalescerSlowRenderMergesSubmits() throws {
        let counter = ResourceCounter()
        let coalescer = DeclarativeRenderCoalescer()
        func node(_ text: String) -> DeclarativeComponent {
            .text(id: "t", text: text)
        }

        coalescer.submit(node("甲"))
        XCTAssertEqual(coalescer.flush(), node("甲"))

        coalescer.submit(node("乙"))
        coalescer.submit(node("丙"))
        coalescer.submit(node("丁"))
        XCTAssertEqual(coalescer.flush(), node("丁"))

        XCTAssertEqual(coalescer.submittedCount, 4)
        XCTAssertEqual(coalescer.renderedCount, 2)
        XCTAssertEqual(coalescer.droppedCount, 2)
        XCTAssertEqual(
            coalescer.submittedCount,
            coalescer.renderedCount + coalescer.droppedCount
        )
        assertNoLeaks(counter)
    }
}
