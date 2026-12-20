import Foundation

// MARK: - String 扩展(base64url 补齐 padding,供 JWT exp 解析)

extension String {
    /// base64url → base64 padding:JWT 的 payload 段是 base64url 无 padding
    func paddingToB64() -> String {
        var s = replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem == 2 { s += "==" }
        if rem == 3 { s += "=" }
        return s
    }
}

// MARK: - 全局底部 Tab(通讯录点好友 → 切到聊天 Tab 需要跨视图共享)

enum AppTab: Hashable {
    case chats, contacts, discover, me
}

// MARK: - 全局应用状态
@MainActor
final class AppState: ObservableObject {
    /// 单例访问
    static let shared = AppState()

    /// 当前底部 Tab(微信式:点通讯录好友直接切到聊天)
    @Published var activeTab: AppTab = .chats

    /// 跨 Tab「打开会话」信道:通讯录点好友建好会话后写入,由 ChatsTab 消费并 push
    @Published var pendingRoomId: String?

    /// 微信式开聊:切到聊天 Tab 并请求打开该会话(已在该 Tab 时也会触发)
    func openChat(roomId: String) {
        pendingRoomId = roomId
        activeTab = .chats
    }

    /// 进入后台标志(触发隐私模糊层)
    @Published var isBackgrounded = false

    /// 账号会话(登录后设置;账号聊天下一阶段接线)
    @Published var authToken: String?
    @Published var sessionId: String?
    @Published var userId: Int?
    /// 规范账号 ID(注册时自动生成,如 202210216pm.A;不可改)
    @Published var userHandle: String?
    /// 昵称/账号名称(可改,默认为账号 ID)
    @Published var userNickname: String?
    /// 注册时间(毫秒)
    @Published var userCreatedAt: Int64?
    /// 我的头像版本号(服务端 avatarUpdatedAt;nil = 没有头像)
    @Published var avatarUpdatedAt: Int64?
    /// 已绑定的手机号掩码(如 139****8888)
    @Published var phoneMasked: String?
    /// 已绑定的邮箱掩码(如 l***@example.com)
    @Published var emailMasked: String?

    // MARK: 实名认证状态(none/verified/mismatch/no_record)
    @Published var realnameStatus: String = "none"
    @Published var realnameVerified: Bool = false
    @Published var realnameNameMasked: String?
    @Published var realnameVerifiedAt: Int64?

    /// 当前设备身份
    @Published var identity: DeviceIdentity?

    /// 网络状态
    @Published var isConnected: Bool = true
    @Published var connectionStatus: ConnectionStatus = .connected

