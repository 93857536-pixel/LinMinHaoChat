import CryptoKit
import Foundation

/// API 错误(带 HTTP 状态码;data 为响应 JSON 的顶层字段字典,含 seq/retryAfterSec 等)
struct ApiError: Error, LocalizedError {
    let status: Int
    let message: String
    var data: [String: Any]?

    var errorDescription: String? {
        switch status {
        case 409: return "消息序号冲突,请重试"
        case 429: return "请求过于频繁,请稍后再试"
        case 401, 403: return "未授权或没有权限"
        default: return message.isEmpty ? "请求失败(\(status))" : message
        }
    }
}

/// REST API 客户端 —— 与 web/src/api.ts 对应,统一错误处理。
/// 基址跟随 NetworkChannel 活动通道: domestic(112.126.79.9 直连,SPKI pin)或 intl(CF)。
enum APIClient {
    /// 带证书 pinning 委托的会话: domestic 通道的自签证书靠 pin 放行, 其余走系统信任链。
    /// 注意: 单例 session 在 App 生命周期内不重建; 通道切换时 host 随之变化,
    /// TLS 挑战回调实时读 NetworkChannel.shared.activeChannel, 无需重建。
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        c.waitsForConnectivity = true
        return URLSession(configuration: c, delegate: PinnedTrustDelegate.shared, delegateQueue: nil)
    }()

    static func url(_ path: String) -> URL {
        URL(string: AppEnvironment.apiBaseURL + path)!
    }

    /// 构造请求: 统一禁用 HTTP/3(QUIC)。
    /// 原因: QUIC 的证书校验不走 URLSessionDelegate 认证挑战回调, 国内直连通道的
    /// 自签证书会被系统直接拒绝(-9802), 且没有机会按证书指纹放行。强制 TCP/TLS 后
    /// 由 PinnedTrustDelegate 校验证书 SHA256 通过。
    private static func makeRequest(_ path: String) -> URLRequest {
        var req = URLRequest(url: url(path))
        if #available(iOS 14.0, *) { req.assumesHTTP3Capable = false }
        return req
    }

    /// 通用请求。body 为 [String: Any] 时走 JSONSerialization;为 Encodable 时走 JSONEncoder。
    /// 401(JWT 过期)且请求带 token 时:自动走静默续签(见 AuthSession)换新 JWT 后重试一次。
    static func request<T: Decodable>(
        _ path: String,
        method: String? = nil,
        body: Any? = nil,
        token: String? = nil
    ) async throws -> T {
        let data = try await performJSON(path: path, method: method, body: body, token: token)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func performJSON(path: String, method: String?, body: Any?, token: String?) async throws -> Data {
        var req = makeRequest(path)
        req.httpMethod = method ?? (body != nil ? "POST" : "GET")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let encodable = body as? any Encodable, !(body is [String: Any]) {
                req.httpBody = try JSONEncoder().encode(encodable)
            } else {
                // 防御层:JSONSerialization.data(withJSONObject:) 碰到 Swift struct/Optional 盒子会抛
                // Objective-C 异常 —— Swift 的 try/try? 接不住 NSException,进程直接 SIGABRT。
                // 先递归校验 body 全树都是合法 JSON 值(NSString/NSNumber/NSArray/NSDictionary/NSNull),
                // 不合法就抛 Swift 错误让调用方 catch 优雅降级,杜绝闪退。
                guard let data = try Self.jsonSafeData(with: body) else {
                    throw ApiError(status: -2, message: "请求体含不可 JSON 序列化值(\(String(describing: type(of: body))))")
                }
                req.httpBody = data
            }
        }
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            return try await sendRaw(req)
        } catch let e {
            // 系统自动认证:JWT 过期(401)→ 用 Keychain 里的 sessionId 静默换新 JWT,重试一次。
            // auth/pns 端点本身 401 = session 失效,直接抛出走登录流程,避免递归 refresh。
            guard let apiErr = e as? ApiError, apiErr.status == 401,
                  !path.hasPrefix("/auth/"), !path.hasPrefix("/pns/"),
                  let token,
                  let fresh = await AuthSession.silentRefresh(), fresh != token
            else { throw e }
            req.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
            return try await sendRaw(req)
        }
    }

    /// JSONSerialization 安全序列化工具:
    /// `data(withJSONObject:)` 对非 JSON 兼容值(Swift struct、Optional 盒子等)会抛
    /// Objective-C 异常 —— 该异常发生在 C++/ObjC 层,Swift 的 try/try? 无法捕获,
    /// 进程直接 abort(SIGABRT,表现为"一开就闪退")。
    /// 这里先递归做纯 Swift 侧校验,合法才调 JSONSerialization,不合法返回 nil 由调用方降级。
    private static func jsonSafeData(with object: Any) -> Data? {
        func isSafe(_ v: Any) -> Bool {
            switch v {
            case is String, is Int, is Int8, is Int16, is Int32, is Int64,
                 is UInt8, is UInt16, is UInt32, is UInt64, is Double, is Float,
                 is Bool, is NSNumber, is NSNull:
                return true
            case let arr as [Any]:
                return arr.allSatisfy(isSafe)
            case let dict as [String: Any]:
                return dict.allSatisfy { _, v in isSafe(v) }
            // 其余任何类型(Swift struct、裸 Optional 盒子、Date、Data 等)一律视为不安全,
            // 交由 JSONSerialization 会抛 ObjC 异常的那条路径之前就被拦下。
            default:
                return false
            }
        }
        guard isSafe(object) else { return nil }
        // 到这里 object 已确认全树合法,调用不会抛 ObjC 异常
        return (try? JSONSerialization.data(withJSONObject: object, options: []))
    }

    /// 原字节请求(附件上传/下载)
    static func requestData(
        _ path: String,
        method: String = "GET",
        bodyData: Data? = nil,
        contentType: String? = nil,
        token: String? = nil
    ) async throws -> Data {
        var req = makeRequest(path)
        req.httpMethod = method
        req.httpBody = bodyData
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        do {
            return try await sendRaw(req)
        } catch let e {
            guard let apiErr = e as? ApiError, apiErr.status == 401,
                  !path.hasPrefix("/auth/"), !path.hasPrefix("/pns/"),
                  let token,
                  let fresh = await AuthSession.silentRefresh(), fresh != token
            else { throw e }
            req.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
            return try await sendRaw(req)
        }
    }

    private static func send<T: Decodable>(_ req: URLRequest) async throws -> T {
        let data = try await sendRaw(req)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// 原始字节请求(附件上传/下载;AvatarAPI 需自定义 cachePolicy 复用)
    static func sendRaw(_ req: URLRequest) async throws -> Data {
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            // 传输层失败(断网/超时/TLS)归类为 ApiError: 旧实现直接冒泡 URLError →
            // NetworkChannel.noteFailure 不计数(通道自愈失效), 且调用方 catch ApiError 拿不到消息,
            // 界面回落到英文 error.localizedDescription。
            NetworkChannel.shared.noteFailure()
            let ns = error as NSError
            let msg: String
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                msg = "网络未连接,请检查网络"
            case NSURLErrorTimedOut:
                msg = "请求超时,请重试"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost:
                msg = "无法连接服务器,请稍后重试"
            default:
                msg = "网络错误,请重试"
            }
            throw ApiError(status: -1, message: msg)
        }
        guard let http = resp as? HTTPURLResponse else {
            NetworkChannel.shared.noteFailure()
            throw ApiError(status: -1, message: "网络错误")
        }
        guard (200...299).contains(http.statusCode) else {
            let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let msg = (dict?["error"] as? String) ?? (dict?["message"] as? String) ?? "请求失败(\(http.statusCode))"
            // 传输层 4xx/5xx 不算通道故障(服务正常响应), 不触发通道自愈
            throw ApiError(status: http.statusCode, message: msg, data: dict)
        }
        NetworkChannel.shared.noteSuccess()
        return data
    }
}

