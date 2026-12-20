import CryptoKit
import Foundation

/// 临时聊天逻辑 —— 与 web TempChat 行为对齐:
/// create → join(身份复用) → 拉历史 → WS 连接 → 发消息(seq 冲突自愈)→ WS 收帧拉增量
@MainActor
final class TempChatViewModel: ObservableObject {
    @Published var messages: [DecryptedMsg] = []
    @Published var lastSeq = 0
    @Published var onlineIps: Int?
    @Published var statusText = "连接中…"
    @Published var isReady = false

    let roomId: String
    let sessionKey: SymmetricKey
    private(set) var anonId: String?

    private let ws = WebSocketClient()
    private var sending = false
    private var hasConnectedBefore = false

    init(roomId: String, sessionKey: SymmetricKey) {
        self.roomId = roomId
        self.sessionKey = sessionKey
        // 身份复用:本房间已分配的 anonId 持久化,重连/重进不漂移
        if let saved = UserDefaults.standard.string(forKey: "lmh.anon.\(roomId)") {
            self.anonId = saved
        }
    }

    func start() async {
        ws.onFrame = { [weak self] frame in
            Task { @MainActor in self?.handle(frame: frame) }
        }
        ws.onStatusChange = { [weak self] status in
            Task { @MainActor in self?.handle(status: status) }
        }
        // 服务器 4001 = 短令牌失效/过期:重新 join 拿新令牌,更新待重连 URL(web 同策略)
        ws.onAuthExpired = { [weak self] in
            Task { @MainActor in self?.refreshWsToken() }
        }
        await join()
    }

    private func join() async {
        statusText = "加入房间…"
        do {
            let r: TempAPI.JoinResult = try await TempAPI.join(roomId, anonId: anonId)
            anonId = r.anonId
            UserDefaults.standard.set(r.anonId, forKey: "lmh.anon.\(roomId)")
            await loadHistory()
            connectWs(wsUrl: r.wsUrl, wsToken: r.wsToken)
        } catch {
            statusText = "加入失败:\(error.localizedDescription)"
        }
    }

    /// 拼接 WS URL:服务器返回的相对路径按 wss://<host> 解析,并携带一次性 wsToken
    private func buildWsURL(wsUrl: String, wsToken: String) -> URL? {
        let resolved: URL?
        if wsUrl.hasPrefix("ws://") || wsUrl.hasPrefix("wss://") {
            resolved = URL(string: wsUrl)
        } else {
            let path = wsUrl.hasPrefix("/") ? wsUrl : "/\(wsUrl)"
            resolved = URL(string: "wss://\(AppEnvironment.host)\(path)")
        }
        guard let base = resolved,
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var items = comps.queryItems ?? []
        if !items.contains(where: { $0.name == "wsToken" || $0.name == "token" }) {
            items.append(URLQueryItem(name: "wsToken", value: wsToken))
        }
        comps.queryItems = items
        return comps.url
    }

    private func connectWs(wsUrl: String, wsToken: String) {
        guard let url = buildWsURL(wsUrl: wsUrl, wsToken: wsToken) else {
            statusText = "服务器返回了无效的 WebSocket 地址"
            return
        }
        ws.connect(url: url)
    }

    private func handle(status: WebSocketClient.Status) {
        switch status {
        case .connected:
            statusText = "已连接 · 端到端加密"
            if hasConnectedBefore {
                // 断线重连成功:补收离线消息
                Task { await pullNew() }
            }
            hasConnectedBefore = true
        case .reconnecting:
            statusText = "连接断开,正在重连…"
            // 重连复用同一短令牌(服务器 5 分钟内允许重复连接),不再每次重新 join,
            // 避免重连风暴触发 join 限流(429)。令牌失效(4001)由 onAuthExpired 回调处理。
        case .closed:
            statusText = "连接已关闭"
        case .idle, .connecting:
            break
        }
    }

    private func handle(frame: WsFrame) {
        switch frame.type {
        case "msg":
            // WS 仅推送事件,收到后拉增量(与 web pullNew 一致)
            Task { await pullNew() }
        case "presence":
            onlineIps = frame.onlineIps
        case "error":
            if let e = frame.error { statusText = "服务器:\(e)" }
        default:
            break
        }
    }

