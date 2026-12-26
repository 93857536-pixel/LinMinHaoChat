import { Router } from 'express';
import crypto from 'node:crypto';
import { db } from '../db.js';
import { issueCode, verifyCode, CODE_TTL_MS } from '../otp.js';
import { isValidPhone, isValidEmail, normalizeEmail, maskPhone, maskEmail, randomToken, newId } from '../crypto-util.js';
import { rateLimit, clientIp } from '../ratelimit.js';
import { signUserJwt, authRequired } from '../middleware.js';
import { logger } from '../logger.js';
import { generateHandle, sanitizeNickname } from '../handle.js';

export const authRouter = Router();

const SESSION_TTL_MS = 30 * 24 * 3600 * 1000; // 30 天

/** deviceId 清洗: 与 keys.ts/chat.ts 一致(只留 A-Za-z0-9_-)。
 *  ⚠️ 不清洗时客户端可传 'temp:<room>:<anon>' 写进 sessions.device → ws.ts 的
 *  `startsWith('temp:')` 会把它当临时 WS 令牌, 拿到 30 天有效的「免 join」房间连接。 */
function sanitizeDeviceId(v: unknown): string {
  return String(v || 'default').replace(/[^A-Za-z0-9_-]/g, '').slice(0, 64) || 'default';
}

function hashTarget(target: string): string {
  return crypto.createHash('sha256').update(target).digest('hex');
}

/** 发送验证码:手机 or 邮箱 */
authRouter.post('/send-code', async (req, res) => {
  const { type, target } = req.body || {};
  if (type !== 'sms' && type !== 'email') return res.status(400).json({ error: 'bad_type' });
  const t = String(target || '').trim();
  if (type === 'sms' && !isValidPhone(t)) return res.status(400).json({ error: 'bad_phone' });
  if (type === 'email' && !isValidEmail(t)) return res.status(400).json({ error: 'bad_email' });
  const norm = type === 'email' ? normalizeEmail(t) : t;

  // 限流:IP 60 次/小时;目标 5 次/小时;发送间隔 60s(otp.ts 内)
  const ip = clientIp(req);
  const rIp = rateLimit(`otp:ip:${ip}`, 60, 3600_000, 3600_000);
  if (!rIp.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rIp.retryAfterSec });
  const rTarget = rateLimit(`otp:target:${hashTarget(norm)}`, 5, 3600_000, 3600_000);
  if (!rTarget.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rTarget.retryAfterSec });

  const out = await issueCode(norm, type);
  if (!out.ok) {
    if (out.error === 'rate_limited') return res.status(429).json({ error: 'rate_limited', retryAfterSec: out.retryAfterSec });
    return res.status(503).json({ error: out.error });
  }
  logger.info('otp_issued', { type, target: type === 'sms' ? maskPhone(norm) : maskEmail(norm), ip });
  // 统一响应,不泄露目标是否存在
  return res.json({ ok: true, expiresInSec: CODE_TTL_MS / 1000 });
});

