import { createServer } from 'node:http';
import { execSync, spawn } from 'node:child_process';
import path from 'node:path';

const ROOT = '/tmp/coins-e2e-' + Date.now().toString(36);
const PORT = 32100;
const API = `http://127.0.0.1:${PORT}`;

let failures = 0;
function assert(cond, msg) {
  if (cond) { console.log('  PASS', msg); }
  else { console.log('  FAIL', msg); failures++; }
}
async function req(method, p, { token, body } = {}) {
  const r = await fetch(API + p, {
    method,
    headers: {
      ...(body ? { 'Content-Type': 'application/json' } : {}),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  let data = null;
  try { data = await r.json(); } catch { /* no body */ }
  return { status: r.status, data };
}
function mintDevOtp(target, type) {
  // dev 通道把验证码写进 DATA_ROOT/logs/dev-otp.log,取最后一行
  const log = execSync(`grep 'target=${type}:${target}' ${ROOT}/logs/dev-otp.log | tail -1`, { encoding: 'utf8' }).trim();
  const m = log.match(/code=(\d{6})/);
  return m ? m[1] : null;
}

// 起本地实例
import fs from 'node:fs';
// 防御:清掉端口残留(之前失败运行没杀干净会导致 429 累积)
try { execSync(`lsof -ti :${PORT} | xargs kill -9 2>/dev/null || true`); } catch { /* ignore */ }
fs.mkdirSync(ROOT + '/logs', { recursive: true });
fs.mkdirSync(ROOT + '/config', { recursive: true });
const serverProc = spawn('node', ['dist/index.js'], {
  env: {
    ...process.env,
    DATA_ROOT: ROOT,
    PORT: String(PORT),
    NODE_ENV: 'development',
    JWT_SECRET: 'e2e-test-secret',
    MAIL_CHANNEL: 'dev',
    VERIFY_CHANNEL: 'dev',
    CORS_ORIGIN: `http://localhost:${PORT}`,
  },
  cwd: process.cwd(),
  stdio: ['ignore', 'pipe', 'pipe'],
});
let serverOut = '';
serverProc.stdout?.on('data', (d) => { serverOut += d; });
serverProc.stderr?.on('data', (d) => { serverOut += d; });

// 等就绪
let ready = false;
for (let i = 0; i < 60; i++) {
  await new Promise((r) => setTimeout(r, 500));
  try {
    const h = await fetch(`${API}/api/health`);
    if (h.ok) { ready = true; break; }
  } catch { /* not up yet */ }
}
assert(ready, '本地实例已启动');

// 注册(邮箱验证码,dev 通道从日志取码)
async function registerWithEmail(target, nickname) {
  // 1) 触发 send-code
  const sc = await fetch(`${API}/api/auth/send-code`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ type: 'email', target }),
  });
  const scBody = await sc.text().catch(() => '');
  if (!sc.ok) throw new Error(`send-code failed ${sc.status} ${scBody}`);
  // 2) 读日志取码(日志里 target 是掩码,无法按邮箱过滤 → 取最后一行 code=)
  const log = execSync(`tail -1 ${ROOT}/logs/dev-otp.log`, { encoding: 'utf8' }).trim();
  const code = log.match(/code=(\d{6})/)?.[1];
  if (!code) throw new Error('no code for ' + target);
  // 3) 注册
  const reg = await req('POST', '/api/auth/register', { body: { type: 'email', target, code, nickname } });
  if (reg.status !== 200) throw new Error('register failed ' + reg.status);
  return reg.data.token;
}

// 注册用户 A、B
const tokA = await registerWithEmail('a@example.com', 'Alice');
const tokB = await registerWithEmail('b@example.com', 'Bob');

// 1. 新账号赠送 100 林币
let r = await req('GET', '/api/coins', { token: tokA });
assert(r.status === 200 && r.data.coins === 100, `A 初始余额=100 (实际 ${r.data?.coins})`);
r = await req('GET', '/api/coins', { token: tokB });
assert(r.data.coins === 100, `B 初始余额=100 (实际 ${r.data?.coins})`);

// 2. A 转账 30 给 B
// 需要 B 的 userId
const meA = await req('GET', '/api/auth/me', { token: tokA });
const meB = await req('GET', '/api/auth/me', { token: tokB });
const uidA = meA.data.user.id;
const uidB = meB.data.user.id;
r = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidB, amount: 30 } });
assert(r.status === 200 && r.data.ok === true, `A→B 转账 30 成功 (status ${r.status} ${r.data?.error || ''})`);
assert(r.data.fromBalance === 70, `A 余额 100-30=70 (实际 ${r.data?.fromBalance})`);
assert(r.data.toBalance === 130, `B 余额 100+30=130 (实际 ${r.data?.toBalance})`);

