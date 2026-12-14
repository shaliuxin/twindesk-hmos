// TwinDesk 鸿蒙版 — 远控输入注入模块（libtdinput.so，#33）。
//
// 用途：电脑侧 TwinDesk 镜像窗口（windows/phoneview.js + phoneview-renderer.js）捕获的
// 鼠标/滚轮事件经 ws 以 phone.in 消息发到本机，本模块用 OH_Input 鼠标事件注入把它们
// 应用到本机（2in1 折叠屏）。语义对应上游安卓版的「TwinDesk on the phone applies it
// itself」——权威出处：twindesk-src/shared/phoneinput.js:1-12 文件头注释：
//   phone.in {a:'d'|'m'|'u', x, y}          触摸 down/move/up（phone pixels）
//   phone.in {a:'s', x, y, h, v}             滚动（wheel steps，+ = 上/左）
//   phone.in {a:'k', d:0|1, k, m}            按键（Android keycode；映射未做，见 RemoteInput.ets）
//   phone.in {a:'z', x, y, from, to, vert}   捏合（未实现，仅记日志）
// 坐标空间 = 本机 PhoneShare.sendState 上报的 sw/sh（= display.width/height，vp 空间）。
//
// 注入实现严格沿用 rustdesk 已真机验证的模式
// （rustdesk/ohos-app/entry/src/main/cpp/ohos_abi.cpp:277-555）：
//   - since API 12 的基础鼠标/键盘 API（OH_Input_CreateMouseEvent 等）静态引用 +
//     链接 libohinput.so；本工程 compatibleSdkVersion=5.0.0(12)，满足。
//   - API 20 符号（OH_Input_RequestInjection / OH_Input_QueryAuthorizedStatus /
//     OH_Input_SetMouseEventGlobalX/Y / OH_Input_InjectMouseEventGlobal）用 dlsym
//     延迟绑定：静态引用会让 API 12-19 系统加载 .so 时解析失败（rustdesk 同教训，
//     ohos_abi.cpp:283-285、355-359）。
//   - InputLibHandle 用 dlopen("libohinput.so", RTLD_NOW|RTLD_LOCAL)：实测
//     dlsym(RTLD_DEFAULT) 查不到 libohinput 的导出（系统把它加载在局部符号作用域，
//     rustdesk ohos_abi.cpp:301-306），必须对库本身取 handler 再查。
//   - move 事件必须携带当前按住的键（g_pressed_button），否则系统当成「悬停」而不是
//     拖拽（rustdesk ohos_abi.cpp:465-467）。phone.in 的 'm' 消息不带按键状态，
//     由本模块自行跟踪（'d' 置位、'u' 清零）。
//   - 滚轮必须 BEGIN→UPDATE→END 成一组（系统按手势生命周期消费轴事件，只发 BEGIN
//     不会真正滚动；rustdesk ohos_abi.cpp:527-541）。
//   - 注入权限走运行时系统弹窗（OH_Input_RequestInjection，API 20+）；普通应用拿不到
//     ohos.permission.INJECT_INPUT_EVENT（system_basic + ACL），无需在 module.json5
//     声明任何权限。
//
// 导出（ArkTS 经 libtdinput.so）：
//   tdInputIs2in1() → boolean
//   tdInputRequestAuth() → number（0=进入授权流程或已授权；负数=失败，语义见 RemoteInput.ets）
//   tdInputQueryAuth() → number（0=未授权 1=授权中 2=已授权）
//   tdInputMouseMove(x, y) → number（OH_Input rc，0=成功）
//   tdInputMouseButton(button, down, x, y) → number
//   tdInputWheel(x, y, vertical, horizontal) → number
//   tdInputKey(keycode, down) → number（键盘注入能力已就绪；phone.in 'k' 的
//     Android keycode 映射未实现，当前 ArkTS 不调用）
//   tdInputCancel() → void
//   tdInputState() → JSON 字符串
#include <cstdint>
#include <cstring>
#include <ctime>
#include <dlfcn.h>
#include <mutex>
#include <string>

#include <napi/native_api.h>
#include <hilog/log.h>
#include <deviceinfo.h>
#include <multimodalinput/oh_input_manager.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xFF00
#define LOG_TAG "twindesk"

