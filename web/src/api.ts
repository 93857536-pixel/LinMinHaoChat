/** REST API 客户端(统一错误处理 + 认证头) */

// 运行时基址:Web 端走同源反代('/api');移动端(WebView 壳)由 boot 注入绝对地址。
// 由主会话统一维护,业务代码不得改动此机制。
const BASE = (globalThis as unknown as { __LMH_API_BASE__?: string }).__LMH_API_BASE__ || '/api';
import { ensureIdentityKeys } from './crypto/keys';

export class ApiError extends Error {
  status: number;
  data?: Record<string, unknown>;
  constructor(status: number, message: string, data?: Record<string, unknown>) {
    super(message);
    this.status = status;
    this.data = data;
  }
}

/* ---------- 静默续签(系统自动认证) ----------
 * JWT 有效期 7 天;服务端 session 30 天(滑动续期)。
 * 请求 401 时,用本地持久化的 sessionId 换发新 JWT 并重试一次 —— 用户全程无感,
 * 30 天内(活跃使用则持续续期)无需再输验证码。
 * 成功刷新后派发 'lmh:token-refreshed' 事件,AuthProvider 据此更新 React 会话态。
 */
const SESSION_KEY = 'lmh.session';
let refreshInFlight: Promise<string | null> | null = null;

async function silentRefresh(): Promise<string | null> {
  if (refreshInFlight) return refreshInFlight;
  refreshInFlight = (async () => {
    try {
      const raw = localStorage.getItem(SESSION_KEY);
      const sid = raw ? (JSON.parse(raw) as { sessionId?: string }).sessionId : undefined;
      if (!sid) return null;
      // 系统自动上传公钥:随静默续签附带本机公钥(私钥留本地,E2EE 不破坏),
      // 服务端幂等 upsert — 老用户打开 App 公钥自动补上
      let id: { deviceId: string; ed25519Pub: string; ecdhPub: string } | null = null;
      try { id = await ensureIdentityKeys(); } catch { /* ignore */ }
      const res = await fetch(BASE + '/auth/refresh', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          sessionId: sid,
          ...(id ? { deviceId: id.deviceId, ed25519Pub: id.ed25519Pub, ecdhPub: id.ecdhPub } : {}),
        }),
      });
      if (!res.ok) return null;
      const j = await res.json();
      if (!j?.token) return null;
      try {
        const curRaw = localStorage.getItem(SESSION_KEY);
        if (curRaw) {
          const cur = JSON.parse(curRaw) as Record<string, unknown>;
          cur.token = j.token;
          localStorage.setItem(SESSION_KEY, JSON.stringify(cur));
        }
      } catch { /* ignore */ }
      window.dispatchEvent(new CustomEvent('lmh:token-refreshed', { detail: j.token }));
      return j.token as string;
    } catch {
      return null;
    } finally {
      refreshInFlight = null;
    }
  })();
  return refreshInFlight;
}

export async function refreshAuthToken(): Promise<string | null> {
  return silentRefresh();
}

async function request<T>(path: string, opts: { method?: string; body?: unknown; token?: string | null; raw?: boolean } = {}): Promise<T> {
  const doFetch = (tok: string | null | undefined) => {
    const h: Record<string, string> = {};
    if (opts.body !== undefined) h['Content-Type'] = 'application/json';
    if (tok) h['Authorization'] = `Bearer ${tok}`;
    return fetch(BASE + path, {
      method: opts.method || (opts.body !== undefined ? 'POST' : 'GET'),
      headers: h,
      body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
    });
  };
  const bodyStr = opts.body !== undefined ? JSON.stringify(opts.body) : undefined;
  const res = await doFetch(opts.token);
  if (!res.ok) {
    // 401(JWT 过期):非认证/号码认证端点,且调用方带了 token → 静默续签后重试一次
    if (res.status === 401 && opts.token && !path.startsWith('/auth/') && !path.startsWith('/pns/')) {
      const fresh = await silentRefresh();
      if (fresh && fresh !== opts.token) {
        const res2 = await fetch(BASE + path, {
          method: opts.method || (opts.body !== undefined ? 'POST' : 'GET'),
          headers: {
            ...(bodyStr !== undefined ? { 'Content-Type': 'application/json' } : {}),
            'Authorization': `Bearer ${fresh}`,
          },
          body: bodyStr,
        });
        if (res2.ok) {
          if (opts.raw) return res2 as unknown as T;
          return (await res2.json()) as T;
        }
      }
    }
    let msg = res.statusText;
    let data: Record<string, unknown> | undefined;
    try {
      const j = await res.json();
      msg = j.error || msg;
      data = j;
    } catch { /* ignore */ }
    throw new ApiError(res.status, msg, data);
  }
  if (opts.raw) return res as unknown as T;
  return (await res.json()) as T;
}

