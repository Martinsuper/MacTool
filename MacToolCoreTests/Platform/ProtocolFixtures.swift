//
// ProtocolFixtures.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T05 协议规范夹具（docs/plugin-sdk-protocol.md 第 7、8、10、12 节）：
// - 逐字 JSON 示例：初始化请求/响应、命令请求/响应、流式追加请求、
//   能力未授权错误响应（第 7、8、10、12 节原样）；
// - 其余方法/通知的正例参数与结果（与第 8.1 节字段表一一对应）；
// - 反例由正例做最小替换得到，保持"只改一处"的可读性。
//

import Foundation

/// 协议正例夹具与最小替换工具。
enum ProtocolFixtures {
    /// 简单替换工具：反例构造（ManifestFixtures.replacing 同款）。
    static func replacing(
        _ source: String, _ target: String, _ replacement: String
    ) -> String {
        guard let range = source.range(of: target) else {
            preconditionFailure("夹具替换目标不存在：\(target)")
        }
        return source.replacingCharacters(in: range, with: replacement)
    }

    // MARK: - 通用操作上下文

    /// 完整操作上下文（业务请求使用）。
    static let contextJSON = """
        {"sessionID":"session-a","generation":"gen-a","operationID":"op-1",\
        "remainingBudgetMs":30000}
        """

    /// "hello" 的 SHA-256（资源块夹具使用的摘要值）。
    static let helloSHA256 =
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"

    // MARK: - 逐字示例（第 7 节）

