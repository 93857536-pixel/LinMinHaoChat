import { Router } from 'express';
import crypto from 'node:crypto';
import { db } from '../db.js';
import { rateLimit, clientIp } from '../ratelimit.js';
import { authRequired, adminAuth } from '../middleware.js';
import { config } from '../config.js';
import { logger } from '../logger.js';
import { notifyUserCoins, broadcastCoinsRoom } from '../ws.js';

/**
 * 林币(LMH Coins)—— App 内专属虚拟货币:
 * - 余额(users.coins)+ 全量流水(coin_ledger,审计),所有变动走 SQLite 事务原子记账
 * - 好友互转 v2(微信式):付款后钱挂起(pending),对方点「领取」才入账;24h 未领原路退回
 *   (sweep 每分钟 + 领取/列表懒判双保险)。接口: POST /transfer, GET /transfers/pending,
 *   POST /transfers/:id/claim, GET /transfers/:id
 * - 群红包 v2: POST /redpack/send, POST /redpack/:id/claim, GET /redpack/:id
 *   72h 未领光自动退回发主;sweep 兜底
 * - 充值:POST /redeem(充值码)。充值码由管理员签发(admin/codes),对账后发放;
 *   外部收款(微信/支付宝/银行卡)走人工对账 → 管理员 grant/发码,接口层预留 channel 字段,
 *   将来接官方商户 API 时客户端零改动。
 * - 新注册用户赠送 COIN_WELCOME(默认 100)
 * 安全:转账限流 10次/分;领取 20次/分;红包发 5次/分、抢 30次/分;兑换限流 5次/分;管理员端点 adminAuth + 审计日志。
 * 设计契约: server/SPEC-coins-v2.md
 */
export const coinsRouter = Router();

const CHANNELS = ['wechat', 'alipay', 'bank', 'manual'] as const;
type Channel = (typeof CHANNELS)[number];

/** 转账挂起时长(微信为 24h) */
const TRANSFER_TTL_MS = 24 * 3_600_000;
/** 红包超时时长(微信为 72h) */
const REDPACK_TTL_MS = 72 * 3_600_000;

/**
 * 安全码本生成:只用 0-9A-F(十六进制大写)。
 * ⚠️ 不能用 randomToken(base64url 含 '-'/'_' 两种非法字符,大写后 ≈27% 概率含
 * '-' 或 '_' → 撞客户端 /^[A-Z0-9]{8,32}$/ 兑换 400 bad_code 间歇失败)。
 * 码本必须落在纯 A-Z0-9 字符集内,任何 base32/base64 变体都有同样风险。
 */
function safeCodeChars(n: number): string {
  return crypto.randomBytes(n).toString('hex').toUpperCase();
}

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

/** 用户昵称(卡片/列表展示用;无昵称回退 handle,再回退 账号N) */
function userNick(id: number): string {
  const u = db.prepare('SELECT nickname, handle FROM users WHERE id=?').get(id) as
    | { nickname: string | null; handle: string | null } | undefined;
  return u ? (u.nickname || u.handle || `账号${id}`) : `账号${id}`;
}

/** 查询某对账号间是否已有 dm 房间(转账卡片要插进聊天) */
function dmRoomFor(a: number, b: number): string | null {
  const row = db.prepare(
    `SELECT r.id FROM rooms r
     JOIN room_members x ON x.room_id=r.id AND x.user_id=?
     JOIN room_members y ON y.room_id=r.id AND y.user_id=?
     WHERE r.type='dm' AND (SELECT COUNT(*) FROM room_members WHERE room_id=r.id)=2`
  ).get(a, b) as { id: string } | undefined;
  return row?.id ?? null;
}

