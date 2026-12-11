//
// DeclarativeSettingsForm.swift
// MacTool 插件平台 · PluginUI 模块 · DeclarativeUI
//
// 声明式设置表单模型（T41）：
// - 由 SettingsContribution（route/title/schema）与当前值生成字段
//   模型：顺序由 schema x-fieldOrder 决定（未列入者按名排序追加）；
//   字段种类由 schema 类型与 enum 推导（字符串/布尔/整数/数值/枚举/
//   数组/对象/任意），title/description/x-enumTitles 与呈现提示
//   x-group/x-widget/x-density/x-icon/x-visibleWhen 仅作展示元数据；
//   当前值优先于 schema defaultValue 成为草稿初值；
// - 草稿校验经同一 schema 的 validate 产出逐字段错误映射（字段名
//   → 类别令牌）；提交仅包含 schema 内属性的已净化对象（未知键
//   剔除计数可观测），携带基线 revision 经注入保存缝隙写入；
// - 保存失败（含 revisionConflict）映射为类别化错误且草稿保留、
//   基线不变；成功后基线 revision 与草稿同步刷新；
// - 本文件只导入 PluginSDK（传递 CoreTypes）与 Foundation，不
//   导入 AppKit/SwiftUI，不读写任何真实存储。
//

import Foundation
import PluginSDK

// MARK: - 字段种类

/// 设置字段种类：由 schema 子集推导，供宿主选择编辑控件。
public enum DeclarativeSettingsFieldKind: String, Sendable, Equatable, CaseIterable {
    /// 字符串（type 含 string 且无 enum）。
    case string
    /// 布尔（type 含 boolean）。
    case boolean
    /// 安全整数（type 含 integer）。
    case integer
    /// 数值（type 含 number）。
    case number
    /// 枚举（schema 声明 enum；优先于类型推导）。
    case enumeration
    /// 数组（type 含 array）。
    case array
    /// 对象（type 含 object）。
    case object
    /// 任意/未声明类型（无 type 或多类型组合兜底）。
    case unconstrained

    /// 由子 schema 推导字段种类（类型数组含 null 时按非 null 类型推导）。
    static func derive(from schema: JSONSchema) -> DeclarativeSettingsFieldKind {
        if schema.enum != nil { return .enumeration }
        let candidates = schema.types.filter { $0 != .null }
        if candidates.count == 1 {
            switch candidates[0] {
            case .string: return .string
            case .boolean: return .boolean
            case .integer: return .integer
            case .number: return .number
            case .array: return .array
            case .object: return .object
            case .null: return .unconstrained
            }
        }
        return .unconstrained
    }
}

/// 编辑控件形态呈现提示（schema `x-widget`；与字段种类不兼容时由解析层拒绝，
/// 本层构造入口另行降级为 default，保证程序化构造的字段恒可渲染）。
public enum DeclarativeSettingsWidget: String, Sendable, Equatable, CaseIterable {
    /// 按种类默认控件。
    case `default`
    /// 分段选择器（枚举）。
    case segmented
    /// 滑杆（有界数值）。
    case slider
    /// 多行文本（字符串）。
    case textarea
}

/// 字段显隐条件（schema `x-visibleWhen`）：草稿中条件字段等于目标值时可见。
public struct DeclarativeFieldVisibility: Sendable, Equatable, Hashable {
    /// 条件所指字段名。
    public let field: String
    /// 草稿值须等于的目标值。
    public let equals: JSONValue

    public init(field: String, equals: JSONValue) {
        self.field = field
        self.equals = equals
    }
}

/// 设置字段模型：字段名即稳定标识，其余为推导元信息（纯值类型）。
public struct DeclarativeSettingsField: Sendable, Hashable, Identifiable {
    /// 字段标识（即 schema 属性名）。
    public var id: String { name }

