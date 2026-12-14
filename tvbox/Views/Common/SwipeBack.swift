import SwiftUI
#if os(iOS)
import UIKit

/// iOS 原生右滑返回恢复（用户 2026-12-12：只能按返回键）。
///
/// 失效根因：各页自绘顶栏并 `.toolbar(.hidden, for: .navigationBar)`
/// 隐藏系统导航栏，UIKit 随之禁用
/// `UINavigationController.interactivePopGestureRecognizer`，
/// push 页（详情/分类列表/设置子页/搜索资源列表）只剩自绘返回钮。
///
/// 修法：探针 VC 挂进每个 NavigationStack 根内容，找到所属
/// UINavigationController 后重新启用边缘右滑手势并接管 delegate：
/// 栈深 >1 且无转场进行中才允许开始，根页不触发。
/// delegate 用关联对象挂导航控制器保活。
private final class SwipeBackGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var navigationController: UINavigationController?

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // 播放层是详情页同窗口 overlay，仍在导航栈内：调出
        // 控制栏后右滑会被 iOS 26 全屏 pop 接走串到别的页，
        // 且方向会话未恢复导致整页锁横屏。播放/解析/音频
        // 会话进行中一律禁 pop，退出只走播放器返回钮。
        let playbackActive = MainActor.assumeIsolated {
            PlayerOrientation.isPlaybackSessionActive
        }
        guard !playbackActive, let nav = navigationController else { return false }
        return nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
    }
}

private var swipeBackDelegateKey: UInt8 = 0

private struct SwipeBackProbe: UIViewControllerRepresentable {
    final class ProbeViewController: UIViewController {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableSwipeBack()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enableSwipeBack()
        }

        private func enableSwipeBack() {
            // 沿父链找所属导航控制器（探针在栈根内容内）。
            var node: UIViewController? = self
            while let current = node, !(current is UINavigationController) {
                node = current.parent
            }
            guard let nav = node as? UINavigationController,
                  let gesture = nav.interactivePopGestureRecognizer else { return }
            gesture.isEnabled = true
            // 每栈一个 delegate，用关联对象挂在导航控制器上保活
            // （五 tab 各有 NavigationStack，不能共用单例串栈）。
            let delegate: SwipeBackGestureDelegate
            if let existing = objc_getAssociatedObject(nav, &swipeBackDelegateKey)
                as? SwipeBackGestureDelegate {
                delegate = existing
            } else {
                delegate = SwipeBackGestureDelegate()
                objc_setAssociatedObject(nav, &swipeBackDelegateKey, delegate,
                                         .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            delegate.navigationController = nav
            gesture.delegate = delegate
            // iOS 26 原生全屏侧滑返回（interactiveContentPopGestureRecognizer）：
            // 不限左边缘，任意位置右滑跟手 pop，与系统 App 一致；
            // 同一 delegate 把关（栈深 >1 且无转场）。低版本只有边缘手势。
            if #available(iOS 26.0, *) {
                if let contentGesture = nav.interactiveContentPopGestureRecognizer {
                    contentGesture.isEnabled = true
                    contentGesture.delegate = delegate
                }
            }
        }
    }

    func makeUIViewController(context: Context) -> ProbeViewController {
        let vc = ProbeViewController()
        vc.view.isUserInteractionEnabled = false
        vc.view.backgroundColor = .clear
        return vc
    }

    func updateUIViewController(_ uiViewController: ProbeViewController, context: Context) {
        // push/pop 后系统可能重置手势状态，每次更新都重新启用。
        uiViewController.viewDidAppear(false)
    }
}

extension View {
    /// 挂在 NavigationStack 根内容上，恢复该栈全站右滑返回。
    func enableSwipeBack() -> some View {
        background(SwipeBackProbe().frame(width: 0, height: 0))
    }
}

/// 全屏 cover 页左边缘右滑关闭（搜索全屏页用；
/// 播放器内不启用，避免与播放手势冲突）。
/// 必须挂在 cover 内导航栈的根页上，不能挂 cover 根视图：
/// 挂根上时手势识别器在整栈视图的祖先链上，push 出的详情页
/// 右滑会同时触发 interactivePop 与本手势的 dismiss，整层
/// cover 被关掉、直接落回呈现方（搜索→详情右滑回首页，
/// 2026-12-13 报告）。挂根页时详情页触摸不经过根页视图，
/// 右滑只 pop 回根页。
private struct EdgeSwipeToDismissModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let enabled: Bool
    var action: (() -> Void)? = nil

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onEnded { value in
                    let dx = value.translation.width
                    let dy = abs(value.translation.height)
                    // 只认左边缘起手的横向右滑，不抢纵向滚动/横滑货架。
                    if value.startLocation.x < 28, dx > 70, dy < dx * 0.6 {
                        if let action { action() } else { dismiss() }
                    }
                },
            including: enabled ? .all : .none
        )
    }
}

extension View {
    func edgeSwipeToDismiss(enabled: Bool = true, action: (() -> Void)? = nil) -> some View {
        modifier(EdgeSwipeToDismissModifier(enabled: enabled, action: action))
    }
}
#else
extension View {
    func enableSwipeBack() -> some View { self }
    func edgeSwipeToDismiss(enabled: Bool = true, action: (() -> Void)? = nil) -> some View { self }
}
#endif