// 3. 余额不足
r = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidB, amount: 99999 } });
assert(r.status === 402, `余额不足返 402 (实际 ${r.status})`);

// 4. 转给自己
r = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidA, amount: 10 } });
assert(r.status === 400 && r.data.error === 'self', `不能转给自己 (实际 ${r.status})`);

// 5. 非法金额
r = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidB, amount: 0 } });
assert(r.status === 400, `金额 0 拒绝 (实际 ${r.status})`);
r = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidB, amount: 1.5 } });
assert(r.status === 400, `非整数金额拒绝 (实际 ${r.status})`);

// 6. 流水
r = await req('GET', '/api/coins/transactions', { token: tokA });
assert(r.status === 200 && Array.isArray(r.data.transactions), `A 流水返回数组 (len ${r.data?.transactions?.length})`);
const kindsA = (r.data.transactions || []).map((t) => t.kind);
assert(kindsA.includes('welcome') && kindsA.includes('transfer_out'), `A 流水含 welcome+transfer_out`);

// 7. 管理员发充值码 + 兑换
// 管理员登录
const adminCredRaw = (() => {
  try {
    const f = path.join(ROOT, 'config', 'admin.cred');
    return execSync(`cat ${f}`, { encoding: 'utf8' }).trim().split(':').pop();
  } catch { return ''; }
})();
const adminLogin = await req('POST', '/api/admin/login', { body: { username: 'admin', password: adminCredRaw } });
const adminTok = adminLogin.data?.token;
assert(adminLogin.status === 200, `管理员登录 (status ${adminLogin.status})`);

r = await req('POST', '/api/admin/coins/codes', { token: adminTok, body: { amount: 500, channel: 'wechat', note: 'A 微信支付 500' } });
assert(r.status === 200 && r.data.code, `管理员发码成功 code=${r.data?.code?.slice(0, 6)}**** (status ${r.status})`);
const codeVal = r.data.code;

// 兑换前 B 余额
const bBefore = (await req('GET', '/api/coins', { token: tokB })).data.coins;
r = await req('POST', '/api/coins/redeem', { token: tokB, body: { code: codeVal } });
assert(r.status === 200 && r.data.ok === true, `B 兑换充值码成功 (status ${r.status} ${r.data?.error || ''})`);
assert(r.data.balance === bBefore + 500, `B 余额 +500 (期望 ${bBefore + 500} 实际 ${r.data?.balance})`);

// 8. 兑换已用码 → 409
r = await req('POST', '/api/coins/redeem', { token: tokB, body: { code: codeVal } });
assert(r.status === 409, `重复兑换返 409 (实际 ${r.status})`);

// 9. 无效码
r = await req('POST', '/api/coins/redeem', { token: tokB, body: { code: 'LMHBOGUS00000' } });
assert(r.status === 404, `无效码返 404 (实际 ${r.status})`);

// 10. 管理员人工加币(扣币)
const aBefore = (await req('GET', '/api/coins', { token: tokA })).data.coins;
r = await req('POST', '/api/admin/coins/grant', { token: adminTok, body: { userId: uidA, amount: 1000, channel: 'alipay', note: '对账充值' } });
assert(r.status === 200 && r.data.balance === aBefore + 1000, `管理员给 A 加 1000 (期望 ${aBefore + 1000} 实际 ${r.data?.balance})`);

// 11. 充值下单(pending)
r = await req('POST', '/api/coins/charge', { token: tokA, body: { amount: 200, channel: 'bank' } });
assert(r.status === 200 && r.data.order.status === 'pending', `充值下单 pending (orderId ${r.data?.order?.orderId?.slice(0, 6)}… channel=${r.data?.order?.channel})`);

// 12. 全局统计
r = await req('GET', '/api/admin/coins/stats', { token: adminTok });
assert(r.status === 200 && typeof r.data.totalCoinsInCirculation === 'number', `林币统计 total=${r.data?.totalCoinsInCirculation} ledger=${r.data?.ledgerEntries}`);

// 13. 限流: 连打 12 次转账(应触发 429)
let got429 = false;
for (let i = 0; i < 12; i++) {
  const rr = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidB, amount: 1 } });
  if (rr.status === 429) { got429 = true; break; }
}
assert(got429, '转账限流触发 429');

// 清理
serverProc.kill();
execSync(`rm -rf ${ROOT}`, { stdio: 'ignore' });

console.log('\n' + '='.repeat(40));
if (failures === 0) {
  console.log('✅ 全部断言通过(林币 E2E)');
  process.exit(0);
} else {
  console.log(`❌ ${failures} 项失败`);
  process.exit(1);
}
