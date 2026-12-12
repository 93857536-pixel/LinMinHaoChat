/**
 * Android 端新增端点封装(共享契约层 —— 主会话维护,业务代理只读不写)。
 *
 * 为什么单独一个文件:web/src/api.ts 是只读锚点,移动端新功能所需的端点在此追加,
 * 不污染既有 Web 端。所有字段名与 server/src/routes/*.ts 的响应**逐字对齐**。
 *
 * ⚠️ 好友模型是「即时互加」(server/src/routes/friends.ts 注释明确:无申请/同意两步),
 *    不要设计「待同意」流程。
 */
import { ApiError, refreshAuthToken } from '../api';

const BASE = (globalThis as unknown as { __LMH_API_BASE__?: string }).__LMH_API_BASE__ || '/api';

export { ApiError };

async function req<T>(
  path: string,
  opts: { method?: string; body?: unknown; token?: string; raw?: boolean } = {}
): Promise<T> {
  const doFetch = (tok: string | undefined) => {
    const h: Record<string, string> = {};
    if (opts.body !== undefined) h['Content-Type'] = 'application/json';
    if (tok) h['Authorization'] = `Bearer ${tok}`;
    return fetch(BASE + path, {
      method: opts.method || (opts.body !== undefined ? 'POST' : 'GET'),
      headers: h,
      body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
    });
  };
  let res = await doFetch(opts.token);
  if (!res.ok) {
    // 401(JWT 过期):带 token 的业务端点 → 静默续签(sessionId)后重试一次
    if (res.status === 401 && opts.token && !path.startsWith('/auth/') && !path.startsWith('/pns/')) {
      const fresh = await refreshAuthToken();
      if (fresh && fresh !== opts.token) {
        res = await doFetch(fresh);
      }
    }
    if (!res.ok) {
      let msg = res.statusText;
      let data: Record<string, unknown> | undefined;
      try {
        const j = (await res.json()) as Record<string, unknown>;
        msg = String(j.error || msg);
        data = j;
      } catch { /* ignore */ }
      throw new ApiError(res.status, msg, data);
    }
  }
  if (opts.raw) return res as unknown as T;
  return (await res.json()) as T;
}

/* ---------------- 类型(与 server 响应逐字对齐) ---------------- */

export interface MeUser {
  id: number;
  handle: string;
  nickname: string;
  createdAt: number;
  banned: boolean;
  hasAvatar: boolean;
  avatarUpdatedAt: number | null;
  realnameStatus: 'none' | 'pending' | 'verified' | string;
  realnameVerified: boolean;
  realnameNameMasked: string | null;
  realnameVerifiedAt: number | null;
}

export interface FriendEntry {
  userId: number;
  handle: string;
  nickname: string;
  hasAvatar: boolean;
  avatarUpdatedAt: number | null;
  phoneMasked: string | null;
  emailMasked: string | null;
  addedAt: number;
  initiator: 'mine' | 'theirs';
}

export interface SearchUser {
  userId: number;
  handle: string;
  nickname: string;
  hasAvatar: boolean;
  avatarUpdatedAt: number | null;
  phoneMasked: string | null;
  emailMasked: string | null;
  isFriend: boolean;
}

export interface RealnameStatus {
  ok: true;
  enabled: boolean;
  status: string;
  verified: boolean;
  nameMasked: string | null;
  idcardMasked: string | null;
  verifiedAt: number | null;
}

export interface RoomMember {
  userId: number;
  handle: string;
  nickname: string;
  hasAvatar: boolean;
  avatarUpdatedAt: number | null;
  role?: string;
}

/** 收藏项(严格对齐 server:GET /chat/starred 返回的 starred[] 元素)
 *  ⚠️ 服务端**故意不返回密文正文**(cipherPath 是内部相对路径),只给 iv + 定位信息;
 *     要读正文必须用 roomId + seq 去该房间的历史接口取(chatApi.history)。
 */
export interface StarredItem {
  msgId: string;
  roomId: string;
  seq: number;
  ts: number;
  kind: 'msg' | 'attachment';
  metaEnc: string | null;
  iv: string;
}

