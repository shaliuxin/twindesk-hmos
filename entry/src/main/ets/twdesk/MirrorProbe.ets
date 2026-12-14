// TwinDesk — 手机镜像路径（#21/#22）平台能力探针。
// 目的：用真机实测回答三个决定实现路线的问题（结论如实写入工作日志）：
//   P1 ArkTS 抓屏：media.createAVScreenCaptureRecorder() 在未声明 CAPTURE_SCREEN 权限时的错误码
//      （对照 READ_PASTEBOARD 的 9568289 经验，判断该权限是否同样被调试签名 ACL 阻断）。
//   P2 TLS POST 通道：@ohos.net.http 向自签名 HTTPS（GT37 会话端口）POST 的行为。
//      若拿到 403 = 通道通（NativeScreen.request 对未知 key 恰回 403，nativescreen.js:236-239）；
//      若 TLS 报错 = http 模块无法跳过证书校验，需另找出路（TLSSocket.ca / Web 层）。
//   P3 Web 层抓屏：getDisplayMedia / VideoEncoder 的可用性在 macshare-stub.js 里探（走 tdScreenLog）。
// 探针只记录事实，不改变任何既有行为；任务 #22 定型后本文件可整体移除。
import { hilog } from '@kit.PerformanceAnalysisKit';
import { media } from '@kit.MediaKit';
import { http, socket } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN: number = 0xFF00;
const TAG: string = 'twindesk';

// GT37 自签名证书 PEM（CN=MacShare，有效期 2026-11-14→2036-11-14，SHA256 指纹
// 42:77:19:86:1B:8E:64:5D:4B:51:DF:94:A4:62:5B:DA:5D:F0:83:6A:FF:CB:85:1A:11:D7:7B:2D:F5:00:71:CA）。
// 2026-12-09 经 openssl s_client 从 192.168.31.168:47800 活体握手提取；语义等价上游安卓应用级
// 指纹固定（TwinDesk/android Link.kt:402-414 X509TrustManager）。GT37 重新生成身份后此 PEM 失效需重取。
const GT37_CERT_PEM: string = [
  '-----BEGIN CERTIFICATE-----',
  'MIIDADCCAeigAwIBAgIQLTU7fbzf8IRNP26NLnlCOjANBgkqhkiG9w0BAQsFADAT',
  'MREwDwYDVQQDDAhNYWNTaGFyZTAeFw0yNjExMTQxMjIxNTNaFw0zNjExMTQxMjMx',
  'NTNaMBMxETAPBgNVBAMMCE1hY1NoYXJlMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A',
  'MIIBCgKCAQEA5L6MEEmeoUCpxEHK/L1lLnWl/54LZWnGeaRVE/ulXC3Nl4/gPC50',
  'tf9ADENfHb+1zS4n9ItYDyVXdIeB0DpIEui0lj7Sx1OEW2L1BT3ymHpLxOFQn9jg',
  'Wq0EyQYHkA9rvI37ex+1fHoQ05B8Ly4k3JNAWjKu3Mmee6FS0/gca6ioBBoGfUqN',
  '0BCovpJyv6mnKNBiniOWUz7L/vbqJ1j2RYAqwrYFC/hGBPcaYE9ZZQLSr7OfZEwt',
  'qQ3adOpivY315F99ya1bNWtJxgo5pUhGWPvHTEbvJGAB/BGPv4GU14/VKBpkyxpF',
  'Gm2LoSeOI+bAY1g3p/kkKvZT9KKPBdgyjQIDAQABo1AwTjAOBgNVHQ8BAf8EBAMC',
  'BaAwHQYDVR0lBBYwFAYIKwYBBQUHAwIGCCsGAQUFBwMBMB0GA1UdDgQWBBT55qgm',
  'hc00LJq+HPxfFqqDoGRnKDANBgkqhkiG9w0BAQsFAAOCAQEAS+NaX7NPsvUR6DCC',
  'xqaZ7PxO54ePuLZCpOzme+PGUEZrtOAhPb3Elnga4VtX4HoNVsXG2ftixOUXPw9q',
  '2ddewYMHUyZCzLDlAAbs94UY4aswZea2WQFtxYkKJ+9cvgUsCWXEF2iaGqBPpVG4',
  'mzFKBoa0GVT9G6WqdKmT/ZhDyj2tDnBhoB70VGYCZanjIsNQlGWJSTBhAYTVn+7l',
  'Z2U3Fo50YNMzmhukDIorFhyhm8QxAc3MCZ8ltzCPdUGhMEA2dIqscw/YzfE7UxU1',
  'XVUlcnys4VrnW3vkumfoJkXeedMSs61Q1KA1rDWuIOUuWGtoeMSFkKmeTwX3CN5/',
  'G5Ny6g==',
  '-----END CERTIFICATE-----',
].join('\n');

