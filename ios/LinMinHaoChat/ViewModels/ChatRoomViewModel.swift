import CryptoKit
import Foundation
import SwiftUI
import UserNotifications

/// 账号聊天逻辑 —— 与 web Chat.tsx 行为对齐:
/// 拉密钥包(我的设备)→ ECDH 解包会话密钥 → 拉历史 → WS(jwt)订阅房间 → 发消息(seq 冲突自愈)
@MainActor
final class ChatRoomViewModel: ObservableObject {
    @Published var messages: [DecryptedMsg] = []
    @Published var onlineIps: Int?
    /// 在线人数(来自 presence 帧 online 数组长度;群聊展示更直观)
    @Published var onlineCount: Int?
    @Published var statusText = "连接中…"
    @Published var isReady = false
    /// 房间初始化(拉密钥/历史)是否失败: 区分「加载中」与「加载失败」, 失败态才显示重试入口
    @Published var loadFailed = false
    @Published var errorMessage: String?
    /// 对方正在输入(4 秒内无后续 typing 帧自动复位)
    @Published var peerTyping = false
    /// 林币卡片终态缓存(key: "t<transferId>" / "r<redpackId>")
    @Published var coinStates: [String: CoinCardState] = [:]
    /// 群公告(加密文本)与更新时间
    @Published var announcementEnc: String?
    @Published var announcementAt: Int64?

    let roomId: String
    private var token: String        // 账号 JWT(4001 后可被静默续签刷新,故为 var)
    private let identity: DeviceIdentity
    private var keyCache: SymmetricKey?

    /// 公开 currentSessionKey (供 ChatView 使用)
    var currentSessionKey: SymmetricKey? { keyCache }
    private var lastSeq = 0
    private var sending = false
    private var hasConnectedBefore = false
    /// 服务端上报的该用户已读到的最高 seq(0 = 未知)
    private var readSeq = 0
    private var lastTypingSent = 0.0
    private var typingResetTask: Task<Void, Never>?

    private let ws = WebSocketClient()
    let audioPlayer = AVAudioPlayerCache()

    init(roomId: String, token: String, identity: DeviceIdentity) {
        self.roomId = roomId
        self.token = token
        self.identity = identity
    }

    // MARK: - 生命周期
    func start() async {
        ws.onFrame = { [weak self] frame in
            Task { @MainActor in self?.handle(frame: frame) }
        }
        ws.onStatusChange = { [weak self] status in
            Task { @MainActor in self?.handle(status: status) }
        }
        ws.onAuthExpired = { [weak self] in
            Task { @MainActor in self?.refreshWsToken() }
        }
        await openRoom()
    }

    func leave() {
        ws.disconnect()
    }

    // MARK: - 房间初始化
    private func openRoom() async {
        statusText = "加载房间…"
        loadFailed = false
        guard let myKeys = try? IdentityStore.load() else {
            errorMessage = "本机身份密钥缺失,请重新登录"
            loadFailed = true
            return
        }
        do {
            // 1. 拉取"我的"设备 wrapped keys,逐个尝试 ECDH 解包
            let keysResult = try await KeysAPI.roomKeys(roomId, deviceId: identity.deviceId, token: token)
            var key: SymmetricKey?
            for wrapped in keysResult.keys {
                do {
                    key = try IdentityCrypto.unwrapSessionKey(wrapped: wrapped, myKeys: myKeys)
                    if key != nil { break }
                } catch { /* 尝试下一个设备密钥 */ }
            }
            guard let sessionKey = key else {
                errorMessage = "无法解包会话密钥:你不是本房间成员"
                loadFailed = true
                return
            }
            keyCache = sessionKey

            // 2. 房间元数据(公告等)
            if let meta = try? await ChatAPI.room(roomId, token: token).room {
                announcementEnc = meta.announcementEnc
                announcementAt = meta.announcementAt
            }

            // 3. 拉取历史消息
            await loadHistory()

            // 3. 连接 WebSocket(账号 JWT)
            connectWs()
        } catch {
            errorMessage = "加载失败:\(error.localizedDescription)"
            loadFailed = true
        }
    }

