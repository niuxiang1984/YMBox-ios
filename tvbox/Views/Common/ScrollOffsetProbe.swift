import SwiftUI
#if os(iOS)
import UIKit
#endif

extension GeometryProxy {
    /// 原生化前容器高口径（首页/详情共用）：当时导航栏/tab bar
    /// 均隐藏、自绘顶栏与 dock 悬浮，GeometryReader 只扣状态栏
    /// 与 Home 指示条；iOS 26 原生 toolbar/tab bar 各占一截
    /// 安全区，容器高被压短，按比例算的 Hero/海报头随之变矮、
    /// 羽化与以下内容整体上移（用户 2026-12-12 两次纠正）。
    /// 把超出设备安全区的部分加回，恢复原几何；低版本/无
    /// 原生栏时差值为 0 不变。
    var legacyContainerSize: CGSize {
        #if os(iOS)
        // 高度直接按窗口 bounds 减设备安全区算，不读本视图的
        // size/safeAreaInsets：push/pop 转场中原生 toolbar/tab bar
        // 显隐会让两者分步变化（size 已变、insets 未跟上或反之），
        // 相加口径在转场中途跳变，Hero 高按 0.58 重算产生缩放
        // 式跳动（用户 2026-12-12 真机：详情右滑回首页跳一下）。
        // 窗口 bounds 与设备安全区转场期恒定，算出的容器高与
        // 原口径稳态值相同（屏高 − 状态栏 − Home 指示条），
        // 羽化位置不变；旋转/分屏时窗口尺寸随之变化，照常更新。
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }),
           window.bounds.height > 0 {
            let insets = window.safeAreaInsets
            return CGSize(width: size.width,
                          height: window.bounds.height - insets.top - insets.bottom)
        }
        let extraTop = max(0, safeAreaInsets.top)
        let extraBottom = max(0, safeAreaInsets.bottom)
        return CGSize(width: size.width,
                      height: size.height + extraTop + extraBottom)
        #else
        return size
        #endif
    }
}

#if os(iOS)