namespace {

// ---- 设备形态（rustdesk ohos_abi.cpp:57-69 同源：OH_GetDeviceType 返回
// "phone"/"tablet"/"2in1"/...，进程内常量，call_once 缓存）----
std::once_flag g_device_type_once;
int g_device_type = -1;

int ResolveDeviceType() {
  const char* t = OH_GetDeviceType();
  if (t == nullptr) {
    return 0;  // 拿不到就当手机，最保守
  }
  if (std::strcmp(t, "2in1") == 0) {
    return 2;
  }
  if (std::strcmp(t, "tablet") == 0) {
    return 1;
  }
  return 0;
}

bool Is2in1() {
  std::call_once(g_device_type_once, [] { g_device_type = ResolveDeviceType(); });
  return g_device_type == 2;
}

// ---- libohinput 句柄（dlsym 延迟绑定的前提；rustdesk ohos_abi.cpp:307-315）----
void* InputLibHandle() {
  static void* h = dlopen("libohinput.so", RTLD_NOW | RTLD_LOCAL);
  if (h == nullptr) {
    const char* err = dlerror();
    OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                 "dlopen libohinput.so failed: %{public}s", err ? err : "?");
  }
  return h;
}

// ---- API 20 符号（dlsym 延迟绑定）----
std::atomic<int32_t> g_inject_auth{0};  // 0=未授权 1=授权中 2=已授权（系统回调可能任意线程写）

void OnInjectAuthorized(int32_t status) {
  g_inject_auth.store(status, std::memory_order_release);
  OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG,
               "inject authorize status -> %{public}d", status);
}

typedef int32_t (*FnRequestInjection)(void (*)(int32_t));
typedef int32_t (*FnQueryAuthorized)(int32_t*);
typedef void (*FnSetGlobalX)(struct Input_MouseEvent*, int32_t);
typedef void (*FnSetGlobalY)(struct Input_MouseEvent*, int32_t);
typedef int32_t (*FnInjectGlobal)(const struct Input_MouseEvent*);

struct Api20 {
  FnRequestInjection request = nullptr;
  FnQueryAuthorized query = nullptr;
  FnSetGlobalX setX = nullptr;
  FnSetGlobalY setY = nullptr;
  FnInjectGlobal inject = nullptr;
  bool globalOk = false;
};

Api20 ResolveApi20() {
  static Api20 a = []() -> Api20 {
    Api20 r;
    void* h = InputLibHandle();
    if (h == nullptr) {
      return r;
    }
    r.request = reinterpret_cast<FnRequestInjection>(dlsym(h, "OH_Input_RequestInjection"));
    r.query = reinterpret_cast<FnQueryAuthorized>(dlsym(h, "OH_Input_QueryAuthorizedStatus"));
    r.setX = reinterpret_cast<FnSetGlobalX>(dlsym(h, "OH_Input_SetMouseEventGlobalX"));
    r.setY = reinterpret_cast<FnSetGlobalY>(dlsym(h, "OH_Input_SetMouseEventGlobalY"));
    r.inject = reinterpret_cast<FnInjectGlobal>(dlsym(h, "OH_Input_InjectMouseEventGlobal"));
    r.globalOk = r.setX != nullptr && r.setY != nullptr && r.inject != nullptr;
    if (r.request == nullptr || r.query == nullptr) {
      OH_LOG_Print(LOG_APP, LOG_WARN, LOG_DOMAIN, LOG_TAG,
                   "injection auth API not found (system < API 20?): request=%{public}p query=%{public}p",
                   reinterpret_cast<void*>(r.request), reinterpret_cast<void*>(r.query));
    }
    return r;
  }();
  return a;
}

int64_t NowMicros() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<int64_t>(ts.tv_sec) * 1000000 + ts.tv_nsec / 1000;
}

// ---- 按住的鼠标键（rustdesk ohos_abi.cpp:465-467：拖动要靠移动事件带按键，
// 只发 BUTTON_DOWN 再发不带 button 的 MOVE，系统会当成「悬停」而不是拖拽）----
std::atomic<int32_t> g_pressed_button{-1};

// ---- 注入统计 + 节流日志（rc 非 0 立刻可见，0 按 1/50 采样留痕）----
std::atomic<int64_t> g_moves{0};
std::atomic<int64_t> g_buttons{0};
std::atomic<int64_t> g_wheels{0};
std::atomic<int64_t> g_keys{0};
std::atomic<int64_t> g_errs{0};
std::atomic<int64_t> g_seq{0};

