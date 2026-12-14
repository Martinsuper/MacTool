//
// InteractiveUIModels.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 宿主统一 UI 容器数据契约（List / Detail / Form / ActionPanel / HUD /
// 审批卡片 / 托管 WebView 打开规格与交互事件），供 PluginSDK、PluginUI、
// PluginKernel 与 Extension Host 共享。
//

import CoreTypes
import Foundation

// MARK: - 动作与附件

public enum InteractiveActionKind: String, Sendable, Hashable, CaseIterable, Codable {
    case copy
    case paste
    case openURL
    case runCallback
    case submit
}

public enum InteractiveActionStyle: String, Sendable, Hashable, CaseIterable, Codable {
    case `default`
    case destructive
}

public struct InteractiveAction: ProtocolDTO {
    public let id: String
    public let title: String
    public let kind: InteractiveActionKind
    public let shortcut: String?
    public let style: InteractiveActionStyle?
    public let payload: JSONValue?

    public init(
        id: String,
        title: String,
        kind: InteractiveActionKind,
        shortcut: String? = nil,
        style: InteractiveActionStyle? = nil,
        payload: JSONValue? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.shortcut = shortcut
        self.style = style
        self.payload = payload
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.id = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "id", path: path),
            path: path.appending(key: "id"), maxCodePoints: 128
        )
        self.title = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "title", path: path),
            path: path.appending(key: "title"), maxCodePoints: 128
        )
        self.kind = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "kind", path: path),
            path: path.appending(key: "kind"), allowed: InteractiveActionKind.allCases
        )
        if let raw = ProtocolJSON.optional(object, "shortcut") {
            self.shortcut = try ProtocolJSON.string(
                raw, path: path.appending(key: "shortcut"), maxCodePoints: 64
            )
        } else {
            self.shortcut = nil
        }
        if let raw = ProtocolJSON.optional(object, "style") {
            self.style = try ProtocolJSON.enumCase(
                raw, path: path.appending(key: "style"), allowed: InteractiveActionStyle.allCases
            )
        } else {
            self.style = nil
        }
        self.payload = ProtocolJSON.optional(object, "payload")
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "title": .string(title),
            "kind": .string(kind.rawValue)
        ]
        if let shortcut { object["shortcut"] = .string(shortcut) }
        if let style { object["style"] = .string(style.rawValue) }
        if let payload { object["payload"] = payload }
        return .object(object)
    }
}

public struct InteractiveAccessory: ProtocolDTO {
    public let text: String?
    public let tag: String?
    public let color: String?
    public let icon: String?

    public init(
        text: String? = nil,
        tag: String? = nil,
        color: String? = nil,
        icon: String? = nil
    ) {
        self.text = text
        self.tag = tag
        self.color = color
        self.icon = icon
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.text = try Self.optString(object["text"], path: path.appending(key: "text"), max: 256)
        self.tag = try Self.optString(object["tag"], path: path.appending(key: "tag"), max: 64)
        self.color = try Self.optString(object["color"], path: path.appending(key: "color"), max: 32)
        self.icon = try Self.optString(object["icon"], path: path.appending(key: "icon"), max: 64)
    }

    static func optString(
        _ value: JSONValue?, path: JSONPath, max: Int
    ) throws -> String? {
        guard let value, !value.isNull else { return nil }
        return try ProtocolJSON.string(value, path: path, minCodePoints: 0, maxCodePoints: max)
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [:]
        if let text { object["text"] = .string(text) }
        if let tag { object["tag"] = .string(tag) }
        if let color { object["color"] = .string(color) }
        if let icon { object["icon"] = .string(icon) }
        return .object(object)
    }
}

// MARK: - List 视图