// MARK: - 登录认证(与 server/src/routes/auth.ts 对齐)

/// 静默续签(系统自动认证):JWT 有效期 7 天,服务端 session 30 天(滑动续期)。
/// 401 时读 Keychain 里的 sessionId 换发新 JWT 并回写,用户全程无感;
/// session 失效/过期(401 unauthorized)返回 nil,调用方回落到验证码登录。
@MainActor
enum AuthSession {
    private static var inFlight: Task<String?, Never>?

    /// 并发去重:同一时刻只发一个 refresh 请求;成功后更新 AppState.token + Keychain
    static func silentRefresh() async -> String? {
        if let task = inFlight { return await task.value }
        let task = Task<String?, Never> {
            defer { inFlight = nil }
            guard let sid = KeychainStore.load(account: "lmh.auth.session"),
                  let sidStr = String(data: sid, encoding: .utf8), sidStr.count >= 16 else {
                return nil
            }
            // 系统自动上传公钥:随静默续签附带本机公钥(私钥留 Keychain,E2EE 不破坏),
            // 服务端幂等 upsert — 老用户/旧设备打开 App 公钥自动补上
            var body: [String: String] = ["sessionId": sidStr]
            if let identity = try? IdentityStore.ensure() {
                body["deviceId"] = identity.deviceId
                body["ed25519Pub"] = identity.ed25519Pub
                body["ecdhPub"] = identity.ecdhPub
            }
            struct R: Decodable { let ok: Bool; let token: String }
            guard let r: R = try? await APIClient.request("/auth/refresh", body: body), r.ok else {
                return nil
            }
            AppState.shared.authToken = r.token
            try? KeychainStore.save(Data(r.token.utf8), account: "lmh.auth.token")
            return r.token
        }
        inFlight = task
        return await task.value
    }
}

enum AuthAPI {
    struct SendCodeResult: Decodable { let ok: Bool; let expiresInSec: Int }
    struct AuthResult: Decodable {
        let ok: Bool
        struct User: Decodable {
            let id: Int
            let handle: String?
            let nickname: String?
            /// 登录通道识别:手机号/邮箱登录成功时服务端自动回填的已绑凭据掩码
            /// (老账号也补),客户端直接显示,无需二次绑定
            let phoneMasked: String?
            let emailMasked: String?
        }
        let user: User
        let token: String
        let sessionId: String
    }

    /// 账号资料(GET /auth/me)
    struct ProfileResult: Decodable {
        let ok: Bool
        struct User: Decodable {
            let id: Int
            let handle: String?
            let nickname: String?
            let createdAt: Int64?
            /// 头像(用户自主上传):客户端按 userId 拉 /avatars/:userId,用 avatarUpdatedAt 作缓存版本
            let hasAvatar: Bool?
            let avatarUpdatedAt: Int64?
            // 实名认证状态
            let realnameStatus: String?
            let realnameVerified: Bool?
            let realnameNameMasked: String?
            let realnameVerifiedAt: Int64?
            // 登录凭据掩码
            let phoneMasked: String?
            let emailMasked: String?
        }
        let user: User
    }