/* ---------------- 端点 ---------------- */

/** 我的资料(nickname / 头像版本 / 实名状态) */
export const meApi = {
  me: (token: string) => req<{ ok: true; user: MeUser }>('/auth/me', { token }),
  setNickname: (nickname: string, token: string) =>
    req<{ ok: true; user: { id: number; handle: string; nickname: string } }>('/auth/nickname', {
      body: { nickname },
      token,
    }),
};

/** 头像:上传/下载/删除。可见性=任何已登录用户(查找好友阶段就要能看到) */
export const avatarExt = {
  /** 上传原始图片字节(≤2MB;jpeg/png/webp) */
  upload: async (bytes: ArrayBuffer, mime: string, token: string): Promise<{ ok: true; hasAvatar: boolean; avatarUpdatedAt: number; size: number }> => {
    const res = await fetch(`${BASE}/avatars`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': mime },
      body: bytes,
    });
    if (!res.ok) throw new ApiError(res.status, 'avatar_upload_failed');
    return res.json();
  },
  download: async (userId: number | 'me', token: string): Promise<ArrayBuffer> => {
    const res = await fetch(`${BASE}/avatars/${userId}`, { headers: { Authorization: `Bearer ${token}` } });
    if (!res.ok) throw new ApiError(res.status, res.status === 404 ? 'no_avatar' : 'avatar_download_failed');
    return res.arrayBuffer();
  },
  remove: (token: string) => req<{ ok: true; hasAvatar: false }>('/avatars', { method: 'DELETE', token }),
};

/** 好友(即时互加,无申请/同意) */
export const friendsExt = {
  list: (token: string) => req<{ ok: true; friends: FriendEntry[] }>('/friends', { token }),
  /** query ≥2 字符;纯数字(≥4 位)按掩码手机号后缀搜,否则按 handle/nickname 模糊搜 */
  search: (query: string, token: string) =>
    req<{ ok: true; users: SearchUser[] }>(`/friends/search?query=${encodeURIComponent(query)}`, { token }),
  add: (userId: number, token: string) => req<{ ok: true }>('/friends', { body: { userId }, token }),
  remove: (userId: number, token: string) => req<{ ok: true }>(`/friends/${userId}`, { method: 'DELETE', token }),
};

/** 实名认证(一次性:已认证再提交必返 409 already_verified) */
export const realnameExt = {
  status: (token: string) => req<RealnameStatus>('/realname/status', { token }),
  verify: (name: string, idcard: string, token: string) =>
    req<RealnameStatus>('/realname/verify', { body: { name, idcard }, token }),
};

/** 群成员管理 */
export const membersExt = {
  list: (roomId: string, token: string) =>
    req<{ ok: true; members: RoomMember[] }>(`/chat/rooms/${roomId}/members`, { token }),
  remove: (roomId: string, userId: number, token: string) =>
    req<{ ok: true }>(`/chat/rooms/${roomId}/members/${userId}`, { method: 'DELETE', token }),
  add: (roomId: string, userId: number, token: string) =>
    req<{ ok: true }>(`/chat/rooms/${roomId}/add-member`, { body: { userId }, token }),
  leave: (roomId: string, token: string) =>
    req<{ ok: true }>(`/chat/rooms/${roomId}/leave`, { method: 'POST', token }),
};

/** 转发 + 收藏
 *  ⚠️ 转发契约以 server/src/routes/chat.ts 的 `/rooms/:id/forward` 为准(:id = 目标房间):
 *     服务端读取 { sourceMsgId, srcRoomId, cipher, iv, kind, meta, ts },并校验调用者同时是
 *     源/目标房间成员;目标 seq 由服务端计算(客户端加密时须用同样的 seq,故按目标房间 lastSeq+1 预估)。
 */