public struct InteractiveListItem: ProtocolDTO, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let icon: String?
    public let accessories: [InteractiveAccessory]
    public let detailMarkdown: String?
    public let actions: [InteractiveAction]

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        accessories: [InteractiveAccessory] = [],
        detailMarkdown: String? = nil,
        actions: [InteractiveAction] = []
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.accessories = accessories
        self.detailMarkdown = detailMarkdown
        self.actions = actions
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.id = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "id", path: path),
            path: path.appending(key: "id"), maxCodePoints: 128
        )
        self.title = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "title", path: path),
            path: path.appending(key: "title"), maxCodePoints: 256
        )
        self.subtitle = try InteractiveAccessory.optString(
            object["subtitle"], path: path.appending(key: "subtitle"), max: 512
        )
        self.icon = try InteractiveAccessory.optString(
            object["icon"], path: path.appending(key: "icon"), max: 128
        )
        self.detailMarkdown = try InteractiveAccessory.optString(
            object["detailMarkdown"], path: path.appending(key: "detailMarkdown"), max: 65_536
        )
        self.accessories = try Self.decodeArray(
            object["accessories"], path: path.appending(key: "accessories")
        )
        self.actions = try Self.decodeArray(
            object["actions"], path: path.appending(key: "actions")
        )
    }

    static func decodeArray<T: ProtocolDTO>(_ raw: JSONValue?, path: JSONPath) throws -> [T] {
        guard let raw, !raw.isNull else { return [] }
        guard case .array(let items) = raw else {
            throw ProtocolDecodeError(path: path, message: "必须为数组")
        }
        return try items.enumerated().map { index, item in
            try T(json: item, path: path.appending(index: index))
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "title": .string(title)
        ]
        if let subtitle { object["subtitle"] = .string(subtitle) }
        if let icon { object["icon"] = .string(icon) }
        if !accessories.isEmpty {
            object["accessories"] = .array(accessories.map(\.jsonRepresentation))
        }
        if let detailMarkdown { object["detailMarkdown"] = .string(detailMarkdown) }
        if !actions.isEmpty {
            object["actions"] = .array(actions.map(\.jsonRepresentation))
        }
        return .object(object)
    }
}

public struct InteractiveListSection: ProtocolDTO, Identifiable {
    public let id: String
    public let title: String?
    public let items: [InteractiveListItem]

    public init(id: String, title: String? = nil, items: [InteractiveListItem]) {
        self.id = id
        self.title = title
        self.items = items
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.id = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "id", path: path),
            path: path.appending(key: "id"), maxCodePoints: 128
        )
        self.title = try InteractiveAccessory.optString(
            object["title"], path: path.appending(key: "title"), max: 128
        )
        self.items = try InteractiveListItem.decodeArray(
            try ProtocolJSON.require(object, "items", path: path),
            path: path.appending(key: "items")
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "items": .array(items.map(\.jsonRepresentation))
        ]
        if let title { object["title"] = .string(title) }
        return .object(object)
    }
}

public struct InteractiveListView: ProtocolDTO {
    public let id: String
    public let navigationTitle: String?
    public let searchPlaceholder: String?
    public let searchText: String?
    public let isLoading: Bool
    public let throttleSearchMs: Int?
    public let sections: [InteractiveListSection]

    public init(
        id: String,
        navigationTitle: String? = nil,
        searchPlaceholder: String? = nil,
        searchText: String? = nil,
        isLoading: Bool = false,
        throttleSearchMs: Int? = nil,
        sections: [InteractiveListSection]
    ) {
        self.id = id
        self.navigationTitle = navigationTitle
        self.searchPlaceholder = searchPlaceholder
        self.searchText = searchText
        self.isLoading = isLoading
        self.throttleSearchMs = throttleSearchMs
        self.sections = sections
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.id = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "id", path: path),
            path: path.appending(key: "id"), maxCodePoints: 128
        )
        self.navigationTitle = try InteractiveAccessory.optString(
            object["navigationTitle"], path: path.appending(key: "navigationTitle"), max: 128
        )
        self.searchPlaceholder = try InteractiveAccessory.optString(
            object["searchPlaceholder"], path: path.appending(key: "searchPlaceholder"), max: 128
        )
        self.searchText = try InteractiveAccessory.optString(
            object["searchText"], path: path.appending(key: "searchText"), max: 512
        )
        if let raw = ProtocolJSON.optional(object, "isLoading") {
            self.isLoading = try ProtocolJSON.boolean(raw, path: path.appending(key: "isLoading"))
        } else {
            self.isLoading = false
        }
        if let raw = ProtocolJSON.optional(object, "throttleSearchMs") {
            self.throttleSearchMs = Int(try ProtocolJSON.integer(
                raw, path: path.appending(key: "throttleSearchMs"), minimum: 0, maximum: 5000
            ))
        } else {
            self.throttleSearchMs = nil
        }
        self.sections = try InteractiveListItem.decodeArray(
            try ProtocolJSON.require(object, "sections", path: path),
            path: path.appending(key: "sections")
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "kind": .string("list"),
            "id": .string(id),
            "sections": .array(sections.map(\.jsonRepresentation))
        ]
        if let navigationTitle { object["navigationTitle"] = .string(navigationTitle) }
        if let searchPlaceholder { object["searchPlaceholder"] = .string(searchPlaceholder) }
        if let searchText { object["searchText"] = .string(searchText) }
        if isLoading { object["isLoading"] = .bool(true) }
        if let throttleSearchMs {
            object["throttleSearchMs"] = .number(.int(Int64(throttleSearchMs)))
        }
        return .object(object)
    }
}