/** 转账懒判:已过期 pending → 事务翻 expired + 退回发主。返回新状态。 */
function expireTransferIfDue(t: { id: number; status: string; expires_at: number; amount: number; from_user: number; to_user: number }): string {
  if (t.status !== 'pending') return t.status;
  if (t.expires_at >= Date.now()) return t.status;
  const tx = db.transaction(() => {
    const r = db.prepare("UPDATE coin_transfers SET status='expired' WHERE id=? AND status='pending'")
      .run(t.id);
    if (r.changes === 0) return null; // 并发已翻态,不重复退
    const u = db.prepare('SELECT coins FROM users WHERE id=?').get(t.from_user) as { coins: number };
    const next = u.coins + t.amount;
    db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, Date.now(), t.from_user);
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(t.from_user, t.amount, next, 'transfer_refund', t.id, `转账#${t.id} 超时退回`, Date.now());
    return 'expired' as const;
  });
  const s = tx();
  if (s === 'expired') {
    logger.info('coin_transfer_expired', { id: t.id, by: t.from_user, amount: t.amount });
    notifyUserCoins(t.from_user, { type: 'coin_transfer_update', transfer: { id: t.id, status: 'expired' } });
    notifyUserCoins(t.to_user, { type: 'coin_transfer_update', transfer: { id: t.id, status: 'expired' } });
  }
  return s ?? t.status;
}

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

/** 房间成员校验(红包用) */
function isMemberOfRoom(roomId: string, userId: number): boolean {
  return !!db.prepare('SELECT 1 FROM room_members WHERE room_id=? AND user_id=?').get(roomId, userId);
}

/**
 * 林币转账 v2(微信式挂起):扣发起方余额 → pending 记录(24h),
 * 对方点「领取」才入账;未领由 sweep/懒判原路退回。
 */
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

  const now = Date.now();
  const transferId = db.transaction(() => {
    const meRow = db.prepare('SELECT coins FROM users WHERE id=?').get(me) as { coins: number };
    if (meRow.coins < amount) throw Object.assign(new Error('insufficient'), { status: 402 });
    db.prepare('UPDATE users SET coins=coins-?, coins_updated_at=? WHERE id=?').run(amount, now, me);
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(me, -amount, meRow.coins - amount, 'transfer_hold', to, note, now);
    const ins = db.prepare(
      "INSERT INTO coin_transfers (from_user, to_user, amount, note, status, expires_at, created_at) VALUES (?,?,?,?,?,?,?)"
    );
    const r = ins.run(me, to, amount, note, 'pending', now + TRANSFER_TTL_MS, now);
    return Number(r.lastInsertRowid);
  })();

  const expiresAt = now + TRANSFER_TTL_MS;
  const roomId = dmRoomFor(me, to);
  logger.info('coin_transfer_held', { by: me, to, amount, transferId, roomId });
  notifyUserCoins(to, {
    type: 'coin_transfer',
    roomId,
    transfer: { id: transferId, from: me, to, amount, note, status: 'pending', expiresAt },
  });
  if (roomId) {
    broadcastCoinsRoom(roomId, {
      type: 'coin_transfer',
      roomId,
      transfer: { id: transferId, from: me, to, amount, note, status: 'pending', expiresAt },
    });
  }
  res.json({
    ok: true,
    transferId,
    status: 'pending',
    fromBalance: userRow(me)!.coins,
    toBalance: target.coins, // 挂起期间对方余额未变
    expiresAt,
    roomId,
  });
});

/** 我收到的待领取转账(懒判:过期的当场翻 expired 并退回,列表只返回仍 pending 的) */
coinsRouter.get('/transfers/pending', (req, res) => {
  const me = req.user!.id;
  const rows = db.prepare(
    "SELECT id, from_user, amount, note, status, expires_at FROM coin_transfers WHERE to_user=? ORDER BY id DESC LIMIT 50"
  ).all(me) as {
    id: number; from_user: number; amount: number; note: string | null; status: string; expires_at: number;
  }[];
  const out: unknown[] = [];
  for (const r of rows) {
    const status = expireTransferIfDue({
      id: r.id, status: r.status, expires_at: r.expires_at,
      amount: r.amount, from_user: r.from_user, to_user: me,
    });
    if (status === 'pending') {
      out.push({
        id: r.id, from: r.from_user, fromNick: userNick(r.from_user),
        amount: r.amount, note: r.note, status,
        expiresAt: r.expires_at,
      });
    }
  }
  res.json({ ok: true, transfers: out });
});

