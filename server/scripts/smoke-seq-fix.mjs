// LinMinHaoChat 服务端 seq 修复冒烟测试(dev 通道)
// 场景: 两用户注册(dev OTP) → 建 DM 房 → 上传附件(断言 messages 表不被抢 seq) →
//       发附件帧(seq=1, 断言 200 非 409) → 下载附件(断言字节一致)
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const ROOT = process.env.DATA_ROOT;
const BASE = 'http://127.0.0.1:' + (process.env.PORT || 39991) + '/api';
let passed = 0, failed = 0;
function ok(name, cond, extra = '') {
  if (cond) { passed++; console.log('  PASS ' + name + (extra ? ' ' + extra : '')); }
  else { failed++; console.log('  FAIL ' + name + (extra ? ' ' + extra : '')); }
}
async function j(method, p, body, token) {
  const res = await fetch(BASE + p, {
    method,
    headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: 'Bearer ' + token } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  let data = null;
  try { data = await res.json(); } catch {}
  return { status: res.status, data };
}
function lastOtpCode(maskedSuffix) {
  const log = fs.readFileSync(path.join(ROOT, 'logs', 'dev-otp.log'), 'utf8');
  const lines = log.split('\n').filter((l) => l.includes('code=') && l.includes(maskedSuffix));
  if (!lines.length) return null;
  const m = lines[lines.length - 1].match(/code=(\S+)/);
  return m ? m[1] : null;
}
async function registerUser(phone) {
  await j('POST', '/auth/send-code', { type: 'sms', target: phone });
  await new Promise((r) => setTimeout(r, 400));
  // maskPhone: 138****0001(后 4 位可区分)
  const code = lastOtpCode(phone.slice(0, 3) + '****' + phone.slice(7));
  if (!code) throw new Error('otp code not found for ' + phone);
  const reg = await j('POST', '/auth/register', {
    type: 'sms', target: phone, code, handle: 'smoke' + phone.slice(-4),
    deviceId: 'dev-smoke', ed25519Pub: 'ed25519pub0000000000000000000000000000', ecdhPub: 'ecdhpub00000000000000000000000000000000',
  });
  if (reg.status !== 200) throw new Error('register ' + phone + ' → ' + reg.status + ' ' + JSON.stringify(reg.data));
  return { token: reg.data.token, userId: reg.data.user.id };
}
async function main() {
  console.log('== 1. 注册两用户(dev OTP) ==');
  const a = await registerUser('13800000001');
  const b = await registerUser('13800000002');
  ok('注册两用户', true, '(userId ' + a.userId + '/' + b.userId + ')');

  console.log('== 2. 建 DM 房 ==');
  const mkRoom = await j('POST', '/chat/rooms', {
    type: 'dm', memberIds: [b.userId],
    wrappedKeys: [
      { userId: a.userId, deviceId: 'dev-smoke', wrappedKey: 'wk-a' },
      { userId: b.userId, deviceId: 'dev-smoke', wrappedKey: 'wk-b' },
    ],
  }, a.token);
  const room = mkRoom.data.room;
  ok('建房', mkRoom.status === 200 && room.id, 'room=' + room.id);

  console.log('== 3. 上传附件(修复核心: 不得抢 seq) ==');
  const attBytes = Buffer.from('smoke-attachment-cipher-payload-' + crypto.randomBytes(8).toString('hex'));
  const up = await fetch(BASE + '/attachments?roomId=' + encodeURIComponent(room.id) + '&declaredMime=application/pdf', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + a.token, 'Content-Type': 'application/octet-stream' },
    body: attBytes,
  });
  const upJson = await up.json().catch(() => ({}));
  ok('上传 200', up.status === 200 && String(upJson.attId || '').startsWith('a_'), JSON.stringify(upJson));
  const roomAfterUp = await j('GET', '/chat/rooms/' + room.id, undefined, a.token);
  ok('上传后 room.lastSeq 不变', (roomAfterUp.data.room?.lastSeq ?? -1) === 0, 'lastSeq=' + roomAfterUp.data.room?.lastSeq);

  console.log('== 4. 发附件帧 seq=1(修复前此处 409) ==');
  const now = Date.now();
  const send = await j('POST', '/chat/rooms/' + room.id + '/messages', {
    iv: 'Zm9v', cipher: 'Y2lwaGVyLXRlc3QtdmFsdWUtbG9uZy1lbm91Z2g=', seq: 1, ts: now,
    kind: 'attachment', meta: JSON.stringify({ attId: upJson.attId, mime: 'application/pdf', size: attBytes.length }),
  }, a.token);
  ok('附件帧 200 (seq=1)', send.status === 200 && send.data.seq === 1, JSON.stringify(send.data));

  console.log('== 5. 第二条帧 seq=2(对方发) ==');
  const send2 = await j('POST', '/chat/rooms/' + room.id + '/messages', {
    iv: 'Zm9v', cipher: 'Y2lwaGVyLXRlc3QtdmFsdWUtbG9uZy1lbm91Z2g=', seq: 2, ts: Date.now(), kind: 'msg',
  }, b.token);
  ok('文本帧 200 (seq=2)', send2.status === 200 && send2.data.seq === 2, JSON.stringify(send2.data));

  console.log('== 6. 下载附件(新 attachments 表归属) ==');
  const dl = await fetch(BASE + '/attachments/' + upJson.attId, { headers: { Authorization: 'Bearer ' + b.token } });
  const dlBuf = Buffer.from(await dl.arrayBuffer());
  ok('下载 200 且字节一致', dl.status === 200 && dlBuf.equals(attBytes), 'size=' + dlBuf.length);

  console.log('== 7. 未知 attId → 404 ==');
  const miss = await fetch(BASE + '/attachments/a_doesnotexist0000000000', { headers: { Authorization: 'Bearer ' + a.token } });
  ok('未知 attId → 404', miss.status === 404, 'status=' + miss.status);

  console.log('\nRESULT: ' + passed + ' passed, ' + failed + ' failed');
  process.exit(failed ? 1 : 0);
}
main().catch((e) => { console.error('SMOKE ERROR:', e); process.exit(2); });
