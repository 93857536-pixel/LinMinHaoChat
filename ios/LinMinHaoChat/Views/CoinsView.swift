import SwiftUI

/// 林币页面 —— App 内专属虚拟货币(与 web CoinCard / server coins.ts 对齐)。
///  - 余额 + 近期流水
///  - 转账:选好友 + 金额 + 备注(CoinsAPI.transfer,原子双写,余额不足提示)
///  - 充值码兑换(CoinsAPI.redeem;管理员在后台签发/对账后发放)
///  - 充值下单(CoinsAPI.charge;人工对账:微信/支付宝/银行卡付款后管理员确认到账)
struct CoinsView: View {
    @EnvironmentObject private var appState: AppState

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
    // 兑换
    @State private var rCode = ""
    @State private var rBusy = false
    // 充值单
    @State private var cAmount = ""
    @State private var cChannel = "wechat"
    @State private var cBusy = false
    @State private var cOrder: String?

    enum Panel { case none, transfer, redeem, charge }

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
        .onAppear { Task { await load(token) } }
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
                }
                Text("LinMinHao 专属虚拟货币 · 好友互转 · 充值码兑换 · 人工对账充值")
                    .font(.caption).foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    btn("🔁 转账", action: openTransfer)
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
                // 兑换面板
                if panel == .redeem {
                    redeemPanel(token: token)
                }
                // 充值面板
                if panel == .charge {
                    chargePanel(token: token)
                }
            }

            // 流水
            if !txns.isEmpty {
                Section("近期流水") {
                    ForEach(Array(txns.prefix(10)), id: \.balance) { t in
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
                                Text("\(t.amount >= 0 ? "+" : "")\(t.amount)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(t.amount >= 0 ? .green : .red)
                                Text(fmtTime(t.ts)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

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
                .keyboardType(.numberPad)
            TextField("备注(可选)", text: $tNote)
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
    private func redeemPanel(token: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("输入管理员发放的充值码(付款对账到账后发放)")
                .font(.caption).foregroundStyle(.secondary)
            TextField("充值码", text: $rCode)
                .autocorrectionDisabled()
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
            TextField("充值金额(林币)", text: $cAmount)
                .keyboardType(.numberPad)
            Button {
                Task { await doCharge(token) }
            } label: {
                if cBusy { ProgressView() } else { Text("生成充值订单").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(cBusy || cAmount.isEmpty)
            if let o = cOrder {
                Text("订单号:\(o)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func btn(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    private func friendName(_ id: Int) -> String {
        friends.first { $0.userId == id }?.displayName ?? "账号\(id)"
    }

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "welcome": return "注册赠送"
        case "transfer_in": return "收到转账"
        case "transfer_out": return "转出"
        case "redeem": return "充值码兑换"
        case "admin_grant": return "管理员加币"
        case "admin_revoke": return "管理员扣币"
        default: return kind
        }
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

    private func doTransfer(_ token: String) async {
        guard let tTo, let amount = Int(tAmount), amount >= 1 else {
            msg = ("金额需为 ≥1 的整数", true); return
        }
        tBusy = true; msg = nil
        do {
            let r = try await CoinsAPI.transfer(toUserId: tTo, amount: amount, note: tNote.trimmingCharacters(in: .whitespaces).isEmpty ? nil : tNote, token: token)
            msg = ("已转账 \(amount) 林币", false)
            tAmount = ""; tNote = ""; panel = .none
            coins = r.fromBalance
            txns = (try? await CoinsAPI.transactions(token: token)) ?? []
        } catch let e as ApiError {
            msg = (e.message == "insufficient" ? "林币余额不足" : e.message == "rate_limited" ? "操作过于频繁,请稍后" : "转账失败,请重试", true)
        } catch {
            msg = ("转账失败,请重试", true)
        }
        tBusy = false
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