/** 注册(验证码登录即注册) */
authRouter.post('/register', async (req, res) => {
  const { type, target, code, handle, deviceId, ed25519Pub, ecdhPub } = req.body || {};
  if (type !== 'sms' && type !== 'email') return res.status(400).json({ error: 'bad_type' });
  const t = String(target || '').trim();
  if (type === 'sms' && !isValidPhone(t)) return res.status(400).json({ error: 'bad_phone' });
  if (type === 'email' && !isValidEmail(t)) return res.status(400).json({ error: 'bad_email' });
  const norm = type === 'email' ? normalizeEmail(t) : t;
  const codeStr = String(code || '');
  if (!/^\d{6}$/.test(codeStr)) return res.status(400).json({ error: 'bad_code' });

  // 可选公钥(注册时一并上传;也可稍后 /api/keys)
  const pub = ed25519Pub && ecdhPub
    ? { ed25519Pub: String(ed25519Pub), ecdhPub: String(ecdhPub), deviceId: sanitizeDeviceId(deviceId) }
    : null;

  const ip = clientIp(req);
  const r = rateLimit(`auth:ip:${ip}`, 30, 10 * 60_000, 10 * 60_000);
  if (!r.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: r.retryAfterSec });

  const v = verifyCode(norm, type, codeStr);
  if (!v.ok) return res.status(401).json({ error: v.error === 'invalid_code' ? 'invalid_code' : 'too_many_attempts' });

  const th = hashTarget(`${type}:${norm}`);
  let user = db.prepare('SELECT * FROM users WHERE phone_hash=? OR email_hash=?').get(
    type === 'sms' ? th : null, type === 'email' ? th : null
  ) as { id: number; banned: number } | undefined;

  const now = Date.now();
  if (!user) {
    // 防止同一设备重复建号: 本机身份公钥若已挂在某个账号上(同一台设备之前用手机号/邮箱/一键登录注册过),
    // 不再静默新建第二个账号 —— 让用户先用原账号登录, 再到「我的 → 账号与安全」绑定本凭据。
    if (pub) {
      const other = db.prepare(
        'SELECT u.id, u.handle FROM user_keys k JOIN users u ON u.id=k.user_id WHERE k.ed25519_pub=? ORDER BY u.last_login_at DESC, u.id DESC LIMIT 1'
      ).get(pub.ed25519Pub) as { id: number; handle: string } | undefined;
      if (other) {
        logger.warn('register_blocked_dup_identity', { other: other.id, handle: other.handle, deviceId: pub.deviceId, type });
        return res.status(409).json({ error: 'device_has_account', handle: other.handle });
      }
    }
    // 规范账号 ID:注册时间 + 字母序号(如 202210216pm.A),唯一、不可改
    const handleAuto = generateHandle(now);
    // 昵称:用户填了就用(可改),否则与账号 ID 相同
    const nickname = sanitizeNickname(handle) || handleAuto;
    const info = db.prepare(
      'INSERT INTO users (phone_hash, email_hash, phone_masked, email_masked, handle, nickname, created_at) VALUES (?,?,?,?,?,?,?)'
    ).run(
      type === 'sms' ? th : null,
      type === 'email' ? th : null,
      type === 'sms' ? maskPhone(norm) : null,
      type === 'email' ? maskEmail(norm) : null,
      handleAuto,
      nickname,
      now
    );
    user = { id: Number(info.lastInsertRowid), banned: 0 };
    logger.info('user_registered', { id: user.id, type, handle: handleAuto, target: type === 'sms' ? maskPhone(norm) : maskEmail(norm) });
    // 新账号赠送初始林币(100),走流水账保证审计可追溯
    db.prepare('UPDATE users SET coins=?, coins_updated_at=? WHERE id=?').run(100, now, user.id);
    db.prepare('INSERT INTO coin_ledger (user_id, amount, balance, kind, counter_id, note, ts) VALUES (?,?,?,?,?,?,?)')
      .run(user.id, 100, 100, 'welcome', null, '新注册赠送', now);
  }
  if (user.banned) return res.status(403).json({ error: 'banned' });

  db.prepare('UPDATE users SET last_login_at=? WHERE id=?').run(now, user.id);

  // 保存密钥/设备
  if (pub) {
    db.prepare(
      `INSERT INTO user_keys (user_id, device_id, ed25519_pub, ecdh_pub, created_at) VALUES (?,?,?,?,?)
       ON CONFLICT(user_id, device_id) DO UPDATE SET ed25519_pub=excluded.ed25519_pub, ecdh_pub=excluded.ecdh_pub`
    ).run(user.id, pub.deviceId, pub.ed25519Pub, pub.ecdhPub, now);
  }

  // 会话(session id 存客户端;DB 存 token_hash)
  const sessionId = randomToken(24);
  const tokenHash = crypto.createHash('sha256').update(sessionId).digest('hex');
  db.prepare('INSERT INTO sessions (id, user_id, token_hash, created_at, expires_at, device) VALUES (?,?,?,?,?,?)')
    .run(sessionId, user.id, tokenHash, now, now + SESSION_TTL_MS, sanitizeDeviceId(deviceId));

  const jwt = await signUserJwt(user.id, pub?.deviceId || 'default');
  const u = db.prepare('SELECT handle, nickname, phone_masked, email_masked FROM users WHERE id=?').get(user.id) as { handle: string; nickname: string | null; phone_masked: string | null; email_masked: string | null } | undefined;
  res.json({ ok: true, token: jwt, sessionId, user: { id: user.id, handle: u?.handle, nickname: u?.nickname ?? u?.handle, phoneMasked: u?.phone_masked ?? null, emailMasked: u?.email_masked ?? null } });
});

