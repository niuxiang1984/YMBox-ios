import SwiftUI

/// 通用跟手胶囊分段（记录/配置/首次配置三处共用，
/// 2026-12-25 用户定版 B 方案）：独立胶囊无长轨道，
/// 未选白底黑字、选中主题色白字，等宽间距 4。
/// iOS 走 UIKit：拖动只改胶囊 layer 位置与文字 mask，
/// 零 SwiftUI 状态失效（旧配置页 GestureState 每帧
/// 整页 body 重算 + 跨段切页销毁重建是卡顿主因）；
/// 松手才写 selection 切页（原生口径），spring 吸附，
/// 点按未选段滑过去不瞬移。macOS 点击切换回退。
struct CapsuleSegmentedItem: Equatable {
    var title: String
    var icon: String
    var iconSize: CGFloat = 15
    var fontSize: CGFloat = 14
}

struct CapsuleSegmentedControl: View {
    var items: [CapsuleSegmentedItem]
    @Binding var selection: Int
    var primary: Color
    var height: CGFloat = 40
    var spacing: CGFloat = 4
    var accessibilityName: String = "分段"

    var body: some View {
        #if os(iOS)
        CapsuleSegmentedUIKit(
            items: items, selection: selection,
            primary: UIColor(primary), height: height,
            spacing: spacing,
            accessibilityName: accessibilityName,
            onSelect: { selection = $0 })
            .frame(height: height)
        #else
        HStack(spacing: spacing) {
            ForEach(items.indices, id: \.self) { index in
                let selected = selection == index
                Button {
                    selection = index
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: items[index].icon)
                            .font(.system(
                                size: items[index].iconSize,
                                weight: .semibold))
                        Text(items[index].title)
                            .font(.system(
                                size: items[index].fontSize,
                                weight: .semibold))
                    }
                    .foregroundStyle(
                        selected ? Color.white : Color.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .background {
                        Capsule().fill(
                            selected ? primary : Color.white)
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(items[index].title)
                .accessibilityAddTraits(
                    selected ? [.isSelected] : [])
            }
        }
        #endif
    }
}

#if os(iOS)
import UIKit

private struct CapsuleSegmentedUIKit: UIViewRepresentable {
    var items: [CapsuleSegmentedItem]
    var selection: Int
    var primary: UIColor
    var height: CGFloat
    var spacing: CGFloat
    var accessibilityName: String
    var onSelect: (Int) -> Void

    func makeUIView(context: Context) -> CapsuleSegmentedUIView {
        let view = CapsuleSegmentedUIView()
        view.configure(
            items: items, selection: selection,
            primary: primary, spacing: spacing,
            accessibilityName: accessibilityName,
            onSelect: onSelect)
        return view
    }