    /// 发送验证码(手机 or 邮箱统一端点)
    static func sendCode(type: String, target: String) async throws -> SendCodeResult {
        try await APIClient.request("/auth/send-code", body: ["type": type, "target": target])
    }

    /// 注册(验证码登录即注册;可选携带本设备公钥)
    static func register(type: String, target: String, code: String, handle: String?,
                         deviceId: String, ed25519Pub: String, ecdhPub: String) async throws -> AuthResult {
        try await APIClient.request("/auth/register", body: [
            "type": type, "target": target, "code": code, "handle": handle,
            "deviceId": deviceId, "ed25519Pub": ed25519Pub, "ecdhPub": ecdhPub,
        ])
    }

    /// 登录(仅验证码)
    static func login(type: String, target: String, code: String,
                      deviceId: String, ed25519Pub: String, ecdhPub: String) async throws -> AuthResult {
        try await APIClient.request("/auth/login", body: [
            "type": type, "target": target, "code": code,
            "deviceId": deviceId, "ed25519Pub": ed25519Pub, "ecdhPub": ecdhPub,
        ])
    }

    /// 登出:作废当前 session
    static func logout(sessionId: String, token: String) async throws -> Empty {
        try await APIClient.request("/auth/logout", body: ["sessionId": sessionId], token: token)
    }

    /// 拉取当前账号资料(启动恢复用户名/账号 ID)
    static func me(token: String) async throws -> ProfileResult {
        try await APIClient.request("/auth/me", token: token)
    }

    /// 绑定登录凭据(手机或邮箱):需验证码
    struct BindResult: Decodable { let ok: Bool }
    static func bindCredential(bindType: String, type: String, target: String, code: String, token: String) async throws -> BindResult {
        try await APIClient.request("/auth/bind", body: ["bind_type": bindType, "type": type, "target": target, "code": code], token: token)
    }

    /// 修改昵称(账号名称);账号 ID(handle)不可改
    static func updateNickname(_ nickname: String, token: String) async throws -> AuthResult.User {
        struct NicknameResult: Decodable {
            let ok: Bool
            let user: AuthResult.User
        }
        let r: NicknameResult = try await APIClient.request("/auth/nickname",
                                                            body: ["nickname": nickname],
                                                            token: token)
        return r.user
    }

    /// 号码认证一键登录(SpToken → GetMobile 换号,server /api/pns/phone-check)
    static func phoneCheck(spToken: String, handle: String? = nil,
                           deviceId: String, ed25519Pub: String, ecdhPub: String) async throws -> AuthResult {
        var body: [String: Any] = ["spToken": spToken,
                                   "deviceId": deviceId,
                                   "ed25519Pub": ed25519Pub,
                                   "ecdhPub": ecdhPub]
        if let handle, !handle.isEmpty { body["handle"] = handle }
        let result: AuthResult = try await APIClient.request("/pns/phone-check", body: body)
        return result
    }
}

// MARK: - 密钥管理(与 server/src/routes/keys.ts 对齐)

/// 实名认证(服务端代理云市场「身份证二要素」;AppCode 只存服务端,客户端不持有)
enum RealNameAPI {
    struct Result: Decodable {
        let ok: Bool
        /// none | verified | mismatch | no_record
        let status: String
        let verified: Bool
        let nameMasked: String?
        let idcardMasked: String?
        let verifiedAt: Int64?
    }
    /// 是否已开通(服务端未配置 AppCode 时为 false)
    struct StatusResult: Decodable {
        let ok: Bool
        let enabled: Bool?
        let status: String
        let verified: Bool
        let nameMasked: String?
        let idcardMasked: String?
        let verifiedAt: Int64?
    }

    /// 提交实名核验(name 真实姓名,idcard 18 位身份证号)
    static func verify(name: String, idcard: String, token: String) async throws -> Result {
        try await APIClient.request("/realname/verify",
                                    body: ["name": name, "idcard": idcard],
                                    token: token)
    }

    /// 查询当前实名状态
    static func status(token: String) async throws -> StatusResult {
        try await APIClient.request("/realname/status", token: token)
    }
}

enum KeysAPI {
    struct KeysBundle: Decodable {
        let ok: Bool
        let keys: [String]   // 我的 wrappedKey 字符串数组(每设备一个,JSON 文本)
    }

    struct UserKeysResult: Decodable {
        let ok: Bool
        struct Device: Decodable {
            let device_id: String
            let ed25519_pub: String
            let ecdh_pub: String
        }
        let devices: [Device]
    }

    /// 上传/更新我的公钥(每设备)
    static func register(token: String) async throws {
        let identity = try IdentityStore.ensure()
        let _: Empty = try await APIClient.request("/keys/register",
            body: ["ed25519Pub": identity.ed25519Pub, "ecdhPub": identity.ecdhPub, "deviceId": identity.deviceId],
            token: token)
    }

    /// 拉取我的房间会话密钥包(仅"我的"设备 wrapped keys)
    static func roomKeys(_ roomId: String, deviceId: String, token: String) async throws -> KeysBundle {
        try await APIClient.request("/chat/rooms/\(roomId)/keys?deviceId=\(deviceId)", token: token)
    }

