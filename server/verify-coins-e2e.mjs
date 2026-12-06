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

// 2. A 转账 30 给 B(v2 微信式挂起:钱先扣出挂起,未领取前 B 余额不变)
// 需要 B 的 userId
const meA = await req('GET', '/api/auth/me', { token: tokA });
const meB = await req('GET', '/api/auth/me', { token: tokB });
const uidA = meA.data.user.id;
const uidB = meB.data.user.id;
r = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidB, amount: 30 } });
assert(r.status === 200 && r.data.ok === true && r.data.status === 'pending', `A→B 转账 30 挂起成功 (status ${r.status} ${r.data?.error || ''})`);
const xferId1 = r.data?.transferId;
assert(Number.isInteger(xferId1), `返回 transferId=${xferId1}`);
assert(r.data.fromBalance === 70, `A 余额 100-30=70 (实际 ${r.data?.fromBalance})`);
assert(r.data.toBalance === 100, `B 挂起期间余额不变=100 (实际 ${r.data?.toBalance})`);
assert(typeof r.data.expiresAt === 'number' && r.data.expiresAt > Date.now(), `expiresAt=24h 后 (实际 ${r.data?.expiresAt})`);

// 2b. B 待领取列表含这笔
r = await req('GET', '/api/coins/transfers/pending', { token: tokB });
assert(r.status === 200 && r.data.transfers?.length === 1 && r.data.transfers[0].id === xferId1,
  `B 待领取列表含转账# ${xferId1} (len ${r.data?.transfers?.length})`);
assert(r.data.transfers?.[0]?.fromNick, `待领取列表带发主昵称 (实际 ${r.data?.transfers?.[0]?.fromNick})`);

// 2c. 第三方不能领(C 视角:查/领都不行)
const tokC = await registerWithEmail('c@example.com', 'Carol');
r = await req('POST', `/api/coins/transfers/${xferId1}/claim`, { token: tokC });
assert(r.status === 403, `非收款方领取返 403 (实际 ${r.status})`);

// 2d. B 领取 → 入账
r = await req('POST', `/api/coins/transfers/${xferId1}/claim`, { token: tokB });
assert(r.status === 200 && r.data.ok === true, `B 领取成功 (status ${r.status} ${r.data?.error || ''})`);
assert(r.data.balance === 130, `B 余额 100+30=130 (实际 ${r.data?.balance})`);
assert(r.data.amount === 30, `领取金额=30 (实际 ${r.data?.amount})`);

// 2e. 重复领取 → 409
r = await req('POST', `/api/coins/transfers/${xferId1}/claim`, { token: tokB });
assert(r.status === 409 && r.data.error === 'already_claimed', `重复领取返 409 (实际 ${r.status} ${r.data?.error || ''})`);

// 2f. 查终态(mine 标记:发起方视角)
r = await req('GET', `/api/coins/transfers/${xferId1}`, { token: tokA });
assert(r.status === 200 && r.data.transfer.status === 'claimed' && r.data.transfer.mine === true,
  `转账# ${xferId1} 终态=claimed (实际 ${r.data?.transfer?.status})`);

// 2g. 过期懒判:再转一笔 → 直接把 expires_at 改成过去(模拟 24h 超时)→ 查询触发懒判退回
r = await req('POST', '/api/coins/transfer', { token: tokA, body: { toUserId: uidB, amount: 20 } });
const xferId2 = r.data?.transferId;
{
  const dbmod = await import('better-sqlite3');
  const dbh = new dbmod.default(path.join(ROOT, 'db', 'chat.db'));
  dbh.prepare("UPDATE coin_transfers SET expires_at=1 WHERE id=?").run(xferId2);
  dbh.close();
}
r = await req('GET', `/api/coins/transfers/${xferId2}`, { token: tokB });
assert(r.status === 200 && r.data.transfer.status === 'expired', `过期转账懒判翻 expired (实际 ${r.data?.transfer?.status})`);
const aBalAfterRefund = (await req('GET', '/api/coins', { token: tokA })).data.coins;
assert(aBalAfterRefund === 70, `退回后 A 余额=50-20+20=50 挂起扣回 → 70 (实际 ${aBalAfterRefund})`);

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
assert(kindsA.includes('welcome') && kindsA.includes('transfer_hold'), `A 流水含 welcome+transfer_hold (实际 [${kindsA.slice(0, 6)}])`);
// B 视角:领取后有 transfer_in
r = await req('GET', '/api/coins/transactions', { token: tokB });
const kindsB = (r.data.transactions || []).map((t) => t.kind);
assert(kindsB.includes('transfer_in'), `B 流水含 transfer_in (实际 [${kindsB.slice(0, 6)}])`);

