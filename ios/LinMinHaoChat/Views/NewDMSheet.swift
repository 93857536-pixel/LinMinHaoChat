import SwiftUI

/// 新建私聊 sheet —— 搜索对方(昵称 / 账号 ID / 手机号后 4 位)+ 好友快捷区,
/// 点一下即发起 ECDH 密钥交换 + 建房;数字 ID 仅作高级兜底,无需手输。
/// 核心安全逻辑(IdentityCrypto/KeysAPI)原样保留,与旧版逐字节一致。
struct NewDMSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var results: [FriendsAPI.SearchUser] = []
    @State private var friends: [FriendsAPI.Friend] = []
    @State private var searching = false
    @State private var searched = false
    @State private var showIdFallback = false
    @State private var peerIdInput: String
    @State private var isCreating = false
    @State private var busyUserId: Int? = nil
    @State private var errorMessage: String?

    /// 创建成功回调(传回 roomId + 本地显示名),由宿主决定是否跳转
    let onCreated: (String, String) -> Void
    /// 可选:成功后记住常用联系人(通讯录 Tab 传入)
    var onRemembered: ((Int, String) -> Void)? = nil
    /// 自动发起:三点菜单「发起聊天」传入对方名字,打开即自动 ECDH 建房,不进任何输入界面
    var autoStartName: String? = nil

    init(prefillUserId: String = "", autoStartName: String? = nil, onCreated: @escaping (String, String) -> Void, onRemembered: ((Int, String) -> Void)? = nil) {
        _peerIdInput = State(initialValue: prefillUserId)
        self.onCreated = onCreated
        self.onRemembered = onRemembered
        self.autoStartName = autoStartName
    }

    var body: some View {
        NavigationStack {
            Group {
                if autoStartName != nil {
                    // 三点菜单直达:纯进度页,不露任何输入框
                    VStack(spacing: 16) {
                        Spacer()
                        if let errorMessage {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.largeTitle)
                                .foregroundStyle(.orange)
                            Text(errorMessage)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 40)
                            Button("重试") {
                                if let name = autoStartName, let uid = Int(peerIdInput), uid > 0 {
                                    Task { await startDM(userId: uid, name: name) }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        } else {
                            ProgressView()
                                .controlSize(.large)
                            Text("正在与 \(autoStartName ?? "") 建立加密会话…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                } else {
                    pickerView
                }
            }
            .navigationTitle("新建私聊")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task {
                loadFriends()
                // 三点菜单「发起聊天」:已知对方 ID+名字,打开即自动建房(不进输入界面)
                if let name = autoStartName, let uid = Int(peerIdInput), uid > 0 {
                    await startDM(userId: uid, name: name)
                }
            }
        }
    }

    /// 搜索/好友选择界面(常规「新建私聊」入口)
    private var pickerView: some View {
        VStack(spacing: 12) {
                // 搜索框
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索昵称 / 账号 ID / 手机号后 4 位", text: $query)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await search() } }
                    if searching {
                        ProgressView().controlSize(.small)
                    } else if !query.isEmpty {
                        Button { query = ""; results = []; searched = false } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
                .padding(.top, 8)

                // 未输入搜索词 → 好友快捷区;输入后 → 搜索结果
                if query.isEmpty {
                    List {
                        if friends.isEmpty {
                            HStack {
                                Text("还没有好友,先搜索昵称/账号 ID 添加")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                        } else {
                            ForEach(friends) { f in
                                row(FriendRowModel(userId: f.userId, displayName: f.displayName,
                                                   hasAvatar: f.hasAvatar ?? false,
                                                   maskLine: f.maskLine), isFriend: true)
                            }
                        }
                    }
                    .listStyle(.plain)
                } else if searching {
                    ProgressView().frame(maxWidth: .infinity)
                } else if results.isEmpty {
                    List {
                        if searched {
                            HStack {
                                Text("没有找到匹配的用户")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                        } else {
                            HStack {
                                Text("输入至少 2 个字符开始搜索")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                        }
                    }
                    .listStyle(.plain)
                } else {
                    List(results) { u in
                        row(FriendRowModel(userId: u.userId, displayName: u.displayName,
                                           hasAvatar: u.hasAvatar ?? false,
                                           maskLine: u.maskLine), isFriend: u.isFriend)
                    }
                    .listStyle(.plain)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }

                // 高级兜底:手输数字 ID
                DisclosureGroup("直接输入对方用户 ID(数字)", isExpanded: $showIdFallback) {
                    TextField("数字用户 ID", text: $peerIdInput)
                        .keyboardType(.numberPad)
                        .lmhInput()
                    Button {
                        Task { await createDM() }
                    } label: {
                        if isCreating {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            Text("发起加密私聊").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(peerIdInput.isEmpty || !peerIdInput.allSatisfy(\.isNumber) || isCreating || busyUserId != nil)
                    .padding(.top, 8)
                }
                .padding(.horizontal, 20)

                Text("端到端加密:会话密钥在你的设备与对方设备间协商,服务器只存密文。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Spacer()
            }
    }

    /// 行模型:好友/搜索结果统一展示(避免两个 API 类型的协议化冲突)
    private struct FriendRowModel: Identifiable {
        let userId: Int
        let displayName: String
        let hasAvatar: Bool
        let maskLine: String
        var id: Int { userId }
    }

    /// 点「聊天」→ 直接发起私聊(系统自动识别,无需输数字 ID)
    @ViewBuilder
    private func row(_ m: FriendRowModel, isFriend: Bool) -> some View {
        HStack(spacing: 12) {
            UserAvatar(userId: m.userId, label: m.displayName, hasAvatar: m.hasAvatar, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(m.displayName)
                Text(m.maskLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await startDM(userId: m.userId, name: m.displayName) }
            } label: {
                if busyUserId == m.userId {
                    ProgressView().controlSize(.small)
                } else {
                    Label("聊天", systemImage: "bubble.left")
                        .font(.caption)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(busyUserId != nil)
        }
        .padding(.vertical, 4)
    }

    private func loadFriends() {
        guard appState.isLoggedIn, let token = appState.authToken else { return }
        Task {
            friends = try await FriendsAPI.list(token: token)
        }
    }

    private func search() async {
        guard appState.isLoggedIn, let token = appState.authToken,
              !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        searching = true
        errorMessage = nil
        defer { searching = false; searched = true }
        do {
            results = try await FriendsAPI.search(query, token: token)
        } catch {
            results = []
            errorMessage = "搜索失败:\(error.localizedDescription)"
        }
    }

    private func startDM(userId: Int, name: String) async {
        busyUserId = userId
        errorMessage = nil
        guard let token = appState.authToken else {
            busyUserId = nil
            errorMessage = "请先登录"
            return
        }
        guard let myIdentity = IdentityStore.load() else {
            busyUserId = nil
            errorMessage = "身份密钥缺失"
            return
        }
        do {
            // 1. 拉对方设备公钥(对方公钥缺失时自动等待:对方打开一次 App 即自动同步,
            //    这里轮询最多 2 分钟,期间提示"正在等待",对方一开 App 立刻就能建房,无需手动重试)
            var peerKeys = try await KeysAPI.getUserKeys(userId, token: token)
            var attempts = 0
            while peerKeys.devices.isEmpty, attempts < 40 {
                attempts += 1
                errorMessage = "正在等待对方设备同步公钥…(已等 \(attempts * 3)s,对方打开一次 App 即自动同步,无需操作)"
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { break }
                peerKeys = try await KeysAPI.getUserKeys(userId, token: token)
            }
            guard !peerKeys.devices.isEmpty else {
                busyUserId = nil
                errorMessage = "等了 2 分钟仍未拿到对方公钥。请让对方打开一次本 App(会自动上传公钥,无需任何操作),然后点「重试」"
                return
            }
            // 2. 生成交换密钥 + 双向包装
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
                    userId: userId,
                    deviceId: device.device_id,
                    wrappedKey: try IdentityCrypto.wrapSessionKey(
                        sessionKey: sessionKey,
                        peerEcdhPubB64: device.ecdh_pub,
                        myKeys: myIdentity
                    )
                ))
            }
            // 3. 建房(私聊幂等:已存在则复用)
            let result = try await ChatAPI.createRoom(
                type: "dm",
                memberIds: [userId],
                nameEnc: nil,
                wrappedKeys: wrappedKeys,
                token: token
            )
            // 4. 本地显示名(服务器 nameEnc 是密文,本地缓存明文标签,不上传)
            let label = name.isEmpty ? "账号 \(userId)" : name
            UserDefaults.standard.set(label, forKey: "lmh.room.label.\(result.room.id)")
            appState.chatListVersion += 1
            onRemembered?(userId, label)
            busyUserId = nil
            dismiss()
            onCreated(result.room.id, label)
        } catch {
            busyUserId = nil
            errorMessage = "创建失败:\(error.localizedDescription)"
        }
    }

    /// 高级兜底:手输数字 ID
    private func createDM() async {
        guard let peerId = Int(peerIdInput) else {
            errorMessage = "请输入有效的用户 ID"
            return
        }
        guard peerId != (appState.userId ?? 0) else {
            errorMessage = "不能和自己创建私聊"
            return
        }
        isCreating = true
        defer { isCreating = false }
        await startDM(userId: peerId, name: "账号 \(peerId)")
    }
}

// MARK: - 展示辅助(掩码信息行,与旧 FindFriendsSheet 文案一致)

extension FriendsAPI.Friend {
    var maskLine: String {
        var parts: [String] = ["账号 \(handle)"]
        if let p = phoneMasked, !p.isEmpty { parts.append(p) }
        if let e = emailMasked, !e.isEmpty { parts.append(e) }
        return parts.joined(separator: " · ")
    }
}

extension FriendsAPI.SearchUser {
    var maskLine: String {
        var parts: [String] = ["账号 \(handle)"]
        if let p = phoneMasked, !p.isEmpty { parts.append(p) }
        return parts.joined(separator: " · ")
    }
}