/// 滚动偏移探针（首页/详情上滑变色驱动，用户真机 2026-12-12
/// 报告：浅色文字不白转黑、羽化纯白底上滑不出现）。
///
/// 旧实现用 PreferenceKey + GeometryReader 读内容 frame 偏移，
/// 真机上进度一直停在 0（底色停在海报取色、文字恒白），
/// 与 Hero 横滑 SwiftUI 手势被滚动取消同类：SwiftUI 层读数
/// 在 ScrollView 内不可靠。改 UIKit KVO 直读祖先 UIScrollView
/// 的 contentOffset（同 HeroSwipeProbe 已验证的挂载方式：
/// 零命中探针挂进滚动内容，沿父链找 UIScrollView）。
/// 对齐 YMBox Android：listState.firstVisibleItemScrollOffset
/// 直接驱动 heroBackdropProgress / 文字切换，读数必须跟手。
struct ScrollOffsetProbe: UIViewRepresentable {
    var onOffset: (CGFloat) -> Void
    var onDragging: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onOffset: onOffset) }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.onOffset = onOffset
        context.coordinator.onDragging = onDragging
        uiView.coordinator = context.coordinator
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }
        func attachIfNeeded() {
            guard window != nil else { return }
            coordinator?.attach(from: self)
        }
    }

    final class Coordinator: NSObject {
        var onOffset: (CGFloat) -> Void
    var onDragging: ((Bool) -> Void)? = nil
        private weak var scrollView: UIScrollView?
        private var observation: NSKeyValueObservation?
        private var lastDragging = false
        private var lastReported: CGFloat = .nan
        /// 转场期 adjustedContentInset 跳变吸收量（见 attach 内注释）。
        private var insetShift: CGFloat = 0
        private var lastInsetTop: CGFloat?
        private var lastContentOffsetY: CGFloat?

        init(onOffset: @escaping (CGFloat) -> Void) { self.onOffset = onOffset }

        func attach(from probe: UIView) {
            guard observation == nil else { return }
            var node: UIView? = probe.superview
            while let current = node, !(current is UIScrollView) {
                node = current.superview
            }
            guard let scroll = node as? UIScrollView else { return }
            scrollView = scroll
            // isDragging 不是 KVO 合规属性，observe 永不回调
            // （真机实证：下拉阈值震动与松手刷新全失效）。
            // 改挂滚动视图自带 pan 手势的 target-action 读状态：
            // began/changed=按住，ended/cancelled/failed=松手，
            // 松手回调在回弹前触发，此时下拉位移仍是松手值。
            scroll.panGestureRecognizer.addTarget(
                self, action: #selector(handlePan(_:)))
            observation = scroll.observe(\.contentOffset, options: [.initial, .new]) { [weak self] scrollView, _ in
                guard let self else { return }
                // push/pop 转场中原生栏显隐会改 adjustedContentInset.top，
                // contentOffset 本身没动，offset 却跳变一个栏高：
                // 首页 pullDistance=max(0,-offset) 随之虚增，海报
                // scaleEffect 放大成缩放式跳动（用户 2026-12-12 真机
                // 详情右滑回首页）。inset 变而 contentOffset 未动时
                // 把差值吸收进 insetShift，上报偏移保持连续；inset
                // 恢复时差值反向吸收，自动归零。真实滚动与 inset
                // 同帧变化极罕见，且只差一帧量测，不影响下拉判定。
                let insetTop = scrollView.adjustedContentInset.top
                if let lastInsetTop, let lastContentOffsetY,
                   insetTop != lastInsetTop,
                   abs(scrollView.contentOffset.y - lastContentOffsetY) < 1 {
                    self.insetShift += insetTop - lastInsetTop
                }
                self.lastInsetTop = insetTop
                self.lastContentOffsetY = scrollView.contentOffset.y
                // 停顶为 0：contentOffset 含安全区内缩，减掉 adjustedContentInset。
                let offset = scrollView.contentOffset.y + insetTop - self.insetShift
                // 量化到 1pt：逐像素回调会让整页逐帧重绘（Android 同样量化 1/32 档）。
                guard self.lastReported.isNaN || abs(offset - self.lastReported) >= 1
                        || (offset <= 0 && self.lastReported != 0) else { return }
                self.lastReported = offset
                DispatchQueue.main.async { self.onOffset(offset) }
            }
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            let dragging: Bool
            switch gesture.state {
            case .began, .changed:
                dragging = true
            case .ended, .cancelled, .failed:
                dragging = false
            default:
                return
            }
            guard lastDragging != dragging else { return }
            lastDragging = dragging
            DispatchQueue.main.async { [weak self] in
                self?.onDragging?(dragging)
            }
        }

        func detach() {
            observation?.invalidate()
            observation = nil
            insetShift = 0
            lastInsetTop = nil
            lastContentOffsetY = nil
            lastReported = .nan
            scrollView?.panGestureRecognizer.removeTarget(
                self, action: #selector(handlePan(_:)))
            scrollView = nil
        }
    }
}
#endif

extension View {
    /// 挂在 ScrollView 内容上（background），跟手上报上滑偏移。
    /// macOS 无 UIKit 滚动视图，保留调用方原 PreferenceKey 读数。
    @ViewBuilder
    func trackScrollOffset(_ onOffset: @escaping (CGFloat) -> Void,
                           onDragging: ((Bool) -> Void)? = nil) -> some View {
        #if os(iOS)
        background {
            ScrollOffsetProbe(onOffset: onOffset, onDragging: onDragging)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        #else
        self
        #endif
    }

    /// 设置页滚动驱动 dock 收缩（用户 2026-12-17：iPad 设置
    /// dock 不随滑动收起、最后一行点不到）。挂在设置各页
    /// ScrollView 内容上：下滑过 24pt 记 scrolledPast（低版本
    /// 自绘 dock 据此缩成左下圆钮、iOS 26 iPad 系统栏据此
    /// 隐藏，见 settingsDockAutoHide），回近顶部自动放开。
    /// 阈值取小：iPad 设置内容常只比一屏高一点，首页 240
    /// 的阈值根本滚不到。页面消失（pop/切 tab）复位，避免
    /// 子页滚到底返回后根页 dock 还缩着。
    func settingsDockScroll() -> some View {
        trackScrollOffset { offset in
            DockVisibilityStore.shared.setSettingsScrolledPast(offset > 24)
        }
        .onDisappear {
            DockVisibilityStore.shared.setSettingsScrolledPast(false)
        }
    }

    /// iOS 26 iPad：系统 tabBarMinimizeBehavior 只支持
    /// iPhone，iPad 上 dock 不会随滑动收缩（用户 2026-12-17
    /// 实测）。设置页下滑过阈值直接隐藏系统栏、回顶恢复，
    /// 效果同收缩放开；最后一行另有内容底部留白兜底
    /// （DockLayout.settingsContentBottomPadding），不滚也
    /// 能滚出来点。iPhone 走系统收缩不干预；低版本自绘
    /// dock 走 ContentView 的圆钮收缩，这里不碰系统栏
    /// 显隐，免把已隐藏的系统 tabBar 误放出来。
    func settingsDockAutoHide() -> some View {
        modifier(SettingsDockAutoHideModifier())
    }
}

private struct SettingsDockAutoHideModifier: ViewModifier {
    @ObservedObject private var store = DockVisibilityStore.shared

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *),
           UIDevice.current.userInterfaceIdiom == .pad {
            content.toolbar(store.settingsScrolledPast ? .hidden : .visible,
                            for: .tabBar)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