    /// 初始化请求（信封原样）。
    static let initializeRequestJSON = #"""
    {
      "jsonrpc": "2.0",
      "id": "h-1",
      "method": "plugin.initialize",
      "params": {
        "pluginID": "com.example.text-tools",
        "sessionID": "session-a",
        "protocolVersions": [1],
        "hostAPI": "1.0.0",
        "requiredFeatures": ["typedCommands"],
        "optionalFeatures": ["streamAppend"],
        "limits": {
          "maxFrameBytes": 1048576,
          "maxChunkBytes": 262144,
          "maxResourceReadsInFlight": 4,
          "maxRequestsInFlight": 32
        }
      }
    }
    """#

    /// 初始化参数（信封内 params，用于参数级校验）。
    static let initializeParamsJSON = """
        {"pluginID":"com.example.text-tools","sessionID":"session-a",\
        "protocolVersions":[1],"hostAPI":"1.0.0",\
        "requiredFeatures":["typedCommands"],"optionalFeatures":["streamAppend"],\
        "limits":{"maxFrameBytes":1048576,"maxChunkBytes":262144,\
        "maxResourceReadsInFlight":4,"maxRequestsInFlight":32}}
        """

    /// 初始化结果（信封原样）。
    static let initializeResponseJSON = #"""
    {
      "jsonrpc": "2.0",
      "id": "h-1",
      "result": {
        "pluginID": "com.example.text-tools",
        "pluginVersion": "1.0.0",
        "protocolVersion": 1,
        "features": ["typedCommands"],
        "limits": {
          "maxFrameBytes": 1048576,
          "maxChunkBytes": 262144,
          "maxResourceReadsInFlight": 4,
          "maxRequestsInFlight": 32
        },
        "serviceContracts": []
      }
    }
    """#

    /// 初始化结果（信封内 result）。
    static let initializeResultJSON = """
        {"pluginID":"com.example.text-tools","pluginVersion":"1.0.0",\
        "protocolVersion":1,"features":["typedCommands"],\
        "limits":{"maxFrameBytes":1048576,"maxChunkBytes":262144,\
        "maxResourceReadsInFlight":4,"maxRequestsInFlight":32},\
        "serviceContracts":[]}
        """

    // MARK: - 逐字示例（第 8 节）

    static let commandExecuteRequestJSON = #"""
    {
      "jsonrpc": "2.0",
      "id": "h-3",
      "method": "command.execute",
      "params": {
        "context": {
          "sessionID": "session-a",
          "generation": "gen-a",
          "operationID": "op-1",
          "remainingBudgetMs": 30000
        },
        "commandID": "com.example.text-tools.normalize",
        "input": {"text": " a  b ", "collapseSpaces": true}
      }
    }
    """#

    /// 命令参数（信封内 params）。
    static let commandExecuteParamsJSON = """
        {"context":\(contextJSON),
        "commandID":"com.example.text-tools.normalize",
        "input":{"text":" a  b ","collapseSpaces":true}}
        """

    /// 命令结果（信封原样）。
    static let commandExecuteResponseJSON = #"""
    {
      "jsonrpc": "2.0",
      "id": "h-3",
      "result": {
        "operationID": "op-1",
        "output": {"text": "a b", "changed": true},
        "streams": []
      }
    }
    """#

    /// 命令结果（信封内 result）。
    static let commandExecuteResultJSON = """
        {"operationID":"op-1","output":{"text":"a b","changed":true},"streams":[]}
        """

    // MARK: - 逐字示例（第 10 节）

    static let streamAppendRequestJSON = #"""
    {
      "jsonrpc": "2.0",
      "id": "p-1",
      "method": "stream.append",
      "params": {
        "context": {
          "sessionID": "session-translation",
          "generation": "gen-translation",
          "operationID": "op-translate",
          "remainingBudgetMs": 45000
        },
        "streamID": "stream-1",
        "seq": 1,
        "text": "你好"
      }
    }
    """#

    /// 流式追加参数（信封内 params）。
    static let streamAppendParamsJSON = """
        {"context":{"sessionID":"session-translation",\
        "generation":"gen-translation","operationID":"op-translate",\
        "remainingBudgetMs":45000},"streamID":"stream-1","seq":1,"text":"你好"}
        """

    // MARK: - 逐字示例（第 12 节）

    static let permissionDeniedErrorResponseJSON = #"""
    {
      "jsonrpc": "2.0",
      "id": "h-9",
      "error": {
        "code": 1002,
        "message": "所需能力未获授权",
        "data": {
          "kind": "permissionDenied",
          "operationID": "op-copy",
          "outcome": "none",
          "retry": "afterUserAction",
          "details": {"capability": "clipboard.write"}
        }
      }
    }
    """#

    // MARK: - 各方法正例（params）

    static let activateParamsJSON = """
        {"sessionID":"session-a","generation":"gen-a",\
        "grantedCapabilities":[{"capability":"clipboard.write"}]}
        """

    static let activateResultJSON = """
        {"generation":"gen-a",\
        "commandIDs":["com.example.text-tools.normalize"],"providerIDs":[]}
        """

    static let deactivateParamsJSON =
        #"{"sessionID":"session-a","generation":"gen-a","reason":"shutdown"}"#

    static let deactivateResultJSON = """
        {"generation":"gen-a","released":true,\
        "residuals":[{"kind":"lease","count":1}]}
        """

    static let healthParamsJSON = #"{"sessionID":"session-a"}"#

    static let healthResultJSON = """
        {"state":"active","generation":"gen-a",\
        "activeOperations":2,"resourceCount":3}
        """

    static let serviceInvokeParamsJSON = """
        {"context":\(contextJSON),
         "providerID":"com.example.ocr",
         "configurationID":"account-1",
         "contractID":"com.example.ocr.v1",
         "contractVersion":"1.0.0",
         "methodID":"com.example.ocr.recognize",
         "input":{"image":{"width":100}}}
        """

    static let invocationResultJSON = """
        {"operationID":"op-1","output":{"text":"a b","changed":true},\
        "streams":[],"warnings":["已保存历史但写入索引失败"]}
        """

    static let capabilityRequestParamsJSON = """
        {"context":\(contextJSON),
         "capabilityID":"clipboard.write","input":{"format":"public.utf8-plain-text"}}
        """

    static let capabilityRequestResultJSON =
        #"{"operationID":"op-1","output":{"granted":true}}"#

    static let taskCancelParamsJSON = """
        {"context":\(contextJSON),"reason":"user requested"}
        """

    static let taskCancelResultJSON =
        #"{"operationID":"op-1","ack":"accepted"}"#

    /// 进度通知（至少一个进度字段）。
    static let taskProgressParamsJSON = """
        {"context":\(contextJSON),"fraction":0.5,"message":"下载中"}
        """

    /// 仅 message 的进度通知（未知总量时省略 fraction）。
    static let taskProgressMessageOnlyJSON =
        #"{"context":"# + contextJSON + #","message":"准备中"}"#

    static let streamAppendAckJSON = """
        {"operationID":"op-translate","streamID":"stream-1","ackSeq":1}
        """

    static let resourceCreateParamsJSON = """
        {"context":\(contextJSON),
         "purpose":"translate upload",
         "media":{"mediaType":"image/png","image":{"width":100,"height":100,
         "orientation":"up","colorSpace":"sRGB","bitDepth":8}},
         "expectedByteLength":2048}
        """

    static let resourceCreateResultJSON = """
        {"resourceID":"res-1","leaseID":"lease-1","access":"writable",\
        "byteLength":0,"expiresInMs":1000}
        """

    static let resourceReadParamsJSON = """
        {"context":\(contextJSON),
         "resourceID":"res-1","leaseID":"lease-1","offset":0,"length":4}
        """

    static let resourceReadResultJSON = """
        {"dataBase64":"aGVsbG8=","actualLength":5,\
        "sha256":"\(helloSHA256)","isFinal":true}
        """

    static let resourceWriteParamsJSON = """
        {"context":\(contextJSON),
         "resourceID":"res-1","leaseID":"lease-1","offset":0,
         "dataBase64":"aGVsbG8=","sha256":"\(helloSHA256)"}
        """

    static let resourceWriteResultJSON = #"{"committedOffset":5}"#

    static let resourceSealParamsJSON = """
        {"context":\(contextJSON),
         "resourceID":"res-1","leaseID":"lease-1",
         "totalByteLength":5,"sha256":"\(helloSHA256)"}
        """

    static let resourceSealResultJSON = """
        {"resourceID":"res-1","byteLength":5,"sha256":"\(helloSHA256)"}
        """

    static let resourceRetainParamsJSON = """
        {"context":\(contextJSON),
         "resourceID":"res-1","leaseID":"lease-1",
         "purpose":"editor preview","requestedDurationMs":60000}
        """

    static let resourceRetainResultJSON =
        #"{"newLeaseID":"lease-2","expiresInMs":60000}"#

    static let resourceReleaseParamsJSON = """
        {"context":\(contextJSON),
         "resourceID":"res-1","leaseID":"lease-1"}
        """

    static let resourceReleaseResultJSON = #"{"released":true}"#

    static let settingsSnapshotParamsJSON = """
        {"context":\(contextJSON),
         "route":"com.example.text-tools.general"}
        """

    static let settingsSnapshotResultJSON = """
        {"revision":3,"values":{"collapseSpaces":true}}
        """

    static let settingsUpdateParamsJSON = """
        {"context":\(contextJSON),
         "route":"com.example.text-tools.general","expectedRevision":3,
         "values":{"collapseSpaces":false}}
        """

    static let settingsUpdateResultJSON = #"{"revision":4}"#

    // MARK: - 每个方法的（params, result?）正例表

    static let positiveParams: [String: String] = [
        "plugin.initialize": initializeParamsJSON,
        "plugin.activate": activateParamsJSON,
        "plugin.deactivate": deactivateParamsJSON,
        "plugin.health": healthParamsJSON,
        "command.execute": commandExecuteParamsJSON,
        "service.invoke": serviceInvokeParamsJSON,
        "capability.request": capabilityRequestParamsJSON,
        "task.cancel": taskCancelParamsJSON,
        "task.progress": taskProgressParamsJSON,
        "stream.append": streamAppendParamsJSON,
        "resource.create": resourceCreateParamsJSON,
        "resource.read": resourceReadParamsJSON,
        "resource.write": resourceWriteParamsJSON,
        "resource.seal": resourceSealParamsJSON,
        "resource.retain": resourceRetainParamsJSON,
        "resource.release": resourceReleaseParamsJSON,
        "settings.snapshot": settingsSnapshotParamsJSON,
        "settings.update": settingsUpdateParamsJSON
    ]

    static let positiveResults: [String: String] = [
        "plugin.initialize": initializeResultJSON,
        "plugin.activate": activateResultJSON,
        "plugin.deactivate": deactivateResultJSON,
        "plugin.health": healthResultJSON,
        "command.execute": commandExecuteResultJSON,
        "service.invoke": invocationResultJSON,
        "capability.request": capabilityRequestResultJSON,
        "task.cancel": taskCancelResultJSON,
        "stream.append": streamAppendAckJSON,
        "resource.create": resourceCreateResultJSON,
        "resource.read": resourceReadResultJSON,
        "resource.write": resourceWriteResultJSON,
        "resource.seal": resourceSealResultJSON,
        "resource.retain": resourceRetainResultJSON,
        "resource.release": resourceReleaseResultJSON,
        "settings.snapshot": settingsSnapshotResultJSON,
        "settings.update": settingsUpdateResultJSON
    ]

    // MARK: - 信封正例

    /// 把 params 文本包成宿主请求信封（id 递增）。
    static func request(method: String, id: String, params: String) -> String {
        """
        {"jsonrpc":"2.0","id":"\(id)","method":"\(method)","params":\(params)}
        """
    }

    /// 把 result 文本包成响应信封。
    static func response(method: String, id: String, result: String) -> String {
        """
        {"jsonrpc":"2.0","id":"\(id)","result":\(result)}
        """
    }

    /// 把 params 文本包成通知信封。
    static func notification(method: String, params: String) -> String {
        """
        {"jsonrpc":"2.0","method":"\(method)","params":\(params)}
        """
    }
}
