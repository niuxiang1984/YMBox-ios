import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - 音频模式（照搬 Yimi Music 唱片模式）
//
// 唱片/唱臂素材与几何数值来自 Yimi Music VinylPlayerArtwork
// （用户自己的 App）：唱片直径 0.80·框、封面 0.63·唱片只转封面层
// 36°/s、唱臂暂停 -5° 离开唱片、播放 5°→19° 随进度内走、
// 模糊封面背景 + 白色流光。控制行五键同 Yimi Music 形态，
// 随机位改倍速、循环位改片头片尾（照 YMBox 安卓音频页：
// 倍速 1.0→1.5→2.0→3.0 循环、片头片尾玻璃弹窗四行）。

/// 音频模式宿主信息（详情页经全屏播放器传入）。
struct AudioModeInfo {
    var title: String = ""
    var episode: String = ""
    var posterURL: URL? = nil
    var canPrevious: Bool = false
    var canNext: Bool = false
    var onPrevious: (() -> Void)? = nil
    var onNext: (() -> Void)? = nil
    /// 左上返回：详情入口回详情停播，播放器入口回视频继续播，
    /// 语义由宿主决定。
    var onBack: () -> Void = {}
}

/// 音频模式播放状态与动作（两内核统一注入，同一会话不中断）。
struct AudioModePlayback {
    var isPlaying: Bool = false
    var isPreparing: Bool = false
    var currentTime: Double = 0
    var duration: Double = 0
    var rate: Float = 1
    var onTogglePlayPause: () -> Void = {}
    var onSeekTo: (Double) -> Void = { _ in }
    var onSelectRate: (Float) -> Void = { _ in }
}

struct AudioModeView: View {
    var info: AudioModeInfo
    var playback: AudioModePlayback

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artwork: PlatformImage?
    @State private var lyricLines: [LyricLineItem] = []
    @State private var lyricStatus: LyricStatus = .searching
    @State private var showMarkPopup = false
    @State private var showLyricSearch = false
    @State private var candidates: [LyricCandidate] = []
    @State private var candidatesSearching = false
    @State private var scrubSeconds: Double?
    @State private var skipIntroSeconds = 0
    @State private var skipOutroSeconds = 0

    private enum LyricStatus {
        case searching
        case loaded
        case none
    }

    private var lyricKey: String { "\(info.title)|\(info.episode)" }
    private var displayTime: Double { scrubSeconds ?? playback.currentTime }
    private var progressFraction: Double {
        playback.duration > 0 ? displayTime / playback.duration : 0
    }

