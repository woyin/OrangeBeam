import OrangeBeamCore
@testable import OrangeBeamAppKit

@MainActor
func runShottrScrollGuardTests() {
    runTest("应用规则缓存随应用生命周期和配置变化更新") {
        var workspaceDidChange: (@MainActor () -> Void)?
        var applications: [Int32: String] = [101: " CC.FFITCH.Shottr ", 0: "cc.ffitch.shottr"]
        var refreshes = 0
        var observations = 0
        let rules = ScrollApplicationRules(runningApplications: {
            refreshes += 1
            return applications
        }, observeChanges: { onChange in
            observations += 1
            workspaceDidChange = onChange
            return { workspaceDidChange = nil }
        })
        let initial: [String: ScrollException] = ["cc.ffitch.shottr": .smooth, "com.example.wheel": .reverse]

        check(rules.exceptions(sourcePID: 101, targetPID: 0).isEmpty, "启动前无规则")
        rules.apply(initial)
        rules.apply(initial)
        check(rules.exceptions(sourcePID: 101, targetPID: 0) == .smooth, "启动时识别规范化 ID")
        check(rules.exceptions(sourcePID: 0, targetPID: 0).isEmpty, "PID 0 无规则")
        check(refreshes == 1 && observations == 1, "相同配置复用缓存和订阅")

        applications[202] = "com.example.wheel"
        workspaceDidChange?()
        check(rules.exceptions(sourcePID: 101, targetPID: 202) == [.smooth, .reverse], "来源和目标取并集")
        applications[101] = nil
        workspaceDidChange?()
        check(rules.exceptions(sourcePID: 101, targetPID: 202) == .reverse, "退出后删除旧 PID")
        check(refreshes == 3, "路由只查缓存")

        rules.apply(["com.example.wheel": .smooth])
        check(rules.exceptions(sourcePID: 0, targetPID: 202) == .smooth, "重载影响已运行应用")
        check(refreshes == 4 && observations == 1, "重载直接刷新，无需重新订阅")
        rules.apply([:])
        check(workspaceDidChange == nil && rules.exceptions(sourcePID: 202, targetPID: 202).isEmpty, "空规则释放订阅并清空缓存")
        rules.apply(initial)
        check(rules.exceptions(sourcePID: 202, targetPID: 0) == .reverse, "恢复规则时重建缓存")
        rules.stop()
        check(workspaceDidChange == nil && rules.exceptions(sourcePID: 202, targetPID: 202).isEmpty, "停止时释放订阅并清空缓存")
    }
}
