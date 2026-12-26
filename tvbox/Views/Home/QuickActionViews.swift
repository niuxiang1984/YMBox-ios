import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

// MARK: - 网盘推送

/// 网盘推送（形态借 ReelFlow，自写实现）：粘贴分享链接/文案，
/// 自动识别网盘与提取码，复用当前接口配置中心凭据经内置
/// 网盘聚合站解析（夸克/UC/百度/123 原生 detail），解析出
/// 剧集后进详情页播放。阿里/115/天翼暂无原生 detail，
/// 识别后明确提示经站点搜索进入，不假装可推。
struct CloudDrivePushView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var password = ""
    @State private var isParsing = false
    @State private var errorMessage: String?
    @State private var history: [CloudPushHistoryEntry] = CloudPushHistoryStore.load()
    @State private var pushedVideo: Movie.Video?
    @State private var pushedInfo: VodInfo?

    private var parsed: CloudShareLink? { CloudShareLink.parse(input) }
    private var effectivePassword: String {
        let manual = password.trimmingCharacters(in: .whitespaces)
        return manual.isEmpty ? (parsed?.password ?? "") : manual
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    inputCard
                    historySection
                }
                .padding(16)
            }
            .themedPageBackground()
            .navigationTitle("网盘推送")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("关闭") }
                }
            }
            .navigationDestination(isPresented: Binding(
                get: { pushedVideo != nil },
                set: { if !$0 { pushedVideo = nil; pushedInfo = nil } }
            )) {
                if let pushedVideo {
                    DetailView(video: pushedVideo, initialInfo: pushedInfo)
                }
            }
            .alert("网盘推送", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好") { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("输入网盘分享链接")
                    .font(.system(size: 17, weight: .semibold))
                Text("自动识别链接与提取码，复用当前接口配置中心凭据解析")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            TextEditor(text: $input)
                .font(.system(size: 15))
                .frame(minHeight: 76)
                .padding(8)
                .background(Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 14))
                .overlay(alignment: .topLeading) {
                    if input.isEmpty {
                        Text("粘贴夸克、UC、百度、123 等分享链接或分享文案…")
                            .font(.system(size: 15)).foregroundStyle(.secondary)
                            .padding(.horizontal, 13).padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
            HStack(spacing: 12) {
                #if os(iOS)
                Button {
                    if let text = UIPasteboard.general.string, !text.isEmpty {
                        input = text
                    }
                } label: {
                    Label("粘贴链接", systemImage: "doc.on.clipboard")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14).frame(height: 38)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                #endif
                if !input.isEmpty {
                    Button("清空") { input = ""; password = "" }
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                }
                Spacer()
                if let parsed {
                    Text(parsed.providerTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(AppTheme.primary, in: Capsule())
                }
            }
            HStack(spacing: 12) {
                Text("提取码").font(.system(size: 15))
                TextField(parsed?.password.isEmpty == false ? parsed!.password : "可选",
                          text: $password)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12).frame(height: 40)
                    .frame(maxWidth: 180)
                    .background(Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 12))
                    #if os(iOS)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    #endif
                Spacer()
            }
            if let parsed, parsed.isSupported {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(AppTheme.primary)
                    Text("复用当前接口配置中心 \(parsed.providerTitle) 凭据解析")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
            } else if let parsed {
                Text("\(parsed.providerTitle) 暂不支持直推，请经站点搜索进入该资源。")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Button { parse() } label: {
                HStack(spacing: 8) {
                    if isParsing {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "play.fill")
                    }
                    Text(isParsing ? "解析中…" : "解析网盘内容")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: 52)
                .background(canParse ? AppTheme.primary : Color.secondary.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .disabled(!canParse || isParsing)
        }
        .padding(16)
        .background(Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 24))
    }

    private var canParse: Bool { parsed?.isSupported == true }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("推送历史").font(.system(size: 17, weight: .semibold))
                Spacer()
                if !history.isEmpty {
                    Button("清空") {
                        history = []
                        CloudPushHistoryStore.save(history)
                    }
                    .font(.system(size: 14)).foregroundStyle(AppTheme.primary)
                    .buttonStyle(.plain)
                }
            }
            if history.isEmpty {
                Text("暂无推送历史")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            ForEach(history) { entry in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.url)
                            .font(.system(size: 14)).lineLimit(1)
                        Text("\(entry.providerTitle) · \(entry.fileCount) 个文件")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        history.removeAll { $0.id == entry.id }
                        CloudPushHistoryStore.save(history)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(14)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 18))
                .contentShape(Rectangle())
                .onTapGesture {
                    input = entry.url
                    password = entry.password
                }
            }
        }
    }

    private func parse() {
        guard let link = parsed, link.isSupported, !isParsing else { return }
        isParsing = true
        let pwd = effectivePassword
        Task {
            defer { isParsing = false }
            do {
                let vodId = try link.vodId(password: pwd)
                // 改路由（2026-12-26）：优先接口网盘聚合蜘蛛
                // （cloudpan/mypan/网盘聚合名），detail/player 全走
                // 蜘蛛自带轮换 cookie；自有 cloud-pan 绕开轮换是
                // 31004 结构性候选（ReelFlow 全委托猫源）。蜘蛛
                // detail 入参先试同形态 base64 payload，mypan 再试
                // 分享链接原文；任一出线路即用该站，无聚合站或全
                // 失败才回退内置自有站。
                var resolved: (SourceBean, VodInfo)?
                let candidates = await MainActor.run {
                    ApiConfig.shared.sourceBeanList.filter { bean in
                        bean.key != SourceBean.cloudPanKey && bean.type == 3
                            && (bean.api == "/spider/cloudpan/3"
                                || bean.api == "/spider/mypan/3"
                                || bean.name.contains("网盘聚合")
                                || bean.name.contains("我的网盘"))
                    }
                }
                for bean in candidates where resolved == nil {
                    var ids = [vodId]
                    if bean.api == "/spider/mypan/3" { ids.append(link.url) }
                    for candidateId in ids where resolved == nil {
                        if let info = try? await SourceService.shared.getDetail(
                            sourceBean: bean, vodId: candidateId,
                            verifyResource: true),
                           !info.playFlags.isEmpty {
                            resolved = (bean, info)
                            CrashLogStore.breadcrumb(
                                "网盘推送走接口聚合蜘蛛 key=\(bean.key) api=\(bean.api) id形态=\(candidateId == vodId ? "payload" : "链接原文") 线路\(info.playFlags.count)")
                        }
                    }
                }
                if resolved == nil {
                    CrashLogStore.breadcrumb(
                        "网盘推送无聚合蜘蛛可用（候选\(candidates.count)站），回退自有cloud-pan")
                }
                let video = Movie.Video(
                    id: vodId, name: "网盘推送",
                    sourceKey: resolved?.0.key ?? SourceBean.cloudPanKey)
                let builtinInfo = resolved == nil
                    ? try await SourceService.shared.getDetail(
                        sourceBean: .cloudPan, vodId: vodId,
                        verifyResource: true)
                    : nil
                guard let info = resolved?.1 ?? builtinInfo,
                      !info.playFlags.isEmpty else {
                    errorMessage = "未解析出可播放文件，请确认链接有效、提取码正确，且配置中心已配该网盘凭据。"
                    return
                }
                let count = info.playUrlMap.values.map(\.count).max() ?? 0
                history.removeAll { $0.url == link.url }
                history.insert(CloudPushHistoryEntry(
                    url: link.url, password: pwd,
                    providerTitle: link.providerTitle, fileCount: count), at: 0)
                history = Array(history.prefix(30))
                CloudPushHistoryStore.save(history)
                pushedInfo = info
                pushedVideo = video
            } catch {
                errorMessage = "解析失败：\(error.localizedDescription)"
            }
        }
    }
}

