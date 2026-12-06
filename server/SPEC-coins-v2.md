# 林币 v2 规格:转账挂起领取(微信式)+ 群红包 + 聊天卡片 + 超时退回

状态:实现中。本文件是 服务端/iOS/Web 三端共享契约,三端按此对齐字段。

## 设计基线(对照微信)

| 概念 | 微信 | 林币实现 |
|---|---|---|
| 转账 | 付款后钱挂起,对方点「收款」才到账,24h 未领原路退 | 同:发起扣余额→pending,领取才入账,24h 过期自动退回 |
| 红包 | 群红包随机金额,手气最佳,72h 未领退 | 同:群内发红包→成员轮流抢随机额,72h 未领光退 |
| 聊天卡片 | 聊天里出现橙色转账/红包卡 | 同:kind=`coin` 的卡片消息,密文带元数据 |

## DB(服务端,新增)

```sql
-- 转账(挂起态)
CREATE TABLE IF NOT EXISTS coin_transfers (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  from_user   INTEGER NOT NULL,
  to_user     INTEGER NOT NULL,
  amount      INTEGER NOT NULL,
  note        TEXT,
  status      TEXT NOT NULL DEFAULT 'pending',   -- pending | claimed | expired | refunded
  expires_at  INTEGER NOT NULL,                   -- 创建时 now + 24h
  claimed_at  INTEGER,
  created_at  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_coin_transfers_to ON coin_transfers(to_user, status);
CREATE INDEX IF NOT EXISTS idx_coin_transfers_status ON coin_transfers(status, expires_at);

-- 红包头
CREATE TABLE IF NOT EXISTS coin_redpack (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  room_id      TEXT NOT NULL,
  sender_id    INTEGER NOT NULL,
  total_amount INTEGER NOT NULL,
  total_count  INTEGER NOT NULL,
  remain_amount INTEGER NOT NULL,
  remain_count INTEGER NOT NULL,
  status       TEXT NOT NULL DEFAULT 'active',   -- active | finished | refunded
  is_random    INTEGER NOT NULL DEFAULT 1,
  note         TEXT,
  expires_at   INTEGER NOT NULL,                  -- now + 72h
  created_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_coin_redpack_room ON coin_redpack(room_id, status);
CREATE UNIQUE INDEX IF NOT EXISTS idx_coin_redpack_room_sender ON coin_redpack(room_id, sender_id, created_at);

-- 红包领取流水(每人每次抢一份;随机拆分记录)
CREATE TABLE IF NOT EXISTS coin_redpack_claims (
  id        INTEGER PRIMARY KEY AUTOINCREMENT,
  rp_id     INTEGER NOT NULL REFERENCES coin_redpack(id),
  user_id   INTEGER NOT NULL,
  amount    INTEGER NOT NULL,
  ts        INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_rpack_claim_uq ON coin_redpack_claims(rp_id, user_id);
```

迁移方式:并入 db.ts migrate() 现有模式(CREATE TABLE IF NOT EXISTS + 索引 IF NOT EXISTS)。

## 转账流程(服务端 coins.ts)

**`POST /api/coins/transfer`**(改造现有,向后兼容:响应加 transferId):
1. 校验同旧(bad_user/self/bad_amount/user_not_found/user_banned),限流 `coin:xfer` 10/min
2. 事务:扣发起方余额(不足 402)+ 流水 kind=`transfer_hold`(负额,counter=to,note) + 插 coin_transfers(status=pending, expires_at=now+24h)
3. 响应:`{ ok, transferId, fromBalance, expiresAt, status:'pending' }`
4. WS 广播(经 chat 的 broadcast 注入,或新 setCoinsNotify):`{ type:'coin_transfer', roomId?, transfer:{id,from,to,amount,note,expiresAt,status:'pending'} }`
   - 若发起方与对方有 dm 房间,roomId=该 dm;否则 roomId=null(仅推给 to_user 的所有连接)
   - 实现:新增导出 `notifyUserCoins(userId, payload)` 到 ws.ts(遍历该用户所有 conns,kind=user 且 userId 匹配,不论 roomId)

**`GET /api/coins/transfers/pending`**:我收到的未领转账列表(20 条,status=pending AND to_user=me AND status 仍有效,过期的由懒判/定时翻态)。响应 `[{id,from,fromNick,amount,note,expiresAt,status}]`。

**`POST /api/coins/transfers/:id/claim`**:仅 to_user 本人可领。
- 事务:行锁读 pending 记录(状态必须 pending 且未过期→409 `expired`/404 `not_found`;重复领→409 `already_claimed`)+ 对方余额加 + 流水 kind=`transfer_in`(counter=transfer.id)+ 发起方流水 kind=`transfer_settled`(0 额,审计)+ status=claimed
- 响应:`{ ok, amount, balance }`

**超时退回**:
- 懒判:claim/list 时,`expires_at < now` 的 pending → 事务翻 expired + 发起方余额加回 + 流水 kind=`transfer_refund`(正额,counter=transfer.id)+ status=expired
- sweep:每分钟跑 `expireSweep()`(见下),处理所有过期 pending
- WS 广播 `{ type:'coin_transfer_update', transfer:{id,...,status:'expired'} }` 推给 to_user(可选,尽力而为)

