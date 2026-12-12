import SwiftUI

/// 通讯录 Tab —— 服务端好友系统为主,本机常用联系人为辅。
/// 未登录:仅本机联系人与发起聊天;已登录:多「我的好友」「查找」入口。
struct ContactsTab: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var store = CommonContactsStore.shared

    @State private var friends: [FriendsAPI.Friend] = []
    @State private var loadingFriends = false
    @State private var findQuery: String?
    @State private var showFindFriends = false
    @State private var dmPrefill = ""
    @State private var dmPrefillName = ""
    @State private var showNewDM = false

    // 微信式开聊:点好友行/头像 → 建立(或复用)加密会话 → 直接进聊天页
    @State private var dmBusyUserId: Int?
    @State private var dmProgress: String?
    @State private var dmError: String?

    var body: some View {
        NavigationStack {
            List {
                if appState.isLoggedIn {
                    // 我的账号
                    Section("我的账号") {
                        NavigationLink {
                            MeAccountView()
                        } label: {
                            HStack(spacing: 12) {
                                UserAvatar(userId: appState.userId ?? 0,
                                           label: appState.displayName,
                                           hasAvatar: appState.avatarUpdatedAt != nil,
                                           size: 44)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(appState.displayName)
                                        .font(.body)
                                    Text("账号 \(appState.userHandle ?? "—")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    // 服务端好友(数据源 = /api/friends)
                    Section("我的好友") {
                        if loadingFriends {
                            HStack { Spacer(); ProgressView(); Spacer() }
                        } else if friends.isEmpty {
                            HStack {
                                Text("还没有好友,点右上角「+ → 查找」添加")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                        }
                        ForEach(friends) { f in
                            friendRow(f)
                        }
                        .onDelete { deleteFriends(at: $0) }
                    }
                }

                // 本机常用联系人(离线可用,仅本机存储)
                if !store.contacts.isEmpty {
                    Section("常用联系人(本机)") {
                        ForEach(store.contacts) { c in
                            HStack(spacing: 12) {
                                Button {
                                    startChat(userId: c.userId, name: c.name)
                                } label: {
                                    HStack(spacing: 12) {
                                        ChatAvatar(label: c.name, isGroup: false)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(c.name)
                                            Text("ID \(c.userId)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                        if dmBusyUserId == c.userId {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            // 微信式可点行的视觉提示(同时是「装的是新版」的一眼判据)
                                            Image(systemName: "chevron.right")
                                                .font(.footnote.weight(.semibold))
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                // ⚠️ 不要把 isLoggedIn 放进 disabled:禁用 = 点击完全静默无反馈,
                                // 用户只会觉得「点了没反应」。未登录交给 startChat 弹提示。
                                .disabled(dmBusyUserId != nil)
                                .accessibilityIdentifier("contactRow-\(c.userId)")

                                Menu {
                                    Button("删除", role: .destructive) { store.remove(c) }
                                } label: {
                                    Image(systemName: "ellipsis")
                                }
                            }
                        }
                        .onDelete { store.remove(at: $0) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("通讯录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        if appState.isLoggedIn {
                            Button {
                                showFindFriends = true
                            } label: {
                                Label("查找", systemImage: "person.badge.plus")
                            }
                            Button {
                                loadFriends()
                            } label: {
                                Label("刷新好友", systemImage: "arrow.clockwise")
                            }
                        }
                        Button {
                            dmPrefill = ""
                            dmPrefillName = ""
                            showNewDM = true
                        } label: {
                            Label("发起聊天", systemImage: "bubble.left.and.bubble.right")
                        }
                        .disabled(!appState.isLoggedIn)
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showFindFriends) {
                FindFriendsSheet()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showNewDM, onDismiss: {
                // 复位,避免下次从「+ → 发起聊天」误触发自动发起
                dmPrefill = ""
                dmPrefillName = ""
            }) {
                NewDMSheet(prefillUserId: dmPrefill,
                           autoStartName: dmPrefillName.isEmpty ? nil : dmPrefillName) { roomId, _ in
                    // 微信式:建好会话直接进聊天页
                    appState.openChat(roomId: roomId)
                } onRemembered: { uid, name in
                    store.remember(userId: uid, name: name)
                }
                .environmentObject(appState)
            }
            .task {
                if appState.isLoggedIn { loadFriends() }
            }
            .refreshable { if appState.isLoggedIn { loadFriends() } }
            .overlay {
                if let dmProgress {
                    DMProgressOverlay(text: dmProgress)
                }
            }
            .alert("无法打开会话", isPresented: Binding(
                get: { dmError != nil },
                set: { if !$0 { dmError = nil } }
            )) {
                if !appState.isLoggedIn {
                    Button("去登录") {
                        dmError = nil
                        appState.activeTab = .chats   // 登录入口在「聊天」页
                    }
                }
                Button("好", role: .cancel) { dmError = nil }
            } message: {
                Text(dmError ?? "")
            }
        }
    }

    // MARK: - 微信式开聊

    /// 点好友行/头像:已有私聊立刻进;没有则静默建房(等待对方公钥时显示浮层),
    /// 成功后切到「聊天」Tab 并直接 push 聊天页 —— 全程无 sheet、无 ID 输入。
    private func startChat(userId: Int, name: String) {
        guard dmBusyUserId == nil else { return }
        guard appState.isLoggedIn, let token = appState.authToken else {
            dmError = "请先在「聊天」页登录后再发起会话"
            return
        }
        guard userId != (appState.userId ?? 0) else {
            dmError = "不能和自己聊天"
            return
        }
        dmBusyUserId = userId
        dmProgress = "正在打开与 \(name) 的会话…"
        Task {
            defer {
                dmBusyUserId = nil
                dmProgress = nil
            }
            do {
                let room = try await DMService.ensureDM(
                    userId: userId,
                    displayName: name,
                    token: token
                ) { msg in
                    dmProgress = msg
                }
                store.remember(userId: userId, name: name)
                // 切 Tab + push 会话(由 ChatsTab 消费 pendingRoomId)
                appState.openChat(roomId: room.id)
            } catch {
                dmError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    // MARK: - 好友行

    private func friendRow(_ f: FriendsAPI.Friend) -> some View {
        HStack(spacing: 12) {
            // 微信式:整行(头像/昵称)可点 → 直接进聊天页,不出任何 sheet
            Button {
                startChat(userId: f.userId, name: f.displayName)
            } label: {
                HStack(spacing: 12) {
                    // 头像 + 用户名:用户自取昵称(nickname)为主,账号 ID 作副标题
                    UserAvatar(userId: f.userId, label: f.displayName, hasAvatar: f.hasAvatar, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(f.displayName)
                            if f.initiator == "theirs" {
                                Text("TA 加你")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.accentColor.opacity(0.15))
                                    .foregroundColor(Color.accentColor)
                                    .cornerRadius(5)
                            }
                        }
                        Text(friendMaskLine(f))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if dmBusyUserId == f.userId {
                        ProgressView().controlSize(.small)
                    } else {
                        // 微信式可点行的视觉提示(同时是「装的是新版」的一眼判据)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // ⚠️ 不要把 isLoggedIn 放进 disabled:禁用 = 点击完全静默无反馈,用户只会觉得「点了没反应」
            .disabled(dmBusyUserId != nil)
            .accessibilityIdentifier("contactRow-\(f.userId)")

            Menu {
                Button("发消息") {
                    startChat(userId: f.userId, name: f.displayName)
                }
                .disabled(!appState.isLoggedIn)
                Button("删除好友", role: .destructive) {
                    if let token = appState.authToken {
                        let uid = f.userId
                        Task {
                            try? await FriendsAPI.remove(uid, token: token)
                            friends.removeAll { $0.userId == uid }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
        }
    }

    private func friendMaskLine(_ f: FriendsAPI.Friend) -> String {
        var parts: [String] = ["账号 \(f.handle)"]
        if let p = f.phoneMasked, !p.isEmpty { parts.append(p) }
        if let e = f.emailMasked, !e.isEmpty { parts.append(e) }
        return parts.joined(separator: " · ")
    }

    // MARK: - 数据

    private func loadFriends() {
        guard appState.isLoggedIn, !loadingFriends, let token = appState.authToken else { return }
        loadingFriends = true
        Task {
            do {
                friends = try await FriendsAPI.list(token: token)
            } catch {
                friends = []
            }
            loadingFriends = false
        }
    }

    private func deleteFriends(at offsets: IndexSet) {
        let removed = offsets.map { friends[$0] }
        if let token = appState.authToken {
            for f in removed {
                Task { try? await FriendsAPI.remove(f.userId, token: token) }
            }
        }
        friends.remove(atOffsets: offsets)
    }
}

// MARK: - 我的账号卡片(通讯录点进)

struct MeAccountView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    UserAvatar(userId: appState.userId ?? 0,
                               label: appState.displayName,
                               hasAvatar: appState.avatarUpdatedAt != nil,
                               size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(appState.isLoggedIn ? appState.displayName : "未登录")
                            .font(.title3.weight(.semibold))
                        Text(appState.isLoggedIn ? "账号 ID \(appState.userHandle ?? "—")" : "尚未登录")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
            }
            if appState.isLoggedIn {
                Section("账号状态") {
                    LabeledContent("登录状态", value: "已登录")
                    LabeledContent("设备身份", value: appState.identity?.deviceId ?? "—")
                }
                // ⚠️ 退出登录只保留「我的 → 账号与安全」里的那一个(用户明确要求全 App 仅一处)
                Section {
                    Text("退出登录请在「我的 → 账号与安全」中操作。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("我的账号")
        .navigationBarTitleDisplayMode(.inline)
    }
}