// MARK: - Detail 视图

public struct InteractiveDetailMetadata: ProtocolDTO, Identifiable {
    public var id: String { label }
    public let label: String
    public let value: String
    public let color: String?

    public init(label: String, value: String, color: String? = nil) {
        self.label = label
        self.value = value
        self.color = color
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.label = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "label", path: path),
            path: path.appending(key: "label"), maxCodePoints: 128
        )
        self.value = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "value", path: path),
            path: path.appending(key: "value"), minCodePoints: 0, maxCodePoints: 1024
        )
        self.color = try InteractiveAccessory.optString(
            object["color"], path: path.appending(key: "color"), max: 32
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "label": .string(label),
            "value": .string(value)
        ]
        if let color { object["color"] = .string(color) }
        return .object(object)
    }
}

public struct InteractiveDetailView: ProtocolDTO {
    public let id: String
    public let navigationTitle: String?
    public let markdown: String
    public let metadata: [InteractiveDetailMetadata]
    public let actions: [InteractiveAction]

    public init(
        id: String,
        navigationTitle: String? = nil,
        markdown: String,
        metadata: [InteractiveDetailMetadata] = [],
        actions: [InteractiveAction] = []
    ) {
        self.id = id
        self.navigationTitle = navigationTitle
        self.markdown = markdown
        self.metadata = metadata
        self.actions = actions
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.id = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "id", path: path),
            path: path.appending(key: "id"), maxCodePoints: 128
        )
        self.navigationTitle = try InteractiveAccessory.optString(
            object["navigationTitle"], path: path.appending(key: "navigationTitle"), max: 128
        )
        self.markdown = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "markdown", path: path),
            path: path.appending(key: "markdown"), minCodePoints: 0, maxCodePoints: 131_072
        )
        self.metadata = try InteractiveListItem.decodeArray(
            object["metadata"], path: path.appending(key: "metadata")
        )
        self.actions = try InteractiveListItem.decodeArray(
            object["actions"], path: path.appending(key: "actions")
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "kind": .string("detail"),
            "id": .string(id),
            "markdown": .string(markdown)
        ]
        if let navigationTitle { object["navigationTitle"] = .string(navigationTitle) }
        if !metadata.isEmpty { object["metadata"] = .array(metadata.map(\.jsonRepresentation)) }
        if !actions.isEmpty { object["actions"] = .array(actions.map(\.jsonRepresentation)) }
        return .object(object)
    }
}

// MARK: - Form 视图

public enum InteractiveFormFieldKind: String, Sendable, Hashable, CaseIterable, Codable {
    case text
    case password
    case textArea
    case toggle
    case dropdown
    case filePicker
}

public struct InteractiveFormOption: ProtocolDTO {
    public let label: String
    public let value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.label = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "label", path: path),
            path: path.appending(key: "label"), maxCodePoints: 128
        )
        self.value = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "value", path: path),
            path: path.appending(key: "value"), minCodePoints: 0, maxCodePoints: 256
        )
    }

    public var jsonRepresentation: JSONValue {
        .object(["label": .string(label), "value": .string(value)])
    }
}

public struct InteractiveFormField: ProtocolDTO, Identifiable {
    public let id: String
    public let kind: InteractiveFormFieldKind
    public let title: String
    public let placeholder: String?
    public let value: JSONValue?
    public let required: Bool
    public let options: [InteractiveFormOption]

