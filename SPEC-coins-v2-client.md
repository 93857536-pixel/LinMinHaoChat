# 林币 v2 客户端规格(iOS + Web 共用契约摘要)

服务端已上线(2026-12-05),完整契约见 `server/SPEC-coins-v2.md`。本文件是给客户端实现的验收清单。

## REST 端点变化(相对 v1)

### 转账(挂起式)
- `POST /api/coins/transfer` body `{toUserId, amount, note}` → **新响应**:
  `{ ok, transferId, status:'pending', fromBalance, toBalance, expiresAt, roomId }`
  - `toBalance` 现在是**对方未变**的余额(挂起),领取后才 +amount
  - 错误码不变:402 insufficient / 400 self|bad_user|bad_amount / 429 rate_limited / 403 user_banned
- `GET /api/coins/transfers/pending` → `{ ok, transfers: [ {id, from, fromNick, amount, note, status:'pending', expiresAt} ] }`(我收到的待领取,过期自动懒判退回)
- `POST /api/coins/transfers/:id/claim` → 成功 `{ ok, amount, balance, fromNick }`;409 `{error:'expired'|'already_claimed'}`;403 forbidden(非收款方)
- `GET /api/coins/transfers/:id` → `{ ok, transfer:{id, from, fromNick, to, toNick, amount, note, status:'pending|claimed|expired', expiresAt, claimedAt, mine} }`

### 群红包
- `POST /api/coins/redpack/send` body `{roomId, totalAmount, totalCount, isRandom?, note?}`
  → `{ ok, rp:{id, roomId, senderId, senderNick, amount, count, remainAmount, remainCount, status, note, expiresAt} }`
  - 402 insufficient / 400 bad_room|not_member|bad_amount|bad_count|amount_less_than_count|too_many_claims(份数>群成员-1)/ 429
- `POST /api/coins/redpack/:id/claim` → `{ ok, amount, remainCount }`(amount=我抢到的份)
  - 409 finished|already_claimed|expired / 403 sender(发主)|not_member / 404
- `GET /api/coins/redpack/:id` → `{ ok, rp:{...同 send, + isRandom, claimedCount, myShare} }`

### 流水 kind 全集(渲染文案)
| kind | 文案 | 符号 |
|---|---|---|
| welcome | 注册赠送 | + |
| transfer_hold | 转账挂起(等待对方领取) | - |
| transfer_in | 领取转账 | + |
| transfer_settled | 转账结算审计 | 0(隐藏或灰显) |
| transfer_refund | 转账超时退回 | + |
| redpack_sent | 发出红包 | - |
| redpack_received | 抢红包 | + |
| redpack_refund | 红包超时退回 | + |
| redeem | 充值码兑换 | + |
| admin_grant / admin_revoke | 管理员加/扣币 | ± |

旧 `transfer_out` 兼容存量数据,文案「转出」。

## WS 事件(新增 type,账号连接收到)

| type | payload | 语义/动作 |
|---|---|---|
| coin_transfer | `{transfer:{id,from,to,amount,note,status:'pending',expiresAt}, roomId?}` | 我收到转账 → 本地通知「你有 N 林币待领取」(前台)/ 角标;林币页待领取列表刷新 |
| coin_transfer_update | `{transfer:{id,status:'claimed'\|'expired'}}` | 我发起的转账状态变化 → 卡片/列表刷新 |
| coin_redpack | `{rp:{...}, roomId}` | 群红包卡片插入聊天(若 WS 未收到 msg,卡片靠 kind=coin 历史拉取补) |
| coin_redpack_claim | `{rpId, remainCount, lastClaimerId, roomId}` | 群成员抢红包 → 卡片显示剩余份数 |
| coin_redpack_update | `{rpId, status:'refunded'\|'finished', roomId}` | 红包终态 |
| coin_redpack_my_share | `{rpId, amount}` | 私发:我抢到的金额 |

## 聊天卡片(kind=coin,E2EE)

- 发送走现有 `POST /api/chat/rooms/:id/messages`,`kind:"coin"`,密文体为 JSON:
  - 转账: `{"c":"transfer","id":<transferId>,"amount":N,"note":"...","from":<uid>}`
  - 红包: `{"c":"redpack","id":<rpId>,"amount":N,"count":M,"note":"...","senderId":<uid>}`
- 客户端解密后按 `c` 字段渲染卡片(橙色转账卡/红色红包卡):
  - 转账卡:「谁转账给你 N 林币」+ 领取按钮 → `POST /coins/transfers/:id/claim`;已领取/已过期态置灰
  - 红包卡:「谁发了 N 林币红包(M 份)」+ 领取按钮 → `POST /coins/redpack/:id/claim`;抢完/过期置灰;抢后显示我拿到 X
- 卡片点击展开可用 `GET /coins/transfers/:id` / `GET /coins/redpack/:id` 刷新终态

## 验收

- iOS: 编译通过(xcodebuild 真机 archive 由主会话做);林币页有待领取区块;聊天里发转账/红包出现卡片且可领取
- Web: tsc + vite build 通过;CoinsCard 有「待领取」区块;Chat 页渲染 coin 卡片
- 双端: 领取成功后余额刷新、流水出现新 kind 文案