    /// 是否 Demo 模式(Debug only;UserDefaults 旗或启动参数 -lmhDemoMode)
    var isDemoMode: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: ShotKeys.demo)
            || CommandLine.arguments.contains("-lmhDemoMode")
        #else
        return false
        #endif
    }

    enum ConnectionStatus: String {
        case disconnected = "网络断开"
        case reconnecting = "正在重连…"
        case connected = "已连接"
    }

    /// 网络监测定时器
    private var networkTimer: Timer?
    private var networkTask: Task<Void, Never>?
    /// 有未读的房间数(用于角标)
    @Published var unreadRoomCount = 0

    /// 全部房间的总未读数(sum of all room.unread)
    var unreadTotalRooms: Int { unreadRoomCount }

    /// 当前是否有账号登录态(Keychain 中持久化 token)
    @Published var chatListVersion = 0   // 进入聊天后自增,通知列表刷新未读/预览

    /// 界面显示用名称:昵称 → 账号 ID → 兜底
    var displayName: String { userNickname ?? userHandle ?? "已登录" }

    // UserDefaults 持久化键(与 Keychain 中的 token/session 互补)
    private enum ProfileKeys {
        static let userId = "lmh.auth.userId"
        static let handle = "lmh.auth.handle"
        static let nickname = "lmh.auth.nickname"
        static let createdAt = "lmh.auth.createdAt"
        static let avatarUpdatedAt = "lmh.auth.avatarUpdatedAt"
        static let rnStatus = "lmh.auth.rnStatus"
        static let rnVerified = "lmh.auth.rnVerified"
        static let rnNameMasked = "lmh.auth.rnNameMasked"
        static let rnVerifiedAt = "lmh.auth.rnVerifiedAt"
        static let phoneMasked = "lmh.auth.phoneMasked"
        static let emailMasked = "lmh.auth.emailMasked"
    }

    /// 截图验收旗(外部用 simctl spawn defaults write 注入)
    enum ShotKeys {
        static let demo = "lmh.shot.demo"
        static let tab = "lmh.shot.tab"
        static let room = "lmh.shot.room"
        static let keyExport = "lmh.shot.keyexport"
    }

    init() {
        // 恢复认证信息
        if let tokenData = KeychainStore.load(account: "lmh.auth.token") {
            authToken = String(data: tokenData, encoding: .utf8)
        }
        if let sessionData = KeychainStore.load(account: "lmh.auth.session") {
            sessionId = String(data: sessionData, encoding: .utf8)
        }

        // 恢复账号资料(userId / 账号 ID / 昵称 / 注册时间)
        let d = UserDefaults.standard
        if d.object(forKey: ProfileKeys.userId) != nil {
            userId = d.integer(forKey: ProfileKeys.userId)
        }
        userHandle = d.string(forKey: ProfileKeys.handle)
        userNickname = d.string(forKey: ProfileKeys.nickname)
        if d.object(forKey: ProfileKeys.createdAt) != nil {
            userCreatedAt = d.object(forKey: ProfileKeys.createdAt) as? Int64
        }
        if d.object(forKey: ProfileKeys.avatarUpdatedAt) != nil {
            avatarUpdatedAt = d.object(forKey: ProfileKeys.avatarUpdatedAt) as? Int64
        }
        realnameStatus = d.string(forKey: ProfileKeys.rnStatus) ?? "none"
        realnameVerified = d.bool(forKey: ProfileKeys.rnVerified)
        realnameNameMasked = d.string(forKey: ProfileKeys.rnNameMasked)
        if d.object(forKey: ProfileKeys.rnVerifiedAt) != nil {
            realnameVerifiedAt = d.object(forKey: ProfileKeys.rnVerifiedAt) as? Int64
        }
        phoneMasked = d.string(forKey: ProfileKeys.phoneMasked)
        emailMasked = d.string(forKey: ProfileKeys.emailMasked)

        // 尝试加载身份
        if let keys = try? IdentityStore.load() {
            identity = DeviceIdentity(deviceId: keys.deviceId, ed25519Pub: keys.ed25519Pub, ecdhPub: keys.ecdhPub)
        }

        // 启动网络监测(定期轮询)
        startNetworkMonitoring()

        // Demo 模式:纯本地硬编码数据,不依赖服务器
        if isDemoMode {
            print("[AppState] DEMO MODE: injecting seed data")
            authToken = "demo-jwt"
            sessionId = "demo-session"
            userId = 9999
            userHandle = "demo_user"
            userNickname = "演示用户"
            phoneMasked = "138****0001"
            emailMasked = "d***@example.com"
            realnameVerified = true
            realnameNameMasked = "张***"
            realnameStatus = "verified"
            // 确保 identity 非空
            if identity == nil {
                identity = DeviceIdentity(deviceId: "demo-device", ed25519Pub: "", ecdhPub: "")
            }
            // 持久化到 UserDefaults(保证列表页能读到登录态)
            let d = UserDefaults.standard
            d.set(userId, forKey: ProfileKeys.userId)
            d.set(userHandle!, forKey: ProfileKeys.handle)
            d.set(userNickname!, forKey: ProfileKeys.nickname)
            d.set(phoneMasked ?? "", forKey: ProfileKeys.phoneMasked)
            d.set(emailMasked ?? "", forKey: ProfileKeys.emailMasked)
            d.set("verified", forKey: ProfileKeys.rnStatus)
            d.set(true, forKey: ProfileKeys.rnVerified)
            d.set(realnameNameMasked ?? "", forKey: ProfileKeys.rnNameMasked)
            // demo 房间标签
            d.set("截图验收私聊", forKey: "lmh.room.label.demo-room-chat")
            d.set("验收群聊", forKey: "lmh.room.label.demo-room-group")
            d.set("搜索测试会话", forKey: "lmh.room.label.demo-room-search")
        }

        // 有登录态则后台刷新资料(demo 模式跳过,不发网络请求)
        if authToken != nil, !isDemoMode {
            Task {
                // 系统自动认证:本地 JWT 临期/过期(剩余 <2 分钟)时,用 Keychain 里的
                // sessionId 静默换发新 JWT(30 天滑动续期),全程无验证码
                if let t = authToken, Self.jwtSecondsLeft(t) < 120 {
                    _ = await AuthSession.silentRefresh()
                }
                // 系统后台密钥自检(无 UI、无用户操作): 核对服务端登记的本机公钥与本地 Keychain 身份,
                // 缺失/不一致则静默补传 —— 用户不再需要手动「密钥管理」导入导出
                await verifyOwnKeysInBackground()
                await refreshProfile()
            }
        }


    }

    deinit {
        networkTimer?.invalidate()
        networkTask?.cancel()
    }

    // MARK: - Auth Management
    func saveAuth(token: String, sessionId: String, userId: Int, handle: String?, nickname: String? = nil,
                  phoneMasked: String? = nil, emailMasked: String? = nil) {
        self.authToken = token
        self.sessionId = sessionId
        self.userId = userId
        self.userHandle = handle
        self.userNickname = nickname ?? handle
        applyCredentialMasks(phone: phoneMasked, email: emailMasked)
        try? KeychainStore.save(Data(token.utf8), account: "lmh.auth.token")
        try? KeychainStore.save(Data(sessionId.utf8), account: "lmh.auth.session")

        let d = UserDefaults.standard
        d.set(userId, forKey: ProfileKeys.userId)
        if let handle { d.set(handle, forKey: ProfileKeys.handle) }
        if let nn = self.userNickname { d.set(nn, forKey: ProfileKeys.nickname) }

        if let keys = try? IdentityStore.load() {
            identity = DeviceIdentity(
                deviceId: keys.deviceId,
                ed25519Pub: keys.ed25519Pub,
                ecdhPub: keys.ecdhPub
            )
        }

        Task { await refreshProfile() }
    }

    /// 后台密钥自检(静默,无用户操作 / 无界面): 比对服务端登记的本机公钥与本地 Keychain 身份,
    /// 缺失或不一致则静默补传(keys/register 幂等)。替代原「我的→密钥管理」的手动导入导出。
    func verifyOwnKeysInBackground() async {
        guard let token = authToken, let uid = userId, !isDemoMode else { return }
        guard let local = try? IdentityStore.ensure() else { return }
        if let r = try? await KeysAPI.getUserKeys(uid, token: token),
           let mine = r.devices.first(where: { $0.device_id == local.deviceId }),
           mine.ed25519_pub == local.ed25519Pub,
           mine.ecdh_pub == local.ecdhPub {
            return // 服务端与本地一致,无需动作
        }
        try? await KeysAPI.register(token: token)
    }

    /// 重新从 Keychain 载入身份(导入身份包后刷新内存缓存)
    func reloadIdentity() {
        if let keys = try? IdentityStore.load() {
            identity = DeviceIdentity(
                deviceId: keys.deviceId,
                ed25519Pub: keys.ed25519Pub,
                ecdhPub: keys.ecdhPub
            )
        }
    }

    /// 应用登录凭据掩码(手机号/邮箱),非 nil 时覆盖并持久化
    func applyCredentialMasks(phone: String?, email: String?) {
        if let p = phone { phoneMasked = p }
        if let e = email { emailMasked = e }
        let d = UserDefaults.standard
        if let p = phoneMasked { d.set(p, forKey: ProfileKeys.phoneMasked) }
        if let e = emailMasked { d.set(e, forKey: ProfileKeys.emailMasked) }
    }

    /// 后台刷新账号资料(启动时/从服务端确认最新昵称)
    func refreshProfile() async {
        guard let token = authToken else { return }
        do {
            struct MeResult: Decodable {
                struct User: Decodable {
                    let id: Int
                    let handle: String?
                    let nickname: String?
                    let createdAt: Int64?
                    let hasAvatar: Bool?
                    let avatarUpdatedAt: Int64?
                    let realnameStatus: String?
                    let realnameVerified: Bool?
                    let realnameNameMasked: String?
                    let realnameVerifiedAt: Int64?
                    let phoneMasked: String?
                    let emailMasked: String?
                }
                let ok: Bool
                let user: User
            }
            let me: MeResult = try await APIClient.request("/auth/me", token: token)
            userId = me.user.id
            userHandle = me.user.handle
            userNickname = me.user.nickname ?? me.user.handle
            userCreatedAt = me.user.createdAt
            let d = UserDefaults.standard
            d.set(me.user.id, forKey: ProfileKeys.userId)
            if let h = me.user.handle { d.set(h, forKey: ProfileKeys.handle) }
            if let n = userNickname { d.set(n, forKey: ProfileKeys.nickname) }
            if let ts = me.user.createdAt { d.set(ts, forKey: ProfileKeys.createdAt) }
            applyAvatar(updatedAt: me.user.hasAvatar == true ? me.user.avatarUpdatedAt : nil)
            phoneMasked = me.user.phoneMasked
            emailMasked = me.user.emailMasked
            if let pm = phoneMasked { d.set(pm, forKey: ProfileKeys.phoneMasked) } else { d.removeObject(forKey: ProfileKeys.phoneMasked) }
            if let em = emailMasked { d.set(em, forKey: ProfileKeys.emailMasked) } else { d.removeObject(forKey: ProfileKeys.emailMasked) }
            applyRealname(status: me.user.realnameStatus ?? "none",
                          verified: me.user.realnameVerified ?? false,
                          nameMasked: me.user.realnameNameMasked,
                          verifiedAt: me.user.realnameVerifiedAt)
        } catch {
            print("[AppState] refreshProfile failed: \(error.localizedDescription)")
        }
    }

    /// 应用实名状态(服务端返回 / 认证成功后调用),并持久化
    func applyRealname(status: String, verified: Bool, nameMasked: String?, verifiedAt: Int64?) {
        realnameStatus = status
        realnameVerified = verified
        realnameNameMasked = nameMasked
        realnameVerifiedAt = verifiedAt
        let d = UserDefaults.standard
        d.set(status, forKey: ProfileKeys.rnStatus)
        d.set(verified, forKey: ProfileKeys.rnVerified)
        if let nameMasked { d.set(nameMasked, forKey: ProfileKeys.rnNameMasked) } else { d.removeObject(forKey: ProfileKeys.rnNameMasked) }
        if let verifiedAt { d.set(verifiedAt, forKey: ProfileKeys.rnVerifiedAt) } else { d.removeObject(forKey: ProfileKeys.rnVerifiedAt) }
    }

    /// 应用头像版本号(上传成功 / 拉取资料 / 删除头像时调用),并持久化
    func applyAvatar(updatedAt: Int64?) {
        avatarUpdatedAt = updatedAt
        let d = UserDefaults.standard
        if let updatedAt { d.set(updatedAt, forKey: ProfileKeys.avatarUpdatedAt) }
        else { d.removeObject(forKey: ProfileKeys.avatarUpdatedAt) }
    }

    func logout() {
        // 先撤销服务端 session(旧实现 AuthAPI.logout 全仓无调用 → 服务器 session 仍有效 30 天)
        let oldToken = authToken
        let oldSession = sessionId
        if let t = oldToken, let s = oldSession {
            Task { _ = try? await AuthAPI.logout(sessionId: s, token: t) }
        }
        authToken = nil
        sessionId = nil
        userId = nil
        userHandle = nil
        userNickname = nil
        userCreatedAt = nil
        avatarUpdatedAt = nil
        phoneMasked = nil
        emailMasked = nil
        realnameStatus = "none"
        realnameVerified = false
        realnameNameMasked = nil
        realnameVerifiedAt = nil
        identity = nil
        KeychainStore.delete(account: "lmh.auth.token")
        KeychainStore.delete(account: "lmh.auth.session")
        let d = UserDefaults.standard
        [ProfileKeys.userId, ProfileKeys.handle, ProfileKeys.nickname, ProfileKeys.createdAt,
         ProfileKeys.avatarUpdatedAt, ProfileKeys.phoneMasked, ProfileKeys.emailMasked,
         ProfileKeys.rnStatus, ProfileKeys.rnVerified, ProfileKeys.rnNameMasked, ProfileKeys.rnVerifiedAt]
            .forEach { d.removeObject(forKey: $0) }
        // 清本地明文残留: 换账号后不应读到上一个人的聊天预览/房间标签/邀请码密钥/匿名身份
        ChatPreviewStore.shared.clearAll()
        for k in d.dictionaryRepresentation().keys {
            if k.hasPrefix("lmh.room.label.") || k.hasPrefix("lmh.invite.code.")
                || k.hasPrefix("lmh.invite.key.") || k.hasPrefix("lmh.invite.keyid.")
                || k.hasPrefix("anon:") || k == "lmh.chat.pinned.v1" || k == "lmh.room.muted.v1" {
                d.removeObject(forKey: k)
            }
        }
        unreadRoomCount = 0
    }

    var isLoggedIn: Bool { authToken != nil }

    /// 本地 JWT 剩余有效秒数(解析 payload 的 exp);解析失败返回大数(交给请求层 401 兜底)
    static func jwtSecondsLeft(_ token: String) -> Int {
        let parts = token.components(separatedBy: ".")
        guard parts.count >= 2 else { return 3600 * 24 }
        let b64 = parts[1].paddingToB64()
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = obj["exp"] as? TimeInterval else { return 3600 * 24 }
        return Int(exp - Date().timeIntervalSince1970)
    }

    // MARK: - Network Monitoring
    private func startNetworkMonitoring() {
        networkTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.checkConnection()
            }
        }
    }

    private func checkConnection() async {
        do {
            struct HealthResult: Decodable {
                let ok: Bool
            }
            let _: HealthResult = try await APIClient.request("/health")
            if !isConnected {
                isConnected = true
                connectionStatus = .connected
            }
        } catch {
            if isConnected {
                isConnected = false
                connectionStatus = .disconnected
            }
        }
    }
}
