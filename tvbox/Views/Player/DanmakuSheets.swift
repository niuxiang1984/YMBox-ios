import SwiftUI

/// 播放器弹幕设置/在线搜索弹窗，对齐 YMBox Android
/// DanmuSheets.kt + PlayerSheets.kt 的形态：居中浮动深色玻璃
/// 面板（非全屏）、白字、左开关/中标题/右重置、标签在左内容
/// 在右的整行布局。所有设置与设置页同键同步、改动立即生效
/// 于当前弹幕。
///
/// 旧版白底错位根因：播放器对整棵视图强制
/// `.environment(\.colorScheme, .dark)`，sheet 继承了深色语义
/// 色（primary=白、secondary=浅灰），但弹窗没设
/// presentationBackground/preferredColorScheme，sheet 背景按
/// 系统浅色外观渲染成白底，于是白字白底、未选中项整片消失，
/// 只剩红色选中胶囊，看起来像内容错位到左侧一列；同时固定
/// detent 高 540 超过 iPhone 横屏屏高，sheet 被撑成全屏。
/// 修法：弹窗自带深色玻璃面板 + 显式白字（不依赖语义色），
/// sheet 背景透明、高度按屏高比例封顶，横竖屏都不全屏。

/// 面板文字色（Android PlayerTextPrimary/Secondary 原值）。
private enum DanmakuPanelStyle {
    static let primaryText = Color.white
    static let secondaryText = Color(red: 0.847, green: 0.863, blue: 0.890)
    static let cornerRadius: CGFloat = 32
}

/// 近全高透明 sheet：面板在其中居中浮动，面板外是暗色 scrim
/// （点按关闭，对齐 Android PlayerDialog）。高度取可用上限的
/// 94%，横屏不再被固定高度撑满全屏。
private struct DanmakuPanelDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        context.maxDetentValue * 0.94
    }
}

/// 深色玻璃底：真实材质模糊 + 压暗 + 白雾渐变，近似 Android
/// liquidGlassPanel（黑压底、白 20%→11%→7% 竖向雾、斜向
/// 反光、白 30% 细描边）。
private struct DanmakuPanelBackground: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color.black.opacity(0.38)
            LinearGradient(
                colors: [.white.opacity(0.20), .white.opacity(0.11),
                         .white.opacity(0.07)],
                startPoint: .top, endPoint: .bottom)
            LinearGradient(
                colors: [.white.opacity(0.14), .clear],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .environment(\.colorScheme, .dark)
    }
}

/// 浮动玻璃面板容器：限宽、圆角 32（Android
/// ContinuousPlayerPanel）、描边、投影。
private struct DanmakuGlassPanel<Content: View>: View {
    let maxWidth: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: maxWidth)
            .background { DanmakuPanelBackground() }
            .clipShape(RoundedRectangle(
                cornerRadius: DanmakuPanelStyle.cornerRadius,
                style: .continuous))
            .overlay {
                RoundedRectangle(
                    cornerRadius: DanmakuPanelStyle.cornerRadius,
                    style: .continuous)
                    .strokeBorder(Color.white.opacity(0.30), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.35), radius: 24, x: 0, y: 8)
    }
}

/// 弹窗呈现样式：透明 sheet + 暗色 scrim 点按关闭 + 面板居中。
/// 强制深色环境只是兜底，面板与文字均为显式颜色，不再出现
/// 深色语义字落在系统浅色 sheet 背景上的白底问题。
private struct DanmakuPanelSheetModifier: ViewModifier {
    /// macOS 无 detent 概念，给 sheet 一个固定尺寸。
    let macWidth: CGFloat
    let macHeight: CGFloat

    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        ZStack {
            Color.black.opacity(0.26)
                .ignoresSafeArea()
                .onTapGesture { dismiss() }
            content
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(width: macWidth, height: macHeight)
        #endif
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .presentationDetents([.custom(DanmakuPanelDetent.self)])
        .presentationBackground(.clear)
        .presentationDragIndicator(.hidden)
        .presentationContentInteraction(.scrolls)
    }
}

