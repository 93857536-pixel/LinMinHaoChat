import Foundation

/// 林币 WS 事件里的转账载荷(type=coin_transfer / coin_transfer_update)
struct CoinTransferFrame: Decodable {
    let id: Int
    let from: Int?
    let to: Int?
    let amount: Int?
    let note: String?
    let status: String?
    let expiresAt: Int64?
}

/// 林币 WS 事件里的红包载荷(type=coin_redpack)
struct CoinRpFrame: Decodable {
    let id: Int
    let roomId: String?
    let senderId: Int?
    let senderNick: String?
    let amount: Int?
    let count: Int?
    let remainAmount: Int?
    let remainCount: Int?
    let status: String?
    let note: String?
    let expiresAt: Int64?
}

/// WebSocket 帧 —— 与 web/src/ws.ts 的 WsMsg 对应
struct WsFrame: Decodable {
    let type: String
    let roomId: String?
    let seq: Int?
    let id: String?
    let senderId: Int?
    let anonId: String?
    let ts: Int64?
    let kind: String?
    let onlineIps: Int?
    let online: [String]?
    let serverTime: Int64?
    let t: Int64?
    let error: String?
    /// read 帧:reader 的 userId
    let userId: Int?
    /// read 帧:已读到的最新 seq
    let lastSeq: Int?
    /// 消息文本(当 kind=msg 且有 plainText 时直接展示,跳过解密)
    let plainText: String?

    // MARK: 林币 v2 事件字段
    /// coin_transfer / coin_transfer_update
    let transfer: CoinTransferFrame?
    /// coin_redpack
    let rp: CoinRpFrame?
    /// coin_redpack_* 事件的红包 ID
    let rpId: Int?
    /// coin_redpack_claim:剩余份数
    let remainCount: Int?
    /// coin_redpack_update:refunded | finished
    let status: String?
    /// coin_redpack_my_share:我抢到的金额
    let amount: Int?
    /// coin_redpack_claim:最后抢到的人
    let lastClaimerId: Int?
    /// recall / reaction / mention 帧:消息 ID
    let msgId: String?
    /// reaction 帧:emoji
    let emoji: String?
    /// reaction 帧:added | removed | changed
    let action: String?
    /// announcement 帧:加密公告文本
    let announcementEnc: String?
    let announcementAt: Int64?

    private enum CodingKeys: String, CodingKey {
        case type, roomId, seq, id, senderId, anonId, ts, kind, onlineIps, online, serverTime, t, error
        case userId, lastSeq, plainText
        case transfer, rp, rpId, remainCount, status, amount, lastClaimerId
        case msgId, emoji, action, announcementEnc, announcementAt
    }

    /// online 可能是 [number] 或 [string],统一转成 [String]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(String.self, forKey: .type)
        roomId = try c.decodeIfPresent(String.self, forKey: .roomId)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        senderId = try c.decodeIfPresent(Int.self, forKey: .senderId)
        anonId = try c.decodeIfPresent(String.self, forKey: .anonId)
        ts = try c.decodeIfPresent(Int64.self, forKey: .ts)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        onlineIps = try c.decodeIfPresent(Int.self, forKey: .onlineIps)
        online = Self.decodeOnline(from: c)
        serverTime = try c.decodeIfPresent(Int64.self, forKey: .serverTime)
        t = try c.decodeIfPresent(Int64.self, forKey: .t)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        userId = try c.decodeIfPresent(Int.self, forKey: .userId)
        lastSeq = try c.decodeIfPresent(Int.self, forKey: .lastSeq)
        plainText = try c.decodeIfPresent(String.self, forKey: .plainText)
        transfer = try? c.decodeIfPresent(CoinTransferFrame.self, forKey: .transfer)
        rp = try? c.decodeIfPresent(CoinRpFrame.self, forKey: .rp)
        rpId = try c.decodeIfPresent(Int.self, forKey: .rpId)
        remainCount = try c.decodeIfPresent(Int.self, forKey: .remainCount)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        amount = try c.decodeIfPresent(Int.self, forKey: .amount)
        lastClaimerId = try c.decodeIfPresent(Int.self, forKey: .lastClaimerId)
        msgId = try c.decodeIfPresent(String.self, forKey: .msgId)
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji)
        action = try c.decodeIfPresent(String.self, forKey: .action)
        announcementEnc = try c.decodeIfPresent(String.self, forKey: .announcementEnc)
        announcementAt = try c.decodeIfPresent(Int64.self, forKey: .announcementAt)
    }

    private static func decodeOnline(from c: KeyedDecodingContainer<CodingKeys>) -> [String]? {
        if let strs = try? c.decodeIfPresent([String].self, forKey: .online) { return strs }
        if let nums = try? c.decodeIfPresent([Int].self, forKey: .online) { return nums.map(String.init) }
        return nil
    }
}