    private func loadHistory() async {
        do {
            // 首屏取【最新一页】而非最旧:服务端 beforeSeq>0 走 seq DESC = 最新 N 条。
            // 旧写法 afterSeq=0 返回最早 100 条,导致长房间新消息不可见、lastSeq 落后引发
            // 409 跳段永久丢消息、markRead 压在错误位置。传 Int.max 恒为"取最新"。
            let result = try await ChatAPI.history(roomId, afterSeq: 0, beforeSeq: .max, limit: 100, token: token)
            append(messages: result.messages, replacing: true)
            isReady = true
            statusText = "已连接 · 端到端加密"
        } catch {
            statusText = "拉取历史失败:\(error.localizedDescription)"
        }
    }

    private func pullNew() async {
        do {
            let result = try await ChatAPI.history(roomId, afterSeq: lastSeq, limit: 100, token: token)
            append(messages: result.messages, replacing: false)
        } catch {
            // 静默,等下次事件重试
        }
    }

    private func append(messages: [ChatMsg], replacing: Bool) {
        var newItems: [DecryptedMsg] = []
        guard let sessionKey = keyCache else { return }

        for m in messages where m.seq > lastSeq {
            guard let decrypted = decrypt(m, sessionKey: sessionKey) else { continue }
            newItems.append(decrypted)
        }
        newItems.sort { $0.seq < $1.seq }
        guard !newItems.isEmpty else { return }

        lastSeq = max(lastSeq, newItems.last!.seq)
        if replacing {
            self.messages = newItems
        } else {
            self.messages.append(contentsOf: newItems)
            self.messages.sort { $0.seq < $1.seq }
        }
        // 标记已读(元数据,不阻塞 UI)
        if lastSeq > 0 {
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await ChatAPI.markRead(self.roomId, lastSeq: self.lastSeq, token: self.token)
            }
        }
        // 更新聊天列表预览(本地缓存,不上传)
        updatePreview()
        // 非自己发的消息:通知/角标。⚠️ 不再在这里判 isBackgrounded ——
        // 旧实现 `if !otherMsgs.isEmpty && AppState.shared.isBackgrounded == false` 与
        // onNewMessage 内部 `guard !isAppInForeground()` 互相否定 → 通知永远不发出。
        // 前台/后台由 NotificationManager 自己判断(前台只更角标,后台弹窗)。
        let otherMsgs = newItems.filter { !$0.mine }
        if !otherMsgs.isEmpty {
            // App 在前台但不在当前房间:发通知
            Task { await NotificationManager.shared.onNewMessage(
                inRoom: roomId,
                senderLabel: otherMsgs.first?.label,
                text: otherMsgs.first?.text ?? ""
            ) }
        }
    }

    private func decrypt(_ m: ChatMsg, sessionKey: SymmetricKey) -> DecryptedMsg? {
        let mine = m.senderId == AppState.shared.userId
        let label = mine ? "我" : (m.senderId.map { "账号\($0)" } ?? "未知")
        // 已撤回: 密文已被服务端删除, 直接构造占位气泡
        if m.recalled == true {
            var r = DecryptedMsg(id: m.id, seq: m.seq, label: label, mine: mine,
                                 text: "", ts: m.ts, kind: "msg", att: nil)
            r.isRecalled = true
            r.reactions = m.reactions ?? []
            return r
        }
        let payload = MessageCrypto.EncryptedPayload(iv: m.iv, ct: m.cipher)
        guard let raw = try? MessageCrypto.decryptMessage(sessionKey: sessionKey, payload: payload, roomId: roomId, seq: m.seq, ts: m.ts) else {
            return nil
        }
        let body = MessageCrypto.decodeMessageBody(raw: raw)

        var att: DecryptedMsg.AttachmentInfo?
        if let a = body.attachment {
            att = DecryptedMsg.AttachmentInfo(attId: a.attId ?? "", name: a.name, size: a.size, mime: a.mime, duration: a.duration)
        }

        // 林币卡片(kind=coin):密文体带 c=transfer|redpack
        let coin = body.coin
        // 语音(audio/*)显示成「🎙️ 语音 (Ns)」而不是附件名 voice.m4a;
        // 点击由 MessageBubbleView.onTapGesture 触发 onPlayVoice 播放(见 ChatView)。
        var displayText: String = coin?.previewText ?? body.attachment?.name ?? body.text ?? "(无法解析的消息)"
        if coin == nil, let a = body.attachment, a.mime.hasPrefix("audio/") {
            displayText = a.duration.map { "🎙️ 语音 (\($0)s)" } ?? "🎙️ 语音"
        }

        return DecryptedMsg(
            id: m.id, seq: m.seq, label: label, mine: mine,
            text: displayText,
            ts: m.ts, kind: m.kind, att: att,
            // 历史消息带我自己的已读态只来自「收到对方 read 帧」的实时路径;重进聊天后
            // 自己的全部历史消息 isRead=false 显示成空心圆「未读」, 与刚发出的实心对勾不一致。
            // 自己发的历史消息一律视为已送达/已读(服务端并不下发逐条已读位)。
            isRead: mine,
            quoteText: body.quote,
            coin: coin,
            reactions: m.reactions ?? [],
            expiresAt: m.expiresAt
        )
    }

    // MARK: - WebSocket(账号:携带 JWT)
    private func connectWs() {
        guard let url = buildWsURL() else {
            errorMessage = "无法连接实时服务"
            return
        }
        ws.connect(url: url)
    }

    private func buildWsURL() -> URL? {
        guard var comps = URLComponents(string: "wss://\(AppEnvironment.host)/ws") else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        return comps.url
    }

    /// 连接建立后订阅房间
    func subscribe() {
        ws.send(["type": "subscribe", "roomId": roomId])
    }

    private func handle(status: WebSocketClient.Status) {
        switch status {
        case .connected:
            subscribe()
            statusText = "已连接 · 端到端加密"
            if hasConnectedBefore {
                Task { await pullNew() }
            }
            hasConnectedBefore = true
            // 林币:连上后补拉一次待领取转账(离线期间的 coin_transfer 不会补推)
            Task { await CoinsCenter.shared.refreshPending(token: token) }
        case .reconnecting:
            statusText = "连接断开,正在重连…"
        case .closed:
            statusText = "连接已关闭"
        case .idle, .connecting:
            break
        }
    }

    private func handle(frame: WsFrame) {
        switch frame.type {
        case "msg":
            Task { await pullNew() }
        case "presence":
            onlineIps = frame.onlineIps
            onlineCount = frame.online?.count
        case "typing":
            // 对方正在输入:仅私聊(dm)显示;群聊不区分谁在输入,统一显示
            guard let uid = frame.userId, uid != AppState.shared.userId else { break }
            peerTyping = true
            typingResetTask?.cancel()
            typingResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                self?.peerTyping = false
            }
        case "read":
            // 已读回执:userId=reader(读了消息的人),lastSeq=TA 读到的最高 seq。
            // 修正:只有【对方】读了消息才把"我发的"消息标为已读(✓✓);
            // 旧逻辑 readerId==me 是把自己读别人标记成了"我的消息被读",方向反了。
            if let readerId = frame.userId, let seq = frame.lastSeq,
               readerId != AppState.shared.userId, seq > 0 {
                self.readSeq = seq
                messages = messages.map { m in
                    var mm = m
                    if mm.mine && mm.seq <= seq { mm.isRead = true }
                    return mm
                }
            }
        case "subscribed":
            statusText = "已连接 · 端到端加密"
        case "recall":
            // 对方撤回了一条消息:只改本地气泡,不再拉取
            if let mid = frame.msgId { markRecalled(mid) }
        case "reaction":
            if let mid = frame.msgId, let uid = frame.userId, let emoji = frame.emoji, let action = frame.action {
                applyReaction(msgId: mid, userId: uid, emoji: emoji, action: action)
            }
        case "announcement":
            if let enc = frame.announcementEnc {
                announcementEnc = enc
                announcementAt = frame.announcementAt
            }
        case "error":
            if let e = frame.error { statusText = "服务器:\(e)" }
        // MARK: 林币 v2 事件(服务端 notifyUserCoins / broadcastCoinsRoom)
        case "coin_transfer":
            handleCoinTransfer(frame)
        case "coin_transfer_update":
            // 我发起的转账状态变化(claimed / expired):刷新卡片
            if let t = frame.transfer, let status = t.status {
                var st = coinStates["t\(t.id)"] ?? CoinCardState()
                st.status = status
                st.loaded = true
                coinStates["t\(t.id)"] = st
                CoinsCenter.shared.bump()
            }
        case "coin_redpack":
            // 群红包发出(卡片消息靠 kind=coin 历史/增量拉取补齐)
            if let rp = frame.rp {
                var st = coinStates["r\(rp.id)"] ?? CoinCardState()
                st.status = rp.status ?? "active"
                st.remainCount = rp.remainCount
                st.amount = rp.amount
                st.count = rp.count
                st.fromNick = rp.senderNick
                st.note = rp.note
                st.loaded = true
                coinStates["r\(rp.id)"] = st
                Task { await pullNew() }
            }
        case "coin_redpack_claim":
            // 群成员抢红包:只广播剩余份数(金额私发)
            if let id = frame.rpId {
                var st = coinStates["r\(id)"] ?? CoinCardState()
                if let remain = frame.remainCount {
                    st.remainCount = remain
                    if remain <= 0 { st.status = "finished" }
                }
                coinStates["r\(id)"] = st
            }
        case "coin_redpack_update":
            // 红包终态:refunded(过期退回)/ finished(抢完)
            if let id = frame.rpId, let status = frame.status {
                var st = coinStates["r\(id)"] ?? CoinCardState()
                st.status = status
                st.loaded = true
                coinStates["r\(id)"] = st
            }
        case "coin_redpack_my_share":
            // 我抢到的金额(私发)
            if let id = frame.rpId, let amount = frame.amount {
                var st = coinStates["r\(id)"] ?? CoinCardState()
                st.myShare = amount
                st.loaded = true
                coinStates["r\(id)"] = st
                CoinsCenter.shared.bump()
            }
        default:
            break
        }
    }

    /// coin_transfer:我收到的挂起转账 → 刷新待领取列表;非前台发本地通知「你有 N 林币待领取」
    private func handleCoinTransfer(_ frame: WsFrame) {
        guard let t = frame.transfer else { return }
        var st = coinStates["t\(t.id)"] ?? CoinCardState()
        if let status = t.status { st.status = status }
        if let amount = t.amount { st.amount = amount }
        if let note = t.note { st.note = note }
        st.loaded = true
        coinStates["t\(t.id)"] = st

        guard t.to == AppState.shared.userId, (t.status ?? "pending") == "pending" else { return }
        let amount = t.amount ?? 0
        CoinsCenter.shared.bump()
        Task {
            await CoinsCenter.shared.refreshPending(token: token)
            await NotificationManager.shared.onCoinTransfer(amount: amount)
        }
    }

    // MARK: - 林币卡片(转账/红包)

    /// 卡片当前状态(未拉到时按元数据给一个乐观初值)
    func coinState(for card: CoinCardInfo) -> CoinCardState {
        if let st = coinStates[card.stateKey] { return st }
        var st = CoinCardState()
        st.status = card.isTransfer ? "pending" : "active"
        st.amount = card.amount
        st.count = card.count
        st.remainCount = card.count
        st.note = card.note
        return st
    }

    /// 卡片首次出现时拉取终态(已有则跳过;失败标记 loaded 避免反复请求)
    func ensureCoinState(_ card: CoinCardInfo) async {
        let key = card.stateKey
        guard coinStates[key]?.loaded != true else { return }
        await refreshCoinState(card)
    }

    /// GET /coins/transfers/:id 或 /coins/redpack/:id 刷新终态
    func refreshCoinState(_ card: CoinCardInfo) async {
        let key = card.stateKey
        do {
            let st: CoinCardState
            if card.isTransfer {
                st = try await CoinsAPI.transferDetail(id: card.id, token: token).cardState
            } else {
                st = try await CoinsAPI.redpackDetail(id: card.id, token: token).cardState
            }
            coinStates[key] = st
        } catch {
            var st = coinStates[key] ?? coinState(for: card)
            st.loaded = true
            coinStates[key] = st
        }
    }

    /// 卡片内「领取」:POST claim,成功刷新余额/流水;失败刷新终态并返回中文提示
    func claimCoinCard(_ card: CoinCardInfo) async -> (message: String, error: Bool) {
        do {
            if card.isTransfer {
                let r = try await CoinsAPI.claimTransfer(id: card.id, token: token)
                var st = coinStates[card.stateKey] ?? CoinCardState()
                st.status = "claimed"
                st.amount = r.amount
                if let nick = r.fromNick { st.fromNick = nick }
                st.loaded = true
                coinStates[card.stateKey] = st
                CoinsCenter.shared.bump()
                await CoinsCenter.shared.refreshPending(token: token)
                return ("已领取 \(r.amount) 林币(余额 \(r.balance))", false)
            } else {
                let r = try await CoinsAPI.claimRedpack(id: card.id, token: token)
                var st = coinStates[card.stateKey] ?? CoinCardState()
                st.remainCount = r.remainCount
                st.myShare = r.amount
                if r.remainCount <= 0 { st.status = "finished" }
                st.loaded = true
                coinStates[card.stateKey] = st
                CoinsCenter.shared.bump()
                return ("抢到 \(r.amount) 林币(还剩 \(r.remainCount) 份)", false)
            }
        } catch let e as ApiError {
            await refreshCoinState(card)
            let text: String
            switch e.message {
            case "expired": text = "已过期,金额已退回"
            case "already_claimed": text = "已经领取过了"
            case "finished": text = "红包已抢完"
            case "sender": text = "不能领取自己发的红包"
            case "not_member": text = "你不在该群,无法领取"
            case "forbidden": text = "只有收款方可以领取"
            case "rate_limited": text = "操作过于频繁,请稍后"
            default: text = "领取失败,请稍后重试"
            }
            return (text, true)
        } catch {
            return ("领取失败,请稍后重试", true)
        }
    }

    /// 发送一张林币卡片消息(kind=coin),本地回显
    func sendCoinCard(_ card: CoinCardInfo) async throws {
        guard let sessionKey = keyCache else { throw CryptoError.missingIdentity }
        let ts = TimeUtil.nowMs
        let plaintext = MessageCrypto.encodeCoinCard(card)
        var r: ChatAPI.SendResult?
        for _ in 0..<3 {
            let targetSeq = lastSeq + 1
            let enc = try MessageCrypto.encryptMessage(sessionKey: sessionKey, plaintext: plaintext,
                                                       roomId: roomId, seq: targetSeq, ts: ts)
            do {
                r = try await ChatAPI.send(roomId, iv: enc.iv, cipher: enc.ct,
                                           seq: targetSeq, ts: ts, kind: "coin", token: token)
                break
            } catch let e as ApiError where e.status == 409 {
                if let expected = e.data?["seq"] as? Int {
                    lastSeq = expected - 1
                    continue
                }
                throw e
            }
        }
        guard let r else { throw ApiError(status: 409, message: "seq_conflict", data: nil) }
        lastSeq = r.seq
        var st = CoinCardState()
        st.status = card.isTransfer ? "pending" : "active"
        st.amount = card.amount
        st.count = card.count
        st.remainCount = card.count
        st.note = card.note
        st.loaded = true
        coinStates[card.stateKey] = st
        messages.append(DecryptedMsg(id: r.id, seq: r.seq, label: "我", mine: true,
                                     text: card.previewText, ts: r.ts, kind: "coin",
                                     isRead: true, coin: card))
        updatePreview()
    }

    private func refreshWsToken() {
        // 4001 = 服务端短令牌/会话失效。旧实现只 pullNew 不换 URL、不重连:
        //   ① self.token 是 let 快照,JWT 过期后 WS 永远拿旧令牌重连 → 1s 死循环;
        //   ② REST 靠 AuthSession.silentRefresh() 静默续签仍可用,但 WS 的 URL 不随之更新。
        // 修复:先静默续签刷新 token(AppState 同步回写),再用新令牌重建 WS 并立即重连。
        statusText = "重新连接…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let fresh = await AuthSession.silentRefresh(), fresh != self.token {
                self.token = fresh
            }
            // 用(可能已刷新的)token 重建 URL 并主动重连(ws.shouldReconnect 仍为 true)
            if let url = self.buildWsURL() {
                self.ws.connect(url: url)
            }
            await self.pullNew()
        }
    }

    // MARK: - 发送
    /// 返回是否发送成功: 失败时调用方把输入框文字回填(旧实现先清空输入框, 网络失败后
    /// 长文本直接丢失只能重打, 且没有重试入口)。
    @discardableResult
    func send(_ text: String, quoteMsgId: String? = nil, mentions: [Int] = [], ttlSec: Int = 0) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sending, let sessionKey = keyCache else { return false }
        sending = true
        defer { sending = false }

        let ts = TimeUtil.nowMs
        // 引用回复: 把被引用文本编入 body 的 q 字段(合法 JSON,接收端可解析)
        let quotedText: String? = quoteMsgId.flatMap { quoteTextMap[$0] }
        do {
            // 409 seq 冲突(并发发送/本地 seq 落后): 对齐服务端期望序号后重新加密再发, 最多 3 次(与 web 一致)
            var r: ChatAPI.SendResult?
            for _ in 0..<3 {
                let targetSeq = lastSeq + 1
                let enc = try MessageCrypto.encryptMessage(sessionKey: sessionKey,
                                                           plaintext: MessageCrypto.encodeMessageBody(text: trimmed, quoteText: quotedText),
                                                           roomId: roomId, seq: targetSeq, ts: ts)
                do {
                    r = try await ChatAPI.send(roomId, iv: enc.iv, cipher: enc.ct,
                                               seq: targetSeq, ts: ts, kind: "msg",
                                               mentions: mentions, ttlSec: ttlSec, token: token)
                    break
                } catch let e as ApiError where e.status == 409 {
                    if let expected = e.data?["seq"] as? Int {
                        lastSeq = expected - 1
                        continue
                    }
                    throw e
                }
            }
            guard let r else { throw ApiError(status: 409, message: "seq_conflict", data: nil) }
            lastSeq = r.seq
            var row = DecryptedMsg(id: r.id, seq: r.seq, label: "我", mine: true,
                                   text: trimmed, ts: r.ts, kind: "msg",
                                   quoteId: quoteMsgId, quoteText: quotedText)
            if ttlSec > 0 { row.expiresAt = r.ts + Int64(ttlSec) * 1000 }
            messages.append(row)
            return true
        } catch {
            errorMessage = "发送失败:\(error.localizedDescription)"
            return false
        }
    }

    // MARK: - 撤回 / 表情回应

    /// 撤回消息(仅本人, 2 分钟内)
    func recall(_ m: DecryptedMsg) async -> Bool {
        guard m.mine, !m.isRecalled else { return false }
        do {
            try await ChatAPI.recall(roomId, msgId: m.id, token: token)
            markRecalled(m.id)
            return true
        } catch let e as ApiError where e.status == 409 {
            errorMessage = "超过 2 分钟, 无法撤回"
            _ = e
            return false
        } catch {
            errorMessage = "撤回失败:\(error.localizedDescription)"
            return false
        }
    }

    private func markRecalled(_ id: String) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[i].isRecalled = true
        messages[i].text = ""
        messages[i].att = nil
        messages[i].coin = nil
    }

    /// 表情回应(同 emoji 再点 = 取消)。本地先应用, 服务端广播会再校准一次。
    func react(_ m: DecryptedMsg, emoji: String) async {
        guard !m.isRecalled else { return }
        let me = AppState.shared.userId ?? 0
        let isSame = m.reactions.contains { $0.emoji == emoji && $0.userIds.contains(me) }
        applyReaction(msgId: m.id, userId: me, emoji: emoji, action: isSame ? "removed" : "added")
        do {
            try await ChatAPI.react(roomId, msgId: m.id, emoji: emoji, token: token)
        } catch {
            errorMessage = "表情回应失败:\(error.localizedDescription)"
            // 回滚: 再应用一次相反动作
            applyReaction(msgId: m.id, userId: me, emoji: emoji, action: isSame ? "added" : "removed")
        }
    }

    private func applyReaction(msgId: String, userId: Int, emoji: String, action: String) {
        guard let i = messages.firstIndex(where: { $0.id == msgId }) else { return }
        var list = messages[i].reactions
        for j in list.indices {
            if list[j].userIds.contains(userId) {
                list[j].userIds.removeAll { $0 == userId }
                list[j].count = list[j].userIds.count
            }
        }
        if action != "removed" {
            if let k = list.firstIndex(where: { $0.emoji == emoji }) {
                if !list[k].userIds.contains(userId) { list[k].userIds.append(userId) }
                list[k].count = list[k].userIds.count
            } else {
                list.append(ChatReaction(emoji: emoji, count: 1, userIds: [userId]))
            }
        }
        list.removeAll { $0.count == 0 }
        messages[i].reactions = list
    }

    /// 设置群公告(正文用房间密钥加密后再上传; 仅群主)
    func setAnnouncement(text: String) async -> Bool {
        guard let key = keyCache else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ts = TimeUtil.nowMs
        do {
            let enc = try MessageCrypto.encryptMessage(sessionKey: key, plaintext: trimmed, roomId: roomId, seq: 0, ts: ts)
            // 打包 ts 供解密时重建 AAD(服务端只存不透明字符串)
            let packed = "\(ts)|\(enc.iv)|\(enc.ct)"
            try await ChatAPI.setAnnouncement(roomId, announcementEnc: packed, token: token)
            announcementEnc = packed
            announcementAt = ts
            return true
        } catch {
            errorMessage = "发布公告失败:\(error.localizedDescription)"
            return false
        }
    }

    /// 解密群公告(失败返回 nil: 密钥不对/未发布/格式旧)
    func decryptedAnnouncement() -> String? {
        guard let enc = announcementEnc, !enc.isEmpty, let key = keyCache else { return nil }
        let parts = enc.split(separator: "|", maxSplits: 2).map(String.init)
        guard parts.count == 3, let ts = Int64(parts[0]) else { return nil }
        guard let text = try? MessageCrypto.decryptMessage(sessionKey: key,
              payload: .init(iv: parts[1], ct: parts[2]), roomId: roomId, seq: 0, ts: ts) else { return nil }
        return text
    }

    /// 清理本地已过期(阅后即焚)消息: 过期即从列表移除
    func purgeExpired() {
        let now = TimeUtil.nowMs
        let before = messages.count
        messages.removeAll { m in
            if let exp = m.expiresAt, exp < now { return true }
            return false
        }
        if messages.count != before { /* 变更即触发视图刷新 */ }
    }

    /// 服务端不发 quote 字段; 仅本地产生的消息保留 id→text 映射, 用于回显引用头
    private var quoteTextMap: [String: String] = [:]
    func markQuoteRef(_ msg: DecryptedMsg, _ text: String) { quoteTextMap[msg.id] = text }

    /// 标记"我在输入"(1.5s 节流,服务端同样有防抖)
    func notifyTyping() {
        let now = Date().timeIntervalSince1970
        guard now - lastTypingSent > 1.5 else { return }
        lastTypingSent = now
        ws.send(["type": "typing", "roomId": roomId])
    }

    // MARK: - 删除单条消息(仅本地,服务器不删)
    func deleteMessage(_ msgId: String) {
        messages.removeAll { $0.id == msgId }
    }

    /// 修改群聊名称(仅创建者可调):AES-GCM 加密新名(roomId 为 AAD),更新本地缓存并刷新列表
    func renameRoom(_ newName: String, token: String) async throws {
        guard let sessionKey = currentSessionKey else {
            throw NSError(domain: "ChatRoomViewModel", code: -1, userInfo: [NSLocalizedDescriptionKey: "会话密钥未初始化"])
        }
        let now = Date().timeIntervalSince1970
        let ts64 = Int64(now * 1000)
        // nameEnc 用 AES-GCM 加密(roomId 为 AAD),与消息加密同协议
        let encPayload = try MessageCrypto.encryptMessage(sessionKey: sessionKey,
            plaintext: newName, roomId: self.roomId, seq: Int(ts64), ts: ts64)
        let nameEnc = "\(encPayload.iv):\(encPayload.ct)"
        _ = try await ChatAPI.renameRoom(self.roomId, nameEnc: nameEnc, token: token)
        UserDefaults.standard.set(newName, forKey: "lmh.room.label.\(self.roomId)")
        AppState.shared.chatListVersion += 1
    }

    // MARK: - 列表预览(本地缓存,不上传;进入/离开聊天通知列表刷新未读)
    func updatePreview() {
        guard let last = messages.last else { return }
        ChatPreviewStore.shared.set(roomId, text: last.text, ts: last.ts, senderLabel: last.mine ? nil : last.label)
        AppState.shared.chatListVersion += 1
    }
    
    /// 公开 nextSeq (供发送附件使用)
    var nextSeq: Int { get { lastSeq + 1 } set { lastSeq = newValue - 1 } }
}
