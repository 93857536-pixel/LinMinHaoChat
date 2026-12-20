import SwiftUI

/// 查找好友 —— 服务端按 handle 模糊 / 号码末 4 位搜索(脱敏结果)。
/// 操作:添加好友(双向互加,即时生效)/ 一键发起私聊(无需输数字 ID)。
struct FindFriendsSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [FriendsAPI.SearchUser] = []
    @State private var searching = false
    @State private var searched = false
    @State private var errorText: String?
    /// 发起聊天的进度提示(等公钥/建房间), **不是错误** —— 旧实现写进 errorText 且 alert 判定
    /// 是 `errorText.contains("聊天")` → 每次进度刷新(每 3s)弹一次「无法发起聊天」alert。
    @State private var progressText: String?
    /// 发起聊天真正的失败原因(仅此时弹 alert)
    @State private var dmError: String?
    @State private var busyUserId: Int?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 搜索框
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索昵称或号码后 4 位", text: $query)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await search() } }
                    if searching {
                        ProgressView().controlSize(.small)
                    } else if !query.isEmpty {
                        Button("x") { query = "" }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(.separator).opacity(0.7), lineWidth: 0.6))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                // 结果列表
                if searched && results.isEmpty && errorText == nil {
                    Spacer()
                    Text("没有找到匹配的用户")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                if let err = errorText {
                    Spacer()
                    Text(err)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                    Spacer()
                }
                if let p = progressText, !p.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(p).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
                if !results.isEmpty {
                    List(results) { u in
                        HStack(spacing: 12) {
                            UserAvatar(userId: u.userId, label: u.displayName, hasAvatar: u.hasAvatar, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(u.displayName)
                                Text(displayMask(u))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if u.isFriend {
                                Button {
                                    Task { await startDM(u) }
                                } label: {
                                    if busyUserId == u.userId {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("聊天", systemImage: "bubble.left")
                                            .font(.caption)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(!appState.isLoggedIn || busyUserId != nil)
                            } else {
                                Button {
                                    Task { await addFriend(u) }
                                } label: {
                                    if busyUserId == u.userId {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("添加", systemImage: "person.badge.plus")
                                            .font(.caption)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(!appState.isLoggedIn || busyUserId != nil)
                            }
                        }
                    }
                }
            }
            .navigationTitle("查找好友")
            .navigationBarTitleDisplayMode(.inline)
            .lmhKeyboardCloseBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("无法发起聊天", isPresented: Binding(
                get: { dmError != nil },
                set: { if !$0 { dmError = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(dmError ?? "")
            }
        }
    }

    private func displayMask(_ u: FriendsAPI.SearchUser) -> String {
        var parts: [String] = ["账号 \(u.handle)"]
        if let p = u.phoneMasked, !p.isEmpty { parts.append(p) }
        return parts.joined(separator: " · ")
    }

    private func search() async {
        guard appState.isLoggedIn, let token = appState.authToken,
              !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        searching = true
        errorText = nil
        defer { searching = false; searched = true }
        do {
            results = try await FriendsAPI.search(query, token: token)
        } catch {
            results = []
            errorText = error.localizedDescription
        }
    }

    private func addFriend(_ u: FriendsAPI.SearchUser) async {
        guard appState.isLoggedIn, let token = appState.authToken else { return }
        busyUserId = u.userId
        defer { busyUserId = nil }
        do {
            try await FriendsAPI.add(u.userId, token: token)
            // 乐观更新:标记该用户为已是好友(SearchUser 是 struct,改副本)
            results = results.map { item in
                guard item.userId == u.userId else { return item }
                var x = item
                x.isFriend = true
                return x
            }
        } catch {
            errorText = "添加失败:\(error.localizedDescription)"
        }
    }

    /// 一键发起私聊:统一走 DMService(已有私聊复用 / 缺公钥自动等 2 分钟),成功后直接进聊天页
    private func startDM(_ u: FriendsAPI.SearchUser) async {
        guard appState.isLoggedIn, let token = appState.authToken else {
            dmError = "请先登录"
            return
        }
        busyUserId = u.userId
        progressText = nil
        defer { busyUserId = nil; progressText = nil }
        do {
            let room = try await DMService.ensureDM(
                userId: u.userId,
                displayName: u.displayName,
                token: token
            ) { msg in
                // 进度(等对方公钥等)走行内提示, 不弹 alert
                progressText = msg
            }
            dmError = nil
            dismiss()
            appState.openChat(roomId: room.id)
        } catch {
            dmError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