void LogInjectResult(const char* what, int32_t rc, int32_t x, int32_t y) {
  int64_t n = g_seq.fetch_add(1, std::memory_order_relaxed);
  if (rc != 0 || n % 50 == 0) {
    OH_LOG_Print(LOG_APP, rc != 0 ? LOG_ERROR : LOG_INFO, LOG_DOMAIN, LOG_TAG,
                 "inject %{public}s #%{public}lld rc=%{public}d xy=%{public}d,%{public}d",
                 what, static_cast<long long>(n), rc, x, y);
  }
  if (rc != 0) {
    g_errs.fetch_add(1, std::memory_order_relaxed);
  }
}

// ---- 坐标注入（Global 可用时同设 display 与 global 坐标——API 20 的 Global 注入按
// 全局坐标校验，不设会被当作无效值返回 401；缺失回退 since 12 的 display 注入，
// 单屏设备全局坐标 == 屏幕坐标，rustdesk ohos_abi.cpp:395-410）----
int32_t InjectMouseEventCompat(struct Input_MouseEvent* ev, int32_t x, int32_t y) {
  const Api20 a = ResolveApi20();
  OH_Input_SetMouseEventDisplayX(ev, x);
  OH_Input_SetMouseEventDisplayY(ev, y);
  if (a.globalOk) {
    a.setX(ev, x);
    a.setY(ev, y);
    return a.inject(ev);
  }
  return OH_Input_InjectMouseEvent(ev);
}

// ---- 单发一个轴事件（rustdesk ohos_abi.cpp:506-525 InjectAxisStep）----
int32_t InjectAxisStep(int32_t action, int32_t x, int32_t y, int32_t axisType, float value) {
  struct Input_MouseEvent* ev = OH_Input_CreateMouseEvent();
  if (ev == nullptr) {
    return -1;
  }
  OH_Input_SetMouseEventAction(ev, action);
  OH_Input_SetMouseEventAxisType(ev, axisType);
  OH_Input_SetMouseEventAxisValue(ev, value);
  OH_Input_SetMouseEventActionTime(ev, NowMicros());
  int32_t rc = InjectMouseEventCompat(ev, x, y);
  OH_Input_DestroyMouseEvent(&ev);
  return rc;
}

// ---- NAPI 参数助手 ----
napi_value NapiInt32(napi_env env, int32_t v) {
  napi_value out;
  napi_create_int32(env, v, &out);
  return out;
}

napi_value NapiBoolean(napi_env env, bool v) {
  napi_value out;
  napi_get_boolean(env, v, &out);
  return out;
}

// 读前 N 个 int32 参数（缺失补 0；类型不符补 0）。
size_t ReadInt32Args(napi_env env, napi_callback_info info, int32_t* out, size_t max) {
  size_t argc = max;
  napi_value argv[8];
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok) {
    return 0;
  }
  size_t n = argc < max ? argc : max;
  for (size_t i = 0; i < n; i++) {
    int32_t v = 0;
    if (napi_get_value_int32(env, argv[i], &v) != napi_ok) {
      v = 0;
    }
    out[i] = v;
  }
  return n;
}

// ---- 导出实现 ----

napi_value JsIs2in1(napi_env env, napi_callback_info info) {
  return NapiBoolean(env, Is2in1());
}

// 触发系统注入授权弹窗。返回：0=已进入授权流程或已授权；-1=非 2in1；-2=系统无
// RequestInjection 符号（< API 20）；-3=授权给了别的应用；其它=系统错误码。
// （rustdesk ohos_abi.cpp:414-446 同语义，rc 码 3900005/3900007/3900008 为系统注入权限码）
napi_value JsRequestAuth(napi_env env, napi_callback_info info) {
  if (!Is2in1()) {
    return NapiInt32(env, -1);
  }
  const Api20 a = ResolveApi20();
  if (a.request == nullptr) {
    return NapiInt32(env, -2);
  }
  int32_t rc = a.request(OnInjectAuthorized);
  switch (rc) {
    case 0:  // INPUT_SUCCESS：等待用户在弹窗上确认
      g_inject_auth.store(1);
      return NapiInt32(env, 0);
    case 3900007:  // 已授权
      g_inject_auth.store(2);
      return NapiInt32(env, 0);
    case 3900005:  // 正在授权中
      g_inject_auth.store(1);
      return NapiInt32(env, 0);
    case 3900008:  // 授权给了别的应用
      g_inject_auth.store(0);
      return NapiInt32(env, -3);
    default:
      OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                   "request injection failed rc=%{public}d", rc);
      return NapiInt32(env, rc);
  }
}

