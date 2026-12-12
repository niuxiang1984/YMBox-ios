import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 方向锁参数（首页 Hero 与详情页横向行同源，用户 2026-12-12
/// 真机感受对齐 Rex）：起手位移达判定距离即按角度定方向，
/// 横向分量 >= 纵向分量（倾斜 <= 约 45°）锁横滑，纵向分量
/// 更大（倾斜 > 约 45°）锁纵滑；一次手势内不翻转，松手解除。
/// 调手感只改这里，首页与详情页一起变。
enum DirectionLockTuning {
    /// 定方向的起手位移（pt）：够小不拖沓，又避开起手抖动。
    static let decisionDistance: CGFloat = 8

    /// 是否判定为横滑：横向分量 >= 纵向分量（倾斜 <= 约 45°）。
    static func isHorizontal(dx: CGFloat, dy: CGFloat) -> Bool {
        abs(dx) >= abs(dy)
    }
}

#if os(iOS)
/// 详情页横向行方向锁探针：零命中 background 挂在横向
/// ScrollView 的内容上，沿父链找到本行横向 UIScrollView 与
/// 外层纵向 UIScrollView（整页/弹窗列表），把 pan 挂到横向
/// 滚动视图上与两个滚动手势并行识别。系统嵌套 ScrollView
/// 斜滑时双向同时滚（页面上下漂），故起手 8pt 按 45° 定
/// 方向后停掉另一轴的 pan 并还原判定前漂移的几 pt：
/// 锁横滑停纵滚、锁纵滑停本行横滚。左边缘右滑优先系统
/// 返回手势：起手在屏幕左缘且向右时只停本行横滚，不碰
/// 纵滚与边缘返回。cancelsTouchesInView=false 不影响点按/
/// 长按。结束/取消/失败/拆除每条路径都恢复被停的 pan，
/// 不留滑不动的死状态。
private struct HorizontalDirectionLockProbe: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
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

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var horizontalScrollView: UIScrollView?
        private weak var verticalScrollView: UIScrollView?
        private var pan: UIPanGestureRecognizer?
        private enum DirectionLock { case undecided, horizontal, vertical }
        private var directionLock: DirectionLock = .undecided
        /// 手势开始时两轴滚动位置，锁定时还原判定前漂移。
        private var startHorizontalOffset: CGPoint = .zero
        private var startVerticalOffset: CGPoint = .zero
        /// 起手是否在屏幕左缘（系统滑动返回区域）。
        private var startAtLeftEdge = false
        /// 左缘宽度（pt）：系统边缘返回手势的触发带约在此内。
        private static let leftEdgeWidth: CGFloat = 24
        /// 被本探针停掉 pan 的滚动视图，结束必恢复。
        private weak var disabledScrollView: UIScrollView?

        func attach(from probe: UIView) {
            guard pan == nil else { return }
            // 父链上第一个 UIScrollView 是本行横向滚动，
            // 第二个是外层纵向滚动（整页或弹窗列表）。
            var found: [UIScrollView] = []
            var node: UIView? = probe.superview
            while let current = node, found.count < 2 {
                if let scroll = current as? UIScrollView {
                    found.append(scroll)
                }
                node = current.superview
            }
            guard let horizontal = found.first else { return }
            horizontalScrollView = horizontal
            verticalScrollView = found.count > 1 ? found[1] : nil
            horizontal.isDirectionalLockEnabled = true
            verticalScrollView?.isDirectionalLockEnabled = true
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.delegate = self
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            horizontal.addGestureRecognizer(recognizer)
            pan = recognizer
        }

        func detach() {
            restoreDisabledPan()
            if let pan { horizontalScrollView?.removeGestureRecognizer(pan) }
            pan = nil
        }

        /// 恢复被停掉的 pan。每条结束路径都走这里。
        private func restoreDisabledPan() {
            disabledScrollView?.panGestureRecognizer.isEnabled = true
            disabledScrollView = nil
        }

        private func disablePan(of scrollView: UIScrollView?, restoring offset: CGPoint) {
            guard let scrollView else { return }
            scrollView.panGestureRecognizer.isEnabled = false
            disabledScrollView = scrollView
            scrollView.setContentOffset(offset, animated: false)
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let horizontalScrollView else { return }
            let translation = recognizer.translation(in: horizontalScrollView)
            switch recognizer.state {
            case .began:
                directionLock = .undecided
                startHorizontalOffset = horizontalScrollView.contentOffset
                startVerticalOffset = verticalScrollView?.contentOffset ?? .zero
                startAtLeftEdge = recognizer.location(in: nil).x <= Self.leftEdgeWidth
            case .changed:
                guard directionLock == .undecided else { return }
                guard hypot(translation.x, translation.y) >= DirectionLockTuning.decisionDistance else { return }
                if startAtLeftEdge && translation.x > 0 {
                    // 左边缘右滑让给系统返回：只停本行横滚，
                    // 不碰纵滚，边缘手势照常触发。
                    directionLock = .vertical
                    disablePan(of: horizontalScrollView, restoring: startHorizontalOffset)
                } else if DirectionLockTuning.isHorizontal(dx: translation.x, dy: translation.y) {
                    directionLock = .horizontal
                    disablePan(of: verticalScrollView, restoring: startVerticalOffset)
                } else {
                    directionLock = .vertical
                    disablePan(of: horizontalScrollView, restoring: startHorizontalOffset)
                }
            case .ended, .cancelled, .failed:
                restoreDisabledPan()
                directionLock = .undecided
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
#endif

extension View {
    /// 给嵌套在纵向滚动里的横向行加方向锁：挂在横向
    /// ScrollView 的内容（HStack/LazyHStack）上。macOS 无
    /// UIKit 嵌套滚动串扰，原样返回。
    @ViewBuilder
    func horizontalDirectionLock() -> some View {
        #if os(iOS)
        background {
            HorizontalDirectionLockProbe()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        #else
        self
        #endif
    }
}
