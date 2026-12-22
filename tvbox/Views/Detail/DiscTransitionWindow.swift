#if os(iOS)
import SwiftUI
import UIKit

// MARK: - 光碟进出场独立窗口层
//
// 用户 2026-12-15 录屏实证：同窗口 SwiftUI overlay 跟着
// 主界面一起旋转，进场黑屏时详情返回/收藏按钮与状态栏
// 仍压在黑屏上露出竖转横，出场碟机/光碟也横转竖，像与
// 播放画面同一层。改独立 UIWindow：窗口层级压过详情/
// 播放层与原生 toolbar，根 VC 隐藏状态栏；手机内容容器
// 固定竖屏尺寸，界面转横屏时容器在系统转屏动画同一
// coordinator 里反向旋转，视觉上钉死在灵动岛一侧屏顶，
// 不随主界面旋转。iPad 不钉竖屏，用实际尺寸居中。

@MainActor
final class DiscTransitionWindowController {
    static let shared = DiscTransitionWindowController()

    private var window: UIWindow?
    private var phaseKey: String?
    private weak var previousKeyWindow: UIWindow?
    /// 转场期间被刷黑的主窗口原背景色，撤窗时恢复。
    private var savedWindowBackgrounds: [(UIWindow, UIColor?)] = []
    /// 出场段主窗口整幅黑盖层：刷黑只刷 UIWindow
    /// backgroundColor，主窗根视图（SwiftUI hosting，
    /// 浅色白底）仍在上面；转场窗转屏时整窗旋转、
    /// 超尺寸黑幕被窗框裁切，旋转中段露出的下层正是
    /// 主窗白底矩形（用户 2026-12-19 录屏：出场首帧
    /// 竖屏帧下半幅纯白圆角矩形，随后上边下移收成
    /// 梯形消失，3.867–4.067s，光碟出仓之前）。盖层
    /// 随主窗一起旋转，露出也是黑；交棒 reveal 前
    /// 撤掉，不挡真页交叉淡出。进场不盖（详情页
    /// 形变需可见）。
    private var mainWindowBlackCovers: [UIView] = []

    func removeMainWindowBlackCovers() {
        for cover in mainWindowBlackCovers {
            cover.removeFromSuperview()
        }
        mainWindowBlackCovers = []
    }
    /// 终帧交叉淡出在途：状态 onChange 的 dismiss 不许
    /// 抢先硬撤窗（闪一下根源之一）。
    private var isFadingOut = false
    /// 收尾淡出预备：真页状态先落定（触发 onChange
    /// 撤窗）再起淡出，期间撤窗请求一律让路。旧版
    /// 状态变更的 onChange 抢在 fadeOut 前 dismiss，
    /// 快照窗瞬撤、播放 cover 还在关闭中，露一帧黑
    /// 再跳真页（用户 2026-12-19 录屏逐帧）。
    private var isDismissHeld = false
    /// 快照 reveal 动画真正播完时刻：finish 计时与
    /// 动画起点有同步开销差，未播完不许起淡出。
    private var snapshotRevealEndTime: CFTimeInterval = 0

    var snapshotRevealFinished: Bool {
        !snapshotRevealActive
            || CACurrentMediaTime() >= snapshotRevealEndTime
    }

    func holdDismissForRevealFinish() {
        isDismissHeld = true
    }

    func releaseDismissHold() {
        isDismissHeld = false
    }

    private init() {}

    /// 入场前捕获的详情页快照：出场 reveal 用快照 +
    /// Core Animation transform（系统合成器逐帧，
    /// 不重排版真页），终帧与真页交叉淡出。真页
    /// SwiftUI 逐帧缩放掉帧/跳上来（用户
    /// 2026-12-16 选此方案试）。
    private var detailSnapshot: UIImage?
    private(set) var snapshotRevealActive = false

    var hasDetailSnapshot: Bool { detailSnapshot != nil }

