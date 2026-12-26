import { Router } from 'express';
import { db } from '../db.js';
import { store } from '../storage.js';
import { newId } from '../crypto-util.js';
import { rateLimit, clientIp } from '../ratelimit.js';
import { authRequired } from '../middleware.js';
import { config } from '../config.js';
import { logger } from '../logger.js';

/**
 * 加密附件:
 * - 客户端加密后上传原始字节(application/octet-stream),服务器只落盘密文
 * - 服务器无法验证明文类型(E2EE 特性),但按客户端声明做白名单校验 + 大小限制
 * - 下载只提供给会话成员,响应强制 attachment + nosniff,禁止内联执行
 */
export const attachmentsRouter = Router();

attachmentsRouter.use(authRequired);

/** 上传密文附件 → attId。query: roomId(必填)+ declaredMime(白名单声明,仅 UI 用) */
attachmentsRouter.post('/', (req, res) => {
  const ip = clientIp(req);
  const r = rateLimit(`att:up:${ip}`, 20, 3600_000);
  if (!r.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: r.retryAfterSec });
  // 用户维度限流: 旧实现只按 IP → 换代理/多设备即绕过, 可无界占用 10MB/次 磁盘
  const ru = rateLimit(`att:up:u${req.user!.id}`, 100, 3600_000);
  if (!ru.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: ru.retryAfterSec });

  const roomId = String(req.query.roomId || '');
  if (!roomId) return res.status(400).json({ error: 'bad_room' });
  const member = db.prepare('SELECT 1 FROM room_members WHERE room_id=? AND user_id=?').get(roomId, req.user!.id);
  if (!member) return res.status(404).json({ error: 'not_found' });

  const declaredMime = String(req.query.declaredMime || '').slice(0, 100);
  const SAFE_MIMES = new Set([
    'image/jpeg', 'image/png', 'image/gif', 'image/webp', 'image/avif',
    'audio/mpeg', 'audio/ogg', 'audio/wav', 'audio/aac', 'audio/mp4',
    'video/mp4', 'video/webm', 'video/ogg',
    'text/plain', 'text/markdown', 'application/pdf', 'application/json',
    'application/zip', 'application/x-7z-compressed',
  ]);
  if (declaredMime && !SAFE_MIMES.has(declaredMime)) {
    return res.status(400).json({ error: 'unsafe_mime' });
  }

  const len = Number(req.headers['content-length'] || 0);
  if (len > config.maxAttachmentBytes) return res.status(413).json({ error: 'too_large' });

  const chunks: Buffer[] = [];
  let size = 0;
  req.on('data', (c: Buffer) => {
    size += c.length;
    if (size > config.maxAttachmentBytes) {
      req.destroy();
      return;
    }
    chunks.push(c);
  });
  req.on('end', () => {
    if (size < 1) return res.status(400).json({ error: 'empty' });
    const attId = newId('a_');
    const rel = store.saveAttachmentCipher(attId, Buffer.concat(chunks));
    // ⚠️ 只记附件归属到独立 attachments 表; 绝不能往 messages 表插占位行抢 seq
    // (旧版此处 INSERT kind='attachment' 占位行, 会把 MAX(seq)+1 先占走,
    //  导致客户端随后正常发的附件帧 seq 差 1 → 409 seq_conflict)
    db.prepare('INSERT OR REPLACE INTO attachments (att_id, room_id, cipher_path, declared_mime, size, uploaded_by, ts) VALUES (?,?,?,?,?,?,?)')
      .run(attId, roomId, rel, declaredMime || null, size, req.user!.id, Date.now());
    logger.info('attachment_uploaded', { attId, roomId, size, by: req.user!.id });
    res.json({ ok: true, attId, size, roomId });
  });
});

/** 下载密文附件(仅成员;强制下载,防内联执行)。归属查独立 attachments 表 */
attachmentsRouter.get('/:id', (req, res) => {
  const attId = String(req.params.id);
  if (!/^a_[A-Za-z0-9_-]+$/.test(attId)) return res.status(400).json({ error: 'bad_id' });
  // 下载限流: 旧实现完全没有 → 可重复拉 10MB 文件做带宽放大
  const rl = rateLimit(`att:down:u${req.user!.id}`, 300, 60_000);
  if (!rl.ok) return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });
  const row = db.prepare(
    'SELECT a.cipher_path, a.room_id FROM attachments a WHERE a.att_id=?'
  ).get(attId) as { cipher_path: string; room_id: string } | undefined;
  if (!row) return res.status(404).json({ error: 'not_found' });
  const member = db.prepare('SELECT 1 FROM room_members WHERE room_id=? AND user_id=?').get(row.room_id, req.user!.id);
  if (!member) return res.status(403).json({ error: 'forbidden' });

  const buf = store.readCipher(row.cipher_path);
  res.setHeader('Content-Type', 'application/octet-stream');
  res.setHeader('Content-Disposition', `attachment; filename="${attId}.enc"`);
  res.setHeader('Cache-Control', 'private, no-store');
  res.send(buf);
});
