// TwinDesk 鸿蒙版 — 调试触发通道（#30）。
// 用途：hdc 外部触发手机镜像等动作，不依赖 ArkWeb 内的 UI 事件（程序化点击穿透不了
// ArkWeb DOM，用户手势又不可编程——此通道让真机验证可脚本化）。
// 触发：hdc shell aa start -a EntryAbility -b cn.shaliuxin.twindesk --ps tdAction mirrorOpen
// 路径：EntryAbility.consumeDebugAction → AppStorage('tdDebugAction')（冷启动）
//       + emitter(TD_DEBUG_EVENT)（热启动 onNewWant 直达 Index）。
export const TD_DEBUG_EVENT: string = 'td.debug.mirror';