    /// 提前拍：详情页空闲时调用（见 DetailView 预备任务），
    /// 进场首帧不再同步 drawHierarchy 整屏卡顿。渲染
    /// 封顶 2x（旧版默认 3x 整屏约 1206×2622，捕获与
    /// reveal 合成双份重）；终帧交叉淡出吞掉清晰度差。
    func captureDetailSnapshot() {
        // 盖层淡出在途不拍：drawHierarchy 按 model 值
        // 渲染，盖层 alpha 动画 model 已 0，拍到的是
        // 黑垫未撤/雾未恢复的暗真页（亮度 53），覆盖
        // 掉亮快照后下次 reveal 全程偏暗。
        guard mainWindowSnapshotCover == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
              let main = scene.windows.first(where: {
                  $0.windowLevel == .normal && !$0.isHidden
              }) else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(main.screen.scale, 2)
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: main.bounds.size, format: format)
        // afterScreenUpdates=true：false 按 model 层树渲染，
        // CA 动画 presentation 值、玻璃/羽化合成层不进图，
        // iPad 大屏快照比真页暗一截，收尾交叉淡出即淡黑
        // 闪一下（用户 2026-12-21 iPad 报告；手机同路径
        // 已多轮修时序仍只剩 iPad）。捕获在详情空闲预备
        // 期，强制提交一帧的开销可接受。
        let captured = renderer.image { _ in
            main.drawHierarchy(in: main.bounds,
                               afterScreenUpdates: true)
        }
        // 近纯黑快照（拍到黑垫/未渲染帧）直接弃用，
        // reveal 走真页兜底，不拿黑图盖满再淡出。
        if Self.meanLuminance(captured) < 8 {
            CrashLogStore.breadcrumb(
                "详情快照弃用 近纯黑亮度\(Self.meanLuminance(captured))")
            detailSnapshot = nil
            return
        }
        detailSnapshot = captured
        // 快照本身是否黑的定性面包屑（2026-12-20
        // 交棒盖层后淡黑仍有）：亮度近 0 = 拍到黑页，
        // 盖层再对也淡黑；正常亮度则查盖层/真页提交。
        if let detailSnapshot {
            CrashLogStore.breadcrumb(
                "详情快照捕获 亮度\(Self.meanLuminance(detailSnapshot)) 尺寸\(Int(detailSnapshot.size.width))x\(Int(detailSnapshot.size.height))")
        }
    }

    private static func meanLuminance(_ image: UIImage) -> Int {
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        guard let ctx = CGContext(
            data: &pixels, width: 8, height: 8,
            bitsPerComponent: 8, bytesPerRow: 8 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cg = image.cgImage else { return -1 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        var sum = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            sum += Int(pixels[i]) * 299 / 1000
                + Int(pixels[i + 1]) * 587 / 1000
                + Int(pixels[i + 2]) * 114 / 1000
        }
        return sum / 64
    }

    /// 快照从光碟交棒点放大铺满。返回 false = 无
    /// 快照，调用方走真页 reveal 兜底。
    func revealSnapshot(duration: TimeInterval) -> Bool {
        guard let image = detailSnapshot,
              let root = window?.rootViewController
                as? DiscTransitionViewController else {
            return false
        }
        // 快照方向与当前屏不一致（iPad 详情竖屏拍、播放
        // 横屏返回，或反之）：scaleToFill 拉伸的快照与
        // 真页几何全对不上，展开+交叉淡出必闪。弃用
        // 快照走真页 reveal，收尾也不再交棒盖层淡出。
        if let bounds = window?.bounds, bounds.height > 0,
           image.size.height > 0 {
            let imageAspect = image.size.width / image.size.height
            let boundsAspect = bounds.width / bounds.height
            if abs(imageAspect - boundsAspect) / boundsAspect > 0.02 {
                CrashLogStore.breadcrumb(
                    "快照方向不一致弃用 图\(Int(image.size.width))x\(Int(image.size.height)) 窗\(Int(bounds.width))x\(Int(bounds.height))")
                detailSnapshot = nil
                return false
            }
        }
        snapshotRevealActive = true
        isFadingOut = false
        isDismissHeld = false
        // 交棒起快照盖满转场窗，主窗黑盖层撤掉，
        // 收尾淡出露出真详情（不撤会淡到黑再跳）。
        removeMainWindowBlackCovers()
        window?.alpha = 1
        root.showSnapshotReveal(
            image: image, duration: duration)
        // 动画下一帧才真正起播，播完时刻留一帧余量，
        // finish 据此等齐再淡出，不截断展开末段。
        snapshotRevealEndTime = CACurrentMediaTime()
            + duration + 1.0 / 60.0
        return true
    }

    func clearSnapshotReveal() {
        snapshotRevealActive = false
        detailSnapshot = nil
    }

    /// 退场收尾在不透明快照遮盖下按当前真页重拍：
    /// 入场前快照的继续播放进度/选集钉位/雾效相位
    /// 在播放期间已过期，收尾交叉淡出露差异偶发闪
    /// 详情页（用户 2026-12-22 拍板此修法）。调用点
    /// 在 finishDiscExit 的保持段：播放层已撤、清理/
    /// 钉位/恢复预备已跑完，真页在转场窗下是终帧
    /// 状态；重拍后先把转场窗内全幅旧快照交叉淡到
    /// 新快照，再交棒盖层淡出，全程无瞬时交换。
    /// 重拍失败（近纯黑/方向不一致/无主窗）保留旧
    /// 快照走原路径，不阻塞退场。
    func refreshDetailSnapshotForExit(
        crossfadeDuration: TimeInterval = 0.18,
        completion: @escaping () -> Void
    ) {
        guard mainWindowSnapshotCover == nil,
              let scene = window?.windowScene
                ?? UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .first(where: {
                        $0.activationState == .foregroundActive
                    }),
              let main = scene.windows.first(where: {
                  $0 !== window && $0.windowLevel == .normal
                      && !$0.isHidden
              }) else {
            CrashLogStore.breadcrumb(
                "退场快照重拍跳过 无主窗或盖层在途")
            completion()
            return
        }
        // 推迟一轮 runloop 再拍：调用方刚跑完 teardown/
        // 钉位/恢复预备并解冻雾效，SwiftUI 状态发布要
        // 下一轮才落到视图层，同步拍会拍到落盘前进度/
        // 钉位前选集行。保持段旧快照不透明盖满，多等
        // 一帧不露真页；重活已在调用前跑完，捕获本身
        // 不与卸载/落盘/删缓存抢主线程。
        DispatchQueue.main.async { [weak self] in
            guard let self else { completion(); return }
            self.captureRefreshedSnapshot(
                main: main,
                crossfadeDuration: crossfadeDuration,
                completion: completion)
        }
    }

    private func captureRefreshedSnapshot(
        main: UIWindow,
        crossfadeDuration: TimeInterval,
        completion: @escaping () -> Void
    ) {
        // 盖层若在等待的一帧里被交棒（异常路径），
        // 主窗顶层已是旧快照盖层，拍到的是盖层本身，
        // 弃拍保留旧快照走原淡出。
        guard mainWindowSnapshotCover == nil else {
            CrashLogStore.breadcrumb(
                "退场快照重拍跳过 盖层已交棒")
            completion()
            return
        }
        // 真页终帧几何先落定再拍，钉位滚动/状态发布
        // 不进图一半。
        main.layoutIfNeeded()
        CATransaction.flush()
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(main.screen.scale, 2)
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: main.bounds.size, format: format)
        let captured = renderer.image { _ in
            main.drawHierarchy(in: main.bounds,
                               afterScreenUpdates: true)
        }
        let luminance = Self.meanLuminance(captured)
        if luminance < 8 {
            CrashLogStore.breadcrumb(
                "退场快照重拍弃用 近纯黑亮度\(luminance) 保留旧快照")
            completion()
            return
        }
        if let old = detailSnapshot,
           old.size.height > 0, captured.size.height > 0 {
            let oldAspect = old.size.width / old.size.height
            let newAspect = captured.size.width
                / captured.size.height
            if abs(newAspect - oldAspect) / oldAspect > 0.02 {
                CrashLogStore.breadcrumb(
                    "退场快照重拍弃用 方向不一致 新\(Int(captured.size.width))x\(Int(captured.size.height)) 旧\(Int(old.size.width))x\(Int(old.size.height))")
                completion()
                return
            }
        }
        detailSnapshot = captured
        CrashLogStore.breadcrumb(
            "退场快照重拍 亮度\(luminance) 尺寸\(Int(captured.size.width))x\(Int(captured.size.height))")
        // 转场窗内旧快照已全幅展开：交叉淡到新快照
        // 再交棒，交换差异被淡化吞掉；无展开图（音频
        // 返回等）直接交棒，盖层用新快照与真页一致。
        if let root = window?.rootViewController
            as? DiscTransitionViewController,
           root.crossfadeSnapshotImage(
               captured, duration: crossfadeDuration) {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + crossfadeDuration) {
                completion()
            }
        } else {
            completion()
        }
    }

    /// 呈现/更新转场层。phase 相同不重建内容（进场覆盖层
    /// 自身时钟不被父视图重渲染重置）；phase 变化只换
    /// SwiftUI 内容，窗口与钉住几何不变。
    func show<Content: View>(
        phase: String,
        @ViewBuilder content: () -> Content
    ) {
        // 淡出在途不许复活窗口：交棒 beginDiscReveal 先
        // sync(exit-reveal 黑层) 再 fadeOut 40ms，紧接着
        // 状态 onChange 又 sync 一次，旧版 show 把
        // isFadingOut 清掉、alpha 拉回 1，黑窗盖住真页
        // reveal 全程，出场变成封面放大→黑屏→详情页
        // （用户 2026-12-15 录屏逐帧）。
        guard !isFadingOut else { return }
        // 淡出盖层在途又进场：盖层先撤，转场窗接管。
        mainWindowSnapshotCover?.removeFromSuperview()
        mainWindowSnapshotCover = nil
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first
        else { return }

        let root: DiscTransitionViewController
        if let window, window.windowScene === scene,
           let existing = window.rootViewController
               as? DiscTransitionViewController {
            root = existing
        } else {
            dismiss()
            if let key = scene.keyWindow {
                previousKeyWindow = key
            }
            let created = UIWindow(windowScene: scene)
            created.frame = scene.coordinateSpace.bounds
            // 压过详情原生 toolbar、播放层与状态栏层：
            // 黑屏段不露返回/收藏按钮，旋转藏在黑屏里。
            created.windowLevel = UIWindow.Level(
                rawValue: UIWindow.Level.alert.rawValue + 1)
            // 窗口本身不透明黑：黑屏段容器反向旋转时
            // 四角扫动，透明窗会露出底下白色主窗形成
            // 黑白两屏交叉旋转（用户 2026-12-15 录屏）。
            created.backgroundColor = .black
            created.isOpaque = true
            root = DiscTransitionViewController()
            created.rootViewController = root
            window = created
            phaseKey = nil
        }

        // 主窗口背景刷黑：转屏动画期间主窗口根视图旋转，
        // 转场窗黑底盖不住的四角露出主窗口默认白底，
        // 形成白底圆角矩形交叉旋转（用户 2026-12-15
        // 逐帧录屏 13.80–14.05s）。刷黑后露出也是黑，
        // 与黑屏段无缝；撤窗恢复原色。
        if savedWindowBackgrounds.isEmpty {
            for other in scene.windows where other !== window {
                savedWindowBackgrounds.append(
                    (other, other.backgroundColor))
                other.backgroundColor = .black
            }
        }
        // 出场黑屏/出碟段主窗整幅黑盖层（见
        // mainWindowBlackCovers 注释）：exit-reveal 段
        // 不盖，真页/快照交叉淡出需露出主窗真详情；
        // onChange 兜底 sync 到 exit-reveal 时也不许
        // 把已撤的盖层装回来。
        if phase.hasPrefix("exit-"), phase != "exit-reveal",
           mainWindowBlackCovers.isEmpty {
            for other in scene.windows where other !== window {
                let cover = UIView(frame: other.bounds)
                cover.backgroundColor = .black
                cover.isOpaque = true
                cover.isUserInteractionEnabled = false
                cover.autoresizingMask = [
                    .flexibleWidth, .flexibleHeight
                ]
                other.addSubview(cover)
                mainWindowBlackCovers.append(cover)
            }
        }
        isFadingOut = false
        window?.alpha = 1
        if phaseKey != phase {
            phaseKey = phase
            root.setContent(AnyView(content()))
        }
        // 成为 key window 才能由根 VC 隐藏状态栏；方向
        // 掩码仍由 AppDelegate 的 PlayerOrientation.mask
        // 决定，根 VC 全方向放行不阻主界面转屏。
        window?.makeKeyAndVisible()
        root.setNeedsStatusBarAppearanceUpdate()
        root.view.layoutIfNeeded()
    }

    /// 转屏动画是否已真正落定竖屏：coordinator 动画结束、
    /// 窗口几何竖屏、容器 transform 回到恒等，三者齐了
    /// 才算。出场黑屏段据此决定何时显碟机——只看界面
    /// 方向不够，interfaceOrientation 在转屏动画一开始
    /// 就翻成目标方向，碟机提前露出正赶上旋转中段，
    /// 慢放可见碟机/光碟 45 度角转竖屏（用户
    /// 2026-12-15 慢放录屏）。无窗口时视为已落定。
    var isRotationSettledPortrait: Bool {
        guard let root = window?.rootViewController
            as? DiscTransitionViewController else { return true }
        return root.isSettledPortrait
    }

    /// 转屏动画是否结束（不论方向）：进场黑屏等横屏
    /// 落定用。
    var isRotationSettled: Bool {
        guard let root = window?.rootViewController
            as? DiscTransitionViewController else { return true }
        return root.isSettled
    }

    /// 出场终帧交叉淡出：快照是入场前捕获的（继续播放
    /// 进度等文字已过期），硬撤窗与真详情瞬时交换会
    /// 闪一下；整窗 0.18 秒淡出盖在真详情上交叉，
    /// 过期文字与布局差都被淡出吞掉。
    func fadeOutAndDismiss(duration: TimeInterval = 0.18,
                           completion: (() -> Void)? = nil) {
        guard let window, !isFadingOut else {
            isDismissHeld = false
            dismiss()
            completion?()
            return
        }
        isDismissHeld = false
        isFadingOut = true
        UIView.animate(withDuration: duration, animations: {
            window.alpha = 0
        }, completion: { [weak self] _ in
            guard let self, self.isFadingOut else { return }
            self.isFadingOut = false
            self.dismiss()
            completion?()
        })
    }

    /// 等真页帧真正提交后再淡出。旧版收尾只等一轮
    /// runloop（DispatchQueue.main.async）就起 CA 淡出：
    /// 没播放过的剧播放层卸载轻、真页一帧内落定，不闪；
    /// 播放过的退出要卸载播放器/引擎/弹幕并落盘历史
    /// 进度，主线程堵住时 CA 淡出照常在合成器跑，
    /// 半透快照下露的是还没渲染的真页黑垫，整页淡黑
    /// 约 0.1 秒再回来（用户 2026-12-19 录屏 7.60–
    /// 7.70s 淡黑、7.73s 真页回来）。改等 display
    /// link 数满帧：主线程堵多久 tick 就停多久，快照
    /// 不透明盖满等真页，不露黑。0.6 秒兜底防 tick
    /// 异常时快照窗卡死盖住详情。
    private var fadeWaitLink: DiscRevealDisplayLink?
    private var fadeWaitGeneration = 0
    /// 交棒到主窗的快照盖层（见下）。
    private var mainWindowSnapshotCover: UIImageView?

    func fadeOutAndDismissAfterRenderedFrames(
        frames: Int = 4,
        duration: TimeInterval = 0.12,
        onFadeStart: (() -> Void)? = nil,
        completion: (() -> Void)? = nil
    ) {
        // iPad 真页面积大、雾效/玻璃重组装慢，等帧下限
        // 抬到 30 帧再淡盖层，防真页未提交完交叉淡出
        // 露暗帧（用户 2026-12-21 iPad 淡黑闪）。
        // 手机同样抬到 10 帧：4 帧时真页玻璃/雾效
        // 未提交完就淡盖层，偶发淡黑闪（光碟闪修复）。
        let frames = UIDevice.current.userInterfaceIdiom == .pad
            ? max(frames, 30) : max(frames, 10)
        fadeWaitGeneration += 1
        let generation = fadeWaitGeneration
        // 快照路径先把快照交棒到主窗再撤转场窗：
        // 主窗被不透明转场窗盖住期间真页帧不提交到
        // 合成器（layoutIfNeeded 只落布局），等多少帧
        // 淡出露的都是主窗最后提交的黑帧，整页淡黑
        // 0.12 秒、撤窗瞬间真页才回来（用户
        // 2026-12-20 录屏 8.70–8.80s 亮度 83→1.5、
        // 8.83s 回 83）。同图盖层移到主窗顶层后撤
        // 转场窗，画面零变化，真页在盖层下正常渲染
        // 提交，再淡盖层交叉。
        var cover: UIImageView?
        // 不再要求 snapshotRevealActive：音频返回常无
        // reveal（快照在但未展开）或转场窗已被 onChange
        // 先撤，旧条件直接落回整窗 alpha 淡出露黑垫，
        // 是交棒未覆盖路径（2026-12-20 真机仍淡黑）。
        // 有快照就交棒，scene 无转场窗时取前台 scene。
        let coverScene = window?.windowScene
            ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: {
                    $0.activationState == .foregroundActive
                })
        if let image = detailSnapshot,
           let scene = coverScene,
           let main = scene.windows.first(where: {
               $0 !== window && $0.windowLevel == .normal
               && !$0.isHidden
           }) {
            let iv = UIImageView(image: image)
            iv.contentMode = .scaleToFill
            iv.clipsToBounds = true
            iv.backgroundColor = .black
            iv.isOpaque = true
            iv.isUserInteractionEnabled = false
            iv.frame = main.bounds
            iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            iv.layer.zPosition = 9999
            main.addSubview(iv)
            main.bringSubviewToFront(iv)
            CrashLogStore.breadcrumb(
                "快照盖层交棒 reveal活跃\(snapshotRevealActive) 亮度\(Self.meanLuminance(image))")
            mainWindowSnapshotCover?.removeFromSuperview()
            mainWindowSnapshotCover = iv
            cover = iv
            isDismissHeld = false
            isFadingOut = false
            dismiss()
            // 主窗黑底在淡出前恢复：盖层不透明盖满，
            // 恢复不露白；旧版拖到淡出完成回调，淡出
            // 期间真页半透层（玻璃/羽化）透的是主窗
            // 黑底，真页比快照暗（亮度 82→53）。
            restoreMainWindowBackgrounds()
        }
        if cover == nil {
            CrashLogStore.breadcrumb(
                "快照盖层未交棒 reveal活跃\(snapshotRevealActive) 有快照\(detailSnapshot != nil) 有转场窗\(window != nil)")
        }
        var ticks = 0
        let link = DiscRevealDisplayLink()
        fadeWaitLink = link
        let finishFade = { [weak self] in
            guard let self else { return }
            // 淡出起步回调：状态栏恢复与盖层淡出同帧，
            // 系统淡入与交叉淡出重叠，不在动画后单独闪。
            onFadeStart?()
            if let cover {
                UIView.animate(withDuration: duration,
                               animations: { cover.alpha = 0 },
                               completion: { [weak self] _ in
                    cover.removeFromSuperview()
                    if self?.mainWindowSnapshotCover === cover {
                        self?.mainWindowSnapshotCover = nil
                    }
                    self?.clearSnapshotReveal()
                    completion?()
                })
            } else {
                self.fadeOutAndDismiss(
                    duration: duration, completion: completion)
            }
        }
        link.start(duration: 1.0) { [weak self] _ in
            guard let self, generation == self.fadeWaitGeneration
            else { return false }
            ticks += 1
            // 每帧强制主窗布局落定，真页终帧几何提交
            // 到合成器后再淡出交叉。
            if let cover, let main = cover.superview {
                // SwiftUI 更新/播放层卸载可能往主窗插视图
                // 压过盖层，每帧把盖层顶回最上层。
                main.bringSubviewToFront(cover)
            }
            if let scene = (cover?.window ?? self.window)?
                .windowScene {
                for other in scene.windows
                where other !== self.window {
                    other.layoutIfNeeded()
                }
            }
            CATransaction.flush()
            guard ticks >= frames else { return true }
            self.fadeWaitLink = nil
            finishFade()
            return false
        }
        // 兜底不许抢先淡出：主线程被卸载/删缓存堵住
        // 超 0.6 秒时旧兜底在真页帧未提交就淡盖层，
        // 正是淡黑。帧数未满只重排检查，封顶约 3 秒
        // 才强制淡（防盖层卡死盖住详情）。
        func fallbackCheck(remaining: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                [weak self] in
                guard let self,
                      generation == self.fadeWaitGeneration,
                      self.fadeWaitLink != nil else { return }
                if ticks < frames, remaining > 0 {
                    fallbackCheck(remaining: remaining - 1)
                    return
                }
                CrashLogStore.breadcrumb(
                    "快照盖层兜底淡出 已等帧\(ticks)/\(frames)")
                self.fadeWaitLink?.stop()
                self.fadeWaitLink = nil
                finishFade()
            }
        }
        fallbackCheck(remaining: 4)
    }

    /// reveal 期间主窗口保持黑底：淡出撤窗时恢复原
    /// 背景色会露白屏（用户 2026-12-15），等出场
    /// 收尾再恢复。
    var keepMainWindowBlack = false

    func restoreMainWindowBackgrounds() {
        removeMainWindowBlackCovers()
        for (other, color) in savedWindowBackgrounds {
            other.backgroundColor = color
        }
        savedWindowBackgrounds = []
        keepMainWindowBlack = false
    }

    func dismiss() {
        // 淡出在途/收尾预备时状态 onChange 的撤窗
        // 请求让路，淡出完成回调再真撤。
        guard !isFadingOut, !isDismissHeld else { return }
        // 真撤窗即撤主窗黑盖层，防异常路径盖层残留
        // 挡住详情页（正常 reveal 路径已先撤）。
        removeMainWindowBlackCovers()
        guard let window else {
            if !keepMainWindowBlack { restoreMainWindowBackgrounds() }
            return
        }
        window.alpha = 1
        window.isHidden = true
        // 先藏转场窗再恢复主窗底色，防露白一帧
        // （用户 2026-12-16 出场偶露白底）。
        if !keepMainWindowBlack {
            DispatchQueue.main.async { [weak self] in
                self?.restoreMainWindowBackgrounds()
            }
        }
        window.rootViewController = nil
        self.window = nil
        phaseKey = nil
        if let previousKeyWindow {
            previousKeyWindow.makeKey()
        } else if let scene = window.windowScene,
                  let main = scene.windows.first(where: {
                      $0 !== window && $0.windowLevel == .normal
                  }) {
            main.makeKey()
        }
        previousKeyWindow = nil
    }
}

