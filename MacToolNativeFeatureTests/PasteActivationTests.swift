import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// 自动粘贴「激活确认 + 短重试」策略的确定性测试。
/// 前台应用查询与等待都是注入的假实现，不产生真实休眠，重复运行结果一致。
@MainActor
final class PasteActivationTests: XCTestCase {
    private let targetPID: pid_t = 4242
    private let otherPID: pid_t = 7

    func testAlreadyActiveDoesNotSleep() async {
        var sleeps: [Duration] = []
        let waiter = PasteActivationWaiter(
            policy: .init(maxAttempts: 8, retryInterval: .milliseconds(25)),
            frontmostPID: { self.targetPID },
            sleep: { sleeps.append($0) }
        )

        let activated = await waiter.wait(for: targetPID)

        XCTAssertTrue(activated)
        XCTAssertEqual(sleeps.count, 0, "目标应用已在前台时不应产生任何等待")
    }

    func testRetriesUntilTargetIsFrontmost() async {
        var checks = 0
        var sleeps: [Duration] = []
        let waiter = PasteActivationWaiter(
            policy: .init(maxAttempts: 5, retryInterval: .milliseconds(20)),
            frontmostPID: {
                checks += 1
                return checks >= 3 ? self.targetPID : self.otherPID
            },
            sleep: { sleeps.append($0) }
        )

        let activated = await waiter.wait(for: targetPID)

        XCTAssertTrue(activated)
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(sleeps, [.milliseconds(20), .milliseconds(20)])
    }

    func testExhaustsAttemptsWhenTargetNeverActivates() async {
        var checks = 0
        var sleeps = 0
        let waiter = PasteActivationWaiter(
            policy: .init(maxAttempts: 4, retryInterval: .milliseconds(10)),
            frontmostPID: {
                checks += 1
                return self.otherPID
            },
            sleep: { _ in sleeps += 1 }
        )

        let activated = await waiter.wait(for: targetPID)

        XCTAssertFalse(activated)
        XCTAssertEqual(checks, 4, "最多检查 maxAttempts 次")
        XCTAssertEqual(sleeps, 3, "最后一次检查后不再等待")
    }

    func testZeroAttemptsNeverReportsActivation() async {
        var checks = 0
        let waiter = PasteActivationWaiter(
            policy: .init(maxAttempts: 0, retryInterval: .milliseconds(10)),
            frontmostPID: {
                checks += 1
                return self.targetPID
            },
            sleep: { _ in XCTFail("不应产生等待") }
        )

        let activated = await waiter.wait(for: targetPID)

        XCTAssertFalse(activated)
        XCTAssertEqual(checks, 0)
    }

    func testDefaultPolicyStaysWithinShortBudget() {
        let policy = PasteActivationWaiter.Policy.default

        XCTAssertEqual(policy.maxAttempts, 8)
        XCTAssertEqual(policy.retryInterval, .milliseconds(25))
        // 8 次检查、间隔 25ms：最坏约 175ms 的等待，远短于用户可感知的卡顿。
        XCTAssertGreaterThan(policy.maxAttempts, 1)
    }

    /// 用生产默认实现（真实 Task.sleep + NSWorkspace 前台应用查询）跑一次超时回退，
    /// 确认回退路径真的会在有限时间内结束，而不是无限等待。
    func testProductionWaiterGivesUpInBoundedTime() async {
        let waiter = PasteActivationWaiter()
        let start = Date()

        let activated = await waiter.wait(for: -1)

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(activated, "不存在的进程不可能成为前台应用")
        XCTAssertGreaterThan(elapsed, 0.05, "应发生有限次重试等待")
        XCTAssertLessThan(elapsed, 2.0, "重试必须在极短时间内结束并回退")
    }
}
