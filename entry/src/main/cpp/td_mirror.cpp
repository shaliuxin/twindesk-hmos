// TwinDesk 鸿蒙版 — 手机镜像视频管线（#30）。
//
// 协议对照（字节级实证，2026-12-08）：
//   发送侧权威 = TwinDesk/android/.../Mirror.kt（scrcpy 包格式 companion 函数 322-330 行）；
//   接收侧权威 = twindesk-src/shared/nativescreen.js（_stream 解析器：h[0]&0x80 会话包、
//   readBigUInt64BE ptsFlags、readUInt32BE(8) size）。
//   安卓 MediaCodec 输出**原样直通**（Mirror.kt drain() 258-276：无 Annex B 转换），
//   桌面 WebCodecs 已验证接受 → 本模块同样直通，不做格式转换，只扫描 NAL 定 flags。
//
// 截屏方案（2026-12-10 真机改定，MateBook Fold API 26 实证）：
//   dataType=OH_ENCODED_STREAM 路径在本机 Init 即报 OPERATE_NOT_PERMIT(2)，不可用
//   （策略 API 已按 FAQ 补齐仍复现；公开示例无一使用 ENCODED_STREAM）。
//   官方 FAQ（faqs-media-42「屏幕录制如何实时获取原始视频数据与编码视频码流数据」）的
//   编码码流路径 = VideoEncoder Surface 模式：
//     OH_VideoEncoder_CreateByMime("video/avc") → Configure(W/H/NV12/bitrate/fps)
//     → GetSurface → RegisterCallback → Prepare → Start
//     → 截屏 Init(dataType=OH_ORIGINAL_STREAM, videoSource=RGBA)
//     → OH_AVScreenCapture_StartScreenCaptureWithSurface(capture, encoderSurface)
//     → 编码器 OnNewOutputBuffer 回调出 H.264 → scanNals 定 flags → 入队。
//   用户同意弹窗由系统机制触发（PC/2in1 HOME_SCREEN 模式弹隐私保护弹窗）。
//
// 帧尺寸语义：OH_AVBuffer_GetBufferAttr → OH_AVCodecBufferAttr{pts(µs),size,offset,flags}
//   直接给出编码帧字节数（前几帧全部 hilog 探测记录，真机验证）。
//
// flags 语义（Mirror.kt framePacket 325-330）：u64 BE，低 61 位 = pts µs，
//   bit62 = config（SPS/PPS），bit61 = key（关键帧）。
// 背压语义（Mirror.kt put() 279-288）：队列超 3MB 时丢弃非关键帧，关键帧到达即恢复。
//
// 导出（ArkTS 经 libtdmirror.so）：
//   tdMirrorStart(width, height, bitrate, fps) → JSON 字符串结果
//   tdMirrorStop() → void
//   tdMirrorPoll() → base64( sessionPacket + 若干 framePacket )，空串 = 无数据
//   tdMirrorState() → JSON 字符串（运行状态 + 探测记录）
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <vector>

#include <napi/native_api.h>
#include <hilog/log.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avbuffer_info.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avcodec_videoencoder.h>
#include <multimedia/player_framework/native_averrors.h>
#include <multimedia/player_framework/native_avformat.h>
#include <multimedia/player_framework/native_avscreen_capture.h>
#include <multimedia/player_framework/native_avscreen_capture_base.h>
#include <multimedia/player_framework/native_avscreen_capture_errors.h>
#include <native_buffer/native_buffer.h>
#include <native_window/external_window.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xFF00
#define LOG_TAG "twindesk"

