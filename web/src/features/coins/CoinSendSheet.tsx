/**
 * 聊天页里的林币发送面板(群红包 / 私聊转账)。
 *  - 红包:POST /coins/redpack/send → 返回 rp → onSent({c:'redpack',...}) 由聊天页加密成 kind=coin 消息
 *  - 转账:POST /coins/transfer → 返回 transferId(pending 24h)→ onSent({c:'transfer',...})
 * 服务端响应字段见 server/SPEC-coins-v2.md;错误码按服务端 error 逐字映射文案。
 */
import { useEffect, useState } from 'react';
import { ApiError, coinsExt } from '../api-ext';
import type { CoinCardData } from './cardData';

interface Props {
  open: boolean;
  mode: 'redpack' | 'transfer';
  roomId: string;
  /** 转账必填(dm 里的对方 userId) */
  peerId?: number;
  /** 我的 userId(卡片的 from / senderId) */
  myId: number;
  token: string;
  onClose: () => void;
  /** 成功后把卡片载荷交给聊天页发消息 */
  onSent: (card: CoinCardData) => void | Promise<void>;
}

function errText(code: string, mode: 'redpack' | 'transfer'): string {
  switch (code) {
    case 'insufficient': return '林币余额不足';
    case 'rate_limited': return '操作过于频繁,请稍后再试';
    case 'bad_amount': return mode === 'redpack' ? '金额不合法(需 ≥1 的整数)' : '金额不合法';
    case 'bad_count': return '份数不合法(1~100)';
    case 'amount_less_than_count': return '总金额不能小于份数(每份至少 1 林币)';
    case 'too_many_claims': return '份数超过群成员数(不含自己)';
    case 'not_member': return '你不在该群,无法发红包';
    case 'bad_room': return '会话无效';
    case 'self': return '不能转账给自己';
    case 'bad_user': return '收款人无效';
    case 'user_banned': return '对方账号已被封禁';
    case 'user_not_found': return '对方账号不存在';
    default: return mode === 'redpack' ? '发红包失败,请重试' : '转账失败,请重试';
  }
}

export default function CoinSendSheet({ open, mode, roomId, peerId, myId, token, onClose, onSent }: Props) {
  const [amount, setAmount] = useState('');
  const [count, setCount] = useState('');
  const [note, setNote] = useState('');
  const [isRandom, setIsRandom] = useState(true);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ text: string; error: boolean } | null>(null);

  // 每次打开重置表单(关闭动画期间不重置,避免闪变)
  useEffect(() => {
    if (open) {
      setAmount('');
      setCount('');
      setNote('');
      setIsRandom(true);
      setMsg(null);
      setBusy(false);
    }
  }, [open, mode]);

  if (!open) return null;

  const isRedpack = mode === 'redpack';
  const totalAmount = Number(amount);
  const totalCount = Number(count);
  const valid = isRedpack
    ? Number.isInteger(totalAmount) && totalAmount >= 1 && Number.isInteger(totalCount) && totalCount >= 1
      && totalCount <= 100 && totalAmount >= totalCount
    : Number.isInteger(totalAmount) && totalAmount >= 1 && typeof peerId === 'number' && peerId > 0;

  const submit = async () => {
    if (!valid || busy) return;
    setBusy(true);
    setMsg(null);
    try {
      if (isRedpack) {
        const r = await coinsExt.sendRedpack(
          {
            roomId,
            totalAmount,
            totalCount,
            isRandom,
            note: note.trim() || undefined,
          },
          token
        );
        await onSent({
          c: 'redpack',
          id: r.rp.id,
          amount: r.rp.amount,
          count: r.rp.count,
          note: note.trim() || undefined,
          senderId: myId,
        });
        setMsg({ text: `红包已发出:${totalAmount} 林币 / ${totalCount} 份`, error: false });
      } else {
        const r = await coinsExt.transfer(peerId as number, totalAmount, note.trim() || undefined, token);
        await onSent({
          c: 'transfer',
          id: r.transferId,
          from: myId,
          to: peerId,
          amount: totalAmount,
          note: note.trim() || undefined,
          status: 'pending',
        });
        // 说明:服务端 v2 是挂起式,对方领取后才入账
        setMsg({ text: '已挂起,等待对方领取 24h', error: false });
      }
      window.setTimeout(() => onClose(), 900);
    } catch (e) {
      const code = e instanceof ApiError ? e.message : '';
      setMsg({ text: errText(code, mode), error: true });
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="modal-backdrop" onClick={() => { if (!busy) onClose(); }}>
      <div className="modal" onClick={(e) => e.stopPropagation()}>
        <h3 style={{ marginBottom: 12 }}>{isRedpack ? '🧧 发群红包' : '💸 转账给好友'}</h3>
        <div className="field">
          <label>{isRedpack ? '总金额(林币)' : '金额(林币)'}</label>
          <input
            className="input"
            inputMode="numeric"
            placeholder="例如 88"
            value={amount}
            onChange={(e) => setAmount(e.target.value)}
          />
        </div>
        {isRedpack && (
          <div className="field">
            <label>份数(每人一份,不含自己)</label>
            <input
              className="input"
              inputMode="numeric"
              placeholder="例如 3"
              value={count}
              onChange={(e) => setCount(e.target.value)}
            />
          </div>
        )}
        <div className="field">
          <label>留言(可选)</label>
          <input
            className="input"
            placeholder={isRedpack ? '恭喜发财' : '备注'}
            value={note}
            maxLength={64}
            onChange={(e) => setNote(e.target.value)}
          />
        </div>
        {isRedpack && (
          <label style={{ display: 'flex', alignItems: 'center', gap: 8, fontSize: 13, marginBottom: 12 }}>
            <input type="checkbox" checked={isRandom} onChange={(e) => setIsRandom(e.target.checked)} />
            随机金额(关闭=每份等额)
          </label>
        )}
        {msg && <div className={msg.error ? 'error' : 'hint'}>{msg.text}</div>}
        <p className="hint" style={{ marginBottom: 12 }}>
          {isRedpack
            ? '发主不能抢自己的红包;72 小时未抢完,剩余金额原路退回。'
            : '转账为挂起式:对方在 24 小时内领取才入账,超时自动原路退回。'}
        </p>
        <div style={{ display: 'flex', gap: 8, justifyContent: 'flex-end' }}>
          <button className="btn btn-small btn-ghost" onClick={onClose} disabled={busy}>取消</button>
          <button className="btn btn-small btn-primary" onClick={() => void submit()} disabled={!valid || busy}>
            {busy ? '处理中…' : isRedpack ? '塞钱进红包' : '转账'}
          </button>
        </div>
      </div>
    </div>
  );
}
