import CryptoKit
import Foundation
import Security

/// 密码学错误
enum CryptoError: Error, LocalizedError {
    case badPayload
    case badWrap
    case badPackage
    case wrongPin
    case missingIdentity

    var errorDescription: String? {
        switch self {
        case .badPayload: return "密文载荷格式错误"
        case .badWrap: return "会话密钥包装格式错误"
        case .badPackage: return "导出包格式错误"
        case .wrongPin: return "口令错误或包已损坏"
        case .missingIdentity: return "本机身份密钥缺失"
        }
    }
}

/// 消息加密 —— 与 web/src/crypto/message.ts 完全一致的协议:
///
/// - HKDF-SHA256:IKM=sessionKey, salt=iv(12B), info=`lmh-msg-v1:<roomId>:<seq>` → AES-256-GCM 消息密钥
/// - 每条消息独立随机 IV(12B)
/// - AAD = `<roomId>:<seq>:<ts>`(UTF-8)—— 服务器篡改任一字段都会导致 GCM 认证失败
/// - 载荷:iv(明文 base64) + ct(ciphertext||tag base64)
enum MessageCrypto {
    struct EncryptedPayload {
        let iv: String
        let ct: String
    }

    /// 派生消息密钥(每次消息独立,防 nonce 复用)
    private static func deriveMessageKey(sessionKey: SymmetricKey, iv: Data, roomId: String, seq: Int) -> SymmetricKey {
        let info = Data("lmh-msg-v1:\(roomId):\(seq)".utf8)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: sessionKey, salt: iv, info: info, outputByteCount: 32)
    }

    static func randomIV() -> Data {
        var bytes = [UInt8](repeating: 0, count: 12)
        SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    /// 加密一条消息。
    static func encryptMessage(sessionKey: SymmetricKey, plaintext: String, roomId: String, seq: Int, ts: Int64) throws -> EncryptedPayload {
        let iv = randomIV()
        let key = deriveMessageKey(sessionKey: sessionKey, iv: iv, roomId: roomId, seq: seq)
        let aad = Data("\(roomId):\(seq):\(ts)".utf8)
        let sealed = try AES.GCM.seal(Data(plaintext.utf8), using: key, nonce: AES.GCM.Nonce(data: iv), authenticating: aad)
        let ct = sealed.ciphertext + sealed.tag
        return EncryptedPayload(iv: B64.encode(iv), ct: B64.encode(ct))
    }

    /// 解密一条消息。认证失败/密钥错误/密文被篡改都会抛错。
    static func decryptMessage(sessionKey: SymmetricKey, payload: EncryptedPayload, roomId: String, seq: Int, ts: Int64) throws -> String {
        guard let iv = B64.decode(payload.iv), iv.count == 12,
              let ct = B64.decode(payload.ct), !ct.isEmpty else { throw CryptoError.badPayload }
        let key = deriveMessageKey(sessionKey: sessionKey, iv: iv, roomId: roomId, seq: seq)
        let aad = Data("\(roomId):\(seq):\(ts)".utf8)
        let box = try AES.GCM.SealedBox(combined: iv + ct)
        let plain = try AES.GCM.open(box, using: key, authenticating: aad)
        guard let text = String(data: plain, encoding: .utf8) else { throw CryptoError.badPayload }
        return text
    }

    /// 应用层消息格式:文本 {"t": "..."} / 附件 {"f": {...}}(与 web encodeMessageBody 一致)
    /// 用 JSONSerialization 序列化(自动转义全部控制字符 \u0000–\u001F),
    /// 手拼字符串只处理 \ " \n \r \t 会产出非法 JSON(粘贴含 \u{08} 等控制字符时)。
    static func encodeMessageBody(text: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: ["t": text], options: []),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{\"t\":\"\(text)\"}"
    }

    /// 引用回复消息格式: {"q":{"t":"<被引用文本>"}, "t":"<新文本>"}
    /// 与 web 端不冲突(web 不识别 q 字段,只会显示 t),iOS 端解析 q 渲染引用头。
    static func encodeMessageBody(text: String, quoteText: String? = nil) -> String {
        var obj: [String: Any] = ["t": text]
        if let q = quoteText, !q.isEmpty {
            obj["q"] = ["t": String(q.prefix(200))]
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{\"t\":\"\(text)\"}"
    }

    struct DecodedBody {
        var text: String? = nil
        var attachment: AttachmentMeta? = nil
        /// 被引用消息的文本预览(引用回复)
        var quote: String? = nil
        /// 林币卡片(转账/红包)
        var coin: CoinCardInfo? = nil
    }

    struct AttachmentMeta: Codable {
        var attId: String?
        var name: String
        var size: Int
        var mime: String
        /// 语音时长(秒)。发送端已写进 f 对象, 旧结构体缺此字段导致接收端时长恒 nil。
        var duration: Int?
    }

    static func decodeMessageBody(raw: String) -> DecodedBody {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return DecodedBody(text: raw)
        }
        // 林币卡片: {"c":"transfer"|"redpack",...}(优先于 t/f 解析)
        if let coin = CoinCardInfo.parse(obj) {
            return DecodedBody(text: coin.previewText, coin: coin)
        }
        // 引用回复: q.t 为被引用文本
        var quote: String?
        if let q = obj["q"] as? [String: Any], let qt = q["t"] as? String, !qt.isEmpty {
            quote = qt
        }
        if let t = obj["t"] as? String { return DecodedBody(text: t, attachment: nil, quote: quote) }
        // 附件:{"f":{...}}。防御:恶意/畸形消息的 f 可能是任意 JSON 值(字符串/数字/数组/顶层标量),
        // 直接喂给 JSONSerialization.data(withJSONObject:) 会对非容器类型抛 Objective-C 异常,
        // Swift 的 try? 接不住 NSException → 进程 SIGABRT(同房间成员可远程触发)。
        // 先 as? [String: Any] 校验, 非对象(或嵌套含非法值)一律当无附件处理。
        if let f = obj["f"] as? [String: Any], isJSONSafe(f) {
            if let data = try? JSONSerialization.data(withJSONObject: f, options: []),
               let att = try? JSONDecoder().decode(AttachmentMeta.self, from: data) {
                return DecodedBody(text: nil, attachment: att, quote: quote)
            }
        }
        return DecodedBody(text: nil, attachment: nil, quote: quote)
    }

    /// f 附件子树的纯 Swift 侧 JSON 兼容性校验(同 APIClient.jsonSafeData 思路):
    /// 只允许 NSString/NSNumber/NSNull/NSArray/NSDictionary, 杜绝 ObjC 异常路径。
    private static func isJSONSafe(_ v: Any) -> Bool {
        switch v {
        case is String, is NSNumber, is NSNull: return true
        case let arr as [Any]: return arr.allSatisfy(isJSONSafe)
        case let dict as [String: Any]: return dict.allSatisfy { _, x in isJSONSafe(x) }
        default: return false
        }
    }

    /// 林币卡片密文体(与 web 端 encodeCoinCard 一致):
    /// 转账 `{"c":"transfer","id":12,"amount":100,"note":"...","from":3}`
    /// 红包 `{"c":"redpack","id":56,"amount":88,"count":3,"note":"...","senderId":3}`
    static func encodeCoinCard(_ info: CoinCardInfo) -> String {
        var obj: [String: Any] = [
            "c": info.card.rawValue,
            "id": info.id,
            "amount": info.amount,
        ]
        if let note = info.note, !note.isEmpty { obj["note"] = note }
        if info.isTransfer {
            if let from = info.fromId { obj["from"] = from }
        } else {
            obj["count"] = info.count ?? 1
            if let sender = info.fromId { obj["senderId"] = sender }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else {
            return "{\"c\":\"\(info.card.rawValue)\",\"id\":\(info.id),\"amount\":\(info.amount)}"
        }
        return s
    }

    /// 附件加密(自描述格式 iv||ct||tag;info=`lmh-att-v1:<roomId>:<ts>`,AAD=`<roomId>:<ts>`)。
    /// ⚠️ 与 web 端差异:web 上传的是裸 ct||tag(iv 丢失,解密端切片逻辑不匹配,疑似 web 潜在 bug,
    ///    见 2026-08-18 iOS 骨架注记);iOS 采用 iv 前置的自描述格式,后续统一协议时回改 web。
    static func encryptAttachment(sessionKey: SymmetricKey, data: Data, roomId: String, ts: Int64) throws -> Data {
        let iv = randomIV()
        let info = Data("lmh-att-v1:\(roomId):\(ts)".utf8)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: sessionKey, salt: iv, info: info, outputByteCount: 32)
        let sealed = try AES.GCM.seal(data, using: key, nonce: AES.GCM.Nonce(data: iv), authenticating: Data("\(roomId):\(ts)".utf8))
        return iv + sealed.ciphertext + sealed.tag
    }

    static func decryptAttachment(sessionKey: SymmetricKey, data: Data, roomId: String, ts: Int64) throws -> Data {
        guard data.count > 12 else { throw CryptoError.badPayload }
        let iv = data.prefix(12)
        let body = data.dropFirst(12)
        let info = Data("lmh-att-v1:\(roomId):\(ts)".utf8)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: sessionKey, salt: iv, info: info, outputByteCount: 32)
        let box = try AES.GCM.SealedBox(combined: Data(iv) + body)
        return try AES.GCM.open(box, using: key, authenticating: Data("\(roomId):\(ts)".utf8))
    }
}