namespace {

constexpr int64_t kMaxQueued = 3LL * 1024 * 1024;  // Mirror.kt MAX_QUEUED 同值
constexpr size_t kPollCapBytes = 1024 * 1024;       // 单次 poll 上限 1MB（250ms 轮询 → ≥4MB/s 吞吐）

struct MirrorState {
  struct OH_AVScreenCapture *capture = nullptr;
  OH_AVCodec *encoder = nullptr;         // Surface 模式视频编码器（video/avc）
  OHNativeWindow *encWindow = nullptr;   // 编码器 Surface 输入（交 StartScreenCaptureWithSurface）
  bool encStarted = false;               // 编码器已 Start（Stop 时据此决定是否 Flush/Stop）
  uint64_t synthIdx = 0;                 // pts 兜底合成帧号（attr.pts 无效时按 30fps 间隔）
  bool alive = false;              // Start 成功后为 true；Stop 置 false（回调竞态防护）
  int32_t width = 0;              // 请求的编码宽（= session packet 上报值）
  int32_t height = 0;
  bool sessionSent = false;        // session packet 已随本流的第一个 poll payload 发出
                                   // （对齐安卓 Mirror.kt:221：一条流只发一次；每 poll 都发会让
                                   //  桌面端每秒多次 'size' 事件 → _fit/setAspectRatio 棘轮 → 窗口渐缩）
  std::mutex mtx;
  std::deque<std::vector<uint8_t>> queue;  // 完整 framePacket（12B 头 + 数据）
  int64_t queuedBytes = 0;
  uint64_t framesTotal = 0;       // 编码器产出的帧数（含被背压丢弃的）
  uint64_t framesQueued = 0;      // 实际入队帧数
  uint64_t framesDropped = 0;     // 背压丢弃帧数
  int64_t firstPtsUs = -1;        // 首帧 pts（探测：attr.pts 是否可用）
  bool dropping = false;          // Mirror.kt put() 背压标志
  // 探测记录（tdMirrorState 暴露）
  int32_t probeBufW = 0, probeBufH = 0, probeStride = 0, probeFmt = 0;
  int probeFrames = 0;            // 已探测帧数（前 3 帧详录）
  std::string firstBytesHex;      // 首帧前 16 字节（判定 Annex B / AVCC）
  std::string lastErr;
  int64_t stateCode = -1;         // 截屏状态回调最近值（0=STARTED,1=CANCELED）
};

MirrorState g;

std::string hex16(const uint8_t *p, size_t n) {
  static const char *kHex = "0123456789abcdef";
  std::string out;
  for (size_t i = 0; i < n && i < 16; ++i) {
    out += kHex[(p[i] >> 4) & 0xF];
    out += kHex[p[i] & 0xF];
  }
  return out;
}

std::string errName(OH_AVSCREEN_CAPTURE_ErrCode c) {
  return "code=" + std::to_string(static_cast<int>(c));
}

// NAL 扫描：输出 {hasConfig(7/8), hasIdr(5)}。data 为完整一帧（格式直通，不转换）。
// Annex B：扫描 start code（00 00 01 / 00 00 00 01），nal_type = start code 后首字节 & 0x1F。
// AVCC：首 4 字节 BE = 首 NAL 长度；逐 NAL 读长度前缀，nal_type = NAL 首字节 & 0x1F。
// 判定失败按 Annex B 尽力扫描（只影响 flags，不影响数据直通）。
void scanNals(const uint8_t *d, size_t n, bool &hasConfig, bool &hasIdr) {
  hasConfig = false;
  hasIdr = false;
  if (n < 8) return;
  const bool annexb = (d[0] == 0 && d[1] == 0 && (d[2] == 1 || (d[2] == 0 && d[3] == 1)));
  if (annexb) {
    size_t i = 0;
    while (i + 3 < n) {
      bool three = false;
      if (i + 4 <= n && d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 0 && d[i + 3] == 1) {
        three = false;
        if (i + 4 < n) {
          uint8_t t = d[i + 4] & 0x1F;
          if (t == 7 || t == 8) hasConfig = true;
          if (t == 5) hasIdr = true;
        }
        i += 4;
        continue;
      }
      if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) {
        three = true;
        if (i + 3 < n) {
          uint8_t t = d[i + 3] & 0x1F;
          if (t == 7 || t == 8) hasConfig = true;
          if (t == 5) hasIdr = true;
        }
        i += 3;
        continue;
      }
      (void)three;
      ++i;
    }
    return;
  }
  // AVCC（长度前缀）猜测：首 4 字节 BE 应为合理 NAL 长度
  uint32_t firstLen = (static_cast<uint32_t>(d[0]) << 24) | (static_cast<uint32_t>(d[1]) << 16) |
                      (static_cast<uint32_t>(d[2]) << 8) | static_cast<uint32_t>(d[3]);
  if (firstLen >= 4 && static_cast<size_t>(firstLen) + 4 <= n) {
    size_t off = 4;
    while (off + 4 <= n) {
      uint32_t len = (static_cast<uint32_t>(d[off]) << 24) | (static_cast<uint32_t>(d[off + 1]) << 16) |
                     (static_cast<uint32_t>(d[off + 2]) << 8) | static_cast<uint32_t>(d[off + 3]);
      if (len == 0 || static_cast<size_t>(len) + 4 > n - off) break;
      uint8_t t = d[off + 4] & 0x1F;
      if (t == 7 || t == 8) hasConfig = true;
      if (t == 5) hasIdr = true;
      off += 4 + len;
    }
  }
}