/** 登录(仅验证码,无需密码) */
authRouter.post('/login', async (req, res) => {
  const { type, target, code, deviceId, ed25519Pub, ecdhPub } = req.body || {};
  if (type !== 'sms' && type !== 'email') return res.status(400).json({ error: 'bad_type' });
  const t = String(target || '').trim();
  if (type === 'sms' && !isValidPhone(t)) return res.status(400).json({ error: 'bad_phone' });
  if (type === 'email' && !isValidEmail(t)) return res.status(400).json({ error: 'bad_email' });
  const norm = type === 'email' ? normalizeEmail(t) : t;
  const codeStr = String(code || '');
  if (!/^\d{6}$/.test(codeStr)) return res.status(400).json({ error: 'bad_code' });

  const ip = clientIp(req);
  const r = rateLimit(`auth:ip:${ip}`, 30, 10 * 60_000, 10 * 60_000);
  if (!r.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: r.retryAfterSec });

  const th = hashTarget(`${type}:${norm}`);
  const user = db.prepare('SELECT * FROM users WHERE phone_hash=? OR email_hash=?').get(
    type === 'sms' ? th : null, type === 'email' ? th : null
  ) as { id: number; banned: number } | undefined;
  // 统一返回 invalid_code,不泄露账号是否存在
  if (!user) return res.status(401).json({ error: 'invalid_code' });

  const v = verifyCode(norm, type, codeStr);
  if (!v.ok) return res.status(401).json({ error: v.error === 'invalid_code' ? 'invalid_code' : 'too_many_attempts' });
  if (user.banned) return res.status(403).json({ error: 'banned' });

  db.prepare('UPDATE users SET last_login_at=? WHERE id=?').run(Date.now(), user.id);
  // 自动回填登录凭据掩码:绑定功能上线前注册的老账号 phone_masked/email_masked 为 NULL,
  // 登录即识别 —— 用本手机号登录成功的账号自动补上该手机号,UI 直接显示已登录号码,无需二次绑定
  db.prepare(`UPDATE users SET ${type === 'sms' ? 'phone_masked' : 'email_masked'}=? WHERE id=?`)
    .run(type === 'sms' ? maskPhone(norm) : maskEmail(norm), user.id);
  if (ed25519Pub && ecdhPub) {
    db.prepare(
      `INSERT INTO user_keys (user_id, device_id, ed25519_pub, ecdh_pub, created_at) VALUES (?,?,?,?,?)
       ON CONFLICT(user_id, device_id) DO UPDATE SET ed25519_pub=excluded.ed25519_pub, ecdh_pub=excluded.ecdh_pub`
    ).run(user.id, sanitizeDeviceId(deviceId), String(ed25519Pub), String(ecdhPub), Date.now());
  }

  const sessionId = randomToken(24);
  const tokenHash = crypto.createHash('sha256').update(sessionId).digest('hex');
  db.prepare('INSERT INTO sessions (id, user_id, token_hash, created_at, expires_at, device) VALUES (?,?,?,?,?,?)')
    .run(sessionId, user.id, tokenHash, Date.now(), Date.now() + SESSION_TTL_MS, sanitizeDeviceId(deviceId));

  const jwt = await signUserJwt(user.id, sanitizeDeviceId(deviceId));
  const u = db.prepare('SELECT handle, nickname, phone_masked, email_masked FROM users WHERE id=?').get(user.id) as { handle: string; nickname: string | null; phone_masked: string | null; email_masked: string | null } | undefined;
  res.json({ ok: true, token: jwt, sessionId, user: { id: user.id, handle: u?.handle, nickname: u?.nickname ?? u?.handle, phoneMasked: u?.phone_masked ?? null, emailMasked: u?.email_masked ?? null } });
});

