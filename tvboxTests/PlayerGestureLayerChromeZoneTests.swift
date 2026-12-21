#if os(iOS)
import Testing
import SwiftUI
import UIKit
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
        forTap: Bool = true,
        showsRotateButton: Bool = true
    ) -> Bool {
        PlayerGestureLayer.isInChromeZone(
            location: point, size: size,
            insets: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0),
            controlsVisible: controlsVisible,
            isLocked: isLocked,
            isFullScreen: true,
            centerPlayButtonVisible: centerPlayButtonVisible,
            lockButtonVisible: lockButtonVisible,
            forTap: forTap,
            showsRotateButton: showsRotateButton)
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

    @Test("iPad 无旋转钮时左侧空白不算按钮区，右侧锁区不变")
    func padNoRotateButtonLeftBlank() {
        #expect(zone(CGPoint(x: 60, y: 512),
                     showsRotateButton: false) == false)
        #expect(zone(CGPoint(x: 1306, y: 512),
                     showsRotateButton: false) == true)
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

    /// 手势面在控制栏之下：按钮区手势面不吃命中（按钮
    /// 在上层先命中，不要转发命中——转发到的不是
    /// SwiftUI 按钮的命中链，按键全失效）；空白区命中
    /// 归手势面本身（单击隐藏/双击暂停）。
    @Test("按钮区手势面不吃命中，空白区归手势面")
    @MainActor
    func hitTestChromeZoneNilBlankSurface() {
        let surface = PlayerGestureHitView(
            frame: CGRect(x: 0, y: 0, width: 1366, height: 1024))
        surface.config = PlayerGestureSurfaceConfig(
            gesturesActive: true, controlsVisible: true,
            isLocked: false, isFullScreen: true,
            centerPlayButtonVisible: false, lockButtonVisible: false,
            doubleTapSeek: true, disableGestures: false,
            currentTime: 0, duration: 100)

        #expect(surface.hitTest(CGPoint(x: 72, y: 48), with: nil) == nil)
        #expect(surface.hitTest(CGPoint(x: 683, y: 980), with: nil) == nil)
        #expect(surface.hitTest(CGPoint(x: 683, y: 512), with: nil) === surface)
    }

    /// 音频模式手势面停用：全屏任意点（含左上返回钮区）
    /// 都不吃命中，音频层按钮才能收到点按（音频层已提
    /// 到手势面之上 + 停用整层 allowsHitTesting 关）。
    @Test("停用时手势面全屏不吃命中")
    @MainActor
    func hitTestDisabledNilEverywhere() {
        let surface = PlayerGestureHitView(
            frame: CGRect(x: 0, y: 0, width: 1366, height: 1024))
        surface.config = PlayerGestureSurfaceConfig(
            gesturesActive: false, controlsVisible: false,
            isLocked: false, isFullScreen: true,
            centerPlayButtonVisible: false, lockButtonVisible: false,
            doubleTapSeek: true, disableGestures: false,
            currentTime: 0, duration: 100)

        #expect(surface.hitTest(CGPoint(x: 72, y: 48), with: nil) == nil)
        #expect(surface.hitTest(CGPoint(x: 683, y: 512), with: nil) == nil)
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