    /// 追加 wrapped key(群聊邀请新成员 / 新设备加入)
    static func addRoomKey(_ roomId: String, userId: Int, deviceId: String, wrappedKey: String, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/keys",
                                    body: ["userId": userId, "deviceId": deviceId, "wrappedKey": wrappedKey],
                                    token: token)
    }

    /// 保存加密导出包(仅保留最新一份)
    static func saveExportPackage(pkg: String, deviceId: String, token: String) async throws {
        let _: Empty = try await APIClient.request("/keys/export-package", body: ["pkg": pkg, "deviceId": deviceId], token: token)
    }

    /// 拉取我的加密导出包
    static func getExportPackage(deviceId: String, token: String) async throws -> String? {
        struct R: Decodable { let ok: Bool; let pkg: String? }
        let r: R = try await APIClient.request("/keys/export-package?deviceId=\(deviceId)", token: token)
        return r.pkg
    }

    /// 查询用户公钥(创建会话用;对应 server GET /keys/public/:userId)
    static func getUserKeys(_ userId: Int, token: String) async throws -> UserKeysResult {
        try await APIClient.request("/keys/public/\(userId)", token: token)
    }

    /// 导入加密身份包到本地 Keychain(同时保存到服务器)
    static func importEncryptedPackage(pkg: String, pin: String, token: String) async throws {
        struct R: Decodable { let ok: Bool }
        _ = try await APIClient.request("/keys/import-package", body: ["pkg": pkg, "pin": pin], token: token) as R
    }
}

// MARK: - 临时聊天(与 server/src/routes/temp.ts 对齐)

enum TempAPI {
    struct CreateResult: Decodable { let ok: Bool; let roomId: String; let expiresAt: Int64 }
    struct RoomInfo: Decodable {
        let ok: Bool
        let roomId: String
        let createdAt: Int64
        let expiresAt: Int64
        let expired: Bool
        let status: String
        let messageCount: Int
    }
    struct JoinResult: Decodable { let ok: Bool; let anonId: String; let wsToken: String; let wsUrl: String }
    struct SendResult: Decodable { let ok: Bool; let seq: Int; let id: String; let ts: Int64 }
    struct HistoryResult: Decodable { let ok: Bool; let messages: [TempMsg]; let hasMore: Bool }

    static func create() async throws -> CreateResult {
        try await APIClient.request("/temp/rooms", method: "POST")
    }

    static func info(_ roomId: String) async throws -> RoomInfo {
        try await APIClient.request("/temp/rooms/\(roomId)")
    }

    static func join(_ roomId: String, anonId: String?) async throws -> JoinResult {
        try await APIClient.request("/temp/rooms/\(roomId)/join",
                                    body: anonId.map { ["anonId": $0] } ?? [:]) as JoinResult
    }

    static func send(_ roomId: String, iv: String, cipher: String, anonId: String, seq: Int, ts: Int64, meta: String? = nil) async throws -> SendResult {
        var body: [String: Any] = ["iv": iv, "cipher": cipher, "anonId": anonId, "seq": seq, "ts": ts]
        if let meta { body["meta"] = meta }
        let result: SendResult = try await APIClient.request("/temp/rooms/\(roomId)/messages", body: body)
        return result
    }

    static func history(_ roomId: String, afterSeq: Int = 0, beforeSeq: Int = 0, limit: Int = 100) async throws -> HistoryResult {
        // beforeSeq>0 时服务端走「seq<beforeSeq ORDER BY seq DESC」= 最新一页;传 Int.max 即取最新 N 条
        var q = "/temp/rooms/\(roomId)/messages?afterSeq=\(afterSeq)&limit=\(limit)"
        if beforeSeq > 0 { q += "&beforeSeq=\(beforeSeq)" }
        return try await APIClient.request(q) as HistoryResult
    }

    static func leave(_ roomId: String) async throws -> Empty {
        try await APIClient.request("/temp/rooms/\(roomId)/leave", method: "POST")
    }
}

// MARK: - 账号聊天(与 server/src/routes/chat.ts 对齐)

enum ChatAPI {
    struct RoomsResult: Decodable {
        let ok: Bool
        let rooms: [RoomMeta]
    }

    struct RoomResult: Decodable {
        let ok: Bool
        let room: RoomMeta
    }

    struct HistoryResult: Decodable {
        let ok: Bool
        let messages: [ChatMsg]
        let hasMore: Bool
    }

    struct CreateResult: Decodable {
        let ok: Bool
        let room: RoomMeta
    }

    struct SendResult: Decodable {
        let ok: Bool
        let seq: Int
        let id: String
        let ts: Int64
        var expiresAt: Int64? = nil
    }

    struct MarkReadResult: Decodable {
        let ok: Bool
    }

    struct OnlineResult: Decodable {
        let ok: Bool
        let online: [Int]
    }

    /// 我的房间列表
    static func rooms(token: String) async throws -> RoomsResult {
        try await APIClient.request("/chat/rooms", token: token)
    }

    /// 创建会话(dm/group)。wrappedKeys: [{userId, deviceId, wrappedKey}]
    /// 创建会话(dm/group)。body 走 Encodable payload → JSONEncoder:
    /// JSONSerialization 无法处理 Swift struct 数组([WrappedKeyEntry])与 nil 的 Optional 盒子,
    /// 混进 [String: Any] 会抛 Objective-C 异常(Swift try/try? 接不住 → 进程 SIGABRT,v44 首次开私聊闪退根因)。
    struct CreateRoomPayload: Encodable {
        let type: String
        let memberIds: [Int]
        /// 房间名密文;nil 时 JSONEncoder 自动省略该键(服务端接受缺失,存 null)
        let nameEnc: String?
        let wrappedKeys: [WrappedKeyEntry]   // 已 Encodable,键名 userId/deviceId/wrappedKey 与服务端一致
    }