/**
 * 静默续签(系统自动认证):客户端持登录时颁发的 sessionId(本地持久化,高熵随机),
 * JWT 过期(7 天)后无需重新输验证码即可换发新 JWT。
 * - 条件:session 未过 30 天有效期 + 用户未被封禁
 * - 效果:签发新 7 天 JWT + session 滑动续期(活跃使用不断线)
 * - 凭证型端点:不要求 JWT,sessionId 本身即凭证;IP 限流防滥用
 */
authRouter.post('/refresh', async (req, res) => {
  const ip = clientIp(req);
  const rl = rateLimit(`auth:refresh:${ip}`, 30, 60_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });
  const body = req.body || {};
  const sid = String(body.sessionId || '').slice(0, 128);
  // 统一 401,不泄露 session 是否存在/是否过期
  if (sid.length < 16) return res.status(401).json({ error: 'unauthorized' });
  const s = db.prepare('SELECT user_id, device, expires_at FROM sessions WHERE id=?').get(sid) as
    | { user_id: number; device: string | null; expires_at: number }
    | undefined;
  const now = Date.now();
  if (!s || s.expires_at <= now) return res.status(401).json({ error: 'unauthorized' });
  const u = db.prepare('SELECT id, handle, nickname, banned FROM users WHERE id=?').get(s.user_id) as
    | { id: number; handle: string | null; nickname: string | null; banned: number }
    | undefined;
  if (!u) return res.status(401).json({ error: 'unauthorized' });
  if (u.banned) return res.status(403).json({ error: 'banned' });
  // 滑动续期:每次成功续签把 session 有效期推后 30 天(活跃即不断线)
  db.prepare('UPDATE sessions SET expires_at=? WHERE id=?').run(now + SESSION_TTL_MS, sid);
  // 系统自动上传公钥:客户端随续签请求附带本机公钥(私钥仍在设备本地,E2EE 不破坏),
  // 服务端幂等 upsert — 老用户/旧设备只要打开过一次 App,公钥就自动补上,无需手动操作
  if (typeof body.ed25519Pub === 'string' && typeof body.ecdhPub === 'string'
      && body.ed25519Pub.length > 0 && body.ecdhPub.length > 0
      && body.ed25519Pub.length <= 512 && body.ecdhPub.length <= 512) {
    const dev = String(body.deviceId || s.device || 'default').replace(/[^A-Za-z0-9_-]/g, '').slice(0, 64) || 'default';
    db.prepare(
      `INSERT INTO user_keys (user_id, device_id, ed25519_pub, ecdh_pub, created_at) VALUES (?,?,?,?,?)
       ON CONFLICT(user_id, device_id) DO UPDATE SET ed25519_pub=excluded.ed25519_pub, ecdh_pub=excluded.ecdh_pub`
    ).run(u.id, dev, body.ed25519Pub, body.ecdhPub, now);
  }
  const jwt = await signUserJwt(u.id, s.device || 'default');
  logger.info('session_refreshed', { id: u.id, ip });
  res.json({ ok: true, token: jwt, user: { id: u.id, handle: u.handle, nickname: u.nickname ?? u.handle } });
});

