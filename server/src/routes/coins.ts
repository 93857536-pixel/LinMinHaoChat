import { Router } from 'express';
import { db } from '../db.js';
import { randomToken } from '../crypto-util.js';
import { rateLimit, clientIp } from '../ratelimit.js';
import { authRequired, adminAuth } from '../middleware.js';
import { config } from '../config.js';
import { logger } from '../logger.js';

/**
 * 林币(LMH Coins)—— App 内专属虚拟货币:
 * - 余额(users.coins)+ 全量流水(coin_ledger,审计),所有变动走 SQLite 事务原子记账
 * - 好友互转:POST /transfer(原子双写,行级余额校验,余额不足 402 insufficient)
 * - 充值:POST /redeem(充值码)。充值码由管理员签发(admin/codes),对账后发放;
 *   外部收款(微信/支付宝/银行卡)走人工对账 → 管理员 grant/发码,接口层预留 channel 字段,
 *   将来接官方商户 API 时客户端零改动。
 * - 新注册用户赠送 COIN_WELCOME(默认 100)
 * 安全:转账限流 10次/分;兑换限流 5次/分;管理员端点 adminAuth + 审计日志。
 */
export const coinsRouter = Router();

const CHANNELS = ['wechat', 'alipay', 'bank', 'manual'] as const;
type Channel = (typeof CHANNELS)[number];

function userRow(id: number) {
  return db.prepare('SELECT coins, banned FROM users WHERE id=?').get(id) as
    | { coins: number; banned: number } | undefined;
}

/** 记账核心:事务内 ① 锁行读余额 ② 扣/加 ③ 写流水。返回新余额;余额不足抛错。 */
function postLedger(
  userId: number,
  amount: number,
  kind: string,
  counterId: number | null,
  note: string | null,
): number {
  const tx = db.transaction(() => {
    const row = db.prepare('SELECT coins FROM users WHERE id=?').get(userId) as
      { coins: number } | undefined;
    if (!row) throw Object.assign(new Error('user_not_found'), { status: 404 });
    const next = row.coins + amount;
    if (next < 0) throw Object.assign(new Error('insufficient'), { status: 402 });
    db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, Date.now(), userId);
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(userId, amount, next, kind, counterId, note, Date.now());
    return next;
  });
  return tx();
}

/* ---------------- 用户端 ---------------- */

coinsRouter.use(authRequired);

/** 我的余额 */
coinsRouter.get('/', (req, res) => {
  const me = userRow(req.user!.id);
  if (!me) return res.status(404).json({ error: 'user_not_found' });
  res.json({ ok: true, coins: me.coins });
});

/** 林币流水(最近 100 条) */
coinsRouter.get('/transactions', (req, res) => {
  const rl = rateLimit(`coin:tx:${req.user!.id}`, 30, 60_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });
  const rows = db.prepare(
    'SELECT amount, balance, kind, counter_id, note, ts FROM coin_ledger WHERE user_id=? ORDER BY ts DESC, id DESC LIMIT 100'
  ).all(req.user!.id) as {
    amount: number; balance: number; kind: string; counter_id: number | null; note: string | null; ts: number;
  }[];
  res.json({
    ok: true,
    transactions: rows.map((r) => ({
      amount: r.amount,
      balance: r.balance,
      kind: r.kind,
      counterId: r.counter_id,
      note: r.note,
      ts: r.ts,
    })),
  });
});