export const msgExt = {
  forward: (targetRoomId: string, body: { sourceMsgId: string; srcRoomId: string; cipher: string; iv: string; kind?: string; meta?: string; ts: number }, token: string) =>
    req<{ ok: true; seq: number; id: string; ts: number }>(`/chat/rooms/${targetRoomId}/forward`, { body, token }),
  star: (msgId: string, token: string) => req<{ ok: true }>(`/chat/messages/${msgId}/star`, { token }),
  unstar: (msgId: string, token: string) => req<{ ok: true }>(`/chat/messages/${msgId}/star`, { method: 'DELETE', token }),
  /** 返回字段是 `starred`(不是 items);已收藏再收藏会 409 already_starred */
  starred: (token: string) => req<{ ok: true; starred: StarredItem[] }>('/chat/starred', { token }),
};

/** 号码认证一键登录(平台无关端点,iOS 已在生产验证;Android 由 PnsAuth 原生插件出 spToken 后复用)
 *  服务端 POST /pns/phone-check:SpToken → 阿里云 GetMobile 换号 → 老号登录/新号自动注册 → 返回 JWT。
 *  响应字段与 iOS APIClient.phoneCheck 逐字对齐(含 nickname)。
 */
export const pnsExt = {
  /**
   * 一键登录换号。spToken 由原生 SDK 授权页产出(一次性,几秒内有效,勿重试/勿落日志)。
   * 400 bad_token = 长度校验失败;400 token_invalid = 运营商侧无效;502 pns_upstream_error = 上游故障。
   */
  phoneCheck: (body: {
    spToken: string;
    handle?: string;
    deviceId?: string;
    ed25519Pub?: string;
    ecdhPub?: string;
  }) =>
    req<{ ok: true; token: string; sessionId: string; user: { id: number; handle: string | null; nickname: string | null } }>('/pns/phone-check', { body }),
};

/* ---------------- 林币(虚拟货币:余额/转账/兑换/充值单) ---------------- */

export interface CoinTxn {
  amount: number;
  balance: number;
  kind: string;
  counterId: number | null;
  note: string | null;
  ts: number;
}

/** 我收到的待领取转账(GET /coins/transfers/pending) */
export interface PendingTransfer {
  id: number;
  from: number;
  fromNick: string;
  amount: number;
  note: string | null;
  status: 'pending' | string;
  expiresAt: number;
}

/** 单笔转账(GET /coins/transfers/:id) */
export interface CoinTransferView {
  id: number;
  from: number;
  fromNick: string;
  to: number;
  toNick: string;
  amount: number;
  note: string | null;
  status: 'pending' | 'claimed' | 'expired' | string;
  expiresAt: number;
  claimedAt: number | null;
  /** true = 我是发起方(不能领自己的转账) */
  mine: boolean;
}

/** 群红包(GET /coins/redpack/:id 比 send 多 isRandom/claimedCount/myShare) */
export interface RedpackView {
  id: number;
  roomId: string;
  senderId: number;
  senderNick: string;
  /** 总金额 */
  amount: number;
  /** 总份数 */
  count: number;
  remainAmount: number;
  remainCount: number;
  status: 'active' | 'finished' | 'refunded' | string;
  note: string | null;
  expiresAt: number;
  isRandom?: boolean;
  claimedCount?: number;
  /** 我抢到的金额(null = 未抢/发主) */
  myShare?: number | null;
}