// 6b. 群红包:三人同群(需 C 也在该群)→ A 发红包 3 份随机 30 → B/C 抢
// 建群:A+B+C(复用已有房间或新建;用 admin 无建群权限,走 chat createRoom)
{
  // 先查 A/B 是否有 dm;红包需要群,直接让 A 创建 group(含 B)
  const meC = await req('GET', '/api/auth/me', { token: tokC });
  const uidC = meC.data.user.id;
  const mk = await req('POST', '/api/chat/rooms', {
    token: tokA,
    body: {
      type: 'group',
      memberIds: [uidB, uidC],
      nameEnc: 'e2e-redpack-group',
      wrappedKeys: [
        { userId: uidB, deviceId: 'default', wrappedKey: 'AAAA' },
        { userId: uidC, deviceId: 'default', wrappedKey: 'BBBB' },
      ],
    },
  });
  const grpRoom = mk.data?.room?.id;
  assert(mk.status === 200 && grpRoom, `建群成功 (status ${mk.status} ${mk.data?.error || ''})`);
  // 注:群密钥包只含 B/C 的 wrapped key,A 自己的会话密钥在客户端生成,
  // 红包走 REST(非密文消息),不依赖房间密钥,建群仅为满足 isMember 校验
  r = await req('POST', '/api/coins/redpack/send', {
    token: tokA,
    body: { roomId: grpRoom, totalAmount: 30, totalCount: 2, isRandom: true, note: 'e2e 红包' },
  });
  assert(r.status === 200 && r.data.ok === true, `发红包 30/2份 成功 (status ${r.status} ${r.data?.error || ''})`);
  const rpId = r.data?.rp?.id;
  assert(r.data.rp?.remainCount === 2, `红包初始 remain=2 (实际 ${r.data?.rp?.remainCount})`);
  const aAfterRp = (await req('GET', '/api/coins', { token: tokA })).data.coins;
  assert(aAfterRp === 70 - 30, `A 发红包后余额 70-30=40 (实际 ${aAfterRp})`);

  // B 抢一份
  r = await req('POST', `/api/coins/redpack/${rpId}/claim`, { token: tokB });
  assert(r.status === 200 && r.data.amount >= 1 && r.data.amount <= 30, `B 抢到 ${r.data?.amount} 林币 (status ${r.status})`);
  const bShare = r.data?.amount;
  // C 抢一份
  r = await req('POST', `/api/coins/redpack/${rpId}/claim`, { token: tokC });
  assert(r.status === 200, `C 抢成功 (status ${r.status} ${r.data?.error || ''})`);
  const cShare = r.data?.amount;
  // 重复抢 → 409
  r = await req('POST', `/api/coins/redpack/${rpId}/claim`, { token: tokB });
  assert(r.status === 409, `B 重复抢返 409 (实际 ${r.status} ${r.data?.error || ''})`);
  // 发主不能抢
  r = await req('POST', `/api/coins/redpack/${rpId}/claim`, { token: tokA });
  assert(r.status === 403 && r.data.error === 'sender', `发主抢自己红包返 403 sender (实际 ${r.status})`);

  // 两份都抢完:总额守恒(30 全部发出)
  {
    const dbmod = await import('better-sqlite3');
    const dbh = new dbmod.default(path.join(ROOT, 'db', 'chat.db'));
    const sum = dbh.prepare('SELECT COALESCE(SUM(amount),0) s, COUNT(*) c FROM coin_redpack_claims WHERE rp_id=?').get(rpId);
    dbh.close();
    assert(sum.c === 2 && sum.s === 30, `红包 2 份抢完,总额=30 守恒 (实际 c=${sum.c} s=${sum.s})`);
  }
  // 查终态:抢完 → finished
  r = await req('GET', `/api/coins/redpack/${rpId}`, { token: tokB });
  assert(r.data.rp.status === 'finished' && r.data.rp.remainCount === 0, `红包抢完 status=finished (实际 ${r.data?.rp?.status})`);
  assert(r.data.rp.myShare === bShare, `B 的 myShare=${bShare} (实际 ${r.data?.rp?.myShare})`);

  // 发主视角:剩余 0 → 即使过期也不应再退(无剩余)
  {
    const dbmod = await import('better-sqlite3');
    const dbh = new dbmod.default(path.join(ROOT, 'db', 'chat.db'));
    dbh.prepare("UPDATE coin_redpack SET expires_at=1 WHERE id=?").run(rpId);
    dbh.close();
  }
  r = await req('GET', `/api/coins/redpack/${rpId}`, { token: tokA });
  assert(r.data.rp.status === 'finished', `抢完红包保持 finished (实际 ${r.data?.rp?.status})`);
  const bFinal = (await req('GET', '/api/coins', { token: tokB })).data.coins;
  assert(bFinal === 100 + 30 + bShare, `B 终余额=100+30领取+${bShare}红包 (实际 ${bFinal})`);

  // 6c. 过期未领光红包 → refunded + 剩余退回
  {
    const mk2 = await req('POST', '/api/chat/rooms', {
      token: tokA,
      body: {
        type: 'group',
        memberIds: [uidB, uidC],
        nameEnc: 'e2e-redpack-group-2',
        wrappedKeys: [
          { userId: uidB, deviceId: 'default', wrappedKey: 'AAAA' },
          { userId: uidC, deviceId: 'default', wrappedKey: 'BBBB' },
        ],
      },
    });
    const grpRoom2 = mk2.data?.room?.id;
    const sr = await req('POST', '/api/coins/redpack/send', {
      token: tokA,
      body: { roomId: grpRoom2, totalAmount: 10, totalCount: 2, isRandom: false, note: 'e2e 过期红包' },
    });
    const rpId2 = sr.data?.rp?.id;
    // B 抢走一份(均分 5),剩 1 份 5 币
    await req('POST', `/api/coins/redpack/${rpId2}/claim`, { token: tokB });
    const aBeforeExpire = (await req('GET', '/api/coins', { token: tokA })).data.coins;
    {
      const dbmod = await import('better-sqlite3');
      const dbh = new dbmod.default(path.join(ROOT, 'db', 'chat.db'));
      dbh.prepare("UPDATE coin_redpack SET expires_at=1 WHERE id=?").run(rpId2);
      dbh.close();
    }
    r = await req('GET', `/api/coins/redpack/${rpId2}`, { token: tokA });
    assert(r.data.rp.status === 'refunded', `未领光红包过期翻 refunded (实际 ${r.data?.rp?.status})`);
    const aAfterRefund = (await req('GET', '/api/coins', { token: tokA })).data.coins;
    assert(aAfterRefund === aBeforeExpire + 5, `剩余 5 币退回 A (期望 ${aBeforeExpire + 5} 实际 ${aAfterRefund})`);
  }
}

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

// 10.5 回归:批量发码字符集(防 randomToken base64url 的 -/_ 污染导致兑换 400 间歇失败)
let codeSetOk = true;
for (let i = 0; i < 50; i++) {
  const cr = await req('POST', '/api/admin/coins/codes', { token: adminTok, body: { amount: 1 } });
  if (cr.status !== 200 || !/^[A-Z0-9]{8,32}$/.test(cr.data.code)) {
    codeSetOk = false;
    console.log(`  FAIL 发码字符集: ${cr.data?.code} (status ${cr.status})`);
    failures++;
    break;
  }
}
assert(codeSetOk, '50 个充值码全部符合 /^[A-Z0-9]{8,32}$/ (base64url -/_ 回归)');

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
