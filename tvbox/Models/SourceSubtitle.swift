import Foundation

/// An external subtitle advertised by a source's player response. Never persisted.
struct SourceSubtitle: Equatable, Sendable {
    let title: String
    let url: URL
    var language: String? = nil
    var headers: [String: String] = [:]
    /// 来源标注（诊断用）：源站外挂/外挂导入/在线字幕。
    var origin: String = "源站外挂"
}
