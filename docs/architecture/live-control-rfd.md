# RFD: 实时看屏操控 `comma.cua.v1`

- **状态** Draft。本文是 Phase 1 至 Phase 5 的目标契约，尚未上线。
- **基线** `AFK-surf/Cue` `69697e96d9`。
- **范围** 客户端、Salix、Station 和 Mac Daemon 共用本文的字段、时序与验收条件。
- **落地** PR-1C 随生产代码更新 [领域清单](DOMAIN_CONCEPTS.md)。本提案不改变当前领域模型。

## 1. 谁可以操作屏幕

一次 `LiveControlSession` 只控制一台已授权设备。
用户说“点开当前窗口的设置”时，控制环取一帧，选择一个动作，收到回执后再观察。
用户要求整理 Drive 文件并交付报告时，控制环只能显式委托 Worker。

### 1.1 System 1 负责即时动作

`SalixVoice.LiveControl.Session` 是短命、无持久状态的控制环。
它只在内存中保留当前连接、设备租约引用、当前命令、步骤和最近的观察。
会话结束即丢弃这些内容。重连创建新会话，不恢复待执行动作。

- 不创建或写入 Task、Conversation、IM Inbox、Activity 或推送条目。
- 不调用 `CallActor`（基线约 2,978 行）或 `QuickCuaTask`（约 707 行）。
- 不经过 `InternalSessionActor`，不读取 5,000 节点的 AX 全树。
- 一次只处理一条命令。每次决策最多提交一个动作。
- 只允许下表中的动作。模型不能提交脚本、任意工具名或原始输入事件。

| 动作 | 参数 | 执行方 |
| --- | --- | --- |
| `click`、`double_click`、`right_click` | `x`、`y` | Daemon |
| `drag` | `x`、`y`、`x2`、`y2` | Daemon |
| `scroll` | `x`、`y`、`dx`、`dy` | Daemon，增量以屏幕点计，向右、向下为正 |
| `type` | `text`、`submit`，可选 `x`、`y` 成对提供 | Daemon，限目标窗口的输入焦点 |
| `key` | `key` 组合键字符串 | Daemon，限目标窗口 |
| `open_app` | `name` | Daemon，按本机授权打开应用 |
| `open_url` | `url` | Daemon，按本机策略校验后打开 |
| `wait` | `ms` | Session，可中断等待 |
| `zoom` | `zoom_rect` | Session，下一次取帧使用该区域 |
| `done` | `say` | Session，结束命令 |
| `handoff` | `reason`、`summary` | Session，显式委托 |

`action` 是包含 `type` 和同行参数的对象。线上坐标一律使用屏幕逻辑点（pt）。
模型内部可以输出紧凑 JSON。Salix `Protocol` 必须先转换成具名字段，再发往 Station 和 Mac。
禁止位置数组和缩写键。以下各行分别示范一个动作对象。

```jsonl
{"type":"click","x":500,"y":300}
{"type":"double_click","x":500,"y":300}
{"type":"right_click","x":500,"y":300}
{"type":"drag","x":500,"y":300,"x2":700,"y2":300}
{"type":"scroll","x":500,"y":500,"dx":0,"dy":-400}
{"type":"type","x":500,"y":300,"text":"...","submit":true}
{"type":"key","key":"cmd+k"}
{"type":"open_app","name":"Spotify"}
{"type":"open_url","url":"https://..."}
{"type":"wait","ms":500}
```

`wait` 和 `zoom` 不发 `act`。`done` 和 `handoff` 各自产生同名终态事件。

### 1.2 System 2 负责持久工作

现有 Salix Worker 独占持久化 Task、文件、VFS、Drive、业务连接器和深任务。
只有 Worker 能用 `voice.present_file` 显示文件浮卡。
Station 的设备传输通道不授予 System 1 使用业务连接器的权限。

两个系统只通过显式 `handoff` 交接工作。
Session 停止提交动作，结清在途回执，释放自己的租约，再提交委托。
摘要只含用户目标、已确认进展和待处理事项。不得附带帧、凭据或原始输入。
Worker 按原授权规则决定能否接收和创建 Task。
只有确认接收后，Session 才发 `handoff` 并进入 `handed_off`。
若接收结果未知，报告 `transport_error` 并停止。不得自动再委托。

### 1.3 同一设备只有一个控制者