    /// 字段名（schema 属性名）。
    public let name: String
    /// 推导字段种类。
    public let kind: DeclarativeSettingsFieldKind
    /// 是否在 schema required 中。
    public let isRequired: Bool
    /// 枚举可选值（非枚举字段为 nil）。
    public let enumValues: [JSONValue]?
    /// schema defaultValue（仅元数据，草稿初值次于当前值）。
    public let defaultValue: JSONValue?
    /// 数值下限（minimum 的双精度视图；非数值字段为 nil）。
    public let minimum: Double?
    /// 数值上限（maximum 的双精度视图；非数值字段为 nil）。
    public let maximum: Double?
    /// 展示标题（schema title 元数据；nil 时回退字段名）。
    public let title: String?
    /// 展示说明（schema description 元数据；nil 时不显示说明行）。
    public let description: String?
    /// 枚举展示标题映射（x-enumTitles；键为枚举值字符串形态）。
    public let enumTitles: [String: String]?
    /// 分组标题（x-group；nil 表示无组，与相邻同组行连续呈现）。
    public let group: String?
    /// 偏好控件形态（x-widget；与种类不兼容时降级 default）。
    public let widget: DeclarativeSettingsWidget
    /// 字段行是否紧凑（x-density=compact；与表单根密度取并集生效）。
    public let isCompact: Bool
    /// 行图标 SF Symbol 名（x-icon；呈现层校验不存在时省略）。
    public let iconName: String?
    /// 显隐条件（x-visibleWhen；nil 表示恒可见）。
    public let visibility: DeclarativeFieldVisibility?

    /// 公开构造（纯组装）。
    public init(
        name: String,
        kind: DeclarativeSettingsFieldKind,
        isRequired: Bool,
        enumValues: [JSONValue]? = nil,
        defaultValue: JSONValue? = nil,
        minimum: Double? = nil,
        maximum: Double? = nil,
        title: String? = nil,
        description: String? = nil,
        enumTitles: [String: String]? = nil,
        group: String? = nil,
        widget: DeclarativeSettingsWidget = .default,
        isCompact: Bool = false,
        iconName: String? = nil,
        visibility: DeclarativeFieldVisibility? = nil
    ) {
        self.name = name
        self.kind = kind
        self.isRequired = isRequired
        self.enumValues = enumValues
        self.defaultValue = defaultValue
        self.minimum = minimum
        self.maximum = maximum
        self.title = title
        self.description = description
        self.enumTitles = enumTitles
        self.group = group
        // 渲染防御：程序化构造绕过解析层时，不兼容提示降级为默认控件。
        self.widget = Self.compatibleWidget(widget, kind: kind, enumValues: enumValues, minimum: minimum, maximum: maximum)
        self.isCompact = isCompact
        self.iconName = iconName
        self.visibility = visibility
    }

    /// 控件兼容裁决（与 JSONSchemaParser.checkWidgetCompatibility 同口径）。
    private static func compatibleWidget(
        _ widget: DeclarativeSettingsWidget,
        kind: DeclarativeSettingsFieldKind,
        enumValues: [JSONValue]?,
        minimum: Double?,
        maximum: Double?
    ) -> DeclarativeSettingsWidget {
        switch widget {
        case .default:
            return widget
        case .segmented:
            return kind == .enumeration && enumValues != nil ? widget : .default
        case .slider:
            return (kind == .integer || kind == .number) && minimum != nil && maximum != nil ? widget : .default
        case .textarea:
            return kind == .string ? widget : .default
        }
    }

    /// 展示标题：schema title 优先，缺失回退字段名。
    public var displayTitle: String { title ?? name }
}

// MARK: - 错误类别令牌

/// 逐字段错误类别令牌：与 JSONSchemaValidationFailure.Reason 一一对应。
public enum DeclarativeSettingsFieldErrorToken: String, Sendable, Equatable, CaseIterable {
    case typeMismatch
    case notInEnum
    case constMismatch
    case stringTooShort
    case stringTooLong
    case patternMismatch
    case patternNotChecked
    case belowMinimum
    case aboveMaximum
    case exclusiveBelow
    case exclusiveAbove
    case notMultipleOf
    case tooFewItems
    case tooManyItems
    case notUnique
    case missingRequired
    case additionalPropertyForbidden