/// URLSessionWebSocketDelegate 桥接:捕获 open / close code(4001 等)
private final class WSDelegate: NSObject, URLSessionWebSocketDelegate {
    var onOpen: (() -> Void)?
    var onClose: ((Int) -> Void)?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        onOpen?()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        // URLSessionWebSocketTask.CloseCode(rawValue: 4001) 可用;rawValue 就是整数
        onClose?(closeCode.rawValue)
    }

    /// TLS 挑战: 国内直连通道(112.126.79.9)自签证书靠 SPKI pin 放行
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        PinnedTrust.handleTLSChallenge(challenge, completionHandler)
    }

    // ⚠️ 签名必须是 (any Error)? —— 写成 NSError? 时系统不认为实现了协议可选方法,
    //    该方法永远不会被调用 → 断网/超时/握手失败后无人触发重连, status 永远停在 connecting。
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        // 传输级错误(断网/超时)不算服务器主动 close;此处仅当未收到 close 帧时触发
        guard let error = error else { return }
        if (error as NSError).code != NSURLErrorCancelled {
            onClose?(-1)
        }
    }
}

/// WebSocket 客户端 —— 与 web/src/ws.ts 行为一致:
/// - 连接 wss://chat.linminhao.top/ws?wsToken=<短令牌>
/// - 25s 心跳 ping
/// - 收到 msg 帧后由上层拉取历史增量(pullNew,本端不做补发)
/// - 断线指数退避重连(1s→15s);**复用同一短令牌**(服务器 5 分钟内允许重复连接,
///   避免每次重连重新 join 触发限流 429);令牌失效(服务器 4001 关闭)时由上层重新 join
final class WebSocketClient {
    enum Status: Equatable {
        case idle, connecting, connected, reconnecting, closed
    }

    var onFrame: ((WsFrame) -> Void)?
    var onStatusChange: ((Status) -> Void)?
    /// 服务器以 4001 关闭(令牌失效/过期)时回调,上层应重新 join 拿新令牌并更新 URL
    var onAuthExpired: (() -> Void)?

    private(set) var status: Status = .idle {
        didSet { if oldValue != status { onStatusChange?(status) } }
    }

    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var delegate: WSDelegate?
    private var heartbeat: Timer?
    private var reconnectAttempt = 0
    private var reconnectWork: Task<Void, Never>?
    private var shouldReconnect = false
    private var pendingUrl: URL?
    /// 连接稳定性计时:open 后存活 60s 才把退避计数归零(见 handleOpen/startStableWatch)。
    /// 旧实现 handleOpen 立即清零 → 4001 场景(升级成功又被服务器 4001 关闭)每轮 delay 恒 1s,
    /// maxReconnectDelay(如 429 时设的 60s)完全失效,形成 1Hz 重连风暴。
    private var stableWatch: Timer?
    private var generation = 0
    /// 重连退避上限(秒)。默认 15;上层在 429 限流时调大(如 60),避免重连风暴打爆限流。
    var maxReconnectDelay = 15

    init() {
        let d = WSDelegate()
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        // 带证书 pinning 委托: domestic 通道 wss://112.126.79.9 的自签证书靠 pin 放行
        session = URLSession(configuration: cfg, delegate: d, delegateQueue: .main)
        delegate = d
        d.onOpen = { [weak self] in self?.handleOpen() }
        d.onClose = { [weak self] code in self?.handleDisconnect(closeCode: code) }
    }

    deinit {
        heartbeat?.invalidate()
        stableWatch?.invalidate()
        session.invalidateAndCancel()
    }

    /// 连接(wsUrl 通常来自 join 返回的 wsUrl + 短令牌)。
    /// 重连前先取消已排期的重连任务、停掉稳定计时、断开旧 socket —— 否则 4001 场景下
    /// 「上层 join 拿新令牌 connect()」与「旧 socket 的 1s 重连任务」会双开 socket,旧连接泄漏。
    func connect(url: URL) {
        pendingUrl = url
        shouldReconnect = true
        reconnectAttempt = 0
        reconnectWork?.cancel()
        reconnectWork = nil
        stableWatch?.invalidate()
        stableWatch = nil
        if let old = task {
            task = nil
            old.cancel(with: .goingAway, reason: nil)
        }
        open(url: url)
    }

