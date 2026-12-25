import SwiftUI

/// 在线字幕搜索面板（借鉴 Arcane 形态：片名搜索、双源结果、
/// 点按下载加载；迅雷免 token，assrt 填 token 后参与）。
struct OnlineSubtitlePanel: View {
    let initialQuery: String
    var onLoaded: (URL, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(HawkConfig.ASSRT_TOKEN) private var assrtToken = ""
    @State private var query = ""
    @State private var candidates: [OnlineSubtitleCandidate] = []
    @State private var isSearching = false
    @State private var downloadingID: String?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("输入片名或文件名搜索字幕", text: $query)
                            .autocorrectionDisabled()
                        Button("搜索") { search() }
                            .disabled(isSearching
                                      || query.trimmingCharacters(
                                        in: .whitespaces).isEmpty)
                    }
                    TextField("assrt token（可选，填后双源搜索）",
                              text: $assrtToken)
                        .autocorrectionDisabled()
                }
                if isSearching {
                    HStack {
                        ProgressView()
                        Text("正在搜索字幕…")
                    }
                } else if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                }
                ForEach(candidates) { candidate in
                    Button {
                        download(candidate)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(candidate.title)
                                    .lineLimit(2)
                                Text([candidate.source, candidate.language]
                                    .filter { !$0.isEmpty }
                                    .joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if downloadingID == candidate.id {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(downloadingID != nil)
                }
            }
            .navigationTitle("在线字幕")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { GlassToolbarText(title: "关闭") }.buttonStyle(.plain)
                }
            }
            .onAppear {
                if query.isEmpty { query = initialQuery }
                if candidates.isEmpty { search() }
            }
        }
    }

    private func search() {
        isSearching = true
        message = nil
        let keyword = query
        let token = assrtToken
        Task {
            let results = await OnlineSubtitleService.search(
                query: keyword, assrtToken: token)
            await MainActor.run {
                candidates = results
                isSearching = false
                message = results.isEmpty ? "没有找到字幕" : nil
            }
        }
    }

    private func download(_ candidate: OnlineSubtitleCandidate) {
        downloadingID = candidate.id
        message = nil
        let token = assrtToken
        Task {
            do {
                let file = try await OnlineSubtitleService.download(
                    candidate, assrtToken: token)
                await MainActor.run {
                    downloadingID = nil
                    onLoaded(file, candidate.title)
                    dismiss()
                }
            } catch let error as OnlineSubtitleService.ServiceError {
                await MainActor.run {
                    downloadingID = nil
                    message = error.message
                }
            } catch {
                await MainActor.run {
                    downloadingID = nil
                    message = "字幕下载失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
