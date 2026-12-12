import SwiftUI

/// TMDB 设置子页（对齐 Android ConfigTmdbPage）：启用开关、海报展示样式、
/// API Key（永久掩码，留空用内置公共 Key）、测试接口/图片、代理地址高级项。
struct TmdbSettingsView: View {
    @AppStorage(TmdbSettings.enableKey) private var enabled = true
    @AppStorage(TmdbSettings.posterStyleKey) private var posterStyle = 0
    @AppStorage(TmdbSettings.apiKeyKey) private var apiKey = ""
    @AppStorage(TmdbSettings.apiBaseKey) private var apiBase = ""
    @AppStorage(TmdbSettings.imageBaseKey) private var imageBase = ""

    @State private var endpointsOpen = false
    @State private var testingApi = false
    @State private var testingImage = false
    @State private var testMessage: String?

    private let posterStyleTitles = ["固定", "随机", "轮播"]

    var body: some View {
        ScrollView {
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
                            .foregroundColor(.orange)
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
                            text: $apiBase,
                            invalid: !apiBase.isEmpty && !TmdbSettings.isValidBase(apiBase)
                        )
                        Divider().background(Color.primary.opacity(0.1))
                        endpointField(
                            label: "图片代理地址",
                            text: $imageBase,
                            invalid: !imageBase.isEmpty && !TmdbSettings.isValidBase(imageBase)
                        )
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .themedPageBackground()
        .navigationTitle("TMDB")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func testButton(title: String, loading: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if loading {
                    ProgressView()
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
                    .foregroundColor(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
