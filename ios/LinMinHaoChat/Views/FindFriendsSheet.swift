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
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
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
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("无法发起聊天", isPresented: Binding(
                get: { errorText != nil && (errorText?.contains("聊天") ?? false) },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorText ?? "")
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

    /// 一键发起私聊:搜索命中直接 ECDH 建房(无需输数字 ID;私聊幂等,已存在则复用)
    private func startDM(_ u: FriendsAPI.SearchUser) async {
        guard appState.isLoggedIn, let token = appState.authToken else {
            errorText = "聊天:请先登录"
            return
        }
        busyUserId = u.userId
        defer { busyUserId = nil }
        do {
            // 对方公钥缺失时自动等待(对方开一次 App 即同步),轮询最多 2 分钟
            var peerKeys = try await KeysAPI.getUserKeys(u.userId, token: token)
            var attempts = 0
            while peerKeys.devices.isEmpty, attempts < 40 {
                attempts += 1
                errorText = "聊天:正在等待对方设备同步公钥…(已等 \(attempts * 3)s,对方打开一次 App 即自动同步)"
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                peerKeys = try await KeysAPI.getUserKeys(u.userId, token: token)
            }
            guard !peerKeys.devices.isEmpty else {
                errorText = "聊天:等了 2 分钟仍未拿到对方公钥。请让对方打开一次本 App(会自动上传公钥),再点「聊天」重试"
                return
            }
            guard let myIdentity = IdentityStore.load() else {
                errorText = "聊天:身份密钥缺失"
                return
            }
            let sessionKey = SessionKeyUtil.generate()
            var wrappedKeys: [WrappedKeyEntry] = [WrappedKeyEntry(
                userId: appState.userId ?? 0,
                deviceId: myIdentity.deviceId,
                wrappedKey: try IdentityCrypto.wrapSessionKey(
                    sessionKey: sessionKey,
                    peerEcdhPubB64: myIdentity.ecdhPub,
                    myKeys: myIdentity
                )
            )]
            for device in peerKeys.devices {
                wrappedKeys.append(WrappedKeyEntry(
                    userId: u.userId,
                    deviceId: device.device_id,
                    wrappedKey: try IdentityCrypto.wrapSessionKey(
                        sessionKey: sessionKey,
                        peerEcdhPubB64: device.ecdh_pub,
                        myKeys: myIdentity
                    )
                ))
            }
            let result = try await ChatAPI.createRoom(
                type: "dm",
                memberIds: [u.userId],
                nameEnc: nil,
                wrappedKeys: wrappedKeys,
                token: token
            )
            UserDefaults.standard.set(u.displayName, forKey: "lmh.room.label.\(result.room.id)")
            appState.chatListVersion += 1
            dismiss()
        } catch {
            errorText = "聊天失败:\(error.localizedDescription)"
        }
    }
}
