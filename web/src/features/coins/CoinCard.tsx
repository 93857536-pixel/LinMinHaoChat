/**
 * 聊天里的林币卡片(kind=coin 消息的渲染体)。
 *  - 转账卡(橙色):「谁转账给你 N 林币」+ 领取按钮 → POST /coins/transfers/:id/claim
 *  - 红包卡(红色):「谁发了 N 林币红包(M 份)」+ 抢按钮 → POST /coins/redpack/:id/claim
 *  - 终态置灰:已领取 / 已过期退回 / 已抢完;发主看到「你发起的」不可领
 *  - 首屏状态取自密文(card),挂载与 refreshTick 变化时用 GET 单条接口刷新终态
 *    (WS 的 coin_transfer_update / coin_redpack_claim / coin_redpack_update 由 Chat 转为 tick)
 */
import { useCallback, useEffect, useState, type CSSProperties } from 'react';
import { ApiError, coinsExt, type CoinTransferView, type RedpackView } from '../api-ext';
import type { CoinCardData } from './cardData';

function fmtExpire(expiresAt: number): string {
  const ms = expiresAt - Date.now();
  if (ms <= 0) return '已到期';
  const h = Math.floor(ms / 3_600_000);
  const m = Math.floor((ms % 3_600_000) / 60_000);
  if (h > 0) return `${h} 小时 ${m} 分后过期`;
  return `${Math.max(1, m)} 分钟后过期`;
}

interface Props {
  card: CoinCardData;
  myId: number;
  token: string;
  /** 外部刷新的计数(WS 事件/手动刷新)+1 即重新 GET 终态 */
  refreshTick?: number;
}

const cardBase: CSSProperties = {
  width: 248,
  borderRadius: 14,
  padding: '12px 14px',
  color: '#fff',
  boxSizing: 'border-box',
  boxShadow: '0 6px 18px rgba(0,0,0,0.22)',
  userSelect: 'none',
};

const btnBase: CSSProperties = {
  border: 'none',
  borderRadius: 999,
  padding: '5px 14px',
  fontSize: 12.5,
  fontWeight: 600,
  cursor: 'pointer',
  flex: 'none',
};