/// reveal 兜底逐帧驱动：CADisplayLink 与 vsync 对齐
/// 并请求 80–120Hz（旧版 asyncAfter(1/120) 手动步进
/// 帧间隔不均）。onTick 返回 false 即停。只在主线程
/// start/stop（CADisplayLink 挂主 runloop），不标
/// @MainActor 以便 @State 默认值构造。
final class DiscRevealDisplayLink {
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var duration: TimeInterval = 0.26
    private var onTick: ((CGFloat) -> Bool)?

    func start(duration: TimeInterval,
               onTick: @escaping (CGFloat) -> Bool) {
        stop()
        self.duration = duration
        self.onTick = onTick
        startTime = CACurrentMediaTime()
        let link = CADisplayLink(target: self,
                                 selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        onTick = nil
    }

    @objc private func tick() {
        let t = min((CACurrentMediaTime() - startTime) / duration, 1)
        let eased = t < 0.5 ? 4 * t * t * t
            : 1 - pow(-2 * t + 2, 3) / 2
        if onTick?(CGFloat(eased)) != true || t >= 1 {
            stop()
        }
    }
}

private final class DiscTransitionViewController: UIViewController {
    /// 固定竖屏几何的容器：bounds 恒为竖屏尺寸，横屏时
    /// 反向旋转后正好铺满横屏，碟机顶边恒贴灵动岛一侧。
    private let container = UIView()
    /// 超尺寸黑幕：横转竖动画中窗口四角扫动，原尺寸
    /// 黑底盖不住，露出底下主界面一条白边（用户
    /// 2026-12-15）。黑幕边长取屏长边、居中溢出
    /// bounds，旋转全程盖满。
    private let backdrop = UIView()
    private var hosting: UIHostingController<AnyView>?
    private var isTransitioning = false