struct DanmakuSettingsSheet: View {
    @ObservedObject var loader: DanmakuLoader
    /// 在线搜索预填片名与当前集名。
    let title: String
    let episode: String
    @Binding var danmakuOn: Bool

    @AppStorage(HawkConfig.DANMAKU_RANDOM_COLOR) private var randomColor = false
    @AppStorage(HawkConfig.DANMAKU_FANCY) private var fancy = true
    @AppStorage(HawkConfig.DANMAKU_ICON) private var icon = true
    @AppStorage(HawkConfig.DANMAKU_SPEED) private var speed = 1.5
    @AppStorage(HawkConfig.DANMAKU_SIZE) private var sizeScale = 0.8
    @AppStorage(HawkConfig.DANMAKU_MAX_LINE) private var maxLine = 3
    @AppStorage(HawkConfig.DANMAKU_ALPHA) private var alpha = 1.0

    @State private var showSearch = false

    var body: some View {
        DanmakuGlassPanel(maxWidth: 560) {
            VStack(spacing: 0) {
                header
                // 竖屏整行放得下就完整展开；横屏高度不够时行区
                // 改为可滚动，标题行固定，全部设置项可达。
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }
                        .scrollIndicators(.hidden)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .modifier(DanmakuPanelSheetModifier(macWidth: 592, macHeight: 540))
        .sheet(isPresented: $showSearch) {
            DanmakuSearchSheet(loader: loader, title: title, episode: episode)
        }
    }

    /// 标题行（Android SheetHeaderRow）：左弹幕开关、居中标题、
    /// 右重置。
    private var header: some View {
        ZStack {
            Text("弹幕设置")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(DanmakuPanelStyle.primaryText)
            HStack {
                toggleCapsule
                Spacer()
                Button("重置") { reset() }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(DanmakuPanelStyle.primaryText)
                    .buttonStyle(.plain)
            }
        }
        .frame(minHeight: 36)
    }

    /// 弹幕开关（Android SheetToggleCapsule）：「弹幕」粗体白字 +
    /// 胶囊，开=主题色底白圆钮带主题色对勾，关=半透明底描边。
    private var toggleCapsule: some View {
        Button {
            danmakuOn.toggle()
        } label: {
            HStack(spacing: 10) {
                Text("弹幕")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(DanmakuPanelStyle.primaryText)
                ZStack(alignment: danmakuOn ? .trailing : .leading) {
                    Capsule()
                        .fill(danmakuOn
                              ? AppTheme.primary.opacity(0.92)
                              : Color.white.opacity(0.15))
                        .overlay {
                            if !danmakuOn {
                                Capsule().strokeBorder(
                                    Color.white.opacity(0.36), lineWidth: 1)
                            }
                        }
                        .frame(width: 46, height: 26)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 20, height: 20)
                        .padding(.horizontal, 3)
                        .overlay {
                            if danmakuOn {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(AppTheme.primary)
                            }
                        }
                }
                .animation(.easeInOut(duration: 0.18), value: danmakuOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("弹幕开关")
        .accessibilityValue(danmakuOn ? "开" : "关")
    }

    private var rows: some View {
        VStack(spacing: 2) {
            labelRow("在线弹幕") {
                Button {
                    showSearch = true
                } label: {
                    HStack(spacing: 6) {
                        Text(statusText)
                            .font(.system(size: 12))
                            .foregroundStyle(DanmakuPanelStyle.secondaryText)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("搜索")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(DanmakuPanelStyle.primaryText)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DanmakuPanelStyle.secondaryText)
                    }
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            labelRow("弹幕颜色") {
                HStack(spacing: 8) {
                    chip("默认", selected: !randomColor) { randomColor = false }
                    chip("随机", selected: randomColor) { randomColor = true }
                }
            }
            labelRow("花式弹幕") {
                HStack(spacing: 8) {
                    chip("开", selected: fancy) { fancy = true }
                    chip("关", selected: !fancy) { fancy = false }
                }
            }
            // 花式关时图标行置灰不可选（存值保留，对齐 Android）。
            labelRow("弹幕图标") {
                HStack(spacing: 8) {
                    chip("开", selected: icon) { icon = true }
                    chip("关", selected: !icon) { icon = false }
                }
            }
            .opacity(fancy ? 1 : 0.4)
            .allowsHitTesting(fancy)

            labelRow("弹幕速度") {
                HStack(spacing: 8) {
                    ForEach(Self.speedOptions, id: \.value) { option in
                        chip(option.title,
                             selected: abs(speed - option.value) < 0.001) {
                            speed = option.value
                        }
                    }
                }
            }
            labelRow("弹幕大小") {
                stepperContent(
                    valueText: "\(Int((sizeScale * 10).rounded()))",
                    canDecrement: sizeScale > 0.6 + 0.001,
                    canIncrement: sizeScale < 2.0 - 0.001,
                    decrement: {
                        sizeScale = max(0.6, (sizeScale * 10 - 1).rounded() / 10)
                    },
                    increment: {
                        sizeScale = min(2.0, (sizeScale * 10 + 1).rounded() / 10)
                    })
            }
            labelRow("弹幕行数") {
                stepperContent(
                    valueText: "\(maxLine)",
                    canDecrement: maxLine > 1,
                    canIncrement: maxLine < 15,
                    decrement: { maxLine = max(1, maxLine - 1) },
                    increment: { maxLine = min(15, maxLine + 1) })
            }
            labelRow("弹幕透明") {
                stepperContent(
                    valueText: "\(Int((alpha * 100).rounded()))%",
                    canDecrement: alpha > 0.1 + 0.001,
                    canIncrement: alpha < 1.0 - 0.001,
                    decrement: {
                        alpha = max(0.1, (alpha * 10 - 1).rounded() / 10)
                    },
                    increment: {
                        alpha = min(1.0, (alpha * 10 + 1).rounded() / 10)
                    })
            }
        }
        .padding(.top, 8)
    }

    private static let speedOptions: [(title: String, value: Double)] = [
        ("超慢", 2.4), ("慢", 1.8), ("适中", 1.5), ("快", 1.0),
    ]

    private var statusText: String {
        loader.status.text ?? "未加载"
    }

    /// 重置回默认（不清开关与 API，对齐 Android reset）。
    private func reset() {
        randomColor = false
        speed = 1.5
        sizeScale = 0.8
        maxLine = 3
        alpha = 1.0
        fancy = true
        icon = true
    }

    /// 标签行（Android SheetLabelRow）：左标签右对齐、右内容
    /// 占满剩余宽度。
    private func labelRow<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 16) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(DanmakuPanelStyle.secondaryText)
                .lineLimit(1)
                .frame(width: 88, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity)
        }
        .frame(minHeight: 44)
    }

    /// 选项（Android SheetChipRow/SheetButton）：无胶囊底，
    /// 选中纯白半粗、未选白灰，等宽均分整行可点。
    private func chip(_ title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15,
                              weight: selected ? .semibold : .medium))
                .foregroundStyle(selected
                                 ? DanmakuPanelStyle.primaryText
                                 : DanmakuPanelStyle.secondaryText)
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 步进器（Android SheetStepper）：左「-」、中值、右「+」。
    private func stepperContent(
        valueText: String, canDecrement: Bool, canIncrement: Bool,
        decrement: @escaping () -> Void, increment: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            stepperButton("-", enabled: canDecrement, action: decrement)
            Text(valueText)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(DanmakuPanelStyle.primaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            stepperButton("+", enabled: canIncrement, action: increment)
        }
    }