    static func createRoom(type: String, memberIds: [Int], nameEnc: String?, wrappedKeys: [WrappedKeyEntry], token: String) async throws -> CreateResult {
        let payload = CreateRoomPayload(type: type, memberIds: memberIds, nameEnc: nameEnc, wrappedKeys: wrappedKeys)
        let result: CreateResult = try await APIClient.request("/chat/rooms", body: payload, token: token)
        return result
    }

    /// 会话详情
    static func room(_ roomId: String, token: String) async throws -> RoomResult {
        try await APIClient.request("/chat/rooms/\(roomId)", token: token)
    }

    /// 拉取会话密钥包(仅"我的" wrapped keys)
    static func keys(_ roomId: String, deviceId: String, token: String) async throws -> KeysAPI.KeysBundle {
        try await APIClient.request("/chat/rooms/\(roomId)/keys?deviceId=\(deviceId)", token: token)
    }

    /// 追加 wrapped key(群聊新成员 / 新设备)
    static func addKey(_ roomId: String, userId: Int, deviceId: String, wrappedKey: String, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/keys",
                                    body: ["userId": userId, "deviceId": deviceId, "wrappedKey": wrappedKey],
                                    token: token)
    }

    /// 群聊添加成员
    static func addMember(_ roomId: String, userId: Int, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/add-member", body: ["userId": userId], token: token)
    }

    /// 获取房间成员列表
    struct MemberInfo: Decodable {
        let userId: Int
        let handle: String?
        let nickname: String?
        let hasAvatar: Bool?
        let avatarUpdatedAt: Int64?
        let joinedAt: Int64
        let isCreator: Bool
        var displayName: String { (nickname?.isEmpty == false ? nickname! : (handle ?? "账号\(userId)")) }
    }
    struct MembersResult: Decodable {
        let ok: Bool
        let members: [MemberInfo]
        let isCreator: Bool
    }
    static func getMembers(_ roomId: String, token: String) async throws -> MembersResult {
        try await APIClient.request("/chat/rooms/\(roomId)/members", token: token)
    }

    /// 移除成员(仅创建者可操作)
    static func removeMember(_ roomId: String, userId: Int, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/members/\(userId)", method: "DELETE", token: token)
    }

    /// 发送密文消息(带 @提及用户 / 消息级阅后即焚 TTL)
    static func send(_ roomId: String, iv: String, cipher: String, seq: Int, ts: Int64, kind: String, meta: String? = nil, mentions: [Int] = [], ttlSec: Int = 0, token: String) async throws -> SendResult {
        var body: [String: Any] = ["iv": iv, "cipher": cipher, "seq": seq, "ts": ts, "kind": kind]
        if let meta { body["meta"] = meta }
        if !mentions.isEmpty { body["mentions"] = mentions }
        if ttlSec > 0 { body["ttlSec"] = ttlSec }
        let result: SendResult = try await APIClient.request("/chat/rooms/\(roomId)/messages", body: body, token: token)
        return result
    }

    /// 撤回消息(仅发送者本人, 2 分钟内)
    static func recall(_ roomId: String, msgId: String, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/messages/\(msgId)/recall", method: "POST", token: token)
    }

    /// 表情回应(同 emoji 再点 = 取消)
    static func react(_ roomId: String, msgId: String, emoji: String, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/messages/\(msgId)/reaction", body: ["emoji": emoji], token: token)
    }

    /// 设置群公告(仅群主, 已加密文本)
    static func setAnnouncement(_ roomId: String, announcementEnc: String, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/announcement", body: ["announcementEnc": announcementEnc], token: token)
    }

    /// 拉取历史密文(分页)
    static func history(_ roomId: String, afterSeq: Int = 0, beforeSeq: Int = 0, limit: Int = 100, token: String) async throws -> HistoryResult {
        var q = "/chat/rooms/\(roomId)/messages?afterSeq=\(afterSeq)&limit=\(limit)"
        if beforeSeq > 0 { q += "&beforeSeq=\(beforeSeq)" }
        let result: HistoryResult = try await APIClient.request(q, token: token)
        return result
    }

    /// 已读回执(元数据)
    static func markRead(_ roomId: String, lastSeq: Int, token: String) async throws -> MarkReadResult {
        try await APIClient.request("/chat/rooms/\(roomId)/read", body: ["lastSeq": lastSeq], token: token)
    }

    /// 修改房间名称(仅创建者) —— nameEnc 由客户端用 AES-GCM 加密(roomId 为 AAD)，服务器始终存密文
    struct RenameResult: Decodable { let ok: Bool; let room: RoomMeta? }
    static func renameRoom(_ roomId: String, nameEnc: String, token: String) async throws -> RenameResult {
        try await APIClient.request("/chat/rooms/\(roomId)", method: "PATCH", body: ["nameEnc": nameEnc], token: token)
    }

    /// 在线成员列表
    static func online(_ roomId: String, token: String) async throws -> OnlineResult {
        try await APIClient.request("/chat/rooms/\(roomId)/online", token: token)
    }

    /// 转发消息到其他房间
    static func forward(_ targetRoomId: String, sourceMsgId: String, srcRoomId: String, cipher: String, iv: String, kind: String, meta: String?, token: String) async throws -> SendResult {
        var body: [String: Any] = [
            "sourceMsgId": sourceMsgId,
            "srcRoomId": srcRoomId,
            "cipher": cipher,
            "iv": iv,
            "kind": kind
        ]
        if let meta { body["meta"] = meta }
        body["ts"] = Int64(Date().timeIntervalSince1970 * 1000)
        let result: SendResult = try await APIClient.request("/chat/rooms/\(targetRoomId)/forward", body: body, token: token)
        return result
    }

    /// 退出房间
    static func leaveRoom(_ roomId: String, token: String) async throws -> Empty {
        try await APIClient.request("/chat/rooms/\(roomId)/leave", method: "POST", token: token)
    }
}

