// libtdinput.so 类型声明（td_input.cpp 导出；协议语义见该文件头注释）。
/** 当前设备形态是否 2in1（OH_GetDeviceType；仅 2in1 注入有意义，rustdesk 同门控）。 */
export function tdInputIs2in1(): boolean;
/** 触发系统注入授权弹窗（OH_Input_RequestInjection，API 20+，dlsym 延迟绑定）。
 *  返回 0=已进入授权流程或已授权；-1=非 2in1；-2=系统无该符号（API 12-19）；-3=授权给了别的应用；其它=系统错误码。 */
export function tdInputRequestAuth(): number;
/** 查询注入权限状态：0=未授权 1=授权中 2=已授权（OH_Input_QueryAuthorizedStatus）。 */
export function tdInputQueryAuth(): number;
/** 注入鼠标移动（phone.in a:'m'；MOVE 事件自动携带当前按住的键，拖拽语义）。坐标负数夹到 0。返回 OH_Input rc（0=成功）。 */
export function tdInputMouseMove(x: number, y: number): number;
/** 注入鼠标按键（phone.in a:'d'/'u'）。button：0=左 1=中 2=右（负数夹到左键）；down：非 0=按下。 */
export function tdInputMouseButton(button: number, down: number, x: number, y: number): number;
/** 注入滚轮（phone.in a:'s'）。vertical/horizontal 为 wheel steps（+ = 上/左）；垂直与水平各一组 BEGIN→UPDATE→END。 */
export function tdInputWheel(x: number, y: number, vertical: number, horizontal: number): number;
/** 注入按键事件（OHOS keycode）。phone.in a:'k' 是 Android keycode，映射未实现，当前 ArkTS 不调用。 */
export function tdInputKey(keycode: number, down: number): number;
/** 取消注入并复位授权状态（OH_Input_CancelInjection）。 */
export function tdInputCancel(): void;
/** 注入统计 + 能力状态（JSON 字符串：is2in1/auth/libOk/requestSym/querySym/globalSym/moves/buttons/wheels/keys/errs/pressedButton）。 */
export function tdInputState(): string;