/* ---------- 认证 ---------- */
export const authApi = {
  sendCode: (type: 'sms' | 'email', target: string) =>
    request<{ ok: true; expiresInSec: number }>('/auth/send-code', { body: { type, target } }),
  register: (body: { type: 'sms' | 'email'; target: string; code: string; handle?: string; deviceId?: string; ed25519Pub?: string; ecdhPub?: string }) =>
    request<{ ok: true; token: string; sessionId: string; user: { id: number; handle?: string } }>('/auth/register', { body }),
  login: (body: { type: 'sms' | 'email'; target: string; code: string; deviceId?: string; ed25519Pub?: string; ecdhPub?: string }) =>
    request<{ ok: true; token: string; sessionId: string; user: { id: number; handle?: string } }>('/auth/login', { body }),
  logout: (sessionId: string) => request('/auth/logout', { body: { sessionId } }),
  /** 静默续签:sessionId(30 天)→ 新 JWT(7 天);401 unauthorized = session 失效需重新登录 */
  refresh: (sessionId: string) =>
    request<{ ok: true; token: string; user: { id: number; handle?: string; nickname?: string } }>('/auth/refresh', { body: { sessionId } }),
};

/* ---------- 密钥 ---------- */
export const keysApi = {
  register: (body: { ed25519Pub: string; ecdhPub: string; deviceId: string }, token: string) =>
    request('/keys/register', { body, token }),
  saveExportPackage: (pkg: string, deviceId: string, token: string) =>
    request('/keys/export-package', { body: { pkg, deviceId }, token }),
  getExportPackage: (deviceId: string, token: string) =>
    request<{ ok: true; pkg: string | null }>(`/keys/export-package?deviceId=${encodeURIComponent(deviceId)}`, { token }),
  getUserKeys: (userId: number, token: string) =>
    request<{ ok: true; devices: { device_id: string; ed25519_pub: string; ecdh_pub: string }[] }>(`/keys/public/${userId}`, { token }),
  lookup: (q: string, token: string) =>
    request<{ ok: true; user: { id: number; handle: string } }>(`/keys/lookup?q=${encodeURIComponent(q)}`, { token }),
};

/* ---------- 临时聊天 ---------- */
export const tempApi = {
  create: () => request<{ ok: true; roomId: string; expiresAt: number }>('/temp/rooms', { method: 'POST' }),
  info: (roomId: string) =>
    request<{ ok: true; roomId: string; createdAt: number; expiresAt: number; expired: boolean; status: string; messageCount: number }>(`/temp/rooms/${roomId}`),
  join: (roomId: string, anonId?: string) =>
    request<{ ok: true; anonId: string; wsToken: string; wsUrl: string }>(`/temp/rooms/${roomId}/join`, { method: 'POST', body: anonId ? { anonId } : undefined }),
  send: (roomId: string, body: { iv: string; cipher: string; anonId?: string; meta?: string; seq: number; ts: number }) =>
    request<{ ok: true; seq: number; id: string; ts: number }>(`/temp/rooms/${roomId}/messages`, { method: 'POST', body }),
  history: (roomId: string, afterSeq?: number, limit = 100) =>
    request<{ ok: true; messages: TempMsg[]; hasMore: boolean }>(`/temp/rooms/${roomId}/messages?afterSeq=${afterSeq || 0}&limit=${limit}`),
  leave: (roomId: string) => request(`/temp/rooms/${roomId}/leave`, { method: 'POST' }),
};

/* ---------- 邀请聊天 ---------- */
export const inviteApi = {
  create: () =>
    request<{ ok: true; inviteId: string; roomId: string; code: string; expiresAt: number; codeExpiresAt: number; link: string }>('/invite/create', { method: 'POST' }),
  info: (inviteId: string) =>
    request<{ ok: true; inviteId: string; roomId: string; codeExpired: boolean; roomExpired: boolean; roomStatus: string; messageCount: number; roomKind: string }>(`/invite/${inviteId}`),
  join: (inviteId: string, body: { code: string; token?: string | null; anonId?: string | null }) =>
    request<{ ok: true; roomId: string; anonId: string; displayName: string; wsToken: string; wsUrl: string }>(`/invite/${inviteId}/join`, { method: 'POST', body }),
  room: (inviteId: string) =>
    request<{ ok: true; roomId: string; createdAt: number; expiresAt: number; expired: boolean; messageCount: number }>(`/invite/${inviteId}/room`),
};

export interface TempMsg {
  id: string;
  seq: number;
  anonId: string | null;
  ts: number;
  iv: string;
  aad: string;
  meta: string | null;
  cipher: string;
}