// MARK: - 邀请链接(与 server/src/routes/invite.ts 对齐:链接 + 6 位验证码,密钥走 #fragment)

enum InviteAPI {
    struct CreateResult: Decodable {
        let ok: Bool
        let inviteId: String
        let roomId: String
        let code: String
        let expiresAt: Int64
        let codeExpiresAt: Int64
        let link: String
    }

    struct InfoResult: Decodable {
        let ok: Bool
        let inviteId: String
        /// 未验证码前服务端不再下发 roomId(防绕过邀请码直读历史),仅 join 成功后返回
        let roomId: String?
        let codeExpired: Bool
        let roomExpired: Bool
        let roomStatus: String
        let messageCount: Int
        let roomKind: String
    }

    struct JoinResult: Decodable {
        let ok: Bool
        let roomId: String
        let anonId: String
        let displayName: String
        let wsToken: String
        let wsUrl: String
    }

    /// 创建邀请(返回 6 位验证码 + 链接;客户端自行把 #k=<sessionKey> 拼进分享链接)
    static func create() async throws -> CreateResult {
        try await APIClient.request("/invite/create", method: "POST")
    }

    /// 邀请信息(打开链接后检查房间状态)
    static func info(_ inviteId: String) async throws -> InfoResult {
        try await APIClient.request("/invite/\(inviteId)")
    }

    /// 校验验证码 + 加入房间(游客或账号身份)→ 颁发短期 WS 令牌
    static func join(_ inviteId: String, code: String, token: String?, anonId: String?) async throws -> JoinResult {
        var body: [String: Any] = ["code": code]
        if let token, !token.isEmpty { body["token"] = token }
        if let anonId, !anonId.isEmpty { body["anonId"] = anonId }
        let result: InviteAPI.JoinResult = try await APIClient.request("/invite/\(inviteId)/join", body: body)
        return result
    }
}

// MARK: - 好友系统(与 server/src/routes/friends.ts 对齐;脱敏:仅 handle + 掩码号码)
enum FriendsAPI {
    struct Friend: Decodable, Identifiable, Hashable {
        let userId: Int
        let handle: String
        /// 显示名(用户自取的昵称,缺省 = 账号 ID)
        let nickname: String?
        let hasAvatar: Bool?
        let avatarUpdatedAt: Int64?
        let phoneMasked: String?
        let emailMasked: String?
        let addedAt: Int64
        let initiator: String   // "mine" | "theirs"
        var id: Int { userId }
        /// 展示用名称:昵称 → 账号 ID
        var displayName: String { (nickname?.isEmpty == false ? nickname! : handle) }
    }

    struct SearchUser: Decodable, Identifiable, Hashable {
        let userId: Int
        let handle: String
        let nickname: String?
        let hasAvatar: Bool?
        let avatarUpdatedAt: Int64?
        let phoneMasked: String?
        let emailMasked: String?
        var isFriend: Bool   // var:搜索后本地乐观更新(添加成功即翻 true)
        var id: Int { userId }
        var displayName: String { (nickname?.isEmpty == false ? nickname! : handle) }
    }

    struct FriendsResult: Decodable {
        let ok: Bool
        let friends: [Friend]
    }

    struct SearchResult: Decodable {
        let ok: Bool
        let users: [SearchUser]
    }

    /// 我的好友列表
    static func list(token: String) async throws -> [Friend] {
        let result: FriendsResult = try await APIClient.request("/friends", token: token)
        return result.friends
    }

    /// 搜索用户(handle 模糊 / 掩码号码末 4 位;全数字 ≥4 位按号码搜)
    static func search(_ query: String, token: String) async throws -> [SearchUser] {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let result: SearchResult = try await APIClient.request("/friends/search?query=\(q)", token: token)
        return result.users
    }

    /// 添加好友(双向互加,幂等)
    static func add(_ userId: Int, token: String) async throws {
        let body: [String: Any] = ["userId": userId]
        let _: Empty = try await APIClient.request("/friends", method: "POST", body: body, token: token)
    }

    /// 移除好友(幂等)
    static func remove(_ userId: Int, token: String) async throws {
        let _: Empty = try await APIClient.request("/friends/\(userId)", method: "DELETE", token: token)
    }

    /// 我的黑名单
    struct BlockItem: Decodable, Identifiable {
        let id: Int
        let handle: String?
        let nickname: String?
        let avatarUpdatedAt: Int64?
    }
    struct BlocksResult: Decodable { let ok: Bool; let blocks: [BlockItem] }
    static func blocks(token: String) async throws -> BlocksResult {
        try await APIClient.request("/friends/blocks", token: token)
    }

    /// 拉黑(幂等)
    static func block(_ userId: Int, token: String) async throws {
        let _: Empty = try await APIClient.request("/friends/blocks/\(userId)", method: "POST", token: token)
    }

    /// 取消拉黑(幂等)
    static func unblock(_ userId: Int, token: String) async throws {
        let _: Empty = try await APIClient.request("/friends/blocks/\(userId)", method: "DELETE", token: token)
    }