export default function CoinCard({ card, myId, token, refreshTick = 0 }: Props) {
  const [tx, setTx] = useState<CoinTransferView | null>(null);
  const [rp, setRp] = useState<RedpackView | null>(null);
  const [myShare, setMyShare] = useState<number | null>(null);
  const [busy, setBusy] = useState(false);
  const [hint, setHint] = useState<{ text: string; error: boolean } | null>(null);

  const load = useCallback(async () => {
    if (!token) return;
    try {
      if (card.c === 'transfer') {
        const r = await coinsExt.transferDetail(card.id, token);
        setTx(r.transfer);
      } else {
        const r = await coinsExt.redpackDetail(card.id, token);
        setRp(r.rp);
        if (r.rp.myShare != null) setMyShare(r.rp.myShare);
      }
    } catch {
      /* 查询失败(网络/成员变更):卡片退回密文里的初始状态 */
    }
  }, [card, token]);

  useEffect(() => {
    void load();
  }, [load, refreshTick]);

  const doClaimTransfer = async () => {
    setBusy(true);
    setHint(null);
    try {
      const r = await coinsExt.claimTransfer(card.id, token);
      setHint({ text: `已领取 ${r.amount} 林币,余额 ${r.balance}`, error: false });
      await load();
    } catch (e) {
      const code = e instanceof ApiError ? e.message : '';
      setHint({
        text: code === 'expired' ? '该转账已过期退回' : code === 'already_claimed' ? '该转账已被领取' : '领取失败,请重试',
        error: true,
      });
      await load();
    } finally {
      setBusy(false);
    }
  };

  const doClaimRedpack = async () => {
    setBusy(true);
    setHint(null);
    try {
      const r = await coinsExt.claimRedpack(card.id, token);
      setMyShare(r.amount);
      setHint({ text: `抢到 ${r.amount} 林币`, error: false });
      await load();
    } catch (e) {
      const code = e instanceof ApiError ? e.message : '';
      setHint({
        text:
          code === 'finished'
            ? '红包已被抢完'
            : code === 'already_claimed'
              ? '你已经抢过这个红包了'
              : code === 'expired'
                ? '该红包已过期退回'
                : code === 'sender'
                  ? '不能抢自己发的红包'
                  : '领取失败,请重试',
        error: true,
      });
      await load();
    } finally {
      setBusy(false);
    }
  };

  /* ---------------- 转账卡 ---------------- */
  if (card.c === 'transfer') {
    const amount = tx?.amount ?? card.amount;
    const fromNick = tx?.fromNick || `用户 #${card.from}`;
    const status = tx?.status || card.status || 'pending';
    const isMine = tx ? tx.mine : card.from === myId;
    const expired = status === 'expired';
    const claimed = status === 'claimed';
    const pending = status === 'pending';

    let btnText = '领取';
    let disabled = busy || !pending || isMine;
    if (isMine) { btnText = '你发起的'; disabled = true; }
    else if (claimed) { btnText = '已领取'; disabled = true; }
    else if (expired) { btnText = '已过期退回'; disabled = true; }

    const sub = isMine
      ? (claimed ? '对方已领取' : expired ? '超时未领,已退回' : '等待对方领取')
      : claimed
        ? '已领取'
        : expired
          ? '超时未领,已退回'
          : '待你领取';

    return (
      <div style={{ ...cardBase, background: 'linear-gradient(135deg,#ff9f0a,#e8590c)' }}>
        <div style={{ display: 'flex', alignItems: 'center', gap: 6, fontSize: 12.5, opacity: 0.92 }}>
          <span>💸</span>
          <span>林币转账</span>
        </div>
        <div style={{ display: 'flex', alignItems: 'baseline', gap: 6, marginTop: 6 }}>
          <span style={{ fontSize: 26, fontWeight: 700, letterSpacing: 0.5 }}>{amount}</span>
          <span style={{ fontSize: 12.5, opacity: 0.92 }}>林币</span>
        </div>
        <div style={{ fontSize: 12.5, marginTop: 4, opacity: 0.95 }}>
          {fromNick} 转账给你{isMine ? '的好友' : ''}
        </div>
        {card.note && (
          <div style={{ fontSize: 12, marginTop: 4, opacity: 0.85, wordBreak: 'break-all' }}>备注:{card.note}</div>
        )}
        {tx && pending && !isMine && (
          <div style={{ fontSize: 11, marginTop: 4, opacity: 0.8 }}>{fmtExpire(tx.expiresAt)}</div>
        )}
        {hint && (
          <div style={{ fontSize: 11.5, marginTop: 6, background: 'rgba(0,0,0,0.15)', borderRadius: 8, padding: '4px 8px' }}>
            {hint.text}
          </div>
        )}
        <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginTop: 10 }}>
          <span style={{ fontSize: 11.5, opacity: 0.85 }}>{sub}</span>
          <button
            style={{
              ...btnBase,
              background: disabled ? 'rgba(255,255,255,0.28)' : '#fff',
              color: disabled ? 'rgba(255,255,255,0.92)' : '#d9640a',
            }}
            disabled={disabled}
            onClick={() => void doClaimTransfer()}
          >
            {busy ? '领取中…' : btnText}
          </button>
        </div>
      </div>
    );
  }

  /* ---------------- 红包卡 ---------------- */
  const totalAmount = rp?.amount ?? card.amount;
  const totalCount = rp?.count ?? card.count;
  const senderNick = rp?.senderNick || `用户 #${card.senderId}`;
  const remainCount = rp?.remainCount ?? totalCount;
  const status = rp?.status ?? 'active';
  const isSender = rp ? rp.senderId === myId : card.senderId === myId;
  const refunded = status === 'refunded';
  const finished = !refunded && (status === 'finished' || remainCount <= 0);
  const got = myShare != null;

  let btnText = '抢红包';
  let disabled = busy || isSender || got || finished || refunded;
  if (isSender) { btnText = '你发的红包'; disabled = true; }
  else if (got) { btnText = `已领 ${myShare}`; disabled = true; }
  else if (refunded) { btnText = '已过期退回'; disabled = true; }
  else if (finished) { btnText = '已抢完'; disabled = true; }

  return (
    <div style={{ ...cardBase, background: 'linear-gradient(135deg,#fa5151,#c1272d)' }}>
      <div style={{ display: 'flex', alignItems: 'center', gap: 6, fontSize: 12.5, opacity: 0.92 }}>
        <span>🧧</span>
        <span>林币红包</span>
      </div>
      <div style={{ display: 'flex', alignItems: 'baseline', gap: 6, marginTop: 6 }}>
        <span style={{ fontSize: 26, fontWeight: 700, letterSpacing: 0.5 }}>{totalAmount}</span>
        <span style={{ fontSize: 12.5, opacity: 0.92 }}>林币 · {totalCount} 份</span>
      </div>
      <div style={{ fontSize: 12.5, marginTop: 4, opacity: 0.95 }}>{senderNick} 发出的红包</div>
      {card.note && (
        <div style={{ fontSize: 12, marginTop: 4, opacity: 0.85, wordBreak: 'break-all' }}>{card.note}</div>
      )}
      <div style={{ fontSize: 11, marginTop: 4, opacity: 0.8 }}>
        {refunded ? '已过期退回' : finished ? `已被抢完(${totalCount} 份)` : `剩余 ${remainCount} 份`}
      </div>
      {hint && (
        <div style={{ fontSize: 11.5, marginTop: 6, background: 'rgba(0,0,0,0.15)', borderRadius: 8, padding: '4px 8px' }}>
          {hint.text}
        </div>
      )}
      <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginTop: 10 }}>
        <span style={{ fontSize: 11.5, opacity: 0.85 }}>
          {isSender ? '你发出的红包' : got ? `我抢到 ${myShare} 林币` : '手慢无'}
        </span>
        <button
          style={{
            ...btnBase,
            background: disabled ? 'rgba(255,255,255,0.28)' : '#fff',
            color: disabled ? 'rgba(255,255,255,0.92)' : '#c1272d',
          }}
          disabled={disabled}
          onClick={() => void doClaimRedpack()}
        >
          {busy ? '领取中…' : btnText}
        </button>
      </div>
    </div>
  );
}
