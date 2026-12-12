import SwiftUI

/// 播放器弹幕设置/在线搜索弹窗，对齐 YMBox Android DanmuSheets.kt
/// 口径，适配 iOS 玻璃 sheet 形态。所有设置与设置页同键同步、
/// 改动立即生效于当前弹幕。
struct DanmakuSettingsSheet: View {
    @ObservedObject var loader: DanmakuLoader
    /// 在线搜索预填片名与当前集名。
    let title: String
    let episode: String
    @Binding var danmakuOn: Bool

    @Environment(\.dismiss) private var dismiss
    @AppStorage(HawkConfig.DANMAKU_RANDOM_COLOR) private var randomColor = false
    @AppStorage(HawkConfig.DANMAKU_FANCY) private var fancy = true
    @AppStorage(HawkConfig.DANMAKU_ICON) private var icon = true
    @AppStorage(HawkConfig.DANMAKU_SPEED) private var speed = 1.5
    @AppStorage(HawkConfig.DANMAKU_SIZE) private var sizeScale = 0.8
    @AppStorage(HawkConfig.DANMAKU_MAX_LINE) private var maxLine = 3
    @AppStorage(HawkConfig.DANMAKU_ALPHA) private var alpha = 1.0

    @State private var showSearch = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 10) {
                        chip(title: danmakuOn ? "弹幕开" : "弹幕关",
                             selected: danmakuOn) {
                            danmakuOn.toggle()
                        }
                        Spacer()
                        Button("重置") { reset() }
                            .font(.system(size: 14, weight: .medium))
                    }

                    Button {
                        showSearch = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("在线弹幕")
                                    .font(.system(size: 15, weight: .medium))
                                Text(statusText)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("搜索")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(AppTheme.primary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    section("弹幕颜色") {
                        chip(title: "默认", selected: !randomColor) {
                            randomColor = false
                        }
                        chip(title: "随机", selected: randomColor) {
                            randomColor = true
                        }
                    }
                    section("花式弹幕") {
                        chip(title: "开", selected: fancy) { fancy = true }
                        chip(title: "关", selected: !fancy) { fancy = false }
                    }
                    // 花式关时图标行置灰不可选（存值保留，对齐 Android）。
                    section("弹幕图标") {
                        chip(title: "开", selected: icon) { icon = true }
                        chip(title: "关", selected: !icon) { icon = false }
                    }
                    .opacity(fancy ? 1 : 0.4)
                    .allowsHitTesting(fancy)

                    section("弹幕速度") {
                        ForEach(Self.speedOptions, id: \.value) { option in
                            chip(title: option.title,
                                 selected: abs(speed - option.value) < 0.001) {
                                speed = option.value
                            }
                        }
                    }

                    stepperRow(title: "弹幕大小",
                               valueText: "\(Int((sizeScale * 10).rounded()))",
                               canDecrement: sizeScale > 0.6 + 0.001,
                               canIncrement: sizeScale < 2.0 - 0.001,
                               decrement: {
                                   sizeScale = max(0.6, (sizeScale * 10 - 1).rounded() / 10)
                               },
                               increment: {
                                   sizeScale = min(2.0, (sizeScale * 10 + 1).rounded() / 10)
                               })
                    stepperRow(title: "弹幕行数",
                               valueText: "\(maxLine)",
                               canDecrement: maxLine > 1,
                               canIncrement: maxLine < 15,
                               decrement: { maxLine = max(1, maxLine - 1) },
                               increment: { maxLine = min(15, maxLine + 1) })
                    stepperRow(title: "弹幕透明",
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
                .padding(20)
            }
            .navigationTitle("弹幕设置")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showSearch) {
                DanmakuSearchSheet(loader: loader, title: title, episode: episode)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private static let speedOptions: [(title: String, value: Double)] = [
        ("超慢", 2.4), ("慢", 1.8), ("适中", 1.5), ("快", 1.0),
    ]

    private var statusText: String {
        switch loader.status {
        case .idle: return "未加载"
        case .loading: return "加载中…"
        case .loaded(let count): return "已加载 \(count) 条"
        case .empty: return "暂无弹幕"
        case .failed: return "加载失败"
        }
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

    @ViewBuilder
    private func section<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) { content() }
        }
    }

    private func chip(title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(selected ? AppTheme.primary
                                     : Color.primary.opacity(0.08),
                            in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func stepperRow(title: String, valueText: String,
                            canDecrement: Bool, canIncrement: Bool,
                            decrement: @escaping () -> Void,
                            increment: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 15, weight: .medium))
            Spacer()
            Button(action: decrement) {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 22))
            }
            .buttonStyle(.plain)
            .disabled(!canDecrement)
            .opacity(canDecrement ? 1 : 0.35)
            Text(valueText)
                .font(.system(size: 15, weight: .semibold))
                .frame(minWidth: 44)
                .multilineTextAlignment(.center)
            Button(action: increment) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 22))
            }
            .buttonStyle(.plain)
            .disabled(!canIncrement)
            .opacity(canIncrement ? 1 : 0.35)
        }
    }
}

/// 在线弹幕搜索：预填片名、候选列表点选加载替换当前集弹幕；
/// 切集后恢复自动匹配（手动只作用当前集，对齐 Android）。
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
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    TextField("输入片名搜索弹幕", text: $keyword)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit { search() }
                    Button("搜索") { search() }
                        .font(.system(size: 15, weight: .semibold))
                        .disabled(isSearching || isLoadingResult)
                }
                .padding(16)

                if isSearching || isLoadingResult {
                    YimiPetalLoadingView(size: 44)
                        .padding(.vertical, 24)
                    Text(isLoadingResult ? "加载弹幕中…" : "搜索中…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                } else if let message {
                    Spacer()
                    Text(message)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Spacer()
                } else {
                    List(results) { result in
                        Button {
                            load(result)
                        } label: {
                            Text(result.displayName)
                                .font(.system(size: 15))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("在线弹幕")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                if keyword.isEmpty { keyword = title }
            }
            .onDisappear { searchTask?.cancel() }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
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
