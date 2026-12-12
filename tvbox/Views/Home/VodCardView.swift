import SwiftUI
import CoreImage.CIFilterBuiltins

// MARK: - VodCard Press Style (iOS only)

#if os(iOS)
/// 按压缩放样式：按压时缩至 0.97（对齐 Android 卡片按压规格），无阴影变化。
struct VodCardPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1.0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: configuration.isPressed)
    }
}
#endif

/// 视频卡片组件（对齐 Android 首页卡片规格）。
///
/// - 海报 2:3，无阴影；备注在右上角深色半透明圆角徽标中（字号 13）。
/// - 评分型备注（纯数字 /「豆瓣8.5」等）只显示数字，其余备注原样显示。
/// - 无图（加载中或失败）时显示 19 色 hash 首字占位：白粗首字，字号 = 卡宽 × 0.46。
/// - 标题居中、14pt、单行，与海报间距 6。
/// 卡片宽度由外部布局决定（货架 110 / 网格列宽，见 `AppTheme` 布局常量）。
struct VodCardView: View {
    @Environment(\.homeHeroTextColor) private var heroTextColor
    /// 卡片对应的视频数据。
    let video: Movie.Video
    /// TMDB 海报组（启用且匹配成功时替换站点海报，失败保持原图）。
    @State private var tmdbPosterPaths: [String] = []

    /// 接口「配置中心」扫码配置条目：海报位显示本机配置网址
    /// 二维码（安卓/猫源原口径），不显示站点返回的黄「扫」图，
    /// 也不做 TMDB 匹配。点击拦截在卡片链接层进配置页。
    private var isConfigCenterItem: Bool {
        ConfigCenterLink.isConfigCenterItem(name: video.name, remark: video.note)
    }

    var body: some View {
        VStack(spacing: 6) {
            poster
            // 标题：居中 14pt 单行，上距由 VStack spacing 6 提供。
            Text(video.name)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(heroTextColor ?? Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        #if os(iOS)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        #endif
        .task(id: video.resourceID) {
            tmdbPosterPaths = []
            guard !isConfigCenterItem, TmdbSettings.isActive,
                  let match = await TmdbService.shared.match(name: video.name, year: video.year) else {
                return
            }
            // 选图池：有无字海报时只在无字组内取（固定/随机同口径）。
            tmdbPosterPaths = match.preferredPosterPaths
        }
    }

    /// 当前展示海报：小卡片固定单张不轮播（用户 2026-12-12 口径）——
    /// 固定样式取首张、随机样式按片名稳定取一张，轮播样式在卡片层
    /// 同样固定首张；无 TMDB 海报组则站点图。Hero 大海报轮播不受影响。
    private var displayPosterURL: URL? {
        guard !tmdbPosterPaths.isEmpty else { return URL.posterURL(from: video.pic) }
        let index: Int
        switch TmdbSettings.posterStyle {
        case 1:
            var hash: UInt64 = 5381
            for scalar in video.name.unicodeScalars {
                hash = hash &* 33 &+ UInt64(scalar.value)
            }
            index = Int(hash % UInt64(tmdbPosterPaths.count))
        default:
            index = 0
        }
        return TmdbSettings.imageURL(path: tmdbPosterPaths[index], size: "w500")
            ?? URL.posterURL(from: video.pic)
    }

    // MARK: 海报

    private var poster: some View {
        GeometryReader { geometry in
            if isConfigCenterItem {
                // 扫码配置卡：本机配置网址二维码，白底完整显示；
                // 无局域网 IP/生成失败回退站点原图（黄「扫」图）。
                ConfigCenterQRPoster {
                    sitePoster(width: geometry.size.width)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                sitePoster(width: geometry.size.width)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .aspectRatio(2 / 3, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius))
        .overlay(alignment: .topTrailing) {
            // 扫码配置卡不显备注徽标（「点击打开配置…」会遮二维码）。
            if !isConfigCenterItem, let note = displayNote {
                Text(note)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.black.opacity(0.7))
                    )
                    .padding(6)
            }
        }
    }

    /// 站点/TMDB 海报图（扫码配置卡无 IP 时的回退图同此）。
    private func sitePoster(width: CGFloat) -> some View {
        // CachedAsyncImage 无失败回调：加载中与失败都走 placeholder，
        // 因此占位即首字图，失败时自然停留在首字占位。
        CachedAsyncImage(url: displayPosterURL, maxPixelSize: 540) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: {
            placeholderImage(width: width)
        }
        .clipped()
    }

    // MARK: 备注解析

    /// 徽标文案：评分型备注只显数字，其余原样；备注为空时不显示徽标。
    private var displayNote: String? {
        let note = video.note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return nil }
        return Self.ratingNumber(in: note) ?? note
    }

    /// 从评分型备注中提取数字：
    /// 纯数字（"8.5"）、「豆瓣8.5」「豆瓣评分：8.5」「评分8.5」「8.5分」均返回 "8.5"；
    /// 「更新至第20集」等非评分备注返回 nil（原样显示）。
    static func ratingNumber(in note: String) -> String? {
        // 找到第一个数字串（整数或一位小数形式，容忍多位小数）。
        var number = ""
        var prefix = ""
        var suffixStart: String.Index?
        var index = note.startIndex
        while index < note.endIndex {
            let character = note[index]
            if character.isNumber || (character == "." && !number.isEmpty && !number.contains(".")) {
                number.append(character)
            } else if number.isEmpty {
                prefix.append(character)
            } else {
                suffixStart = index
                break
            }
            index = note.index(after: index)
        }
        // 去掉数字串尾随的小数点（如 "8."）。
        while number.hasSuffix(".") { number.removeLast() }
        guard !number.isEmpty, Double(number) != nil else { return nil }

        let suffix = suffixStart.map { String(note[$0...]) } ?? ""
        let trimmedPrefix = prefix.trimmingCharacters(in: .whitespaces)
        let trimmedSuffix = suffix.trimmingCharacters(in: .whitespaces)

        if trimmedPrefix.isEmpty && trimmedSuffix.isEmpty { return number }
        if trimmedPrefix.contains("豆瓣") || trimmedPrefix.contains("评分") { return number }
        if trimmedPrefix.isEmpty && trimmedSuffix == "分" { return number }
        return nil
    }

    // MARK: 无图首字占位

    /// 19 色占位色板（按片名稳定 hash 取色，同一影片每次同色）。
    /// 详情页 Hero / 演职员头像复用同一色板与 hash，保证同名同色。
    static let placeholderPalette: [String] = [
        "C62828", "AD1457", "6A1B9A", "4527A0", "283593",
        "1565C0", "0277BD", "00838F", "00695C", "2E7D32",
        "558B2F", "9E9D24", "F9A825", "EF6C00", "D84315",
        "4E342E", "37474F", "00897B", "5E35B1"
    ]

    private var placeholderColor: Color { Self.placeholderColor(for: video.name) }

    private var placeholderInitial: String { Self.placeholderInitial(for: video.name) }

    /// 按名称稳定 hash 取 19 色占位色（不用 Swift hashValue，其种子每进程随机）。
    static func placeholderColor(for name: String) -> Color {
        var hash: UInt64 = 5381
        for scalar in name.unicodeScalars {
            hash = hash &* 33 &+ UInt64(scalar.value)
        }
        return Color(hex: placeholderPalette[Int(hash % UInt64(placeholderPalette.count))])
    }

    /// 占位首字：去空白后首字符大写，空名回退「影」。
    static func placeholderInitial(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "影" }
        return String(first).uppercased()
    }

