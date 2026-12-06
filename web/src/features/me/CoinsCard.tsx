/**
 * 林币卡片(移动壳 features/me)—— App 内专属虚拟货币。
 *  - 余额展示
 *  - 待领取转账(v2 挂起式):GET /coins/transfers/pending + POST /coins/transfers/:id/claim
 *  - 转账:选好友 + 金额 + 备注 → coinsExt.transfer(挂起 24h,对方领取才入账)
 *  - 充值码兑换:coinsExt.redeem(管理员签发/外部对账到账后发放)
 *  - 充值下单:coinsExt.charge(人工对账,生成订单号,线下付款后管理员确认到账;
 *    预留 wechat/alipay/bank channel,将来接官方商户 API 客户端零改动)
 *  - 流水:coinsExt.transactions(文案按 SPEC-coins-v2 的 kind 全表渲染)
 *  - WS:coin_transfer / coin_transfer_update / coin_redpack* 事件到达即刷新余额/待领取/流水
 *
 * 端点全部来自 ../api-ext.ts(coinsExt / friendsExt),与 server/src/routes/coins.ts 逐字对齐。
 * 样式复用 mobile/mobile.css 的 mv-* 原子类。
 */
import { useCallback, useEffect, useState } from 'react';
import { useAuth } from '../../auth';
import { connectWs } from '../../ws';
import {
  ApiError,
  coinsExt,
  friendsExt,
  type CoinTxn,
  type FriendEntry,
  type PendingTransfer,
} from '../api-ext';

