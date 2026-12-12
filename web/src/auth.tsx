/** 认证状态(React Context + localStorage 持久化 token) */
import { createContext, useContext, useEffect, useState, type ReactNode } from 'react';
import { authApi, keysApi, refreshAuthToken } from './api';
import { ensureIdentityKeys, hasIdentity, type IdentityKeys } from './crypto/keys';

interface Session {
  token: string;
  sessionId: string;
  userId: number;
  handle?: string;
  deviceId: string;
}

interface AuthState {
  session: Session | null;
  identity: IdentityKeys | null;
  loading: boolean;
  login: (s: Session) => void;
  logout: () => Promise<void>;
  refreshIdentity: () => Promise<void>;
}

const Ctx = createContext<AuthState>({
  session: null, identity: null, loading: true,
  login: () => {}, logout: async () => {}, refreshIdentity: async () => {},
});

export function useAuth() {
  return useContext(Ctx);
}

const SESSION_KEY = 'lmh.session';

/** 解析 JWT 的 exp(秒级时间戳);无法解析返回 null(不拦截,交给请求层 401 兜底) */
function jwtExp(token: string): number | null {
  try {
    const payload = JSON.parse(atob(token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')));
    return typeof payload.exp === 'number' ? payload.exp : null;
  } catch {
    return null;
  }
}

export function AuthProvider({ children }: { children: ReactNode }) {
  const [session, setSession] = useState<Session | null>(null);
  const [identity, setIdentity] = useState<IdentityKeys | null>(null);
  const [loading, setLoading] = useState(true);

  useEffect(() => {
    let cancelled = false;
    (async () => {
      try {
        const raw = localStorage.getItem(SESSION_KEY);
        if (raw) {
          const s = JSON.parse(raw) as Session;
          setSession(s);
          // 系统自动认证:启动即校验本地 JWT,过期则用 sessionId 静默换发新 JWT(30 天内免验证码)
          const exp = jwtExp(s.token);
          if (exp !== null && exp < Date.now() / 1000 + 120) {
            const fresh = await refreshAuthToken();
            if (fresh && !cancelled) {
              const updated: Session = { ...s, token: fresh };
              setSession(updated);
              localStorage.setItem(SESSION_KEY, JSON.stringify(updated));
            }
          }
        }
        if (await hasIdentity()) setIdentity(await ensureIdentityKeys());
        // 系统自动上传公钥兜底:有登录态即显式补传一次(keys/register 幂等),
        // 覆盖"JWT 仍有效、静默续签不触发"时老设备公钥缺失的场景
        const sess = session;
        if (sess) {
          try {
            const ident = await ensureIdentityKeys();
            await keysApi.register(
              { deviceId: ident.deviceId, ed25519Pub: ident.ed25519Pub, ecdhPub: ident.ecdhPub },
              sess.token,
            );
          } catch { /* ignore */ }
        }
      } catch { /* ignore */ }
      if (!cancelled) setLoading(false);
    })();
    return () => { cancelled = true; };
  }, []);

  /* 请求层静默续签成功后(401→refresh→重试),同步刷新 React 会话态,避免后续请求继续用旧 token */
  useEffect(() => {
    const onRefreshed = (e: Event) => {
      const tok = (e as CustomEvent<string>).detail;
      if (!tok) return;
      setSession((prev) => {
        if (!prev) return prev;
        const updated: Session = { ...prev, token: tok };
        try { localStorage.setItem(SESSION_KEY, JSON.stringify(updated)); } catch { /* ignore */ }
        return updated;
      });
    };
    window.addEventListener('lmh:token-refreshed', onRefreshed);
    return () => window.removeEventListener('lmh:token-refreshed', onRefreshed);
  }, []);

  const login = (s: Session) => {
    setSession(s);
    localStorage.setItem(SESSION_KEY, JSON.stringify(s));
  };

  const logout = async () => {
    if (session) {
      try { await authApi.logout(session.sessionId); } catch { /* ignore */ }
    }
    setSession(null);
    localStorage.removeItem(SESSION_KEY);
  };

  const refreshIdentity = async () => {
    setIdentity(await ensureIdentityKeys());
  };

  return (
    <Ctx.Provider value={{ session, identity, loading, login, logout, refreshIdentity }}>
      {children}
    </Ctx.Provider>
  );
}