napi_value JsQueryAuth(napi_env env, napi_callback_info info) {
  const Api20 a = ResolveApi20();
  if (a.query != nullptr) {
    int32_t status = 0;
    if (a.query(&status) == 0) {
      g_inject_auth.store(status);
    }
  }
  return NapiInt32(env, g_inject_auth.load());
}

// 鼠标移动：phone.in {a:'m'}。MOVE 事件带当前按住的键（拖拽语义）。
napi_value JsMouseMove(napi_env env, napi_callback_info info) {
  int32_t args[2] = {0, 0};
  ReadInt32Args(env, info, args, 2);
  const int32_t x = args[0] < 0 ? 0 : args[0];
  const int32_t y = args[1] < 0 ? 0 : args[1];
  struct Input_MouseEvent* ev = OH_Input_CreateMouseEvent();
  if (ev == nullptr) {
    return NapiInt32(env, -1);
  }
  OH_Input_SetMouseEventAction(ev, MOUSE_ACTION_MOVE);
  const int32_t pressed = g_pressed_button.load(std::memory_order_relaxed);
  if (pressed >= 0) {
    OH_Input_SetMouseEventButton(ev, pressed);
  }
  OH_Input_SetMouseEventActionTime(ev, NowMicros());
  const int32_t rc = InjectMouseEventCompat(ev, x, y);
  OH_Input_DestroyMouseEvent(&ev);
  g_moves.fetch_add(1, std::memory_order_relaxed);
  LogInjectResult("move", rc, x, y);
  return NapiInt32(env, rc);
}

// 鼠标按键：phone.in {a:'d'|'u'}。button：-1→夹到 0（左键）；down：非 0=按下。
napi_value JsMouseButton(napi_env env, napi_callback_info info) {
  int32_t args[4] = {0, 0, 0, 0};  // button, down, x, y
  ReadInt32Args(env, info, args, 4);
  int32_t button = args[0] < 0 ? 0 : args[0];
  const int32_t x = args[2] < 0 ? 0 : args[2];
  const int32_t y = args[3] < 0 ? 0 : args[3];
  struct Input_MouseEvent* ev = OH_Input_CreateMouseEvent();
  if (ev == nullptr) {
    return NapiInt32(env, -1);
  }
  OH_Input_SetMouseEventAction(ev, args[1] != 0 ? MOUSE_ACTION_BUTTON_DOWN : MOUSE_ACTION_BUTTON_UP);
  OH_Input_SetMouseEventButton(ev, button);
  OH_Input_SetMouseEventActionTime(ev, NowMicros());
  const int32_t rc = InjectMouseEventCompat(ev, x, y);
  OH_Input_DestroyMouseEvent(&ev);
  g_pressed_button.store(args[1] != 0 ? button : -1, std::memory_order_relaxed);
  g_buttons.fetch_add(1, std::memory_order_relaxed);
  LogInjectResult(args[1] != 0 ? "button-down" : "button-up", rc, x, y);
  return NapiInt32(env, rc);
}

// 滚轮：phone.in {a:'s', h, v}（wheel steps，+ = 上/左）。垂直与水平各一组
// BEGIN→UPDATE→END（系统按手势生命周期消费轴事件）。轴值直接透传 steps，
// 真实手感（每 step 滚动量）真机验证后如有偏差再调缩放。
napi_value JsWheel(napi_env env, napi_callback_info info) {
  int32_t args[4] = {0, 0, 0, 0};  // x, y, vertical, horizontal
  ReadInt32Args(env, info, args, 4);
  const int32_t x = args[0] < 0 ? 0 : args[0];
  const int32_t y = args[1] < 0 ? 0 : args[1];
  const float v = static_cast<float>(args[2]);
  const float h = static_cast<float>(args[3]);
  int32_t rc = 0;
  if (v != 0.0f) {
    rc = InjectAxisStep(MOUSE_ACTION_AXIS_BEGIN, x, y, MOUSE_AXIS_SCROLL_VERTICAL, v);
    if (rc == 0) {
      rc = InjectAxisStep(MOUSE_ACTION_AXIS_UPDATE, x, y, MOUSE_AXIS_SCROLL_VERTICAL, v);
    }
    InjectAxisStep(MOUSE_ACTION_AXIS_END, x, y, MOUSE_AXIS_SCROLL_VERTICAL, 0.0f);
  }
  if (h != 0.0f) {
    int32_t rc2 = InjectAxisStep(MOUSE_ACTION_AXIS_BEGIN, x, y, MOUSE_AXIS_SCROLL_HORIZONTAL, h);
    if (rc2 == 0) {
      rc2 = InjectAxisStep(MOUSE_ACTION_AXIS_UPDATE, x, y, MOUSE_AXIS_SCROLL_HORIZONTAL, h);
    }
    InjectAxisStep(MOUSE_ACTION_AXIS_END, x, y, MOUSE_AXIS_SCROLL_HORIZONTAL, 0.0f);
    if (rc == 0) {
      rc = rc2;
    }
  }
  g_wheels.fetch_add(1, std::memory_order_relaxed);
  LogInjectResult("wheel", rc, x, y);
  return NapiInt32(env, rc);
}

