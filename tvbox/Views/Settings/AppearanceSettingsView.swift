import SwiftUI

/// 外观设置：显示模式（跟随系统/浅色/深色）、种子色选择
/// （预设色板 + 任意选色 + 亮度，对齐 YMBox HSV 选色口径）。
///
/// 种子色写入 `@AppStorage("ym_seed_color_hex")`；首页等页面绑定同一键
/// 触发重绘，`AppTheme.primary` 读同一键取色，选色实时全 App 生效。
struct AppearanceSettingsView: View {
    // 注意：本文件会被 AppAppearanceTests 与 AppAppearance/AppAppearanceModifier
    // 单独编译为探针 App（不含 Extensions.swift），因此键名与默认色用字面量、
    // 取色用文件内私有解析，不引用 AppTheme / Color(hex:)。
    // 字面量须与 AppTheme 的 seedColorStorageKey /
    // defaultSeedColorHex 保持一致。
    private static let defaultSeedColorHex = "D02020"

    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = .system
    @AppStorage("ym_seed_color_hex") private var seedColorHex: String = "D02020"

    /// 预设种子色板（名称 + 6 位十六进制 RGB），首项为默认红。
    private static let seedPresets: [(name: String, hex: String)] = [
        ("红", "D02020"),
        ("橙", "EF6C00"),
        ("粉", "EC407A"),
        ("紫", "8E24AA"),
        ("蓝", "1E88E5"),
        ("青", "00838F"),
        ("绿", "2E7D32"),
        ("棕", "6D4C41")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("显示模式", systemImage: "circle.lefthalf.filled")
                .font(.body)
                .foregroundStyle(.primary)

            Picker("显示模式", selection: $appearance) {
                ForEach(AppAppearance.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("appearancePicker")

            Divider()
                .padding(.vertical, 4)

            HStack {
                Label("主题色", systemImage: "paintpalette")
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer()
                if normalizedSeed != Self.defaultSeedColorHex {
                    Button("恢复默认红") {
                        seedColorHex = Self.defaultSeedColorHex
                    }
                    .font(.subheadline)
                    .foregroundStyle(seedColor)
                    .buttonStyle(.plain)
                }
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 52), spacing: 12)],
                spacing: 12
            ) {
                ForEach(Self.seedPresets.indices, id: \.self) { index in
                    seedSwatch(name: Self.seedPresets[index].name, hex: Self.seedPresets[index].hex)
                }
            }