    private func stepperButton(_ symbol: String, enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(DanmakuPanelStyle.primaryText)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

/// 在线弹幕搜索：预填片名、候选列表点选加载替换当前集弹幕；
/// 切集后恢复自动匹配（手动只作用当前集，对齐 Android）。
/// 形态同设置面板：居中深色玻璃浮动面板（Android 搜索面板
/// 更宽，iOS 限宽 640、高上限 480，横屏随屏高收缩）。
struct DanmakuSearchSheet: View {
    @ObservedObject var loader: DanmakuLoader
    let title: String
    let episode: String

    @Environment(\.dismiss) private var dismiss
    @State private var keyword = ""
    @State private var results: [DanmuSearchResult] = []
    @State private var isSearching = false
    @State private var isLoadingResult = false
    @State private var message: String?
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        DanmakuGlassPanel(maxWidth: 640) {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    TextField("输入片名搜索弹幕", text: $keyword,
                              prompt: Text("输入片名搜索弹幕")
                                  .foregroundColor(
                                      DanmakuPanelStyle.secondaryText))
                        .textFieldStyle(.plain)
                        .font(.system(size: 16))
                        .foregroundStyle(DanmakuPanelStyle.primaryText)
                        .tint(.white)
                        .submitLabel(.search)
                        .onSubmit { search() }
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(
                            Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 12,
                                                 style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12,
                                             style: .continuous)
                                .strokeBorder(Color.white.opacity(0.26),
                                              lineWidth: 1)
                        }
                    Button("搜索") { search() }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DanmakuPanelStyle.primaryText)
                        .buttonStyle(.plain)
                        .disabled(isSearching || isLoadingResult)
                        .opacity(isSearching || isLoadingResult ? 0.4 : 1)
                }

