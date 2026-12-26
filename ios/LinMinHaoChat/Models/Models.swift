import CryptoKit
import Foundation

// MARK: - 设备身份标识
struct DeviceIdentity {
    let deviceId: String
    let ed25519Pub: String
    let ecdhPub: String
}

// MARK: - 账号聊天会话模型
struct ChatRoomSession: Identifiable {
    let id: String  // roomId
    let roomId: String
    let token: String
    let identity: DeviceIdentity
}

// MARK: - 身份与密钥管理
struct WrappedKeyEntry: Encodable {
    let userId: Int
    let deviceId: String
    let wrappedKey: String
}

// MARK: - 临时聊天消息(服务器存储形态，密文)
struct TempMsg: Decodable {
    let id: String
    let seq: Int
    let anonId: String?
    let ts: Int64
    let iv: String
    let aad: String
    let meta: String?
    let cipher: String
}

// MARK: - 账号聊天消息(服务器存储形态，密文)
struct ChatMsg: Decodable {
    let id: String
    let seq: Int
    let senderId: Int?
    let ts: Int64
    let iv: String
    let aad: String
    let kind: String
    let meta: String?
    let cipher: String
    var recalled: Bool? = nil
    var expiresAt: Int64? = nil
    var reactions: [ChatReaction]? = nil
}

/// 单条消息的表情回应汇总(服务端 message_reactions 聚合)
struct ChatReaction: Decodable, Equatable {
    let emoji: String
    var count: Int
    var userIds: [Int]
}

// MARK: - 房间元数据(账号聊天)
struct RoomMeta: Decodable, Identifiable {
    let id: String
    let type: String          // dm | group
    let nameEnc: String?
    let createdAt: Int64
    let memberIds: [Int]
    var unread: Int          // 可本地改写(左滑「标记已读」清未读徽章)
    let lastSeq: Int
    var announcementEnc: String? = nil
    var announcementAt: Int64? = nil
}

// MARK: - 解密后的展示消息
struct DecryptedMsg: Identifiable, Equatable {
    let id: String
    let seq: Int
    let label: String      // 发送者标签(访客NNN / 账号N / 我)
    let mine: Bool
    var text: String
    let ts: Int64
    let kind: String       // msg | attachment | coin
    var att: AttachmentInfo?
    var isRead: Bool = false
    /// 引用回复目标消息 ID（nil = 无引用）。由 UI 层缓存，不从服务器解析。
    var quoteId: String? = nil
    /// 引用的文本预览（UI 层缓存）
    var quoteText: String? = nil
    /// 林币卡片(kind=coin 解密后的元数据;nil = 普通消息)
    var coin: CoinCardInfo? = nil
    /// 已撤回(气泡显示"消息已撤回", 不再展示原文)
    var isRecalled: Bool = false
    /// 表情回应汇总
    var reactions: [ChatReaction] = []
    /// 消息级阅后即焚过期时间(ms, nil=不过期)
    var expiresAt: Int64? = nil

    
    struct AttachmentInfo: Equatable {
        let attId: String
        let name: String
        let size: Int
        let mime: String
        let duration: Int?  // 语音消息时长(ms)
        
        init(attId: String, name: String, size: Int, mime: String, duration: Int? = nil) {
            self.attId = attId
            self.name = name
            self.size = size
            self.mime = mime
            self.duration = duration
        }
    }
    
    static func == (lhs: DecryptedMsg, rhs: DecryptedMsg) -> Bool {
        lhs.id == rhs.id && lhs.seq == rhs.seq
    }
}

// MARK: - 林币聊天卡片(kind=coin 的 E2EE 密文体)

/// 卡片元数据,对应密文体 `{"c":"transfer"|"redpack", ...}`(见 server/SPEC-coins-v2.md)
struct CoinCardInfo: Equatable {
    enum Kind: String {
        case transfer
        case redpack
    }

    /// 卡片类型(密文体 c 字段)
    var card: Kind
    /// transferId / redpackId
    var id: Int
    /// 转账金额 或 红包总金额
    var amount: Int
    /// 红包份数(转账为 nil)
    var count: Int?
    var note: String?
    /// 转账发起人 uid / 红包发主 uid
    var fromId: Int?

    var isTransfer: Bool { card == .transfer }

    /// 卡片状态缓存键("t12" / "r56")
    var stateKey: String { (isTransfer ? "t" : "r") + String(id) }

