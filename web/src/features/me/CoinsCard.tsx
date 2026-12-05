/**
 * 林币卡片(移动壳 features/me)—— App 内专属虚拟货币。
 *  - 余额展示
 *  - 转账:选好友 + 金额 + 备注 → coinsExt.transfer(原子双写,余额不足 402)
 *  - 充值码兑换:coinsExt.redeem(管理员签发/外部对账到账后发放)
 *  - 充值下单:coinsExt.charge(人工对账,生成订单号,线下付款后管理员确认到账;
 *    预留 wechat/alipay/bank channel,将来接官方商户 API 客户端零改动)
 *  - 流水:coinsExt.transactions
 *
 * 端点全部来自 ../api-ext.ts(coinsExt / friendsExt),与 server/src/routes/coins.ts 逐字对齐。
 * 样式复用 mobile/mobile.css 的 mv-* 原子类。
 */
import { useEffect, useState } from 'react';
import { useAuth } from '../../auth';
import {
  ApiError,
  coinsExt,
  friendsExt,
  type CoinTxn,
  type FriendEntry,
} from '../api-ext';

function fmtTime(ts: number): string {
  const d = new Date(ts);
  const p = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

function kindLabel(kind: string): string {
  switch (kind) {
    case 'welcome': return '注册赠送';
    case 'transfer_in': return '收到转账';
    case 'transfer_out': return '转出';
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
  const [friends, setFriends] = useState<FriendEntry[]>([]);
  const [panel, setPanel] = useState<Panel>('none');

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

  useEffect(() => {
    let cancelled = false;
    (async () => {
      if (!token) return;
      try {
        const [b, t] = await Promise.all([
          coinsExt.balance(token),
          coinsExt.transactions(token),
        ]);
        if (cancelled) return;
        setCoins(b.coins);
        setTxns(t.transactions);
      } catch { /* 静默:卡片降级为仅展示入口 */ }
    })();
    return () => { cancelled = true; };
  }, []);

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
      await coinsExt.transfer(tTo, amount, tNote.trim() || undefined, token);
      setMsg({ text: `已转账 ${amount} 林币`, error: false });
      setTAmount(''); setTNote('');
      setPanel('none');
      const b = await coinsExt.balance(token); setCoins(b.coins);
      const t = await coinsExt.transactions(token); setTxns(t.transactions);
    } catch (e) {
      const code = e instanceof ApiError ? e.message : null;
      setMsg({
        text: code === 'insufficient' ? '林币余额不足' : code === 'rate_limited' ? '操作过于频繁,请稍后' : '转账失败,请重试',
        error: true,
      });
    } finally { setTBusy(false); }
  };

  const doRedeem = async () => {
    if (!rCode.trim()) return;
    setRBusy(true); setMsg(null);
    try {
      const r = await coinsExt.redeem(rCode.trim(), token);
      setMsg({ text: `兑换成功,+${r.amount} 林币(余额 ${r.balance})`, error: false });
      setRCode('');
      setPanel('none');
      const b = await coinsExt.balance(token); setCoins(b.coins);
      const t = await coinsExt.transactions(token); setTxns(t.transactions);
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
              {txns.slice(0, 10).map((t, i) => (
                <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '6px 0', borderBottom: '1px solid rgba(128,128,128,0.15)', fontSize: 13 }}>
                  <span style={{ color: t.amount >= 0 ? '#34c759' : '#ff3b30' }}>
                    {t.amount >= 0 ? '+' : ''}{t.amount} · {kindLabel(t.kind)}
                  </span>
                  <span className="mv-hint" style={{ textAlign: 'right' }}>{fmtTime(t.ts)}</span>
                </div>
              ))}
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
