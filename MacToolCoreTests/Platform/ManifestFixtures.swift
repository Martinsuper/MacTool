//
// ManifestFixtures.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T04 清单/工作流正例夹具（docs/plugin-development.md 第 5.1 节等）：
// - 三种执行方式各有一个完整有效清单正例；process 正例为
//   com.example.text-tools 清单（开发规范第 5.1 节原样）；
// - 声明式正例附带内联与文件引用两种工作流定义；
// - 反例由正例做最小文本替换得到，保持"只改一处"的可读性。
//

import Foundation

/// 清单/工作流正例夹具。
enum ManifestFixtures {
    /// 简单替换工具：反例构造。
    static func replacing(
        _ source: String, _ target: String, _ replacement: String
    ) -> String {
        guard let range = source.range(of: target) else {
            preconditionFailure("夹具替换目标不存在：\(target)")
        }
        return source.replacingCharacters(in: range, with: replacement)
    }

    // MARK: - process 正例（docs/plugin-development.md 第 5.1 节原样）

    static let processManifestJSON = #"""
    {
      "manifestVersion": 1,
      "id": "com.example.text-tools",
      "name": "文本整理",
      "version": "1.0.0",
      "hostAPI": ">=1.0.0 <2.0.0",
      "execution": {
        "mode": "process",
        "protocolVersion": 1,
        "entrypoints": {
          "macos-arm64": "bin/macos-arm64/text-tools",
          "macos-x86_64": "bin/macos-x86_64/text-tools"
        }
      },
      "platform": { "os": "macos", "minimumVersion": "14.0" },
      "activation": ["onCommand:com.example.text-tools.normalize"],
      "capabilities": [],
      "requires": [],
      "provides": [],
      "contributions": {
        "commands": [{
          "id": "com.example.text-tools.normalize",
          "title": "整理文本",
          "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text"],
            "properties": {
              "text": { "type": "string", "maxLength": 100000 },
              "collapseSpaces": { "type": "boolean" }
            }
          },
          "outputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text", "changed"],
            "properties": {
              "text": { "type": "string", "maxLength": 100000 },
              "changed": { "type": "boolean" }
            }
          }
        }],
        "menus": [{
          "location": "tools",
          "command": "com.example.text-tools.normalize"
        }],
        "settings": [{
          "route": "com.example.text-tools.general",
          "title": "文本整理",
          "schema": {
            "type": "object",
            "additionalProperties": false,
            "properties": {
              "collapseSpaces": { "type": "boolean", "default": true }
            }
          }
        }]
      }
    }
    """#

    // MARK: - inProcess 正例

    static let inProcessManifestJSON = #"""
    {
      "manifestVersion": 1,
      "id": "com.example.watcher",
      "name": "监视器",
      "version": "0.3.1",
      "hostAPI": ">=1.0.0 <2.0.0",
      "execution": {
        "mode": "inProcess",
        "module": "WatcherModule",
        "entrySymbol": "mactool_watcher_entry"
      },
      "platform": { "os": "macos", "minimumVersion": "14.0" },
      "activation": ["onCommand:com.example.watcher.toggle", "onStartup"],
      "capabilities": [
        { "id": "clipboard.read", "purpose": "读取剪贴板内容以监视变化" }
      ],
      "requires": [
        {
          "contract": "com.mactool.contract.ocr",
          "versionRange": ">=1.0.0 <2.0.0",
          "optional": true
        }
      ],
      "provides": [
        {
          "contract": "com.mactool.contract.watcher",
          "contractVersion": "1.0.0",
          "providerID": "com.example.watcher.native",
          "capabilities": ["clipboard.read"]
        }
      ],
      "contributions": {
        "commands": [{
          "id": "com.example.watcher.toggle",
          "title": "切换监视",
          "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "properties": { "enable": { "type": "boolean" } }
          },
          "outputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["enabled"],
            "properties": { "enabled": { "type": "boolean" } }
          },
          "effect": "localMutation",
          "timeoutMs": 5000,
          "maxConcurrency": 1
        }],
        "menus": [{ "location": "tools", "command": "com.example.watcher.toggle" }],
        "settings": [{
          "route": "com.example.watcher.general",
          "title": "监视器",
          "schema": {
            "type": "object",
            "additionalProperties": false,
            "properties": {
              "interval": { "type": "integer", "minimum": 1, "default": 5 }
            }
          }
        }]
      }
    }
    """#

    // MARK: - declarative 正例（内联工作流）

    static let declarativeManifestJSON = #"""
    {
      "manifestVersion": 1,
      "id": "com.example.flow",
      "name": "整理流程",
      "version": "1.2.0",
      "hostAPI": ">=1.0.0 <2.0.0",
      "execution": {
        "mode": "declarative",
        "workflowInline": {
          "workflowVersion": 1,
          "id": "com.example.flow.pipeline",
          "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text"],
            "properties": { "text": { "type": "string", "maxLength": 100000 } }
          },
          "outputSchema": {
            "type": "object",
            "additionalProperties": false,
            "required": ["text"],
            "properties": { "text": { "type": "string" } }
          },
          "nodes": [
            {
              "id": "prepare",
              "type": "command",
              "command": "com.example.flow.prepare",
              "timeoutMs": 30000
            },
            {
              "id": "render",
              "type": "command",
              "command": "com.example.flow.render",
              "dependsOn": ["prepare"],
              "errorPolicy": "abort",
              "params": { "source": "${node.prepare.output}" }
            }
          ]
        }
      },
      "platform": { "os": "macos", "minimumVersion": "14.0" },
      "activation": ["onService:com.mactool.contract.text"],
      "requires": [
        {
          "contract": "com.mactool.contract.text",
          "versionRange": ">=1.0.0 <2.0.0",
          "optional": true
        }
      ],
      "contributions": {
        "commands": [
          {
            "id": "com.example.flow.prepare",
            "title": "准备文本",
            "inputSchema": {
              "type": "object",
              "additionalProperties": false,
              "required": ["text"],
              "properties": { "text": { "type": "string" } }
            },
            "outputSchema": {
              "type": "object",
              "additionalProperties": false,
              "required": ["text"],
              "properties": { "text": { "type": "string" } }
            }
          },
          {
            "id": "com.example.flow.render",
            "title": "渲染结果",
            "inputSchema": {
              "type": "object",
              "additionalProperties": false,
              "required": ["source"],
              "properties": { "source": { "type": "string" } }
            },
            "outputSchema": {
              "type": "object",
              "additionalProperties": false,
              "required": ["text"],
              "properties": { "text": { "type": "string" } }
            }
          }
        ]
      }
    }
    """#

    // MARK: - declarative 正例（workflowPath + 工作流文件）

    static let declarativePathManifestJSON = #"""
    {
      "manifestVersion": 1,
      "id": "com.example.flowfile",
      "name": "流程文件",
      "version": "2.0.0",
      "hostAPI": ">=1.0.0 <2.0.0",
      "execution": {
        "mode": "declarative",
        "workflowPath": "workflows/main.json"
      },
      "contributions": {
        "workflows": [{ "path": "workflows/main.json" }],
        "commands": [
          {
            "id": "com.example.flowfile.prepare",
            "title": "准备文本",
            "inputSchema": { "type": "object", "additionalProperties": false },
            "outputSchema": { "type": "object", "additionalProperties": false }
          },
          {
            "id": "com.example.flowfile.render",
            "title": "渲染结果",
            "inputSchema": { "type": "object", "additionalProperties": false },
            "outputSchema": { "type": "object", "additionalProperties": false }
          }
        ]
      }
    }
    """#

    // MARK: - 有效工作流定义（与 flowfile 清单命令对应）

    static let workflowJSON = #"""
    {
      "workflowVersion": 1,
      "id": "com.example.flowfile.pipeline",
      "inputSchema": {
        "type": "object",
        "additionalProperties": false,
        "required": ["text"],
        "properties": { "text": { "type": "string", "maxLength": 100000 } }
      },
      "outputSchema": {
        "type": "object",
        "additionalProperties": false,
        "required": ["text"],
        "properties": { "text": { "type": "string" } }
      },
      "nodes": [
        {
          "id": "fetch",
          "type": "command",
          "command": "com.example.flowfile.prepare",
          "errorPolicy": "continue",
          "timeoutMs": 10000
        },
        {
          "id": "render",
          "type": "command",
          "command": "com.example.flowfile.render",
          "dependsOn": ["fetch"],
          "params": { "source": "${node.fetch.output}", "mode": "fast" }
        }
      ]
    }
    """#
}