/// 分享链接识别：域名定 provider，文案抽提取码。
struct CloudShareLink {
    let provider: String
    let providerTitle: String
    let url: String
    let password: String
    /// 内置聚合站原生 detail 支持的四家。
    var isSupported: Bool { ["quark", "uc", "baidu", "123"].contains(provider) }

    static func parse(_ raw: String) -> CloudShareLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              let regex = try? NSRegularExpression(pattern: #"https?://[^\s，。；、）)]+"#),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        var url = String(text[range])
        while let last = url.last, ".,;:!?".contains(last) { url.removeLast() }
        guard let host = URL(string: url)?.host?.lowercased() else { return nil }
        let provider: (String, String)?
        switch host {
        case "pan.quark.cn": provider = ("quark", "夸克网盘")
        case "drive.uc.cn", "fast.uc.cn", "drive.ucweb.com": provider = ("uc", "UC网盘")
        case "pan.baidu.com": provider = ("baidu", "百度网盘")
        case "123pan.com", "www.123pan.com", "123684.com", "www.123684.com",
             "123865.com", "www.123865.com": provider = ("123", "123网盘")
        case "www.aliyundrive.com", "www.alipan.com", "alipan.com", "aliyundrive.com":
            provider = ("aliyun", "阿里云盘")
        case "115.com", "115cdn.com", "anxia.com": provider = ("115", "115网盘")
        case "cloud.189.cn": provider = ("tianyi", "天翼云盘")
        default: provider = nil
        }
        guard let provider else { return nil }
        var password = URLComponents(string: url)?.queryItems?
            .first(where: { $0.name == "pwd" })?.value ?? ""
        if password.isEmpty,
           let codeRegex = try? NSRegularExpression(
            pattern: #"(?:提取码|密码|pwd)[:：\s]*([A-Za-z0-9]{4,8})"#),
           let codeMatch = codeRegex.firstMatch(
            in: text, range: NSRange(text.startIndex..., in: text)),
           let codeRange = Range(codeMatch.range(at: 1), in: text) {
            password = String(text[codeRange])
        }
        return CloudShareLink(provider: provider.0, providerTitle: provider.1,
                              url: url, password: password)
    }

    /// 内置聚合站 vod_id：base64url(JSON{provider,url,password,note,image})。
    func vodId(password: String) throws -> String {
        var shareURL = url
        if !password.isEmpty, !shareURL.contains("pwd=") {
            shareURL += (shareURL.contains("?") ? "&" : "?") + "pwd=\(password)"
        }
        let payload: [String: String] = [
            "provider": provider, "url": shareURL, "password": password,
            "note": "网盘推送", "image": ""
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct CloudPushHistoryEntry: Codable, Identifiable {
    var id: String { url }
    let url: String
    let password: String
    let providerTitle: String
    let fileCount: Int
}

enum CloudPushHistoryStore {
    private static let key = "cloud_push_history"
    static func load() -> [CloudPushHistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode(
                [CloudPushHistoryEntry].self, from: data) else { return [] }
        return entries
    }
    static func save(_ entries: [CloudPushHistoryEntry]) {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - 本地视频

/// 本地视频：文件导入拷贝进下载库，列表播放/删除复用
/// 下载库链（OfflinePlaybackView）。
struct LocalVideoView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = OfflineDownloadManager.shared
    @State private var showingPicker = false
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var playingItem: OfflineDownload?

    private var localItems: [OfflineDownload] {
        manager.downloads.filter(\.isLocalImport)
    }

    var body: some View {
        NavigationStack {
            Group {
                if localItems.isEmpty {
                    ContentUnavailableView(
                        "还没有本地视频", systemImage: "film",
                        description: Text("点右上角导入，选择设备上的视频文件即可播放。"))
                } else {
                    List {
                        ForEach(localItems) { item in
                            HStack(spacing: 12) {
                                Image(systemName: "film")
                                    .foregroundStyle(AppTheme.primary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).lineLimit(2)
                                    Text(ByteCountFormatter.string(
                                        fromByteCount: item.receivedBytes,
                                        countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if manager.localURL(for: item) != nil {
                                    Button { playingItem = item } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "play.fill")
                                            Text("播放")
                                        }
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 72, height: 32)
                                        .background(AppTheme.primary, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if manager.localURL(for: item) != nil {
                                    playingItem = item
                                }
                            }
                            .swipeActions {
                                Button("删除", role: .destructive) {
                                    Task { try? await manager.remove(item.id) }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .themedPageBackground()
            .navigationTitle("本地视频")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("关闭") }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingPicker = true
                    } label: {
                        if isImporting { ProgressView() }
                        else { Text("导入") }
                    }
                    .disabled(isImporting)
                }
            }
            #if os(iOS)
            .sheet(isPresented: $showingPicker) {
                LocalVideoDocumentPicker { urls in
                    showingPicker = false
                    guard !urls.isEmpty else { return }
                    isImporting = true
                    Task {
                        defer { isImporting = false }
                        do {
                            let count = try await manager.importLocalFiles(at: urls)
                            if count == 0 {
                                errorMessage = "所选文件不是支持的视频格式。"
                            }
                        } catch {
                            errorMessage = "导入失败，请检查磁盘空间后重试。"
                        }
                    }
                }
            }
            #endif
            .navigationDestination(isPresented: Binding(
                get: { playingItem != nil },
                set: { if !$0 { playingItem = nil } }
            )) {
                if let playingItem {
                    OfflinePlaybackView(queue: OfflinePlaybackQueue.make(
                        from: manager.downloads, startingAt: playingItem,
                        localURL: { manager.localURL(for: $0) }))
                }
            }
            .alert("本地视频", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好") { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }
}

#if os(iOS)
/// 视频文件选择器：UIKit 版（fileImporter 真机无反应前科），
/// asCopy=false 直接拷贝，避免 GB 文件双倍落盘。
struct LocalVideoDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.movie, .video]
        for ext in ["mkv", "flv", "ts", "webm", "avi", "wmv", "rmvb", "m2ts"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types, asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true
        return picker
    }
    func updateUIViewController(
        _ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]) { onPick(urls) }
        func documentPickerWasCancelled(
            _ controller: UIDocumentPickerViewController) { onPick([]) }
    }
}
#endif
