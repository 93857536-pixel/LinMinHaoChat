import SwiftUI
import CryptoKit

// MARK: - 林币全局状态(待领取转账 / WS 事件刷新通知)

/// 林币跨页面状态:
///  - 我收到的待领取转账(GET /coins/transfers/pending),林币页区块 + 角标
///  - `version` 在收到 WS 林币事件 / 领取成功 / 转账 / 发红包后自增,林币页据此重拉余额+流水
@MainActor
final class CoinsCenter: ObservableObject {
    static let shared = CoinsCenter()

    /// 待领取转账(服务端已滤掉过期项)
    @Published private(set) var pendingTransfers: [CoinsAPI.PendingTransfer] = []
    /// 林币事件版本号(WS / 领取 / 转账 / 红包)
    @Published private(set) var version = 0

    private var loadingPending = false

    var pendingTotal: Int { pendingTransfers.reduce(0) { $0 + $1.amount } }
    var pendingCount: Int { pendingTransfers.count }

    /// 外部事件(WS / 领取成功)调用:通知界面重拉余额与流水
    func bump() { version += 1 }

    /// 重拉待领取列表(静默失败,保留旧列表)
    func refreshPending(token: String? = nil) async {
        guard let token = token ?? AppState.shared.authToken, !token.isEmpty else { return }
        guard !loadingPending else { return }
        loadingPending = true
        defer { loadingPending = false }
        if let list = try? await CoinsAPI.pendingTransfers(token: token) {
            pendingTransfers = list
        }
    }

    /// 领取转账(成功后刷新待领取 + 余额/流水)
    func claim(transferId: Int) async throws -> CoinsAPI.ClaimTransferResult {
        guard let token = AppState.shared.authToken, !token.isEmpty else {
            throw ApiError(status: 401, message: "未登录")
        }
        let result = try await CoinsAPI.claimTransfer(id: transferId, token: token)
        pendingTransfers.removeAll { $0.id == transferId }
        version += 1
        return result
    }
}

// MARK: - 林币卡片消息发送(kind=coin,E2EE)

/// 把林币卡片消息发进房间:解包会话密钥 → 加密卡片 JSON → POST /chat/rooms/:id/messages(kind=coin)
enum CoinCardSender {
    /// 发送一张林币卡片;seq 冲突(409)时重新读取房间 lastSeq 重试
    static func send(_ info: CoinCardInfo, roomId: String, token: String) async throws {
        guard let myKeys = try? IdentityStore.load() else { throw CryptoError.missingIdentity }
        let bundle = try await KeysAPI.roomKeys(roomId, deviceId: myKeys.deviceId, token: token)
        var sessionKey: SymmetricKey?
        for wrapped in bundle.keys {
            if let k = try? IdentityCrypto.unwrapSessionKey(wrapped: wrapped, myKeys: myKeys) {
                sessionKey = k
                break
            }
        }
        guard let key = sessionKey else { throw CryptoError.badWrap }

        let payload = MessageCrypto.encodeCoinCard(info)
        var lastError: Error?
        for _ in 0..<3 {
            let meta = try await ChatAPI.room(roomId, token: token).room
            let seq = meta.lastSeq + 1
            let ts = TimeUtil.nowMs
            let enc = try MessageCrypto.encryptMessage(sessionKey: key, plaintext: payload,
                                                      roomId: roomId, seq: seq, ts: ts)
            do {
                _ = try await ChatAPI.send(roomId, iv: enc.iv, cipher: enc.ct, seq: seq, ts: ts,
                                          kind: "coin", token: token)
                return
            } catch let e as ApiError where e.status == 409 {
                lastError = e
                continue
            }
        }
        throw lastError ?? ApiError(status: 409, message: "消息序号冲突")
    }
}

