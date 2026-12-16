import Foundation
import SwiftUI
import Combine

/// 直播 ViewModel（对齐 Android LivePlayViewModel 行为口径）。
@MainActor
class LiveViewModel: ObservableObject {
    /// 全部频道分组。
    @Published var channelGroups: [LiveChannelGroup] = []
    /// 当前播放分组索引。
    @Published var selectedGroupIndex: Int = 0
    /// 当前播放频道索引（相对于当前分组）。
    @Published var selectedChannelIndex: Int = 0
    /// 当前播放频道。
    @Published var currentChannel: LiveChannelItem?
    /// 当前频道节目单。
    @Published var epgList: [Epginfo] = []
    /// EPG 是否加载中。
    @Published var isEpgLoading = false
    /// 已展开的分组索引集合（频道列表折叠形态）。
    @Published var expandedGroups: Set<Int> = []
    /// 已解锁的加密分组名集合。
    @Published var unlockedGroups: Set<String> = []

    private var cancellables: Set<AnyCancellable> = []
    private var epgTask: Task<Void, Never>?
    /// 是否已按上次观看恢复过频道（只恢复一次，避免配置刷新跳台）。
    private var didRestoreLastChannel = false

    init() {
        // 解锁状态仅本次页面会话有效（对齐 Android），不持久化。
        bindLiveChannelGroups()
    }

    /// 加载直播频道（数据由 ApiConfig 订阅推送，这里仅触发一次同步）。
    func loadChannels() {
        applyChannelGroups(ApiConfig.shared.liveChannelGroupList)
    }

    // MARK: - 分组展开 / 解锁

    func isExpanded(_ groupIndex: Int) -> Bool { expandedGroups.contains(groupIndex) }

    func toggleGroup(_ groupIndex: Int) {
        if expandedGroups.contains(groupIndex) {
            expandedGroups.remove(groupIndex)
        } else {
            expandedGroups.insert(groupIndex)
        }
    }

    /// 分组是否需要密码（加密且未解锁）。
    func needsPassword(_ group: LiveChannelGroup) -> Bool {
        group.isPassword && !unlockedGroups.contains(group.groupName)
    }

    /// 校验分组密码，正确则解锁并持久化。
    @discardableResult
    func unlock(group: LiveChannelGroup, password: String) -> Bool {
        guard password == group.groupPassword else { return false }
        unlockedGroups.insert(group.groupName)
        expandedGroups.insert(group.groupIndex)
        return true
    }

    // MARK: - 选台

    /// 选择频道（回写分组/频道索引并记忆上次观看）。
    func selectChannel(groupIndex: Int, channelIndex: Int) {
        guard channelGroups.indices.contains(groupIndex),
              channelGroups[groupIndex].channels.indices.contains(channelIndex)
        else { return }
        selectedGroupIndex = groupIndex
        selectedChannelIndex = channelIndex
        expandedGroups.insert(groupIndex)
        let channel = channelGroups[groupIndex].channels[channelIndex]
        currentChannel = channel
        UserDefaults.standard.set(
            "\(channelGroups[groupIndex].groupName)@@\(channel.channelName)",
            forKey: HawkConfig.LIVE_LAST_CHANNEL
        )
        loadEPG(for: channel)
    }

    /// 兼容旧调用：按频道对象定位后选台。
    func selectChannel(_ channel: LiveChannelItem) {
        for (groupIndex, group) in channelGroups.enumerated() {
            if let channelIndex = group.channels.firstIndex(where: { $0.id == channel.id }) {
                selectChannel(groupIndex: groupIndex, channelIndex: channelIndex)
                return
            }
        }
        currentChannel = channel
        loadEPG(for: channel)
    }

    /// 上一个频道（跨组与否由「跨选分类」设置决定，加密未解锁分组跳过）。
    func previousChannel(crossGroup: Bool) {
        moveChannel(direction: -1, crossGroup: crossGroup)
    }

    /// 下一个频道。
    func nextChannel(crossGroup: Bool) {
        moveChannel(direction: 1, crossGroup: crossGroup)
    }

    private func moveChannel(direction: Int, crossGroup: Bool) {
        guard !channelGroups.isEmpty else { return }
        var groupIndex = selectedGroupIndex
        var channelIndex = selectedChannelIndex + direction
        if channelIndex < 0 || channelIndex >= channelGroups[groupIndex].channels.count {
            if crossGroup {
                // 跨组循环，跳过未解锁的加密分组。
                var steps = 0
                repeat {
                    groupIndex = (groupIndex + direction + channelGroups.count) % channelGroups.count
                    steps += 1
                } while steps < channelGroups.count
                    && (needsPassword(channelGroups[groupIndex])
                        || channelGroups[groupIndex].channels.isEmpty)
                    && groupIndex != selectedGroupIndex
                channelIndex = direction > 0
                    ? 0 : channelGroups[groupIndex].channels.count - 1
            } else {
                // 组内循环。
                let count = channelGroups[groupIndex].channels.count
                guard count > 0 else { return }
                channelIndex = (channelIndex + count) % count
            }
        }
        selectChannel(groupIndex: groupIndex, channelIndex: channelIndex)
    }

    // MARK: - 线路

    /// 轮换下一条线路。
    func switchSource() {
        currentChannel?.nextSource()
    }