/** 查询单笔转账(本人=发起或收款方;卡片终态刷新用) */
coinsRouter.get('/transfers/:id', (req, res) => {
  const me = req.user!.id;
  const id = Number(req.params.id);
  if (!Number.isInteger(id) || id <= 0) return res.status(400).json({ error: 'bad_id' });
  const r = db.prepare(
    'SELECT id, from_user, to_user, amount, note, status, expires_at, claimed_at, created_at FROM coin_transfers WHERE id=?'
  ).get(id) as
    | {
      id: number; from_user: number; to_user: number; amount: number; note: string | null;
      status: string; expires_at: number; claimed_at: number | null; created_at: number;
    }
    | undefined;
  if (!r) return res.status(404).json({ error: 'not_found' });
  if (r.from_user !== me && r.to_user !== me) return res.status(403).json({ error: 'forbidden' });
  const status = expireTransferIfDue({
    id: r.id, status: r.status, expires_at: r.expires_at,
    amount: r.amount, from_user: r.from_user, to_user: r.to_user,
  });
  res.json({
    ok: true,
    transfer: {
      id: r.id, from: r.from_user, fromNick: userNick(r.from_user),
      to: r.to_user, toNick: userNick(r.to_user),
      amount: r.amount, note: r.note, status,
      expiresAt: r.expires_at, claimedAt: r.claimed_at,
      mine: r.from_user === me,
    },
  });
});

/** 领取转账(仅收款方;过期/重复领 409) */
coinsRouter.post('/transfers/:id/claim', (req, res) => {
  const me = req.user!.id;
  const id = Number(req.params.id);
  if (!Number.isInteger(id) || id <= 0) return res.status(400).json({ error: 'bad_id' });
  const rl = rateLimit(`coin:claim:${me}`, 20, 60_000, 300_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });

  const now = Date.now();
  // 过期判定移出事务(与红包 claim 同一坑): 在事务内调 expireTransferIfDue 后 throw →
  // 整个事务回滚, 退款也一起撤销。
  const preT = db.prepare('SELECT id,status,expires_at,amount,from_user,to_user FROM coin_transfers WHERE id=?').get(id) as
    | { id: number; status: string; expires_at: number; amount: number; from_user: number; to_user: number } | undefined;
  if (preT && preT.status === 'pending' && preT.expires_at < now) {
    expireTransferIfDue(preT);
  }
  try {
    const result = db.transaction(() => {
      const r = db.prepare('SELECT * FROM coin_transfers WHERE id=?').get(id) as
        | {
            id: number; from_user: number; to_user: number; amount: number;
            status: string; expires_at: number; note: string | null;
          }
        | undefined;
      if (!r) throw Object.assign(new Error('not_found'), { status: 404 });
      if (r.to_user !== me) throw Object.assign(new Error('forbidden'), { status: 403 });
      if (r.status === 'pending' && r.expires_at < now) {
        // 竞态(事务外已处理过) → 只回 409, 不能再在事务内 expire(会被 throw 回滚)
        throw Object.assign(new Error('expired'), { status: 409 });
      }
      if (r.status !== 'pending') throw Object.assign(new Error('already_claimed'), { status: 409 });
      const flip = db.prepare("UPDATE coin_transfers SET status='claimed', claimed_at=? WHERE id=? AND status='pending'")
        .run(now, r.id);
      if (flip.changes === 0) throw Object.assign(new Error('already_claimed'), { status: 409 });
      const u = db.prepare('SELECT coins FROM users WHERE id=?').get(me) as { coins: number };
      const next = u.coins + r.amount;
      db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, now, me);
      db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
        .run(me, r.amount, next, 'transfer_in', r.id, r.note, now);
      const fu = db.prepare('SELECT coins FROM users WHERE id=?').get(r.from_user) as { coins: number };
      db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
        .run(r.from_user, 0, fu.coins, 'transfer_settled', r.id, `转账#${r.id} 已领取`, now);
      return { amount: r.amount, balance: next, from: r.from_user };
    })();
    logger.info('coin_transfer_claimed', { id, by: me, amount: result.amount });
    notifyUserCoins(result.from, { type: 'coin_transfer_update', transfer: { id, status: 'claimed' } });
    res.json({ ok: true, amount: result.amount, balance: result.balance, fromNick: userNick(result.from) });
  } catch (e) {
    const err = e as { status?: number; message?: string };
    if (err.status) return res.status(err.status).json({ error: err.message! });
    logger.error('coin_transfer_claim_failed', { id, by: me, message: err.message });
    return res.status(500).json({ error: 'internal_error' });
  }
});