    private static func resolvedInsets(_ base: EdgeInsets) -> EdgeInsets {
        var insets = base
        #if os(iOS)
        if insets.top == 0 {
            let window = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }
            if let window {
                insets.top = window.safeAreaInsets.top
                insets.bottom = window.safeAreaInsets.bottom
                insets.leading = window.safeAreaInsets.left
                insets.trailing = window.safeAreaInsets.right
            }
        }
        #endif
        return insets
    }

    /// 全屏尺寸：proxy+insets 与窗口 bounds 取小者（见
    /// body 注释，防横屏安全区双重计数撑大布局）。
    private static func fullScreenSize(proxySize: CGSize,
                                       insets: EdgeInsets) -> CGSize {
        let expanded = CGSize(
            width: proxySize.width + insets.leading + insets.trailing,
            height: proxySize.height + insets.top + insets.bottom)
        #if os(iOS)
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            return CGSize(
                width: min(expanded.width, window.bounds.width),
                height: min(expanded.height, window.bounds.height))
        }
        #endif
        return expanded
    }

    var body: some View {
        GeometryReader { proxy in
            // 不在外层 ignoresSafeArea：否则 proxy.safeAreaInsets
            // 恒 0，返回钮叠到状态栏时间上。尺寸按全屏算，
            // 背景自带 ignoresSafeArea 铺满。
            // 宿主全屏 cover ignoresSafeArea 时 proxy 安全区为 0，
            // 取 key window 安全区兜底（同 PlayerChrome），否则
            // 返回钮叠状态栏时间、与首页站点钮不对齐。
            let insets = Self.resolvedInsets(proxy.safeAreaInsets)
            // 全屏尺寸取窗口 bounds 封顶：宿主 ignoresSafeArea
            // 时 proxy 已是全屏尺寸，再加安全区会把 size 撑大
            // （横屏左右安全区各一份，整体右移、进度条出屏，
            // 用户 2026-12-15 截图）；proxy 是安全区尺寸时
            // proxy+insets 正好等于窗口。两种情况取小者。
            let size = Self.fullScreenSize(proxySize: proxy.size,
                                           insets: insets)
            ZStack {
                background
                if size.height >= size.width {
                    portraitLayout(size: size, insets: insets)
                } else {
                    landscapeLayout(size: size, insets: insets)
                }
                backButton(insets: insets, size: size)
                if showMarkPopup {
                    markPopup(insets: insets)
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .task(id: info.posterURL) { await loadArtwork() }
        .onAppear {
            let marks = AppSettings.skipMarks(show: info.title)
            skipIntroSeconds = marks.intro
            skipOutroSeconds = marks.outro
        }
        .onChange(of: skipIntroSeconds) { _, _ in
            AppSettings.setSkipMarks(show: info.title,
                                     intro: skipIntroSeconds,
                                     outro: skipOutroSeconds)
        }
        .onChange(of: skipOutroSeconds) { _, _ in
            AppSettings.setSkipMarks(show: info.title,
                                     intro: skipIntroSeconds,
                                     outro: skipOutroSeconds)
        }
        .task(id: lyricKey) { await loadLyrics() }
        .sheet(isPresented: $showLyricSearch) {
            lyricCandidateSheet
        }
    }

    // MARK: 背景（模糊封面 + 黑 0.2 + 白色流光，无封面流光底）

    @ViewBuilder
    private var background: some View {
        ZStack {
            Color.black
            if let artwork {
                Color.clear
                    .overlay {
                        // 模糊 72→40、罩层 0.2→0.32、饱和
                        // 1.15（用户 2026-12-15）：海报是竖图
                        // fill 裁切放大倍率比专辑方图大、本身
                        // 又多亮色，同参数下轮廓被糊没且发白。
                        platformImage(artwork)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .saturation(1.15)
                            .blur(radius: 40)
                    }
                    .overlay { Color.black.opacity(0.32) }
                    .overlay { AudioWhiteFlowingLight() }
                    .clipped()
            } else {
                AudioWhiteFlowingLight()
            }
        }
        .ignoresSafeArea()
    }

    private func platformImage(_ image: PlatformImage) -> Image {
        #if os(macOS)
        Image(nsImage: image)
        #else
        Image(uiImage: image)
        #endif
    }

    private func loadArtwork() async {
        artwork = nil
        guard let url = info.posterURL else { return }
        let cacheKey = url.absoluteString + "|800"
        if let cached = ImageCache.shared.get(forKey: cacheKey) {
            artwork = cached
            return
        }
        if let image = try? await ImageLoader.shared.load(url: url, maxPixelSize: 800),
           !Task.isCancelled {
            ImageCache.shared.set(image, forKey: cacheKey)
            artwork = image
        }
    }

    // MARK: 左上返回液态玻璃圆钮（同详情返回钮：clear 玻璃、52 命中）

    private func backButton(insets: EdgeInsets, size: CGSize) -> some View {
        VStack {
            HStack {
                Button {
                    info.onBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .glassCircle(interactive: true, clear: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")
                Spacer()
            }
            Spacer()
        }
        // 钉死与首页站点圆钮同坐标同尺寸：安全区内 top 8、
        // leading 16、44×44。宿主 ignoresSafeArea 时 proxy
        // 顶即屏顶，必须自己加回顶部安全区（竖屏灵动岛下
        // 写死兜底 59，横屏对齐站点钮 top 8）。
        .padding(.top, Self.pinnedTopInset(insets, size: size) + 8)
        .padding(.leading, insets.leading + 16)
        .onAppear {
            AppDiagnosticStore.shared.audioInsetNote =
                "音频返回钮 inset top=\(Int(insets.top)) leading=\(Int(insets.leading)) 钉死top=\(Int(Self.pinnedTopInset(insets, size: size) + 8))"
        }
    }

    private static func pinnedTopInset(_ insets: EdgeInsets,
                                       size: CGSize) -> CGFloat {
        if insets.top > 0 { return insets.top }
        return size.height >= size.width ? 59 : 0
    }

    // MARK: 竖屏布局（Yimi Music：唱片弹性区→标题→三行歌词→进度→五键）

    private func portraitLayout(size: CGSize, insets: EdgeInsets) -> some View {
        let width = min(size.width - 48, 960)
        let controlsWidth = min(width - 16, 420)
        let scale = min(1.15, max(0.95, controlsWidth / 356))
        let controlsHeight = (52 + 12 + 82 + 16) * scale
        let discBox = max(min(width, size.height - insets.top - insets.bottom
                              - controlsHeight - 56 - 162 - 40 - 27), 160)
        return VStack(spacing: 0) {
            Spacer(minLength: insets.top + 52)
            VinylArtworkView(image: artwork, isPlaying: playback.isPlaying,
                             progressFraction: progressFraction)
                .frame(width: discBox, height: discBox)
            Spacer(minLength: 0)
            titleBlock
            lyricPreview(lineCount: 6)
                .frame(width: controlsWidth, height: 162)
            // 标题歌词整体上移一行，离进度条远一点。
            Color.clear.frame(height: 27)
            progressRow(width: controlsWidth, scale: scale)
            Color.clear.frame(height: 12 * scale)
            transportRow(width: controlsWidth, scale: scale)
            Color.clear.frame(height: insets.bottom + 16)
        }
        .frame(width: size.width)
    }

    // MARK: 横屏布局（左唱片、右标题/歌词/进度/五键）

    private func landscapeLayout(size: CGSize, insets: EdgeInsets) -> some View {
        let discBox = max(min(size.width * 0.44, size.height - insets.top - insets.bottom - 16), 160)
        let rightWidth = max(size.width - discBox - insets.leading - insets.trailing - 72, 280)
        let controlsWidth = min(rightWidth, 460)
        let scale = min(1.0, max(0.72, size.height * 0.62 / 280))
        return HStack(spacing: 24) {
            VinylArtworkView(image: artwork, isPlaying: playback.isPlaying,
                             progressFraction: progressFraction)
                .frame(width: discBox, height: discBox)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                titleBlock
                lyricPreview(lineCount: 6)
                    .frame(width: controlsWidth, height: 150)
                    .padding(.top, 18)
                Spacer(minLength: 0)
                progressRow(width: controlsWidth, scale: scale)
                Color.clear.frame(height: 12 * scale)
                transportRow(width: controlsWidth, scale: scale)
            }
            .frame(width: rightWidth)
        }
        .padding(.leading, insets.leading + 24)
        .padding(.trailing, insets.trailing + 24)
        .padding(.top, insets.top + 8)
        .padding(.bottom, insets.bottom + 8)
        .frame(width: size.width, height: size.height)
    }

    private var titleBlock: some View {
        VStack(spacing: 2) {
            Text(info.title.isEmpty ? "正在播放" : info.title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(info.episode)
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(minHeight: 56)
        .padding(.horizontal, 48)
        .padding(.bottom, 2)
    }

    // MARK: 歌词预览（当前行居中高亮，上下行淡显）

    private var activeLyricIndex: Int {
        guard !lyricLines.isEmpty else { return -1 }
        var index = -1
        for (offset, line) in lyricLines.enumerated() {
            if line.time <= displayTime { index = offset } else { break }
        }
        return index
    }

    @ViewBuilder
    private func lyricPreview(lineCount: Int) -> some View {
        if lyricLines.isEmpty {
            VStack {
                Spacer()
                if lyricStatus == .searching {
                    HStack(spacing: 8) {
                        YimiPetalLoadingView(size: 18)
                        Text("正在搜索歌词…")
                            .font(.system(size: 15))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                } else {
                    Text("暂无歌词")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Spacer()
            }
        } else {
            let active = max(activeLyricIndex, 0)
            let start = min(max(active - lineCount / 2, 0),
                            max(lyricLines.count - lineCount, 0))
            VStack(spacing: 6) {
                ForEach(start..<min(start + lineCount, lyricLines.count), id: \.self) { index in
                    Text(lyricLines[index].text)
                        .font(index == active
                              ? .system(size: 17, weight: .semibold)
                              : .system(size: 15))
                        .foregroundStyle(.white.opacity(index == active ? 1 : 0.55))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(minHeight: 22)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25),
                                   value: active)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: 进度条（可拖，松开 seek；左已播右剩余）

    private func progressRow(width: CGFloat, scale: CGFloat) -> some View {
        VStack(spacing: 5) {
            GeometryReader { proxy in
                let trackWidth = proxy.size.width
                let fraction = playback.duration > 0
                    ? min(max(displayTime / playback.duration, 0), 1) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white)
                        .frame(width: trackWidth * fraction)
                    if scrubSeconds != nil {
                        Circle().fill(.white)
                            .frame(width: 13, height: 13)
                            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                            .offset(x: trackWidth * fraction - 6.5)
                    }
                }
                .frame(height: 7 * scale)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard playback.duration > 0 else { return }
                            let ratio = min(max(value.location.x / trackWidth, 0), 1)
                            scrubSeconds = ratio * playback.duration
                        }
                        .onEnded { _ in
                            if let scrubSeconds {
                                playback.onSeekTo(scrubSeconds)
                            }
                            scrubSeconds = nil
                        }
                )
            }
            .frame(height: 24)
            HStack {
                Text(Self.clock(displayTime))
                Spacer()
                Text(playback.duration > 0
                     ? "-\(Self.clock(max(playback.duration - displayTime, 0)))"
                     : "--:--")
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
        .frame(width: width, height: 52 * scale)
    }

    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    // MARK: 五键控制行（倍速/上一集/播放/下一集/片头片尾）

    private func transportRow(width: CGFloat, scale: CGFloat) -> some View {
        HStack(spacing: 0) {
            speedButton(width: width / 5, scale: scale)
            transportButton(icon: "backward.end.fill", label: "上一集",
                            size: 28, width: width / 5, scale: scale,
                            enabled: info.canPrevious) {
                info.onPrevious?()
            }
            ZStack {
                transportButton(icon: playback.isPlaying ? "pause.fill" : "play.fill",
                                label: playback.isPlaying ? "暂停" : "播放",
                                size: 40, width: width / 5, scale: scale,
                                enabled: true) {
                    playback.onTogglePlayPause()
                }
                if playback.isPreparing {
                    YimiPetalLoadingView(size: 30)
                        .allowsHitTesting(false)
                }
            }
            transportButton(icon: "forward.end.fill", label: "下一集",
                            size: 28, width: width / 5, scale: scale,
                            enabled: info.canNext) {
                info.onNext?()
            }
            transportButton(icon: "timer", label: "片头片尾",
                            size: 20, width: width / 5, scale: scale,
                            enabled: true, active: skipIntroSeconds > 0 || skipOutroSeconds > 0) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    showMarkPopup.toggle()
                }
            }
        }
        .frame(width: width, height: 82 * scale)
    }

    /// 倍速圆钮：1.0→1.5→2.0→3.0→1.0 循环（纯音频上限 3x），
    /// >1 种子色高亮；与播放器同一会话速度，切回视频不丢。
    private func speedButton(width: CGFloat, scale: CGFloat) -> some View {
        Button {
            let cycle: [Float] = [1.0, 1.5, 2.0, 3.0] // 纯音频上限 3x
            let next = cycle.first { $0 > playback.rate + 0.01 } ?? 1.0
            playback.onSelectRate(next)
        } label: {
            Text(String(format: "%.1fx", playback.rate))
                .font(.system(size: 17 * scale,
                              weight: playback.rate > 1 ? .bold : .semibold))
                .foregroundStyle(playback.rate > 1 ? AppTheme.primary : .white)
                .frame(width: width, height: 82 * scale)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("倍速")
    }

    private func transportButton(icon: String, label: String, size: CGFloat,
                                 width: CGFloat, scale: CGFloat, enabled: Bool,
                                 active: Bool = false,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * scale, weight: .semibold))
                .foregroundStyle(active ? AppTheme.primary : .white)
                .frame(width: width, height: 82 * scale)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    // MARK: 片头片尾弹窗（照 YMBox：右下玻璃卡四行）

    private func markPopup(insets: EdgeInsets) -> some View {
        ZStack {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        showMarkPopup = false
                    }
                }
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    VStack(spacing: 0) {
                        markRow(icon: "forward.end.alt.fill", title: "设为片头",
                                value: skipIntroSeconds > 0
                                    ? Self.clock(Double(skipIntroSeconds)) : nil) {
                            skipIntroSeconds = min(max(Int(playback.currentTime), 0), 300)
                            showMarkPopup = false
                        }
                        markRow(icon: "backward.end.alt.fill", title: "设为片尾",
                                value: skipOutroSeconds > 0
                                    ? Self.clock(Double(skipOutroSeconds)) : nil) {
                            if playback.duration > playback.currentTime {
                                skipOutroSeconds = min(
                                    max(Int(playback.duration - playback.currentTime), 0), 300)
                            }
                            showMarkPopup = false
                        }
                        markRow(icon: "text.magnifyingglass", title: "搜索歌词",
                                value: nil) {
                            showMarkPopup = false
                            showLyricSearch = true
                            Task { await searchCandidates() }
                        }
                        markRow(icon: "trash", title: "清空", value: nil,
                                danger: true,
                                enabled: skipIntroSeconds > 0 || skipOutroSeconds > 0) {
                            skipIntroSeconds = 0
                            skipOutroSeconds = 0
                            showMarkPopup = false
                        }
                    }
                    .frame(width: 196)
                    .padding(.vertical, 6)
                    .trueGlass(in: RoundedRectangle(cornerRadius: 18),
                               interactive: true, clear: true)
                }
                .padding(.trailing, insets.trailing + 16)
                .padding(.bottom, insets.bottom + 150)
            }
        }
    }

    private func markRow(icon: String, title: String, value: String?,
                         danger: Bool = false, enabled: Bool = true,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                Spacer()
                if let value {
                    Text(value)
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .foregroundStyle(danger ? Color.red : .white)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    // MARK: 歌词加载 / 搜索候选

    private func loadLyrics() async {
        lyricLines = []
        lyricStatus = .searching
        if let remembered = LyricsService.rememberedChoice(
            title: info.title, episode: info.episode) {
            lyricLines = remembered.lines
            lyricStatus = .loaded
            return
        }
        var applied = false
        await LyricsService.search(
            title: info.title, episode: info.episode,
            duration: playback.duration
        ) { found, complete in
            guard !applied, let best = found.first else {
                if complete, !applied {
                    lyricStatus = lyricLines.isEmpty ? .none : .loaded
                }
                return
            }
            // 高分先到先用；全部完成取最高分，避免低分结果抢先锁定。
            if best.score >= 90 || complete {
                if best.score >= 50 {
                    lyricLines = best.lines
                    lyricStatus = .loaded
                    applied = true
                } else if complete {
                    lyricStatus = .none
                }
            }
        }
    }

    private func searchCandidates() async {
        candidates = []
        candidatesSearching = true
        await LyricsService.search(
            title: info.title, episode: info.episode,
            duration: playback.duration
        ) { found, complete in
            candidates = found
            candidatesSearching = !complete
        }
        candidatesSearching = false
    }

    private var lyricCandidateSheet: some View {
        NavigationStack {
            List {
                if candidatesSearching {
                    HStack(spacing: 10) {
                        YimiPetalLoadingView(size: 20)
                        Text("正在搜索歌词…")
                            .foregroundStyle(.secondary)
                    }
                }
                if !candidatesSearching, candidates.isEmpty {
                    Text("未找到歌词")
                        .foregroundStyle(.secondary)
                }
                ForEach(candidates) { candidate in
                    Button {
                        lyricLines = candidate.lines
                        lyricStatus = .loaded
                        LyricsService.remember(candidate, title: info.title,
                                               episode: info.episode)
                        showLyricSearch = false
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.trackName)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.primary)
                            Text([candidate.artistName, candidate.source]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("搜索歌词")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showLyricSearch = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 唱片本体（Yimi Music VinylArtworkView 照搬，封面只转封面层）

struct VinylArtworkView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let image: PlatformImage?
    let isPlaying: Bool
    let progressFraction: Double

    // 封面旋转走 Core Animation 图层动画（SpinningCoverView），
    // 不再 TimelineView 60fps 逐帧重建整个唱片 ZStack——旧实现
    // 每帧重绘阴影模糊/碟图/封面裁剪/唱臂，是旋转卡帧根因。
    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let discSize = size * 0.80
            let center = CGPoint(x: geometry.size.width / 2,
                                 y: geometry.size.height / 2 + size * 0.06)
            ZStack {
                // 阴影（用户 2026-12-15 两轮）：原 0.8 太浅、
                // 0.95 太重，取中间 0.88，模糊/大小/下移
                // 同步回调一半。2026-12-17 改只向左下偏移
                // （左 0.025、下 0.05 倍盘径），露出比原来
                // 只下移 0.045 稍微大一点点，与 YimiMusic
                // 同参数；右上不压暗，悬浮感更明确。
                Ellipse()
                    .fill(Color.black.opacity(0.88))
                    .frame(width: discSize * 0.95, height: discSize * 0.95)
                    .blur(radius: discSize * 0.04)
                    .position(x: center.x - discSize * 0.025,
                              y: center.y + discSize * 0.05)
                Image("VinylDisc")
                    .resizable()
                    .scaledToFit()
                    .frame(width: discSize, height: discSize)
                    .position(x: center.x, y: center.y)
                cover(size: discSize)
                    .position(x: center.x, y: center.y)
                Circle()
                    .fill(Color.black.opacity(0.85))
                    .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1.5))
                    .frame(width: discSize * 0.045, height: discSize * 0.045)
                    .position(x: center.x, y: center.y)
                tonearm(size: discSize, center: center)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    @ViewBuilder
    private func cover(size: CGFloat) -> some View {
        let diameter = size * 0.63
        ZStack {
            Circle().fill(Color.white.opacity(0.08))
            if let image {
                SpinningCoverView(image: image,
                                  spinning: isPlaying && !reduceMotion)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.12, weight: .light))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay {
            Circle()
                .stroke(Color.white.opacity(0.24), lineWidth: max(1, size * 0.002))
                .padding(max(3, size * 0.03))
        }
    }

    private func tonearm(size: CGFloat, center: CGPoint) -> some View {
        // 唱臂素材 580x3280，转轴 (284, 724)；暂停 -5° 离开唱片，
        // 播放外圈 5°→内圈 19° 随进度内走（Yimi Music 口径）。
        let height = size * 0.76
        let width = height * 580 / 3280
        let anchor = UnitPoint(x: 284.0 / 580.0, y: 724.0 / 3280.0)
        let pivotX = center.x + size * 0.5
        let pivotY = center.y - size * 0.46
        let angle: Double = isPlaying ? 5 + 14 * min(max(progressFraction, 0), 1) : -5
        return Image("VinylTonearm")
            .resizable()
            .scaledToFit()
            .frame(width: width, height: height)
            .rotationEffect(.degrees(angle), anchor: anchor)
            .position(x: pivotX + (0.5 - anchor.x) * width,
                      y: pivotY + (0.5 - anchor.y) * height)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.7), value: angle)
    }
}

/// 封面旋转：CA 图层动画 36°/s（10s 一圈），暂停冻结当前角度、
/// 恢复续转；渲染在合成器完成，SwiftUI 不逐帧参与。
#if os(macOS)
private struct SpinningCoverView: NSViewRepresentable {
    let image: PlatformImage
    let spinning: Bool

    func makeNSView(context: Context) -> SpinningCoverNSView {
        let view = SpinningCoverNSView()
        view.update(image: image, spinning: spinning)
        return view
    }

    func updateNSView(_ view: SpinningCoverNSView, context: Context) {
        view.update(image: image, spinning: spinning)
    }
}

private final class SpinningCoverNSView: NSView {
    private let coverLayer = CALayer()
    private var currentImage: PlatformImage?
    private var spinning = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        coverLayer.contentsGravity = .resizeAspectFill
        coverLayer.masksToBounds = true
        layer?.addSublayer(coverLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        coverLayer.frame = bounds
        coverLayer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    func update(image: PlatformImage, spinning: Bool) {
        if currentImage !== image {
            currentImage = image
            coverLayer.contents = image
        }
        setSpinning(spinning)
    }

    private func setSpinning(_ on: Bool) {
        guard on != spinning else { return }
        spinning = on
        if on {
            if coverLayer.animation(forKey: "spin") == nil {
                let anim = CABasicAnimation(keyPath: "transform.rotation.z")
                anim.fromValue = 0
                anim.toValue = Double.pi * 2
                anim.duration = 10
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                coverLayer.add(anim, forKey: "spin")
            }
            let pausedTime = coverLayer.timeOffset
            coverLayer.speed = 1
            coverLayer.timeOffset = 0
            coverLayer.beginTime = 0
            let timeSincePause = coverLayer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
            coverLayer.beginTime = timeSincePause
        } else {
            let pausedTime = coverLayer.convertTime(CACurrentMediaTime(), from: nil)
            coverLayer.speed = 0
            coverLayer.timeOffset = pausedTime
        }
    }
}
#else
private struct SpinningCoverView: UIViewRepresentable {
    let image: PlatformImage
    let spinning: Bool

    func makeUIView(context: Context) -> SpinningCoverUIView {
        let view = SpinningCoverUIView()
        view.update(image: image, spinning: spinning)
        return view
    }

    func updateUIView(_ view: SpinningCoverUIView, context: Context) {
        view.update(image: image, spinning: spinning)
    }
}

private final class SpinningCoverUIView: UIView {
    private let coverLayer = CALayer()
    private var currentImage: PlatformImage?
    private var spinning = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        coverLayer.contentsGravity = .resizeAspectFill
        coverLayer.masksToBounds = true
        layer.addSublayer(coverLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        coverLayer.frame = bounds
        coverLayer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    func update(image: PlatformImage, spinning: Bool) {
        if currentImage !== image {
            currentImage = image
            coverLayer.contents = image.cgImage
        }
        setSpinning(spinning)
    }

    private func setSpinning(_ on: Bool) {
        guard on != spinning else { return }
        spinning = on
        if on {
            if coverLayer.animation(forKey: "spin") == nil {
                let anim = CABasicAnimation(keyPath: "transform.rotation.z")
                anim.fromValue = 0
                anim.toValue = Double.pi * 2
                anim.duration = 10
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                coverLayer.add(anim, forKey: "spin")
            }
            let pausedTime = coverLayer.timeOffset
            coverLayer.speed = 1
            coverLayer.timeOffset = 0
            coverLayer.beginTime = 0
            let timeSincePause = coverLayer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
            coverLayer.beginTime = timeSincePause
        } else {
            let pausedTime = coverLayer.convertTime(CACurrentMediaTime(), from: nil)
            coverLayer.speed = 0
            coverLayer.timeOffset = pausedTime
        }
    }
}
#endif

/// 模糊背景上的白色流光（Yimi Music WhiteFlowingLight 照搬）。
private struct AudioWhiteFlowingLight: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                ZStack {
                    mist(t: t, size: geo.size, speed: 0.38, phase: 0.6, opacity: 0.22)
                    mist(t: t, size: geo.size, speed: 0.30, phase: 3.4, opacity: 0.18)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func mist(t: Double, size: CGSize, speed: Double,
                      phase: Double, opacity: Double) -> some View {
        Circle()
            .fill(Color.white.opacity(opacity))
            .frame(width: size.width * 1.1, height: size.width * 1.1)
            .blur(radius: 80)
            .position(
                x: size.width * (0.5 + 0.38 * sin(t * speed + phase)),
                y: size.height * (0.5 + 0.38 * cos(t * speed * 0.83 + phase))
            )
    }
}