/**
 * 当前账号资料(供 App 启动时恢复用户名/账号 ID)
 * GET /api/auth/me → { ok, user: { id, handle, nickname, createdAt, phoneMasked, emailMasked } }
 */
authRouter.get('/me', authRequired, (req, res) => {
  const u = db.prepare('SELECT id, handle, nickname, created_at, banned, rn_status, rn_name_mask, rn_verified_at, avatar_mime, avatar_updated_at, phone_masked, email_masked FROM users WHERE id=?').get(req.user!.id) as
    | { id: number; handle: string | null; nickname: string | null; created_at: number; banned: number;
        rn_status: string | null; rn_name_mask: string | null; rn_verified_at: number | null;
        avatar_mime: string | null; avatar_updated_at: number | null;
        phone_masked: string | null; email_masked: string | null }
    | undefined;
  if (!u) return res.status(404).json({ error: 'not_found' });
  if (u.banned) return res.status(403).json({ error: 'banned' });
  res.json({
    ok: true,
    user: {
      id: u.id,
      handle: u.handle,
      nickname: u.nickname ?? u.handle,
      createdAt: u.created_at,
      // 头像:客户端用 avatarUpdatedAt 作缓存版本号(换头像即失效)
      hasAvatar: !!u.avatar_mime,
      avatarUpdatedAt: u.avatar_updated_at,
      // 实名认证状态(客户端据此显示徽标/入口)
      realnameStatus: u.rn_status ?? 'none',
      realnameVerified: u.rn_status === 'verified',
      realnameNameMasked: u.rn_name_mask,
      realnameVerifiedAt: u.rn_verified_at,
      // 登录凭据掩码(用于绑定界面显示)
      phoneMasked: u.phone_masked,
      emailMasked: u.email_masked,
    },
  });
});

/**
 * 修改昵称(账号名称)
 * POST /api/auth/nickname { nickname } — 账号 ID(handle)不可改,仅改显示名
 */
authRouter.post('/nickname', authRequired, (req, res) => {
  const r = rateLimit(`nickname:${req.user!.id}`, 10, 3600_000);
  if (!r.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: r.retryAfterSec });

  const nickname = sanitizeNickname((req.body || {}).nickname);
  if (nickname.length < 1) return res.status(400).json({ error: 'bad_nickname' });
  if (nickname.length > 24) return res.status(400).json({ error: 'nickname_too_long' });

  db.prepare('UPDATE users SET nickname=? WHERE id=?').run(nickname, req.user!.id);
  logger.info('nickname_updated', { id: req.user!.id, nickname });
  const u = db.prepare('SELECT handle, nickname FROM users WHERE id=?').get(req.user!.id) as { handle: string; nickname: string | null } | undefined;
  res.json({ ok: true, user: { id: req.user!.id, handle: u?.handle, nickname: u?.nickname ?? nickname } });
});

/**
 * 绑定/解绑登录凭据:允许一个账号同时绑定手机号和邮箱
 * POST /api/auth/bind { bind_type, type, target, code }
 *   bind_type: 'bind' | 'unbind'
 *   type: 'sms' | 'email' (目标凭据类型)
 *   target: 手机号或邮箱
 *   code: 验证码
 *
 * 逻辑:
 *   - 已绑定 phone 的账号 → 可绑 email(需 email 验证码)
 *   - 已绑定 email 的账号 → 可绑 phone(需 sms 验证码)
 *   - 若新凭据已被其他账号占用 → 返回 conflict
 */