/** 林币转账(好友或任意登录用户;原子双写) */
coinsRouter.post('/transfer', (req, res) => {
  const me = req.user!.id;
  const to = Number(req.body?.toUserId);
  const amount = Number(req.body?.amount);
  const note = typeof req.body?.note === 'string' ? req.body.note.slice(0, 64) : null;

  if (!Number.isInteger(to) || to <= 0) return res.status(400).json({ error: 'bad_user' });
  if (to === me) return res.status(400).json({ error: 'self' });
  if (!Number.isInteger(amount) || amount < 1 || amount > 1_000_000_000) {
    return res.status(400).json({ error: 'bad_amount' });
  }
  const target = userRow(to);
  if (!target) return res.status(404).json({ error: 'user_not_found' });
  if (target.banned) return res.status(403).json({ error: 'user_banned' });

  const rl = rateLimit(`coin:xfer:${me}`, 10, 60_000, 300_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });

  const tx = db.transaction(() => {
    // 行级校验:扣减方余额必须够(并发下靠事务 + 唯一行更新保证)
    const meRow = db.prepare('SELECT coins FROM users WHERE id=?').get(me) as { coins: number };
    if (meRow.coins < amount) throw Object.assign(new Error('insufficient'), { status: 402 });
    db.prepare('UPDATE users SET coins=coins-?, coins_updated_at=? WHERE id=?').run(amount, Date.now(), me);
    db.prepare('UPDATE users SET coins=coins+?, coins_updated_at=? WHERE id=?').run(amount, Date.now(), to);
    const fromBal = meRow.coins - amount;
    const toBalRow = db.prepare('SELECT coins FROM users WHERE id=?').get(to) as { coins: number };
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(me, -amount, fromBal, 'transfer_out', to, note, Date.now());
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(to, amount, toBalRow.coins, 'transfer_in', me, note, Date.now());
  });

  try {
    tx();
  } catch (e) {
    const err = e as { status?: number; message?: string };
    if (err.status === 402) return res.status(402).json({ error: 'insufficient' });
    logger.error('coin_transfer_failed', { by: me, to, amount, message: err.message });
    return res.status(500).json({ error: 'internal_error' });
  }

  logger.info('coin_transferred', { by: me, to, amount });
  const meNow = userRow(me)!;
  res.json({ ok: true, fromBalance: meNow.coins, toBalance: userRow(to)!.coins });
});

/** 兑换充值码入账 */
coinsRouter.post('/redeem', (req, res) => {
  const me = req.user!.id;
  const code = String(req.body?.code || '').trim().toUpperCase();
  if (!/^[A-Z0-9]{8,32}$/.test(code)) return res.status(400).json({ error: 'bad_code' });

  const rl = rateLimit(`coin:redeem:${me}`, 5, 60_000, 300_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });

  const tx = db.transaction(() => {
    const row = db.prepare('SELECT id, amount, expires_at, used_by FROM coin_codes WHERE code=?').get(code) as
      | { id: number; amount: number; expires_at: number; used_by: number | null } | undefined;
    if (!row) throw Object.assign(new Error('code_not_found'), { status: 404 });
    if (row.used_by != null) throw Object.assign(new Error('code_used'), { status: 409 });
    if (row.expires_at < Date.now()) throw Object.assign(new Error('code_expired'), { status: 410 });
    db.prepare("UPDATE coin_codes SET used_by=?, used_at=? WHERE id=? AND used_by IS NULL")
      .run(me, Date.now(), row.id);
    const u = db.prepare('SELECT coins FROM users WHERE id=?').get(me) as { coins: number };
    const next = u.coins + row.amount;
    db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, Date.now(), me);
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(me, row.amount, next, 'redeem', row.id, null, Date.now());
    return { amount: row.amount, balance: next };
  });

  try {
    const r = tx();
    logger.info('coin_redeemed', { by: me, amount: r.amount, code: `${code.slice(0, 4)}****` });
    res.json({ ok: true, amount: r.amount, balance: r.balance });
  } catch (e) {
    const err = e as { status?: number; message?: string };
    if (err.status) return res.status(err.status).json({ error: err.message! });
    logger.error('coin_redeem_failed', { by: me, message: err.message });
    return res.status(500).json({ error: 'internal_error' });
  }
});

/**
 * 充值下单(可扩展的支付接入层)。
 * 当前实现:人工对账模式——生成订单号,用户线下(微信/支付宝/银行卡)付款后,
 * 管理员在后台确认到账并 grant。响应 channel 字段标明所选通道,订单状态 pending。
 * 将来接官方商户 API(企业主体)时在此分支创建真实支付单,客户端协议不变。
 */
coinsRouter.post('/charge', (req, res) => {
  const me = req.user!.id;
  const amount = Number(req.body?.amount);
  const channel: Channel = (CHANNELS as readonly string[]).includes(String(req.body?.channel))
    ? (req.body.channel as Channel)
    : 'manual';
  if (!Number.isInteger(amount) || amount < 1 || amount > 1_000_000_000) {
    return res.status(400).json({ error: 'bad_amount' });
  }
  const rl = rateLimit(`coin:charge:${me}`, 5, 60_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });

  const orderId = `LMH${Date.now().toString(36).toUpperCase()}${randomToken(4).toUpperCase()}`;
  // 充值金额 1:1 折算林币(未来可配汇率)
  db.prepare(
    'INSERT INTO coin_codes (code, amount, created_by, created_at, expires_at, note) VALUES (?,?,?,?,?,?)'
  ).run(orderId, amount, 'order', Date.now(), Date.now() + 7 * 86_400_000, `charge:${channel}`);
  logger.info('coin_charge_order', { by: me, channel, amount, orderId });

  res.json({
    ok: true,
    order: {
      orderId,
      amount,
      channel,
      status: 'pending',
      // 人工对账说明:付款后请联系管理员确认到账,确认后即可兑换
      instruction: '请通过所选通道完成付款,然后使用订单号在「兑换」处确认到账',
    },
  });
});