    private func placeholderImage(width: CGFloat) -> some View {
        placeholderColor
            .overlay(
                Text(placeholderInitial)
                    .font(.system(size: width * 0.46, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            )
    }
}

/// 扫码配置卡海报位：本机配置网址二维码（白底黑码、完整显示
/// 不裁切）。服务运行中用实际端口，未启动按 9988；局域网 IP
/// 每 3 秒复查、服务状态变化即时刷新，IP/端口变了二维码随之
/// 更新。无 IP 或生成失败回退站点原图。
private struct ConfigCenterQRPoster<Fallback: View>: View {
    @ObservedObject private var configCenter = ConfigCenterWebService.shared
    @State private var urlString: String?
    @ViewBuilder let fallback: () -> Fallback

    init(@ViewBuilder fallback: @escaping () -> Fallback) {
        // 首帧即取当前地址，避免先闪一帧站点黄图再换二维码。
        _urlString = State(
            initialValue: ConfigCenterWebService.shared.advertisedURLString)
        self.fallback = fallback
    }

    var body: some View {
        Group {
            if let urlString, let qr = Self.qrImage(for: urlString) {
                Color.white
                    .overlay {
                        qr
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .padding(10)
                    }
            } else {
                fallback()
            }
        }
        .task {
            while !Task.isCancelled {
                urlString = configCenter.advertisedURLString
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        .onChange(of: configCenter.state) { _, _ in
            urlString = configCenter.advertisedURLString
        }
        .accessibilityLabel("扫码配置二维码")
    }

    private static func qrImage(for text: String) -> Image? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(
            by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent)
        else { return nil }
        #if os(macOS)
        return Image(nsImage: NSImage(cgImage: cgImage,
                                      size: NSSize(width: 180, height: 180)))
        #else
        return Image(uiImage: UIImage(cgImage: cgImage))
        #endif
    }
}