authRouter.post('/bind', authRequired, async (req, res) => {
  const { bind_type, type, target, code } = req.body || {};
  if (!['bind', 'unbind'].includes(String(bind_type))) return res.status(400).json({ error: 'bad_bind_type' });
  if (type !== 'sms' && type !== 'email') return res.status(400).json({ error: 'bad_type' });
  const t = String(target || '').trim();
  if (type === 'sms' && !isValidPhone(t)) return res.status(400).json({ error: 'bad_phone' });
  if (type === 'email' && !isValidEmail(t)) return res.status(400).json({ error: 'bad_email' });
  const norm = type === 'email' ? normalizeEmail(t) : t;
  const codeStr = String(code || '');
  if (!/^\d{6}$/.test(codeStr)) return res.status(400).json({ error: 'bad_code' });

  const ip = clientIp(req);
  const r = rateLimit(`bind:${ip}`, 10, 10 * 60_000, 10 * 60_000);
  if (!r.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: r.retryAfterSec });

  const th = hashTarget(`${type}:${norm}`);
  const currentUser = db.prepare('SELECT id, phone_hash, email_hash FROM users WHERE id=?').get(req.user!.id) as { id: number; phone_hash: string | null; email_hash: string | null } | undefined;
  if (!currentUser) return res.status(404).json({ error: 'not_found' });

  // 检查目标凭据是否已被其他账号占用
  const existingUser = db.prepare('SELECT id FROM users WHERE id!=? AND (phone_hash=? OR email_hash=?)').get(
    currentUser.id,
    type === 'sms' ? th : null,
    type === 'email' ? th : null
  ) as { id: number } | undefined;

  if (bind_type === 'bind') {
    if (existingUser) return res.status(409).json({ error: 'target_already_bound' });
    // 校验验证码
    const v = verifyCode(norm, type, codeStr);
    if (!v.ok) return res.status(401).json({ error: v.error === 'invalid_code' ? 'invalid_code' : 'too_many_attempts' });
    // 更新用户记录
    const updateFields: string[] = [];
    const values: any[] = [];
    if (type === 'sms') {
      updateFields.push('phone_hash = ?', 'phone_masked = ?');
      values.push(th, maskPhone(norm));
    } else {
      updateFields.push('email_hash = ?', 'email_masked = ?');
      values.push(th, maskEmail(norm));
    }
    values.push(currentUser.id);
    db.prepare(`UPDATE users SET ${updateFields.join(', ')} WHERE id=?`).run(...values);
    logger.info('credential_bound', { user_id: currentUser.id, type, target: type === 'sms' ? maskPhone(norm) : maskEmail(norm) });
    return res.json({ ok: true });
  }

  // unbind:不允许解绑最后一个凭据
  if (type === 'sms' && !currentUser.email_hash) return res.status(400).json({ error: 'last_credential' });
  if (type === 'email' && !currentUser.phone_hash) return res.status(400).json({ error: 'last_credential' });
  // 解绑需验证目标凭据归属: 旧实现只做了 ^\d{6}$ 正则(上 304 行)但从不 verifyCode,
  // 接口文档写明「需验证码」→ 补上, 与 bind 同一校验口径
  const uv = verifyCode(norm, type, codeStr);
  if (!uv.ok) return res.status(401).json({ error: uv.error === 'invalid_code' ? 'invalid_code' : 'too_many_attempts' });
  db.prepare(`UPDATE users SET ${type === 'sms' ? 'phone_hash=NULL,phone_masked=NULL' : 'email_hash=NULL,email_masked=NULL'} WHERE id=?`).run(currentUser.id);
  logger.info('credential_unbound', { user_id: currentUser.id, type });
  return res.json({ ok: true });
});

/** 登出:作废当前 session
 *  ⚠️ 凭证型撤销:持有 sessionId 即视为持有该会话凭证(与 refresh token 撤销同理),
 *  故此端点不强制 JWT(iOS 会带 token,web 旧版不带 —— 保持兼容)。
 *  加 IP 限流,避免被用来做批量探测/销毁。
 */
authRouter.post('/logout', (req, res) => {
  const r = rateLimit(`logout:${clientIp(req)}`, 30, 60_000);
  if (!r.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: r.retryAfterSec });
  const sid = String((req.body || {}).sessionId || '').slice(0, 128);
  if (sid) db.prepare('DELETE FROM sessions WHERE id=?').run(sid);
  res.json({ ok: true });
});
