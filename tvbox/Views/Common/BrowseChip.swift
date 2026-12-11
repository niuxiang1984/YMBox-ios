import SwiftUI

/// 浏览页统一的筛选胶囊（对齐 Android 筛选内联胶囊规格）：
/// 选中态种子色实底白字，未选中灰描边透明底。保持 44pt 触控高度。
struct BrowseChip: View {
    let title: String
    var icon: String? = nil
    var isSelected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // 绑定种子色键，使种子色变化时选中态即时重绘（AppTheme.primary 本身非响应式）。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex

    var body: some View {
        // 显式读取种子色键，保证种子色变化时本视图重绘。
        let _ = seedColorHex
        return HStack(spacing: 6) {
            if let icon { Image(systemName: icon) }
            Text(title).lineLimit(1)
        }
        .font(.subheadline.weight(isSelected ? .semibold : .regular))
        .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.8))
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(isSelected ? AppTheme.primary : Color.clear, in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isSelected ? Color.clear : Color.primary.opacity(0.28),
                lineWidth: 1
            )
        )
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isSelected)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