                if isSearching || isLoadingResult {
                    VStack(spacing: 12) {
                        Spacer()
                        YimiPetalLoadingView(size: 44)
                        Text(isLoadingResult ? "加载弹幕中…" : "搜索中…")
                            .font(.system(size: 13))
                            .foregroundStyle(DanmakuPanelStyle.secondaryText)
                        Spacer()
                    }
                    .frame(maxHeight: .infinity)
                } else if let message {
                    VStack {
                        Spacer()
                        Text(message)
                            .font(.system(size: 14))
                            .foregroundStyle(DanmakuPanelStyle.secondaryText)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Spacer()
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(results) { result in
                                Button {
                                    load(result)
                                } label: {
                                    Text(result.displayName)
                                        .font(.system(size: 15))
                                        .foregroundStyle(
                                            DanmakuPanelStyle.primaryText)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: .infinity,
                                               minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
            .padding(24)
            .frame(maxHeight: 480)
        }
        .modifier(DanmakuPanelSheetModifier(macWidth: 672, macHeight: 512))
        .onAppear {
            if keyword.isEmpty { keyword = title }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private func search() {
        let name = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            message = "请输入片名"
            return
        }
        searchTask?.cancel()
        isSearching = true
        message = nil
        results = []
        searchTask = Task {
            do {
                let found = try await DanmakuService.searchList(
                    name: name, episode: episode)
                guard !Task.isCancelled else { return }
                isSearching = false
                results = found
                if found.isEmpty { message = "未查询到匹配弹幕" }
            } catch is CancellationError {
                isSearching = false
            } catch let failure as DanmakuService.SearchFailure {
                guard !Task.isCancelled else { return }
                isSearching = false
                message = failure.message
            } catch {
                guard !Task.isCancelled else { return }
                isSearching = false
                message = "弹幕搜索失败"
            }
        }
    }

    private func load(_ result: DanmuSearchResult) {
        searchTask?.cancel()
        isLoadingResult = true
        message = nil
        searchTask = Task {
            do {
                let items = try await DanmakuService.loadSearchResult(result)
                guard !Task.isCancelled else { return }
                isLoadingResult = false
                loader.applyManual(items)
                dismiss()
            } catch is CancellationError {
                isLoadingResult = false
            } catch let failure as DanmakuService.SearchFailure {
                guard !Task.isCancelled else { return }
                isLoadingResult = false
                message = failure.message
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingResult = false
                message = "弹幕搜索失败"
            }
        }
    }
}