复用 `DirectScreenComputerUse`、`DesktopScreenControl` 和 `SessionRegistry` 的租约路径。
`DirectScreenComputerUse` 在同一 Salix 节点按设备提供双向互斥。
Worker 持有时拒绝 LiveControl，LiveControl 持有时同样拒绝 Worker。
不同 Salix 节点看不到彼此的本地租约。
目标 Mac 的 Station 与 `ComputerUseHost` Daemon 共同承担跨节点物理屏互斥的最终裁决。
两个节点同时请求同一块屏幕时，本机只允许一个持有者提交输入。
禁止另建一套允许两个系统同时输入的锁。
Worker 如需继续操作屏幕，必须自行取得租约。

每次输入前重验租约。旧持有者的迟到动作返回 `lease_lost`。
关闭旧通道只能释放对应租约，不能释放新持有者的租约。
任何未知副作用都必须先由用户核实。禁止改用新 ID、换模型或转交 Worker 重试。

## 2. 客户端与 Salix WebSocket

用现有 `salix_vk_` 鉴权。Salix 校验调用者对组、环境和设备的权限。
客户端请求升级时指定以下路径和子协议。

```http
GET /v1/agent-groups/:group_id/live-control/sessions HTTP/1.1
Sec-WebSocket-Protocol: comma.cua.v1
```

服务端必须选定 `comma.cua.v1`。协商失败则拒绝升级。
每条 WebSocket 文本消息是一个 UTF-8 JSON 对象。`type` 区分消息，其余字段与它同级。
每条连接只允许一次 `session.start`。ID 是非空字符串，计数从 1 开始。
`crop` 只接受 `"active_window"` 或 `"display"`。两者均受本机过滤规则约束。

### 2.1 客户端发给 Salix

| `type` | 字段 | 语义 |
| --- | --- | --- |
| `session.start` | `device_id`、`environment`、`crop`、`model_override` | 绑定设备和环境。`model_override` 为获准的模型名或 `null` |
| `frame.prefetch` | 可选 `draft` | 空闲时预拉首帧。若有实时转写，Salix 可用它做只读预推理。运行中忽略 |
| `user.command` | `command_id`、`text` | 确认指令并打断上一条指令。ID 在会话内唯一 |
| `user.cancel` | 无 | 取消当前指令并回到 `idle`，保留连接、租约和心跳。空闲时忽略 |
| `session.stop` | `reason` | 取消后续决策并关闭通道 |
| `ping` | 无 | 检查连接 |

### 2.2 Salix 发给客户端

| `type` | 字段 | 语义 |
| --- | --- | --- |
| `session.started` | `session_id`、`model`、`coord_space` | 设备打开成功后报告实际模型和坐标空间 |
| `status` | `state`、`step`、`detail` | 当前状态、步骤号和简短说明。未开始时步骤号为 0 |
| `step` | `command_id`、`speculated`、`step`、`action_id`、`action`、`receipt`、`ttft_ms`、`elapsed_ms` | 一次决策及结果。按命令编号 |
| `say` | `command_id`、`text` | 即时反馈，不写入 IM |
| `done` | `command_id`、`say`、`steps` | 最终答复和已报告的步骤总数 |
| `handoff` | `command_id`、`reason`、`summary` | Worker 已接受委托 |
| `error` | `code`、`message`、可选 `command_id` | 命令级错误带指令 ID。会话级错误始终生效 |
| `pong` | 无 | 响应 `ping` |

`receipt` 使用第 4 节的 `act_receipt` 载荷，去除 `next_frame` 及传输层 `id`、`ok` 和 `type`。
`wait` 和 `zoom` 的 `step` 使用 `null` 的 `action_id` 和 `receipt`。
终态事件不另计一步。`step` 不携带 JPEG、输入文本、应用名、网址或按键内容。
`ttft_ms` 从发出模型请求计至首个 token。
`elapsed_ms` 从本步开始获取或复用观察帧计至收到动作回执或本地步骤结束。命中预推理时只计确认后等待的时间，`model_ms` 仍记录完整推理耗时。

收到 `session.start` 并成功打开设备后，Session 可预拉首帧，在会话内存中短期缓存。
首条命令可直接使用仍有效的首帧，省去等待首轮 `frame_req` 的时间。
缓存过期、目标变化或安全熔断时丢弃缓存。仅在允许采集时重新取帧。

预拉启动后 500 毫秒内忽略重复请求。新增或变更有效的 `draft` 可立即更新预拉。
Salix 折叠空白、转为小写并去除首尾常用中英文标点后比较文本。空结果不触发预推理。
收到 `user.command` 前，预推理只选择首步动作，禁止操作设备或发送步骤、答复和委托。
确认时若取帧未满 3 秒且文本匹配，复用已完成或在途的推理，首步标记 `speculated: true`。
文本不符或推理失败时，只复用有效帧。帧过期时丢弃预推理并重新取帧。
日志和步骤不得记录转写文本。客户端忽略旧指令的反馈，但任何未知执行结果都必须停止控制。

