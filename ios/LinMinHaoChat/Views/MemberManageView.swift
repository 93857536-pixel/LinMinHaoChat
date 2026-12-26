import SwiftUI
import CryptoKit

/// 群聊成员管理视图
struct MemberManageView: View {
    let roomId: String
    let sessionToken: String
    /// 可选的会话密钥提供者(用于改名加密;nil = 从非聊天页面打开,不支持改名)
    var sessionKeyProvider: (() -> SymmetricKey?)? = nil
    @StateObject private var viewModel = MemberManageViewModel()
    @State private var showAddSheet = false
    @State private var searchQuery = ""
    @State private var errorMessage: String?
    @State private var showRenameSheet = false
    @State private var newGroupName = ""
    @State private var isRenaming = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                // 群名称(仅创建者可改名,需有可用的会话密钥)
                if viewModel.isCreator, sessionKeyProvider != nil {
                    Section("群名称") {
                        HStack {
                            Text(newGroupName.isEmpty ? "点击修改群名称" : newGroupName)
                                .foregroundStyle(newGroupName.isEmpty ? .secondary : .primary)
                            Spacer()
                            if isRenaming {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "pencil")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { showRenameSheet = true }
                    }
                }

                // 创建者信息
                if viewModel.isCreator {
                    Section("创建者") {
                        if let creator = viewModel.members.first(where: { $0.isCreator }) {
                            memberRow(member: creator)
                        }
                    }
                }
                
                // 其他成员
                Section {
                    if viewModel.members.filter({ !$0.isCreator }).isEmpty {
                        Text("暂无其他成员")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    } else {
                        ForEach(viewModel.members.filter({ !$0.isCreator })) { member in
                            memberRow(member: member)
                        }
                    }
                } header: {
                    Text("成员 (\(viewModel.members.count))")
                } footer: {
                    if viewModel.isCreator {
                        Text("创建者可管理成员")
                    } else {
                        Text("仅创建者可管理")
                    }
                }
            }
            .navigationTitle("成员管理")
            .navigationBarTitleDisplayMode(.inline)
            .lmhKeyboardCloseBar()
            .toolbar {
                if viewModel.isCreator {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showAddSheet = true
                        } label: {
                            Label("添加", systemImage: "person.badge.plus")
                        }
                    }
                }
                // 退出群聊对所有成员展示(旧实现整段被 isCreator 包住 → 普通成员根本没有退出入口)
                ToolbarItem(placement: .destructiveAction) {
                    Button("退出群聊") {
                        if viewModel.isCreator {
                            // 群主不能直接退(服务端 400 creator_cannot_leave), 旧实现只 print → 点了没反应
                            errorMessage = "群主不能退出群聊(需先转让群主或解散群聊)"
                            return
                        }
                        Task {
                            // 成功后 dismiss + 刷新聊天列表(旧实现成功后页面仍停在已退出的房间)
                            let err = await viewModel.leaveRoom(roomId: roomId, token: sessionToken)
                            if let err { errorMessage = err } else {
                                AppState.shared.chatListVersion += 1
                                dismiss()
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddMemberSheet(searchQuery: $searchQuery) { userId in
                    Task {
                        if let err = await viewModel.addMember(roomId: roomId, userId: userId, token: sessionToken) {
                            errorMessage = err
                        }
                    }
                }
            }
            .sheet(isPresented: $showRenameSheet) {
                GroupNameEditSheet(currentName: newGroupName) { newName in
                    Task {
                        if let key = sessionKeyProvider?() {
                            do {
                                isRenaming = true
                                try await viewModel.renameRoom(newName: newName, roomId: roomId, token: sessionToken, sessionKey: key)
                                newGroupName = newName
                            } catch {
                                errorMessage = "改名失败:\(error.localizedDescription)"
                            }
                            isRenaming = false
                        }
                    }
                }
            }
            .task { await viewModel.loadMembers(roomId: roomId, token: sessionToken) }
            // 旧写法 .constant(errorMessage != nil) 无法被系统手势复位
            .alert("错误", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确定") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }
    
    @ViewBuilder
    private func memberRow(member: MemberManageViewModel.MemberItem) -> some View {
        HStack(spacing: 12) {
            UserAvatar(userId: member.userId,
                       label: member.displayName,
                       hasAvatar: member.hasAvatar,
                       size: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(member.displayName)
                        .font(.body)
                    if member.isCreator {
                        Text("创建者")
                            .font(.caption2)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                Text("加入时间: \(TimeUtil.formatDate(member.joinedAt))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if viewModel.isCreator && !member.isCreator {
                Button(role: .destructive) {
                    Task {
                        if let err = await viewModel.removeMember(roomId: roomId, userId: member.userId, token: sessionToken) {
                            errorMessage = err
                        }
                    }
                } label: {
                    Image(systemName: "person.badge.minus")
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - ViewModel
@MainActor
final class MemberManageViewModel: ObservableObject {
    struct MemberItem: Identifiable {
        let id: Int
        let userId: Int
        let handle: String?
        let nickname: String?
        let hasAvatar: Bool
        let joinedAt: Int64
        let isCreator: Bool
        var displayName: String { (nickname?.isEmpty == false ? nickname! : (handle ?? "账号\(userId)")) }
    }
    
    @Published var members: [MemberItem] = []
    @Published var isCreator = false
    @Published var isLoading = false
    
    func loadMembers(roomId: String, token: String) async {
        guard !roomId.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await ChatAPI.getMembers(roomId, token: token)
            isCreator = result.isCreator
            members = result.members.map { m in
                MemberItem(id: m.userId, userId: m.userId, handle: m.handle, nickname: m.nickname,
                           hasAvatar: m.hasAvatar == true, joinedAt: m.joinedAt, isCreator: m.isCreator)
            }
        } catch {
            print("[MemberManage] loadMembers error: \(error)")
        }
    }
    
    /// 失败返回错误文案(旧实现只 print → 界面无任何反馈)
    @discardableResult
    func addMember(roomId: String, userId: Int, token: String) async -> String? {
        do {
            try await ChatAPI.addMember(roomId, userId: userId, token: token)
            await loadMembers(roomId: roomId, token: token)
            return nil
        } catch {
            return "添加成员失败:\(error.localizedDescription)"
        }
    }
    
    @discardableResult
    func removeMember(roomId: String, userId: Int, token: String) async -> String? {
        do {
            try await ChatAPI.removeMember(roomId, userId: userId, token: token)
            await loadMembers(roomId: roomId, token: token)
            return nil
        } catch {
            return "移除成员失败:\(error.localizedDescription)"
        }
    }
    
    /// 成功返回 nil, 失败返回错误文案
    @discardableResult
    func leaveRoom(roomId: String, token: String) async -> String? {
        do {
            try await ChatAPI.leaveRoom(roomId, token: token)
            return nil
        } catch {
            return "退出群聊失败:\(error.localizedDescription)"
        }
    }

    /// 修改群名称(仅创建者):加密新名上传 + 更新本地缓存
    func renameRoom(newName: String, roomId: String, token: String, sessionKey: SymmetricKey) async throws {
        let now = Date().timeIntervalSince1970
        let ts64 = Int64(now * 1000)
        let encPayload = try MessageCrypto.encryptMessage(
            sessionKey: sessionKey, plaintext: newName,
            roomId: roomId, seq: Int(ts64), ts: ts64
        )
        let nameEnc = "\(encPayload.iv):\(encPayload.ct)"
        _ = try await ChatAPI.renameRoom(roomId, nameEnc: nameEnc, token: token)
        UserDefaults.standard.set(newName, forKey: "lmh.room.label.\(roomId)")
        AppState.shared.chatListVersion += 1
    }
}

// MARK: - 添加成员面板
struct AddMemberSheet: View {
    @Binding var searchQuery: String
    let onSelect: (Int) -> Void
    @State private var candidates: [FriendsAPI.SearchUser] = []
    @State private var isLoading = false
    @State private var searchError: String?
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索好友昵称", text: $searchQuery)
                        .autocorrectionDisabled().lmhFieldBox()
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else if !searchQuery.isEmpty {
                        Button("清除") { searchQuery = "" }
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal)

                if let err = searchError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                        .padding(.top, 4)
                }

                List(candidates) { friend in
                    Button {
                        onSelect(friend.userId)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            UserAvatar(userId: friend.userId, label: friend.displayName,
                                       hasAvatar: friend.hasAvatar, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(friend.displayName)
                                    .font(.body)
                                if let phone = friend.phoneMasked {
                                    Text(phone)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if friend.isFriend {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.plain)
            }
            .navigationTitle("添加成员")
            .navigationBarTitleDisplayMode(.inline)
            .lmhKeyboardCloseBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task { await loadFriends() }
            // 旧实现只在 .task 里搜一次 → 输入文字不触发搜索(列表永远是初始/空)
            .onChange(of: searchQuery) { _, _ in
                Task { await loadFriends() }
            }
        }
    }
    
    private func loadFriends() async {
        guard let token = AppState.shared.authToken else { return }
        isLoading = true
        defer { isLoading = false }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if q.count < 2 {
                // 服务端 GET /friends/search 对 q.length<2 直接 400 query_too_short → 旧实现开页就打空串
                // 必失败(catch 只 print) → 列表永远空、「添加成员」功能等于不存在。
                // 空/过短查询改为展示我的好友列表。
                let friends = try await FriendsAPI.list(token: token)
                candidates = friends.map {
                    FriendsAPI.SearchUser(userId: $0.userId, handle: $0.handle, nickname: $0.nickname,
                                          hasAvatar: $0.hasAvatar, avatarUpdatedAt: $0.avatarUpdatedAt,
                                          phoneMasked: $0.phoneMasked, emailMasked: $0.emailMasked,
                                          isFriend: true)
                }
            } else {
                candidates = try await FriendsAPI.search(q, token: token)
            }
            searchError = nil
        } catch {
            // 旧实现只 print → 界面显示「暂无其他成员」, 误导成没搜到人
            searchError = "搜索失败:\(error.localizedDescription)"
        }
    }
}

// MARK: - 群名编辑面板
struct GroupNameEditSheet: View {
    let currentName: String
    let onSave: (String) -> Void
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("群名称") {
                    TextField("请输入群名称", text: $name)
                        .autocorrectionDisabled().lmhFieldBox()
                }
            }
            .navigationTitle("修改群名称")
            .navigationBarTitleDisplayMode(.inline)
            .lmhKeyboardCloseBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { onSave(trimmed) }
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { name = currentName }
        }
    }
}

// MARK: - 辅助
extension TimeUtil {
    static func formatDate(_ ts: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ts) / 1000)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}