export class MirrorProbe {
  // 给 recorder.init 用的真实 fd：临时文件（AVScreenCaptureRecordConfig 必填字段）。失败返回 -1，仅记日志。
  private static tmpFd(): number {
    try {
      const f = fileIo.openSync(`${getContext().filesDir}/td_probe_tmp.bin`,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);
      return f.fd;
    } catch (e) {
      hilog.info(DOMAIN, TAG, `[probe] P1 tmpFd failed: ${(e as BusinessError).code}`);
      return -1;
    }
  }

  // P1：ArkTS 抓屏能力。只创建实例并记录错误码，不真正 startRecording（避免弹系统授权框打扰）。
  static probeCapture(): void {
    hilog.info(DOMAIN, TAG, '[probe] P1 createAVScreenCaptureRecorder: trying…');
    media.createAVScreenCaptureRecorder().then((rec: media.AVScreenCaptureRecorder) => {
      hilog.info(DOMAIN, TAG, '[probe] P1 createAVScreenCaptureRecorder: OK (no permission declared!)');
      // 有实例 ≠ 能录：再看一次 init 的错误码（init 才触发权限/配置校验）。
      // AVScreenCaptureRecordConfig 必填 fd（输出 fd），用临时文件真实 fd 满足类型；不真正 startRecording。
      rec.init({ fd: MirrorProbe.tmpFd() }).then(() => {
        hilog.info(DOMAIN, TAG, '[probe] P1 recorder.init: OK');
        rec.release().catch((e: BusinessError) => {
          hilog.info(DOMAIN, TAG, `[probe] P1 recorder.release: ${e.code} ${e.message}`);
        });
      }).catch((e: BusinessError) => {
        hilog.info(DOMAIN, TAG, `[probe] P1 recorder.init: code=${e.code} message=${e.message}`);
      });
    }).catch((e: BusinessError) => {
      hilog.info(DOMAIN, TAG, `[probe] P1 createAVScreenCaptureRecorder: code=${e.code} message=${e.message}`);
    });
  }