/* ---------------- 群红包 v2 ---------------- */

function redpackView(r: {
  id: number; room_id: string; sender_id: number; total_amount: number; total_count: number;
  remain_amount: number; remain_count: number; status: string; note: string | null; expires_at: number;
}) {
  return {
    id: r.id, roomId: r.room_id, senderId: r.sender_id, senderNick: userNick(r.sender_id),
    amount: r.total_amount, count: r.total_count,
    remainAmount: r.remain_amount, remainCount: r.remain_count,
    status: r.status, note: r.note, expiresAt: r.expires_at,
  };
}

/** 发群红包(群成员;金额 >= 份数,每人至少 1 币) */
coinsRouter.post('/redpack/send', (req, res) => {
  const me = req.user!.id;
  const roomId = String(req.body?.roomId || '');
  const totalAmount = Number(req.body?.totalAmount);
  const totalCount = Number(req.body?.totalCount);
  const isRandom = req.body?.isRandom === false ? 0 : 1;
  const note = typeof req.body?.note === 'string' ? req.body.note.slice(0, 64) : null;
  if (!roomId) return res.status(400).json({ error: 'bad_room' });
  if (!isMemberOfRoom(roomId, me)) return res.status(404).json({ error: 'not_member' });
  if (!Number.isInteger(totalAmount) || totalAmount < 1 || totalAmount > 100_000_000) {
    return res.status(400).json({ error: 'bad_amount' });
  }
  if (!Number.isInteger(totalCount) || totalCount < 1 || totalCount > 100) {
    return res.status(400).json({ error: 'bad_count' });
  }
  if (totalAmount < totalCount) return res.status(400).json({ error: 'amount_less_than_count' });

  const memberCount = (db.prepare('SELECT COUNT(*) AS c FROM room_members WHERE room_id=?').get(roomId) as { c: number }).c;
  if (totalCount > memberCount - 1) return res.status(400).json({ error: 'too_many_claims' });

  const rl = rateLimit(`coin:rp:${me}`, 5, 60_000, 300_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });

  const now = Date.now();
  let rp: {
    id: number; room_id: string; sender_id: number; total_amount: number; total_count: number;
    remain_amount: number; remain_count: number; status: string; note: string | null; expires_at: number;
  };
  try {
    const rpid = db.transaction(() => {
      const u = db.prepare('SELECT coins FROM users WHERE id=?').get(me) as { coins: number };
      if (u.coins < totalAmount) throw Object.assign(new Error('insufficient'), { status: 402 });
      db.prepare('UPDATE users SET coins=coins-?, coins_updated_at=? WHERE id=?').run(totalAmount, now, me);
      db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
        .run(me, -totalAmount, u.coins - totalAmount, 'redpack_sent', null, note, now);
      const ins = db.prepare(
        'INSERT INTO coin_redpack (room_id, sender_id, total_amount, total_count, remain_amount, remain_count, is_random, note, expires_at, created_at) VALUES (?,?,?,?,?,?,?,?,?,?)'
      );
      const rr = ins.run(roomId, me, totalAmount, totalCount, totalAmount, totalCount, isRandom, note, now + REDPACK_TTL_MS, now);
      return Number(rr.lastInsertRowid);
    })();
    rp = db.prepare('SELECT * FROM coin_redpack WHERE id=?').get(rpid) as typeof rp;
  } catch (e) {
    const err = e as { status?: number; message?: string };
    if (err.status === 402) return res.status(402).json({ error: 'insufficient' });
    logger.error('coin_redpack_send_failed', { by: me, roomId, message: (e as Error).message });
    return res.status(500).json({ error: 'internal_error' });
  }

  logger.info('coin_redpack_sent', { by: me, roomId, amount: totalAmount, count: totalCount, rpId: rp.id });
  broadcastCoinsRoom(roomId, { type: 'coin_redpack', rp: redpackView(rp) });
  res.json({ ok: true, rp: redpackView(rp) });
});