    /// 同字段多失败时的裁决优先级序（越靠前越优先）。
    static let priorityOrder: [DeclarativeSettingsFieldErrorToken] = [
        .missingRequired, .typeMismatch, .notInEnum, .constMismatch,
        .stringTooShort, .stringTooLong, .patternMismatch, .patternNotChecked,
        .belowMinimum, .aboveMaximum, .exclusiveBelow, .exclusiveAbove,
        .notMultipleOf, .tooFewItems, .tooManyItems, .notUnique,
        .additionalPropertyForbidden
    ]

    /// 由校验失败映射为令牌。
    static func token(for reason: JSONSchemaValidationFailure.Reason) -> DeclarativeSettingsFieldErrorToken {
        switch reason {
        case .typeMismatch: return .typeMismatch
        case .notInEnum: return .notInEnum
        case .constMismatch: return .constMismatch
        case .stringTooShort: return .stringTooShort
        case .stringTooLong: return .stringTooLong
        case .patternMismatch: return .patternMismatch
        case .patternNotChecked: return .patternNotChecked
        case .belowMinimum: return .belowMinimum
        case .aboveMaximum: return .aboveMaximum
        case .exclusiveBelow: return .exclusiveBelow
        case .exclusiveAbove: return .exclusiveAbove
        case .notMultipleOf: return .notMultipleOf
        case .tooFewItems: return .tooFewItems
        case .tooManyItems: return .tooManyItems
        case .notUnique: return .notUnique
        case .missingProperty: return .missingRequired
        case .additionalPropertyForbidden: return .additionalPropertyForbidden
        }
    }
}

/// 保存/加载失败类别令牌：只承载类别，绝不回显底层错误正文。
public enum DeclarativeSettingsErrorCategory: String, Sendable, Equatable, CaseIterable {
    case invalidState
    case permissionDenied
    case dependencyUnavailable
    case cancelled
    case deadlineExceeded
    case resourceExpired
    case quotaExceeded
    case outcomeUnknown
    case staleGeneration
    case businessFailure
    case revisionConflict
    /// 非结构化错误兜底（不回显原文）。
    case unknown

    /// 由任意错误映射为类别令牌（与管理页 Presenter 同口径）。
    public static func token(for error: Error) -> DeclarativeSettingsErrorCategory {
        if error is CancellationError {
            return .cancelled
        }
        guard let pluginError = error as? PluginError else {
            return .unknown
        }
        guard let kind = pluginError.kind else {
            return .businessFailure
        }
        return DeclarativeSettingsErrorCategory(rawValue: kind.rawValue) ?? .unknown
    }
}

// MARK: - 保存缝隙协议

/// 设置保存缝隙（注入点）：语义为「读当前快照（值 + revision）/
/// 按期望 revision 整份写入」。生产实现以真实 PluginSettingsStore
/// 装配（见 App 接线层）；测试以假实现注入。
public protocol DeclarativeSettingsSaving: Sendable {
    /// 读取当前快照（值对象 + revision）。
    func loadSnapshot() async throws -> SettingsSnapshot

    /// 按期望 revision 整份写入已净化对象；成功返回新 revision。
    func save(expectedRevision: Int64, values: JSONValue) async throws -> Int64
}

// MARK: - 提交结果

/// 草稿提交结果。
public enum DeclarativeSettingsSubmitResult: Sendable, Equatable {
    /// 提交成功：新 revision 与本次剔除的未知键数量。
    case success(newRevision: Int64, droppedUnknownKeyCount: Int)
    /// 校验失败：逐字段错误映射（保存缝隙未被调用）。
    case validationFailed(fieldErrors: [String: DeclarativeSettingsFieldErrorToken])
    /// 保存失败：类别化错误（草稿保留、基线不变）。
    case saveFailed(category: DeclarativeSettingsErrorCategory)
}

// MARK: - 表单模型

/// 设置表单模型：字段列表 + 草稿值 + 基线 revision；全部持久化
/// 经注入保存缝隙，本模型不读写任何真实存储。
@MainActor
public final class DeclarativeSettingsFormModel {
    /// 设置路由。
    public let route: String
    /// 设置标题。
    public let title: String
    /// 字段列表（x-fieldOrder 优先，其余按属性名排序）。
    public let fields: [DeclarativeSettingsField]
    /// 表单根密度（根 schema x-density=compact 时为 true；字段级紧凑与其取并集）。
    public let usesCompactDensity: Bool

