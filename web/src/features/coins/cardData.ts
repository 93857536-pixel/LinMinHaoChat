/**
 * 聊天 coin 卡片(kind=coin)的密文载荷格式 —— 与 server/SPEC-coins-v2.md「聊天卡片」逐字对齐:
 *   转账 {"c":"transfer","id":12,"from":3,"to":4,"amount":100,"note":"...","status":"pending"}
 *   红包 {"c":"redpack","id":56,"amount":88,"count":3,"note":"恭喜发财","senderId":3}
 * 历史消息只能靠密文里的这些字段渲染首屏,终态由 GET /coins/transfers/:id | /coins/redpack/:id 刷新。
 */

export interface CoinTransferCard {
  c: 'transfer';
  id: number;
  from: number;
  to?: number;
  amount: number;
  note?: string;
  status?: string;
}

export interface CoinRedpackCard {
  c: 'redpack';
  id: number;
  amount: number;
  count: number;
  note?: string;
  senderId: number;
}

export type CoinCardData = CoinTransferCard | CoinRedpackCard;

/** 宽松解析(跨端字段可能缺失,字段缺失时返回 null 而不是抛错) */
export function parseCoinCard(raw: unknown): CoinCardData | null {
  if (!raw || typeof raw !== 'object') return null;
  const v = raw as Record<string, unknown>;
  const id = Number(v.id);
  const amount = Number(v.amount);
  if (!Number.isFinite(id) || id <= 0 || !Number.isFinite(amount)) return null;
  if (v.c === 'transfer') {
    const from = Number(v.from);
    if (!Number.isFinite(from)) return null;
    return {
      c: 'transfer',
      id,
      from,
      to: Number.isFinite(Number(v.to)) ? Number(v.to) : undefined,
      amount,
      note: typeof v.note === 'string' ? v.note : undefined,
      status: typeof v.status === 'string' ? v.status : undefined,
    };
  }
  if (v.c === 'redpack') {
    const senderId = Number(v.senderId);
    const count = Number(v.count);
    if (!Number.isFinite(senderId) || !Number.isFinite(count)) return null;
    return {
      c: 'redpack',
      id,
      amount,
      count,
      note: typeof v.note === 'string' ? v.note : undefined,
      senderId,
    };
  }
  return null;
}