    /// 举报用户
    static func report(_ userId: Int, reason: String, token: String) async throws {
        let body: [String: Any] = ["userId": userId, "reason": reason]
        let _: Empty = try await APIClient.request("/friends/report", method: "POST", body: body, token: token)
    }
}

// MARK: - 附件
enum AttachmentAPI {
    struct UploadResult: Decodable {
        let ok: Bool
        let attId: String
        let size: Int
    }

    /// 上傳加密附件
    static func upload(roomId: String, mimeType: String, data: Data, token: String) async throws -> UploadResult {
        let path = "/attachments?roomId=\(roomId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")&declaredMime=\(mimeType.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
        let bytes = try await APIClient.requestData(path, method: "POST", bodyData: data, contentType: "application/octet-stream", token: token)
        return try JSONDecoder().decode(UploadResult.self, from: bytes)
    }
    
    /// 下載加密附件
    static func download(attId: String, token: String) async throws -> Data {
        let path = "/attachments/\(attId)"
        return try await APIClient.requestData(path, method: "GET", token: token)
    }
}

// 服务器成功但不返回 body 的响应
struct Empty: Decodable {}

// MARK: - 林币(虚拟货币;与 server/src/routes/coins.ts 逐字对齐)

enum CoinsAPI {
    struct BalanceResult: Decodable {
        let ok: Bool
        let coins: Int
    }

    struct Txn: Decodable {
        let amount: Int
        let balance: Int
        let kind: String
        let counterId: Int?
        let note: String?
        let ts: Int64
    }

    struct TxnsResult: Decodable {
        let ok: Bool
        let transactions: [Txn]
    }

    /// v2:转账改为挂起式(pending),领取后对方才入账;响应带 transferId/status/expiresAt
    struct TransferResult: Decodable {
        let ok: Bool
        let fromBalance: Int
        let toBalance: Int?
        let transferId: Int?
        let status: String?
        let expiresAt: Int64?
        let roomId: String?
    }

    /// 我收到的待领取转账(GET /coins/transfers/pending)
    struct PendingTransfer: Decodable, Identifiable, Equatable {
        let id: Int
        let from: Int
        let fromNick: String?
        let amount: Int
        let note: String?
        let status: String
        let expiresAt: Int64?
    }

    struct PendingResult: Decodable {
        let ok: Bool
        let transfers: [PendingTransfer]
    }

    /// 领取转账结果(POST /coins/transfers/:id/claim)
    struct ClaimTransferResult: Decodable {
        let ok: Bool
        let amount: Int
        let balance: Int
        let fromNick: String?
    }

    /// 单笔转账终态(GET /coins/transfers/:id)
    struct TransferDetail: Decodable, Equatable {
        let id: Int
        let from: Int
        let fromNick: String?
        let to: Int?
        let toNick: String?
        let amount: Int
        let note: String?
        let status: String
        let expiresAt: Int64?
        let claimedAt: Int64?
        let mine: Bool?
    }

    struct TransferDetailResult: Decodable {
        let ok: Bool
        let transfer: TransferDetail
    }

    /// 群红包(POST /coins/redpack/send、GET /coins/redpack/:id 同构)
    struct RedpackInfo: Decodable, Equatable {
        let id: Int
        let roomId: String?
        let senderId: Int?
        let senderNick: String?
        let amount: Int
        let count: Int
        let remainAmount: Int?
        let remainCount: Int?
        let status: String
        let note: String?
        let expiresAt: Int64?
        let isRandom: Bool?
        let claimedCount: Int?
        let myShare: Int?
    }

    struct RedpackSendResult: Decodable {
        let ok: Bool
        let rp: RedpackInfo
    }

    struct RedpackDetailResult: Decodable {
        let ok: Bool
        let rp: RedpackInfo
    }

    struct ClaimRedpackResult: Decodable {
        let ok: Bool
        let amount: Int
        let remainCount: Int
    }

    struct RedeemResult: Decodable {
        let ok: Bool
        let amount: Int
        let balance: Int
    }

    struct ChargeOrder: Decodable {
        let orderId: String
        let amount: Int
        let channel: String
        let status: String
        let instruction: String
    }
    struct ChargeResult: Decodable {
        let ok: Bool
        let order: ChargeOrder
    }

    /// 我的余额(GET /coins)
    static func balance(token: String) async throws -> Int {
        let result: BalanceResult = try await APIClient.request("/coins", token: token)
        return result.coins
    }

    /// 林币流水(最近 100 条)
    static func transactions(token: String) async throws -> [Txn] {
        let result: TxnsResult = try await APIClient.request("/coins/transactions", token: token)
        return result.transactions
    }

    /// 林币转账(好友互转;余额不足 402,限流 429)
    static func transfer(toUserId: Int, amount: Int, note: String?, token: String) async throws -> TransferResult {
        var body: [String: Any] = ["toUserId": toUserId, "amount": amount]
        if let note, !note.isEmpty { body["note"] = note }
        let result: TransferResult = try await APIClient.request("/coins/transfer", body: body, token: token)
        return result
    }

    /// 兑换充值码入账(code_used 409 / code_expired 410 / code_not_found 404)
    static func redeem(code: String, token: String) async throws -> RedeemResult {
        let result: RedeemResult = try await APIClient.request("/coins/redeem", body: ["code": code], token: token)
        return result
    }

    /// 充值下单(人工对账:生成订单号,线下付款后管理员确认到账;预留 channel 扩展官方商户 API)
    static func charge(amount: Int, channel: String, token: String) async throws -> ChargeResult {
        let result: ChargeResult = try await APIClient.request("/coins/charge", body: ["amount": amount, "channel": channel], token: token)
        return result
    }