/// 林币页面 —— App 内专属虚拟货币(与 web CoinCard / server coins.ts v2 对齐)。
///  - 余额 + 近期流水(kind 文案含 v2 全部种类)
///  - 待领取转账区块(v2 挂起式转账:对方领取才入账)
///  - 转账:选好友 + 金额 + 备注(CoinsAPI.transfer,挂起 pending)
///  - 群红包:选群 + 金额 + 份数(CoinsAPI.sendRedpack + 卡片消息)
///  - 充值码兑换 / 充值下单(人工对账)
struct CoinsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var center = CoinsCenter.shared

    @State private var coins: Int?
    @State private var txns: [CoinsAPI.Txn] = []
    @State private var friends: [FriendsAPI.Friend] = []
    @State private var panel: Panel = .none
    @State private var msg: (text: String, error: Bool)?

    // 转账
    @State private var tTo: Int?
    @State private var tAmount = ""
    @State private var tNote = ""
    @State private var tBusy = false
    // 待领取
    @State private var claimingId: Int?
    // 红包
    @State private var rpRooms: [(id: String, name: String)] = []
    @State private var rpRoomId: String?
    @State private var rpAmount = ""
    @State private var rpCount = ""
    @State private var rpRandom = true
    @State private var rpNote = ""
    @State private var rpBusy = false
    // 兑换
    @State private var rCode = ""
    @State private var rBusy = false
    // 充值单
    @State private var cAmount = ""
    @State private var cChannel = "wechat"
    @State private var cBusy = false
    @State private var cOrder: String?

    enum Panel { case none, transfer, redpack, redeem, charge }

    private var token: String? { appState.authToken }

    var body: some View {
        Group {
            if let token, !token.isEmpty {
                content(token: token)
            } else {
                ContentUnavailableView("未登录", systemImage: "person.badge.shield.half.filled",
                    description: Text("登录后可使用林币"))
            }
        }
        .navigationTitle("林币")
        .lmhKeyboardCloseBar()
        .onAppear {
            Task {
                await load(token)
                await center.refreshPending(token: token)
            }
        }
        .onChange(of: center.version) { _, _ in
            Task { await load(token) }
        }
    }

    private func content(token: String) -> some View {
        Form {
            // 余额
            Section {
                HStack(alignment: .firstTextBaseline) {
                    Text(coins.map { String($0) } ?? "—")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(.orange)
                    Text("林币").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    if center.pendingCount > 0 {
                        Text("\(center.pendingTotal) 待领取")
                            .font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.orange.opacity(0.15), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text("LinMinHao 专属虚拟货币 · 好友互转(挂起领取) · 群红包 · 充值码兑换")
                    .font(.caption).foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    btn("🔁 转账", action: openTransfer)
                    btn("🧧 红包", action: openRedpack)
                    btn("🎫 兑换", action: { panel = .redeem; msg = nil })
                    btn("💰 充值", action: { panel = .charge; msg = nil })
                }
                .frame(maxWidth: .infinity)

                if let msg {
                    Text(msg.text)
                        .font(.caption)
                        .foregroundStyle(msg.error ? .red : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                // 转账面板
                if panel == .transfer {
                    transferPanel(token: token)
                }
                // 红包面板
                if panel == .redpack {
                    redpackPanel(token: token)
                }
                // 兑换面板
                if panel == .redeem {
                    redeemPanel(token: token)
                }
                // 充值面板
                if panel == .charge {
                    chargePanel(token: token)
                }
            }

            // 待领取转账(v2)
            if !center.pendingTransfers.isEmpty {
                Section("待领取转账") {
                    ForEach(center.pendingTransfers) { t in
                        pendingRow(t)
                    }
                }
            }

            // 流水
            if !txns.isEmpty {
                Section("近期流水") {
                    // ⚠️ 不能用 id: \.balance —— transfer_settled(0 变动)或同余额相邻流水会撞 ID → 行丢失/错位
                    ForEach(Array(txns.prefix(10).enumerated()), id: \.offset) { _, t in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kindLabel(t.kind))
                                    .font(.subheadline)
                                if let n = t.note, !n.isEmpty {
                                    Text(n).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(amountText(t))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(amountColor(t))
                                Text(fmtTime(t.ts)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: 待领取转账行

    @ViewBuilder
    private func pendingRow(_ t: CoinsAPI.PendingTransfer) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(t.fromNick ?? "账号\(t.from)") 转账给你")
                    .font(.subheadline)
                HStack(spacing: 6) {
                    Text("\(t.amount) 林币")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.orange)
                    if let note = t.note, !note.isEmpty {
                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let exp = t.expiresAt {
                    Text("\(fmtTime(exp)) 前有效")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button {
                Task { await doClaimPending(t) }
            } label: {
                if claimingId == t.id { ProgressView() } else { Text("领取") }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(claimingId != nil)
        }
    }

    // MARK: 面板

    @ViewBuilder
    private func transferPanel(token: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if friends.isEmpty {
                Text("还没有好友,先去「联系人」添加").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("收款人", selection: $tTo) {
                    Text("选择好友").tag(Int?.none)
                    ForEach(friends) { f in
                        Text(f.displayName).tag(Int?.some(f.userId))
                    }
                }
                .pickerStyle(.menu)
            }
            TextField("金额(林币)", text: $tAmount)
                .keyboardType(.numberPad).lmhFieldBox()
            TextField("备注(可选)", text: $tNote).lmhFieldBox()
            Text("转账为挂起式:对方在林币页/聊天卡片点「领取」后才到账,24 小时未领自动退回。")
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                Button {
                    Task { await doTransfer(token) }
                } label: {
                    if tBusy { ProgressView() } else {
                        Text(tTo.map { "转账给 \(friendName($0))" } ?? "转账").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(tBusy || tTo == nil || tAmount.isEmpty)
                Button("收起") { panel = .none }
            }
        }
    }

    @ViewBuilder
    private func redpackPanel(token: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if rpRooms.isEmpty {
                Text("还没有群聊,先创建一个群再发红包").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("发到群", selection: $rpRoomId) {
                    ForEach(rpRooms, id: \.id) { r in
                        Text(r.name).tag(String?.some(r.id))
                    }
                }
                .pickerStyle(.menu)
            }
            HStack(spacing: 8) {
                TextField("总金额(林币)", text: $rpAmount).keyboardType(.numberPad).lmhFieldBox()
                TextField("份数", text: $rpCount).keyboardType(.numberPad).lmhFieldBox()
            }
            Toggle("随机金额(拼手气)", isOn: $rpRandom)
            TextField("留言(可选,如 恭喜发财)", text: $rpNote).lmhFieldBox()
            Text("群红包 72 小时未抢完自动退回;每人限抢一份,发主不参与。")
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                Button {
                    Task { await doSendRedpack(token) }
                } label: {
                    if rpBusy { ProgressView() } else { Text("发红包").frame(maxWidth: .infinity) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(rpBusy || rpRoomId == nil || rpAmount.isEmpty || rpCount.isEmpty)
                Button("收起") { panel = .none }
            }
        }
    }

    @ViewBuilder
    private func redeemPanel(token: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("输入管理员发放的充值码(付款对账到账后发放)")
                .font(.caption).foregroundStyle(.secondary)
            TextField("充值码", text: $rCode)
                .autocorrectionDisabled().lmhFieldBox()
            HStack {
                Button {
                    Task { await doRedeem(token) }
                } label: {
                    if rBusy { ProgressView() } else { Text("兑换").frame(maxWidth: .infinity) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(rBusy || rCode.isEmpty)
                Button("收起") { panel = .none }
            }
        }
    }

    @ViewBuilder
    private func chargePanel(token: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("充值走人工对账:下单后通过所选方式付款,管理员确认到账即入账。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("收款方式", selection: $cChannel) {
                Text("微信").tag("wechat")
                Text("支付宝").tag("alipay")
                Text("银行卡").tag("bank")
            }
            .pickerStyle(.segmented)
            // 收款码(2026-12-19): 微信/支付宝对应各自的收款二维码, 扫码付款后管理员对账入账
            if cChannel == "wechat" {
                rechargeQR(name: "RechargeWechatQR", hint: "微信扫一扫 · 付款后把订单号发给管理员")
            } else if cChannel == "alipay" {
                rechargeQR(name: "RechargeAlipayQR", hint: "支付宝扫一扫 · 付款后把订单号发给管理员")
            } else {
                rechargeBankCard()
            }
            TextField("充值金额(林币)", text: $cAmount)
                .keyboardType(.numberPad).lmhFieldBox()
            Button {
                Task { await doCharge(token) }
            } label: {
                if cBusy { ProgressView() } else { Text("生成充值订单").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(cBusy || cAmount.isEmpty)
            if let o = cOrder {
                VStack(alignment: .leading, spacing: 6) {
                    Text("订单号:\(o)").font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    // 订单号是 12 位大写码, 旧实现既不可选中也没复制按钮 → 用户只能手抄发给管理员
                    Button {
                        UIPasteboard.general.string = o
                        msg = ("订单号已复制,付款后发给管理员对账", false)
                    } label: {
                        Label("复制订单号", systemImage: "doc.on.doc").font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    /// 银行卡收款信息(2026-12-19): 中国工商银行借记卡, 转账后管理员对账入账
    private static let bankName = "中国工商银行"
    private static let bankCardNo = "6212251408004626046"
    private static let bankCardHolder = "林琝淏"

    @ViewBuilder
    private func rechargeBankCard() -> some View {
        let hint = "银行卡转账后 · 把订单号发给管理员对账"
        VStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                Text("收款人")
                    .font(.caption).foregroundStyle(.secondary)
                Text(Self.bankCardHolder)
                    .font(.callout.weight(.semibold))
                Text("收款银行")
                    .font(.caption).foregroundStyle(.secondary)
                Text(Self.bankName)
                    .font(.callout.weight(.semibold))
                Text("收款卡号")
                    .font(.caption).foregroundStyle(.secondary)
                Text(Self.bankCardNo)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .lmhFieldBox()
            Button {
                UIPasteboard.general.string = Self.bankCardNo
            } label: {
                Label("复制卡号", systemImage: "doc.on.doc").font(.caption)
            }
            .buttonStyle(.bordered)
            Text(hint)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    /// 收款二维码展示(扫码付款, 人工对账入账)
    @ViewBuilder
    private func rechargeQR(name: String, hint: String) -> some View {
        VStack(spacing: 6) {
            Image(name)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(maxWidth: 220)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
            Text(hint)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    private func btn(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.caption).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    private func friendName(_ id: Int) -> String {
        friends.first { $0.userId == id }?.displayName ?? "账号\(id)"
    }

    // MARK: 流水文案(对照 server/SPEC-coins-v2.md 表格)

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "welcome": return "注册赠送"
        case "transfer_hold": return "转账挂起"
        case "transfer_in": return "领取转账"
        case "transfer_settled": return "转账结算"
        case "transfer_refund": return "转账超时退回"
        case "transfer_out": return "转出"
        case "redpack_sent": return "发出红包"
        case "redpack_received": return "抢红包"
        case "redpack_refund": return "红包超时退回"
        case "redeem": return "充值码兑换"
        case "admin_grant": return "管理员加币"
        case "admin_revoke": return "管理员扣币"
        default: return kind
        }
    }

    private func amountText(_ t: CoinsAPI.Txn) -> String {
        if t.kind == "transfer_settled" || t.amount == 0 { return "0" }
        return "\(t.amount > 0 ? "+" : "")\(t.amount)"
    }

    private func amountColor(_ t: CoinsAPI.Txn) -> Color {
        if t.kind == "transfer_settled" || t.amount == 0 { return .secondary }
        return t.amount > 0 ? .green : .red
    }

    private func fmtTime(_ ts: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ts) / 1000)
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }

    // MARK: 数据加载与动作

    private func load(_ token: String?) async {
        guard let token, !token.isEmpty else { return }
        async let b = CoinsAPI.balance(token: token)
        async let t = CoinsAPI.transactions(token: token)
        do {
            coins = try await b
            txns = try await t
        } catch { /* 卡片降级 */ }
    }

    private func openTransfer() {
        panel = .transfer
        msg = nil
        Task {
            guard let token else { return }
            friends = (try? await FriendsAPI.list(token: token)) ?? []
            tTo = friends.first?.userId
        }
    }

    private func openRedpack() {
        panel = .redpack
        msg = nil
        Task {
            guard let token else { return }
            let rooms = (try? await ChatAPI.rooms(token: token))?.rooms ?? []
            rpRooms = rooms.filter { $0.type == "group" }.map { r in
                let local = UserDefaults.standard.string(forKey: "lmh.room.label.\(r.id)")
                return (r.id, local ?? "群 \(r.id.prefix(8))")
            }
            if rpRoomId == nil { rpRoomId = rpRooms.first?.id }
        }
    }

    private func doClaimPending(_ t: CoinsAPI.PendingTransfer) async {
        claimingId = t.id
        msg = nil
        do {
            let r = try await center.claim(transferId: t.id)
            msg = ("已领取 \(r.amount) 林币(余额 \(r.balance))", false)
            coins = r.balance
            txns = (try? await CoinsAPI.transactions(token: token ?? "")) ?? txns
        } catch let e as ApiError {
            let text = switch e.message {
            case "expired": "该转账已过期,金额已退回对方"
            case "already_claimed": "该转账已被领取"
            case "forbidden": "只有收款方可以领取"
            default: "领取失败,请稍后重试"
            }
            msg = (text, true)
            await center.refreshPending(token: token)
        } catch {
            msg = ("领取失败,请稍后重试", true)
        }
        claimingId = nil
    }

    private func doTransfer(_ token: String) async {
        guard let tTo, let amount = Int(tAmount), amount >= 1 else {
            msg = ("金额需为 ≥1 的整数", true); return
        }
        tBusy = true; msg = nil
        do {
            let r = try await CoinsAPI.transfer(toUserId: tTo, amount: amount,
                                                note: tNote.trimmingCharacters(in: .whitespaces).isEmpty ? nil : tNote,
                                                token: token)
            // v2:挂起式,对方领取后才到账
            msg = ("已转账 \(amount) 林币(挂起中,等待对方领取)", false)
            tAmount = ""; tNote = ""; panel = .none
            coins = r.fromBalance
            txns = (try? await CoinsAPI.transactions(token: token)) ?? []
            center.bump()
        } catch let e as ApiError {
            msg = (e.message == "insufficient" ? "林币余额不足" : e.message == "rate_limited" ? "操作过于频繁,请稍后" : "转账失败,请重试", true)
        } catch {
            msg = ("转账失败,请重试", true)
        }
        tBusy = false
    }

    private func doSendRedpack(_ token: String) async {
        guard let roomId = rpRoomId else { msg = ("请选择群", true); return }
        guard let amount = Int(rpAmount), amount >= 1 else {
            msg = ("总金额需为 ≥1 的整数", true); return
        }
        guard let count = Int(rpCount), count >= 1 else {
            msg = ("份数需为 ≥1 的整数", true); return
        }
        rpBusy = true; msg = nil
        do {
            let note = rpNote.trimmingCharacters(in: .whitespaces)
            let rp = try await CoinsAPI.sendRedpack(roomId: roomId, totalAmount: amount, totalCount: count,
                                                    isRandom: rpRandom, note: note.isEmpty ? nil : note,
                                                    token: token)
            // 发卡片消息(失败不影响红包本身,提示手动重发)
            let card = CoinCardInfo(card: .redpack, id: rp.id, amount: rp.amount, count: rp.count,
                                    note: rp.note, fromId: rp.senderId)
            do {
                try await CoinCardSender.send(card, roomId: roomId, token: token)
                msg = ("红包已发出,等待群成员领取", false)
            } catch {
                msg = ("红包已发出,但卡片消息发送失败", true)
            }
            rpAmount = ""; rpCount = ""; rpNote = ""; panel = .none
            coins = try? await CoinsAPI.balance(token: token)
            txns = (try? await CoinsAPI.transactions(token: token)) ?? []
            center.bump()
        } catch let e as ApiError {
            let text = switch e.message {
            case "insufficient": "林币余额不足"
            case "amount_less_than_count": "总金额不能少于份数(每份至少 1 币)"
            case "too_many_claims": "份数不能超过群成员数减一"
            case "not_member": "你不在该群"
            case "bad_room": "群不存在"
            case "rate_limited": "操作过于频繁,请稍后"
            default: "发红包失败,请重试"
            }
            msg = (text, true)
        } catch {
            msg = ("发红包失败,请重试", true)
        }
        rpBusy = false
    }

    private func doRedeem(_ token: String) async {
        guard !rCode.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        rBusy = true; msg = nil
        do {
            let r = try await CoinsAPI.redeem(code: rCode.trimmingCharacters(in: .whitespaces).uppercased(), token: token)
            msg = ("兑换成功,+\(r.amount) 林币(余额 \(r.balance))", false)
            rCode = ""; panel = .none
            coins = r.balance
            txns = (try? await CoinsAPI.transactions(token: token)) ?? []
            center.bump()
        } catch let e as ApiError {
            let text = switch e.message {
            case "code_used": "该充值码已被使用"
            case "code_expired": "该充值码已过期"
            case "code_not_found": "充值码无效"
            default: "兑换失败,请检查充值码"
            }
            msg = (text, true)
        } catch {
            msg = ("兑换失败,请检查充值码", true)
        }
        rBusy = false
    }

    private func doCharge(_ token: String) async {
        guard let amount = Int(cAmount), amount >= 1 else {
            msg = ("金额需为 ≥1 的整数", true); return
        }
        cBusy = true; msg = nil
        do {
            let r = try await CoinsAPI.charge(amount: amount, channel: cChannel, token: token)
            msg = ("订单 \(r.order.orderId)(\(r.order.instruction))", false)
            cOrder = r.order.orderId
            cAmount = ""
        } catch {
            msg = ("下单失败,请重试", true)
        }
        cBusy = false
    }
}

// MARK: - 预览
#Preview {
    NavigationStack {
        CoinsView().environmentObject(AppState())
    }
}