/* ---------- 账号聊天 ---------- */
export const chatApi = {
  rooms: (token: string) =>
    request<{ ok: true; rooms: RoomMeta[] }>('/chat/rooms', { token }),
  createRoom: (body: { type: 'dm' | 'group'; memberIds: number[]; nameEnc?: string; wrappedKeys: { userId: number; deviceId: string; wrappedKey: string }[] }, token: string) =>
    request<{ ok: true; room: RoomMeta }>('/chat/rooms', { body, token }),
  room: (roomId: string, token: string) =>
    request<{ ok: true; room: RoomMeta }>(`/chat/rooms/${roomId}`, { token }),
  keys: (roomId: string, deviceId: string, token: string) =>
    request<{ ok: true; keys: string[] }>(`/chat/rooms/${roomId}/keys?deviceId=${encodeURIComponent(deviceId)}`, { token }),
  addKey: (roomId: string, body: { userId: number; deviceId: string; wrappedKey: string }, token: string) =>
    request(`/chat/rooms/${roomId}/keys`, { body, token }),
  addMember: (roomId: string, userId: number, token: string) =>
    request(`/chat/rooms/${roomId}/add-member`, { body: { userId }, token }),
  send: (roomId: string, body: { iv: string; cipher: string; kind?: 'msg' | 'attachment'; meta?: string; seq: number; ts: number }, token: string) =>
    request<{ ok: true; seq: number; id: string; ts: number }>(`/chat/rooms/${roomId}/messages`, { method: 'POST', body, token }),
  history: (roomId: string, token: string, afterSeq?: number, limit = 100) =>
    request<{ ok: true; messages: ChatMsg[]; hasMore: boolean }>(`/chat/rooms/${roomId}/messages?afterSeq=${afterSeq || 0}&limit=${limit}`, { token }),
  read: (roomId: string, lastSeq: number, token: string) =>
    request(`/chat/rooms/${roomId}/read`, { body: { lastSeq }, token }),
  online: (roomId: string, token: string) =>
    request<{ ok: true; online: number[] }>(`/chat/rooms/${roomId}/online`, { token }),
};

export interface RoomMeta {
  id: string;
  type: 'dm' | 'group';
  nameEnc: string | null;
  createdAt: number;
  memberIds: number[];
  unread: number;
  lastSeq: number;
}

export interface ChatMsg {
  id: string;
  seq: number;
  senderId: number | null;
  ts: number;
  iv: string;
  aad: string;
  kind: 'msg' | 'attachment';
  meta: string | null;
  cipher: string;
}

/* ---------- 附件 ---------- */
export const attachmentApi = {
  upload: async (roomId: string, declaredMime: string, data: ArrayBuffer, token: string): Promise<{ ok: true; attId: string; size: number }> => {
    const res = await fetch(`${BASE}/attachments?roomId=${encodeURIComponent(roomId)}&declaredMime=${encodeURIComponent(declaredMime)}`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${token}` },
      body: data,
    });
    if (!res.ok) throw new ApiError(res.status, 'upload_failed');
    return res.json();
  },
  download: async (attId: string, token: string): Promise<ArrayBuffer> => {
    const res = await fetch(`${BASE}/attachments/${attId}`, { headers: { Authorization: `Bearer ${token}` } });
    if (!res.ok) throw new ApiError(res.status, 'download_failed');
    return res.arrayBuffer();
  },
};

/* ---------- 管理员 ---------- */
export const adminApi = {
  login: (username: string, password: string) =>
    request<{ ok: true; token: string }>('/admin/login', { body: { username, password } }),
  stats: (token: string) =>
    request<{ ok: true; stats: Record<string, unknown> }>('/admin/stats', { token }),
  users: (token: string, page = 1) =>
    request<{ ok: true; users: Record<string, unknown>[]; total: number; page: number }>(`/admin/users?page=${page}`, { token }),
  banUser: (id: number, ban: boolean, token: string, reason?: string) =>
    request(`/admin/users/${id}/ban`, { body: { ban, reason }, token }),
  deleteUser: (id: number, token: string) => request(`/admin/users/${id}`, { method: 'DELETE', token }),
  tempRooms: (token: string, page = 1) =>
    request<{ ok: true; rooms: Record<string, unknown>[]; total: number; page: number }>(`/admin/temp-rooms?page=${page}`, { token }),
  banTempRoom: (id: string, ban: boolean, token: string) =>
    request(`/admin/temp-rooms/${id}/ban`, { body: { ban }, token }),
  deleteTempRoom: (id: string, token: string) => request(`/admin/temp-rooms/${id}`, { method: 'DELETE', token }),
  logs: (token: string, lines = 100) =>
    request<{ ok: true; logs: string[] }>(`/admin/logs?lines=${lines}`, { token }),
  audit: (token: string) =>
    request<{ ok: true; audit: Record<string, unknown>[] }>('/admin/audit', { token }),
  // 林币管理(充值码签发 / 人工加币 / 充值码列表 / 全局统计;挂载于 /api/admin/coins)
  coinsStats: (token: string) =>
    request<{ ok: true; totalCoinsInCirculation: number; ledgerEntries: number }>('/admin/coins/stats', { token }),
  coinsCodes: (token: string) =>
    request<{ ok: true; codes: Record<string, unknown>[] }>('/admin/coins/codes', { token }),
  coinIssueCode: (token: string, body: { amount: number; channel?: string; note?: string; ttlDays?: number }) =>
    request<{ ok: true; code: string; amount: number; ttlDays: number }>('/admin/coins/codes', { body, token }),
  coinGrant: (token: string, body: { userId: number; amount: number; channel?: string; note?: string }) =>
    request<{ ok: true; balance: number | null }>('/admin/coins/grant', { body, token }),
  health: () => request<{ ok: true; db: boolean; uptime: number; ts: number }>('/health'),
};