    func updateUIView(
        _ view: CapsuleSegmentedUIView, context: Context
    ) {
        view.configure(
            items: items, selection: selection,
            primary: primary, spacing: spacing,
            accessibilityName: accessibilityName,
            onSelect: onSelect)
    }
}

private final class CapsuleSegmentedUIView: UIView,
    UIGestureRecognizerDelegate {
    private var items: [CapsuleSegmentedItem] = []
    private var spacing: CGFloat = 4
    private var onSelect: (Int) -> Void = { _ in }
    /// 胶囊当前停靠段（拖动/吸附目标）；外部 selection
    /// 变化与之不同且不在拖动时动画滑过去。
    private var displayedIndex = 0
    private var backgrounds: [UIView] = []
    private let pill = UIView()
    private var blackRow = UIView()
    private var whiteRow = UIView()
    private let whiteMask = CAShapeLayer()
    private var animator: UIViewPropertyAnimator?
    private var dragging = false
    private var dragStartPillX: CGFloat = 0
    private var lastHapticIndex = 0
    private let haptic = UISelectionFeedbackGenerator()

    override init(frame: CGRect) {
        super.init(frame: frame)
        pill.layer.masksToBounds = true
        addSubview(pill)
        addSubview(blackRow)
        whiteRow.layer.mask = whiteMask
        addSubview(whiteRow)
        let pan = UIPanGestureRecognizer(
            target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(
            target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(
        items: [CapsuleSegmentedItem], selection: Int,
        primary: UIColor, spacing: CGFloat,
        accessibilityName: String,
        onSelect: @escaping (Int) -> Void
    ) {
        self.onSelect = onSelect
        self.spacing = spacing
        accessibilityLabel = accessibilityName
        pill.backgroundColor = primary
        if items != self.items {
            self.items = items
            rebuild()
            displayedIndex = clamped(selection)
            setNeedsLayout()
        }
        let target = clamped(selection)
        accessibilityValue = items.indices.contains(target)
            ? items[target].title : nil
        if target != displayedIndex, !dragging {
            displayedIndex = target
            animatePill(to: target)
        }
    }

    private func clamped(_ index: Int) -> Int {
        min(max(index, 0), max(items.count - 1, 0))
    }

    private func rebuild() {
        backgrounds.forEach { $0.removeFromSuperview() }
        backgrounds = items.map { _ in
            let view = UIView()
            view.backgroundColor = .white
            view.layer.masksToBounds = true
            insertSubview(view, belowSubview: pill)
            return view
        }
        blackRow.removeFromSuperview()
        whiteRow.removeFromSuperview()
        blackRow = makeLabelRow(color: .black)
        addSubview(blackRow)
        whiteRow = makeLabelRow(color: .white)
        whiteRow.layer.mask = whiteMask
        addSubview(whiteRow)
    }

    private func makeLabelRow(color: UIColor) -> UIView {
        let row = UIView()
        row.isUserInteractionEnabled = false
        for item in items {
            let stack = UIStackView()
            stack.axis = .horizontal
            stack.spacing = 6
            stack.alignment = .center
            let config = UIImage.SymbolConfiguration(
                pointSize: item.iconSize, weight: .semibold)
            let icon = UIImageView(
                image: UIImage(
                    systemName: item.icon,
                    withConfiguration: config))
            icon.tintColor = color
            let label = UILabel()
            label.text = item.title
            label.font = .systemFont(
                ofSize: item.fontSize, weight: .semibold)
            label.textColor = color
            stack.addArrangedSubview(icon)
            stack.addArrangedSubview(label)
            stack.tag = row.subviews.count
            row.addSubview(stack)
        }
        return row
    }

    private var segmentWidth: CGFloat {
        guard !items.isEmpty else { return 0 }
        let total = spacing * CGFloat(items.count - 1)
        return max(0, (bounds.width - total)
            / CGFloat(items.count))
    }

    private func segmentX(_ index: Int) -> CGFloat {
        CGFloat(index) * (segmentWidth + spacing)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = segmentWidth
        let radius = bounds.height / 2
        for (index, background) in backgrounds.enumerated() {
            background.frame = CGRect(
                x: segmentX(index), y: 0,
                width: width, height: bounds.height)
            background.layer.cornerRadius = radius
        }
        pill.layer.cornerRadius = radius
        if !dragging, animator?.isRunning != true {
            pill.frame = CGRect(
                x: segmentX(displayedIndex), y: 0,
                width: width, height: bounds.height)
        } else {
            pill.frame.size = CGSize(
                width: width, height: bounds.height)
        }
        for row in [blackRow, whiteRow] {
            row.frame = bounds
            for stack in row.subviews {
                let index = stack.tag
                let size = stack.systemLayoutSizeFitting(
                    UIView.layoutFittingCompressedSize)
                stack.frame = CGRect(
                    x: segmentX(index)
                        + (width - size.width) / 2,
                    y: (bounds.height - size.height) / 2,
                    width: size.width, height: size.height)
            }
        }
        syncMask()
    }

    /// 白字层 mask 与胶囊同框：文字黑白随胶囊边缘
    /// 连续切换（同旧配置页 mask 口径，改图层同步）。
    private func syncMask() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        whiteMask.path = UIBezierPath(
            roundedRect: pill.frame,
            cornerRadius: bounds.height / 2).cgPath
        CATransaction.commit()
    }

    private func setPillX(_ x: CGFloat) {
        let maxX = max(0, bounds.width - segmentWidth)
        pill.frame.origin.x = min(max(x, 0), maxX)
        syncMask()
    }

    private func animatePill(to index: Int) {
        animator?.stopAnimation(true)
        let targetX = segmentX(index)
        let animator = UIViewPropertyAnimator(
            duration: 0.38, dampingRatio: 0.82) {
            self.pill.frame.origin.x = targetX
        }
        // mask 跟随胶囊帧逐帧同步（动画中 layer
        // presentation 位置经 displayLink 对齐）。
        let link = CADisplayLink(
            target: self, selector: #selector(syncMaskTick))
        link.add(to: .main, forMode: .common)
        animator.addCompletion { _ in
            link.invalidate()
            self.syncMask()
        }
        self.animator = animator
        animator.startAnimation()
    }

    @objc private func syncMaskTick() {
        guard let presentation = pill.layer.presentation()
        else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        whiteMask.path = UIBezierPath(
            roundedRect: presentation.frame,
            cornerRadius: bounds.height / 2).cgPath
        CATransaction.commit()
    }

    private func nearestIndex(pillX: CGFloat) -> Int {
        guard segmentWidth > 0 else { return displayedIndex }
        let raw = Int(((pillX + segmentWidth / 2)
            / (segmentWidth + spacing)).rounded(.down))
        return clamped(raw)
    }

    private func index(atX x: CGFloat) -> Int {
        guard bounds.width > 0, !items.isEmpty else { return 0 }
        let raw = Int(x / (bounds.width
            / CGFloat(items.count)))
        return clamped(raw)
    }

    // 方向锁：横向占优才接管，纵向 fail 给滚动。
    override func gestureRecognizerShouldBegin(
        _ gestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let pan = gestureRecognizer
            as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: self)
        return abs(velocity.x) > abs(velocity.y)
    }

    @objc private func handlePan(
        _ pan: UIPanGestureRecognizer
    ) {
        switch pan.state {
        case .began:
            animator?.stopAnimation(true)
            if let presentation = pill.layer.presentation() {
                pill.frame = presentation.frame
            }
            dragging = true
            // 保留抓取偏移：胶囊从当前位置随位移走，
            // 不瞬移到手指下。
            dragStartPillX = pill.frame.origin.x
            lastHapticIndex = nearestIndex(
                pillX: pill.frame.origin.x)
            haptic.prepare()
        case .changed:
            setPillX(dragStartPillX
                + pan.translation(in: self).x)
            let index = nearestIndex(
                pillX: pill.frame.origin.x)
            if index != lastHapticIndex {
                lastHapticIndex = index
                haptic.selectionChanged()
            }
        case .ended, .cancelled, .failed:
            dragging = false
            let velocity = pan.velocity(in: self).x
            var target = nearestIndex(
                pillX: pill.frame.origin.x)
            // 甩动按速度方向进一段（原生分段手感）。
            if pan.state == .ended, abs(velocity) > 600 {
                target = clamped(
                    target + (velocity > 0 ? 1 : -1))
            }
            displayedIndex = target
            animatePill(to: target)
            // 松手才写 selection 切页。
            onSelect(target)
        default:
            break
        }
    }

    @objc private func handleTap(
        _ tap: UITapGestureRecognizer
    ) {
        let target = index(atX: tap.location(in: self).x)
        guard target != displayedIndex else { return }
        displayedIndex = target
        haptic.selectionChanged()
        animatePill(to: target)
        onSelect(target)
    }

    override func accessibilityIncrement() {
        let target = clamped(displayedIndex + 1)
        guard target != displayedIndex else { return }
        displayedIndex = target
        animatePill(to: target)
        onSelect(target)
    }

    override func accessibilityDecrement() {
        let target = clamped(displayedIndex - 1)
        guard target != displayedIndex else { return }
        displayedIndex = target
        animatePill(to: target)
        onSelect(target)
    }
}
#endif