// framePacket（Mirror.kt 325-330）：u64 BE flags（低61=ptsµs，bit62=config，bit61=key）
// + u32 BE size + 数据原样。
void pushFrame(int64_t ptsUs, bool config, bool key, const uint8_t *data, size_t n) {
  uint64_t flags = static_cast<uint64_t>(ptsUs > 0 ? ptsUs : 0) & ((1ULL << 61) - 1);
  if (config) flags |= (1ULL << 62);
  if (key) flags |= (1ULL << 61);
  std::vector<uint8_t> pkt(12 + n);
  for (int i = 0; i < 8; ++i) pkt[static_cast<size_t>(i)] = static_cast<uint8_t>((flags >> (56 - 8 * i)) & 0xFF);
  pkt[8] = static_cast<uint8_t>((n >> 24) & 0xFF);
  pkt[9] = static_cast<uint8_t>((n >> 16) & 0xFF);
  pkt[10] = static_cast<uint8_t>((n >> 8) & 0xFF);
  pkt[11] = static_cast<uint8_t>(n & 0xFF);
  if (n) memcpy(pkt.data() + 12, data, n);

  std::lock_guard<std::mutex> lk(g.mtx);
  if (!g.alive) return;
  g.framesTotal++;
  // Mirror.kt put() 背压：超限丢非关键帧，关键帧恢复。
  if (g.queuedBytes > kMaxQueued && !(config || key)) {
    g.framesDropped++;
    g.dropping = true;
    return;
  }
  if (config || key) g.dropping = false;
  g.queuedBytes += static_cast<int64_t>(pkt.size());
  g.framesQueued++;
  g.queue.push_back(std::move(pkt));
}

// ---- 共享帧处理（截屏 Buffer 回调 / 编码器输出回调共用）----
// data/n = 编码帧数据（attr.offset/size）；attrFlags = OH_AVCodecBufferAttr.flags；
// cbTsNs = 回调时间戳 ns（attr.pts 无效时的次级兜底）；probeBuf = 探测用 NativeBuffer 来源。
void handleFrame(const uint8_t *data, size_t n, int64_t attrPts, int64_t attrFlags,
                 int64_t cbTsNs, OH_AVBuffer *probeBuf) {
  // 实测（HPR-W72 / API 26 编码器）：attr.pts 单位是 ns——相邻帧 pts 差 15,381,250，
  // 而 60fps 帧间隔应约 16.7ms（回调墙钟间隔 8ms 量级吻合）；协议与 WebCodecs 约定 µs
  // （安卓版 MediaCodec BufferInfo.timeUs 即 µs，桌面 phoneview-renderer.js 直接把它当
  // EncodedVideoChunk.timestamp 用），故一律 ÷1000 归一到 µs。cbTsNs 本就是 ns。
  const int64_t ptsUs0 = attrPts > 0 ? attrPts / 1000 : (cbTsNs > 0 ? cbTsNs / 1000 : 0);
  {
    std::lock_guard<std::mutex> lk(g.mtx);
    if (g.firstPtsUs < 0 && attrPts > 0) g.firstPtsUs = attrPts;
    if (g.probeFrames < 3) {
      g.probeFrames++;
      if (probeBuf) {
        OH_NativeBuffer *nb = OH_AVBuffer_GetNativeBuffer(probeBuf);
        OH_NativeBuffer_Config cfg;
        memset(&cfg, 0, sizeof(cfg));
        if (nb) {
          OH_NativeBuffer_GetConfig(nb, &cfg); // 返回 void（头文件 217 行）
          g.probeBufW = static_cast<int32_t>(cfg.width);
          g.probeBufH = static_cast<int32_t>(cfg.height);
          g.probeStride = static_cast<int32_t>(cfg.stride);
          g.probeFmt = static_cast<int32_t>(cfg.format);
        }
      }
      if (g.firstBytesHex.empty()) g.firstBytesHex = hex16(data, n);
      OH_LOG_INFO(LOG_APP,
                  "[mirror] frame#%{public}d size=%{public}zu attrFlags=%{public}lld "
                  "attrPts=%{public}lld ptsUs=%{public}lld cbTsNs=%{public}lld "
                  "bufCfg(w=%{public}d h=%{public}d stride=%{public}d fmt=%{public}d) "
                  "first=%{public}s",
                  g.probeFrames, n, static_cast<long long>(attrFlags),
                  static_cast<long long>(attrPts), static_cast<long long>(ptsUs0),
                  static_cast<long long>(cbTsNs),
                  g.probeBufW, g.probeBufH, g.probeStride, g.probeFmt, g.firstBytesHex.c_str());
    }
  }

  bool hasConfig = false, hasIdr = false;
  scanNals(data, n, hasConfig, hasIdr);
  // config：NAL 扫描命中 SPS/PPS，或 codec 标记 CODEC_DATA(1<<3)；key：IDR(5) 或 SYNC_FRAME(1<<1)。
  bool config = hasConfig || ((attrFlags & (1 << 3)) != 0);
  bool key = hasIdr || ((attrFlags & (1 << 1)) != 0);
  int64_t ptsUs = ptsUs0;
  if (ptsUs <= 0) {
    // pts 兜底：按 30fps 间隔合成（桌面解析器仅读取 pts，合成值保证单调递增）。
    std::lock_guard<std::mutex> lk(g.mtx);
    ptsUs = static_cast<int64_t>(g.synthIdx++) * 33333;
  }
  pushFrame(ptsUs, config, key, data, n);
}

