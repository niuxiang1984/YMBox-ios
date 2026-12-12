import SwiftUI
import UniformTypeIdentifiers

/// 偏好设置「徽章」组（对齐 YMBox Android PreferenceSettingsPage
/// 徽章组 + BadgeImportDialog）：徽章包选择（心悦/PPPBOOM/自定义，
/// 显示当前包与徽章数）、自定义导入（URL 拉取 / 本地 JSON 文件）。
/// 纯文字模式用户明确不要，不提供。
struct BadgeSettingsSection: View {
    @ObservedObject private var store = BadgeStore.shared
    @State private var showImport = false
    @State private var status = ""

    var body: some View {
        SectionCard(title: "徽章") {
            Menu {
                packButton(.xinyue)
                packButton(.pppboom)
                Button {
                    showImport = true
                } label: {
                    if store.pack == .custom {
                        Label("自定义…", systemImage: "checkmark")
                    } else {
                        Text("自定义…")
                    }
                }
            } label: {
                SettingsRow(
                    icon: "rosette",
                    title: "徽章包",
                    subtitle: status.isEmpty
                        ? "共 \(store.count) 枚徽章 · 播放器左下显示"
                        : status,
                    value: store.isBusy ? "加载中" : store.pack.label,
                    action: nil)
            }
            .buttonStyle(.plain)
            .disabled(store.isBusy)
            Divider().background(Color.primary.opacity(0.1))
            SettingsRow(
                icon: "square.and.arrow.down",
                title: "添加徽章",
                subtitle: store.count <= 0
                    ? "从链接或本地文件导入徽章包"
                    : "当前共 \(store.count) 枚，可重新导入",
                value: ""
            ) {
                showImport = true
            }
            Divider().background(Color.primary.opacity(0.1))
            SettingsHelpRow(
                text: "徽章按片名、集名、片源地址与实际流信息（分辨率/编码/动态范围/音频）匹配，图标在播放器左下 Logo 下方显示。心悦包随应用内置，离线可用。")
        }
        .onAppear { store.warmUp() }
        .sheet(isPresented: $showImport) {
            BadgeImportSheet()
        }
    }

    @ViewBuilder
    private func packButton(_ pack: BadgePack) -> some View {
        Button {
            select(pack)
        } label: {
            if store.pack == pack {
                Label(pack.label, systemImage: "checkmark")
            } else {
                Text(pack.label)
            }
        }
    }

    private func select(_ pack: BadgePack) {
        guard pack != store.pack else { return }
        status = "正在加载徽章包…"
        Task {
            do {
                try await BadgeStore.shared.selectPack(pack)
                status = ""
            } catch {
                status = "徽章包加载失败：\(error.localizedDescription)"
            }
        }
    }
}

/// 徽章导入弹窗（对齐 Android BadgeImportDialog：链接栏 → 读取 →
/// 预览 → 保存；本地文件右上按钮）。预览为真渲染图标。
struct BadgeImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var json = ""
    @State private var badges: [MediaBadge] = []
    @State private var previewImages: [String: PlatformImage] = [:]
    @State private var status = ""
    @State private var loading = false
    @State private var showFilePicker = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        TextField("徽章 JSON 链接", text: $urlText)
                            .textFieldStyle(.plain)
                            .font(.subheadline)
                            #if os(iOS)
                            .autocapitalization(.none)
                            .keyboardType(.URL)
                            #endif
                            .padding(10)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(8)
                        Button {
                            showFilePicker = true
                        } label: {
                            Image(systemName: "folder")
                                .font(.system(size: 18))
                                .frame(width: 40, height: 40)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("选择本地文件")
                    }
                    HStack(spacing: 12) {
                        Button("读取") { readFromURL() }
                            .disabled(loading)
                        if loading {
                            YimiPetalLoadingView(size: 20)
                        }
                        if !status.isEmpty {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    previewArea
                }
                .padding(20)
            }
            .themedPageBackground()
            .navigationTitle("添加徽章")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(badges.isEmpty || json.isEmpty || loading)
                }
            }
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [.json, .plainText, .data]
            ) { result in
                readFromFile(result)
            }
            .onAppear {
                if BadgeStore.shared.pack == .custom {
                    urlText = BadgeStore.shared.sourceURL
                }
            }
        }
    }

    @ViewBuilder
    private var previewArea: some View {
        VStack(alignment: .leading, spacing: 10) {
            if badges.isEmpty {
                Text("读取后在此预览徽章图标")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(badges.prefix(24))) { badge in
                            if let image = previewImages[badge.id] {
                                previewImage(image, name: badge.name)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                Text("共 \(badges.count) 枚徽章，保存后立即生效")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 12))
        .task(id: badges.map(\.id).joined(separator: ",")) {
            await loadPreviews()
        }
    }

    @ViewBuilder
    private func previewImage(_ image: PlatformImage,
                              name: String) -> some View {
        #if os(macOS)
        Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: 30)
            .accessibilityLabel(name)
        #else
        Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: 30)
            .accessibilityLabel(name)
        #endif
    }

    private func loadPreviews() async {
        for badge in badges.prefix(24) where previewImages[badge.id] == nil {
            guard !Task.isCancelled else { return }
            if let image = await BadgeSVGRenderer.shared.image(
                for: badge.imageURL) {
                previewImages[badge.id] = image
            }
        }
    }

    private func applyJSON(_ text: String) {
        let parsed = BadgeStore.parse(json: text)
        if parsed.isEmpty {
            badges = []
            json = ""
            status = "不是有效的徽章 JSON"
            return
        }
        json = text
        badges = parsed
        previewImages = [:]
        status = "已读取 \(parsed.count) 枚徽章"
    }

    private func readFromURL() {
        let target = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            status = "请先输入徽章 JSON 链接"
            return
        }
        loading = true
        status = ""
        Task {
            do {
                let text = try await BadgeStore.fetchJSON(urlString: target)
                applyJSON(text)
            } catch {
                badges = []
                json = ""
                status = "读取失败：\(error.localizedDescription)"
            }
            loading = false
        }
    }

    private func readFromFile(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else {
            status = "读取本地文件失败"
            return
        }
        loading = true
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            let text = try? String(contentsOf: url, encoding: .utf8)
            if scoped { url.stopAccessingSecurityScopedResource() }
            loading = false
            if let text, !text.isEmpty {
                urlText = ""
                applyJSON(text)
            } else {
                status = "读取本地文件失败"
            }
        }
    }

    private func save() {
        let savedJSON = json
        let savedURL = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        loading = true
        Task {
            do {
                try await BadgeStore.shared.importCustom(url: savedURL,
                                                        json: savedJSON)
                dismiss()
            } catch {
                status = "保存失败：\(error.localizedDescription)"
                loading = false
            }
        }
    }
}