### 2.3 状态与中断

`status.state` 只有以下七个值。

| 值 | 进入条件 | 下一步 |
| --- | --- | --- |
| `idle` | 打开成功或命令完成 | 等待新命令 |
| `observing` | 接受命令或需要新帧 | 取帧并推理 |
| `acting` | 已选择动作 | 等待回执，再观察 |
| `paused_secure_input` | 检出安全输入 | 停止取帧和输入 |
| `paused_user_takeover` | 用户接管 | 撤销自动输入 |
| `handed_off` | Worker 确认接收 | 关闭控制通道 |
| `stopped` | 停止、失去租约或无法安全继续 | 终态 |

Quick CUA 的停止按钮发送 `user.cancel` 后继续监听。Esc 停止运行中的会话并关闭浮层。
设备已开始执行动作时，取消和新指令只更新待处理意图。以最后一次为准。
Salix 先报告原指令的真实回执，再回到空闲或执行新指令。新指令沿用已提交动作的帧序号和采集时间下限。
回执未知或等待回执时命令超时，立即停止控制，丢弃待处理意图。
暂停时丢弃未提交的决策。用户解除本机阻塞并明确恢复后，重新校验权限与租约。
回到 `idle` 后等待新命令。禁止自动执行暂停前的动作。
任何状态都接受 `session.stop`。连接断开时同样停止决策并清理租约。
`ping` 和 `pong` 不能代替设备心跳。

## 3. Salix 与 Station Connector RPC

每次操作仅调用一次 `SalixEnv.Connector.Live.dispatch/2`。
复用 Connector 请求信封，方法名为 `live_control`。
参数含 `session_id`、`op` 和下表指定的字段。Station 只路由到该会话绑定的设备。

所有参数与 `op` 同级。Station 仅在本机握手时才把采集与看门狗参数放入 `options`。
例如 `{"op":"open","session_id":"s1","max_width":1280,"crop":"active_window","watchdog_ms":5000}`。

| `op` | 附加参数 | 成功响应的 `type` |
| --- | --- | --- |
| `open` | `max_width`、`crop`、`watchdog_ms` | `ack` |
| `frame_req` | 第 4.1 节的取帧参数 | `frame` |
| `act` | 第 4.2 节的动作参数 | `act_receipt` |
| `heartbeat` | 无 | `ack` |
| `close` | 无，Station 向 Daemon 发送 `stop` | `ack` |

`open`、`heartbeat` 和 `close` 成功时均返回 `{"ok":true,"type":"ack",...}`。
RPC 错误统一返回 `{"ok":false,"type":"error","code":"...","message":"..."}`。

禁止经 `ConnectorRecovery.request` 自动重放变更动作。
Station 不得缓存动作等待重连。一个会话最多有一个在途 `act`。
`act` 期间断连、超时或回执丢失时，调用方必须生成同一 `action_id` 的回执。
此时 `outcome` 为 `"unknown"`，`reason` 为 `"transport_error"`。
按本次请求的实际耗时填写 `elapsed_ms`。未知的本机字段填 `null`。
Session 发出该 `step` 后停止控制。客户端不得把超时显示成“未执行”。

## 4. Station 与 Mac Daemon Unix Socket

Station 在本机发送一行握手。下面的 JSON 后紧跟一个 LF（`\n`）。

```json
{"control":"live.control","auth_token":"...","session_id":"s1","options":{"max_width":1280,"crop":"active_window","watchdog_ms":5000}}
```

`auth_token` 仅供本机握手使用。Daemon 校验成功后将此连接绑定到 `session_id`。
`options.crop` 也可取 `"display"`。
握手成功时返回 `{"ok":true,"type":"ack","session_id":"s1","watchdog_ms":5000}`。
握手失败时返回 `{"ok":false,"type":"error","code":"...","message":"..."}`，然后关闭连接。

握手后双方使用 NDJSON。每行一个对象，以 LF 结束。
请求带连接内唯一的 `id` 和 `op`。响应回显 `id`，并带 `ok` 和 `type`。