    /// 见控制器 isRotationSettledPortrait：动画在途、
    /// 几何未竖、容器仍带反向旋转角，任一成立都不算
    /// 落定，碟机不许在此期间露出。
    var isSettled: Bool { !isTransitioning }

    var isSettledPortrait: Bool {
        !isTransitioning
            && view.bounds.width <= view.bounds.height
            && abs(container.transform.b) < 0.001
            && abs(container.transform.c) < 0.001
    }

    override var prefersStatusBarHidden: Bool { true }
    // 不让 UIHostingController 子层接管状态栏：SwiftUI
    // hosting 默认偏好会盖掉根 VC 的隐藏，进场状态栏
    // 仍显示并随竖转横旋转（用户 2026-12-15 录屏）。
    override var childForStatusBarHidden: UIViewController? { nil }
    override var childForStatusBarStyle: UIViewController? { nil }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        .none
    }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .allButUpsideDown
    }
    override var shouldAutorotate: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.isOpaque = true
        view.clipsToBounds = false
        backdrop.backgroundColor = .black
        backdrop.isOpaque = true
        view.addSubview(backdrop)
        container.backgroundColor = .black
        container.isOpaque = true
        view.addSubview(container)
    }

    private var snapshotView: UIImageView?

    func showSnapshotReveal(image: UIImage,
                            duration: TimeInterval) {
        snapshotView?.removeFromSuperview()
        let pinned = pinnedSize(fallback: view.bounds.size)
        let w = pinned.width
        let h = pinned.height
        let unit = min(w, h)
        let disc = unit * 0.56
        let handOverY = h * 0.022 + unit * 0.025
            + unit * 0.17 + unit * 0.45
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleToFill
        iv.clipsToBounds = true
        iv.backgroundColor = .black
        iv.isOpaque = true
        iv.frame = CGRect(origin: .zero, size: pinned)
        iv.center = CGPoint(x: w * 0.5, y: h * 0.5)
        container.addSubview(iv)
        // 快照必须压 hosting 黑层之上且容器/根视图恒黑，
        // reveal 窗口外不许透出下层（白底排查 2026-12-19）。
        container.bringSubviewToFront(iv)
        snapshotView = iv
        let scale = disc / w
        let startTransform = CATransform3DConcat(
            CATransform3DMakeScale(scale, scale, 1),
            CATransform3DMakeTranslation(
                0, handOverY - h * 0.5, 0))
        iv.layer.transform = CATransform3DIdentity
        iv.layer.cornerRadius = 0
        let timing = CAMediaTimingFunction(
            controlPoints: 0.42, 0, 0.58, 1)
        let transformAnim = CABasicAnimation(
            keyPath: "transform")
        transformAnim.fromValue = NSValue(
            caTransform3D: startTransform)
        transformAnim.toValue = NSValue(
            caTransform3D: CATransform3DIdentity)
        transformAnim.duration = duration
        transformAnim.timingFunction = timing
        let radiusAnim = CABasicAnimation(
            keyPath: "cornerRadius")
        radiusAnim.fromValue = w * 0.5
        radiusAnim.toValue = 0
        radiusAnim.duration = duration
        radiusAnim.timingFunction = timing
        iv.layer.add(transformAnim, forKey: "revealT")
        iv.layer.add(radiusAnim, forKey: "revealR")
    }

    /// 退场重拍后旧快照全幅交叉淡到新快照：新图同
    /// frame 叠在旧图上 alpha 0→1，旧图垫底不露黑，
    /// 进度文字/选集钉位/雾效相位的交换差异被淡化
    /// 吞掉，不瞬时跳帧。返回 false = 无展开中的
    /// 快照图（音频返回/方向不一致弃快照等），调用方
    /// 直接交棒盖层，盖层用新快照与真页一致。
    func crossfadeSnapshotImage(
        _ image: UIImage,
        duration: TimeInterval
    ) -> Bool {
        guard let old = snapshotView,
              old.superview === container else { return false }
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleToFill
        iv.clipsToBounds = true
        iv.backgroundColor = .black
        iv.isOpaque = true
        iv.frame = old.frame
        iv.center = old.center
        iv.alpha = 0
        container.addSubview(iv)
        container.bringSubviewToFront(iv)
        snapshotView = iv
        UIView.animate(
            withDuration: duration,
            delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState]
        ) {
            iv.alpha = 1
        } completion: { [weak self] _ in
            // 淡完撤旧图；期间若又换了快照图（异常
            // 重入），只撤自己这张旧图不误伤新图。
            old.removeFromSuperview()
            if self?.snapshotView === old {
                self?.snapshotView = iv
            }
        }
        return true
    }

    func setContent(_ content: AnyView) {
        if let hosting {
            hosting.rootView = content
        } else {
            let hosting = UIHostingController(rootView: content)
            // 固定几何不吃安全区：转屏后安全区方向变化
            // 不许把碟机顶边推离灵动岛屏顶。
            hosting.safeAreaRegions = []
            hosting.view.backgroundColor = .black
            hosting.view.isOpaque = true
            addChild(hosting)
            container.addSubview(hosting.view)
            hosting.didMove(toParent: self)
            self.hosting = hosting
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 转屏动画期间几何由 coordinator 同步驱动，
        // layout 回调不许瞬时改 transform 打断钉住动画。
        guard !isTransitioning else { return }
        layoutPinned(size: view.bounds.size)
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        isTransitioning = true
        let target = pinnedTransform(for: size)
        // 与系统转屏同一动画块反向旋转容器：主界面在
        // 黑屏下旋转，转场层视觉上静止钉在竖屏顶部。
        coordinator.animate(alongsideTransition: { _ in
            self.container.center = CGPoint(
                x: size.width * 0.5, y: size.height * 0.5)
            self.container.transform = target
            // 黑幕同步按目标尺寸居中：转屏一开始根视图
            // bounds 就换成目标方向，黑幕 frame 还停在
            // 旧方向坐标里、中心偏离屏心，旋转中段一角
            // 盖不住，露出底下主界面（浅色主题近白底
            // 形成白色圆角矩形扫过，深色底近黑看不出，
            // 用户 2026-12-17 录屏 5.35–5.50s）。黑幕
            // 边长 1.5×长边 > 屏对角线，居中即任意
            // 旋转角全盖。
            let side = max(size.width, size.height) * 1.5
            self.backdrop.frame = CGRect(
                x: (size.width - side) * 0.5,
                y: (size.height - side) * 0.5,
                width: side, height: side)
        }, completion: { _ in
            self.isTransitioning = false
            self.layoutPinned(size: self.view.bounds.size)
        })
    }

    private func layoutPinned(size: CGSize) {
        let side = max(size.width, size.height) * 1.5
        backdrop.frame = CGRect(
            x: (size.width - side) * 0.5,
            y: (size.height - side) * 0.5,
            width: side, height: side)
        // 四边 margin 全 flexible：根视图 bounds 换方向
        // 的瞬间黑幕自动保持居中，不等 layout 回调
        // （转屏期间 layout 被 isTransitioning 挡住），
        // 防旋转中段中心偏移露角（见 viewWillTransition）。
        backdrop.autoresizingMask = [
            .flexibleLeftMargin, .flexibleRightMargin,
            .flexibleTopMargin, .flexibleBottomMargin
        ]
        let pinned = pinnedSize(fallback: size)
        container.bounds = CGRect(origin: .zero, size: pinned)
        container.center = CGPoint(
            x: size.width * 0.5, y: size.height * 0.5)
        container.transform = pinnedTransform(for: size)
        hosting?.view.frame = container.bounds
        hosting?.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    private func pinnedSize(fallback size: CGSize) -> CGSize {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            return size
        }
        let screen = view.window?.screen.bounds.size
            ?? UIScreen.main.bounds.size
        return CGSize(
            width: min(screen.width, screen.height),
            height: max(screen.width, screen.height))
    }

    /// 界面横屏时把竖屏容器反向转回：内容顶边恒指向
    /// 物理屏顶（灵动岛一侧），不随界面横转竖/竖转横。
    private func pinnedTransform(for size: CGSize) -> CGAffineTransform {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              size.width > size.height else { return .identity }
        let orientation = view.window?.windowScene?
            .effectiveGeometry.interfaceOrientation
            ?? view.window?.windowScene?.interfaceOrientation
        switch orientation {
        case .landscapeRight:
            return CGAffineTransform(rotationAngle: -.pi / 2)
        case .landscapeLeft:
            return CGAffineTransform(rotationAngle: .pi / 2)
        default:
            // 转屏刚发起、scene 方向未落定时按设备方向判：
            // 设备 landscapeLeft 对应界面 landscapeRight。
            switch UIDevice.current.orientation {
            case .landscapeLeft:
                return CGAffineTransform(rotationAngle: -.pi / 2)
            case .landscapeRight:
                return CGAffineTransform(rotationAngle: .pi / 2)
            default:
                return CGAffineTransform(rotationAngle: -.pi / 2)
            }
        }
    }
}
#endif
