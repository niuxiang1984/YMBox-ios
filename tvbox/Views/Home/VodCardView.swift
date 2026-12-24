import SwiftUI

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
/// - 站点图垫底直转 TMDB 高清图，匹配不到/高清失败保持站点图；
///   站点图也没有时中性骨架占位，禁止首字图（2026-12-19）。
/// - 标题居中、14pt、单行，与海报间距 6。
/// 卡片宽度由外部布局决定（货架手机 110 / iPad 144；
/// 首页普通模式手机竖屏四列均分、横屏 110、iPad 144，见 `HomeGrid`）。
struct VodCardView: View {
    @Environment(\.homeHeroTextColor) private var heroTextColor
    /// 卡片对应的视频数据。
    let video: Movie.Video
    /// TMDB 海报组（启用且匹配成功时替换站点海报，失败保持原图）。
    @State private var tmdbPosterPaths: [String] = []

    /// 接口「配置中心」扫码配置条目：海报位原样显示引擎返回的
    /// 二维码图（vod_pic 为引擎 /website/api/config/qr 接口，
    /// 编码局域网配置网址），不做 TMDB 匹配。点击拦截在卡片
    /// 链接层进引擎配置页。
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
                  let match = await TmdbService.shared.matchPoster(name: video.name, year: video.year, altName: video.en) else {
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
                // 扫码配置卡：引擎二维码原图，白底完整显示不裁切。
                Color.white
                    .overlay {
                        CachedAsyncImage(url: URL.posterURL(from: video.pic),
                                         maxPixelSize: 540) { image in
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .padding(10)
                        } placeholder: {
                            NeutralImagePlaceholder(systemImage: "qrcode")
                        }
                    }
                    .frame(width: geometry.size.width,
                           height: geometry.size.height)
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

    /// 站点/TMDB 海报图：站点图先上屏垫底，TMDB 匹配回来
    /// 直接换高清图（keepPrevious 保留站点图直到高清就绪，
    /// 中间不闪占位）；匹配不到保持站点图；高清下载失败
    /// keepPrevious 同样保留站点图。站点图未缓存时 preview
    /// 通道并发加载站点图垫底。id 按片隔离防列表复用串图。
    private func sitePoster(width: CGFloat) -> some View {
        CachedAsyncImage(
            url: displayPosterURL,
            maxPixelSize: 540,
            keepPreviousOnURLChange: true,
            previewURLs: [URL.posterURL(from: video.pic)].compactMap { $0 }
        ) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: {
            NeutralImagePlaceholder()
        }
        .id(video.resourceID)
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
}