| 请求的 `op` | 响应格式 |
| --- | --- |
| `heartbeat`、`stop` | `{"id":...,"ok":true,"type":"ack"}` |
| `frame_req` | `{"id":...,"ok":true,"type":"frame",...}` |
| `act` | `{"id":...,"ok":true,"type":"act_receipt",...}` |
| 任一请求出错 | `{"id":...,"ok":false,"type":"error","code":"...","message":"..."}` |

`posted`、`rejected` 和 `unknown` 均为有效回执，外层一律为 `ok: true`。
调用方必须读取 `outcome` 才能判断动作结果。
`id` 只关联一次通信。`action_id` 才标识可能产生副作用的动作。

### 4.1 `frame_req` → `frame`

| 请求字段 | 约束 |
| --- | --- |
| `max_width` | 输出宽度上限，默认 1280 像素。保留纵横比 |
| `crop` | 活动窗口或显示器，沿用握手枚举 |
| `zoom_rect` | 当前裁剪区域内的全局点坐标矩形。`null` 表示不放大 |
| `min_frame_seq` | 可返回的最小帧序号，首帧请求填 0 |
| `min_capture_ts_ms` | 可返回的最早采集时间，首帧请求填 0 |

Daemon 只返回同时满足两个下限的帧。到期仍无合格帧则返回 `capture_failed`。
点写作 `{x,y}`，尺寸写作 `{width,height}`，矩形写作 `{x,y,width,height}`。
屏幕点使用全局桌面坐标，原点在主屏左上，向右、向下为正。副屏原点可为负。

| 响应字段 | 含义 |
| --- | --- |
| `frame_seq` | 会话内采集序号。重读同一帧不能产生新序号 |
| `capture_ts_ms` | ScreenCaptureKit（SCK）原始采集 PTS 换算的毫秒值 |
| `display_id` | 采集显示器标识 |
| `geom_gen` | 几何版本。显示器、窗口边界、缩放或裁剪映射变化时递增 |
| `crop_origin_pt` | 最终图像左上角的全局点坐标 |
| `crop_size_pt` | 最终图像覆盖的宽高，单位为点 |
| `image_width`、`image_height` | 实际 JPEG 像素宽高 |
| `active_window` | `{window_id,pid,app_name,bundle_id,bounds_pt}` 或 `null` |
| `secure_input` | 布尔值。安全输入期间拒帧，禁止发送敏感图像 |
| `jpeg_base64` | 经本机过滤、裁剪、编码的 JPEG |

禁止用发送时间、编码时间或合成递增的 `ts` 代替 PTS。
同一 PTS 可以重复。不得给旧缓存帧改时间以满足下限。

### 4.2 `act` → `act_receipt`

| 请求字段 | 约束 |
| --- | --- |
| `action_id` | Session 分配的会话内唯一动作 ID |
| `expected_frame_seq` | 产生决策的帧序号 |
| `expected_geom_gen` | 同一帧的几何版本 |
| `anchor_window_id` | 同一帧的目标窗口 ID。无窗口时禁止窗口输入 |
| `action` | 第 1 节定义的具名对象，仅限 Daemon 动作 |
| `return_frame_after_ms` | 可选。Daemon 将提交后取帧的延时钳位到 0 至 300ms。省略时不请求后帧 |

Daemon 对照最近交付的观察帧校验序号，并重验窗口身份、进程和几何版本。
持续采集产生的新帧不使已交付的观察自动失效。
目标失效时禁止把点击转给同一位置的新窗口。

| 回执字段 | 含义 |
| --- | --- |
| `action_id` | 原样回显 |
| `outcome` | `"posted"`、`"rejected"` 或 `"unknown"` |
| `reason` | 拒绝或未知的标准码，成功时为 `null` |
| `snapped_ax` | 含 `pt` 的吸附结果，未吸附时为 `null` |
| `cursor_pt` | 实际光标点，无位置时为 `null` |
| `post_action_ts_ms` | 最后一个事件提交后的本机时间。未提交或无法确定时为 `null` |
| `elapsed_ms` | Daemon 处理本次动作的毫秒数 |
| `next_frame` | 可选。第 4.1 节的帧载荷或 `null` |

仅当请求了后帧且 `outcome == "posted"` 时，Daemon 才在指定延时后取帧并随回执返回。
后帧和预拉首帧都必须通过第 6 节的 `SCContentFilter` 过滤与 `secure_input` 检查。
后帧还必须满足第 6.2 节的序号和时间下限。Session 可直接复用，省去一次跨洋 `frame_req` 往返。
若本地取帧超时或触发安全输入，返回 `next_frame: null`，保留 `posted` 回执。
安全输入期间暂停控制。若仅缺帧且允许继续，则单独请求因果帧，禁止重发动作。

