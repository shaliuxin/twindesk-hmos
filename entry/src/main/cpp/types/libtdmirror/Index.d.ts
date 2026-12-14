// libtdmirror.so 类型声明（td_mirror.cpp 导出；协议语义见该文件头注释）。
/** 启动镜像管线：截屏→H.264→scrcpy 包入队。返回 JSON 字符串 {ok, err?, w?, h?}。 */
export function tdMirrorStart(width: number, height: number, bitrate: number, fps: number): string;
/** 停止并销毁截屏实例，清空队列。 */
export function tdMirrorStop(): void;
/** 取走已排队帧：返回 base64(sessionPacket+帧)，空串 = 无数据。 */
export function tdMirrorPoll(): string;
/** 运行状态 + 探测记录（JSON 字符串）。 */
export function tdMirrorState(): string;