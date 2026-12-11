import SwiftUI

/// 通用空状态组件（对齐 Android 空状态规格）。
/// 在收藏、历史等页面复用：种子色图标圆、标题、副文案，可选种子色按钮。
struct EmptyStateView: View {
    /// SF Symbol 图标名。
    let icon: String
    /// 主标题。
    let title: String
    /// 可选说明文字，为空时不渲染副文案区域。
    var message: String? = nil
    /// 可选按钮文案；与 `action` 同时提供时才渲染按钮。
    var actionTitle: String? = nil
    /// 可选按钮动作。
    var action: (() -> Void)? = nil

    // 绑定种子色键，使种子色变化时即时重绘（AppTheme.primary 本身非响应式）。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex

    var body: some View {
        // 显式读取种子色键，保证种子色变化时本视图重绘。
        let _ = seedColorHex
        return VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(AppTheme.primary.opacity(0.12))
                    .frame(width: 104, height: 104)
                    .overlay(
                        Circle().strokeBorder(AppTheme.primary.opacity(0.28), lineWidth: 1)
                    )

                Image(systemName: icon)
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(AppTheme.accentGradient)
            }
            .padding(.bottom, 4)

            // 标题强调当前页面状态，例如“暂无收藏”“暂无播放记录”。
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            // 副文案用于提供下一步引导，不参与核心逻辑判断。
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .frame(minHeight: 44)
                        .background(AppTheme.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