    private func loadHistory() async {
        do {
            // 首屏取【最新一页】:beforeSeq=Int.max → 服务端 seq DESC = 最新 N 条(旧 afterSeq=0 返回最旧页)
            let h: TempAPI.HistoryResult = try await TempAPI.history(roomId, afterSeq: 0, beforeSeq: .max, limit: 100)
            append(history: h.messages, replacing: true)
            isReady = true
            statusText = "已连接 · 端到端加密"
        } catch {
            statusText = "拉取历史失败:\(error.localizedDescription)"
        }
    }

    private func pullNew() async {
        do {
            let h: TempAPI.HistoryResult = try await TempAPI.history(roomId, afterSeq: lastSeq, limit: 100)
            append(history: h.messages, replacing: false)
        } catch {
            // 拉取失败等下次事件重试(web 同策略:断线期间只靠重连后 pullNew 补收)
        }
    }

    private func append(history: [TempMsg], replacing: Bool) {
        var newItems: [DecryptedMsg] = []
        for m in history where m.seq > lastSeq {
            guard let decrypted = decrypt(m) else { continue }
            newItems.append(decrypted)
        }
        newItems.sort { $0.seq < $1.seq }
        if !newItems.isEmpty {
            lastSeq = max(lastSeq, newItems.last!.seq)
            if replacing {
                messages = newItems
            } else {
                messages.append(contentsOf: newItems)
                messages.sort { $0.seq < $1.seq }
            }
        }
    }

    private func decrypt(_ m: TempMsg) -> DecryptedMsg? {
        let payload = MessageCrypto.EncryptedPayload(iv: m.iv, ct: m.cipher)
        guard let raw = try? MessageCrypto.decryptMessage(sessionKey: sessionKey,
                                                          payload: payload, roomId: roomId,
                                                          seq: m.seq, ts: m.ts) else { return nil }
        let body = MessageCrypto.decodeMessageBody(raw: raw)
        let text = body.attachment?.name ?? body.text ?? "(无法解析的消息)"
        let mine = (m.anonId == anonId) && !(m.anonId?.isEmpty ?? true)
        return DecryptedMsg(id: m.id, seq: m.seq,
                            label: mine ? "我" : LabelUtil.label(for: m.anonId),
                            mine: mine, text: text, ts: m.ts, kind: "msg")
    }

    /// 发送文本消息。seq 冲突(409)时用服务器期望 seq 对齐后重试(最多 3 次)。
    func send(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sending else { return }
        sending = true
        defer { sending = false }

        let ts = TimeUtil.nowMs
        do {
            // 409 seq 冲突: 以服务器期望 seq 对齐后重新加密再发, 最多 3 次(与 web 一致)
            var r: TempAPI.SendResult?
            for _ in 0..<3 {
                let targetSeq = lastSeq + 1
                let enc = try MessageCrypto.encryptMessage(sessionKey: sessionKey,
                                                           plaintext: MessageCrypto.encodeMessageBody(text: trimmed),
                                                           roomId: roomId, seq: targetSeq, ts: ts)
                do {
                    r = try await TempAPI.send(roomId, iv: enc.iv, cipher: enc.ct,
                                               anonId: anonId ?? "", seq: targetSeq, ts: ts)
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
            messages.append(DecryptedMsg(id: r.id, seq: r.seq, label: "我", mine: true,
                                         text: trimmed, ts: r.ts, kind: "msg"))
        } catch {
            statusText = "发送失败:\(error.localizedDescription)"
        }
    }

    func leave() {
        ws.disconnect()
    }

    /// 断线重连:重新 join 拿新一次性 wsToken 并更新待重连 URL(web reconnectWs 同策略)
    private func refreshWsToken() {
        Task {
            do {
                let r: TempAPI.JoinResult = try await TempAPI.join(roomId, anonId: anonId)
                if anonId != r.anonId {
                    anonId = r.anonId
                    UserDefaults.standard.set(r.anonId, forKey: "lmh.anon.\(roomId)")
                }
                if let url = buildWsURL(wsUrl: r.wsUrl, wsToken: r.wsToken) {
                    ws.updatePendingUrl(url)
                }
                // join 成功:恢复默认退避
                ws.maxReconnectDelay = 15
            } catch let e as ApiError where e.status == 429 {
                // 服务器限流:调大退避上限,避免重连风暴持续打爆限流(web 同策略)
                ws.maxReconnectDelay = 60
                statusText = "请求过于频繁,60 秒后自动重连"
            } catch {
                // 其他失败:保持现有重连节奏,下轮重连再试
            }
        }
    }
}