    /// 聊天列表预览/无障碍文本
    var previewText: String {
        isTransfer ? "[林币转账] \(amount) 林币" : "[林币红包] \(amount) 林币 \(count ?? 0) 份"
    }

    /// 解析密文体 JSON(失败返回 nil)
    static func parse(_ obj: [String: Any]) -> CoinCardInfo? {
        guard let c = obj["c"] as? String,
              let kind = Kind(rawValue: c),
              let id = intValue(obj["id"]) else { return nil }
        let amount = intValue(obj["amount"]) ?? 0
        let count = intValue(obj["count"])
        let from = kind == .transfer ? intValue(obj["from"]) : intValue(obj["senderId"])
        return CoinCardInfo(card: kind, id: id, amount: amount, count: count,
                            note: obj["note"] as? String, fromId: from)
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        if let s = any as? String { return Int(s) }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }
}

/// 卡片终态(由 GET /coins/transfers/:id、GET /coins/redpack/:id 与 WS 事件刷新)
struct CoinCardState: Equatable {
    /// transfer: pending | claimed | expired
    /// redpack: active | finished | refunded
    var status: String = "unknown"
    /// 红包剩余份数
    var remainCount: Int?
    /// 我抢到的金额
    var myShare: Int?
    var fromNick: String?
    var amount: Int?
    var count: Int?
    var note: String?
    /// 是否已从服务端拉到过状态
    var loaded = false

    var isTransferDone: Bool { status == "claimed" || status == "expired" || status == "refunded" }
    var isRedpackDone: Bool { status == "finished" || status == "refunded" }

    /// 转账按钮文案
    var transferButtonTitle: String {
        switch status {
        case "claimed": return "已领取"
        case "expired": return "已过期"
        default: return "领取"
        }
    }

    /// 红包按钮文案
    var redpackButtonTitle: String {
        if let share = myShare { return "已抢 \(share) 林币" }
        switch status {
        case "refunded": return "已过期"
        case "finished": return "已抢完"
        default:
            if let remain = remainCount, remain <= 0 { return "已抢完" }
            return "领取"
        }
    }
}

// MARK: - 访客标签工具
enum LabelUtil {
    static func label(for anonId: String?) -> String {
        guard let a = anonId, !a.isEmpty else { return "访客" }
        if a.hasPrefix("g"), let n = Int(a.dropFirst()) {
            return String(format: "访客%03d", n)
        }
        if a.hasPrefix("u"), let n = Int(a.dropFirst()) {
            return "账号\(n)"
        }
        // 确定性散列:与 web 相同算法
        var h: UInt32 = 0
        for byte in a.utf8 {
            h = h &* 31 &+ UInt32(byte)
        }
        return "访客\(100 + Int(h % 900))"
    }
}

// MARK: - 临时聊天会话模型
struct TempRoomSession: Hashable {
    let roomId: String
    let sessionKey: SymmetricKey
    let isCreator: Bool

    static func == (l: TempRoomSession, r: TempRoomSession) -> Bool {
        l.roomId == r.roomId && l.isCreator == r.isCreator
            && SessionKeyUtil.b64url(l.sessionKey) == SessionKeyUtil.b64url(r.sessionKey)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(roomId)
        hasher.combine(isCreator)
        hasher.combine(SessionKeyUtil.b64url(sessionKey))
    }
}

// MARK: - 时间工具
enum TimeUtil {
    static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    
    static func formatTime(_ ms: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    /// 聊天列表时间:今天→HH:mm;7 天内→周几;更早→MM-dd
    static func formatListTime(_ ms: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let now = Date()
        let cal = Calendar.current
        if cal.isDateInToday(d) {
            return TimeUtil.formatTime(ms)
        }
        if let days = cal.dateComponents([.day], from: d, to: now).day, days < 7 {
            let f = DateFormatter()
            f.dateFormat = "EEE"
            f.locale = Locale(identifier: "zh_CN")
            return f.string(from: d)
        }
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f.string(from: d)
    }
    
    static func formatRelative(_ ms: Int64) -> String {
        let now = nowMs
        let diff = now - ms
        if diff < 60_000 { return "刚刚" }
        if diff < 3600_000 { return "\(Int(diff / 60_000))分钟前" }
        if diff < 86400_000 { return "\(Int(diff / 3600_000))小时前" }
        return "\(Int(diff / 86400_000))天前"
    }
}