所有几何量使用具名对象。以下示例分别取自请求、帧和回执。

```json
{
  "crop_origin_pt": {"x":0,"y":0},
  "crop_size_pt": {"width":1440,"height":900},
  "zoom_rect": {"x":100,"y":200,"width":400,"height":300},
  "active_window": {"window_id":7,"pid":12,"app_name":"Example","bundle_id":"com.example.app","bounds_pt":{"x":42,"y":36,"width":1356,"height":800}},
  "snapped_ax": {"pt":{"x":900,"y":820}},
  "cursor_pt": {"x":900,"y":820}
}
```

`posted` 只确认已提交输入。应用是否完成操作要看后续帧。
`rejected` 表示本次请求未提交输入。若动作只完成一部分，必须返回 `unknown`。
`unknown` 表示无法确定副作用。不得重放。

### 4.3 标准拒绝与错误码

| `reason` 或 `code` | 触发条件与处置 |
| --- | --- |
| `stale_target` | 观察帧或窗口不再匹配。丢弃决策，重新观察 |
| `geom_changed` | 几何版本变化。重新取帧并计算坐标 |
| `secure_input` | 安全输入生效。立即拒帧、拒动作并暂停 |
| `user_takeover` | 检出本机接管。立即停止自动输入 |
| `lease_lost` | 租约失效或由他方持有。停止本会话 |
| `permission_denied` | 缺少设备、录屏或辅助功能权限。拒绝操作 |
| `screen_locked` | 屏幕锁定。停止采集和输入 |
| `duplicate_action_id` | 已接收过该 ID。阻止再次提交，原动作结果保持不变 |
| `unsupported_action` | 动作超出词表或参数无效。拒绝执行 |
| `transport_error` | 通道中断或超时。在途动作按 `unknown` 处理 |
| `capture_failed` | 无法产生符合要求的帧。不得用旧图继续 |

## 5. 模型与坐标

`SalixVoice.LiveControl.ModelAdapter` 行为要求各实现声明坐标空间。

```elixir
@callback coord_space() :: :normalized_1000 | :pixel
```

`session.started.coord_space` 对应字符串 `"normalized_1000"` 或 `"pixel"`。
Session 在打开时选定配置。模型输出与当前帧绑定，不得沿用上一帧的尺寸。
设模型横坐标为 `u`。归一化模型取 `D = 1000`，像素模型取 `D = image_width`。
`Protocol` 计算 `x = crop_origin_pt.x + u * crop_size_pt.width / D`。
纵向同理，像素模型改用 `image_height`。拖动终点也执行同一转换。
矩形尺寸只乘比例。越界或非有限值必须拒绝。Daemon 不得再次换算模型坐标。

### 5.1 Phase 0 实测与配置选择

Phase 1 至 Phase 3 默认使用 Adapter B 的 `claude-haiku-5-5`，关闭思考，使用 `:pixel` 原生像素和 1280w 图像。
Haiku 不可用或同一命令连续 2 步无进展时，自动切换到 `gpt-6.1-terra low`（`:normalized_1000`）。
也可用 `model_override` 指定 Terra。沿用 `SalixAgent.VoiceCuaModel` 的 Terra 配置、`SalixLlm.Provider` 和 `LLMMetering`。
切换时按新模型的坐标空间重新决策。未知副作用仍按第 1.3 节停止处理。
下表区分初筛与全量配置。全量结果不能当作 `low` 的全量测量。

| 配置 | 坐标 | 命中 | 其他观测 |
| --- | --- | --- | --- |
| Terra，`low` 初筛 | `:normalized_1000` | 39/40 = 97.5% | 中位误差 1.1pt，仅 6 个思考 token |
| Terra，关闭思考，全量 | `:normalized_1000` | 155/160 = 96.9% | 中位误差 1.6pt |
| `claude-haiku-5-5`，关闭思考，全量 | `:pixel` | 150/160 = 93.8% | 16pt 目标命中率 91.7% |

Haiku 每活跃分钟成本为 $0.0044，串行热请求实测 TTFT 为 805ms。
Salix 从美区直连 Anthropic 的 TTFT 估计为 500 至 600ms，尚待实测。
强制 Haiku 使用 `[0..1000]` 后，命中率从 93.8% 降至 17.5%。
禁止给所有模型套用同一坐标提示词。

