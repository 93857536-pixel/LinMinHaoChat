import { db } from './db.js';
import { logger } from './logger.js';

/**
 * 林币超时 sweep:每分钟扫一次,把过期的「转账 pending」与「红包 active」原路退回。
 * 与懒判(claim/list 时当场翻态)双保险——sweep 保证无人操作也定时兜底。
 * 每条记录独立事务,失败不影响其他;定时器 unref(不阻止进程退出)。
 * 设计契约: server/SPEC-coins-v2.md
 */
const TRANSFER_TTL_MS = 24 * 3_600_000;

/** 退回一条过期转账:发主余额 + 流水 transfer_refund + status=expired */
function refundExpiredTransfer(id: number, fromUser: number, amount: number): number {
  let refunded = 0;
  const tx = db.transaction(() => {
    const r = db.prepare("UPDATE coin_transfers SET status='expired' WHERE id=? AND status='pending'").run(id);
    if (r.changes === 0) return;
    const u = db.prepare('SELECT coins FROM users WHERE id=?').get(fromUser) as { coins: number };
    const next = u.coins + amount;
    db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, Date.now(), fromUser);
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(fromUser, amount, next, 'transfer_refund', id, `转账#${id} 超时退回`, Date.now());
    refunded = amount;
  });
  try {
    tx();
  } catch (e) {
    logger.error('coin_sweep_transfer_refund_failed', { id, message: (e as Error).message });
  }
  return refunded;
}

/** 退回一条过期红包:发主余额 + 剩余 + 流水 redpack_refund + status=refunded */
function refundExpiredRedpack(id: number, sender: number, room: string, remain: number): number {
  let refunded = 0;
  const tx = db.transaction(() => {
    const r = db.prepare("UPDATE coin_redpack SET status='refunded' WHERE id=? AND status='active'").run(id);
    if (r.changes === 0) return;
    if (remain > 0) {
      const u = db.prepare('SELECT coins FROM users WHERE id=?').get(sender) as { coins: number };
      const next = u.coins + remain;
      db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, Date.now(), sender);
      db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
        .run(sender, remain, next, 'redpack_refund', id, `红包#${id} 超时退回`, Date.now());
      refunded = remain;
    }
  });
  try {
    tx();
  } catch (e) {
    logger.error('coin_sweep_redpack_refund_failed', { id, message: (e as Error).message });
  }
  return refunded;
}

function runOnce(): void {
  const now = Date.now();
  // 1) 过期转账(24h 未领取)
  const transfers = db.prepare(
    "SELECT id, from_user, amount FROM coin_transfers WHERE status='pending' AND expires_at<?"
  ).all(now) as { id: number; from_user: number; amount: number }[];
  let tCount = 0;
  for (const t of transfers) {
    if (refundExpiredTransfer(t.id, t.from_user, t.amount) > 0) tCount++;
  }
  // 2) 过期红包(72h 未领光)
  const redpacks = db.prepare(
    "SELECT id, sender_id, room_id, remain_amount FROM coin_redpack WHERE status='active' AND expires_at<?"
  ).all(now) as { id: number; sender_id: number; room_id: string; remain_amount: number }[];
  let rCount = 0;
  for (const rp of redpacks) {
    if (refundExpiredRedpack(rp.id, rp.sender_id, rp.room_id, rp.remain_amount) > 0) rCount++;
  }
  if (tCount > 0 || rCount > 0) {
    logger.info('coin_sweep', { transfersExpired: tCount, redpacksExpired: rCount });
  }
}

/** 启动每分钟 sweep(unref,不阻止进程退出)。index.ts 调用。 */
export function startCoinSweep(): void {
  const timer = setInterval(() => {
    try {
      runOnce();
    } catch (e) {
      logger.error('coin_sweep_failed', { message: (e as Error).message });
    }
  }, 60_000);
  timer.unref();
  // 启动即扫一次(历史遗留的过期记录立即退回)
  try {
    runOnce();
  } catch (e) {
    logger.error('coin_sweep_boot_failed', { message: (e as Error).message });
  }
  logger.info('coin_sweep_started', { intervalMs: 60_000, transferTtlMs: TRANSFER_TTL_MS });
}
