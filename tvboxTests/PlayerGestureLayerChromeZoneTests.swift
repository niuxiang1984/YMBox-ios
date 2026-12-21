#if os(iOS)
import Testing
import SwiftUI
@testable import TVBox

/// iPad 手势面区判定：控制栏可见时空白区不算按钮区
/// （单击隐藏/双击暂停要落到手势面），顶/底/侧按钮区
/// 穿透给按钮；控制栏隐藏时全屏可点呼出。
@Suite("PlayerGestureLayer chrome zone")
struct PlayerGestureLayerChromeZoneTests {

    private func zone(
        _ point: CGPoint,
        size: CGSize = CGSize(width: 1366, height: 1024),
        controlsVisible: Bool = true,
        isLocked: Bool = false,
        centerPlayButtonVisible: Bool = false,
        lockButtonVisible: Bool = false,
        forTap: Bool = true
    ) -> Bool {
        PlayerGestureLayer.isInChromeZone(
            location: point, size: size,
            insets: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0),
            controlsVisible: controlsVisible,
            isLocked: isLocked,
            isFullScreen: true,
            centerPlayButtonVisible: centerPlayButtonVisible,
            lockButtonVisible: lockButtonVisible,
            forTap: forTap)
    }

    @Test("iPad 横屏控制栏可见时中心空白不算按钮区")
    func centerBlankIsNotChromeZone() {
        #expect(zone(CGPoint(x: 683, y: 512)) == false)
        #expect(zone(CGPoint(x: 683, y: 300)) == false)
        #expect(zone(CGPoint(x: 683, y: 800)) == false)
    }

    @Test("顶栏/底栏/侧钮区算按钮区")
    func barsAreChromeZone() {
        #expect(zone(CGPoint(x: 683, y: 40)) == true)
        #expect(zone(CGPoint(x: 683, y: 980)) == true)
        #expect(zone(CGPoint(x: 60, y: 512)) == true)
        #expect(zone(CGPoint(x: 1306, y: 512)) == true)
    }

    @Test("控制栏隐藏时全屏不算按钮区")
    func hiddenControlsNoChromeZone() {
        #expect(zone(CGPoint(x: 683, y: 40), controlsVisible: false) == false)
        #expect(zone(CGPoint(x: 683, y: 980), controlsVisible: false) == false)
        #expect(zone(CGPoint(x: 60, y: 512), controlsVisible: false) == false)
    }

    @Test("中间圆钮/锁定解锁钮区让给按钮")
    func centerAndLockButtonsAreChromeZone() {
        #expect(zone(CGPoint(x: 683, y: 512),
                     centerPlayButtonVisible: true) == true)
        #expect(zone(CGPoint(x: 1306, y: 512),
                     controlsVisible: false,
                     isLocked: true,
                     lockButtonVisible: true) == true)
    }

    @Test("双击分区按实际宽度三等分")
    func doubleTapZones() {
        #expect(PlayerGestureLayer.doubleTapZone(
            x: 100, width: 1366, doubleTapSeek: true) == .left)
        #expect(PlayerGestureLayer.doubleTapZone(
            x: 683, width: 1366, doubleTapSeek: true) == .center)
        #expect(PlayerGestureLayer.doubleTapZone(
            x: 1266, width: 1366, doubleTapSeek: true) == .right)
        #expect(PlayerGestureLayer.doubleTapZone(
            x: 100, width: 1366, doubleTapSeek: false) == .center)
    }
}
#endif