    public init(
        id: String,
        kind: InteractiveFormFieldKind,
        title: String,
        placeholder: String? = nil,
        value: JSONValue? = nil,
        required: Bool = false,
        options: [InteractiveFormOption] = []
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.placeholder = placeholder
        self.value = value
        self.required = required
        self.options = options
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.id = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "id", path: path),
            path: path.appending(key: "id"), maxCodePoints: 128
        )
        self.kind = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "kind", path: path),
            path: path.appending(key: "kind"), allowed: InteractiveFormFieldKind.allCases
        )
        self.title = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "title", path: path),
            path: path.appending(key: "title"), maxCodePoints: 128
        )
        self.placeholder = try InteractiveAccessory.optString(
            object["placeholder"], path: path.appending(key: "placeholder"), max: 256
        )
        self.value = ProtocolJSON.optional(object, "value")
        if let raw = ProtocolJSON.optional(object, "required") {
            self.required = try ProtocolJSON.boolean(raw, path: path.appending(key: "required"))
        } else {
            self.required = false
        }
        self.options = try InteractiveListItem.decodeArray(
            object["options"], path: path.appending(key: "options")
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "kind": .string(kind.rawValue),
            "title": .string(title)
        ]
        if let placeholder { object["placeholder"] = .string(placeholder) }
        if let value { object["value"] = value }
        if required { object["required"] = .bool(true) }
        if !options.isEmpty { object["options"] = .array(options.map(\.jsonRepresentation)) }
        return .object(object)
    }
}

public struct InteractiveFormView: ProtocolDTO {
    public let id: String
    public let navigationTitle: String?
    public let submitTitle: String?
    public let fields: [InteractiveFormField]
    public let actions: [InteractiveAction]

    public init(
        id: String,
        navigationTitle: String? = nil,
        submitTitle: String? = nil,
        fields: [InteractiveFormField],
        actions: [InteractiveAction] = []
    ) {
        self.id = id
        self.navigationTitle = navigationTitle
        self.submitTitle = submitTitle
        self.fields = fields
        self.actions = actions
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.id = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "id", path: path),
            path: path.appending(key: "id"), maxCodePoints: 128
        )
        self.navigationTitle = try InteractiveAccessory.optString(
            object["navigationTitle"], path: path.appending(key: "navigationTitle"), max: 128
        )
        self.submitTitle = try InteractiveAccessory.optString(
            object["submitTitle"], path: path.appending(key: "submitTitle"), max: 64
        )
        self.fields = try InteractiveListItem.decodeArray(
            try ProtocolJSON.require(object, "fields", path: path),
            path: path.appending(key: "fields")
        )
        self.actions = try InteractiveListItem.decodeArray(
            object["actions"], path: path.appending(key: "actions")
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "kind": .string("form"),
            "id": .string(id),
            "fields": .array(fields.map(\.jsonRepresentation))
        ]
        if let navigationTitle { object["navigationTitle"] = .string(navigationTitle) }
        if let submitTitle { object["submitTitle"] = .string(submitTitle) }
        if !actions.isEmpty { object["actions"] = .array(actions.map(\.jsonRepresentation)) }
        return .object(object)
    }
}

// MARK: - 顶层交互视图与事件

public enum InteractiveUIView: ProtocolDTO {
    case list(InteractiveListView)
    case detail(InteractiveDetailView)
    case form(InteractiveFormView)

    public var id: String {
        switch self {
        case .list(let view): return view.id
        case .detail(let view): return view.id
        case .form(let view): return view.id
        }
    }

    public var navigationTitle: String? {
        switch self {
        case .list(let view): return view.navigationTitle
        case .detail(let view): return view.navigationTitle
        case .form(let view): return view.navigationTitle
        }
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let kind = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "kind", path: path),
            path: path.appending(key: "kind"), maxCodePoints: 32
        )
        switch kind {
        case "list":
            self = .list(try InteractiveListView(json: json, path: path))
        case "detail":
            self = .detail(try InteractiveDetailView(json: json, path: path))
        case "form":
            self = .form(try InteractiveFormView(json: json, path: path))
        default:
            throw ProtocolDecodeError(path: path.appending(key: "kind"), message: "未知视图类型 \(kind)")
        }
    }

    public var jsonRepresentation: JSONValue {
        switch self {
        case .list(let view): return view.jsonRepresentation
        case .detail(let view): return view.jsonRepresentation
        case .form(let view): return view.jsonRepresentation
        }
    }
}