// 截屏数据回调（Buffer 模式路径；Surface 模式下视频不经此处，保留作诊断）。
void onVideoBuffer(struct OH_AVScreenCapture * /*capture*/, OH_AVBuffer *buf,
                   OH_AVScreenCaptureBufferType type, int64_t timestamp, void * /*userData*/) {
  if (!g.alive || type != OH_SCREEN_CAPTURE_BUFFERTYPE_VIDEO || !buf) return;
  OH_AVCodecBufferAttr attr;
  memset(&attr, 0, sizeof(attr));
  OH_AVErrCode e = OH_AVBuffer_GetBufferAttr(buf, &attr);
  uint8_t *addr = OH_AVBuffer_GetAddr(buf);
  if (e != AV_ERR_OK || !addr || attr.size <= 0) {
    OH_LOG_WARN(LOG_APP, "[mirror] video buf: attr err=%{public}d addr=%{public}p size=%{public}d",
                 static_cast<int>(e), addr, attr.size);
    return;
  }
  handleFrame(addr + attr.offset, static_cast<size_t>(attr.size), attr.pts, attr.flags, timestamp, buf);
}

// ---- 视频编码器回调（Surface 模式：H.264 输出口）----
void onCodecError(OH_AVCodec * /*codec*/, int32_t errorCode, void * /*userData*/) {
  OH_LOG_ERROR(LOG_APP, "[mirror] codec error: %{public}d", errorCode);
  std::lock_guard<std::mutex> lk(g.mtx);
  g.lastErr = "codec error " + std::to_string(errorCode);
}

void onStreamChanged(OH_AVCodec * /*codec*/, OH_AVFormat * /*format*/, void * /*userData*/) {
  OH_LOG_INFO(LOG_APP, "[mirror] codec stream changed");
}

void onNeedInputBuffer(OH_AVCodec * /*codec*/, uint32_t /*index*/, OH_AVBuffer * /*buffer*/,
                       void * /*userData*/) {
  // Surface 模式：输入由截屏服务经 Surface 自动供给，无需手动推送。
}

void onEncOutput(OH_AVCodec *codec, uint32_t index, OH_AVBuffer *buf, void * /*userData*/) {
  if (!codec || !buf) return;
  if (!g.alive) {
    OH_VideoEncoder_FreeOutputBuffer(codec, index);
    return;
  }
  OH_AVCodecBufferAttr attr;
  memset(&attr, 0, sizeof(attr));
  OH_AVErrCode e = OH_AVBuffer_GetBufferAttr(buf, &attr);
  uint8_t *addr = OH_AVBuffer_GetAddr(buf);
  if (e == AV_ERR_OK && addr && attr.size > 0) {
    handleFrame(addr + attr.offset, static_cast<size_t>(attr.size), attr.pts, attr.flags, 0, buf);
  } else {
    OH_LOG_WARN(LOG_APP, "[mirror] enc out buf: attr err=%{public}d size=%{public}d",
                static_cast<int>(e), attr.size);
  }
  OH_VideoEncoder_FreeOutputBuffer(codec, index);
}