    /// 草稿值（键可含 schema 外键，提交时净化并计数）。
    public private(set) var draftValues: [String: JSONValue]
    /// 基线 revision（加载/上次成功提交后的版本）。
    public private(set) var baselineRevision: Int64
    /// 最近一次提交剔除的未知键数量（可观测计数）。
    public private(set) var droppedUnknownKeyCount = 0
    /// 当前逐字段错误映射（经 refreshFieldErrors 或提交更新）。
    public private(set) var fieldErrors: [String: DeclarativeSettingsFieldErrorToken] = [:]
    /// 最近一次加载/提交失败的类别令牌；成功路径清除。
    public private(set) var lastErrorCategory: DeclarativeSettingsErrorCategory?
    /// 提交进行中标记（单飞：进行中拒绝并发提交）。
    public private(set) var isSubmitting = false

    private let schema: JSONSchema
    private var saver: (any DeclarativeSettingsSaving)?
    /// 基线草稿（加载/成功提交时的已净化对象），供 isDirty 判定。
    private var baselineDraft: [String: JSONValue]

    /// 由贡献与当前值构造：字段按属性名排序，草稿初值取当前值
    /// 优先、schema defaultValue 次之；基线 revision 由调用方
    /// 以快照 revision 传入（经 load 工厂时自动取快照值）。
    public init(
        contribution: SettingsContribution,
        currentValues: JSONValue = .object([:]),
        baselineRevision: Int64 = 0,
        saver: (any DeclarativeSettingsSaving)? = nil
    ) {
        self.route = contribution.route
        self.title = contribution.title
        self.usesCompactDensity = contribution.schema.density == .compact
        self.schema = contribution.schema
        self.saver = saver
        self.baselineRevision = baselineRevision
        let requiredNames = Set(contribution.schema.required ?? [])
        let properties = contribution.schema.properties ?? [:]
        // 字段顺序：根 schema 的 x-fieldOrder 优先（未列入者按名排序追加），缺失时按名排序。
        var orderedNames: [String] = []
        var seenNames: Set<String> = []
        for name in contribution.schema.fieldOrder ?? []
            where properties[name] != nil && seenNames.insert(name).inserted {
            orderedNames.append(name)
        }
        orderedNames.append(contentsOf: properties.keys.sorted().filter { seenNames.insert($0).inserted })
        self.fields = orderedNames.compactMap { name -> DeclarativeSettingsField? in
            guard let subSchema = properties[name] else { return nil }
            return DeclarativeSettingsField(
                name: name,
                kind: .derive(from: subSchema),
                isRequired: requiredNames.contains(name),
                enumValues: subSchema.enum,
                defaultValue: subSchema.defaultValue,
                minimum: subSchema.minimum?.doubleValue,
                maximum: subSchema.maximum?.doubleValue,
                title: subSchema.title,
                description: subSchema.description,
                enumTitles: subSchema.enumTitles,
                group: subSchema.group,
                widget: subSchema.widget.flatMap { DeclarativeSettingsWidget(rawValue: $0.rawValue) } ?? .default,
                isCompact: subSchema.density == .compact,
                iconName: subSchema.icon,
                visibility: subSchema.visibleWhen.map {
                    DeclarativeFieldVisibility(field: $0.field, equals: $0.equals)
                }
            )
        }
        var currentObject: [String: JSONValue] = [:]
        if case .object(let object) = currentValues {
            currentObject = object
        }
        var draft: [String: JSONValue] = [:]
        for field in fields {
            if let current = currentObject[field.name] {
                draft[field.name] = current
            } else if let defaultValue = field.defaultValue {
                draft[field.name] = defaultValue
            }
        }
        self.draftValues = draft
        self.baselineDraft = draft
    }