/** 抢红包(群成员、非发主、每人一次;随机拆分服务端权威) */
coinsRouter.post('/redpack/:id/claim', (req, res) => {
  const me = req.user!.id;
  const id = Number(req.params.id);
  if (!Number.isInteger(id) || id <= 0) return res.status(400).json({ error: 'bad_id' });
  const rl = rateLimit(`coin:rpclaim:${me}`, 30, 60_000, 300_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });

  const now = Date.now();
  // 过期判定必须放在【事务之外】: 旧实现在 db.transaction 内部调 expireRedpackIfDue(做退款)
  // 紧接着 throw → 整个事务回滚, 退款也一起被回滚掉(发主的钱卡死)。
  const preRp = db.prepare('SELECT * FROM coin_redpack WHERE id=?').get(id) as
    | { id: number; room_id: string; sender_id: number; remain_amount: number; remain_count: number;
        status: string; expires_at: number }
    | undefined;
  if (preRp && preRp.status === 'active' && preRp.remain_count > 0 && preRp.expires_at < now) {
    expireRedpackIfDue(preRp);
    return res.status(409).json({ error: 'expired' });
  }
  try {
    const r = db.transaction(() => {
      const rp = db.prepare('SELECT * FROM coin_redpack WHERE id=?').get(id) as
        | {
            id: number; room_id: string; sender_id: number; total_amount: number; total_count: number;
            remain_amount: number; remain_count: number; status: string; is_random: number; expires_at: number;
          }
        | undefined;
      if (!rp) throw Object.assign(new Error('not_found'), { status: 404 });
      if (rp.sender_id === me) throw Object.assign(new Error('sender'), { status: 403 });
      if (rp.status === 'refunded') throw Object.assign(new Error('expired'), { status: 409 });
      if (rp.status === 'finished' || rp.remain_count <= 0) throw Object.assign(new Error('finished'), { status: 409 });
      if (rp.remain_count > 0 && rp.expires_at < now) {
        // 走到这里说明是「检查后到事务开始前」刚过期的竞态: 由事务外那次 expire 处理,
        // 这里只回 409(不能再在事务内 expire, 会被 throw 回滚)
        throw Object.assign(new Error('expired'), { status: 409 });
      }
      if (!isMemberOfRoom(rp.room_id, me)) throw Object.assign(new Error('not_member'), { status: 403 });
      // 随机拆分:末份拿余额;前份在 [1, 2*remain/remainCount] 内(经典微信算法,服务端权威)
      let share: number;
      if (rp.remain_count === 1) {
        share = rp.remain_amount;
      } else if (!rp.is_random) {
        share = Math.floor(rp.remain_amount / rp.remain_count);
      } else {
        const cap = Math.max(1, Math.floor((2 * rp.remain_amount) / rp.remain_count));
        share = 1 + Math.floor(Math.random() * cap);
        // 必须给后面留够: 剩余金额 - share >= 剩余份数 - 1 (每份至少 1 币), 否则末份会出现 0 币
        const maxShare = rp.remain_amount - (rp.remain_count - 1);
        if (share > maxShare) share = Math.max(1, maxShare);
        if (share > rp.remain_amount) share = rp.remain_amount;
      }
      // ⚠️ INSERT OR IGNORE: (rp_id,user_id) 有唯一索引, 旧实现直接 INSERT + 判 changes==0,
      // 重复领取会抛 SQLITE_CONSTRAINT → 500 internal_error(前端只显示"领取失败")。
      const insClaim = db.prepare('INSERT OR IGNORE INTO coin_redpack_claims (rp_id, user_id, amount, ts) VALUES (?,?,?,?)');
      const cr = insClaim.run(rp.id, me, share, now);
      if (cr.changes === 0) throw Object.assign(new Error('already_claimed'), { status: 409 });
      db.prepare(
        "UPDATE coin_redpack SET remain_amount=remain_amount-?, remain_count=remain_count-1, status=CASE WHEN remain_count-1=0 THEN 'finished' ELSE status END WHERE id=?"
      ).run(share, rp.id);
      const u = db.prepare('SELECT coins FROM users WHERE id=?').get(me) as { coins: number };
      const next = u.coins + share;
      db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, now, me);
      db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
        .run(me, share, next, 'redpack_received', rp.id, null, now);
      const after = db.prepare('SELECT remain_count FROM coin_redpack WHERE id=?').get(rp.id) as { remain_count: number };
      return { share, remainCount: after.remain_count, roomId: rp.room_id, rpId: rp.id };
    })();

    logger.info('coin_redpack_claimed', { by: me, rp: id, share: r.share });
    broadcastCoinsRoom(r.roomId, {
      type: 'coin_redpack_claim', rpId: r.rpId, remainCount: r.remainCount, lastClaimerId: me, roomId: r.roomId,
    });
    // 私发抢到的金额(金额不广播,「手气最佳」由客户端本地算)
    notifyUserCoins(me, { type: 'coin_redpack_my_share', rpId: r.rpId, amount: r.share });
    res.json({ ok: true, amount: r.share, remainCount: r.remainCount });
  } catch (e) {
    const err = e as { status?: number; message?: string };
    if (err.status) return res.status(err.status).json({ error: err.message! });
    logger.error('coin_redpack_claim_failed', { id, by: me, message: (e as Error).message });
    return res.status(500).json({ error: 'internal_error' });
  }
});

