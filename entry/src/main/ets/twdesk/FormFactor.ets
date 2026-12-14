// FormFactor.ets — 设备形态检测（#37-P0）。
//
// 规则移植自 PhotoCraft 鸿蒙移植的 native/rust/src/form_factor.rs（84 行，
// 0001-hmos-dual-abi-and-device-form.patch:275-360，2026-12-12 逐行核实），
// 同时是 craft-鸿蒙移植通用检查清单.md §2.2「手机/PC 设备形态」的强制条款：
//
//   1. 宽度断点跟 ArkUI 一致：<600vp = Compact，600–840vp = Medium，≥840vp = Expanded。
//   2. 设备类型优先于宽度：phone 恒为 Compact（手机横屏窗口很宽仍是手机，
//      form_factor.rs:346-351 注释原话 "the device type wins over the width"）。
//   3. 2in1/pc/tv 归 Desktop 因子、按宽度分级；未知 deviceType 仅按宽度分级。
//   4. 宽度非法（NaN/≤0）按 Expanded 兜底（form_factor.rs:327-330）。
//
// TwinDesk 的用法（Index.ets 形态路由）：Compact → 手机端界面（移植自上游
// android/ Compose UI，#37-P1）；其余 → 现有桌面 Web 界面（windows/app.html）。
// 2in1 上窗口拖到 <600vp 也会切到 Compact，即「PC/手机界面自由切换」。

export enum WidthClass {
  /** 窄于 600vp：手机竖屏，或 2in1 窗口拖小。 */
  Compact = 0,
  /** 600–840vp：手机横屏或小平板窗口。 */
  Medium = 1,
  /** 宽于 840vp：平板或 2in1 窗口。 */
  Expanded = 2
}

export enum FormFactorType {
  Phone = 0,
  Tablet = 1,
  Desktop = 2,
  /** deviceType 缺失或不认识：仅按宽度分级兜底。 */
  Unknown = 3
}

/** 纯宽度分级（form_factor.rs::from_width）。widthVp 非法时返回 Expanded。 */
export function fromWidth(widthVp: number): WidthClass {
  if (!Number.isFinite(widthVp) || widthVp <= 0) {
    return WidthClass.Expanded;
  }
  if (widthVp < 600) {
    return WidthClass.Compact;
  }
  if (widthVp < 840) {
    return WidthClass.Medium;
  }
  return WidthClass.Expanded;
}

/** deviceType 字符串 → 形态因子（form_factor.rs::Form::new 的 match 臂）。 */
export function formFactorOf(deviceType: string): FormFactorType {
  if (deviceType === 'phone') {
    return FormFactorType.Phone;
  }
  if (deviceType === 'tablet') {
    return FormFactorType.Tablet;
  }
  if (deviceType === '2in1' || deviceType === 'pc' || deviceType === 'tv') {
    return FormFactorType.Desktop;
  }
  return FormFactorType.Unknown;
}

/**
 * 最终宽度分级：设备类型优先于宽度。
 * phone → 恒 Compact；其余按 fromWidth。这是 craft 规则的核心（清单 §2.2：
 * 「设备类型优先于宽度（处理"手机横屏窗口很宽仍是手机"）」）。
 */
export function widthClassOf(deviceType: string, widthVp: number): WidthClass {
  if (formFactorOf(deviceType) === FormFactorType.Phone) {
    return WidthClass.Compact;
  }
  return fromWidth(widthVp);
}

/** 是否手机形态（紧凑布局）：手机端界面入口的判据。 */
export function isCompact(deviceType: string, widthVp: number): boolean {
  return widthClassOf(deviceType, widthVp) === WidthClass.Compact;
}