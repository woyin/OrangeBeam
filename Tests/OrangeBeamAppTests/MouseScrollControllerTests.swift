import CoreGraphics
import OrangeBeamCore
@testable import OrangeBeamAppKit

func runMouseScrollControllerTests() {
    runTest("实际滚动路由分别应用平滑与反转例外") {
        var settings = MouseScrollSettings()
        settings.smooth = true
        settings.reverseVertical = true
        settings.reverseHorizontal = true
        let normal = MouseScrollRoute(settings: settings, exceptions: [])
        let reverseDisabled = MouseScrollRoute(settings: settings, exceptions: .reverse)
        let smoothDisabled = MouseScrollRoute(settings: settings, exceptions: .smooth)
        let bothDisabled = MouseScrollRoute(settings: settings, exceptions: [.smooth, .reverse])

        guard let event = CGEvent(source: nil) else {
            check(false, "创建内存测试事件")
            return
        }
        event.type = .scrollWheel
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 1)
        check(normal.accepts(event) && normal.smooth && normal.reverseVertical && normal.reverseHorizontal, "普通目标启用两个功能")
        check(reverseDisabled.accepts(event) && reverseDisabled.smooth && !reverseDisabled.reverses, "禁反转时仍平滑")
        check(smoothDisabled.accepts(event) && !smoothDisabled.smooth && smoothDisabled.reverseVertical && smoothDisabled.reverseHorizontal, "禁平滑时仍可反转")
        check(!bothDisabled.accepts(event) && !bothDisabled.smooth && !bothDisabled.reverses, "双禁原样放行")
        check(bothDisabled.cancelsMotion(reversed: false) && smoothDisabled.cancelsMotion(reversed: false), "禁平滑取消现有惯性")
        check(reverseDisabled.cancelsMotion(reversed: true) && !reverseDisabled.cancelsMotion(reversed: false), "禁反转只取消已反转的惯性")

        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        check(!reverseDisabled.accepts(event), "保留触控板过滤")
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 101)
        check(!smoothDisabled.accepts(event) && smoothDisabled.cancelsMotion(reversed: false), "来源事件过滤独立于惯性取消")
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        MouseScrollFilter.mark(event)
        check(!normal.accepts(event), "保留生成事件过滤")
    }
    runTest("smooth scroll floors each nonzero pixel delta before scaling") {
        let step = 33.6
        let speed = 2.70
        check(smoothedMouseScrollPixels(0, step: step, speed: speed) == 0, "zero stays zero")
        check(abs(smoothedMouseScrollPixels(1, step: step, speed: speed) - 90.72) < 0.000_001, "positive minimum")
        check(abs(smoothedMouseScrollPixels(-1, step: step, speed: speed) + 90.72) < 0.000_001, "negative minimum")
        check(abs(smoothedMouseScrollPixels(step, step: step, speed: speed) - 90.72) < 0.000_001, "exact step")
        check(abs(smoothedMouseScrollPixels(50, step: step, speed: speed) - 135) < 0.000_001, "positive above step")
        check(abs(smoothedMouseScrollPixels(-50, step: step, speed: speed) + 135) < 0.000_001, "negative above step")
        check(smoothedMouseScrollPixels(.nan, step: step, speed: speed).isNaN, "invalid delta stays invalid")
    }

    runTest("mouse scroll destination requires both window and process") {
        let target = MouseScrollDestination(pid: 17, window: 42)
        check(target != nil, "valid destination")
        check(target != MouseScrollDestination(pid: 18, window: 42), "process change")
        check(target != MouseScrollDestination(pid: 17, window: 43), "window change")
        check(MouseScrollDestination(pid: 0, window: 42) == nil, "missing PID")
        check(MouseScrollDestination(pid: 17, window: 0) == nil, "missing window")
    }
}