/** 查询红包(房间成员;卡片终态刷新) */
coinsRouter.get('/redpack/:id', (req, res) => {
  const me = req.user!.id;
  const id = Number(req.params.id);
  if (!Number.isInteger(id) || id <= 0) return res.status(400).json({ error: 'bad_id' });
  const rp = db.prepare('SELECT * FROM coin_redpack WHERE id=?').get(id) as
    | {
        id: number; room_id: string; sender_id: number; total_amount: number; total_count: number;
        remain_amount: number; remain_count: number; status: string; note: string | null;
        is_random: number; expires_at: number; created_at: number;
      }
    | undefined;
  if (!rp) return res.status(404).json({ error: 'not_found' });
  if (!isMemberOfRoom(rp.room_id, me)) return res.status(403).json({ error: 'not_member' });
  if (rp.status === 'active' && rp.remain_count > 0 && rp.expires_at < Date.now()) {
    expireRedpackIfDue(rp);
  }
  const fresh = db.prepare('SELECT * FROM coin_redpack WHERE id=?').get(rp.id) as typeof rp;
  const claimed = db.prepare('SELECT COUNT(*) AS c FROM coin_redpack_claims WHERE rp_id=?').get(rp.id) as { c: number };
  const mine = db.prepare('SELECT amount FROM coin_redpack_claims WHERE rp_id=? AND user_id=?').get(rp.id, me) as
    | { amount: number }
    | undefined;
  res.json({
    ok: true,
    rp: { ...redpackView(fresh), isRandom: !!fresh.is_random, claimedCount: claimed.c, myShare: mine?.amount ?? null },
  });
});

