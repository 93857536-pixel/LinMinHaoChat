/**
 * 账号聊天页:会话列表 + 聊天窗(移动端优先,桌面并排)
 * - 会话密钥:打开会话时从服务器拉取 wrapped keys,用本设备私钥解包(内存缓存)
 * - 消息:AES-GCM 加密上传;WS 事件通知 + REST 拉取密文
 * - 已读:元数据回执;附件:加密后上传,下载后解密渲染
 */
import { useCallback, useEffect, useRef, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { chatApi, keysApi, attachmentApi, ApiError, type RoomMeta, type ChatMsg } from '../api';
import { useAuth } from '../auth';
import { ensureIdentityKeys, exportEncryptedPackage, importEncryptedPackage } from '../crypto/keys';
import { generateSessionKey, wrapSessionKey, unwrapSessionKey, type Bytes } from '../crypto/session';
import { encryptMessage, decryptMessage, encryptAttachment, decryptAttachment, encodeMessageBody, decodeMessageBody } from '../crypto/message';
import { connectWs, type WsMsg } from '../ws';
import { voiceSupported, startVoiceRecording, stopVoiceRecording, cancelVoiceRecording, type VoiceClip } from '../mobile/native';
import MessageActionSheet from '../features/chat/MessageActionSheet';
import ForwardDialog from '../features/chat/ForwardDialog';
import MemberManageScreen from '../features/chat/MemberManageScreen';
import CoinCard from '../features/coins/CoinCard';
import CoinSendSheet from '../features/coins/CoinSendSheet';
import { parseCoinCard, type CoinCardData } from '../features/coins/cardData';
import { msgExt, coinMsgApi, friendsExt, avatarUrl, initialOf, type FriendEntry, type SearchUser } from '../features/api-ext';
import { isMuted, toggleMuted } from '../roomFlags';
import { setOpenRoomListener } from '../features/chat/openRoom';

/** 会话列表行头像:私聊=对方好友头像(未传则首字母),群聊=群图标;独立组件隔离头像加载 */
function RoomAvatar({ room, myId, friends, token }: {
  room: RoomMeta;
  myId: number;
  friends: Map<number, FriendEntry>;
  token: string;
}) {
  const [url, setUrl] = useState<string | null>(null);
  const peerId = room.type === 'dm' ? room.memberIds.find((id) => id !== myId) : undefined;
  const friend = peerId ? friends.get(peerId) : undefined;

  useEffect(() => {
    let alive = true;
    setUrl(null);
    if (room.type !== 'dm' || !peerId || !friend?.hasAvatar) return;
    avatarUrl(peerId, friend.avatarUpdatedAt, token).then((u) => {
      if (alive) setUrl(u);
    });
    return () => {
      alive = false;
    };
  }, [room.id, room.type, peerId, friend?.hasAvatar, friend?.avatarUpdatedAt, token]);

  if (room.type === 'group') {
    return <div className="avatar">群</div>;
  }
  if (url) {
    return <img className="avatar avatar-img" src={url} alt="" />;
  }
  const label = friend?.nickname || (peerId ? `用户 #${peerId}` : '会话');
  return <div className="avatar">{initialOf(label)}</div>;
}

/** 列表时间(微信式):今天→HH:MM,昨天→"昨天",本周内→周X,更早→M/D 或 年/M/D */
function formatListTime(ts: number): string {
  const d = new Date(ts);
  const now = new Date();
  const pad = (n: number) => String(n).padStart(2, '0');
  const time = `${pad(d.getHours())}:${pad(d.getMinutes())}`;
  const startOfToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  if (ts >= startOfToday) return time;
  if (ts >= startOfToday - 86_400_000) return '昨天';
  const day = now.getDay(); // 0=日
  const weekdayStart = startOfToday - 6 * 86_400_000; // 本周一
  if (ts >= weekdayStart && day !== 0) {
    const names = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    return names[(d.getDay() + 6) % 7];
  }
  if (d.getFullYear() !== now.getFullYear()) {
    return `${d.getFullYear()}/${pad(d.getMonth() + 1)}/${pad(d.getDate())}`;
  }
  return `${d.getMonth() + 1}/${d.getDate()}`;
}

interface DecryptedMsg {
  id: string;
  seq: number;
  mine: boolean;
  senderId: number | null;
  ts: number;
  kind: 'msg' | 'attachment' | 'coin';
  text: string;
  att?: { attId: string; name: string; size: number; mime: string };
  /** kind='coin' 时的卡片载荷(转账/红包) */
  coin?: CoinCardData;
  read?: boolean;
  /** 原始密文载荷(转发时要用:解密原文 → 目标房间重加密) */
  iv?: string;
  cipher?: string;
  meta?: string;
}

export default function Chat() {
  const { session, logout, identity, refreshIdentity } = useAuth();
  const nav = useNavigate();
  const token = session?.token || '';

  const [rooms, setRooms] = useState<RoomMeta[]>([]);
  const [active, setActive] = useState<RoomMeta | null>(null);
  const [messages, setMessages] = useState<DecryptedMsg[]>([]);
  const [online, setOnline] = useState<number[]>([]);
  /** 对方正在输入(typing 帧驱动,4s 自动复位) */
  const [peerTyping, setPeerTyping] = useState(false);
  /** 免打扰会话集合(本地持久化,变更时刷新以驱动列表图标) */
  const [mutedMap, setMutedMap] = useState<Record<string, boolean>>({});
  const [input, setInput] = useState('');
  const [sending, setSending] = useState(false);
  const [showCreate, setShowCreate] = useState(false);
  const [showSettings, setShowSettings] = useState(false);
  const [peerIdInput, setPeerIdInput] = useState('');
  /* 新建私聊 = 搜索(昵称/账号 ID/手机号后 4 位,走 /friends/search)+ 好友快捷区;数字 ID 仅作高级兜底 */
  const [peerQuery, setPeerQuery] = useState('');
  const [peerResults, setPeerResults] = useState<SearchUser[]>([]);
  const [peerSearching, setPeerSearching] = useState(false);
  const [peerBusyId, setPeerBusyId] = useState<number | null>(null);
  const [quickFriends, setQuickFriends] = useState<FriendEntry[]>([]);
  const [err, setErr] = useState('');
  const [busy, setBusy] = useState(false);
  /** 林币卡片刷新计数(WS 的 coin_* 事件 / 本地领取成功后 +1,驱动卡片重新 GET 终态) */
  const [coinTick, setCoinTick] = useState(0);
  /** 林币发送面板:群红包(群聊)/ 转账(私聊) */
  const [coinSheet, setCoinSheet] = useState<'none' | 'redpack' | 'transfer'>('none');
  /** 好友映射(userId → FriendEntry):会话列表私聊行显示昵称/头像,群聊不变 */
  const [friends, setFriends] = useState<Map<number, FriendEntry>>(new Map());
  /** 会话列表预览缓存(仅本机:最后一条消息文本+时间,微信式;E2EE 服务器不存明文预览) */
  const [previewMap, setPreviewMap] = useState<Record<string, { text: string; ts: number }>>(() => {
    try { return JSON.parse(localStorage.getItem('lmh.chat.preview.v1') || '{}'); } catch { return {}; }
  });
  const savePreview = (roomId: string, text: string, ts: number) => {
    setPreviewMap((prev) => {
      const next = { ...prev, [roomId]: { text, ts } };
      try { localStorage.setItem('lmh.chat.preview.v1', JSON.stringify(next)); } catch { /* 空间满时忽略 */ }
      return next;
    });
  };

  const keyCache = useRef(new Map<string, Bytes>());
  const lastSeqRef = useRef(0);
  const myIdRef = useRef(session?.userId || 0);
  const deviceRef = useRef(identity?.deviceId || 'default');
  const closeWsRef = useRef<(() => void) | null>(null);
  const reconnectTimer = useRef<number | null>(null);
  const closedRef = useRef(false);
  /** WS 当前是否在线(断线期间靠轮询兜底补收) */
  const wsConnectedRef = useRef(false);
  const pollTimerRef = useRef<number | null>(null);
  const listRef = useRef<HTMLDivElement>(null);
  /** typing 发送节流(服务端 1.5s 防抖,客户端 2s 一次即可) */
  const lastTypingSentRef = useRef(0);
  /** typing 显示自动复位定时器 */
  const typingResetRef = useRef<number | null>(null);
  /** 当前 WS 的 send 句柄(typing 等轻量帧复用,避免每次重新订阅) */
  const wsSendRef = useRef<((data: unknown) => void) | null>(null);

  const refreshRooms = useCallback(async () => {
    try {
      const r = await chatApi.rooms(token);
      setRooms(r.rooms);
    } catch { /* ignore */ }
  }, [token]);

  useEffect(() => {
    refreshRooms();
    // 好友映射:会话列表私聊行显示昵称/头像(失败静默,回退旧样式)
    friendsExt.list(token)
      .then((r) => {
        const m = new Map<number, FriendEntry>();
        for (const f of r.friends) m.set(f.userId, f);
        setFriends(m);
      })
      .catch(() => { /* 好友加载失败不影响聊天 */ });
    return () => {
      closedRef.current = true;
      if (pollTimerRef.current !== null) window.clearInterval(pollTimerRef.current);
      if (reconnectTimer.current !== null) window.clearTimeout(reconnectTimer.current);
      closeWsRef.current?.();
    };
  }, [token, refreshRooms]);

  useEffect(() => {
    myIdRef.current = session?.userId || 0;
    deviceRef.current = identity?.deviceId || 'default';
  }, [session, identity]);

  /** 载入本地免打扰状态(页面进入时) */
  useEffect(() => {
    const map: Record<string, boolean> = {};
    for (const r of rooms) map[r.id] = isMuted(r.id);
    setMutedMap(map);
  }, [rooms]);

  /** 切换某会话免打扰(纯本地,服务端不感知) */
  const onToggleMute = useCallback((roomId: string, e: React.MouseEvent) => {
    e.stopPropagation();
    const now = toggleMuted(roomId);
    setMutedMap((prev) => ({ ...prev, [roomId]: now }));
  }, []);

  /** 输入中上报(2s 节流;服务端 1.5s 防抖兜底),随 WS 连接状态自动失效 */
  const notifyTyping = useCallback(() => {
    if (!active) return;
    const send = wsSendRef.current;
    // WS 尚未建立:不占用节流窗口(否则首个字符会被黑洞吞掉并让后续 2s 静默)
    if (!send) return;
    const now = Date.now();
    if (now - lastTypingSentRef.current < 2_000) return;
    lastTypingSentRef.current = now;
    send({ type: 'typing', roomId: active.id });
  }, [active]);

  useEffect(() => () => {
    if (typingResetRef.current !== null) window.clearTimeout(typingResetRef.current);
  }, []);

  /** 打开会话:解包密钥 + 拉历史 + 订阅 WS */
  const openRoom = useCallback(async (room: RoomMeta) => {
    setActive(room);
    setMessages([]);
    setErr('');
    closeWsRef.current?.();
    if (reconnectTimer.current !== null) window.clearTimeout(reconnectTimer.current);
    reconnectTimer.current = null;

    // 1. 解包会话密钥(内存缓存)
    let key = keyCache.current.get(room.id);
    if (!key) {
      const wrapped = await chatApi.keys(room.id, deviceRef.current, token);
      for (const w of wrapped.keys) {
        try {
          key = await unwrapSessionKey(w);
          keyCache.current.set(room.id, key);
          break;
        } catch { /* try next */ }
      }
      if (!key) {
        setErr('无法解包会话密钥:你可能不是本设备的授权成员,或需要从其他设备导入身份密钥。');
        return;
      }
    }

    // 2. 拉历史
    const hist = await chatApi.history(room.id, token, 0, 300);
    const dec: DecryptedMsg[] = [];
    for (const m of hist.messages) {
      try {
        dec.push(await decodeChatMsg(key, m, room.id, myIdRef.current));
      } catch { /* skip */ }
    }
    dec.sort((a, b) => a.seq - b.seq);
    setMessages(dec);
    lastSeqRef.current = dec.length ? dec[dec.length - 1].seq : 0;
    if (lastSeqRef.current > 0) chatApi.read(room.id, lastSeqRef.current, token).catch(() => {});
    // 会话列表预览:用最后一条消息(微信式列表预览;纯本机缓存)
    if (dec.length) {
      const last = dec[dec.length - 1];
      savePreview(room.id, previewText(last), last.ts);
    }

    // 3. WS 订阅(断线自动重连,JWT 可复用,无需重新鉴权)
    let retries = 0;
    const connect = () => {
      const handle = connectWs(token, {
        onMessage: (m: WsMsg) => {
          if (m.type === 'presence' && m.roomId === room.id) {
            setOnline(Array.isArray(m.online) ? m.online.map(Number) : []);
          }
          // 对方正在输入:收到即亮,4s 无后续帧自动复位(与 iOS 4s 超时一致)
          if (m.type === 'typing' && m.roomId === room.id && m.userId !== myIdRef.current) {
            setPeerTyping(true);
            if (typingResetRef.current !== null) window.clearTimeout(typingResetRef.current);
            typingResetRef.current = window.setTimeout(() => {
              setPeerTyping(false);
              typingResetRef.current = null;
            }, 4_000);
          }
          if (m.type === 'msg' && m.roomId === room.id && m.seq > lastSeqRef.current) {
            pullNew(room.id, key as Bytes);
          }
          if (m.type === 'read' && m.roomId === room.id && m.userId !== myIdRef.current) {
            setMessages((prev) => prev.map((p) => (p.seq <= m.lastSeq ? { ...p, read: true } : p)));
          }
          /**
           * 林币 v2 实时事件(见 server/SPEC-coins-v2.md):
           *   coin_transfer     我收到转账(待领取)
           *   coin_transfer_update  转账状态变化(claimed/expired)
           *   coin_redpack      群里有人发红包(卡片可能先于 kind=coin 消息到达)
           *   coin_redpack_claim / coin_redpack_update  剩余份数/终态
           *   coin_redpack_my_share 我抢到的金额
           * 处理:卡片刷新计数 +1(让 CoinCard 重新 GET 终态),并拉一次历史兜底补卡片。
           */
          const mt = String(m.type);
          if (mt.startsWith('coin_')) {
            const rid = (m as { roomId?: string | null }).roomId;
            setCoinTick((t) => t + 1);
            if (!rid || rid === room.id) pullNew(room.id, key as Bytes);
          }
        },
        onClose: () => {
          wsConnectedRef.current = false;
          if (closedRef.current) return;
          const delay = Math.min(1000 * 2 ** retries, 15000);
          retries += 1;
          reconnectTimer.current = window.setTimeout(connect, delay);
        },
      });
      closeWsRef.current?.();
      closeWsRef.current = handle.close;
      wsSendRef.current = handle.send;
      handle.send({ type: 'subscribe', roomId: room.id });
      wsConnectedRef.current = true;
      pullNew(room.id, key as Bytes); // 补收断线期间的消息
    };
    connect();

    // 断线兜底:WS 断开期间定时轮询补收,避免断线期间的消息丢失
    if (pollTimerRef.current !== null) window.clearInterval(pollTimerRef.current);
    pollTimerRef.current = window.setInterval(() => {
      if (!wsConnectedRef.current) pullNew(room.id, key as Bytes);
    }, 15_000);
  }, [token]);

  /** 微信式:通讯录点好友 → 本组件收到「打开会话」请求后直接进入聊天 */
  useEffect(() => {
    setOpenRoomListener((room) => {
      void refreshRooms();
      void openRoom(room);
    });
    return () => setOpenRoomListener(null);
  }, [openRoom, refreshRooms]);

  const pullNew = useCallback(async (roomId: string, key: Bytes) => {
    try {
      const hist = await chatApi.history(roomId, token, lastSeqRef.current, 200);
      const dec: DecryptedMsg[] = [];
      for (const m of hist.messages) {
        if (m.seq <= lastSeqRef.current) continue;
        try {
          const d = await decodeChatMsg(key, m, roomId, myIdRef.current);
          if (d.mine) d.read = true;
          dec.push(d);
        } catch { /* skip */ }
      }
      if (dec.length) {
        lastSeqRef.current = Math.max(lastSeqRef.current, ...dec.map((d) => d.seq));
        setMessages((prev) => {
          const seen = new Set(prev.map((p) => p.seq));
          return [...prev, ...dec.filter((d) => !seen.has(d.seq))].sort((a, b) => a.seq - b.seq);
        });
        chatApi.read(roomId, lastSeqRef.current, token).catch(() => {});
        // 列表预览更新:最近一条新消息
        const newest = dec[dec.length - 1];
        savePreview(roomId, previewText(newest), newest.ts);
      }
    } catch { /* ignore */ }
  }, [token]);

  const decodeChatMsg = async (key: Bytes, m: ChatMsg, roomId: string, myId: number): Promise<DecryptedMsg> => {
    const raw = await decryptMessage(key, { iv: m.iv, ct: m.cipher }, roomId, m.seq, m.ts);
    const body = decodeMessageBody(raw);
    // server chat.ts 白名单:msg / attachment / coin(coin 的密文体是卡片 JSON)
    const rawKind = String(m.kind || 'msg');
    const kind: DecryptedMsg['kind'] = rawKind === 'attachment' ? 'attachment' : rawKind === 'coin' ? 'coin' : 'msg';
    const base: DecryptedMsg = {
      id: m.id, seq: m.seq, mine: m.senderId === myId, senderId: m.senderId, ts: m.ts,
      kind,
      text: body.t || '',
      read: m.senderId !== myId ? true : undefined,
      iv: m.iv, cipher: m.cipher, meta: m.meta ?? undefined,
    };
    if (body.f) base.att = { attId: body.f.attId || '', name: body.f.name, size: body.f.size, mime: body.f.mime };
    if (kind === 'coin') {
      const card = parseCoinCard(body.c);
      if (card) base.coin = card;
    }
    return base;
  };

  useEffect(() => {
    listRef.current?.scrollTo({ top: listRef.current.scrollHeight });
  }, [messages, active]);

  /* ---------------- 消息操作:长按菜单 / 收藏 / 转发 / 删除 ---------------- */

  const [sheetMsg, setSheetMsg] = useState<DecryptedMsg | null>(null);
  const [forwardMsg, setForwardMsg] = useState<DecryptedMsg | null>(null);
  const [showMembers, setShowMembers] = useState(false);
  const lpTimer = useRef<number | null>(null);

  const startLongPress = (m: DecryptedMsg) => {
    if (lpTimer.current) window.clearTimeout(lpTimer.current);
    lpTimer.current = window.setTimeout(() => setSheetMsg(m), 450);
  };
  const cancelLongPress = () => {
    if (lpTimer.current) {
      window.clearTimeout(lpTimer.current);
      lpTimer.current = null;
    }
  };

  const starMsg = async (m: DecryptedMsg) => {
    try {
      await msgExt.star(m.id, token);
      alert('已收藏,可在「收藏」中查看');
    } catch (e) {
      const msg = (e as Error).message || '';
      alert(msg.includes('already_starred') ? '该消息已经收藏过了' : '收藏失败:' + msg);
    }
  };

  /** 单条删除:服务端无删除接口(E2EE 归档),按产品行为只从本机视图移除 */
  const deleteMsg = (m: DecryptedMsg) => {
    if (!window.confirm('删除这条消息?(仅从本机移除,对方仍可见)')) return;
    setMessages((prev) => prev.filter((x) => x.id !== m.id));
  };

  /* 新建私聊弹窗打开:拉取好友作快捷区(前 8 个,免搜索直接发起) */
  useEffect(() => {
    if (!showCreate) return;
    setPeerQuery('');
    setPeerResults([]);
    setErr('');
    friendsExt.list(token)
      .then((r) => setQuickFriends(r.friends.slice(0, 8)))
      .catch(() => setQuickFriends([]));
  }, [showCreate, token]);

  /* 搜索(≥2 字符,300ms 防抖;纯数字 ≥4 位 = 手机号后 4 位搜,否则昵称/账号 ID 模糊) */
  useEffect(() => {
    const q = peerQuery.trim();
    if (!showCreate || q.length < 2) {
      setPeerResults([]);
      setPeerSearching(false);
      return;
    }
    let alive = true;
    const t = window.setTimeout(() => {
      setPeerSearching(true);
      friendsExt.search(q, token)
        .then((r) => { if (alive) setPeerResults(r.users); })
        .catch(() => { if (alive) setPeerResults([]); })
        .finally(() => { if (alive) setPeerSearching(false); });
    }, 300);
    return () => { alive = false; window.clearTimeout(t); };
  }, [peerQuery, showCreate, token]);

  /** 按 userId 创建(或复用)私聊并进入 —— 搜索命中 / 好友快捷区 / 数字 ID 兜底共用 */
  const startDmWith = async (peerId: number) => {
    if (peerId === myIdRef.current) { setErr('不能和自己创建私聊'); return; }
    setBusy(true);
    setErr('');
    try {
      const me = await ensureIdentityKeys();
      // 对方公钥缺失时自动等待:对方打开一次 App 即自动同步,轮询最多 2 分钟(40×3s),
      // 期间提示"正在等待",对方一开 App 立刻成功,无需手动重试
      let peerKeys = await keysApi.getUserKeys(peerId, token);
      let waited = 0;
      while (!peerKeys.devices.length && waited < 40) {
        waited += 1;
        setErr(`正在等待对方设备同步公钥…(已等 ${waited * 3}s,对方打开一次 App 即自动同步,无需操作)`);
        await new Promise((r) => setTimeout(r, 3000));
        peerKeys = await keysApi.getUserKeys(peerId, token);
      }
      if (!peerKeys.devices.length) { setErr('等了 2 分钟仍未拿到对方公钥。请让对方打开一次本 App(会自动上传公钥),再重试'); return; }
      const key = generateSessionKey();
      const wrappedKeys: { userId: number; deviceId: string; wrappedKey: string }[] = [];
      // 包装给自己(当前设备)
      wrappedKeys.push({ userId: myIdRef.current, deviceId: me.deviceId, wrappedKey: await wrapSessionKey(key, me.ecdhPub) });
      // 包装给对方所有设备
      for (const d of peerKeys.devices) {
        wrappedKeys.push({ userId: peerId, deviceId: d.device_id, wrappedKey: await wrapSessionKey(key, d.ecdh_pub) });
      }
      const resp = await chatApi.createRoom({ type: 'dm', memberIds: [peerId], wrappedKeys }, token);
      keyCache.current.set(resp.room.id, key);
      setShowCreate(false);
      setPeerQuery('');
      setActive(resp.room);
      await refreshRooms();
      await openRoom(resp.room);
    } catch (e) {
      setErr((e as Error).message === 'not_found' ? '用户不存在' : '创建失败,请稍后重试');
    }
    setBusy(false);
  };

  /** 搜索命中/好友快捷:点一下就发起私聊(系统自动识别,无需输数字 ID) */
  const quickStart = async (u: { userId: number }) => {
    if (peerBusyId !== null) return;
    setPeerBusyId(u.userId);
    await startDmWith(u.userId);
    setPeerBusyId(null);
  };

  /** 创建私聊(高级兜底:手输数字 ID;搜索/快捷区已覆盖绝大多数场景) */
  const createDm = async () => {
    const peerId = Number(peerIdInput.trim());
    if (!Number.isInteger(peerId) || peerId <= 0) { setErr('请输入对方的用户 ID(数字)'); return; }
    if (peerId === myIdRef.current) { setErr('不能和自己创建私聊'); return; }
    await startDmWith(peerId);
  };

  const send = async () => {
    const text = input.trim();
    if (!text || !active || sending) return;
    const key = keyCache.current.get(active.id);
    if (!key) return;
    setSending(true);
    setInput('');
    try {
      for (let attempt = 0; attempt < 3; attempt++) {
        const targetSeq = lastSeqRef.current + 1;
        const ts = Date.now();
        const enc = await encryptMessage(key, encodeMessageBody(text), active.id, targetSeq, ts);
        try {
          const resp = await chatApi.send(active.id, { iv: enc.iv, cipher: enc.ct, seq: targetSeq, ts }, token);
          lastSeqRef.current = resp.seq;
          setMessages((prev) => {
            const seen = new Set(prev.map((p) => p.seq));
            const mine: DecryptedMsg = { id: resp.id, seq: resp.seq, mine: true, senderId: myIdRef.current, ts: resp.ts, kind: 'msg', text, read: true };
            return seen.has(resp.seq) ? prev : [...prev, mine].sort((a, b) => a.seq - b.seq);
          });
          savePreview(active.id, text, resp.ts);
          chatApi.read(active.id, resp.seq, token).catch(() => {});
          refreshRooms();
          break;
        } catch (e) {
          if (e instanceof ApiError && e.status === 409 && typeof e.data?.seq === 'number') {
            // seq 冲突(并发):用服务器期望序号对齐本地计数,重新加密发送
            lastSeqRef.current = (e.data.seq as number) - 1;
            continue;
          }
          throw e;
        }
      }
    } catch {
      setInput(text);
      alert('发送失败');
    }
    setSending(false);
  };

  /** 发送附件 */
  const sendAttachment = async (file: File) => {
    if (!active) return;
    const key = keyCache.current.get(active.id);
    if (!key) return;
    const SAFE = ['image/jpeg', 'image/png', 'image/gif', 'image/webp', 'image/avif', 'audio/mpeg', 'audio/ogg', 'audio/wav', 'video/mp4', 'video/webm', 'text/plain', 'application/pdf', 'application/json', 'application/zip'];
    if (!SAFE.includes(file.type)) { alert('不支持的文件类型'); return; }
    if (file.size > 10 * 1024 * 1024) { alert('文件不能超过 10MB'); return; }
    setSending(true);
    try {
      const buf = await file.arrayBuffer();
      const ts = Date.now();
      const enc = await encryptAttachment(key, buf, active.id, ts);
      const up = await attachmentApi.upload(active.id, file.type, enc, token);
      // 附件消息:cipher 加密元数据,meta 明文(仅 UI 提示)
      const body = JSON.stringify({ f: { attId: up.attId, name: file.name, size: file.size, mime: file.type } });
      const meta = JSON.stringify({ attId: up.attId, mime: file.type, size: file.size });
      for (let attempt = 0; attempt < 3; attempt++) {
        const targetSeq = lastSeqRef.current + 1;
        const encMeta = await encryptMessage(key, body, active.id, targetSeq, ts);
        try {
          const resp = await chatApi.send(active.id, { iv: encMeta.iv, cipher: encMeta.ct, kind: 'attachment', meta, seq: targetSeq, ts }, token);
          lastSeqRef.current = resp.seq;
          const mine: DecryptedMsg = { id: resp.id, seq: resp.seq, mine: true, senderId: myIdRef.current, ts: resp.ts, kind: 'attachment', text: file.name, att: { attId: up.attId, name: file.name, size: file.size, mime: file.type }, read: true };
          setMessages((prev) => [...prev, mine].sort((a, b) => a.seq - b.seq));
          break;
        } catch (e) {
          if (e instanceof ApiError && e.status === 409 && typeof e.data?.seq === 'number') {
            // seq 冲突(并发):用服务器期望序号对齐本地计数,重新加密发送
            lastSeqRef.current = (e.data.seq as number) - 1;
            continue;
          }
          throw e;
        }
      }
    } catch (e) {
      alert('附件发送失败:' + (e as Error).message);
    }
    setSending(false);
  };

  /**
   * 发送林币卡片消息(kind=coin,E2EE 同通道):密文体为卡片 JSON
   *   转账 {c:'transfer',id,from,to,amount,note,status}
   *   红包 {c:'redpack',id,amount,count,note,senderId}
   * seq 冲突重试策略与文本/附件一致(409 用服务端期望序号对齐后重加密)。
   */
  const sendCoinCard = async (card: CoinCardData) => {
    if (!active) return;
    const key = keyCache.current.get(active.id);
    if (!key) { alert('会话密钥未就绪,请重新打开会话'); return; }
    const body = JSON.stringify(card);
    const ts = Date.now();
    setSending(true);
    try {
      for (let attempt = 0; attempt < 3; attempt++) {
        const targetSeq = lastSeqRef.current + 1;
        const enc = await encryptMessage(key, body, active.id, targetSeq, ts);
        try {
          const resp = await coinMsgApi.send(active.id, { iv: enc.iv, cipher: enc.ct, seq: targetSeq, ts }, token);
          lastSeqRef.current = resp.seq;
          const mine: DecryptedMsg = {
            id: resp.id, seq: resp.seq, mine: true, senderId: myIdRef.current, ts: resp.ts,
            kind: 'coin', text: '', coin: card, read: true,
          };
          setMessages((prev) => {
            const seen = new Set(prev.map((p) => p.seq));
            return seen.has(resp.seq) ? prev : [...prev, mine].sort((a, b) => a.seq - b.seq);
          });
          chatApi.read(active.id, resp.seq, token).catch(() => {});
          refreshRooms();
          setCoinTick((t) => t + 1);
          break;
        } catch (e) {
          if (e instanceof ApiError && e.status === 409 && typeof e.data?.seq === 'number') {
            lastSeqRef.current = (e.data.seq as number) - 1;
            continue;
          }
          throw e;
        }
      }
    } catch (e) {
      alert('林币卡片发送失败:' + ((e as Error).message || '未知错误'));
    } finally {
      setSending(false);
    }
  };

  /** 下载并解密附件 */
  const downloadAttachment = async (att: { attId: string; name: string; mime: string }) => {
    if (!active) return;
    const key = keyCache.current.get(active.id);
    if (!key) return;
    try {
      const encBuf = await attachmentApi.download(att.attId, token);
      const m = messages.find((x) => x.att?.attId === att.attId);
      const ts = m?.ts || Date.now();
      const plain = await decryptAttachment(key, encBuf, active.id, ts);
      const blob = new Blob([plain], { type: att.mime.startsWith('image/') ? att.mime : 'application/octet-stream' });
      const url = URL.createObjectURL(blob);
      if (att.mime.startsWith('image/')) {
        window.open(url, '_blank');
      } else {
        const a = document.createElement('a');
        a.href = url;
        a.download = att.name;
        a.click();
      }
      setTimeout(() => URL.revokeObjectURL(url), 60_000);
    } catch {
      alert('附件解密失败(密钥不匹配或数据损坏)');
    }
  };

  /* ---------------- 语音消息(m4a/AAC;与 iOS 端格式互通) ---------------- */

  const [recording, setRecording] = useState(false);
  const [recSecs, setRecSecs] = useState(0);
  const recTimer = useRef<number | null>(null);

  const startRec = async () => {
    if (!active) return;
    if (!voiceSupported()) {
      alert('当前设备不支持语音录制');
      return;
    }
    try {
      await startVoiceRecording();
      setRecording(true);
      setRecSecs(0);
      recTimer.current = window.setInterval(() => setRecSecs((s) => s + 1), 1000);
    } catch (e) {
      alert('无法开始录音:' + (e as Error).message);
    }
  };

  const stopRec = async (sendIt: boolean) => {
    if (recTimer.current) {
      clearInterval(recTimer.current);
      recTimer.current = null;
    }
    setRecording(false);
    if (!sendIt) {
      cancelVoiceRecording();
      return;
    }
    try {
      const clip: VoiceClip = await stopVoiceRecording();
      if (clip.durationMs < 800) {
        alert('录音太短,请多说一会儿');
        return;
      }
      await sendVoice(clip);
    } catch (e) {
      alert('录音失败:' + (e as Error).message);
    }
  };

  /** 发送语音:加密上传 + 与 iOS 完全一致的载荷(name=voice.m4a / mime=audio/aac / 带 duration 毫秒) */
  const sendVoice = async (clip: VoiceClip) => {
    if (!active) return;
    const key = keyCache.current.get(active.id);
    if (!key) return;
    setSending(true);
    try {
      const buf = await clip.blob.arrayBuffer();
      const ts = Date.now();
      const secs = Math.max(1, Math.round(clip.durationMs / 1000));
      const enc = await encryptAttachment(key, buf, active.id, ts);
      const up = await attachmentApi.upload(active.id, clip.mime, enc, token);
      const body = JSON.stringify({ f: { attId: up.attId, name: clip.name, size: buf.byteLength, mime: clip.mime, duration: Math.round(clip.durationMs) } });
      const meta = JSON.stringify({ attId: up.attId, mime: clip.mime, size: buf.byteLength, duration: Math.round(clip.durationMs) });
      for (let attempt = 0; attempt < 3; attempt++) {
        const targetSeq = lastSeqRef.current + 1;
        const encMeta = await encryptMessage(key, body, active.id, targetSeq, ts);
        try {
          const resp = await chatApi.send(active.id, { iv: encMeta.iv, cipher: encMeta.ct, kind: 'attachment', meta, seq: targetSeq, ts }, token);
          lastSeqRef.current = resp.seq;
          const mine: DecryptedMsg = {
            id: resp.id, seq: resp.seq, mine: true, senderId: myIdRef.current, ts: resp.ts, kind: 'attachment',
            text: `🎙️ 语音 (${secs}s)`,
            att: { attId: up.attId, name: clip.name, size: buf.byteLength, mime: clip.mime }, read: true,
          };
          setMessages((prev) => [...prev, mine].sort((a, b) => a.seq - b.seq));
          break;
        } catch (e) {
          if (e instanceof ApiError && e.status === 409 && typeof e.data?.seq === 'number') {
            lastSeqRef.current = (e.data.seq as number) - 1;
            continue;
          }
          throw e;
        }
      }
    } catch (e) {
      alert('语音发送失败:' + (e as Error).message);
    }
    setSending(false);
  };

  /** 播放语音(下载 → 解密 → 播放) */
  const playVoice = async (att: { attId: string; name: string; mime: string }) => {
    if (!active) return;
    const key = keyCache.current.get(active.id);
    if (!key) return;
    try {
      const encBuf = await attachmentApi.download(att.attId, token);
      const m = messages.find((x) => x.att?.attId === att.attId);
      const plain = await decryptAttachment(key, encBuf, active.id, m?.ts || Date.now());
      const url = URL.createObjectURL(new Blob([plain], { type: 'audio/mp4' }));
      const audio = new Audio(url);
      audio.onended = () => URL.revokeObjectURL(url);
      await audio.play();
    } catch {
      alert('语音播放失败(解密失败或格式不支持)');
    }
  };

  /** 导出密钥包 */
  const doExport = async () => {
    const pin = prompt('设置一个导出口令(至少 8 位,请牢记;丢失无法找回):');
    if (!pin || pin.length < 8) { alert('口令至少 8 位'); return; }
    try {
      const pkg = await exportEncryptedPackage(pin);
      await keysApi.saveExportPackage(pkg, deviceRef.current, token);
      const blob = new Blob([pkg], { type: 'application/json' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = `lmh-keys-backup-${new Date().toISOString().slice(0, 10)}.json`;
      a.click();
      alert('密钥包已导出并备份到服务器。请妥善保管文件与口令。');
    } catch (e) {
      alert('导出失败:' + (e as Error).message);
    }
  };

  /** 导入密钥包(新设备恢复) */
  const doImport = async () => {
    const fileInput = document.createElement('input');
    fileInput.type = 'file';
    fileInput.accept = '.json,application/json';
    fileInput.onchange = async () => {
      const f = fileInput.files?.[0];
      if (!f) return;
      const pin = prompt('输入该密钥包的导出口令:');
      if (!pin) return;
      try {
        const pkg = await f.text();
        const identity2 = await importEncryptedPackage(pkg, pin);
        alert(`导入成功!设备 ID: ${identity2.deviceId}\n请重新登录以使用此身份。`);
        await refreshIdentity();
      } catch (e) {
        alert('导入失败:' + (e as Error).message);
      }
    };
    fileInput.click();
  };

  /* ---------- 渲染 ---------- */
  if (!session) return null;

  const roomName = (r: RoomMeta) => {
    if (r.nameEnc) return '群聊';
    const other = r.memberIds.find((id) => id !== myIdRef.current);
    return other ? (friends.get(other)?.nickname || `用户 #${other}`) : '会话';
  };

  /** 会话列表预览文案(微信式:附件/林币显示占位符,文本显示原文) */
  const previewText = (m: DecryptedMsg) => {
    if (m.kind === 'coin') return m.coin?.c === 'redpack' ? '[红包]' : '[林币转账]';
    if (m.kind === 'attachment' && m.att) {
      if (m.att.mime.startsWith('image/')) return '[图片]';
      if (m.att.mime.startsWith('audio/')) return '[语音]';
      return `[文件] ${m.att.name}`;
    }
    return m.text;
  };

  /** 私聊里的对方 userId(林币转账卡片的收款人) */
  const dmPeerId =
    active && active.type === 'dm'
      ? active.memberIds.find((id) => id !== myIdRef.current)
      : undefined;

  return (
    <div className="chat-page">
      {/* 会话列表 */}
      <div style={{ display: 'flex', gap: 10, marginBottom: 10 }}>
        <div style={{ flex: 1, display: 'flex', gap: 8 }}>
          <button className="btn btn-small" onClick={() => { setShowCreate(true); setErr(''); }}>+ 新建私聊</button>
          <button className="btn btn-small" onClick={refreshRooms}>刷新</button>
        </div>
        <button className="btn btn-small" onClick={() => setShowSettings(true)}>设备</button>
        <button className="btn btn-small btn-danger" onClick={async () => { await logout(); nav('/'); }}>退出</button>
      </div>

      {!active ? (
        <>
          {rooms.length === 0 && (
            <div className="msg sys" style={{ padding: 40, textAlign: 'center' }}>
              还没有会话<br />点「＋ 新建私聊」搜索好友或输入数字 ID 发起私聊
            </div>
          )}
          <div className="rooms">
            {rooms
              .map((r) => ({ r, pv: previewMap[r.id] }))
              .sort((a, b) => (b.pv?.ts || 0) - (a.pv?.ts || 0))
              .map(({ r, pv }) => {
              const peerId = r.type === 'dm' ? r.memberIds.find((id) => id !== myIdRef.current) : undefined;
              const friend = peerId !== undefined ? friends.get(peerId) : undefined;
              const isDm = r.type === 'dm' && peerId !== undefined;
              const preview = pv?.text || '';
              const timeLabel = pv ? formatListTime(pv.ts) : '';
              return (
              <div key={r.id} className="room-item" onClick={() => openRoom(r)}>
                <RoomAvatar room={r} myId={myIdRef.current} friends={friends} token={token} />
                <div className="room-body">
                  <div className="room-top">
                    <div className="name">
                      {isDm && friend ? friend.nickname : roomName(r)}
                    </div>
                    {r.unread > 0 && !mutedMap[r.id] && <span className="badge">{r.unread}</span>}
                    {timeLabel && <span className="time">{timeLabel}</span>}
                  </div>
                  <div className="room-bottom">
                    <span className="preview">
                      {preview || '🔒 端到端加密会话已建立'}
                    </span>
                    <button
                      className="btn btn-small btn-ghost"
                      style={{ flex: 'none', padding: '2px 6px', fontSize: 14 }}
                      onClick={(e) => onToggleMute(r.id, e)}
                      title={mutedMap[r.id] ? '已免打扰(点击恢复提醒)' : '开启免打扰'}
                      aria-label={mutedMap[r.id] ? '已免打扰' : '开启免打扰'}
                    >
                      {mutedMap[r.id] ? '🔕' : '🔔'}
                    </button>
                  </div>
                </div>
              </div>
            );
            })}
          </div>
        </>
      ) : (
        <>
          <div className="chat-head">
            <button className="btn btn-small" style={{ padding: '4px 10px' }} onClick={() => { setActive(null); closeWsRef.current?.(); }}>←</button>
            <span className={`presence-dot ${online.length > 1 ? 'online' : ''}`} />
            <div className="title">{roomName(active)} <span className="sub">#{active.id.slice(0, 8)}</span></div>
            <span className="sub">
              {peerTyping
                ? '对方正在输入…'
                : online.length > 0
                  ? `${online.length} 人在线`
                  : ''}
            </span>
            {active.type === 'group' && (
              <button className="btn btn-small" onClick={() => setShowMembers(true)} title="群成员">成员</button>
            )}
            {/* 林币 v2:群聊发红包 / 私聊转账(都会在聊天里落一张 kind=coin 卡片) */}
            {active.type === 'group' && (
              <button
                className="btn btn-small"
                style={{ background: '#fa5151', borderColor: '#fa5151', color: '#fff' }}
                onClick={() => setCoinSheet('redpack')}
                title="发林币群红包"
              >
                🧧
              </button>
            )}
            {active.type === 'dm' && dmPeerId !== undefined && (
              <button
                className="btn btn-small"
                style={{ background: '#ff9f0a', borderColor: '#ff9f0a', color: '#fff' }}
                onClick={() => setCoinSheet('transfer')}
                title="林币转账(挂起式,对方领取才入账)"
              >
                💸
              </button>
            )}
          </div>
          {err && <div className="error" style={{ padding: '8px 0' }}>{err}</div>}
          <div className="msg-list" ref={listRef}>
            {messages.length === 0 && !err && <div className="msg sys">🔒 端到端加密会话已建立</div>}
            {messages.map((m) => (
              <div
                key={m.id}
                className={`msg ${m.mine ? 'own' : 'other'} ${m.kind === 'attachment' ? 'attachment' : ''} ${m.kind === 'coin' ? 'coin' : ''}`}
                onContextMenu={(e) => { e.preventDefault(); setSheetMsg(m); }}
                onTouchStart={() => startLongPress(m)}
                onTouchEnd={cancelLongPress}
                onTouchMove={cancelLongPress}
              >
                {!m.mine && <div className="sender">用户 #{m.senderId}</div>}
                {m.kind === 'coin' && m.coin ? (
                  /* 林币卡片(橙色转账 / 红色红包):自带领取按钮与终态置灰 */
                  <CoinCard
                    card={m.coin}
                    myId={myIdRef.current}
                    token={token}
                    refreshTick={coinTick}
                  />
                ) : m.kind === 'attachment' && m.att ? (
                  <div className="bubble">
                    <div className="attach-chip">
                      {m.att.mime.startsWith('audio/')
                        ? '🎙️ 语音消息'
                        : `📎 ${m.att.name} (${Math.round(m.att.size / 1024)} KB)`}
                    </div>
                    {m.att.mime.startsWith('audio/') && (
                      <button className="btn btn-small" onClick={() => playVoice(m.att!)}>▶ 播放</button>
                    )}
                    {m.att.mime.startsWith('image/') && (
                      <button className="btn btn-small" onClick={() => downloadAttachment(m.att!)}>查看图片</button>
                    )}
                    {!m.att.mime.startsWith('image/') && !m.att.mime.startsWith('audio/') && (
                      <button className="btn btn-small" onClick={() => downloadAttachment(m.att!)}>下载</button>
                    )}
                  </div>
                ) : (
                  <div className="bubble">{m.text}</div>
                )}
                <div className="meta">
                  <span>{new Date(m.ts).toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit' })}</span>
                  {m.mine && <span className="read">{m.read ? '已读' : '已发送'}</span>}
                </div>
              </div>
            ))}
          </div>
          <div className="input-row">
            <button
              className="btn btn-small"
              style={{ flex: 'none', ...(recording ? { background: '#ff3b30', color: '#fff' } : {}) }}
              onClick={() => (recording ? stopRec(true) : startRec())}
              disabled={sending}
              title={recording ? '点击结束并发送' : '发送语音消息(m4a)'}
            >
              {recording ? `■ ${recSecs}s` : '🎙'}
            </button>
            <button className="btn btn-small" style={{ flex: 'none' }} onClick={() => {
              const fi = document.createElement('input');
              fi.type = 'file';
              fi.onchange = () => { const f = fi.files?.[0]; if (f) sendAttachment(f); };
              fi.click();
            }} title="发送附件(加密)">📎</button>
            <textarea
              placeholder="输入消息…(端到端加密)"
              value={input}
              maxLength={4000}
              onChange={(e) => { setInput(e.target.value); if (e.target.value) notifyTyping(); }}
              onKeyDown={(e) => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); send(); } }}
            />
            <button className="btn btn-primary send" onClick={send} disabled={sending || !input.trim()}>➤</button>
          </div>

          {/* 长按消息的操作菜单(复制/收藏/转发/删除) */}
          <MessageActionSheet
            open={!!sheetMsg}
            msg={sheetMsg ? { id: sheetMsg.id, text: sheetMsg.text, kind: sheetMsg.kind } : null}
            onClose={() => setSheetMsg(null)}
            onForward={() => { setForwardMsg(sheetMsg); setSheetMsg(null); }}
            onStar={() => { if (sheetMsg) void starMsg(sheetMsg); setSheetMsg(null); }}
            onDelete={() => { if (sheetMsg) deleteMsg(sheetMsg); setSheetMsg(null); }}
          />

          {/* 转发:选目标会话 → 用目标房间密钥重加密后发送 */}
          <ForwardDialog
            open={!!forwardMsg}
            roomId={active.id}
            msgId={forwardMsg?.id || ''}
            payload={{
              iv: forwardMsg?.iv || '',
              cipher: forwardMsg?.cipher || '',
              kind: forwardMsg?.kind || 'msg',
              meta: forwardMsg?.meta,
            }}
            onClose={() => setForwardMsg(null)}
          />

          {/* 林币:发群红包 / 转账 → 成功后由聊天页加密成 kind=coin 卡片消息 */}
          <CoinSendSheet
            open={coinSheet !== 'none'}
            mode={coinSheet === 'transfer' ? 'transfer' : 'redpack'}
            roomId={active.id}
            peerId={dmPeerId}
            myId={myIdRef.current}
            token={token}
            onClose={() => setCoinSheet('none')}
            onSent={sendCoinCard}
          />

          {/* 群成员管理(对应 iOS MemberManageView) */}
          {showMembers && (
            <div style={{ position: 'fixed', inset: 0, background: '#f5f5f7', zIndex: 600, overflow: 'auto' }}>
              <MemberManageScreen roomId={active.id} onBack={() => setShowMembers(false)} />
            </div>
          )}
        </>
      )}

      {/* 新建私聊弹窗:搜索(昵称/账号 ID/手机号后 4 位)+ 好友快捷区;点一下即发起,无需输数字 ID */}
      {showCreate && (
        <div className="modal-backdrop" onClick={() => setShowCreate(false)}>
          <div className="modal" onClick={(e) => e.stopPropagation()}>
            <h3 style={{ marginBottom: 12 }}>新建私聊</h3>
            <div className="field">
              <label>搜索</label>
              <input
                className="input"
                placeholder="昵称 / 账号 ID / 手机号后 4 位"
                value={peerQuery}
                autoFocus
                onChange={(e) => setPeerQuery(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && peerResults.length === 1) void quickStart(peerResults[0]);
                }}
              />
            </div>
            {peerSearching && <p className="hint" style={{ marginBottom: 8 }}>搜索中…</p>}
            {!peerSearching && peerQuery.trim().length >= 2 && peerResults.length === 0 && (
              <p className="hint" style={{ marginBottom: 8 }}>没有找到匹配的用户</p>
            )}
            {peerResults.length > 0 && (
              <div style={{ maxHeight: 220, overflow: 'auto', marginBottom: 10 }}>
                {peerResults.map((u) => (
                  <div key={u.userId} style={{ display: 'flex', alignItems: 'center', gap: 8, padding: '6px 0' }}>
                    <div style={{ width: 34, height: 34, borderRadius: '50%', flex: 'none', display: 'flex', alignItems: 'center', justifyContent: 'center', background: 'var(--accent)', color: '#fff', fontSize: 14, fontWeight: 600 }}>{initialOf(u.nickname || u.handle)}</div>
                    <div style={{ flex: 1, minWidth: 0 }}>
                      <div style={{ fontSize: 14 }}>{u.nickname || u.handle}</div>
                      <div style={{ fontSize: 12, opacity: 0.6 }}>{u.handle}{u.phoneMasked ? ` · ${u.phoneMasked}` : ''}</div>
                    </div>
                    <button
                      className="btn btn-small btn-primary"
                      disabled={peerBusyId === u.userId || busy}
                      onClick={() => void quickStart(u)}
                    >
                      {peerBusyId === u.userId ? '发起中…' : '聊天'}
                    </button>
                  </div>
                ))}
              </div>
            )}
            {quickFriends.length > 0 && peerQuery.trim().length < 2 && (
              <>
                <div style={{ fontSize: 12, opacity: 0.6, marginBottom: 4 }}>好友(点一下直接发起)</div>
                <div style={{ maxHeight: 160, overflow: 'auto', marginBottom: 10 }}>
                  {quickFriends.map((f) => (
                    <div key={f.userId} style={{ display: 'flex', alignItems: 'center', gap: 8, padding: '5px 0' }}>
                      <div style={{ width: 34, height: 34, borderRadius: '50%', flex: 'none', display: 'flex', alignItems: 'center', justifyContent: 'center', background: 'var(--accent)', color: '#fff', fontSize: 14, fontWeight: 600 }}>{initialOf(f.nickname || f.handle)}</div>
                      <div style={{ flex: 1, minWidth: 0, fontSize: 13.5 }}>{f.nickname || f.handle}</div>
                      <button
                        className="btn btn-small"
                        disabled={peerBusyId === f.userId || busy}
                        onClick={() => void quickStart(f)}
                      >
                        {peerBusyId === f.userId ? '发起中…' : '聊天'}
                      </button>
                    </div>
                  ))}
                </div>
              </>
            )}
            {err && <div className="error" style={{ marginBottom: 8 }}>{err}</div>}
            <details style={{ marginBottom: 8 }}>
              <summary style={{ fontSize: 12.5, opacity: 0.7, cursor: 'pointer' }}>高级:直接输入对方用户 ID(数字)</summary>
              <div style={{ display: 'flex', gap: 8, marginTop: 8 }}>
                <input
                  className="input"
                  inputMode="numeric"
                  placeholder="例如 1002"
                  value={peerIdInput}
                  onChange={(e) => setPeerIdInput(e.target.value)}
                />
                <button className="btn btn-small" onClick={createDm} disabled={busy}>创建</button>
              </div>
            </details>
            <div style={{ display: 'flex', justifyContent: 'flex-end' }}>
              <button className="btn btn-small btn-ghost" onClick={() => setShowCreate(false)}>关闭</button>
            </div>
          </div>
        </div>
      )}

      {/* 设备设置弹窗 */}
      {showSettings && (
        <div className="modal-backdrop" onClick={() => setShowSettings(false)}>
          <div className="modal" onClick={(e) => e.stopPropagation()}>
            <h3 style={{ marginBottom: 12 }}>设备与密钥</h3>
            <p className="hint" style={{ marginBottom: 14 }}>
              设备 ID:<span className="mono">{identity?.deviceId || '…'}</span><br />
              用户 ID:<span className="mono">#{session.userId}</span>
            </p>
            <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
              <button className="btn btn-small" onClick={doExport}>导出密钥包(备份/迁移)</button>
              <button className="btn btn-small" onClick={doImport}>从密钥包导入(新设备)</button>
              <button className="btn btn-small btn-ghost" onClick={() => setShowSettings(false)}>关闭</button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
