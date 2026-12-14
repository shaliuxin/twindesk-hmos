cmake_minimum_required(VERSION 3.13)
project(td_mirror)

# TwinDesk 鸿蒙版手机镜像视频管线（#30）：OH_AVScreenCapture ENCODED_STREAM 截屏 →
# scrcpy 包格式打包 → base64 队列，ArkTS 轮询后 HTTPS POST 到桌面会话端口。
# 库名与 sysroot/usr/lib/aarch64-linux-ohos/ 实名一致（2026-12-08 核对）：
#   libnative_avscreen_capture.so / libnative_buffer.so / libace_napi.z.so / libhilog_ndk.z.so
set(NATIVE_ROOT ${CMAKE_CURRENT_SOURCE_DIR})
include_directories(${NATIVE_ROOT})

# 目标名必须是 tdmirror（产物 libtdmirror.so），与 ArkTS `import ... from 'libtdmirror.so'`
# 及 types/libtdmirror/oh-package.json5 的 name 一致；带下划线的 td_mirror 会导致
# ArkCompiler 运行期报 "does not provide an export name 'tdMirrorStart'"（2026-12-10 实撞）。
add_library(tdmirror SHARED td_mirror.cpp)

target_link_libraries(tdmirror PUBLIC
  libace_napi.z.so
  libhilog_ndk.z.so
  libnative_avscreen_capture.so
  libnative_buffer.so
  libnative_media_core.so
  libnative_media_venc.so
  libnative_media_codecbase.so
  libnative_window.so
)

# 远控输入注入模块（#33）：phone.in（PC→折叠屏）→ OH_Input 鼠标事件注入。
# libohinput.so 是系统输入注入库（sysroot/usr/lib/aarch64-linux-ohos/ 实名一致）：
# since API 12 的基础鼠标/键盘 API 静态引用（compatibleSdkVersion=5.0.0(12) 满足），
# API 20 符号（RequestInjection/QueryAuthorizedStatus/Global 三件套）dlsym 延迟绑定
# （静态引用会让 API 12-19 系统加载 .so 时解析失败，见 td_input.cpp 头注释）。
add_library(tdinput SHARED td_input.cpp)

target_link_libraries(tdinput PUBLIC
  libace_napi.z.so
  libhilog_ndk.z.so
  libohinput.so
  libdeviceinfo_ndk.z.so
)