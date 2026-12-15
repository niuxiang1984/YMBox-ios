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

    private init() {}

    /// 呈现/更新转场层。phase 相同不重建内容（进场覆盖层
    /// 自身时钟不被父视图重渲染重置）；phase 变化只换
    /// SwiftUI 内容，窗口与钉住几何不变。
    func show<Content: View>(
        phase: String,
        @ViewBuilder content: () -> Content
    ) {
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
            created.backgroundColor = .clear
            created.isOpaque = false
            root = DiscTransitionViewController()
            created.rootViewController = root
            window = created
            phaseKey = nil
        }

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

    func dismiss() {
        guard let window else { return }
        window.isHidden = true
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

private final class DiscTransitionViewController: UIViewController {
    /// 固定竖屏几何的容器：bounds 恒为竖屏尺寸，横屏时
    /// 反向旋转后正好铺满横屏，碟机顶边恒贴灵动岛一侧。
    private let container = UIView()
    private var hosting: UIHostingController<AnyView>?
    private var isTransitioning = false

    override var prefersStatusBarHidden: Bool { true }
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
        view.backgroundColor = .clear
        view.isOpaque = false
        container.backgroundColor = .clear
        container.isOpaque = false
        view.addSubview(container)
    }

    func setContent(_ content: AnyView) {
        if let hosting {
            hosting.rootView = content
        } else {
            let hosting = UIHostingController(rootView: content)
            // 固定几何不吃安全区：转屏后安全区方向变化
            // 不许把碟机顶边推离灵动岛屏顶。
            hosting.safeAreaRegions = []
            hosting.view.backgroundColor = .clear
            hosting.view.isOpaque = false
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
        }, completion: { _ in
            self.isTransitioning = false
            self.layoutPinned(size: self.view.bounds.size)
        })
    }

    private func layoutPinned(size: CGSize) {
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