/** 红包懒判:active 且过期 → refunded + 剩余退回发主 */
function expireRedpackIfDue(rp: {
  id: number; room_id: string; sender_id: number; remain_amount: number; remain_count: number;
  status: string; expires_at: number;
}): boolean {
  // 事务化: 改状态 + 退币 + 记账必须原子(旧实现三条语句无事务, 中途失败会"标记已退但钱没退")
  const tx = db.transaction(() => {
    const r = db.prepare("UPDATE coin_redpack SET status='refunded' WHERE id=? AND status='active'").run(rp.id);
    if (r.changes === 0) return false;
    if (rp.remain_amount > 0) {
      const u = db.prepare('SELECT coins FROM users WHERE id=?').get(rp.sender_id) as { coins: number };
      const next = u.coins + rp.remain_amount;
      db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(next, Date.now(), rp.sender_id);
      db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
        .run(rp.sender_id, rp.remain_amount, next, 'redpack_refund', rp.id, `红包#${rp.id} 超时退回`, Date.now());
    }
    return true;
  });
  const changed = tx();
  if (!changed) return false;
  logger.info('coin_redpack_expired', { id: rp.id, by: rp.sender_id, refund: rp.remain_amount });
  broadcastCoinsRoom(rp.room_id, { type: 'coin_redpack_update', rpId: rp.id, status: 'refunded', roomId: rp.room_id });
  notifyUserCoins(rp.sender_id, { type: 'coin_redpack_update', rpId: rp.id, status: 'refunded', roomId: rp.room_id });
  return true;
}

/** 兑换充值码入账 */
coinsRouter.post('/redeem', (req, res) => {
  const me = req.user!.id;
  const code = String(req.body?.code || '').trim().toUpperCase();
  if (!/^[A-Z0-9]{8,32}$/.test(code)) return res.status(400).json({ error: 'bad_code' });

  const rl = rateLimit(`coin:redeem:${me}`, 5, 60_000, 300_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });

  const tx = db.transaction(() => {
    const row = db.prepare(
      'SELECT id, amount, expires_at, used_by, created_by FROM coin_codes WHERE code=?'
    ).get(code) as
      | { id: number; amount: number; expires_at: number; used_by: number | null; created_by: string }
      | undefined;
    if (!row) throw Object.assign(new Error('code_not_found'), { status: 404 });
    // 订单号(/charge 生成, created_by='order')仅作人工对账参考, 不可由用户自行兑换 ——
    // 否则任意登录用户把订单号当充值码 redeem 即可无限印钱。只有管理员签发的码可兑换。
    if (row.created_by === 'order') {
      throw Object.assign(new Error('order_pending_admin_confirm'), { status: 409 });
    }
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

  const orderId = `LMH${Date.now().toString(36).toUpperCase()}${safeCodeChars(4)}`;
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
      // 人工对账说明:付款后订单号仅供管理员对账, 到账由管理员确认后发放;
      // 订单号本身不可兑换(防用户自助印钱)。
      instruction: '请通过所选通道完成付款。付款后请联系管理员确认到账,确认后即可使用充值码兑换。',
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
  const code = `LMH${safeCodeChars(6)}`;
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
    postLedger(userId, amount, 'admin_grant', null,
      note ? `${note} [${channel}]` : `[${channel}]`);
  } else {
    // amount<0 即撤销:postLedger 直接吃负数扣币(内部 next<0 会 402),
    // 切勿写 -amount(会把负金额取正、反向加币)。
    postLedger(userId, amount, 'admin_revoke', null, note ? `${note} [${channel}]` : `[${channel}]`);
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