  // P1b：startRecording 实测（#22）——探针 P1 只到 init；本探针真正启动录制 2 秒再停止，
  // 用文件大小判断抓屏是否产帧（若系统弹授权框，用户点允许即继续；无框则直接录）。
  static probeStart(): void {
    hilog.info(DOMAIN, TAG, '[probe] P1b startRecording: trying…');
    media.createAVScreenCaptureRecorder().then((rec: media.AVScreenCaptureRecorder) => {
      const path: string = `${getContext().filesDir}/td_probe_cap.mp4`;
      let fd: number = -1;
      try {
        const f = fileIo.openSync(path, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        fd = f.fd;
      } catch (e) {
        hilog.info(DOMAIN, TAG, `[probe] P1b open failed: ${(e as BusinessError).code}`);
        return;
      }
      // P1c（#22）：先设 PickerMode（系统授权抓屏选择器，API 26），看能否触发用户授权弹框产帧。
      rec.setPickerMode(media.PickerMode.SCREEN_ONLY).then(() => {
        hilog.info(DOMAIN, TAG, '[probe] P1c setPickerMode(SCREEN_ONLY): OK');
      }).catch((e: BusinessError) => {
        hilog.info(DOMAIN, TAG, `[probe] P1c setPickerMode failed: code=${e.code} message=${e.message}`);
      });
      rec.init({ fd: fd }).then(() => rec.startRecording()).then(() => {
        hilog.info(DOMAIN, TAG, '[probe] P1b startRecording: OK, recording 6s…');
        setTimeout(() => {
          rec.stopRecording().then(() => {
            rec.release();
            // 两次 stat：立即 + 3s 后（排除落盘延迟假阴性）
            try {
              const st = fileIo.statSync(path);
              hilog.info(DOMAIN, TAG, `[probe] P1b stat@stop: file=${st.size} bytes`);
            } catch (e2) {
              hilog.info(DOMAIN, TAG, `[probe] P1b stat@stop failed: ${(e2 as BusinessError).code}`);
            }
            setTimeout(() => {
              try {
                const st2 = fileIo.statSync(path);
                hilog.info(DOMAIN, TAG, `[probe] P1b stat@+3s: file=${st2.size} bytes (size>0 = 抓屏产帧 OK)`);
              } catch (e3) {
                hilog.info(DOMAIN, TAG, `[probe] P1b stat@+3s failed: ${(e3 as BusinessError).code}`);
              }
            }, 3000);
          }).catch((e: BusinessError) => {
            hilog.info(DOMAIN, TAG, `[probe] P1b stop failed: code=${e.code} message=${e.message}`);
            rec.release();
          });
        }, 6000);
      }).catch((e: BusinessError) => {
        hilog.info(DOMAIN, TAG, `[probe] P1b init/start failed: code=${e.code} message=${e.message}`);
        rec.release();
      });
    }).catch((e: BusinessError) => {
      hilog.info(DOMAIN, TAG, `[probe] P1b create failed: code=${e.code} message=${e.message}`);
    });
  }

  // P2：HTTPS POST 到 GT37 会话端口（自签名证书）。地址取配对记录；没有配对记录就跳过。
  static probePost(addr: string, port: number): void {
    if (!addr) {
      hilog.info(DOMAIN, TAG, '[probe] P2 skip: no paired address yet');
      return;
    }
    hilog.info(DOMAIN, TAG, `[probe] P2 POST https://${addr}:${port}/twindesk/mirror: trying…`);
    const reqOptions: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: { 'x-twindesk-mirror': 'probe', 'content-type': 'application/octet-stream' },
      extraData: new Uint8Array([0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]), // 12 字节 session packet（w=h=0，桌面端会忽略非法尺寸）
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      connectTimeout: 8000,
      readTimeout: 8000,
    };
    const hc = http.createHttp();
    hc.request(`https://${addr}:${port}/twindesk/mirror`, reqOptions).then((res: http.HttpResponse) => {
      hilog.info(DOMAIN, TAG, `[probe] P2 response: code=${res.responseCode} (403 = 通道通，key 未知被拒)`);
      hc.destroy();
    }).catch((e: BusinessError) => {
      hilog.info(DOMAIN, TAG, `[probe] P2 failed: code=${e.code} message=${e.message}`);
      hc.destroy();
    });
  }

