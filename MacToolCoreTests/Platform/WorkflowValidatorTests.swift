//
// WorkflowValidatorTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T04 工作流校验测试（docs/plugin-implementation-tasks.md T04）：
// - 有效工作流通过 StrictJSON + 冻结 Schema + 语义校验；
// - 反例：环依赖、悬挂依赖、未知字段、无效版本、节点 ID 重复、
//   无效参数引用、未知节点类型、命令节点缺命令引用与非法字节。
//

import CoreTypes
import PluginSDK
import XCTest

final class WorkflowValidatorTests: XCTestCase {
    private let workflow = ManifestFixtures.workflowJSON

    private func assertSingleIssue(
        _ text: String, path expectedPath: String, code expectedCode: ManifestValidationCode,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let found = WorkflowValidator.validate(text)
        XCTAssertEqual(found.count, 1, "应只有一个定位错误：\(found)", file: file, line: line)
        guard let issue = found.first else { return }
        XCTAssertEqual(
            issue.path.description, expectedPath,
            "定位路径不符：\(issue.description)", file: file, line: line
        )
        XCTAssertEqual(
            issue.code, expectedCode, "失败类别不符：\(issue.description)",
            file: file, line: line
        )
    }

    private func replace(
        _ target: String, _ replacement: String,
        file: StaticString = #filePath, line: UInt = #line
    ) -> String {
        guard workflow.contains(target) else {
            XCTFail("替换目标不存在：\(target)", file: file, line: line)
            return workflow
        }
        return ManifestFixtures.replacing(workflow, target, replacement)
    }

    // MARK: 正例

    func testValidWorkflowPassesFullPipeline() {
        let found = WorkflowValidator.validate(workflow)
        XCTAssertTrue(found.isEmpty, "应当通过校验：\(found)")
    }

    // MARK: 版本与未知字段

    func testUnsupportedWorkflowVersion() {
        assertSingleIssue(
            replace("\"workflowVersion\": 1", "\"workflowVersion\": 2"),
            path: "$.workflowVersion",
            code: .unsupportedWorkflowVersion(2)
        )
    }

    func testUnknownNodeFieldRejectedBySchema() {
        assertSingleIssue(
            replace(
                "\"timeoutMs\": 10000",
                "\"timeoutMs\": 10000, \"unknownNodeField\": true"
            ),
            path: "$.nodes[0].unknownNodeField",
            code: .unknownField("unknownNodeField")
        )
    }

    func testDuplicateJSONKeyRejectedByStrictJSON() {
        let mutated = replace(
            "\"id\": \"com.example.flowfile.pipeline\",",
            "\"id\": \"com.example.flowfile.pipeline\",\n      \"id\": \"com.example.flowfile.pipeline\","
        )
        let found = WorkflowValidator.validate(mutated)
        XCTAssertEqual(found.count, 1)
        guard case .invalidJSON(let detail) = found[0].code else {
            return XCTFail("应报告 invalidJSON：\(found[0])")
        }
        XCTAssertTrue(detail.contains("重复键"))
    }

    func testInvalidUTF8BytesRejected() {
        let found = WorkflowValidator.validate([UInt8]([0x7B, 0xC0, 0x7D]))
        XCTAssertEqual(found.count, 1)
        guard case .invalidJSON = found[0].code else {
            return XCTFail("应报告 invalidJSON：\(found[0])")
        }
    }

    // MARK: 图结构

