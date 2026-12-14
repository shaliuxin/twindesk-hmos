// TwinDesk 协议栈 —— 设备身份层。
// 移植自原版 windows/main.js 的 loadDevice()（device.json 存 {id: randomUUID()}，name = os.hostname()）
// 与 windows/identity.js（主机角色的自签证书；主控链路不需要证书，故本移植只取身份 id/name）。
// 出处（MLA）：InukaAsith. "windows/main.js / windows/identity.js". TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
// 平台偏差（如实记录）：鸿蒙无 os.hostname() API，显示名改用 deviceInfo.productModel（设备型号），
// 首次生成后持久化，用户可在设置里改名（后续增强）。

import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Context } from '@kit.AbilityKit';

const DOMAIN: number = 0xFF00;
const STORE_NAME: string = 'td_identity';

export class TdDevice {
  id: string = '';
  name: string = '';
}

// 加载（首次则生成）设备身份：id = UUID，name = 设备型号。对应原版 loadDevice()。
export async function tdLoadIdentity(ctx: Context): Promise<TdDevice> {
  const dev: TdDevice = new TdDevice();
  try {
    const store: preferences.Preferences = preferences.getPreferencesSync(ctx, { name: STORE_NAME });
    let id: string = store.getSync('id', '') as string;
    if (!id) {
      id = util.generateRandomUUID(); // 原版 crypto.randomUUID()
      await store.put('id', id);
      await store.flush();
    }
    let name: string = store.getSync('name', '') as string;
    if (!name) {
      name = deviceInfo.productModel || 'HarmonyOS';
      await store.put('name', name);
      await store.flush();
    }
    dev.id = id;
    dev.name = name;
  } catch (e) {
    hilog.warn(DOMAIN, 'twindesk', `tdLoadIdentity: ${(e as Error).message}`);
    dev.id = 'unknown';
    dev.name = 'HarmonyOS';
  }
  return dev;
}