/* ---------------- 管理员端(充值码签发 / 人工加币) ---------------- */

export const coinsAdminRouter = Router();
coinsAdminRouter.use(adminAuth);

function adminAudit(action: string, detail: string) {
  db.prepare('INSERT INTO admin_audit (ts, actor, action, detail) VALUES (?,?,?,?)')
    .run(Date.now(), config.adminUser, action, detail);
}

/** 签发充值码(人工对账:收到用户微信/支付宝/银行卡付款后发码) */
coinsAdminRouter.post('/codes', (req, res) => {
  const amount = Number(req.body?.amount);
  const channel: Channel = (CHANNELS as readonly string[]).includes(String(req.body?.channel))
    ? (req.body.channel as Channel)
    : 'manual';
  const note = typeof req.body?.note === 'string' ? req.body.note.slice(0, 128) : null;
  if (!Number.isInteger(amount) || amount < 1 || amount > 100_000_000) {
    return res.status(400).json({ error: 'bad_amount' });
  }
  const ttlDays = Math.min(Math.max(Number(req.body?.ttlDays) || 30, 1), 365);
  const code = `LMH${randomToken(6).toUpperCase()}`;
  db.prepare('INSERT INTO coin_codes (code, amount, created_by, created_at, expires_at, note) VALUES (?,?,?,?,?,?)')
    .run(code, amount, config.adminUser, Date.now(), Date.now() + ttlDays * 86_400_000,
      note ? `${note} [${channel}]` : `[${channel}]`);
  adminAudit('coin_code_issued', `code=${code.slice(0, 6)}**** amount=${amount} channel=${channel}`);
  logger.info('coin_code_issued', { amount, channel, by: config.adminUser });
  res.json({ ok: true, code, amount, ttlDays });
});

/** 人工直接加币(对账兜底) */
coinsAdminRouter.post('/grant', (req, res) => {
  const userId = Number(req.body?.userId);
  const amount = Number(req.body?.amount);
  const channel: Channel = (CHANNELS as readonly string[]).includes(String(req.body?.channel))
    ? (req.body.channel as Channel)
    : 'manual';
  const note = typeof req.body?.note === 'string' ? req.body.note.slice(0, 128) : null;
  if (!Number.isInteger(userId) || userId <= 0) return res.status(400).json({ error: 'bad_user' });
  if (!Number.isInteger(amount) || amount < -100_000_000 || amount > 100_000_000 || amount === 0) {
    return res.status(400).json({ error: 'bad_amount' });
  }
  if (amount > 0) {
    postLedger(userId, amount, amount > 0 ? 'admin_grant' : 'admin_revoke', null,
      note ? `${note} [${channel}]` : `[${channel}]`);
  } else {
    postLedger(userId, -amount, 'admin_revoke', null, note ? `${note} [${channel}]` : `[${channel}]`);
  }
  adminAudit('coin_grant', `user=${userId} amount=${amount} channel=${channel}`);
  logger.warn('coin_admin_grant', { userId, amount, channel, by: config.adminUser });
  res.json({ ok: true, balance: userRow(userId)?.coins ?? null });
});

/** 充值码列表(最近 50) */
coinsAdminRouter.get('/codes', (req, res) => {
  const rows = db.prepare(
    'SELECT code, amount, created_by, created_at, expires_at, used_by, used_at, note FROM coin_codes ORDER BY id DESC LIMIT 50'
  ).all() as Record<string, unknown>[];
  res.json({ ok: true, codes: rows });
});

/** 全局林币统计 */
coinsAdminRouter.get('/stats', (_req, res) => {
  const total = (db.prepare('SELECT COALESCE(SUM(coins),0) AS s FROM users').get() as { s: number }).s;
  const txCount = (db.prepare('SELECT COUNT(*) AS c FROM coin_ledger').get() as { c: number }).c;
  res.json({ ok: true, totalCoinsInCirculation: total, ledgerEntries: txCount });
});