// 编码器拆除（失败路径与 JsStop 共用；encStarted 决定是否 Flush/Stop）。
void teardownEncoder() {
  if (!g.encoder) return;
  if (g.encStarted) {
    OH_VideoEncoder_Flush(g.encoder);
    OH_VideoEncoder_Stop(g.encoder);
    g.encStarted = false;
  }
  if (g.encWindow) {
    OH_NativeWindow_DestroyNativeWindow(g.encWindow); // 官方示例同此释放
    g.encWindow = nullptr;
  }
  OH_VideoEncoder_Destroy(g.encoder);
  g.encoder = nullptr;
}

void onStateChange(struct OH_AVScreenCapture * /*capture*/, OH_AVScreenCaptureStateCode code,
                   void * /*userData*/) {
  OH_LOG_INFO(LOG_APP, "[mirror] state callback: code=%{public}d (0=STARTED 1=CANCELED)",
              static_cast<int>(code));
  std::lock_guard<std::mutex> lk(g.mtx);
  g.stateCode = static_cast<int64_t>(code);
}

void onError(struct OH_AVScreenCapture * /*capture*/, int32_t errorCode, void * /*userData*/) {
  OH_LOG_ERROR(LOG_APP, "[mirror] error callback: %{public}d", errorCode);
  std::lock_guard<std::mutex> lk(g.mtx);
  g.lastErr = "capture error " + std::to_string(errorCode);
}

// ---- base64（标准表；poll 返回值用，ASCII 安全）----
std::string b64(const uint8_t *p, size_t n) {
  static const char *kT = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve(((n + 2) / 3) * 4);
  for (size_t i = 0; i < n; i += 3) {
    uint32_t v = static_cast<uint32_t>(p[i]) << 16;
    if (i + 1 < n) v |= static_cast<uint32_t>(p[i + 1]) << 8;
    if (i + 2 < n) v |= static_cast<uint32_t>(p[i + 2]);
    out += kT[(v >> 18) & 0x3F];
    out += kT[(v >> 12) & 0x3F];
    out += (i + 1 < n) ? kT[(v >> 6) & 0x3F] : '=';
    out += (i + 2 < n) ? kT[v & 0x3F] : '=';
  }
  return out;
}

// sessionPacket（Mirror.kt 322-323）：[0x80,0,0,0, w BE32@4, h BE32@8]。
void appendSession(std::vector<uint8_t> &out, int32_t w, int32_t h) {
  const size_t base = out.size();
  out.resize(base + 12, 0);
  out[base] = 0x80;
  out[base + 4] = static_cast<uint8_t>((w >> 24) & 0xFF);
  out[base + 5] = static_cast<uint8_t>((w >> 16) & 0xFF);
  out[base + 6] = static_cast<uint8_t>((w >> 8) & 0xFF);
  out[base + 7] = static_cast<uint8_t>(w & 0xFF);
  out[base + 8] = static_cast<uint8_t>((h >> 24) & 0xFF);
  out[base + 9] = static_cast<uint8_t>((h >> 16) & 0xFF);
  out[base + 10] = static_cast<uint8_t>((h >> 8) & 0xFF);
  out[base + 11] = static_cast<uint8_t>(h & 0xFF);
}

// ---- NAPI 导出 ----

