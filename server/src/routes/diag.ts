import express from 'express';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { config } from '../config.js';
import { rateLimit, clientIp } from '../ratelimit.js';
import { logger } from '../logger.js';

/**
 * 诊断日志上传端点(iOS 客户端「上传日志到服务器」按钮)。
 * 挂在 /api/diag/upload —— 刻意避开 Cloudflare 边缘规则遮蔽的 /api/logs* 前缀。
 *
 * 请求体 JSON { log, meta }:
 *   - log:  纯文本日志行(PNS SDK 环形缓冲,客户端已截断)
 *   - meta: 可选设备上下文(os / device / appVersion / locale)
 *
 * 落盘 <dataRoot>/diag-logs/YYYY/MM/DD/<ts>_<rand>.log(mode 0600),
 * 首行为 JSON header(含 ip/meta),便于后续解析。
 * 按客户端 IP 限流(10 次/分钟)。
 *
 * ⚠️ 2026-10-06 修复:该路由曾只存在于服务器 dist/routes/diag.js 而 app.js 未挂载,
 * 导致按钮一直报 not_found(请求落到 app.ts 末尾的 /api catch-all)。
 * 现已补回 src 并在 app.ts 挂载 —— 不要再让 dist 与 src 脱节。
 */
const router = express.Router();

const MAX_LOG_BYTES = 96 * 1024;
const MAX_META_VALUE = 120;
/** 当日 diag-logs 目录磁盘预算(匿名上传硬上限, 防止填盘 DoS) */
const MAX_DAY_BYTES = 100 * 1024 * 1024;
/** 保留 N 天旧日志(与 logger 14 天策略一致) */
const RETENTION_DAYS = 14;
let lastCleanupAt = 0;

/** 递归求目录总字节 */
function dirBytes(dir: string): number {
  let total = 0;
  let entries: fs.Dirent[] = [];
  try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return 0; }
  for (const e of entries) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) total += dirBytes(p);
    else { try { total += fs.statSync(p).size; } catch { /* ignore */ } }
  }
  return total;
}

/** 清理 RETENTION_DAYS 之前按天归档的老日志目录(节流: 每小时最多跑一次) */
function cleanupOld(base: string): void {
  const now = Date.now();
  if (now - lastCleanupAt < 3_600_000) return;
  lastCleanupAt = now;
  let years: string[] = [];
  try { years = fs.readdirSync(base); } catch { return; }
  for (const y of years) {
    const yDir = path.join(base, y);
    let months: string[] = [];
    try { months = fs.readdirSync(yDir, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name); } catch { continue; }
    for (const m of months) {
      const mDir = path.join(yDir, m);
      let days: string[] = [];
      try { days = fs.readdirSync(mDir, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name); } catch { continue; }
      for (const d of days) {
        try {
          const dir = path.join(mDir, d);
          if (now - fs.statSync(dir).mtimeMs > RETENTION_DAYS * 86_400_000) {
            fs.rmSync(dir, { recursive: true, force: true });
            logger.info('diag_log_pruned', { dir });
          }
        } catch { /* ignore */ }
      }
    }
  }
}

/** 生成并确保 <base>/YYYY/MM/DD 存在(与 messages/attachments 归档同构) */
function dayDir(base: string): string {
  const d = new Date();
  const dir = path.join(
    base,
    String(d.getFullYear()),
    String(d.getMonth() + 1).padStart(2, '0'),
    String(d.getDate()).padStart(2, '0')
  );
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

function safeStr(v: unknown, max = MAX_META_VALUE): string | undefined {
  return typeof v === 'string' ? v.slice(0, max) : undefined;
}

router.post('/upload', (req, res) => {
  const ip = clientIp(req);
  const rl = rateLimit('diag:' + ip, 10, 60_000, 0);
  if (!rl.ok) {
    res.set('Retry-After', String(rl.retryAfterSec));
    return res.status(429).json({ error: 'rate_limited', retryAfterSec: rl.retryAfterSec });
  }
  const body: { log?: unknown; meta?: unknown } = req.body || {};
  if (typeof body.log !== 'string' || body.log.length === 0) {
    return res.status(400).json({ error: 'log_required' });
  }
  const bytes = Buffer.byteLength(body.log, 'utf8');
  if (bytes > MAX_LOG_BYTES) {
    return res.status(400).json({ error: 'log_too_large' });
  }
  const rawMeta = (body.meta && typeof body.meta === 'object') ? body.meta as Record<string, unknown> : {};
  const meta = {
    os: safeStr(rawMeta.os),
    device: safeStr(rawMeta.device),
    appVersion: safeStr(rawMeta.appVersion, 40),
    locale: safeStr(rawMeta.locale, 40),
  };
  const dir = dayDir(path.join(config.dataRoot, 'diag-logs'));
  const baseDir = path.join(config.dataRoot, 'diag-logs');
  // 当日磁盘预算 + 旧日志清理: 旧实现无总量上限也无清理任务 → 匿名 96KB/请求 可无界填盘
  cleanupOld(baseDir);
  const dayBase = dirBytes(dir);
  if (dayBase + bytes > MAX_DAY_BYTES) {
    return res.status(507).json({ error: 'day_budget_exhausted' });
  }
  const ts = new Date().toISOString().replace(/[:.]/g, '-');
  const filename = `${ts}_${crypto.randomBytes(4).toString('hex')}.log`;
  const file = path.join(dir, filename);
  const header = JSON.stringify({ receivedAt: new Date().toISOString(), ip, meta }) + '\n';
  fs.writeFileSync(file, header + body.log, { mode: 0o600 });
  logger.info('diag_log_uploaded', { file, bytes });
  return res.json({ ok: true, bytes });
});

export { router as diagRouter };