export const coinsExt = {
  /** 我的余额 */
  balance: (token: string) =>
    req<{ ok: true; coins: number }>('/coins', { token }),
  /** 林币流水(最近 100 条) */
  transactions: (token: string) =>
    req<{ ok: true; transactions: CoinTxn[] }>('/coins/transactions', { token }),
  /**
   * 林币转账 v2(挂起式):扣发起方余额 → pending(24h),对方领取才入账。
   * toBalance 是**对方未变**的余额(挂起中不计入任何人可用余额)。
   */
  transfer: (toUserId: number, amount: number, note: string | undefined, token: string) =>
    req<{
      ok: true;
      transferId: number;
      status: 'pending';
      fromBalance: number;
      toBalance: number;
      expiresAt: number;
      roomId: string | null;
    }>('/coins/transfer', {
      body: { toUserId, amount, note },
      token,
    }),
  /** 我收到的待领取转账(过期由服务端懒判退回) */
  pendingTransfers: (token: string) =>
    req<{ ok: true; transfers: PendingTransfer[] }>('/coins/transfers/pending', { token }),
  /** 领取转账(仅收款方;409 expired/already_claimed) */
  claimTransfer: (id: number, token: string) =>
    req<{ ok: true; amount: number; balance: number; fromNick: string }>(
      `/coins/transfers/${id}/claim`,
      { method: 'POST', token }
    ),
  /** 单笔转账详情(卡片终态刷新;仅发起/收款方可查) */
  transferDetail: (id: number, token: string) =>
    req<{ ok: true; transfer: CoinTransferView }>(`/coins/transfers/${id}`, { token }),
  /** 发群红包(群成员;totalAmount >= totalCount) */
  sendRedpack: (
    body: { roomId: string; totalAmount: number; totalCount: number; isRandom?: boolean; note?: string },
    token: string
  ) => req<{ ok: true; rp: RedpackView }>('/coins/redpack/send', { body, token }),
  /** 抢一份(409 finished/already_claimed/expired;403 sender/not_member) */
  claimRedpack: (id: number, token: string) =>
    req<{ ok: true; amount: number; remainCount: number; isLucky?: boolean }>(
      `/coins/redpack/${id}/claim`,
      { method: 'POST', token }
    ),
  /** 红包详情(房间成员;卡片终态/剩余份数刷新) */
  redpackDetail: (id: number, token: string) =>
    req<{ ok: true; rp: RedpackView }>(`/coins/redpack/${id}`, { token }),
  /** 兑换充值码入账(管理员签发/外部对账到账后发放) */
  redeem: (code: string, token: string) =>
    req<{ ok: true; amount: number; balance: number }>('/coins/redeem', {
      body: { code },
      token,
    }),
  /** 充值下单(人工对账:生成订单号,线下付款后管理员确认到账;预留 channel 扩展官方商户 API) */
  charge: (amount: number, channel: 'wechat' | 'alipay' | 'bank' | 'manual', token: string) =>
    req<{ ok: true; order: { orderId: string; amount: number; channel: string; status: string; instruction: string } }>(
      '/coins/charge',
      { body: { amount, channel }, token }
    ),
};

/* ---------------- 聊天 coin 卡片消息(kind=coin,E2EE 同 text/attachment 通道) ---------------- */
/**
 * server chat.ts 白名单放行 kind='coin'。密文体为 JSON:
 *   转账 { c:'transfer', id, from, to, amount, note }
 *   红包 { c:'redpack', id, amount, count, note, senderId }
 * 这里单独包一层而不是改 web/src/api.ts(该文件是只读锚点),只把 kind 固定为 'coin'。
 */
export const coinMsgApi = {
  send: (
    roomId: string,
    body: { iv: string; cipher: string; seq: number; ts: number; meta?: string },
    token: string
  ) =>
    req<{ ok: true; seq: number; id: string; ts: number }>(`/chat/rooms/${roomId}/messages`, {
      body: { ...body, kind: 'coin' },
      token,
    }),
};

/* ---------------- 工具 ---------------- */

/** 头像缓存(版本号 key),避免重复下载 */
const avatarCache = new Map<string, string>();

/** 取头像的 objectURL;失败返回 null(调用方回退到首字母占位) */
export async function avatarUrl(userId: number, updatedAt: number | null, token: string): Promise<string | null> {
  const key = `${userId}:${updatedAt ?? 0}`;
  const hit = avatarCache.get(key);
  if (hit) return hit;
  try {
    const buf = await avatarExt.download(userId, token);
    const url = URL.createObjectURL(new Blob([buf]));
    avatarCache.set(key, url);
    return url;
  } catch {
    return null;
  }
}

/** 显示名 → 首字母/首字(占位头像用) */
export function initialOf(name: string): string {
  const s = (name || '?').trim();
  return s ? Array.from(s)[0] : '?';
}
