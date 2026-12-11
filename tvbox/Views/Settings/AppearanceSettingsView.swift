import SwiftUI

/// 外观设置：显示模式（含纯黑选项）、纯黑深色开关、种子色选择。
///
/// 种子色写入 `@AppStorage("ym_seed_color_hex")`；首页等页面绑定同一键
/// 触发重绘，`AppTheme.primary` 读同一键取色。纯黑开关写入
/// `@AppStorage("ym_pure_black_dark")`，与显示模式的「纯黑」选项双向同步。
struct AppearanceSettingsView: View {
    // 注意：本文件会被 AppAppearanceTests 与 AppAppearance/AppAppearanceModifier
    // 单独编译为探针 App（不含 Extensions.swift），因此键名与默认色用字面量、
    // 取色用文件内私有解析，不引用 AppTheme / Color(hex:)。
    // 字面量须与 AppTheme 的 seedColorStorageKey / pureBlackStorageKey /
    // defaultSeedColorHex 保持一致。
    private static let defaultSeedColorHex = "D02020"

    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = .system
    @AppStorage("ym_seed_color_hex") private var seedColorHex: String = "D02020"
    @AppStorage("ym_pure_black_dark") private var pureBlackDark = false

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

            Toggle(isOn: $pureBlackDark) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("纯黑深色")
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text("深色模式下背景使用纯黑")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(seedColor)
            .accessibilityIdentifier("pureBlackDarkToggle")

            Text("跟随系统会自动切换日间与夜间外观，视频播放区域始终保持深色。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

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

            Text("主题色会应用到首页背景、筛选胶囊与强调按钮。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .onChange(of: appearance) { _, newValue in
            // 选「纯黑」模式时同步打开纯黑开关，首页背景据此变纯黑。
            if newValue.isPureBlack {
                pureBlackDark = true
            }
        }
        .onChange(of: pureBlackDark) { _, newValue in
            // 关掉纯黑开关时，若当前是「纯黑」模式则退回普通深色，避免状态矛盾。
            if !newValue && appearance.isPureBlack {
                appearance = .dark
            }
        }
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
