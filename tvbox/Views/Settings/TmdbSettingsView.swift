import SwiftUI

/// TMDB 设置子页（对齐 Android ConfigTmdbPage）：启用开关、海报展示样式、
/// API Key（永久掩码，留空用内置公共 Key）、测试接口/图片、代理地址高级项。
struct TmdbSettingsView: View {
    /// 配置管理 TMDB 页签内嵌形态：不自带滚动与标题。
    var embedded: Bool = false
    @AppStorage(TmdbSettings.enableKey) private var enabled = true
    @AppStorage(TmdbSettings.posterStyleKey) private var posterStyle = 0
    @AppStorage(TmdbSettings.apiKeyKey) private var apiKey = ""
    @AppStorage(TmdbSettings.apiBaseKey) private var storedApiBase = ""
    @AppStorage(TmdbSettings.imageBaseKey) private var storedImageBase = ""
    /// 代理地址草稿：非法地址只留在输入框并红字提示，不落盘；
    /// 合法/清空才写入存储（失焦与离开页面时提交）。
    @State private var apiBaseDraft = ""
    @State private var imageBaseDraft = ""
    @AppStorage(TmdbSettings.homeCoverStyleKey) private var homeCoverStyle = 0
    @AppStorage(TmdbSettings.detailCoverStyleKey) private var detailCoverStyle = 0
    @AppStorage(TmdbSettings.preferTextlessPosterKey) private var preferTextlessPoster = true
    @AppStorage(TmdbSettings.logoLanguageKey) private var logoLanguage = 0
    @AppStorage(TmdbSettings.posterLanguageKey) private var posterLanguage = ""
    @State private var cacheCleared = false

    @State private var endpointsOpen = false
    @State private var testingApi = false
    @State private var testingImage = false
    @State private var testMessage: String?

    private let posterStyleTitles = ["固定", "随机", "轮播"]