默认保留 1280w。不得为降低延迟把宽度上限调到 960w 或 768w。
两档实测延迟收益均为 0ms，16pt 目标命中率下降约 15%。
5K 屏先裁活动窗口，再缩至 1280w，避免整屏缩图把图标压成 8×8px 后误点。
通用云 VLM 实测 TTFT 下限约为 550 至 805ms。TTFT 只覆盖模型首 token 等待。
二期通过同一接口接入 Adapter A，在亚太就近 GPU 上运行轻量视觉动作模型。
通过就近边缘接入消除跨洋光纤 RTT，持续向单步 `step.elapsed_ms < 300ms` 推进。该目标尚待验证。

## 6. Mac 本机安全与执行

### 6.1 采集前过滤

1. 用 `SCContentFilter` 显式排除 Comma、QuickChatHost、ComputerUseHost 和 Notch。
2. 同时排除 1Password、Bitwarden、Keychain 和 Apple Passwords。
3. 对活动窗口、整屏和放大区域执行同一过滤。不得依赖 `sharingType = .none`。
4. 在交付帧和提交输入前检查 `IsSecureEventInputEnabled()` 与 `AXSecureTextField`。
5. 任一检查命中时立即拒帧并阻止新动作。已提交动作按第 4.2 节保留回执，丢弃尚未发送的帧。

帧只在内存中流转。禁止写入磁盘、日志、追踪附件或 `cue-backroom`。
模型计量只记录用量和耗时，禁止记录图像载荷。

### 6.2 本地反射与因果帧

本地反射目标为 `<50ms`。接管与 Esc 熔断不等待网络、模型或动画。

1. 在提交前原子检查并登记 `action_id`。Daemon 每会话维护 64 槽幂等环。
2. 对环内重复 ID 返回 `duplicate_action_id`。环外也禁止调用方复用旧 ID。
3. 对指针目标仅做单点 `AXUIElementCopyElementAtPosition` 查询。
4. 仅当同一窗口内存在唯一可信目标时，允许在 ±12pt 内吸附。
5. 严格排除相邻兄弟控件。存在歧义时禁止吸附到兄弟项。
6. 通过窗口级 `RemoteWindowInput` / `BackgroundInputDispatcher` 提交输入。严禁 display HID。
7. 并行驱动 `DaemonCursor`，静态整屏也保持 120fps 滑行（#7914）。不得等待动画结束才回执。
8. 在 SCK PTS 的同一单调时基记录 `post_action_ts_ms`。禁止比较不同主机的时钟。
9. 下一帧请求设 `min_frame_seq = expected_frame_seq + 1`，`min_capture_ts_ms = post_action_ts_ms`。
10. 只接受 `capture_ts_ms >= post_action_ts_ms` 的新帧。不得凭时间先后推断应用已完成动作。

每个活动设备会话只维护一条心跳和一个本地 5s 看门狗。
在 5s 内未收到有效续期时，Daemon 停止输入并释放本次控制权。
本机用户接管或按 Esc 时，必须在 50ms 内切断后续输入，不能等看门狗超时。
若熔断打断了组合动作，按部分提交处理，禁止补发余下事件。

## 7. 分阶段交付与退出条件

每阶段沿用本文定义的动作、回执和互斥规则。
安全约束从首次真实采集和输入起生效。

| 阶段 | 范围 | 退出条件 |
| --- | --- | --- |
| Phase 1 | 文本命令竖切，Adapter B，单台 Mac | 从 `session.start` 走通取帧、动作、因果帧和 `done`。断连不重放，无 IM 或 Task 写入 |
| Phase 2 | 流式语音和打断 | 打断后丢弃迟到的模型结果。已提交动作保留真实回执 |
| Phase 3 | 安全与多屏硬化 | 覆盖负原点、缩放、窗口切换、锁屏、安全输入、跨节点争用和本机接管 |
| Phase 4 | 显式 `handoff`、Adapter A、Pion 和 iOS | Worker 接收后独立取得租约。客户端共用同一协议。独立测量 Adapter A 的延迟 |
| Phase 5 | 删除旧路径 | 迁移所有调用方，验证新路径独立运行，再核对净删行数 |

### Phase 5 删除清单

- 删除 `QuickCuaTask`，基线约 707 行。
- 删除 `CallActor` 中 81 处 `text_only` / QCC 分支，保留普通通话职责。
- 删除 `quick-cua.ts` 旧队列，基线约 1,651 行。

按实际 diff 分别统计新增和删除的生产代码。81 处是分支数，不能直接计入行数。
不得把旧队列、自动重放或持久化控制环迁入新模块。