// 键盘（能力就绪；phone.in 'k' 的 Android keycode 映射未实现，当前 ArkTS 不调用）。
// OHOS 键码体系与 Android AKEYCODE 的对应关系需真机验证后再决定 'k' 接线。
napi_value JsKey(napi_env env, napi_callback_info info) {
  int32_t args[2] = {0, 0};  // keycode, down
  ReadInt32Args(env, info, args, 2);
  struct Input_KeyEvent* ev = OH_Input_CreateKeyEvent();
  if (ev == nullptr) {
    return NapiInt32(env, -1);
  }
  OH_Input_SetKeyEventKeyCode(ev, args[0]);
  OH_Input_SetKeyEventAction(ev, args[1] != 0 ? KEY_ACTION_DOWN : KEY_ACTION_UP);
  OH_Input_SetKeyEventActionTime(ev, NowMicros());
  const int32_t rc = OH_Input_InjectKeyEvent(ev);
  OH_Input_DestroyKeyEvent(&ev);
  g_keys.fetch_add(1, std::memory_order_relaxed);
  LogInjectResult(args[1] != 0 ? "key-down" : "key-up", rc, args[0], 0);
  return NapiInt32(env, rc);
}

napi_value JsCancel(napi_env env, napi_callback_info info) {
  OH_Input_CancelInjection();
  g_inject_auth.store(0);
  g_pressed_button.store(-1, std::memory_order_relaxed);
  OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG, "injection cancelled");
  napi_value undef;
  napi_get_undefined(env, &undef);
  return undef;
}

napi_value JsState(napi_env env, napi_callback_info info) {
  const Api20 a = ResolveApi20();
  std::string json;
  json = "{\"is2in1\":";
  json += Is2in1() ? "true" : "false";
  json += ",\"auth\":" + std::to_string(g_inject_auth.load());
  json += ",\"libOk\":";
  json += (InputLibHandle() != nullptr) ? "true" : "false";
  json += ",\"requestSym\":";
  json += (a.request != nullptr) ? "true" : "false";
  json += ",\"querySym\":";
  json += (a.query != nullptr) ? "true" : "false";
  json += ",\"globalSym\":";
  json += a.globalOk ? "true" : "false";
  json += ",\"moves\":" + std::to_string(g_moves.load());
  json += ",\"buttons\":" + std::to_string(g_buttons.load());
  json += ",\"wheels\":" + std::to_string(g_wheels.load());
  json += ",\"keys\":" + std::to_string(g_keys.load());
  json += ",\"errs\":" + std::to_string(g_errs.load());
  json += ",\"pressedButton\":" + std::to_string(g_pressed_button.load());
  json += "}";
  napi_value out;
  napi_create_string_utf8(env, json.c_str(), NAPI_AUTO_LENGTH, &out);
  return out;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"tdInputIs2in1", nullptr, JsIs2in1, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputRequestAuth", nullptr, JsRequestAuth, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputQueryAuth", nullptr, JsQueryAuth, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputMouseMove", nullptr, JsMouseMove, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputMouseButton", nullptr, JsMouseButton, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputWheel", nullptr, JsWheel, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputKey", nullptr, JsKey, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputCancel", nullptr, JsCancel, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdInputState", nullptr, JsState, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

}  // namespace

extern "C" __attribute__((constructor)) void RegisterTdInput() {
  // 静态注册（napi 模块标准入口；与 td_mirror.cpp 同模式）
  static napi_module mod = {
      .nm_version = 1,
      .nm_flags = 0,
      .nm_filename = nullptr,
      .nm_register_func = Init,
      .nm_modname = "tdinput",
      .nm_priv = nullptr,
      .reserved = {nullptr},
  };
  napi_module_register(&mod);
}