public enum InteractiveUIEvent: ProtocolDTO {
    case searchChanged(query: String)
    case actionTriggered(actionID: String, itemID: String?, values: [String: JSONValue]?)
    case formSubmitted(values: [String: JSONValue])
    case viewClosed

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let kind = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "kind", path: path),
            path: path.appending(key: "kind"), maxCodePoints: 32
        )
        switch kind {
        case "searchChanged":
            let query = try ProtocolJSON.string(
                try ProtocolJSON.require(object, "query", path: path),
                path: path.appending(key: "query"), minCodePoints: 0, maxCodePoints: 512
            )
            self = .searchChanged(query: query)
        case "actionTriggered":
            let actionID = try ProtocolJSON.string(
                try ProtocolJSON.require(object, "actionID", path: path),
                path: path.appending(key: "actionID"), maxCodePoints: 128
            )
            let itemID = try InteractiveAccessory.optString(
                object["itemID"], path: path.appending(key: "itemID"), max: 128
            )
            var values: [String: JSONValue]?
            if let rawValues = ProtocolJSON.optional(object, "values") {
                values = try ProtocolJSON.object(rawValues, path: path.appending(key: "values"))
            }
            self = .actionTriggered(actionID: actionID, itemID: itemID, values: values)
        case "formSubmitted":
            let values = try ProtocolJSON.object(
                try ProtocolJSON.require(object, "values", path: path),
                path: path.appending(key: "values")
            )
            self = .formSubmitted(values: values)
        case "viewClosed":
            self = .viewClosed
        default:
            throw ProtocolDecodeError(path: path.appending(key: "kind"), message: "未知 UI 事件 \(kind)")
        }
    }

    public var jsonRepresentation: JSONValue {
        switch self {
        case .searchChanged(let query):
            return .object(["kind": .string("searchChanged"), "query": .string(query)])
        case .actionTriggered(let actionID, let itemID, let values):
            var object: [String: JSONValue] = [
                "kind": .string("actionTriggered"),
                "actionID": .string(actionID)
            ]
            if let itemID { object["itemID"] = .string(itemID) }
            if let values { object["values"] = .object(values) }
            return .object(object)
        case .formSubmitted(let values):
            return .object(["kind": .string("formSubmitted"), "values": .object(values)])
        case .viewClosed:
            return .object(["kind": .string("viewClosed")])
        }
    }
}

// MARK: - HUD / 审批卡片 / WebView 规格

public struct HUDMessageSpec: ProtocolDTO {
    public let message: String
    public let icon: String?
    public let durationMs: Int

    public init(message: String, icon: String? = nil, durationMs: Int = 1800) {
        self.message = message
        self.icon = icon
        self.durationMs = durationMs
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.message = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "message", path: path),
            path: path.appending(key: "message"), maxCodePoints: 256
        )
        self.icon = try InteractiveAccessory.optString(
            object["icon"], path: path.appending(key: "icon"), max: 64
        )
        if let raw = ProtocolJSON.optional(object, "durationMs") {
            self.durationMs = Int(try ProtocolJSON.integer(
                raw, path: path.appending(key: "durationMs"), minimum: 200, maximum: 10_000
            ))
        } else {
            self.durationMs = 1800
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "message": .string(message),
            "durationMs": .number(.int(Int64(durationMs)))
        ]
        if let icon { object["icon"] = .string(icon) }
        return .object(object)
    }
}

public struct ApprovalField: ProtocolDTO, Identifiable {
    public var id: String { label }
    public let label: String
    public let value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.label = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "label", path: path),
            path: path.appending(key: "label"), maxCodePoints: 64
        )
        self.value = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "value", path: path),
            path: path.appending(key: "value"), minCodePoints: 0, maxCodePoints: 512
        )
    }

    public var jsonRepresentation: JSONValue {
        .object(["label": .string(label), "value": .string(value)])
    }
}

public struct ApprovalRequestSpec: ProtocolDTO {
    public let title: String
    public let reason: String
    public let fields: [ApprovalField]
    public let timeoutSeconds: Int
    public let approveLabel: String
    public let rejectLabel: String