    /// 直选线路。
    func selectSource(_ index: Int) {
        guard var channel = currentChannel,
              channel.channelUrls.indices.contains(index) else { return }
        channel.sourceIndex = index
        currentChannel = channel
    }

    /// 当前分组频道列表。
    var currentChannels: [LiveChannelItem] {
        guard channelGroups.indices.contains(selectedGroupIndex) else { return [] }
        return channelGroups[selectedGroupIndex].channels
    }

    /// 当前分组名。
    var currentGroupName: String {
        guard channelGroups.indices.contains(selectedGroupIndex) else { return "" }
        return channelGroups[selectedGroupIndex].groupName
    }

    // MARK: - EPG

    /// 当前播出节目。
    var currentEpg: Epginfo? { epgList.first { $0.isLive } }

    /// 下一个节目。
    var nextEpg: Epginfo? {
        guard let current = currentEpg,
              let index = epgList.firstIndex(of: current),
              index + 1 < epgList.count else { return nil }
        return epgList[index + 1]
    }

    private func loadEPG(for channel: LiveChannelItem) {
        epgTask?.cancel()
        epgList = []
        // 源自带地址逐个试，全局兜底由服务追加；源无 EPG 时
        // 也要走一遍，全局设置可能有地址。
        let templates = ApiConfig.shared.liveEpgAddresses
        isEpgLoading = true
        epgTask = Task { [weak self] in
            let list = await LiveEpgService.shared.fetchEpg(templates: templates, channel: channel)
            guard !Task.isCancelled else { return }
            self?.isEpgLoading = false
            // 切台后丢弃过期结果。
            guard self?.currentChannel?.id == channel.id else { return }
            self?.epgList = list
        }
    }

    // MARK: - 数据绑定

    private func bindLiveChannelGroups() {
        ApiConfig.shared.$liveChannelGroupList
            .sink { [weak self] groups in
                self?.applyChannelGroups(groups)
            }
            .store(in: &cancellables)
    }

    private func applyChannelGroups(_ groups: [LiveChannelGroup]) {
        let previousChannelId = currentChannel?.id
        let previousSourceIndex = currentChannel?.sourceIndex ?? 0
        channelGroups = groups

        guard !groups.isEmpty else {
            selectedGroupIndex = 0
            selectedChannelIndex = 0
            currentChannel = nil
            epgList = []
            return
        }

        // 配置刷新保持当前台与线路。
        if let previousChannelId,
           let located = locateChannel(withId: previousChannelId, in: groups) {
            selectedGroupIndex = located.groupIndex
            selectedChannelIndex = located.channelIndex
            var channel = groups[located.groupIndex].channels[located.channelIndex]
            if channel.channelUrls.indices.contains(previousSourceIndex) {
                channel.sourceIndex = previousSourceIndex
            }
            currentChannel = channel
            expandedGroups.insert(located.groupIndex)
            return
        }

        // 首次进入恢复上次观看频道。
        if !didRestoreLastChannel {
            didRestoreLastChannel = true
            if let last = UserDefaults.standard.string(forKey: HawkConfig.LIVE_LAST_CHANNEL),
               let located = locateLastChannel(last, in: groups),
               !needsPassword(groups[located.groupIndex]) {
                selectChannel(groupIndex: located.groupIndex, channelIndex: located.channelIndex)
                return
            }
        }

        // 其次台名包含 CCTV1 的未锁定频道（对齐 Android 默认频道规则）。
        for (groupIndex, group) in groups.enumerated() where !needsPassword(group) {
            if let channelIndex = group.channels.firstIndex(where: {
                $0.channelName.uppercased().contains("CCTV1")
            }) {
                selectChannel(groupIndex: groupIndex, channelIndex: channelIndex)
                return
            }
        }
        // 默认第一组（加密未解锁则找第一个可进分组）第一台。
        let groupIndex = groups.firstIndex { !needsPassword($0) && !$0.channels.isEmpty } ?? 0
        guard groups[groupIndex].channels.indices.contains(0) else {
            selectedGroupIndex = groupIndex
            selectedChannelIndex = 0
            currentChannel = nil
            return
        }
        selectChannel(groupIndex: groupIndex, channelIndex: 0)
    }

    private func locateLastChannel(
        _ stored: String,
        in groups: [LiveChannelGroup]
    ) -> (groupIndex: Int, channelIndex: Int)? {
        let parts = stored.components(separatedBy: "@@")
        guard parts.count == 2 else { return nil }
        for (groupIndex, group) in groups.enumerated() where group.groupName == parts[0] {
            if let channelIndex = group.channels.firstIndex(where: { $0.channelName == parts[1] }) {
                return (groupIndex, channelIndex)
            }
        }
        return nil
    }

    private func locateChannel(
        withId channelId: String,
        in groups: [LiveChannelGroup]
    ) -> (groupIndex: Int, channelIndex: Int)? {
        for (groupIndex, group) in groups.enumerated() {
            if let channelIndex = group.channels.firstIndex(where: { $0.id == channelId }) {
                return (groupIndex, channelIndex)
            }
        }
        return nil
    }
}

// 安全数组下标访问
extension Collection {
    /// 安全下标读取，越界时返回 `nil`。
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
