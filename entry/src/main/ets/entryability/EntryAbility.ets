import { abilityAccessCtrl, Want, UIAbility, AbilityConstant } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { emitter } from '@kit.BasicServicesKit';
import { TD_DEBUG_EVENT } from '../twdesk/DebugAction';

// TwinDesk 鸿蒙版入口 Ability。
// 薄壳：只做窗口初始化（全屏、沉浸、按形态保持方向）+ 加载 ArkWeb 页面。
// 全部界面 / 图标 / 功能都来自打包进 rawfile 的原版 TwinDesk web 前端（见 pages/Index.ets），
// 因此界面与原版桌面版 1:1 一致（移植要求 #2）。
const DOMAIN: number = 0xFF00;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'twindesk', 'onCreate');
    this.consumeDebugAction(want);
    // 申请 INTERNET / GET_NETWORK_INFO（已声明在 module.json5，普通权限自动授予）。
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      atManager.requestPermissionsFromUser(this.context, [
        'ohos.permission.INTERNET',
        'ohos.permission.GET_NETWORK_INFO',
      ]).catch((e: Error) => {
        hilog.warn(DOMAIN, 'twindesk', `permission: ${e && e.message ? e.message : String(e)}`);
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `atManager: ${(e as Error).message}`);
    }
  }

  // 调试触发通道（#30）：hdc shell aa start -a EntryAbility -b cn.shaliuxin.twindesk
  //   --ps tdAction mirrorOpen|mirrorClose
  // 冷启动参数走 AppStorage（Index 加载后消费），热启动（onNewWant）走 emitter 直达。
  private consumeDebugAction(want: Want): void {
    try {
      const params: Record<string, Object> | undefined = want.parameters;
      if (params) {
        const action = params['tdAction'];
        if (typeof action === 'string' && action.length > 0) {
          hilog.info(DOMAIN, 'twindesk', `[debug] want tdAction=${action}`);
          AppStorage.setOrCreate('tdDebugAction', action);
          const data: emitter.EventData = { data: { 'action': action } as Record<string, string> };
          emitter.emit(TD_DEBUG_EVENT, data);
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `[debug] consumeDebugAction: ${(e as Error).message}`);
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'twindesk', 'onNewWant');
    this.consumeDebugAction(want);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'twindesk', 'onWindowStageCreate');

    // 全屏沉浸：内容延伸到状态栏/导航栏之下（边缘到边缘），并让两条系统栏透明，
    // 让原版 web 界面铺满整屏——看起来是原生 App，而非“网页塞进浏览器”。
    const mainWindow = windowStage.getMainWindowSync();
    mainWindow.setWindowLayoutFullScreen(true).catch((e: Error) => {
      hilog.warn(DOMAIN, 'twindesk', `layoutFullScreen: ${e.message}`);
    });
    // 系统栏透明 + 深色内容色（与 web 前端协调），避免顶部/底部留白带。
    try {
      mainWindow.setWindowSystemBarEnable(['status', 'navigation']);
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#000000',
        navigationBarColor: '#00000000',
        navigationBarContentColor: '#000000',
      });
      hilog.info(DOMAIN, 'twindesk', 'system bars transparent (immersive)');
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `system bar: ${e && e.message ? e.message : String(e)}`);
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err && err.code) {
        hilog.error(DOMAIN, 'twindesk', `loadContent failed: ${err.code} ${err.message}`);
        return;
      }
      hilog.info(DOMAIN, 'twindesk', 'loadContent ok');
    });
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'twindesk', 'onForeground');
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'twindesk', 'onBackground');
  }
}
