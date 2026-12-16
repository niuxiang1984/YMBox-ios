import SwiftUI


struct ResourceRowView: View {
    let video: Movie.Video
    let sourceName: String
    let state: ResourceCheckState?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var statusColor: Color {
        if state?.detail != nil { return AppTheme.primary }
        return state?.isComplete == true ? AppTheme.primary : .secondary
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: state?.detail != nil ? "checkmark.circle.fill" : "play.rectangle")
                .font(.title3)
                .foregroundStyle(statusColor)
                .frame(width: 32, height: 32)
                .background(statusColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 7) {
                Text(sourceName).font(.headline).foregroundStyle(.primary)
                Text(video.name).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                if ["夸克网盘", "阿里云盘", "123网盘", "百度网盘", "UC网盘"].contains(video.note) {
                    Text(video.note).font(.caption).foregroundStyle(AppTheme.primary)
                }
                Text(state?.label ?? "等待检查…")
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: state?.label)
            }
            Spacer(minLength: 0)
            if state?.detail != nil {
                Image(systemName: "chevron.right").foregroundStyle(.secondary).padding(.top, 8)
            } else if let state, case .checking = state {
                YimiPetalLoadingView(size: 20).padding(.top, 8)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(statusColor.opacity(0.15), lineWidth: 1))
    }
}