napi_value JsStart(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4];
  napi_value result;
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  int32_t w = 0, h = 0, bitrate = 0, fps = 0;
  if (argc > 0) napi_get_value_int32(env, argv[0], &w);
  if (argc > 1) napi_get_value_int32(env, argv[1], &h);
  if (argc > 2) napi_get_value_int32(env, argv[2], &bitrate);
  if (argc > 3) napi_get_value_int32(env, argv[3], &fps);
  if (bitrate <= 0) bitrate = 8 * 1024 * 1024;  // 安卓默认 8M（Mirror.kt PhoneMirror）
  if (fps <= 0) fps = 30;

  auto mkResult = [&](const std::string &json) {
    napi_create_string_utf8(env, json.c_str(), NAPI_AUTO_LENGTH, &result);
  };

  {
    std::lock_guard<std::mutex> lk(g.mtx);
    if (g.alive) {
      mkResult("{\"ok\":false,\"err\":\"already running\"}");
      return result;
    }
    // 复位全部状态
    g.queue.clear();
    g.queuedBytes = 0;
    g.framesTotal = 0;
    g.framesQueued = 0;
    g.framesDropped = 0;
    g.firstPtsUs = -1;
    g.dropping = false;
    g.probeFrames = 0;
    g.firstBytesHex.clear();
    g.lastErr.clear();
    g.stateCode = -1;
    g.width = w;
    g.height = h;
    g.sessionSent = false;
  }

  struct OH_AVScreenCapture *cap = OH_AVScreenCapture_Create();
  if (!cap) {
    std::lock_guard<std::mutex> lk(g.mtx);
    g.lastErr = "create failed";
    mkResult("{\"ok\":false,\"err\":\"OH_AVScreenCapture_Create failed\"}");
    return result;
  }
  // ---- 1) 视频编码器（官方 FAQ faqs-media-42 的编码码流路径，2026-12-10 本机实证唯一可行）----
  OH_AVFormat *fmt = OH_AVFormat_Create();
  OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_WIDTH, w);
  OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_HEIGHT, h);
  OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12);
  OH_AVFormat_SetLongValue(fmt, OH_MD_KEY_BITRATE, static_cast<int64_t>(bitrate));   // 值类型 int64
  OH_AVFormat_SetDoubleValue(fmt, OH_MD_KEY_FRAME_RATE, static_cast<double>(fps));   // 值类型 double
  g.encoder = OH_VideoEncoder_CreateByMime("video/avc");
  if (!g.encoder) {
    OH_AVFormat_Destroy(fmt);
    OH_AVScreenCapture_Release(cap);
    std::lock_guard<std::mutex> lk(g.mtx);
    g.lastErr = "encoder create failed";
    mkResult("{\"ok\":false,\"err\":\"OH_VideoEncoder_CreateByMime failed\"}");
    return result;
  }
  OH_AVErrCode ce = OH_VideoEncoder_Configure(g.encoder, fmt);
  OH_AVFormat_Destroy(fmt);
  if (ce != AV_ERR_OK) {
    teardownEncoder();
    OH_AVScreenCapture_Release(cap);
    std::lock_guard<std::mutex> lk(g.mtx);
    g.lastErr = "encoder configure failed " + std::to_string(static_cast<int>(ce));
    mkResult("{\"ok\":false,\"err\":\"Encoder Configure failed: code=" + std::to_string(static_cast<int>(ce)) + "\"}");
    return result;
  }
  ce = OH_VideoEncoder_GetSurface(g.encoder, &g.encWindow);
  if (ce != AV_ERR_OK || !g.encWindow) {
    teardownEncoder();
    OH_AVScreenCapture_Release(cap);
    std::lock_guard<std::mutex> lk(g.mtx);
    g.lastErr = "encoder GetSurface failed " + std::to_string(static_cast<int>(ce));
    mkResult("{\"ok\":false,\"err\":\"Encoder GetSurface failed: code=" + std::to_string(static_cast<int>(ce)) + "\"}");
    return result;
  }
  OH_VideoEncoder_RegisterCallback(g.encoder,
      {onCodecError, onStreamChanged, onNeedInputBuffer, onEncOutput}, nullptr);
  ce = OH_VideoEncoder_Prepare(g.encoder);
  if (ce != AV_ERR_OK) {
    teardownEncoder();
    OH_AVScreenCapture_Release(cap);
    std::lock_guard<std::mutex> lk(g.mtx);
    g.lastErr = "encoder prepare failed " + std::to_string(static_cast<int>(ce));
    mkResult("{\"ok\":false,\"err\":\"Encoder Prepare failed: code=" + std::to_string(static_cast<int>(ce)) + "\"}");
    return result;
  }
  OH_LOG_INFO(LOG_APP, "[mirror] encoder ready: %{public}dx%{public}d bitrate=%{public}d fps=%{public}d (Surface mode)",
              w, h, bitrate, fps);

  // ---- 2) 截屏实例（Surface 模式：dataType=ORIGINAL_STREAM，画面直入编码器）----
  OH_AVScreenCaptureConfig cfg;
  memset(&cfg, 0, sizeof(cfg));
  cfg.captureMode = OH_CAPTURE_HOME_SCREEN;   // 0（PC/2in1 此模式弹隐私保护弹窗，不弹共享选择器）
  cfg.dataType = OH_ORIGINAL_STREAM;           // 0：Surface 模式下视频不经数据回调，直入编码器
  cfg.videoInfo.videoCapInfo.videoFrameWidth = w;
  cfg.videoInfo.videoCapInfo.videoFrameHeight = h;
  cfg.videoInfo.videoCapInfo.videoSource = OH_VIDEO_SOURCE_SURFACE_RGBA;
  cfg.videoInfo.videoEncInfo.videoCodec = OH_H264;  // 2（官方示例同样填写，保留）
  cfg.videoInfo.videoEncInfo.videoBitrate = bitrate;
  cfg.videoInfo.videoEncInfo.videoFrameRate = fps;
  // audioInfo 全 0：不采音频（video-only 镜像；几何为 0 时 NDK 忽略音频参数）。

  // API 20+（设备 API 26 实测）：官方 FAQ 明确「未设置通话中保持录屏策略 → 录屏无法启动」，
  // 是 OPERATE_NOT_PERMIT 的成因之一。策略须在录屏启动前设置（SetCaptureStrategy）。
  OH_AVScreenCapture_CaptureStrategy *strategy = OH_AVScreenCapture_CreateCaptureStrategy();
  if (strategy) {
    OH_AVScreenCapture_StrategyForKeepCaptureDuringCall(strategy, true);
    OH_AVScreenCapture_StrategyForPrivacyMaskMode(strategy, 0); // 隐私窗口全屏黑（0=整体黑，1=仅窗口区域黑）
    OH_AVSCREEN_CAPTURE_ErrCode se = OH_AVScreenCapture_SetCaptureStrategy(cap, strategy);
    OH_LOG_INFO(LOG_APP, "[mirror] strategy set: %{public}d", static_cast<int>(se));
    OH_AVScreenCapture_ReleaseCaptureStrategy(strategy);
  } else {
    OH_LOG_WARN(LOG_APP, "[mirror] CreateCaptureStrategy failed（策略未设置）");
  }

  OH_AVSCREEN_CAPTURE_ErrCode e = OH_AVScreenCapture_Init(cap, cfg); // 第二参为值传递（头文件 84-85 行）
  if (e != AV_SCREEN_CAPTURE_ERR_OK) {
    OH_AVScreenCapture_Release(cap);
    teardownEncoder();
    std::lock_guard<std::mutex> lk(g.mtx);
    g.lastErr = "init failed " + errName(e);
    mkResult("{\"ok\":false,\"err\":\"Init failed: " + errName(e) + "\"}");
    return result;
  }
  OH_AVScreenCapture_SetDataCallback(cap, onVideoBuffer, nullptr);
  OH_AVScreenCapture_SetStateCallback(cap, onStateChange, nullptr);
  OH_AVScreenCapture_SetErrorCallback(cap, onError, nullptr);

  {
    std::lock_guard<std::mutex> lk(g.mtx);
    g.capture = cap;
    g.alive = true;
  }
  // ---- 3) 启动：先编码器后截屏（官方示例时序），截屏以编码器 Surface 为输出 ----
  ce = OH_VideoEncoder_Start(g.encoder);
  if (ce == AV_ERR_OK) {
    std::lock_guard<std::mutex> lk(g.mtx);
    g.encStarted = true;
  } else {
    OH_LOG_ERROR(LOG_APP, "[mirror] encoder start failed: %{public}d", static_cast<int>(ce));
  }
  e = OH_AVScreenCapture_StartScreenCaptureWithSurface(cap, g.encWindow);
  OH_LOG_INFO(LOG_APP, "[mirror] start: %{public}s (encoder start=%{public}d) w=%{public}d h=%{public}d bitrate=%{public}d fps=%{public}d",
              errName(e).c_str(), static_cast<int>(ce), w, h, bitrate, fps);
  if (e != AV_SCREEN_CAPTURE_ERR_OK) {
    std::lock_guard<std::mutex> lk(g.mtx);
    g.alive = false;
    struct OH_AVScreenCapture *c = g.capture;
    g.capture = nullptr;
    if (c) {
      OH_AVScreenCapture_StopScreenCapture(c);
      OH_AVScreenCapture_Release(c);
    }
    teardownEncoder();
    g.lastErr = "start failed " + errName(e);
    mkResult("{\"ok\":false,\"err\":\"Start failed: " + errName(e) + "\"}");
    return result;
  }
  mkResult("{\"ok\":true,\"w\":" + std::to_string(w) + ",\"h\":" + std::to_string(h) + "}");
  return result;
}