  // P4：TLSSocket + ca 证书固定（#22 传输层，2026-12-09 用户选「先做传输层，视频后议」）。
  // 验两件事：① ca=GT37 自签名证书时 TLS 握手是否通过（P2 已证 @ohos.net.http 无豁免选项必失败
  // 2300060；TLSSecureOptions.ca 是 d.ts:2845-2856 唯一信任入口）；② 握手后能否手写 HTTP chunked
  // POST（scrcpy session 包 + 1 个哑帧 chunk）发到 47800 并收到 GT37 的 HTTP 响应
  // （NativeScreen 对未知 key 恰回 403，nativescreen.js:236-239 → 403 = 通道端到端通）。
  static probeTls(addr: string, port: number): void {
    if (!addr) {
      hilog.info(DOMAIN, TAG, '[probe] P4 skip: no paired address yet');
      return;
    }
    const tls: socket.TLSSocket = socket.constructTLSSocketInstance();
    const opts: socket.TLSConnectOptions = {
      address: { address: addr, port: port, family: 1 },
      secureOptions: { ca: GT37_CERT_PEM },
    };
    hilog.info(DOMAIN, TAG, `[probe] P4 TLSSocket connect https://${addr}:${port} (ca pinning)…`);
    // 独立 TLSSocket（非 TCPSocket 升级）必须先 bind 本地地址，否则 2303600 No bind socket（d.ts:2322 注）。
    // 事件注册必须在 bind 成功之后（d.ts:2448 注「can be called only after bind」），早注册被静默忽略。
    tls.bind({ address: '0.0.0.0', port: 0 }).then(() => {
      tls.on('message', (info: socket.SocketMessageInfo) => {
        MirrorProbe.logBytes('[probe] P4 rx', info.message);
      });
      tls.on('close', () => {
        hilog.info(DOMAIN, TAG, '[probe] P4 close');
      });
      tls.on('error', (e: BusinessError) => {
        hilog.info(DOMAIN, TAG, `[probe] P4 error: code=${e.code} message=${e.message}`);
      });
      return tls.connect(opts);
    }).then(() => {
      hilog.info(DOMAIN, TAG, '[probe] P4 TLS connect: OK (ca 固定生效)');
      // send 只收 string | ArrayBuffer（401 "data is not string" 实证），Uint8Array 须取 .buffer。
      return tls.send(MirrorProbe.buildChunkedRequest(addr, port).buffer);
    }).then(() => {
      hilog.info(DOMAIN, TAG, '[probe] P4 send chunked POST: OK');
    }).catch((e: BusinessError) => {
      hilog.info(DOMAIN, TAG, `[probe] P4 failed: code=${e.code} message=${e.message}`);
    });
  }

  // 手写 HTTP/1.1 chunked 请求体：头（ASCII）+ session 包 chunk + 16 字节哑帧 chunk + 终止块。
  // chunk 尺寸十六进制：session 12 字节 = 'c'，哑帧 16 字节 = '10'→ 本实现用 16 字节 = '10'? 16=0x10 → '10'。
  private static buildChunkedRequest(addr: string, port: number): Uint8Array {
    const header: string = 'POST /twindesk/mirror HTTP/1.1\r\n' +
      'Host: ' + addr + ':' + port + '\r\n' +
      'Content-Type: application/octet-stream\r\n' +
      'x-twindesk-mirror: probe\r\n' +
      'Transfer-Encoding: chunked\r\n' +
      'Connection: close\r\n\r\n';
    const hb: number[] = [];
    for (let i = 0; i < header.length; i++) {
      hb.push(header.charCodeAt(i));
    }
    const session: number[] = [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]; // scrcpy session packet（w=h=0）
    const dummy: number[] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    const crlf: number[] = [0x0d, 0x0a];
    const all: number[] = hb.concat(
      [0x63, 0x0d, 0x0a], session, crlf,          // "c\r\n" + session(12B) + CRLF
      [0x31, 0x30, 0x0d, 0x0a], dummy, crlf,     // "10\r\n" + dummy(16B) + CRLF
      [0x30, 0x0d, 0x0a, 0x0d, 0x0a]);           // "0\r\n\r\n" 终止
    return new Uint8Array(all);
  }

  // 收包日志：前 96 字节 hex + ASCII 可见字符（HTTP 状态行直读）。
  private static logBytes(prefix: string, data: string | ArrayBuffer): void {
    const u8: Uint8Array = typeof data === 'string' ? MirrorProbe.strToU8(data) : new Uint8Array(data);
    const n: number = Math.min(u8.length, 96);
    let hex: string = '';
    let txt: string = '';
    for (let i = 0; i < n; i++) {
      hex += u8[i].toString(16).padStart(2, '0');
      const c: number = u8[i];
      txt += (c >= 32 && c < 127) ? String.fromCharCode(c) : '.';
    }
    hilog.info(DOMAIN, TAG, `${prefix}: ${u8.length} bytes hex=${hex} txt=${txt}`);
  }

  private static strToU8(s: string): Uint8Array {
    const u8: Uint8Array = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) {
      u8[i] = s.charCodeAt(i);
    }
    return u8;
  }
}