    func testCycleDependencyRejected() {
        let cycle = #"""
        {
          "workflowVersion": 1,
          "id": "com.example.cycle",
          "nodes": [
            { "id": "a", "type": "command", "command": "com.example.flowfile.prepare",
              "dependsOn": ["b"] },
            { "id": "b", "type": "command", "command": "com.example.flowfile.render",
              "dependsOn": ["a"] }
          ]
        }
        """#
        let found = WorkflowValidator.validate(cycle)
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .cyclicDependency(let cycleIDs) = found[0].code else {
            return XCTFail("应报告依赖环：\(found)")
        }
        XCTAssertEqual(Set(cycleIDs), ["a", "b"])
        XCTAssertTrue(found[0].message.contains("工作流依赖环"))
    }

    func testSelfCycleRejected() {
        let selfCycle = #"""
        {
          "workflowVersion": 1,
          "id": "com.example.cycle",
          "nodes": [
            { "id": "a", "type": "command", "command": "com.example.flowfile.prepare",
              "dependsOn": ["a"] }
          ]
        }
        """#
        let found = WorkflowValidator.validate(selfCycle)
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .cyclicDependency = found[0].code else {
            return XCTFail("应报告依赖环：\(found)")
        }
    }

    func testDanglingDependencyRejected() {
        assertSingleIssue(
            replace(
                "\"dependsOn\": [\"fetch\"],",
                "\"dependsOn\": [\"fetch\", \"ghost\"],"
            ),
            path: "$.nodes[1].dependsOn[1]",
            code: .danglingDependency("ghost")
        )
    }

    func testDuplicateNodeIDRejected() {
        let duplicated = #"""
        {
          "workflowVersion": 1,
          "id": "com.example.duplicate",
          "nodes": [
            { "id": "a", "type": "command", "command": "com.example.flowfile.prepare" },
            { "id": "a", "type": "command", "command": "com.example.flowfile.render" }
          ]
        }
        """#
        let found = WorkflowValidator.validate(duplicated)
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .duplicateNode(let nodeID) = found[0].code else {
            return XCTFail("应报告节点重复：\(found)")
        }
        XCTAssertEqual(nodeID, "a")
        XCTAssertEqual(found[0].path.description, "$.nodes[1].id")
    }

    // MARK: 参数引用

    func testUnknownParameterNodeReferenceRejected() {
        assertSingleIssue(
            replace(
                "\"source\": \"${node.fetch.output}\"",
                "\"source\": \"${node.ghost.output}\""
            ),
            path: "$.nodes[1].params.source",
            code: .invalidParameterReference("${node.ghost.output}")
        )
    }

    func testSelfParameterReferenceRejected() {
        let selfRef = #"""
        {
          "workflowVersion": 1,
          "id": "com.example.selfref",
          "nodes": [
            {
              "id": "a",
              "type": "command",
              "command": "com.example.flowfile.prepare",
              "params": { "source": "${node.a.output}" }
            }
          ]
        }
        """#
        assertSingleIssue(
            selfRef,
            path: "$.nodes[0].params.source",
            code: .invalidParameterReference("${node.a.output}")
        )
    }

    func testMalformedParameterReferenceRejected() {
        assertSingleIssue(
            replace(
                "\"source\": \"${node.fetch.output}\"",
                "\"source\": \"${unknown.fetch}\""
            ),
            path: "$.nodes[1].params.source",
            code: .invalidParameterReference("${unknown.fetch}")
        )
    }

    // MARK: 节点类型与命令引用

    func testUnknownNodeTypeRejected() {
        assertSingleIssue(
            replace(
                "\"type\": \"command\",",
                "\"type\": \"transform\","
            ),
            path: "$.nodes[0].type",
            code: .unknownNodeType("transform")
        )
    }

    func testCommandNodeWithoutCommandRejected() {
        let missing = #"""
        {
          "workflowVersion": 1,
          "id": "com.example.nocmd",
          "nodes": [
            { "id": "a", "type": "command" }
          ]
        }
        """#
        assertSingleIssue(
            missing,
            path: "$.nodes[0].command",
            code: .missingField("command")
        )
    }

    func testEmptyNodesRejectedBySchema() {
        let empty = #"""
        { "workflowVersion": 1, "id": "com.example.empty", "nodes": [] }
        """#
        let found = WorkflowValidator.validate(empty)
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .schemaFailure = found[0].code else {
            return XCTFail("应报告 schemaFailure：\(found)")
        }
        XCTAssertEqual(found[0].path.description, "$.nodes")
    }

    func testMissingNodesFieldRejected() {
        let missing = #"""
        { "workflowVersion": 1, "id": "com.example.nonodes" }
        """#
        let found = WorkflowValidator.validate(missing)
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .schemaFailure(let detail) = found[0].code else {
            return XCTFail("应报告 schemaFailure：\(found)")
        }
        XCTAssertTrue(detail.contains("缺少必需属性 nodes"), "\(detail)")
        XCTAssertEqual(found[0].path.description, "$.nodes")
    }

    func testInvalidWorkflowIDRejected() {
        let found = WorkflowValidator.validate(
            replace(
                "\"id\": \"com.example.flowfile.pipeline\"",
                "\"id\": \"Bad_ID\""
            )
        )
        XCTAssertEqual(found.count, 1, "\(found)")
        guard case .invalidIdentifier = found[0].code else {
            return XCTFail("应报告 invalidIdentifier：\(found)")
        }
        XCTAssertEqual(found[0].path.description, "$.id")
    }
}