**流水 kind 全集**:`transfer_hold`(转出挂起,-)/`transfer_in`(领取,+)/`transfer_refund`(过期退回,+)/`transfer_settled`(结算审计,0)/旧 `transfer_out`(兼容存量,不再产生)/`redpack_sent`(-)/`redpack_received`(+)/`redpack_refund`(+)/`redeem`/`admin_grant`/`admin_revoke`/`welcome`。
`GET /transactions` 响应不变(kind 透传,客户端按 kind 渲染文案)。

## 红包流程(服务端)

**`POST /api/coins/redpack/send`** body `{ roomId, totalAmount, totalCount, isRandom, note }`:
- 必须 room 成员;`1 <= totalCount <= min(群成员数-1, 100)`(不含自己领);`totalAmount >= totalCount`(每人至少 1 币)
- 事务:扣余额 + 流水 redpack_sent + 插 coin_redpack(expires_at=now+72h)
- 响应 `{ ok, rp:{ id, amount:totalAmount, count:totalCount, note, senderId, senderNick } }`
- WS 广播到房间:`{ type:'coin_redpack', rp:{...} }`

**`POST /api/coins/redpack/:id/claim`**:抢一份。
- 事务:行锁 coin_redpack(active 且未过期且 remain>0,否则 409 `finished`/`expired`/404);我是群成员且非发主;
  - **随机拆分算法(可复现公平性,服务端权威)**:
    - 非随机:每份 = total/count
    - 随机:前 n-1 份每份在 [1, 2*remain/remainCount] 内取随机整数,末份 = 余额(经典微信算法)
  - INSERT coin_redpack_claims(UNIQUE 冲突 → 409 `already_claimed`,本人不能抢第二次)
  - 我余额加 + 流水 redpack_received
  - remain_count=0 → status=finished
- 响应 `{ ok, amount, remainCount, isLucky }`
- WS 广播房间 `{ type:'coin_redpack_claim', rp:{id, remainCount, lastClaimerId} }`(不广播抢到的金额,金额私发给抢的人;前端展示「XX 手气最佳」由客户端按私发金额本地标出)

**超时退回**:sweep 每分钟:coin_redpack active 且 expires_at<now → status=refunded,remain_amount 全额退回发主 + 流水 redpack_refund。

## sweep 定时器(server/src/coins-sweep.ts 新文件,在 index.ts 启动时开)

```ts
export function startCoinSweep() { // unref 定时器,每 60s
  // 1) 过期转账退回(事务,逐条)
  // 2) 过期红包退回
  // 每轮开始打 debug 日志 coin_sweep {transfersExpired, redpacksExpired}
}
```
注意:sweep 内每条记录独立事务,失败不影响其他;定时器 `.unref()`。

## WS 事件总表(服务端→客户端,JSON)

| type | payload | 推给 |
|---|---|---|
| coin_transfer | { transfer:{id,from,to,amount,note,expiresAt,status} , roomId? } | to_user 全部连接(+from_user 可选) |
| coin_transfer_update | { transfer:{id,status:'expired'\|'claimed'} } | to_user + from_user |
| coin_redpack | { rp:{id,amount,count,note,senderId,senderNick,roomId}, roomId } | 房间成员 |
| coin_redpack_claim | { rpId, remainCount, lastClaimerId, roomId } | 房间成员 |
| coin_redpack_update | { rpId, status:'refunded'\|'finished', roomId } | 房间成员 |

`notifyUserCoins(userId, payload)`:ws.ts 导出,遍历 conns 中 kind==='user' && userId===uid 的连接发送;无连接则静默。

## 聊天卡片(端到端协议)

复用现有 attachment 式 kind 扩展:新 kind=`coin`(服务端 chat.ts 消息路由 `const k = kind==='attachment'?'attachment': kind==='coin'?'coin':'msg'` 白名单放行)。

卡片密文体(客户端 ECDH 房间密钥加密,与 text/attachment 同通道同 AAD):
```json
// 转账卡片
{"c":"transfer","id":12,"from":3,"to":4,"amount":100,"note":"...","status":"pending"}
// 红包卡片
{"c":"redpack","id":56,"amount":88,"count":3,"note":"恭喜发财","senderId":3}
```
- 历史拉取:kind=coin 的消息按 cipher 解密后解析,渲染卡片;已过期/已领的卡片渲染终态(「已过期退回」「已领取」「已抢完」)。
- 客户端终态查询:卡片里带 id,UI 点开时调 `GET /coins/transfers/:id` 或 `/coins/redpack/:id`(成员可查)刷新状态。

## 余额一致性铁律

- 所有变动只在事务内:`UPDATE users SET coins=coins±?`(行锁)+ coin_ledger 记账,禁止读后写(读旧值再写)
- 挂起中的金额:已从发起方扣出,**不计入任何人可用余额**(总循环量不变)
- claim/sweep 并发:靠 SQLite 单写 + 事务 + 状态条件更新(`UPDATE ... SET status='claimed' WHERE id=? AND status='pending'`,changes===0 即冲突)

## 限流

transfer 10/min(保留);claim 20/min;redpack send 5/min;redpack claim 30/min(抢红包高频)。