    public init(
        title: String,
        reason: String,
        fields: [ApprovalField] = [],
        timeoutSeconds: Int = 120,
        approveLabel: String = "批准",
        rejectLabel: String = "拒绝"
    ) {
        self.title = title
        self.reason = reason
        self.fields = fields
        self.timeoutSeconds = timeoutSeconds
        self.approveLabel = approveLabel
        self.rejectLabel = rejectLabel
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.title = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "title", path: path),
            path: path.appending(key: "title"), maxCodePoints: 128
        )
        self.reason = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "reason", path: path),
            path: path.appending(key: "reason"), maxCodePoints: 512
        )
        self.fields = try InteractiveListItem.decodeArray(
            object["fields"], path: path.appending(key: "fields")
        )
        if let raw = ProtocolJSON.optional(object, "timeoutSeconds") {
            self.timeoutSeconds = Int(try ProtocolJSON.integer(
                raw, path: path.appending(key: "timeoutSeconds"), minimum: 5, maximum: 1800
            ))
        } else {
            self.timeoutSeconds = 120
        }
        self.approveLabel = try InteractiveAccessory.optString(
            object["approveLabel"], path: path.appending(key: "approveLabel"), max: 32
        ) ?? "批准"
        self.rejectLabel = try InteractiveAccessory.optString(
            object["rejectLabel"], path: path.appending(key: "rejectLabel"), max: 32
        ) ?? "拒绝"
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "title": .string(title),
            "reason": .string(reason),
            "timeoutSeconds": .number(.int(Int64(timeoutSeconds))),
            "approveLabel": .string(approveLabel),
            "rejectLabel": .string(rejectLabel)
        ]
        if !fields.isEmpty { object["fields"] = .array(fields.map(\.jsonRepresentation)) }
        return .object(object)
    }
}

public struct ApprovalDecision: ProtocolDTO {
    public let approved: Bool
    public let reason: String?

    public init(approved: Bool, reason: String? = nil) {
        self.approved = approved
        self.reason = reason
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.approved = try ProtocolJSON.boolean(
            try ProtocolJSON.require(object, "approved", path: path),
            path: path.appending(key: "approved")
        )
        self.reason = try InteractiveAccessory.optString(
            object["reason"], path: path.appending(key: "reason"), max: 256
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["approved": .bool(approved)]
        if let reason { object["reason"] = .string(reason) }
        return .object(object)
    }
}

public struct ManagedWebViewOpenSpec: ProtocolDTO {
    public let viewID: String
    public let title: String?
    public let entry: String?
    public let width: Int
    public let height: Int
    public let style: ViewWindowStyle
    public let pinnable: Bool

    public init(
        viewID: String,
        title: String? = nil,
        entry: String? = nil,
        width: Int = 960,
        height: Int = 680,
        style: ViewWindowStyle = .standard,
        pinnable: Bool = false
    ) {
        self.viewID = viewID
        self.title = title
        self.entry = entry
        self.width = width
        self.height = height
        self.style = style
        self.pinnable = pinnable
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        self.viewID = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "viewID", path: path),
            path: path.appending(key: "viewID"), maxCodePoints: 64
        )
        self.title = try InteractiveAccessory.optString(
            object["title"], path: path.appending(key: "title"), max: 128
        )
        self.entry = try InteractiveAccessory.optString(
            object["entry"], path: path.appending(key: "entry"), max: 512
        )
        if let raw = ProtocolJSON.optional(object, "width") {
            self.width = Int(try ProtocolJSON.integer(
                raw, path: path.appending(key: "width"), minimum: 200, maximum: 3840
            ))
        } else {
            self.width = 960
        }
        if let raw = ProtocolJSON.optional(object, "height") {
            self.height = Int(try ProtocolJSON.integer(
                raw, path: path.appending(key: "height"), minimum: 160, maximum: 2160
            ))
        } else {
            self.height = 680
        }
        if let raw = ProtocolJSON.optional(object, "style") {
            self.style = try ProtocolJSON.enumCase(
                raw, path: path.appending(key: "style"), allowed: ViewWindowStyle.allCases
            )
        } else {
            self.style = .standard
        }
        if let raw = ProtocolJSON.optional(object, "pinnable") {
            self.pinnable = try ProtocolJSON.boolean(raw, path: path.appending(key: "pinnable"))
        } else {
            self.pinnable = false
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "viewID": .string(viewID),
            "width": .number(.int(Int64(width))),
            "height": .number(.int(Int64(height))),
            "style": .string(style.rawValue),
            "pinnable": .bool(pinnable)
        ]
        if let title { object["title"] = .string(title) }
        if let entry { object["entry"] = .string(entry) }
        return .object(object)
    }
}