    /// 经保存缝隙加载并构造表单：快照值成为草稿（覆盖缺省），
    /// 基线 revision 取快照 revision；快照键超出 schema 属性集
    /// 时仍保留于草稿（提交时净化计数），不静默丢弃。
    public static func load(
        contribution: SettingsContribution,
        using saver: any DeclarativeSettingsSaving
    ) async throws -> DeclarativeSettingsFormModel {
        let snapshot = try await saver.loadSnapshot()
        return DeclarativeSettingsFormModel(
            contribution: contribution,
            currentValues: snapshot.values,
            baselineRevision: snapshot.revision,
            saver: saver
        )
    }

    /// 重新加载当前快照覆盖草稿与基线（需已注入保存缝隙）。
    /// 成功返回 true 并清除错误；失败返回 false、草稿保留并记录类别。
    @discardableResult
    public func reload() async -> Bool {
        guard let saver else {
            lastErrorCategory = .invalidState
            return false
        }
        do {
            let snapshot = try await saver.loadSnapshot()
            applySnapshot(snapshot)
            return true
        } catch {
            lastErrorCategory = DeclarativeSettingsErrorCategory.token(for: error)
            return false
        }
    }

    /// 以快照覆盖草稿与基线（当前值优先于缺省）。
    private func applySnapshot(_ snapshot: SettingsSnapshot) {
        var currentObject: [String: JSONValue] = [:]
        if case .object(let object) = snapshot.values {
            currentObject = object
        }
        var draft: [String: JSONValue] = [:]
        for field in fields {
            if let current = currentObject[field.name] {
                draft[field.name] = current
            } else if let defaultValue = field.defaultValue {
                draft[field.name] = defaultValue
            }
        }
        // 快照中的 schema 外键保留入草稿，提交净化时计数。
        for (key, value) in currentObject where draft[key] == nil
            && !fields.contains(where: { $0.name == key }) {
            draft[key] = value
        }
        draftValues = draft
        baselineDraft = draft
        baselineRevision = snapshot.revision
        fieldErrors = [:]
        lastErrorCategory = nil
        droppedUnknownKeyCount = 0
    }

    // MARK: 草稿编辑

    /// 读取字段/键的草稿值。
    public func value(for name: String) -> JSONValue? {
        draftValues[name]
    }

    /// 设置草稿值（nil 表示移除该键）；同时清除该字段既有错误。
    public func setValue(_ value: JSONValue?, for name: String) {
        if let value {
            draftValues[name] = value
        } else {
            draftValues.removeValue(forKey: name)
        }
        fieldErrors.removeValue(forKey: name)
    }

    /// 字段是否可见（x-visibleWhen 对当前草稿求值；无条件恒可见）。
    /// 条件字段指向未知字段或草稿缺失时视为不可见（哨兵不泄露）。
    public func isFieldVisible(_ field: DeclarativeSettingsField) -> Bool {
        guard let visibility = field.visibility else { return true }
        return draftValues[visibility.field] == visibility.equals
    }

    /// 字段行是否紧凑（字段级密度与表单根密度取并集）。
    public func isCompactRow(_ field: DeclarativeSettingsField) -> Bool {
        field.isCompact || usesCompactDensity
    }

    /// 当前可见字段按分组连续段切分（group 变更处新段；未设 group 的段 title 为 nil）。
    public func visibleGroups() -> [(title: String?, fields: [DeclarativeSettingsField])] {
        var groups: [(title: String?, fields: [DeclarativeSettingsField])] = []
        for field in fields where isFieldVisible(field) {
            if let last = groups.last, last.title == field.group {
                groups[groups.count - 1].fields.append(field)
            } else {
                groups.append((title: field.group, fields: [field]))
            }
        }
        return groups
    }

    /// 草稿是否与基线不同（未保存变更存在）。
    public var isDirty: Bool {
        sanitizedDraft().values != baselineDraftSanitized()
    }

    /// 基线草稿的已净化视图（与提交口径一致）。
    private func baselineDraftSanitized() -> [String: JSONValue] {
        sanitized(baselineDraft).values
    }

    // MARK: 净化与校验

