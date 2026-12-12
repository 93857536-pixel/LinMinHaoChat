/**
 * 跨屏「打开会话」信道(微信式:通讯录点好友 → 聊天 Tab 直接进聊天页)。
 *
 * 为什么需要:移动壳的 Chat 组件内部自持 active 状态,通讯录屏无法直接 push。
 * 通讯录建好/复用好房间后 requestOpenRoom(room),Chat 挂载时用
 * setOpenRoomListener 注册监听;若 Chat 还没挂载,请求先暂存,注册时立即补发。
 */
import type { RoomMeta } from '../../api';

let pending: RoomMeta | null = null;
let listener: ((room: RoomMeta) => void) | null = null;

/** 请求打开某个会话(切到聊天 Tab 后调用) */
export function requestOpenRoom(room: RoomMeta): void {
  if (listener) {
    listener(room);
    pending = null;
  } else {
    pending = room;
  }
}

/** Chat 挂载时注册;传 null 注销 */
export function setOpenRoomListener(fn: ((room: RoomMeta) => void) | null): void {
  listener = fn;
  if (fn && pending) {
    const room = pending;
    pending = null;
    fn(room);
  }
}