napi_value JsStop(napi_env env, napi_callback_info info) {
  struct OH_AVScreenCapture *cap = nullptr;
  {
    std::lock_guard<std::mutex> lk(g.mtx);
    cap = g.capture;
    g.capture = nullptr;
    g.alive = false;
    g.queue.clear();
    g.queuedBytes = 0;
  }
  if (cap) {
    OH_AVSCREEN_CAPTURE_ErrCode e = OH_AVScreenCapture_StopScreenCapture(cap);
    OH_AVScreenCapture_Release(cap);
    OH_LOG_INFO(LOG_APP, "[mirror] stop: %{public}s", errName(e).c_str());
  } else {
    OH_LOG_INFO(LOG_APP, "[mirror] stop: not running");
  }
  teardownEncoder(); // 编码器拆除（Flush/Stop/Surface 销毁/Destroy）
  napi_value undef;
  napi_get_undefined(env, &undef);
  return undef;
}

// poll：队列非空 → base64(sessionPacket + 至多 1MB 帧)；空 → ""。
napi_value JsPoll(napi_env env, napi_callback_info info) {
  std::vector<uint8_t> payload;
  int32_t w = 0, h = 0;
  {
    std::lock_guard<std::mutex> lk(g.mtx);
    w = g.width;
    h = g.height;
    if (g.alive && !g.queue.empty()) {
      if (!g.sessionSent) {
        appendSession(payload, w, h);
        g.sessionSent = true;
      }
      int64_t cap = 0;
      while (!g.queue.empty() && cap < static_cast<int64_t>(kPollCapBytes)) {
        const std::vector<uint8_t> &pkt = g.queue.front();
        payload.insert(payload.end(), pkt.begin(), pkt.end());
        cap += static_cast<int64_t>(pkt.size());
        g.queuedBytes -= static_cast<int64_t>(pkt.size());
        g.queue.pop_front();
      }
    }
  }
  napi_value out;
  if (payload.empty()) {
    napi_create_string_utf8(env, "", 0, &out);
  } else {
    const std::string s = b64(payload.data(), payload.size());
    napi_create_string_utf8(env, s.c_str(), NAPI_AUTO_LENGTH, &out);
  }
  return out;
}

