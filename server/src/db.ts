import Database from 'better-sqlite3';
import path from 'node:path';
import fs from 'node:fs';
import { config } from './config.js';

const dbDir = path.join(config.dataRoot, 'db');
fs.mkdirSync(dbDir, { recursive: true, mode: 0o700 });

export const db = new Database(path.join(dbDir, 'chat.db'));
db.pragma('journal_mode = WAL');
db.pragma('foreign_keys = ON');
db.pragma('synchronous = NORMAL');
db.pragma('busy_timeout = 5000');

db.exec(`
CREATE TABLE IF NOT EXISTS users (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  phone_hash    TEXT UNIQUE,
  email_hash    TEXT UNIQUE,
  phone_masked  TEXT,
  email_masked  TEXT,
  handle        TEXT,
  nickname      TEXT,
  rn_status     TEXT,
  rn_name_mask  TEXT,
  rn_idcard_mask TEXT,
  rn_hash       TEXT,
  rn_verified_at INTEGER,
  created_at    INTEGER NOT NULL,
  banned        INTEGER NOT NULL DEFAULT 0,
  ban_reason    TEXT,
  last_login_at INTEGER
);
CREATE TABLE IF NOT EXISTS user_keys (
  user_id    INTEGER NOT NULL REFERENCES users(id),
  device_id  TEXT NOT NULL,
  ed25519_pub TEXT NOT NULL,
  ecdh_pub   TEXT NOT NULL,
  export_pkg TEXT,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (user_id, device_id)
);
CREATE TABLE IF NOT EXISTS rooms (
  id         TEXT PRIMARY KEY,
  type       TEXT NOT NULL CHECK (type IN ('dm','group')),
  name_enc   TEXT,
  created_by INTEGER,
  created_at INTEGER NOT NULL,
  archived   INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS room_members (
  room_id      TEXT NOT NULL REFERENCES rooms(id),
  user_id      INTEGER NOT NULL REFERENCES users(id),
  joined_at    INTEGER NOT NULL,
  last_read_seq INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (room_id, user_id)
);
CREATE TABLE IF NOT EXISTS room_keys (
  room_id       TEXT NOT NULL REFERENCES rooms(id),
  member_user_id INTEGER NOT NULL,
  device_id     TEXT NOT NULL,
  wrapped_key   TEXT NOT NULL,
  PRIMARY KEY (room_id, member_user_id, device_id)
);
CREATE TABLE IF NOT EXISTS temp_rooms (
  id            TEXT PRIMARY KEY,
  created_at    INTEGER NOT NULL,
  expires_at    INTEGER NOT NULL,
  last_activity INTEGER NOT NULL,
  msg_count     INTEGER NOT NULL DEFAULT 0,
  status        TEXT NOT NULL DEFAULT 'active',
  kind          TEXT NOT NULL DEFAULT 'temp'
);
CREATE TABLE IF NOT EXISTS invite_rooms (
  id          TEXT PRIMARY KEY,
  room_id     TEXT NOT NULL REFERENCES temp_rooms(id),
  code_hash   TEXT NOT NULL,
  created_at  INTEGER NOT NULL,
  expires_at  INTEGER NOT NULL,
  attempts    INTEGER NOT NULL DEFAULT 0,
  used        INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_invite_room ON invite_rooms(room_id);
CREATE TABLE IF NOT EXISTS messages (
  id             TEXT PRIMARY KEY,
  room_id        TEXT NOT NULL,
  kind           TEXT NOT NULL DEFAULT 'msg',
  seq            INTEGER NOT NULL,
  sender_user_id INTEGER,
  sender_anon    TEXT,
  cipher_path    TEXT NOT NULL,
  iv             TEXT NOT NULL,
  aad            TEXT NOT NULL,
  meta_enc       TEXT,
  ts             INTEGER NOT NULL,
  read_by        TEXT NOT NULL DEFAULT '[]',
  UNIQUE (room_id, seq)
);
CREATE INDEX IF NOT EXISTS idx_messages_room_seq ON messages(room_id, seq);
CREATE TABLE IF NOT EXISTS otp_codes (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  target_hash TEXT NOT NULL,
  type       TEXT NOT NULL,
  code_hash  TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  attempts   INTEGER NOT NULL DEFAULT 0,
  used       INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_otp_target ON otp_codes(target_hash, type, created_at);
CREATE TABLE IF NOT EXISTS sessions (
  id         TEXT PRIMARY KEY,
  user_id    INTEGER NOT NULL,
  token_hash TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  device     TEXT
);
CREATE TABLE IF NOT EXISTS admin_audit (
  id     INTEGER PRIMARY KEY AUTOINCREMENT,
  ts     INTEGER NOT NULL,
  actor  TEXT NOT NULL,
  action TEXT NOT NULL,
  detail TEXT
);
CREATE TABLE IF NOT EXISTS friendships (
  user_id    INTEGER NOT NULL REFERENCES users(id),
  friend_id  INTEGER NOT NULL REFERENCES users(id),
  created_at INTEGER NOT NULL,
  PRIMARY KEY (user_id, friend_id)
);
CREATE INDEX IF NOT EXISTS idx_friendships_user ON friendships(user_id);
CREATE TABLE IF NOT EXISTS user_starred_messages (
  user_id    INTEGER NOT NULL REFERENCES users(id),
  room_id    TEXT NOT NULL,
  msg_id     TEXT NOT NULL,
  seq        INTEGER NOT NULL,
  ts         INTEGER NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (user_id, msg_id)
);
CREATE INDEX IF NOT EXISTS idx_starred_user ON user_starred_messages(user_id, created_at DESC);
CREATE TABLE IF NOT EXISTS attachments (
  att_id      TEXT PRIMARY KEY,
  room_id     TEXT NOT NULL,
  cipher_path TEXT NOT NULL,
  declared_mime TEXT,
  size        INTEGER NOT NULL,
  uploaded_by INTEGER NOT NULL,
  ts          INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_attachments_room ON attachments(room_id, ts);
`);

