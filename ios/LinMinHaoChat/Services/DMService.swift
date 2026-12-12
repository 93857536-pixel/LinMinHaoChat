import SwiftUI

/// 「发起/复用私聊」唯一入口(微信式:点好友行/头像直接开聊)。
///
/// 收敛原先散落在 NewDMSheet / FindFriendsSheet 的 ECDH 建会话逻辑:
/// 1. 拉对方设备公钥(缺失时最多等 2 分钟 —— 对方打开一次 App 会自动同步)
/// 2. 生成会话密钥,给自己 + 对方每台设备各包一份
/// 3. 建房(服务端私聊幂等:已存在则复用)
/// 4. 写本地明文标签(服务器 nameEnc 是密文,不可读)
///
/// 私钥永不离开设备,E2EE 语义与旧实现逐字节一致,只是调用点收拢。
enum DMService {
    enum DMError: LocalizedError {
        case notLoggedIn
        case missingIdentity
        case selfChat
        case peerKeysTimeout
        case emptyRoom

        var errorDescription: String? {
            switch self {
            case .notLoggedIn: return "请先登录后再聊天"
            case .missingIdentity: return "身份密钥缺失,请重新登录"
            case .selfChat: return "不能和自己创建私聊"
            case .peerKeysTimeout:
                return "等了 2 分钟仍未拿到对方公钥。请让对方打开一次本 App(会自动上传公钥,无需任何操作),然后重试"
            case .emptyRoom: return "创建会话失败,请稍后重试"
            }
        }
    }

    /// 已存在与该用户的私聊则直接返回(零等待,微信式);否则走 ECDH 建房。
    /// - Parameters:
    ///   - onProgress: 等待对方公钥期间的提示文案(主线程回调)
    @MainActor
    static func ensureDM(
        userId: Int,
        displayName: String,
        token: String,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> RoomMeta {
        guard let myId = AppState.shared.userId, myId > 0 else { throw DMError.notLoggedIn }
        guard userId != myId else { throw DMError.selfChat }

        // 0. 已有私聊 → 直接复用(不重建、不重协商密钥)
        if let existing = try? await ChatAPI.rooms(token: token).rooms.first(where: {
            $0.type == "dm" && $0.memberIds.contains(userId)
        }) {
            return existing
        }

        guard let myIdentity = IdentityStore.load() else { throw DMError.missingIdentity }

        // 1. 对方设备公钥(缺失时轮询等待:对方开一次 App 即自动同步)
        var peerKeys = try await KeysAPI.getUserKeys(userId, token: token)
        var attempts = 0
        while peerKeys.devices.isEmpty && attempts < 40 {
            attempts += 1
            onProgress?("正在等待对方设备同步公钥…(已等 \(attempts * 3)s,对方打开一次 App 即自动同步)")
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { break }
            peerKeys = try await KeysAPI.getUserKeys(userId, token: token)
        }
        guard !peerKeys.devices.isEmpty else { throw DMError.peerKeysTimeout }

        // 2. 生成会话密钥 + 双向包装(自己 / 对方每台设备)
        let sessionKey = SessionKeyUtil.generate()
        var wrappedKeys: [WrappedKeyEntry] = [WrappedKeyEntry(
            userId: myId,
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

        // 3. 建房(私聊幂等)
        let result = try await ChatAPI.createRoom(
            type: "dm",
            memberIds: [userId],
            nameEnc: nil,
            wrappedKeys: wrappedKeys,
            token: token
        )

        // 4. 本地明文标签(不上传)
        let label = displayName.isEmpty ? "账号 \(userId)" : displayName
        UserDefaults.standard.set(label, forKey: "lmh.room.label.\(result.room.id)")
        AppState.shared.chatListVersion += 1
        return result.room
    }
}

// MARK: - 微信式「建立加密会话中」浮层(通讯录点好友时用)

struct DMProgressOverlay: View {
    let text: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.18).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
            }
            .padding(.vertical, 22)
            .padding(.horizontal, 20)
            .frame(maxWidth: 300)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(radius: 12, y: 4)
        }
    }
}