    var body: some View {
        if embedded {
            content
        } else {
            ScrollView {
                content
                    .padding(.horizontal, 20)
                    .padding(.vertical, 24)
            }
            .themedPageBackground()
            .navigationTitle("TMDB")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    private var content: some View {
            VStack(spacing: 24) {
                SectionCard(title: "") {
                    SettingsToggleRow(
                        icon: enabled ? "sparkles.tv.fill" : "sparkles.tv",
                        title: "启用 TMDB",
                        subtitle: "海报、评分、Logo 与演职员增强",
                        isOn: $enabled
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    HStack(spacing: 16) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 16))
                            .foregroundColor(AppTheme.primary)
                            .frame(width: 24)
                        Text("海报展示样式")
                            .font(.body)
                            .foregroundColor(.primary)
                        Spacer()
                        Picker("海报展示样式", selection: $posterStyle) {
                            ForEach(posterStyleTitles.indices, id: \.self) { index in
                                Text(posterStyleTitles[index]).tag(index)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(AppTheme.primary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                // 封面取图（Rex 对齐）：首页/详情封面样式、无字海报、
                // Logo/海报语言、图片缓存清理，全部真接通选图逻辑。
                SectionCard(title: "") {
                    pickerRow(icon: "photo", title: "首页封面样式",
                              titles: ["海报", "横向背景图"], selection: $homeCoverStyle)
                    Divider().background(Color.primary.opacity(0.1))
                    pickerRow(icon: "rectangle.on.rectangle", title: "详情封面样式",
                              titles: ["海报", "横向背景图"], selection: $detailCoverStyle)
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "textformat",
                        title: "优先使用 TMDB 高清无字海报",
                        subtitle: "海报本身无字，片名以 Logo 叠加",
                        isOn: $preferTextlessPoster
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    pickerRow(icon: "character.bubble", title: "Logo 语言",
                              titles: ["跟随元数据语言", "影片原语言"], selection: $logoLanguage)
                    Divider().background(Color.primary.opacity(0.1))
                    HStack(spacing: 16) {
                        Image(systemName: "globe")
                            .font(.system(size: 16))
                            .foregroundColor(AppTheme.primary)
                            .frame(width: 24)
                        Text("海报语言")
                            .font(.body)
                            .foregroundColor(.primary)
                        Spacer()
                        Picker("海报语言", selection: $posterLanguage) {
                            Text("跟随默认").tag("")
                            Text("中文").tag("zh")
                            Text("英文").tag("en")
                            Text("日文").tag("ja")
                            Text("韩文").tag("ko")
                            Text("无字").tag("null")
                        }
                        .pickerStyle(.menu)
                        .tint(AppTheme.primary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "trash",
                        title: "清理图片缓存",
                        subtitle: "含海报/Logo 选图缓存，清理后重新选图",
                        value: cacheCleared ? "已清理" : ""
                    ) {
                        TmdbService.clearImageCache()
                        cacheCleared = true
                    }
                }

                SectionCard(title: "") {
                    // Key 永久掩码，不提供“眼睛”按钮，界面上看不到明文（同 Android）。
                    VStack(alignment: .leading, spacing: 6) {
                        Text("API Key")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        HStack(spacing: 8) {
                            SecureField("内置公共 Key，可能失效", text: $apiKey)
                                .textFieldStyle(.plain)
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                            if !apiKey.isEmpty {
                                Button {
                                    apiKey = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("清除 API Key")
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.primary.opacity(0.06))
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    Divider().background(Color.primary.opacity(0.1))
                    HStack(spacing: 12) {
                        testButton(
                            title: testingApi ? "测试中…" : "测试接口",
                            loading: testingApi
                        ) {
                            testingApi = true
                            testMessage = nil
                            Task {
                                let ok = await TmdbService.shared.testApi()
                                testingApi = false
                                testMessage = ok
                                    ? "接口测试通过"
                                    : "接口测试失败，请检查 API Key 与代理地址"
                            }
                        }
                        testButton(
                            title: testingImage ? "测试中…" : "测试图片",
                            loading: testingImage
                        ) {
                            testingImage = true
                            testMessage = nil
                            Task {
                                let ok = await TmdbService.shared.testImage()
                                testingImage = false
                                testMessage = ok
                                    ? "图片测试通过"
                                    : "图片测试失败，请检查图片代理地址"
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    if let testMessage {
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsHelpRow(text: testMessage)
                    }
                }

                SectionCard(title: "") {
                    SettingsRow(
                        icon: "network",
                        title: "代理地址",
                        subtitle: "默认走官方线路，需要时展开修改",
                        value: endpointsOpen ? "收起" : "展开"
                    ) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            endpointsOpen.toggle()
                        }
                    }
                    if endpointsOpen {
                        Divider().background(Color.primary.opacity(0.1))
                        endpointField(
                            label: "API 代理地址",
                            text: $apiBaseDraft,
                            invalid: !apiBaseDraft.isEmpty && !TmdbSettings.isValidBase(apiBaseDraft)
                        )
                        Divider().background(Color.primary.opacity(0.1))
                        endpointField(
                            label: "图片代理地址",
                            text: $imageBaseDraft,
                            invalid: !imageBaseDraft.isEmpty && !TmdbSettings.isValidBase(imageBaseDraft)
                        )
                    }
                }
            }
        .onAppear {
            apiBaseDraft = storedApiBase
            imageBaseDraft = storedImageBase
        }
        .onDisappear {
            commitEndpointDrafts()
        }
    }

    /// 提交代理草稿：空或合法才落盘，非法保留旧存储值
    /// （请求侧另有回退官方的兜底）。
    private func commitEndpointDrafts() {
        let api = TmdbSettings.normalizeBase(apiBaseDraft)
        if api.isEmpty || TmdbSettings.isValidBase(api) {
            storedApiBase = api
        }
        let image = TmdbSettings.normalizeBase(imageBaseDraft)
        if image.isEmpty || TmdbSettings.isValidBase(image) {
            storedImageBase = image
        }
    }

    private func pickerRow(icon: String, title: String, titles: [String],
                           selection: Binding<Int>) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(AppTheme.primary)
                .frame(width: 24)
            Text(title)
                .font(.body)
                .foregroundColor(.primary)
            Spacer()
            Picker(title, selection: selection) {
                ForEach(titles.indices, id: \.self) { index in
                    Text(titles[index]).tag(index)
                }
            }
            .pickerStyle(.menu)
            .tint(AppTheme.primary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func testButton(title: String, loading: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if loading {
                    YimiPetalLoadingView(size: 32)
                        .controlSize(.small)
                }
                Text(title)
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(AppTheme.primary.opacity(0.14))
            )
            .foregroundColor(AppTheme.primary)
        }
        .buttonStyle(.plain)
        .disabled(loading)
    }

    private func endpointField(label: String, text: Binding<String>, invalid: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.subheadline)
                .foregroundColor(.secondary)
            TextField("选填，未填则使用默认", text: text)
                .textFieldStyle(.plain)
                .onSubmit { commitEndpointDrafts() }
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.primary.opacity(0.06))
                )
            if invalid {
                Text("地址无效,请填写 http/https 开头的完整地址")
                    .font(.caption)
                    .foregroundColor(AppTheme.primary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