    /// 更新待重连 URL(令牌失效 4001 后上层重新 join 拿到新短令牌时调用)
    func updatePendingUrl(_ url: URL) {
        pendingUrl = url
    }

    /// 主动断开(离开房间,不再重连)
    func disconnect() {
        shouldReconnect = false
        reconnectWork?.cancel()
        reconnectWork = nil
        heartbeat?.invalidate()
        heartbeat = nil
        stableWatch?.invalidate()
        stableWatch = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        status = .closed
    }

    /// 发送任意 JSON 可序列化对象
    func send(_ object: [String: Any]) {
        guard status == .connected, let task else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let s = String(data: data, encoding: .utf8) else { return }
        task.send(.string(s)) { _ in }
    }

    private func open(url: URL) {
        generation += 1
        let gen = generation
        status = .connecting
        // 用 URLRequest 建 WS 任务: 必须禁用 HTTP/3(QUIC), 否则国内直连通道的
        // 自签证书在 QUIC 路径上会被系统直接拒绝(-9802), 不走我们的 pin 回调。
        var req = URLRequest(url: url)
        if #available(iOS 14.0, *) { req.assumesHTTP3Capable = false }
        let task = session.webSocketTask(with: req)
        self.task = task
        task.resume()
        startHeartbeat()
        // 仅当前 generation 的 socket 才递归收帧,避免旧 socket 的残留回调污染新连接
        receiveLoop(task: task, gen: gen)
    }

    private func handleOpen() {
        status = .connected
        // ⚠️ 不在这里立即清零退避计数(旧 bug:4001 死循环下每轮 delay 恒 1s,退避形同虚设)。
        // 连接稳定存活 60s 后才归零:反复快速断开的场景(令牌失效/限流)保持指数退避。
        stableWatch?.invalidate()
        let t = Timer(timeInterval: 60, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.reconnectAttempt = 0
            self.stableWatch = nil
        }
        RunLoop.main.add(t, forMode: .common)
        stableWatch = t
    }

    private func receiveLoop(task: URLSessionWebSocketTask, gen: Int) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let s) = message,
                   let data = s.data(using: .utf8),
                   let frame = try? JSONDecoder().decode(WsFrame.self, from: data) {
                    self.onFrame?(frame)
                }
                if self.task === task && self.generation == gen { self.receiveLoop(task: task, gen: gen) }
            case .failure:
                // 传输级断开:delegate 的 didCompleteWithError 会触发 handleDisconnect(-1)
                break
            }
        }
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        let timer = Timer(timeInterval: 25, repeats: true) { [weak self] _ in
            self?.send(["type": "ping"])
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private func handleDisconnect(closeCode: Int) {
        // didCloseWith 与 didCompleteWithError 可能对同一断连各回调一次 —— 已无 active task 时直接返回,
        // 杜绝双 reconnectWork。
        guard task != nil else { return }
        heartbeat?.invalidate()
        heartbeat = nil
        stableWatch?.invalidate()
        stableWatch = nil
        task = nil
        // 服务器 4001 = 短令牌失效/过期:通知上层重新 join 拿新令牌(web 同策略)
        if closeCode == 4001 {
            onAuthExpired?()
        }
        guard shouldReconnect else {
            status = .closed
            return
        }
        status = .reconnecting
        // 指数退避:1,2,4,8,…秒。⚠️ 必须给移位封顶 —— reconnectAttempt 只增不减(服务端不可达时
        // 不会 handleOpen 归零),attempt=63 时 1<<63 == Int.min,min() 后 UInt64(delay) 直接 trap。
        let delay = min(maxReconnectDelay, 1 << min(reconnectAttempt, 5))
        reconnectAttempt += 1
        let gen = generation
        reconnectWork = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            // 只有发起本次重连的 generation 才继续;期间若上层已 connect(换令牌)或 disconnect,
            // generation/shouldReconnect 变化则放弃,避免与旧 socket 双开连接。
            guard let self, !Task.isCancelled, self.generation == gen,
                  self.shouldReconnect, let url = self.pendingUrl else { return }
            self.open(url: url)
        }
    }
}