// state：JSON 字符串（运行状态 + 探测记录），ArkTS 侧记日志/上报。
napi_value JsState(napi_env env, napi_callback_info info) {
  std::string json;
  {
    std::lock_guard<std::mutex> lk(g.mtx);
    json = "{\"alive\":";
    json += g.alive ? "true" : "false";
    json += ",\"w\":" + std::to_string(g.width);
    json += ",\"h\":" + std::to_string(g.height);
    json += ",\"framesTotal\":" + std::to_string(g.framesTotal);
    json += ",\"framesQueued\":" + std::to_string(g.framesQueued);
    json += ",\"framesDropped\":" + std::to_string(g.framesDropped);
    json += ",\"queuedBytes\":" + std::to_string(g.queuedBytes);
    json += ",\"probeFrames\":" + std::to_string(g.probeFrames);
    json += ",\"probeBuf\":{\"w\":" + std::to_string(g.probeBufW);
    json += ",\"h\":" + std::to_string(g.probeBufH);
    json += ",\"stride\":" + std::to_string(g.probeStride);
    json += ",\"fmt\":" + std::to_string(g.probeFmt);
    json += "},\"firstBytes\":\"" + g.firstBytesHex + "\"";
    json += ",\"stateCode\":" + std::to_string(g.stateCode);
    json += ",\"lastErr\":\"" + g.lastErr + "\"}";
  }
  napi_value out;
  napi_create_string_utf8(env, json.c_str(), NAPI_AUTO_LENGTH, &out);
  return out;
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"tdMirrorStart", nullptr, JsStart, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdMirrorStop", nullptr, JsStop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdMirrorPoll", nullptr, JsPoll, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"tdMirrorState", nullptr, JsState, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

}  // namespace

extern "C" __attribute__((constructor)) void RegisterTdMirror() {
  // 静态注册（napi 模块标准入口）
  static napi_module mod = {
      .nm_version = 1,
      .nm_flags = 0,
      .nm_filename = nullptr,
      .nm_register_func = Init,
      .nm_modname = "tdmirror",
      .nm_priv = nullptr,
      .reserved = {nullptr},
  };
  napi_module_register(&mod);
}