    // MARK: - v2 挂起式转账 / 群红包

    /// 我收到的待领取转账(过期的由服务端懒判退回,不返回)
    static func pendingTransfers(token: String) async throws -> [PendingTransfer] {
        let result: PendingResult = try await APIClient.request("/coins/transfers/pending", token: token)
        return result.transfers
    }

    /// 领取转账(仅收款方;409 expired / already_claimed)
    static func claimTransfer(id: Int, token: String) async throws -> ClaimTransferResult {
        try await APIClient.request("/coins/transfers/\(id)/claim", method: "POST", token: token)
    }

    /// 单笔转账终态(卡片刷新用)
    static func transferDetail(id: Int, token: String) async throws -> TransferDetail {
        let result: TransferDetailResult = try await APIClient.request("/coins/transfers/\(id)", token: token)
        return result.transfer
    }

    /// 发群红包(金额 >= 份数;份数 <= 群成员数-1)
    static func sendRedpack(roomId: String, totalAmount: Int, totalCount: Int,
                            isRandom: Bool = true, note: String?, token: String) async throws -> RedpackInfo {
        var body: [String: Any] = [
            "roomId": roomId,
            "totalAmount": totalAmount,
            "totalCount": totalCount,
            "isRandom": isRandom,
        ]
        if let note, !note.isEmpty { body["note"] = note }
        let result: RedpackSendResult = try await APIClient.request("/coins/redpack/send", body: body, token: token)
        return result.rp
    }

    /// 抢红包(每人一份;409 finished / already_claimed / expired)
    static func claimRedpack(id: Int, token: String) async throws -> ClaimRedpackResult {
        try await APIClient.request("/coins/redpack/\(id)/claim", method: "POST", token: token)
    }

    /// 红包详情(含 claimedCount / myShare,卡片终态刷新用)
    static func redpackDetail(id: Int, token: String) async throws -> RedpackInfo {
        let result: RedpackDetailResult = try await APIClient.request("/coins/redpack/\(id)", token: token)
        return result.rp
    }
}

// MARK: - 林币卡片状态映射

extension CoinsAPI.TransferDetail {
    var cardState: CoinCardState {
        CoinCardState(status: status, remainCount: nil, myShare: nil,
                      fromNick: fromNick, amount: amount, count: nil,
                      note: note, loaded: true)
    }
}

extension CoinsAPI.RedpackInfo {
    var cardState: CoinCardState {
        CoinCardState(status: status, remainCount: remainCount, myShare: myShare,
                      fromNick: senderNick, amount: amount, count: count,
                      note: note, loaded: true)
    }
}

// MARK: - 用户头像(与 server/src/routes/avatars.ts 对齐)

enum AvatarAPI {
    struct UploadResult: Decodable {
        let ok: Bool
        let hasAvatar: Bool?
        let avatarUpdatedAt: Int64?
        let size: Int?
    }

    /// 上传/更换我的头像(JPEG 原始字节;iOS 端已压到 512px 方图并剔除 EXIF)
    static func upload(jpeg: Data, token: String) async throws -> UploadResult {
        let bytes = try await APIClient.requestData(
            "/avatars", method: "POST", bodyData: jpeg,
            contentType: "image/jpeg", token: token
        )
        return try JSONDecoder().decode(UploadResult.self, from: bytes)
    }

    /// 删除我的头像
    static func delete(token: String) async throws {
        let _: Empty = try await APIClient.request("/avatars", method: "DELETE", token: token)
    }

    /// 拉取某个用户的头像字节(仅本人/好友/同会话成员可见;无头像或无权访问 → 404)
    /// ⚠️ 强制绕过 URLCache:服务端 Cache-Control max-age=600,默认会话会让 URLCache
    ///    在 10 分钟内直接回旧图(换/删头像后仍显示上一张)。头像改动是低频事件,
    ///    每次直连服务器,保证"删了就回默认、换了就是新的"。
    static func download(userId: Int, token: String) async throws -> Data {
        var req = URLRequest(url: APIClient.url("/avatars/\(userId)"))
        req.cachePolicy = .reloadIgnoringLocalCacheData
        // 与 makeRequest 一致: 禁 HTTP/3(自签证书通道 QUIC 不走 pinning 委托)
        if #available(iOS 14.0, *) { req.assumesHTTP3Capable = false }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await APIClient.sendRaw(req)
    }
}

// MARK: - 收藏消息
struct StarredMsg: Decodable, Identifiable {
    let id: String
    let roomId: String
    let seq: Int
    let ts: Int64
    let kind: String
    let metaEnc: String?
    /// 服务端已不再下发(内部相对路径);保留为可选仅为兼容旧后端
    let cipherPath: String?
    let iv: String
}

enum StarredAPI {
    /// 收藏消息
    static func star(_ msgId: String, token: String) async throws {
        let _: Empty = try await APIClient.request("/chat/messages/\(msgId)/star", method: "POST", token: token)
    }

    /// 取消收藏
    static func unstar(_ msgId: String, token: String) async throws {
        let _: Empty = try await APIClient.request("/chat/messages/\(msgId)/star", method: "DELETE", token: token)
    }

    /// 获取我的收藏列表
    static func list(token: String) async throws -> [StarredMsg] {
        struct R: Decodable { let ok: Bool; let starred: [StarredMsg] }
        let result: R = try await APIClient.request("/chat/starred", token: token)
        return result.starred
    }
}