/** 服务器重启后校验数据目录可写(快速自检) */
export function healthCheckDb(): boolean {
  try {
    db.prepare('SELECT 1').get();
    return true;
  } catch {
    return false;
  }
}

/**
 * 轻量迁移:为旧库补齐新增列。
 * CREATE TABLE IF NOT EXISTS 不会修改已存在的表,所以这里显式 ALTER。
 */
function migrate(): void {
  const cols = db.prepare('PRAGMA table_info(temp_rooms)').all() as { name: string }[];
  if (!cols.some((c) => c.name === 'kind')) {
    db.exec("ALTER TABLE temp_rooms ADD COLUMN kind TEXT NOT NULL DEFAULT 'temp'");
    console.log('[db] migrated: temp_rooms.kind');
  }
  if (!cols.some((c) => c.name === 'guest_count')) {
    db.exec('ALTER TABLE temp_rooms ADD COLUMN guest_count INTEGER NOT NULL DEFAULT 0');
    console.log('[db] migrated: temp_rooms.guest_count');
  }
  // 用户昵称(可改)与规范账号 ID(handle,注册时自动生成、不可改)分离
  const userCols = db.prepare('PRAGMA table_info(users)').all() as { name: string }[];
  if (!userCols.some((c) => c.name === 'nickname')) {
    db.exec('ALTER TABLE users ADD COLUMN nickname TEXT');
    console.log('[db] migrated: users.nickname');
  }
  // 头像(用户自主上传):只存文件 + mime + 更新时间,DB 不存字节
  for (const def of [
    'avatar_mime TEXT',
    'avatar_updated_at INTEGER',
  ]) {
    const col = def.split(' ')[0];
    if (!userCols.some((c) => c.name === col)) {
      db.exec(`ALTER TABLE users ADD COLUMN ${def}`);
      console.log(`[db] migrated: users.${col}`);
    }
  }
  // 实名认证:只存状态 + 掩码 + 不可逆指纹,绝不存明文身份证号
  for (const def of [
    'rn_status TEXT',
    'rn_name_mask TEXT',
    'rn_idcard_mask TEXT',
    'rn_hash TEXT',
    'rn_verified_at INTEGER',
  ]) {
    const col = def.split(' ')[0];
    if (!userCols.some((c) => c.name === col)) {
      db.exec(`ALTER TABLE users ADD COLUMN ${def}`);
      console.log(`[db] migrated: users.${col}`);
    }
  }
  // 一人一证:同一身份证只能绑定一个账号 —— 仅对已认证(rn_hash 非空)加【部分唯一索引】。
  // ⚠️ 若历史库已有重复指纹,建索引会失败:这里兜住并告警,绝不让服务起不来。
  try {
    db.exec(`CREATE UNIQUE INDEX IF NOT EXISTS idx_users_rn_hash_uniq
             ON users(rn_hash) WHERE rn_hash IS NOT NULL`);
    console.log('[db] ensured: users.rn_hash 部分唯一索引(一人一证)');
  } catch (e) {
    console.error('[db] ⚠️ rn_hash 唯一索引创建失败(疑似已有重复实名指纹):', (e as Error).message);
  }
  // 云端 E2EE 备份文件表
  db.exec(`
CREATE TABLE IF NOT EXISTS backup_files (
  user_id     INTEGER NOT NULL REFERENCES users(id),
  name        TEXT NOT NULL,
  category    TEXT NOT NULL DEFAULT 'other',
  sha256      TEXT NOT NULL,
  total_size  INTEGER NOT NULL,
  chunk_count INTEGER NOT NULL,
  chunk_size  INTEGER NOT NULL,
  state       TEXT NOT NULL DEFAULT 'uploading' CHECK (state IN ('uploading','complete')),
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL,
  PRIMARY KEY (user_id, name)
);
CREATE INDEX IF NOT EXISTS idx_backup_user ON backup_files(user_id);`);
  console.log('[db] ensured: backup_files');
  // 林币(虚拟货币):余额 + 全量流水(审计) + 充值码
  db.exec(`
CREATE TABLE IF NOT EXISTS coin_ledger (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id    INTEGER NOT NULL REFERENCES users(id),
  amount     INTEGER NOT NULL,
  balance    INTEGER NOT NULL,
  kind       TEXT NOT NULL,
  counter_id INTEGER,
  note       TEXT,
  ts         INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_coin_ledger_user ON coin_ledger(user_id, ts DESC);
CREATE TABLE IF NOT EXISTS coin_codes (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  code        TEXT NOT NULL UNIQUE,
  amount      INTEGER NOT NULL,
  created_by  TEXT NOT NULL,
  created_at  INTEGER NOT NULL,
  expires_at  INTEGER NOT NULL,
  used_by     INTEGER,
  used_at     INTEGER,
  note        TEXT
);
CREATE INDEX IF NOT EXISTS idx_coin_codes_used ON coin_codes(used_by);
-- 林币 v2:转账挂起态 + 群红包(对齐 SPEC-coins-v2.md)
CREATE TABLE IF NOT EXISTS coin_transfers (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  from_user   INTEGER NOT NULL,
  to_user     INTEGER NOT NULL,
  amount      INTEGER NOT NULL,
  note        TEXT,
  status      TEXT NOT NULL DEFAULT 'pending',
  expires_at  INTEGER NOT NULL,
  claimed_at  INTEGER,
  created_at  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_coin_transfers_to ON coin_transfers(to_user, status);
CREATE INDEX IF NOT EXISTS idx_coin_transfers_status ON coin_transfers(status, expires_at);
CREATE TABLE IF NOT EXISTS coin_redpack (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  room_id      TEXT NOT NULL,
  sender_id    INTEGER NOT NULL,
  total_amount INTEGER NOT NULL,
  total_count  INTEGER NOT NULL,
  remain_amount INTEGER NOT NULL,
  remain_count INTEGER NOT NULL,
  status       TEXT NOT NULL DEFAULT 'active',
  is_random    INTEGER NOT NULL DEFAULT 1,
  note         TEXT,
  expires_at   INTEGER NOT NULL,
  created_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_coin_redpack_room ON coin_redpack(room_id, status);
CREATE TABLE IF NOT EXISTS coin_redpack_claims (
  id        INTEGER PRIMARY KEY AUTOINCREMENT,
  rp_id     INTEGER NOT NULL,
  user_id   INTEGER NOT NULL,
  amount    INTEGER NOT NULL,
  ts        INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_rpack_claim_uq ON coin_redpack_claims(rp_id, user_id);`);
  for (const def of [
    'coins INTEGER NOT NULL DEFAULT 0',
    'coins_updated_at INTEGER',
  ]) {
    const col = def.split(' ')[0];
    if (!userCols.some((c) => c.name === col)) {
      db.exec(`ALTER TABLE users ADD COLUMN ${def}`);
      console.log(`[db] migrated: users.${col}`);
    }
  }
  console.log('[db] ensured: coin_ledger / coin_codes / users.coins');
  // 附件归属独立化(2026-12-19): 旧版上传接口会往 messages 插 kind='attachment' 占位行抢 seq,
  // 造成 409 seq_conflict。attachments 表已由上面的主 exec 建好;这里一次性迁移:
  //   1) 把旧占位行解析出的 {attId, room, cipher_path, mime, size} 回填进 attachments 表
  //   2) 删掉占位行本身(iv/aad 为空的死数据, 客户端无法解密)
  // 幂等: 占位行全删完 + 旧 attId 全部回填后, 二次启动两条语句均为 no-op。
  const legacyAttRows = db.prepare(
    `SELECT m.id, m.meta_enc, m.room_id, m.cipher_path, m.ts FROM messages m
     WHERE m.kind='attachment' AND m.iv='' AND m.aad=''`
  ).all() as { id: string; meta_enc: string | null; room_id: string; cipher_path: string; ts: number }[];
  const attIns = db.prepare(
    `INSERT OR IGNORE INTO attachments (att_id, room_id, cipher_path, declared_mime, size, uploaded_by, ts)
     VALUES (?,?,?,?,?,?,?)`
  );
  const attDel = db.prepare(`DELETE FROM messages WHERE id=?`);
  let migrated = 0;
  for (const r of legacyAttRows) {
    let attId = '';
    let mime: string | null = null;
    let size = 0;
    try {
      const m = JSON.parse(r.meta_enc || '{}');
      attId = String(m.attId || '');
      mime = typeof m.declaredMime === 'string' ? m.declaredMime : null;
      size = Number(m.size || 0);
    } catch { /* 脏 meta: attId 从 cipher_path 文件名兜底恢复 */ }
    // cipher_path 形如 attachments/2026/12/19/a_xxx.enc, 文件名即 attId
    if (!/^a_[A-Za-z0-9_-]+$/.test(attId)) {
      const base = r.cipher_path.split('/').pop() || '';
      attId = base.endsWith('.enc') ? base.slice(0, -4) : base;
      if (!/^a_[A-Za-z0-9_-]+$/.test(attId)) attId = '';
    }
    // 旧占位行没存上传者, 退回房间创建者兜底
    const by = (db.prepare('SELECT created_by FROM rooms WHERE id=?').get(r.room_id) as { created_by: number | null } | undefined)?.created_by ?? 0;
    if (attId) attIns.run(attId, r.room_id, r.cipher_path, mime, size, by, r.ts);
    attDel.run(r.id);
    migrated++;
  }
  if (migrated > 0) console.log(`[db] migrated: ${migrated} legacy attachment placeholders → attachments table`);
  else console.log('[db] ensured: attachments(legacy backfill)');

  // --- 2026-12-26 功能扩展迁移: 撤回 / 表情回应 / 群公告 / @提及 / 消息级 TTL / 拉黑 / 举报 ---
  const msgCols = db.prepare('PRAGMA table_info(messages)').all() as { name: string }[];
  for (const def of ['recalled INTEGER NOT NULL DEFAULT 0', 'recalled_at INTEGER', 'expires_at INTEGER']) {
    const col = def.split(' ')[0];
    if (!msgCols.some((c) => c.name === col)) {
      db.exec(`ALTER TABLE messages ADD COLUMN ${def}`);
      console.log(`[db] migrated: messages.${col}`);
    }
  }
  const roomCols = db.prepare('PRAGMA table_info(rooms)').all() as { name: string }[];
  for (const def of ['announcement_enc TEXT', 'announcement_at INTEGER']) {
    const col = def.split(' ')[0];
    if (!roomCols.some((c) => c.name === col)) {
      db.exec(`ALTER TABLE rooms ADD COLUMN ${def}`);
      console.log(`[db] migrated: rooms.${col}`);
    }
  }
  // 表情回应: 一人一条消息一个 emoji(换 emoji 即覆盖); 仅存 msg_id → emoji, 不碰密文
  db.exec(`CREATE TABLE IF NOT EXISTS message_reactions (
    msg_id TEXT NOT NULL,
    user_id INTEGER NOT NULL,
    emoji TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (msg_id, user_id)
  )`);
  db.exec(`CREATE INDEX IF NOT EXISTS idx_reactions_msg ON message_reactions(msg_id)`);
  // @提及: 服务端只存"谁被提到"(用户 ID), 文本仍端到端加密
  db.exec(`CREATE TABLE IF NOT EXISTS message_mentions (
    msg_id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    user_id INTEGER NOT NULL,
    ts INTEGER NOT NULL,
    PRIMARY KEY (msg_id, user_id)
  )`);
  db.exec(`CREATE INDEX IF NOT EXISTS idx_mentions_user ON message_mentions(user_id, ts)`);
  // 拉黑: blocker 拉黑 blocked 后, 对方不能再给 blocker 发私聊消息
  db.exec(`CREATE TABLE IF NOT EXISTS user_blocks (
    blocker_id INTEGER NOT NULL,
    blocked_id INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (blocker_id, blocked_id)
  )`);
  // 举报: 管理员台查看
  db.exec(`CREATE TABLE IF NOT EXISTS user_reports (
    id TEXT PRIMARY KEY,
    reporter_id INTEGER NOT NULL,
    target_type TEXT NOT NULL,
    target_id TEXT NOT NULL,
    reason TEXT,
    created_at INTEGER NOT NULL,
    status TEXT NOT NULL DEFAULT 'open'
  )`);
  console.log('[db] ensured: message_reactions / message_mentions / user_blocks / user_reports');
}
migrate();