    /// 净化草稿：仅保留 schema 属性集内的键，返回对象与剔除计数
    /// （纯计算，不修改模型状态）。
    public func sanitizedDraft() -> (values: [String: JSONValue], droppedUnknownKeyCount: Int) {
        sanitized(draftValues)
    }

    private func sanitized(
        _ draft: [String: JSONValue]
    ) -> (values: [String: JSONValue], droppedUnknownKeyCount: Int) {
        let allowed = Set(fields.map(\.name))
        var values: [String: JSONValue] = [:]
        var dropped = 0
        for (key, value) in draft {
            if allowed.contains(key) {
                values[key] = value
            } else {
                dropped += 1
            }
        }
        return (values: values, droppedUnknownKeyCount: dropped)
    }

    /// 校验已净化草稿：同一 schema validate 全部失败后按字段映射
    /// 为类别令牌（同字段多失败按固定优先级裁决，结果确定）。
    public func validateDraft() -> [String: DeclarativeSettingsFieldErrorToken] {
        let failures = schema.validate(.object(sanitizedDraft().values))
        var tokensByField: [String: DeclarativeSettingsFieldErrorToken] = [:]
        for failure in failures {
            let field = Self.fieldName(from: failure.path)
            let token = DeclarativeSettingsFieldErrorToken.token(for: failure.reason)
            if let existing = tokensByField[field] {
                let rank = DeclarativeSettingsFieldErrorToken.priorityOrder
                let existingRank = rank.firstIndex(of: existing) ?? rank.count
                let newRank = rank.firstIndex(of: token) ?? rank.count
                if newRank < existingRank {
                    tokensByField[field] = token
                }
            } else {
                tokensByField[field] = token
            }
        }
        return tokensByField
    }

    /// 刷新并返回逐字段错误映射（写入 fieldErrors）。
    @discardableResult
    public func refreshFieldErrors() -> [String: DeclarativeSettingsFieldErrorToken] {
        fieldErrors = validateDraft()
        return fieldErrors
    }

    /// 由失败路径提取顶层字段名（首个对象键段；无键段归根字段 "")。
    private static func fieldName(from path: JSONPath) -> String {
        for segment in path.segments {
            if case .key(let key) = segment {
                return key
            }
        }
        return ""
    }

    // MARK: 提交

    /// 提交草稿（经构造/load 注入的保存缝隙）；无缝隙时返回
    /// saveFailed(.invalidState)。
    @discardableResult
    public func submit() async -> DeclarativeSettingsSubmitResult {
        guard let saver else {
            lastErrorCategory = .invalidState
            return .saveFailed(category: .invalidState)
        }
        return await submit(using: saver)
    }

    /// 提交草稿：净化 → schema 校验 → 按基线 revision 写入。
    /// 校验失败：保存缝隙零调用，返回逐字段映射；
    /// 保存失败（含 revisionConflict）：草稿与基线保留，类别化错误；
    /// 成功：基线 revision 与草稿同步刷新（草稿即已净化对象）。
    @discardableResult
    public func submit(
        using saver: any DeclarativeSettingsSaving
    ) async -> DeclarativeSettingsSubmitResult {
        guard !isSubmitting else {
            lastErrorCategory = .invalidState
            return .saveFailed(category: .invalidState)
        }
        self.saver = saver
        let sanitized = sanitizedDraft()
        droppedUnknownKeyCount = sanitized.droppedUnknownKeyCount
        let errors = validateDraft()
        fieldErrors = errors
        guard errors.isEmpty else {
            return .validationFailed(fieldErrors: errors)
        }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            let newRevision = try await saver.save(
                expectedRevision: baselineRevision,
                values: .object(sanitized.values)
            )
            baselineRevision = newRevision
            draftValues = sanitized.values
            baselineDraft = sanitized.values
            fieldErrors = [:]
            lastErrorCategory = nil
            return .success(
                newRevision: newRevision,
                droppedUnknownKeyCount: sanitized.droppedUnknownKeyCount
            )
        } catch {
            let category = DeclarativeSettingsErrorCategory.token(for: error)
            lastErrorCategory = category
            return .saveFailed(category: category)
        }
    }
}