            HStack(spacing: 12) {
                Label("任意选色", systemImage: "eyedropper")
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer()
                Text("#\(normalizedSeed)")
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                ColorPicker("任意选色", selection: seedColorBinding, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("任意选色")
            }

            HStack(spacing: 12) {
                Label("亮度", systemImage: "sun.max")
                    .font(.body)
                    .foregroundStyle(.primary)
                Slider(value: brightnessBinding, in: 0.15...1)
                    .tint(seedColor)
                    // SwiftUI Slider 的 tint 动态变更不落到
                    // UISlider（换蓝后亮度滑杆仍红实测）；背景
                    // representable 在每次更新时直刷轨道色。
                    // 不用 .id(seed) 重建——拖亮度本身连续写
                    // 种子色，重建会打断拖动手势。
                    .background(SeedSliderTintUpdater(hex: normalizedSeed))
                    .accessibilityLabel("主题色亮度")
            }

        }
        .padding(16)
    }

    /// 任意选色绑定：系统选色器选中的颜色转 6 位十六进制落盘，
    /// 与预设色板写同一键，实时全 App 生效。
    private var seedColorBinding: Binding<Color> {
        Binding(
            get: { seedColor },
            set: { newColor in
                if let hex = Self.hexString(from: newColor) {
                    seedColorHex = hex
                }
            }
        )
    }

    /// 亮度绑定（HSV 的 V = RGB 最大分量）：拖动按比例缩放
    /// 三分量保持色相，写回同一键。
    private var brightnessBinding: Binding<Double> {
        Binding(
            get: {
                let rgb = Self.rgbComponents(fromHex: normalizedSeed)
                return max(rgb.0, rgb.1, rgb.2)
            },
            set: { newValue in
                let rgb = Self.rgbComponents(fromHex: normalizedSeed)
                let current = max(rgb.0, rgb.1, rgb.2)
                guard current > 0 else { return }
                let scale = min(max(newValue, 0.15), 1) / current
                seedColorHex = Self.hexString(
                    red: rgb.0 * scale, green: rgb.1 * scale, blue: rgb.2 * scale
                )
            }
        )
    }

    private static func rgbComponents(fromHex hex: String) -> (Double, Double, Double) {
        var value: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&value)
        return (
            Double((value >> 16) & 0xFF) / 255,
            Double((value >> 8) & 0xFF) / 255,
            Double(value & 0xFF) / 255
        )
    }

    private static func hexString(red: Double, green: Double, blue: Double) -> String {
        func byte(_ component: Double) -> Int {
            min(max(Int((component * 255).rounded()), 0), 255)
        }
        return String(format: "%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    private static func hexString(from color: Color) -> String? {
        // Color.Resolved 为 iOS 17+/macOS 14+ 公开解析口径，
        // 不依赖 UIColor/NSColor 动态色。
        let resolved = color.resolve(in: EnvironmentValues())
        return hexString(
            red: Double(resolved.red),
            green: Double(resolved.green),
            blue: Double(resolved.blue)
        )
    }

    /// 当前种子色的规范化值（非法存储值按默认红处理，与 AppTheme 一致）。
    private var normalizedSeed: String {
        Self.normalizedSeedColorHex(seedColorHex) ?? Self.defaultSeedColorHex
    }

    /// 当前种子色（文件内解析，见上方探针编译说明）。
    private var seedColor: Color { Self.color(fromHex: normalizedSeed) }

    private static func normalizedSeedColorHex(_ raw: String) -> String? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard cleaned.count == 6, cleaned.allSatisfy({ $0.isHexDigit }) else { return nil }
        return cleaned
    }

    private static func color(fromHex hex: String) -> Color {
        var value: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&value)
        return Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }

    private func seedSwatch(name: String, hex: String) -> some View {
        let isSelected = normalizedSeed == hex
        return Button {
            seedColorHex = hex
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(Self.color(fromHex: hex))
                        .frame(width: 36, height: 36)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .overlay(
                    Circle().strokeBorder(
                        isSelected ? Self.color(fromHex: hex) : Color.primary.opacity(0.15),
                        lineWidth: isSelected ? 2 : 1
                    )
                    .padding(isSelected ? -4 : 0)
                )
                Text(name)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("主题色\(name)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

#if canImport(UIKit)
import UIKit

/// 把种子色直刷到同层 UISlider 的已走轨道色。SwiftUI `.tint`
/// 只在控件创建时写入，种子色变更后不更新（用户 2026-12-19
/// 实测换蓝后亮度滑杆仍红）。本视图挂在 Slider 背景，每次
/// SwiftUI 更新都向上找宿主、向下找 UISlider 设色；拖动亮度
/// 连续写种子色时同样跟随，不重建控件、不打断手势。
private struct SeedSliderTintUpdater: UIViewRepresentable {
    let hex: String

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let color = Self.uiColor(fromHex: hex)
        // Slider 宿主可能在本轮布局后才挂上，延一轮再找一次。
        apply(color, from: uiView)
        DispatchQueue.main.async { [weak uiView] in
            guard let uiView else { return }
            apply(color, from: uiView)
        }
    }

    private func apply(_ color: UIColor, from view: UIView) {
        var ancestor: UIView? = view.superview
        while let current = ancestor {
            if let slider = Self.firstSlider(in: current) {
                slider.minimumTrackTintColor = color
                return
            }
            ancestor = current.superview
        }
    }

    private static func firstSlider(in view: UIView) -> UISlider? {
        if let slider = view as? UISlider { return slider }
        for subview in view.subviews {
            if let slider = firstSlider(in: subview) { return slider }
        }
        return nil
    }

    private static func uiColor(fromHex hex: String) -> UIColor {
        var value: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&value)
        return UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}
#else
private struct SeedSliderTintUpdater: View {
    let hex: String
    var body: some View { Color.clear }
}
#endif