function fmtTime(ts: number): string {
  const d = new Date(ts);
  const p = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

/** 剩余有效期(转账 24h 过期,由服务端懒判退回) */
function fmtRemain(expiresAt: number): string {
  const ms = expiresAt - Date.now();
  if (ms <= 0) return '即将过期';
  const h = Math.floor(ms / 3_600_000);
  const m = Math.floor((ms % 3_600_000) / 60_000);
  return h > 0 ? `剩 ${h}h${m}m` : `剩 ${Math.max(1, m)}m`;
}

/** 流水 kind 文案(对照 server/SPEC-coins-v2.md 的 kind 全集) */
function kindLabel(kind: string): string {
  switch (kind) {
    case 'welcome': return '注册赠送';
    case 'transfer_hold': return '转账挂起(待领取)';
    case 'transfer_in': return '领取转账';
    case 'transfer_settled': return '转账结算';
    case 'transfer_refund': return '转账超时退回';
    case 'transfer_out': return '转出';
    case 'redpack_sent': return '发出红包';
    case 'redpack_received': return '抢红包';
    case 'redpack_refund': return '红包超时退回';
    case 'redeem': return '充值码兑换';
    case 'admin_grant': return '管理员加币';
    case 'admin_revoke': return '管理员扣币';
    default: return kind;
  }
}

type Panel = 'none' | 'transfer' | 'redeem' | 'charge';

export default function CoinsCard() {
  const { session } = useAuth();
  const token = session?.token ?? '';
  const [coins, setCoins] = useState<number | null>(null);
  const [txns, setTxns] = useState<CoinTxn[]>([]);
  const [pending, setPending] = useState<PendingTransfer[]>([]);
  const [friends, setFriends] = useState<FriendEntry[]>([]);
  const [panel, setPanel] = useState<Panel>('none');
  /** WS 林币事件计数:每次 +1 触发一次全量刷新(余额/待领取/流水) */
  const [live, setLive] = useState(0);
  const [claiming, setClaiming] = useState<number | null>(null);

  // 转账表单
  const [tTo, setTTo] = useState<number | ''>('');
  const [tAmount, setTAmount] = useState('');
  const [tNote, setTNote] = useState('');
  const [tBusy, setTBusy] = useState(false);

  // 兑换表单
  const [rCode, setRCode] = useState('');
  const [rBusy, setRBusy] = useState(false);

  // 充值单表单
  const [cAmount, setCAmount] = useState('');
  const [cChannel, setCChannel] = useState<'wechat' | 'alipay' | 'bank'>('wechat');
  const [cBusy, setCBusy] = useState(false);
  const [cOrder, setCOrder] = useState<string | null>(null);

  const [msg, setMsg] = useState<{ text: string; error: boolean } | null>(null);

  /** 余额 + 流水 + 待领取(领取/WS 事件后统一刷新) */
  const loadAll = useCallback(async () => {
    if (!token) return;
    try {
      const [b, t, p] = await Promise.all([
        coinsExt.balance(token),
        coinsExt.transactions(token),
        coinsExt.pendingTransfers(token),
      ]);
      setCoins(b.coins);
      setTxns(t.transactions);
      setPending(p.transfers);
    } catch {
      /* 静默:卡片降级为仅展示入口(未登录/网络异常) */
    }
  }, [token]);

  useEffect(() => {
    void loadAll();
  }, [loadAll, live]);

  /** 林币 WS 事件:收到任意 coin_* 即刷新(coin_transfer / coin_transfer_update / coin_redpack*) */
  useEffect(() => {
    if (!token) return;
    let closed = false;
    let retries = 0;
    let timer: number | null = null;
    let handle: { close: () => void } | null = null;
    const connect = () => {
      handle = connectWs(token, {
        onMessage: (m) => {
          if (!String(m.type).startsWith('coin_')) return;
          setLive((v) => v + 1);
        },
        onClose: () => {
          // 断线自动重连(与 Chat 页同策略,指数退避封顶 15s):否则本页会静默失去实时刷新
          if (closed) return;
          const delay = Math.min(1000 * 2 ** retries, 15_000);
          retries += 1;
          timer = window.setTimeout(connect, delay);
        },
      });
    };
    connect();
    return () => {
      closed = true;
      if (timer !== null) window.clearTimeout(timer);
      handle?.close();
    };
  }, [token]);

  const openTransfer = async () => {
    setPanel('transfer');
    setMsg(null);
    try {
      const r = await friendsExt.list(token);
      setFriends(r.friends);
      setTTo(r.friends[0]?.userId ?? '');
    } catch { setFriends([]); }
  };

  const doTransfer = async () => {
    if (tTo === '' || !tAmount) return;
    const amount = Number(tAmount);
    if (!Number.isInteger(amount) || amount < 1) { setMsg({ text: '金额需为 ≥1 的整数', error: true }); return; }
    setTBusy(true); setMsg(null);
    try {
      const r = await coinsExt.transfer(tTo, amount, tNote.trim() || undefined, token);
      // v2:挂起式,对方领取后才入账
      setMsg({ text: `已挂起,等待对方领取 24h(转账 #${r.transferId},余额 ${r.fromBalance})`, error: false });
      setTAmount(''); setTNote('');
      setPanel('none');
      await loadAll();
    } catch (e) {
      const code = e instanceof ApiError ? e.message : null;
      setMsg({
        text: code === 'insufficient' ? '林币余额不足' : code === 'rate_limited' ? '操作过于频繁,请稍后' : '转账失败,请重试',
        error: true,
      });
    } finally { setTBusy(false); }
  };

  /** 领取待领取转账(成功后余额/流水/列表一起刷新) */
  const doClaim = async (id: number) => {
    setClaiming(id);
    setMsg(null);
    try {
      const r = await coinsExt.claimTransfer(id, token);
      setMsg({ text: `已领取 ${r.amount} 林币(来自 ${r.fromNick}),当前余额 ${r.balance}`, error: false });
      await loadAll();
    } catch (e) {
      const code = e instanceof ApiError ? e.message : null;
      setMsg({
        text:
          code === 'expired'
            ? '该转账已过期,金额已退回对方'
            : code === 'already_claimed'
              ? '该转账已被领取'
              : code === 'rate_limited'
                ? '操作过于频繁,请稍后'
                : '领取失败,请重试',
        error: true,
      });
      await loadAll();
    } finally { setClaiming(null); }
  };

  const doRedeem = async () => {
    if (!rCode.trim()) return;
    setRBusy(true); setMsg(null);
    try {
      const r = await coinsExt.redeem(rCode.trim(), token);
      setMsg({ text: `兑换成功,+${r.amount} 林币(余额 ${r.balance})`, error: false });
      setRCode('');
      setPanel('none');
      await loadAll();
    } catch (e) {
      const code = e instanceof ApiError ? e.message : null;
      setMsg({
        text: code === 'code_used' ? '该充值码已被使用' : code === 'code_expired' ? '该充值码已过期' : code === 'code_not_found' ? '充值码无效' : '兑换失败,请检查充值码',
        error: true,
      });
    } finally { setRBusy(false); }
  };

  const doCharge = async () => {
    const amount = Number(cAmount);
    if (!Number.isInteger(amount) || amount < 1) { setMsg({ text: '金额需为 ≥1 的整数', error: true }); return; }
    setCBusy(true); setMsg(null);
    try {
      const r = await coinsExt.charge(amount, cChannel, token);
      setMsg({ text: `订单 ${r.order.orderId}(待到账:${r.order.instruction})`, error: false });
      setCOrder(r.order.orderId);
      setCAmount('');
    } catch (e) {
      const code = e instanceof ApiError ? e.message : null;
      setMsg({ text: code === 'rate_limited' ? '操作过于频繁,请稍后' : '下单失败,请重试', error: true });
    } finally { setCBusy(false); }
  };

  const friendName = (id: number) => friends.find((f) => f.userId === id)?.nickname || `账号${id}`;

  return (
    <div className="mv-card" style={{ border: '1px solid rgba(255,179,0,0.4)' }}>
      {/* 余额 */}
      <div className="mv-me-card-body">
        <div style={{ display: 'flex', alignItems: 'baseline', gap: 8, justifyContent: 'space-between' }}>
          <div>
            <div style={{ fontSize: 28, fontWeight: 700, color: '#ffb300' }}>{coins ?? '—'} <span style={{ fontSize: 13, color: 'var(--text-dim)' }}>林币</span></div>
            <div className="mv-hint">LinMinHao 专属虚拟货币 · 好友互转 · 充值码兑换</div>
          </div>
        </div>

        {/* 待领取转账(v2 挂起式) */}
        {pending.length > 0 && (
          <div
            style={{
              marginTop: 12,
              padding: '8px 10px',
              borderRadius: 10,
              background: 'rgba(255,159,10,0.12)',
              border: '1px solid rgba(255,159,10,0.38)',
            }}
          >
            <div className="mv-hint" style={{ textAlign: 'left', color: '#ffb300', marginBottom: 4 }}>
              💸 待领取转账 · {pending.length} 笔
            </div>
            {pending.map((p) => (
              <div key={p.id} style={{ display: 'flex', alignItems: 'center', gap: 8, padding: '6px 0' }}>
                <div style={{ flex: 1, minWidth: 0 }}>
                  <div style={{ fontSize: 13.5 }}>
                    {p.fromNick} 转账 <b style={{ color: '#ffb300' }}>{p.amount}</b> 林币
                  </div>
                  <div className="mv-hint" style={{ textAlign: 'left', fontSize: 11 }}>
                    {p.note ? `${p.note} · ` : ''}{fmtRemain(p.expiresAt)}
                  </div>
                </div>
                <button
                  className="mv-btn"
                  style={{ flex: 'none', padding: '6px 14px', fontSize: 13 }}
                  disabled={claiming === p.id}
                  onClick={() => void doClaim(p.id)}
                >
                  {claiming === p.id ? '领取中…' : '领取'}
                </button>
              </div>
            ))}
          </div>
        )}

        <div style={{ display: 'flex', gap: 8, marginTop: 12 }}>
          <button className="mv-btn" style={{ flex: 1 }} onClick={() => openTransfer()}>🔁 转账</button>
          <button className="mv-btn" style={{ flex: 1 }} onClick={() => { setPanel('redeem'); setMsg(null); }}>🎫 兑换充值码</button>
          <button className="mv-btn" style={{ flex: 1 }} onClick={() => { setPanel('charge'); setMsg(null); }}>💰 充值</button>
        </div>
        {msg && <p className={msg.error ? 'mv-error' : 'mv-hint'} style={{ textAlign: 'left' }}>{msg.text}</p>}

        {/* 转账面板 */}
        {panel === 'transfer' && (
          <div style={{ marginTop: 10 }}>
            {friends.length === 0 ? (
              <p className="mv-hint" style={{ textAlign: 'left' }}>还没有好友,先去「联系人」添加再转账</p>
            ) : (
              <select className="mv-input" value={tTo} onChange={(e) => setTTo(e.target.value ? Number(e.target.value) : '')}>
                {friends.map((f) => <option key={f.userId} value={f.userId}>{f.nickname}({f.handle})</option>)}
              </select>
            )}
            <input className="mv-input" style={{ marginTop: 8 }} type="number" inputMode="numeric" placeholder="金额(林币)" value={tAmount} onChange={(e) => setTAmount(e.target.value)} />
            <input className="mv-input" style={{ marginTop: 8 }} placeholder="备注(可选)" value={tNote} onChange={(e) => setTNote(e.target.value)} />
            <p className="mv-hint" style={{ textAlign: 'left', marginTop: 6 }}>挂起式转账:对方 24 小时内领取才入账,超时原路退回。</p>
            <div style={{ display: 'flex', gap: 8, marginTop: 10 }}>
              <button className="mv-btn" style={{ flex: 1 }} disabled={tBusy || tTo === '' || !tAmount} onClick={() => void doTransfer()}>{tBusy ? '转账中…' : `转账给 ${tTo ? friendName(tTo) : '好友'}`}</button>
              <button className="mv-btn mv-btn-ghost" onClick={() => setPanel('none')}>收起</button>
            </div>
          </div>
        )}

        {/* 兑换面板 */}
        {panel === 'redeem' && (
          <div style={{ marginTop: 10 }}>
            <p className="mv-hint" style={{ textAlign: 'left' }}>输入管理员发放的充值码(外部付款对账到账后发放)</p>
            <input className="mv-input" style={{ marginTop: 8 }} placeholder="充值码" value={rCode} onChange={(e) => setRCode(e.target.value.toUpperCase())} />
            <div style={{ display: 'flex', gap: 8, marginTop: 10 }}>
              <button className="mv-btn" style={{ flex: 1 }} disabled={rBusy || !rCode.trim()} onClick={() => void doRedeem()}>{rBusy ? '兑换中…' : '兑换'}</button>
              <button className="mv-btn mv-btn-ghost" onClick={() => setPanel('none')}>收起</button>
            </div>
          </div>
        )}

        {/* 充值面板 */}
        {panel === 'charge' && (
          <div style={{ marginTop: 10 }}>
            <p className="mv-hint" style={{ textAlign: 'left' }}>充值走人工对账:下单后通过所选方式付款,管理员确认到账即可入账。</p>
            <div style={{ display: 'flex', gap: 6, marginTop: 8 }}>
              {(['wechat', 'alipay', 'bank'] as const).map((c) => (
                <button key={c} className={'mv-btn' + (cChannel === c ? '' : ' mv-btn-ghost')} style={{ flex: 1 }} onClick={() => setCChannel(c)}>
                  {c === 'wechat' ? '微信' : c === 'alipay' ? '支付宝' : '银行卡'}
                </button>
              ))}
            </div>
            <input className="mv-input" style={{ marginTop: 8 }} type="number" inputMode="numeric" placeholder="充值金额(林币)" value={cAmount} onChange={(e) => setCAmount(e.target.value)} />
            <button className="mv-btn" style={{ width: '100%', marginTop: 10 }} disabled={cBusy || !cAmount} onClick={() => void doCharge()}>{cBusy ? '下单中…' : '生成充值订单'}</button>
            {cOrder && <p className="mv-hint" style={{ textAlign: 'left', marginTop: 8 }}>订单号:{cOrder}</p>}
          </div>
        )}

        {/* 流水 */}
        {txns.length > 0 && (
          <div style={{ marginTop: 12 }}>
            <div className="mv-hint" style={{ textAlign: 'left', marginBottom: 6 }}>近期流水</div>
            <div style={{ maxHeight: 160, overflowY: 'auto' }}>
              {txns.slice(0, 10).map((t, i) => {
                // transfer_settled 是 0 额审计流水:灰显且不显示金额符号
                const audit = t.kind === 'transfer_settled';
                return (
                  <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '6px 0', borderBottom: '1px solid rgba(128,128,128,0.15)', fontSize: 13 }}>
                    <span style={{ color: audit ? 'var(--text-dim)' : t.amount >= 0 ? '#34c759' : '#ff3b30' }}>
                      {audit ? '·' : `${t.amount >= 0 ? '+' : ''}${t.amount}`} · {kindLabel(t.kind)}
                    </span>
                    <span className="mv-hint" style={{ textAlign: 'right' }}>{fmtTime(t.ts)}</span>
                  </div>
                );
              })}
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
