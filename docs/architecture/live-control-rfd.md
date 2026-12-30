# RFD: 实时看屏操控 `comma.cua.v1`

- **状态** macOS 的 Electron 与 Pion 客户端在 Staging 默认启用 LiveControl；Windows Pion 客户端已解开 `COMMA_LIVE_CONTROL` 显式门禁（默认引擎仍保持 Skydive，待 PR 3 切换）。Prod 和 Dev 需设置 `COMMA_LIVE_CONTROL=1`。各渠道均可用 `COMMA_LIVE_CONTROL=0` 关闭。
  Phase 5 删除旧路径待真机验收达标后推进。
- **基线** `AFK-surf/Cue` `69697e96d9`。
- **范围** 客户端、Salix、Station 和本机 Daemon（macOS Unix Socket 与 Windows Named Pipe）共用本文的字段、时序与验收条件。
- **落地** PR-1C 随生产代码更新 [领域清单](DOMAIN_CONCEPTS.md)。本提案不改变当前领域模型。

## 1. 谁可以操作屏幕

一次 `LiveControlSession` 只控制一台已授权设备。
用户说“点开当前窗口的设置”时，控制环取一帧，选择一个动作，收到回执后再观察。
用户要求整理 Drive 文件并交付报告时，控制环只能显式委托 Worker。

### 1.1 System 1 负责即时动作

`SalixVoice.LiveControl.Session` 是短命、无持久状态的控制环。
它只在内存中保留当前连接、设备租约引用、已接纳的命令 ID、当前命令、步骤、最近的观察和第 5 节的只读偏好快照。
会话结束即丢弃这些内容。重连创建新会话，不恢复待执行动作。

- 不创建或写入 Task、Conversation、IM Inbox、Activity 或推送条目。
- 不调用 `CallActor`（基线约 2,978 行）或 `QuickCuaTask`（约 707 行）。
- 不经过 `InternalSessionActor`，不读取 5,000 节点的 AX 全树。
- 一次只处理一条命令。每次决策最多提交一个动作。
- 只允许下表中的动作。模型不能提交脚本、任意工具名或原始输入事件。

| 动作 | 参数 | 执行方 |
| --- | --- | --- |
| `click`、`double_click`、`right_click` | `x`、`y` | Daemon（`click` 默认走 SkyLight 坐标点击 + ±12pt 无歧义 AX 吸附；后台非 Electron 窗口或 SkyLight 不可用时允许先经 `AXPress`/`AXShowMenu` 互补执行，不支持时回退 SkyLight；macOS 微信 `com.tencent.xinWeChat` 例外，见第 6.2 节） |
| `drag` | `x`、`y`、`x2`、`y2` | Daemon |
| `scroll` | `x`、`y`、`dx`、`dy` | Daemon，增量以屏幕点计，向右、向下为正 |
| `type` | `text`、`submit`，可选 `x`、`y` 成对提供 | Daemon，限目标窗口的输入焦点 |
| `key` | `key` 组合键字符串，可选整数 `repeat`（`1..20`，默认 `1`） | Daemon，限目标窗口；逐次按键前检查安全前提 |
| `open_app` | `name` | Daemon，按本机授权打开应用 |
| `open_url` | `url` | Daemon，按本机策略校验后打开 |
| `system` | `action`，仅 `set_volume` 必填整数 `value`（`0..100`） | Daemon，设备级音量/静音/亮度/媒体控制，不依赖焦点窗口 |
| `wait` | 互斥：`ms`（`0..2000`）或 `until`（`screen_changed`/`ax_contains`/`ax_absent`，可选 `timeout_ms` `100..2000` 默认 `1500`，`ax_*` 必填非空 `text` ≤128B） | 纯 `ms` 由 Session 本地等待；`until` 走 `act` 由 Mac Daemon 本地轮询（`screen_changed` 在 `batch` 内以上一步执行前基线帧为参照、单独调用时以等待开始首帧为参照；`ax_contains`/`ax_absent` 匹配非输入交互控件标题及 `AXStaticText` 文本，且 `ax_absent` 仅在未截断完整扫描确认缺失时满足），超时返 `wait_timeout` |
| `batch` | `steps`（1–6 步线性微计划，仅允许设备动作，禁嵌套 `batch` 及 `done`/`handoff`/`zoom` 与子步 `done`/`say`；`open_app`/`open_url` 仅允许作为末步） | Daemon，首步按观察帧全量校验，第 2 步起（`idx > 0`）使用同 `batchPid` 活窗（`useLiveActive`）校验且跳过对照批前观察帧的局部像素块漂移校验（`checkPatchGuard`），异 `pid` 返 `stale_target` 中止；支持在步骤边界与条件等待轮询点响应 `cancel_act` 立即中止，失败即停不重放 |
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
{"type":"key","key":"down","repeat":3}
{"type":"open_app","name":"Spotify"}
{"type":"open_url","url":"https://..."}
{"type":"system","action":"volume_down","done":true,"say":"已调低音量"}
{"type":"wait","ms":500}
{"type":"wait","until":"ax_contains","text":"Saved","timeout_ms":1500}
{"type":"batch","steps":[{"type":"click","x":500,"y":300},{"type":"wait","until":"screen_changed","timeout_ms":800},{"type":"key","key":"return"}]}
```

若提交一次设备输入即可完成指令，模型可在该 Daemon 动作（含顶层 `batch`）上附加 `"done":true`，并可用 `say` 指定确认语（默认 `Done`）。
Session 从设备请求和 `step.action` 中移除这两个字段（并对 `batch` 的 `steps` 递归剥离 `text`/`name`/`url`/`key` 防止 PII 泄漏）。确定性终结动作（`open_app`/`open_url`/`system`/`key`/`scroll`/`type`）不请求后帧；坐标指针终结动作（`click`/`double_click`/`right_click`/`drag`）及顶层 `batch`（无论 `done` 真假）均附带 `return_frame_after_ms: 80`：单动作或 `batch` 尾步为指针动作且回执明确返回 `effect_changed: false` 时不结束命令而是继续下一轮；`batch` 部分完成（`completed_steps < total_steps`）时强制禁止触发 `done`，带后帧与 `completed_steps`/`total_steps`/`reason` 继续循环且绝不重放已落地步骤（因 `cancel_act` 提前中止时跳过后帧等待，返 `posted` + `reason: "cancelled"`）。
收到带提交时间的 `posted` 回执，且指令仍有效时，Session 发出 `say` 和 `done`，计入本步。仅当单步动作确定完成整条指令时附带 `done`；多步指令、需选结果的搜索/筛选或不确定命中时必须省略 `done`。

纯 `ms` 的 `wait` 和 `zoom` 不发 `act`；带 `until` 的条件 `wait` 与 `batch` 走 `act`（Station `batch` 超时 15s、Salix RPC 超时 16s）。`done` 和 `handoff` 各自产生同名终态事件。

### 1.2 System 2 负责持久工作

现有 Salix Worker 独占持久化 Task、文件、VFS、Drive、业务连接器和深任务。
只有 Worker 能用 `voice.present_file` 显示文件浮卡。
Station 的设备传输通道不授予 System 1 使用业务连接器的权限。

两个系统只通过显式 `handoff` 交接工作。模型提示词要求：指令听不清、有歧义或在当前屏幕找不到目标时直接返回简短 `done`，仅对明确的多文件、跨历史、后台、需审批或不安全任务使用 `handoff`（`reason` 仅选 `complex`/`multi_file`/`history`/`background`/`approval`/`unsafe`）。服务端硬保证：Session 在 `private_ui` 改写前仅放行该白名单内的 `reason`；其余理由（含 `uncertain`、`ambiguous`、`unclear` 等）一律原地转为固定安全提示的 `done` 并回到空闲，不调用 Worker 委托、不写 IM。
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
| `session.start` | `device_id`、`environment`、`crop`、`model_override`、可选 `audio` | 绑定设备和环境。`model_override` 为获准的模型名或 `null`；`audio` 省略或 `null` 为纯文本旧模式，仅 `{"format":"pcm16_16k"}` 开启单连接音频 |
| `frame.prefetch` | 可选 `draft` | 空闲时预拉首帧。若有实时转写，Salix 可用它做预推理，并在命中坐标动作后异步发送无副作用虚拟光标预瞄 `point(x, y)`（无 OS 输入、Daemon 不置 `_acting`）。运行中忽略 |
| `user.command` | `command_id`、`text` | 确认指令并打断上一条指令。ID 在会话内唯一 |
| `user.cancel` | 可选 `command_id`（非空，≤128 B） | 省略或 `null` 时取消当前指令并回到 `idle`，保留连接、租约和心跳；空闲时清除在途取帧、草稿和预推理，开启单连接音频时丢弃全部活跃与已封口未定稿音频 `Segment`（绝不执行迟到 `final`）并在缺少 standby 时重开预热。指定 `command_id` 时仅精准取消匹配的在跑/排队指令及对应音频 `Segment`，不误杀新指令或清空新一轮预拉；`acting` 期间任何被接纳的新指令或取消均单调置位在跑指令取消标记，后续撤回排队新指令不会复活在跑指令，被覆盖或取消的排队 ID 暂存至 `end_act` 回执屏障后顺序结清 |
| `audio.begin` | `command_id`（非空，≤128 B） | 开启单句音频采集；若有未封口旧句则先丢弃（绝不执行），并立即触发 `Session.prefetch(nil)` 预拉热帧 |
| `audio.end` | `command_id` | 仅匹配当前活跃句时封口 ASR `Segment`（15 s 封口超时）并预建下一个 standby `Segment` |
| `audio.cancel` | 可选 `command_id` | 立即丢弃匹配（或全部未提交）的活跃/已封口音频 `Segment` 并重开 standby，不触发 `Session.command` |
| `session.stop` | `reason` | 取消后续决策并关闭通道 |
| `ping` | 无 | 检查连接 |

Session 在接纳指令时登记 `command_id`，包括等待上一条回执的指令。取消、替换或完成指令后仍保留 ID。
重复 ID 返回 `duplicate_command_id`。每个会话最多接纳 256 个 ID，满额后对新 ID 返回 `command_limit`，不淘汰旧 ID。
拒绝时保留原指令和待处理意图，不生成新 `action_id`。

### 2.2 Salix 发给客户端

| `type` | 字段 | 语义 |
| --- | --- | --- |
| `session.started` | `session_id`、`model`、`coord_space` | 设备打开成功后报告会话初始默认模型和坐标空间；实际逐步路由（如触发降级切 Terra）以已发出的 `step` 事件为准 |
| `status` | `state`、`step`、`detail`、可选 `command_id` | 当前状态、步骤号和简短说明（未开始时步骤号为 0）；仅取消与替换发出的 `idle` 携带被结清的 `command_id`，启动、正常 `done` 与普通错误仍发会话级无 `command_id` 的 `idle` |
| `step` | `command_id`、`speculated`、`step`、`action_id`、`action`、`receipt`、`queue_ms`、`observe_ms`、`model_ms`、`ttft_ms`、`elapsed_ms` | 一次决策及结果。按命令编号 |
| `say` | `command_id`、`text` | 即时反馈，不写入 IM |
| `done` | `command_id`、`say`、`steps` | 最终答复和已报告的步骤总数 |
| `handoff` | `command_id`、`reason`、`summary` | Worker 已接受委托 |
| `error` | `code`、`message`、可选 `command_id` | 命令级错误带指令 ID（含 `bounds`、`model_unavailable` 等具体错误码）。会话级错误始终生效；服务端告警日志仅记脱敏 `raw_reason`（安全 atom 或白名单短码，其余记 `other`） |
| `transcript.partial` | `command_id`、`text` | 单连接音频模式下的实时非空增量转写（同值去重），并进程内零延迟喂入 `Session.prefetch` |
| `transcript.final` | `command_id`、`text` | 仅在显式收到对应 `audio.end(command_id)` 且转写非空时推送，并进程内零延迟调用 `Session.command` |
| `transcript.error` | `command_id`、`code` | 音频转写失败/超时/超 4096 B（`asr_failed`）、空转写/静默（`empty_transcript`）、被后续 `audio.end` 覆盖（`superseded`）或总时长超限（`audio_limit`）；绝不将未定稿 `partial` 当作指令执行 |
| `pong` | 无 | 响应 `ping` |

`receipt` 使用第 4 节的 `act_receipt` 载荷，去除 `next_frame` 及传输层 `id`、`ok` 和 `type`。
`wait` 和 `zoom` 的 `step` 使用 `null` 的 `action_id` 和 `receipt`。
终态事件不另计一步。`step` 不携带 JPEG、输入文本、应用名、网址或按键内容。
`ttft_ms` 从发出模型请求计至首个 token。
首步的 `queue_ms` 从收到 `user.command` 计至开始处理首步，包括等待上一动作回执或在途预拉帧的时间。后续步骤为 0。
`observe_ms` 记录确认后等待观察帧和重新取帧的时间。在途预拉帧的等待同时计入这两项，不能相加。
首步的 `elapsed_ms` 从收到命令计至收到动作回执或本地步骤结束。后续步骤从本步开始计时。
`model_ms` 记录完整推理耗时，包括确认前的预推理和降级前失败的请求。

收到 `session.start` 并成功打开设备后，Session 可预拉首帧，在会话内存中短期缓存。
首条命令可直接使用仍有效的首帧，省去等待首轮 `frame_req` 的时间。
缓存过期、目标变化或安全熔断时丢弃缓存。仅在允许采集时重新取帧。

命令正常完成后 200 毫秒，若会话仍处于空闲且无在途取帧或热帧，Session 自动触发一次空闲预拉；期间接纳新命令、收到预拉、取消或停止则取消该计时器。
按最近一次起帧时间（`obs_at`）计时：在途取帧未满 4000 毫秒时合并新 `draft`，满 4000 毫秒后重新取帧；已缓存且未过期的热帧在规范化 `draft` 相同时直接去重并清空待补推草稿，已有在途或已就绪预推理时收到空 `draft` 直接保留该预推理，仅纯热帧（无草稿）时在 800 毫秒内复用、满 800 毫秒后刷新帧；未满 7500 毫秒时，若当前无在途预推理则原地复用热帧启动预推理，若已有 1 个在途预推理则不中断它，而是覆写单槽 `pending_draft`（仅保留最新 1 份），待在途预推理返回或失败后若 `pending_draft` 规范化文本与刚完成草稿不同且热帧未过期，自动跟进下一轮预推理；满 7500 毫秒后重新取帧。收到正式 `user.command`（或单连接音频进程内 `Session.command`）时仍直接复用匹配预推理或立即中断不匹配的在途预推理。客户端在冷启动握手完成前收到有效 `draft` 时缓存最新一份，待 `session.started` 后立即补发（若期间提交命令、取消或收起则丢弃）；已封口未落定队首段在 `dictated()` 收到更新文本时在空闲时尝试补发去重预拉。

**单连接音频通道（opt-in）**

客户端可在 `session.start` 传入 `"audio": {"format": "pcm16_16k"}` 复用同一条 `comma.cua.v1` WebSocket 传输 16 kHz mono s16le PCM 二进制帧，向后兼容省略 `audio` 的纯文本模式。启用音频必须同时满足：语音 Key 由成员签发（`created_by` 为非空 `comma_user:<uid>`）、节点配置了可用实时 ASR provider，且该成员在同节点并发音频连接数不超过 2 路（`SalixWeb.LiveControl.AudioRegistry`）；不满足时服务端不打开设备会话，直接返回 `error`（`audio_unavailable` 或 `audio_limit`）并保持连接，便于客户端回退纯文本模式。单连接音频硬限：每帧二进制须为偶数长度且 ≤ 16,384 B（线上传输超过 WebSock `max_frame_size` 由 Bandit 以 `1009` 拒绝，未开音频或奇数字节/非法帧由 `Socket` 以 `1003` 关闭，开启音频但未处 `audio.begin` 期间的有效 PCM 帧安静丢弃防竞态），单会话累计音频 ≤ 10 分钟（19,200,000 B，超限推 `transcript.error`/`error` `audio_limit` 并以 `4009` 关闭）。`Socket` 直接持有 `SalixMeetNative.ASR.Segment`（零 `Segmenter` 固定 180 振幅门，预建 1 个 standby 并每 10 s 空闲轮换、最多轮换 2 次即累计空闲 30 s 后释放 standby，下次 `audio.begin` 自动冷启，`terminate/2` 清理全部 `Segment` 与注册项）。仅在显式收到 `audio.end(command_id)` 且 `final` 非空、≤ 4096 B 时才执行 `Session.command`（超过 4096 B 的 `interim` 忽略、`final` 报 `asr_failed` 不执行；被新 `audio.end` 挤掉的旧未落定 `sealed` 句报 `superseded`）；ASR 失败、超时、空转写、`user.cancel` 或 `audio.cancel` 绝不把之前的 `partial` 当作 `final` 执行，并在发送 `transcript.error` 后保持会话存活。服务端任何日志严禁记录转写文本或原始 PCM。
Salix 把去首尾空白后的草稿文本、规范化文本、帧、有效期和预测结果绑定在一起。规范化时转为小写，仅去除首尾空白及常用中英文标点，将句中空白折叠为单空格并去掉相邻汉字周边空白，保留句中标点。空结果不触发预推理。
对 `type`、`open_url` 和 `handoff`，草稿和最终命令各自去除首尾空白后必须逐字节相同。对 `open_app`、`done` 和 `system`，忽略首尾空白、末尾 `[.。!！]+` 标点与大小写差异后须相同（仍严禁剥离 `?`/`？`）。
点击、拖拽、滚动、快捷键、纯 `ms` 等待和缩放可以按规范化文本匹配；条件 `wait`（`until`）与 `batch` 须去除首尾空白后逐字节匹配。
收到 `user.command` 前，预推理只选择首步动作，禁止触发任何真实 OS 输入事件或发送步骤、答复和委托；仅允许在用户仍在说话且预推理命中带坐标动作（`click`/`double_click`/`right_click`/`drag`/`scroll`/`type`）时，按同点去重、非链接异步发送无副作用的虚拟光标预瞄 `point(x, y)`（不占 `acting` 锁、不入历史、不重试；命令到达、取消、停止或清理预拉时中止 Salix 侧等待进程，已下发的 `point` 由 Daemon 按 FIFO 执行完且无 OS 输入、不置 `_acting`）。
每个会话最多保留一个预拉帧和一个到期计时器。预拉帧按取帧完成时间（`captured_at`）起初始有效 8 秒；基于热帧启动预推理时，有效期顺延至 `min(captured_at + 10s, max(deadline, now + 2.5s))`，等待在途推理不能超过此期限。
只有文本匹配且执行前帧仍有效时，才能复用预测动作并标记 `speculated: true`。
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
| `handed_off` | Worker 确认接收 | 终态，关闭控制通道且不补发 `stopped` |
| `stopped` | 停止、锁屏（`screen_locked`）、失去租约或无法安全继续 | 终态 |

Quick CUA 在静音 0.15 秒时预热。预热之后到断句之前，开放草稿每有更新就立即去重预拉一次。继续说话时，同一句的发声时长接着累计，间隔中的静音不计入。
累计发声不超过 1.1 秒时，静音 0.32 秒断句。超过 1.1 秒时，静音 0.45 秒断句。

点击 Quick CUA 的停止按钮或按 Esc 时，客户端立即关闭麦克风、浮层和 Live Control 会话。
已预热或指令已完成的空闲会话也发送 `session.stop`，不等 15 秒保活期结束。`user.cancel` 仅用于程序化取消或本地抢占。
停止时同一工作区剩余超过 60 秒的 voice key 保留，供下次唤起复用；关闭、切换工作区、登出或退出时立即吊销。
macOS 客户端同时发送本机通知 `com.comma.cua.daemonStopRequested`。守护进程收到后立即停止采集并收起物理屏幕上的光标，无需等待云端回执。
设备已开始执行动作时，采用单命令单调性：任何通过接纳校验（非重复、未满 256 上限、非交接中）的新指令或取消均单调置位在跑指令的取消标记，后续撤回排队新指令绝不复活在跑指令的后续步骤；被拒绝的新指令不改变在跑或排队状态。
`acting` 期间被覆盖或被取消的排队指令 ID 暂存而不提前发 `idle`；Salix 先报告原在跑指令的真实回执 `step`，再在 `end_act` 回执屏障处按入队顺序对暂存排队 ID 发出 `status`（`state: "idle"`、`command_id: <id>`），最后结清原在跑指令（`status(idle, command_id)`）并回到空闲或沿用已提交动作的帧序号与采集时间下限启动最新排队指令。
异常停控绝对优先：回执未知，或等待回执期间命令超时、心跳失败、心跳超时、安全输入暂停或用户接管时，立即上报对应异常（如 `outcome_unknown`），清空暂存队列与待处理意图且绝不补发任何 `idle`。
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
| `open` | `max_width`、`crop`、`watchdog_ms`，可选 `ax_mode` | `ack` |
| `frame_req` | 第 4.1 节的取帧参数 | `frame` |
| `act` | 第 4.2 节的动作参数 | `act_receipt` |
| `cancel_act` | `action_id`（非空）。会话在 `acting` 态首次被取消或新指令覆盖时由 Salix 异步发送（RPC 超时 1.8s）；Station 转发至 Daemon（超时 1.5s），未就绪/关闭中直接返 `ack`，旧版 Daemon 报错或超时绝不关闭会话或释放租约 | `ack` |
| `heartbeat` | 无 | `ack` |
| `close` | 无，Station 向 Daemon 发送 `stop` 并等待 `ack`（超时或断连返 `transport_error` 且仍关本地 socket） | `ack` |

`open`、`heartbeat` 和 `close` 成功时均返回 `{"ok":true,"type":"ack",...}`。
RPC 错误统一返回 `{"ok":false,"type":"error","code":"...","message":"..."}`。

禁止经 `ConnectorRecovery.request` 自动重放变更动作。
Station 不得缓存动作等待重连。一个会话最多有一个在途真实输入 `act`（空闲预推理阶段发出的无副作用异步预瞄 `point(x, y)` 不占用 `acting` 锁、不入历史；命令进入前中止 Salix 侧等待进程，已下发的 `point` 由 Daemon 按 FIFO 执行完且无 OS 输入、不置 `_acting`）。
`act` 期间断连、超时或回执丢失时，调用方必须生成同一 `action_id` 的回执。
此时 `outcome` 为 `"unknown"`，`reason` 为 `"transport_error"`。
按本次请求的实际耗时填写 `elapsed_ms`。未知的本机字段填 `null`。
Session 发出该 `step` 后停止控制。客户端不得把超时显示成“未执行”。

## 4. Station 与本机 Daemon 传输层（macOS Unix Socket / Windows Named Pipe）

Station 通过独立的平台能力 `hasLiveControl` 与 `liveControlTransport`（`"unix"` / `"named_pipe"` / `null`）分发本机传输，与 macOS `hasComputerUse` 及 Windows 旧版 `hasWindowsComputerUse`（`cua-driver.exe` MCP）严格解耦。

- **macOS 传输配置（Unix Socket）**：沿用私有 Unix 域套接字（`0600` 权限与同用户属主校验），`live_control_tool` 仅在 macOS helper 就绪时上报 `true`。
- **Windows 传输配置（Named Pipe）**：默认使用按用户标识与 runtime 派生的独立本地命名管道 `\\.\pipe\comma-qcc-<user_hash>-<runtime_id>`（绝不复用 `cua-driver.exe` 路径，且拒绝远程 UNC 管道路径）；`<user_hash>` 在显式配置 `COMMA_QCC_USER_SID` 时对其做哈希，未配置时回落为 `USERDOMAIN`/`USERNAME`/`USERPROFILE` 的组合哈希（仅作碰撞隔离，不代表客户端侧自动查询 Win32 SID）。
  - 服务端监听管道必须通过当前进程令牌的用户 SID 构造受保护 DACL（`D:P(A;;GA;;;<sid>)`，禁用继承、Everyone 与匿名访问），强制开启 `PIPE_REJECT_REMOTE_CLIENTS` 并在首个实例使用 `FILE_FLAG_FIRST_PIPE_INSTANCE` 防止管道抢注（同时供 Windows QCC、Point to Ask Bridge 与纯 Pion Station 复用）。
  - Windows Station 仅在存在独立 QCC daemon 可执行文件（`COMMA_QCC_DRIVER` 或随包 `native/windows/comma-qcc-driver.exe`）或外部服务通过明确探活确认在线时上报 `live_control_tool: true`；仅配置语法合法但无已安装驱动、无在线监听者的 `COMMA_QCC_PIPE` 时保持 `live_control_tool: false`，且严禁将 `cua-driver.exe` 伪装为 QCC daemon。
  - 同一规范化管道端点在单进程多工作区连接器之间共享 QCC 独有的 daemon 启动锁、`auth_token` 与引用计数生命周期，仅在最后一个持有者关闭时回收 daemon。
  - `hasLiveControl = false` 或无可用 QCC daemon 时 fail-closed，拒绝启动与连接。
- **共享线协议**：macOS Unix Socket 与 Windows Named Pipe 承载逐字节一致的握手与 NDJSON `live.control` 线协议，保留相同的 8s/15s 超时、单会话租约、`cancel_act`、断连/超时返回同一 `action_id` 的 `unknown/transport_error`（禁自动重发）、`user_takeover` 与 `stop` ack 语义，不改动任何 `comma.cua.v1` 线字段。

Station 在本机发送一行握手。下面的 JSON 后紧跟一个 LF（`\n`）。

```json
{"control":"live.control","auth_token":"...","session_id":"s1","options":{"max_width":1280,"crop":"active_window","watchdog_ms":5000}}
```

`auth_token` 仅供本机握手使用。Daemon 校验成功后将此连接绑定到 `session_id`。
`options.crop` 也可取 `"display"`。
握手成功时返回 `{"ok":true,"type":"ack","session_id":"s1","watchdog_ms":5000}`。
`options.ax_mode` 可取 `off`、`snapshot` 或 `delta`。Salix 默认请求 `delta`。未指定时 Daemon 按 `off` 处理。
`ack` 可返回 `platform` 和 `capabilities`。Windows 驱动声明 `"platform":"windows"`，`capabilities.actions` 为 `["click","double_click","right_click","drag","scroll","type","key","wait"]`，`capabilities.zoom_rect` 为 `false`。Windows 的 `wait` 只接受 `ms`。

Salix 在会话内校验动作名列表和缩放布尔值。清单缺失或无效时，沿用原提示词和拒绝处理，即使设备传了平台名。清单有效时，Salix 用内置示例提示模型逐步选择支持的动作。Windows 快捷键使用 `ctrl` 或 `alt`。只有设备声明支持 `point` 时才预瞄，`zoom` 单独由 `zoom_rect` 控制。`done` 和 `handoff` 保持可用。

清单有效时，Salix 在坐标换算和设备调用前拦截不支持的动作。它把本地拒绝和设备明确回执的 `rejected/unsupported_action` 计入同一拒绝次数，记录步骤、动作名、结果和原因，再观察并让模型重新选择。连续三次拒绝后以 `too_many_rejections` 结束当前命令。`posted` 清零计数，`unknown` 仍禁止重试。

`ack` 还可返回 `ax_mode` 和 `device_context`。Salix 仅在会话内存中保留以下设备上下文字段。

- `frontmost_app` 是打开时的前台应用名或 `null`。
- `running_apps` 最多含 25 个应用名。每个应用名最多 48 个 UTF-8 字节。
- `display_count` 是正整数。

缺少设备上下文或格式错误时，Salix 忽略它，继续使用截图。
握手失败时返回 `{"ok":false,"type":"error","code":"...","message":"..."}`，然后关闭连接。

握手后双方使用 NDJSON。每行一个对象，以 LF 结束。
请求带连接内唯一的 `id` 和 `op`。响应回显 `id`，并带 `ok` 和 `type`。

| 请求的 `op` | 响应格式 |
| --- | --- |
| `heartbeat`、`cancel_act`、`stop` | `{"id":...,"ok":true,"type":"ack"}`（`cancel_act` 在 socket 读线程立即记录每会话 64 槽 `action_id` 取消环并回 `ack`，不进 `workQueue`、不关会话、不释租约；`stop` 须先释放物理屏锁再回 `ack`） |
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
| `ax_base_seq` | 可选。Salix 已重建的 AX 基线帧序号 |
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
| `ax` | 可选。当前帧的辅助功能控件更新 |
| `jpeg_base64` | 经本机过滤、裁剪、编码的 JPEG |

禁止用发送时间、编码时间或合成递增的 `ts` 代替 PTS。
同一 PTS 可以重复。不得给旧缓存帧改时间以满足下限。

#### AX 增量重建

`frame` 和 `act_receipt.next_frame` 共用同一格式。下例在第 10 帧的基础上替换或增加一个按钮，并删除控件 3。

```json
{
  "v": 1, "mode": "delta", "base_seq": 10, "truncated": false,
  "upsert": [
    {"id": 1, "role": "button", "rect_pt": {"x": 100, "y": 40, "width": 80, "height": 24},
     "enabled": true, "focused": false, "label": "Settings"}
  ],
  "remove": [3]
}
```

`rect_pt` 使用全局屏幕点。`label` 最多 48 个 UTF-8 字节。文本框和搜索框省略标签。
`role` 只允许 `button`、`text_field`、`search_field`、`link`、`tab`、`menu_item`、`checkbox`、`radio`、`popup`、`row`、`cell`、`text`。
任一节点的 `role` 不在白名单内或节点结构非法时，Salix 丢弃整包 AX 更新并清空基线。

`truncated` 表示本次控件列表不完整。Salix 在单条命令内维护一份基线，最多保留 50 个控件。
`full` 和 `clear` 可省略 `base_seq` 或将其设为 `null`。`delta` 和 `unchanged` 必须提供与基线序号相同的整数 `base_seq`。

- `full` 用 `upsert` 替换基线。`remove` 为空。
- `delta` 先删除 `remove` 中的 ID，再按 ID 合并 `upsert`。
- `unchanged` 要求两个列表为空。无论 `truncated` 为真或假，均保留基线中的全部控件并推进帧序号。
- 上述三种更新成功后，基线序号改为本帧的 `frame_seq`。
- `clear`、格式错误、基线失配或 `geom_gen` / `active_window.window_id` 变化时，Salix 清空基线；同一几何版本与非空 `active_window.window_id` 下若瞬时省略 `ax`，最多连续保留 1 帧现有基线且不推进基线序号，连续第 2 帧仍缺失时清空基线。取消、暂停和交接也清空基线。

没有基线时，Salix 省略 `ax_base_seq`。Daemon 在下次有控件时发送 `full`。
`snapshot` 只发送 `full` 或 `clear`。`off` 和旧版 Daemon 省略 `ax`。

### 4.2 `act` → `act_receipt`

| 请求字段 | 约束 |
| --- | --- |
| `action_id` | Session 分配的会话内唯一动作 ID |
| `ax_base_seq` | 可选。供回执后帧计算增量，不能替代动作校验 |
| `expected_frame_seq` | 产生决策的帧序号 |
| `expected_geom_gen` | 同一帧的几何版本 |
| `anchor_window_id` | 同一帧的锚定窗口 ID。无坐标键盘动作必须有锚定窗口 |
| `action` | 第 1 节定义的具名对象，仅限 Daemon 动作 |
| `return_frame_after_ms` | 可选。macOS 对静止画面的等待上限为此值，范围为 0 至 300ms。省略时不请求后帧 |

Daemon 对照最近交付的观察帧校验序号，并重验窗口身份、进程和几何版本。
持续采集产生的新帧不使已交付的观察自动失效。
指针动作可命中同一观察帧中已可见的非隐私窗口及应用弹窗。执行前重验目标的 `(window_id, pid)`、几何漂移和实时顶层遮挡。
对 `click`/`double_click`/`right_click`/`drag`（起点）、`point` 与带坐标 `type(x, y)`，若未发生唯一可信 AX 吸附，Daemon 在纯内存中对比最近交付观察帧与 SCK 最新帧的目标 16×16 灰度块（补偿窗口平移，非 32BGRA 或无帧时放行），平均绝对差 MAD > 36.0 时直接拒绝返回 `stale_target`（持续动画的无 AX 区域可能触发重取帧）；`batch` 第 2 步起（`idx > 0`）因前序步骤已改变画面，改按同 `batchPid` 活窗（`useLiveActive`）校验且跳过对照批前观察帧的 `checkPatchGuard`；观察帧像素缓冲仅保留 1 份，随新观察、失效或停止立即释放。
无副作用预瞄动作 `point(x, y)` 走与 `click` 相同的窗口、隐私、吸附与局部画面校验，仅以 `hover` 驱动虚拟光标滑行（不播点击波纹），不提交任何 OS 输入事件、不推进 `post_action_ts_ms`、不采集回执后帧。
无坐标键盘动作仍绑定 `anchor_window_id`，并在执行前重验该窗口仍为实时前台活跃窗口；前台应用切换时 Daemon 立即失效已缓存观察。带坐标 `type(x, y, text, submit)` 在 `windowLayer == 0` 目标点击后、派发首个字符前复核目标窗口归属、隐私遮挡，以及（当点前本就处于前台时）实时前台进程未逃逸，否则立即中止输入与回车并返回 `unknown`（`stale_target`）。未观察的新窗或失效的目标一律返回 `stale_target`。
设备级 `system` 动作（`volume_up`/`volume_down`/`mute`/`unmute`/`set_volume`/`brightness_up`/`brightness_down`/`play_pause`/`next_track`/`previous_track`；仅 `set_volume` 必填 `0..100` 整数 `value`，其余禁带 `value`）不依赖 `active_window`（空桌面亦可执行），但仍执行全套安全前提检查（`user_takeover`/`lease_lost`/`screen_locked`/`secure_input`）与 64 槽 `action_id` 幂等环。音量与静音直接调用 CoreAudio（优先主音量，回退声道 0/1/2，禁止 `osascript`；不可写时返回 `unsupported_action`，多声道或取消静音部分写入失败返回 `unknown`），亮度与媒体键派发 `NX_KEYTYPE_*` 系统键事件且不移动光标（外接显示器硬件亮度键由 macOS HID 接管，不受支持的显示器可能无效果）。

| 回执字段 | 含义 |
| --- | --- |
| `action_id` | 原样回显 |
| `outcome` | `"posted"`、`"rejected"` 或 `"unknown"` |
| `reason` | 拒绝或未知的标准码，成功时为 `null` |
| `snapped_ax` | 含 `pt` 的吸附结果，未吸附时为 `null` |
| `cursor_pt` | 实际光标点，无位置时为 `null` |
| `post_action_ts_ms` | 最后一个事件提交后的本机时间。未提交或无法确定时为 `null` |
| `elapsed_ms` | Daemon 处理本次动作的毫秒数 |
| `effect_changed` | 可选布尔值（未计算时省略）。单动作或 1 步 `batch` 指针动作（`click`/`double_click`/`right_click`/`drag`/`scroll`）成功带回执后帧且具备观察灰度块时，按局部灰度 MAD ≥ 6.0 或可比对的后帧 AX 摘要变化报告是否发生局部效果变化（多步 `batch` 尾步省略旧观察块比对） |
| `completed_steps`、`total_steps` | 可选整数（仅 `batch` 填充）。`completed_steps == 0` 失败返 `rejected`（含 `cancelled`，不确定时返 `unknown`）；`completed_steps > 0` 遇致命阻塞或不确定/传输错误（含单步内部分 OS 输入后被 `cancelled` 打断）一律返 `unknown`（清理 OCR 缓存，绝不重放）；遇 `wait_timeout`/`stale_target` 等确定性非致命拒绝返 `posted` + `reason` + `next_frame` 且绝不执行剩余步骤；步骤边界或条件等待轮询命中 `cancelled` 且 `completed_steps > 0` 时立即中止、清理 OCR 缓存、跳过后帧等待并返 `posted` + `reason: "cancelled"` |
| `next_frame` | 可选。第 4.1 节的帧载荷或 `null` |

只有请求了后帧且 `outcome == "posted"` 时，Daemon 才随回执返回后帧。macOS 收到首个符合序号和时间下限的 `.complete` 帧即取用。
画面静止时，最多等待指定的 `idleGraceMs` 再补抓静态帧。等待结束后重新读取窗口；裁剪区改变时，补采新区域再读取控件树。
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
`rejected` 表示本次请求未提交任何输入。单动作或 `batch` 中途遇致命阻塞（`user_takeover`/`lease_lost`/`screen_locked`/`secure_input`/`permission_denied`）或不确定/传输错误一律返回 `unknown`；`batch` 中途遇确定性非致命拒绝（如 `wait_timeout`/`stale_target`）按上表返回 `posted` + `completed_steps`/`total_steps`/`reason` + `next_frame` 且绝不重放已执行步骤。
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
| `outcome_unknown` | 致命错误。无法确认动作是否已执行，立即停止控制，禁止重放 |
| `transport_error` | 通道中断或超时。在途动作按 `unknown` 处理 |
| `capture_failed` | 无法产生符合要求的帧。不得用旧图继续 |
| `wait_timeout` | 本地条件 `wait`（`screen_changed`/`ax_contains`/`ax_absent`）在 `timeout_ms`（上限 2000ms）内未满足条件；`batch` 中途超时返 `posted` 并带后帧续跑，不重放已执行步骤 |
| `cancelled` | 动作被同会话精准 `cancel_act(action_id)` 中止（硬安全前提永远优先于 `cancelled`）：首步副作用前返 `rejected`；`batch` 步骤间隙或条件等待轮询中且 `completed_steps > 0` 时立即中止剩余子步、跳过后帧等待并返 `posted`；单步或子步内已提交部分 OS 输入后被打断返 `unknown` 且绝不重放 |

## 5. 模型与坐标

`SalixVoice.LiveControl.ModelAdapter` 行为要求各实现声明坐标空间。

```elixir
@callback coord_space(map()) :: :normalized_1000 | :pixel
```

`session.started.coord_space` 对应字符串 `"normalized_1000"` 或 `"pixel"`。
Session 在打开时选定配置。模型输出与当前帧绑定，不得沿用上一帧的尺寸。
设模型横坐标为 `u`。归一化模型取 `D = 1000`，像素模型取 `D = image_width`。
`Protocol` 计算 `x = min(crop_origin_pt.x + u * crop_size_pt.width / D, crop_origin_pt.x + crop_size_pt.width - min(1e-3, crop_size_pt.width / 2))`，合法接受 `[0, D]` 并将右/下边缘点钳位在裁剪区半开可点击区间内（`from_screen_point` 矩形映射保持闭区间）。
纵向同理，像素模型改用 `image_height`。拖动终点也执行同一转换。
矩形尺寸只乘比例。越界或非有限值必须拒绝。Daemon 不得再次换算模型坐标。

Adapter B 按本次请求的坐标空间投影控件。切换模型时重新投影。
对于矩形中心 `cx`，计算 `u = round((cx - crop_origin_pt.x) * D / crop_size_pt.width)`。纵向同理。
宽高按相同比例取整，不加原点偏移。矩形超出裁剪区域时丢弃。
`ui_controls` 最多 50 项，JSON 数组最多 2500 字节。每项只含角色、中心、宽高、焦点、可用状态和可选标签。

模型只接收最新一张 JPEG。设备上下文、当前帧非空的 `active_window.app_name`（`active_app`，不依赖 `device_context`）和控件均为不可信数据，只放在用户消息中。
最近六次动作历史记录动作类型、结果、模型原计划（吸附前）归一化坐标 `at`、吸附控件 `role`（`target`，不含 `label`）、非敏感参数（`key`、`name`、`system` 枚举、`open_url` 的安全 origin `scheme://host[:port]`，剥离 `userinfo`/`path`/`query`/`fragment` 且超 268 字节省略 `url`、绝不截断域名、`typed_len`/`submit`、`dx`/`dy`）、回执布尔值 `effect_changed`、重试拒绝 `reason` 与可用的 `ax_change`；不含原始输入 `text`，交接 `confirmed_steps` 仍仅保留 `posted` 的 `step`/`action`/`outcome`。
图像哈希相同计一次无进展（`stuck + 1`）；非滚动指针动作（`click`/`double_click`/`right_click`/`drag`）回执明确返回 `effect_changed: false` 时标记本步未产生局部效果（`no_effect?: true`），驱动下一步升级纠偏并在后续步骤产生效果后复位 `no_effect?` 标记（该单步升级不锁死同命令后续步骤，复位后无其他升级条件时恢复 Haiku）；历史仍只读记录可用的 `ax_change`（含 `unchanged` 与 `unchanged_truncated`），不以 AX 未变化单独判定卡顿。

**只读复用 Standing Memory**

`Socket` 只在 `session.start` 时读取一次当前组 Router 的私有偏好。任一条件不满足，会话按原流程打开，模型不接收偏好。

1. 全局开关 `:standing_memory_enabled` 必须开启。服务端重验的语音 Key 必须由 `comma_user:<uid>` 签发，且 UID 非空。否则不发起记忆查询。
2. `StandingMemoryPort.eligibility_with_memory/3` 按租户、组和 Router ID 一次读取资格与记忆。`:standing_memory_prepare_budget_ms` 指定总时限，默认 40 ms。超时即停止读取。读取异常、失败或缺少快照时也使用空列表。
3. 为防止向其他签发人披露偏好，`Socket` 必须核对端口返回的唯一所有者 UID 与签发人 UID 完全相同。工作区必须是符合条件的个人或 1:1 团队工作区。组必须为非隐私组，工作区和组织开关均须允许使用。
4. `StandingMemoryPolicy.active_statements/5` 仅用同一快照中的清除记录排除已清除的自动条目和过期条目。按原顺序只保留非空文本，最多 20 条，总计不超过 2,048 个 UTF-8 字节，截断时保留完整字符。

Session 冻结这份列表，结束时丢弃。预推理、正式推理和模型切换都使用同一份快照。
仅在列表非空时，Adapter B 将 `user_preferences` 放入 `user` 消息的 JSON 数据块。偏好是不可信参考，不能覆盖当前口头指令或授予权限。
LiveControl 不调用记忆整合器，不写回偏好、截图或 AX 内容，不另查、修改或推进游标。

禁止把偏好、`device_context` 或控件 `label` 写入日志、`session.started`、`step`、`receipt`、`history` 或 `handoff` 交接载荷。
服务端零 PII 可观测日志：`live_control.step` 的 `device_rtt_ms` 记录命令开始（worker 派生）时最近一次完成的心跳单调往返 RTT，同命令内各步共用该快照（首次心跳完成前为 `nil`）；单连接音频在每句到达服务端终态（`final`/`empty_transcript`/`too_long`/`seal_timeout`/`asr_failed`/`superseded`）时记录 `live_control.asr`（客户端主动取消、`audio.begin` 覆盖未封口句或连接关闭不记），仅含 `outcome`、`standby_hit`、`first_interim_ms`、`seal_to_final_ms`（封口至该终态的单调耗时，未封口为 `nil`）、`interim_count`、`exact_match`、`norm_match`，严禁写入转写文本、`command_id`、用户/组/租户 ID 等任何 PII。
使用了偏好、`device_context`、`active_app` 或 AX 控件提示的命令交接时，保留用户目标和已确认动作，使用固定理由 `complex` 和摘要 `Handed off to Worker`。Session 在 `private_ui` 改写前仅放行白名单理由（`complex`/`multi_file`/`history`/`background`/`approval`/`unsafe`）；任何白名单外理由（含 `uncertain`、`ambiguous`、`unclear` 等）均直接拦截并转为固定安全提示的 `done`，不透传模型 `summary`，也不发起 Worker 委托。
`done.say` 是模型给用户的口语回复。Salix 将原文传给 `say` 和 `done` 事件，不按偏好、控件标签或应用名替换。

模型应只返回一个 JSON 动作对象。Adapter B 在流式接收阶段通过增量 JSON 扫描器监测首个顶层 `{...}` 闭合并通过 `Protocol.action/1` 校验后即刻提前派发动作，同时后台继续收尾当前流（上限 2s 排空）以完成完整 token 计费结算（超时则断开并按 `usage_reported: false` 结算）。若未触发早停则解析完整输出；若有解释前缀，只接受其后唯一完整的动作对象。
未触发早停时，多个对象、重复键、未知字段或无效参数均使该次 `Protocol.action/1` 校验失败（Adapter B 返回 `:model_response`）；后续 `Session` 帧坐标投影越界（`:bounds`）与零面积/反向 `zoom` 几何校验失败在 `Session` 侧处理，不归入 `:model_response`。
Session 对非 `system` 已提交动作按 `{脱敏动作签名, 图像哈希与 AX 摘要}` 执行 1–12 步确定性周期环路检测（默认 `max_period=12`、`repeats=2`、`min_loop=6`：在 `step: 12` 单命令硬上限内，周期 1–5 分别在第 6/6/6/8/10 步提前熔断；周期 6–12 完整重复 2 次需 ≥ 12 步，由 12 步硬上限终止），命中时记录 `live_control.loop_detected` 并以既有错误码 `max_steps` 提前熔断（画面持续推进或连续 `system` 调节不误触发）。

### 5.1 Phase 0 实测与配置选择

Adapter B 默认使用 `claude-haiku-5-5`，关闭 thinking，使用 AX Diff 和 `:pixel` 原生像素坐标，记录 `fallback: false`。
显式指定 `model_override: "claude-haiku-5-5"` 时使用相同路由。
当 Haiku 路由不可用（`:unavailable`）、Adapter B 返回 `:model_response`（含 `Protocol.action/1` 动作语法/基础字段校验失败）、当前帧经完整非截断 AX 扫描确认零交互控件（`ax_empty?: true`，即 `ax_mode != "off"`、`ax_state.nodes` 为空且本帧非截断 `mode in ["full", "unchanged"]` 或保留空基线；严格排除扫描超时/`ax == nil` 无空基线及 `truncated: true`，且 `model_override != "claude-haiku-5-5"`）、上一非滚动指针动作（`click`/`double_click`/`right_click`/`drag`）回执明确返回 `effect_changed: false`（`no_effect?: true` 且 `model_override != "claude-haiku-5-5"`）、当前命令出现 `stuck >= 1`（像素哈希未变）或 `rejected >= 1`，或显式指定 `model_override: "gpt-6.1-terra"` 时，路由至 `gpt-6.1-terra`（`:normalized_1000`）。
在完整非截断 AX 扫描返回零交互控件的非隐私、非安全输入窗口上，Mac Daemon 本地运行 Apple Vision OCR 兜底生成无状态 `text` 节点（受 450 ms 预算、3,000 B 载荷上限、同 PID 连续 2 次超时 5 s 冷却及 32×32 灰度画面内容指纹 + 3 s TTL 缓存保护，动作或本地指针输入后清除缓存），绝不写入 AX 增量基线，也不参与 OCR 侧 `effect_changed` 判定；服务端不向纯 `text` 基线发送 `ax_base_seq`、不跨步保留且遇 `unchanged` 清空。含 OCR `text` 节点时 `ax_empty?` 为 `false` 并保持快模型 Haiku，仅纯空屏升级 Terra；数据暴露面与截图可见文字完全一致。
仅当 Haiku 路由不可用（`:unavailable`）、Adapter B 返回 `:model_response`，或 Haiku 在首步零动作（`step == 1`、`history == []`、`model_override != "claude-haiku-5-5"`）直接返回 `done` 时，当步立即用 `gpt-6.1-terra` 重试或复核一次（诚实累加首轮与复核耗时到 `model_ms`；首步 `done` 复核若 Terra 不可用或失败则 fail-open 保留 Haiku 的 `done` 响应，并将失败复核耗时一并计入 `model_ms`；流式预推理阶段 Haiku 首步返回 `done` 时跳过 Terra 复核并标记 `recheck_pending: true`，正式命令命中同文本时不复用该 `done`，复用热帧重跑正式首步并执行 Terra 复核）；计费拒绝、后续 `Session` 帧坐标投影越界（`:bounds`）或零面积/反向 `zoom` 几何校验失败不触发当步自动重试。
仅当 Haiku 自身路由不可用（`:unavailable`）或返回 `:model_response` 触发回退时，该命令的后续步骤粘性沿用 Terra（`sticky_fallback: true`）；因 `ax_empty?`、`no_effect?`、`stuck`、`rejected` 或首步 `done` 复核触发的单步 Terra 路由仅作用于当步（仍记录 `fallback: true`），条件解除后后续步骤恢复 Haiku。
Session 在纯内存状态维护同会话最近 3 条有动作命令的脱敏结构化摘要 `recent_commands`（每条仅保留最近 3 条已脱敏动作的 `action`/`target`/`key`/`name`/`system`/`dx`/`dy`/`submit`/`typed_len`/安全 origin `url`/`outcome` 与命令 `outcome`，空动作命令不入队；绝不存原指令文本、`typed_inputs`/原文 `text`、完整 URL 或控件 `label`），仅在非空时作为不可信上下文放入用户消息，随会话进程销毁；严禁写入日志、`session.started`、`step`、`receipt`、`history` 或 `handoff` 交接载荷，且一旦非空即维持 `private_ui` 隔离。

显式指定 `model_override: "gpt-6.1-terra"` 时，所有步骤直接使用 Terra，记录 `fallback: false`。
Terra 使用 `reasoning_effort: "low"` 和 `:normalized_1000` 坐标。
Terra 复用 `SalixAgent.VoiceCuaModel` 的 Router 路由，支持平台密钥和 Codex/OpenAI 订阅。
两种模型均沿用 `SalixLlm.Provider` 和 `LLMMetering`。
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
3. 对活动窗口、整屏和放大区域执行同一 `SCContentFilter` 过滤与 `requireCoverage` fail-closed（Vault、Comma 主窗口及任何可共享守护进程窗口均不得依赖 `sharingType = .none`；仅 LiveControl 物理屏期间守护进程自身的光标与点击波纹叠层使用 `sharingType = .none`）。
4. 在交付帧和提交输入前检查 `IsSecureEventInputEnabled()` 与 `AXSecureTextField`。
5. 任一检查命中时立即拒帧并阻止新动作。已提交动作按第 4.2 节保留回执，丢弃尚未发送的帧。

帧只在内存中流转。禁止写入磁盘、日志、追踪附件或 `cue-backroom`。
模型计量只记录用量和耗时，禁止记录图像载荷。

### 6.2 本地反射与因果帧

单连接音频模式下，语音指令直接经服务端进程内 `Session.command` 执行（配合流式预推理省去 `DictationSocket` 往返）；回退纯文本或关闭 LiveControl 模式时，单独打开 App、打开 HTTP(S) URL 或调节系统音量走客户端本地快路径，目标为 `<50ms`（匹配超 250ms 或未命中时交给 LiveControl）。
远端指令执行期间，以连接词开头的后续指令继续交给远端。

本地反射目标为 `<50ms`。接管与 Esc 熔断不等待网络、模型或动画。

1. 在提交前原子检查并登记 `action_id`。Daemon 每会话维护 64 槽幂等环。
2. 对环内重复 ID 返回 `duplicate_action_id`。环外也禁止调用方复用旧 ID。
3. `click` 默认使用 `x`、`y` 走 SkyLight 坐标点击路径（点击在后台非 Electron 窗口或 SkyLight 不可用时允许先经 `AXPress`/`AXShowMenu` 互补执行，滚动仅在 SkyLight 不可用时允许先经 `AXScrollArea` 互补执行，不支持时回退 SkyLight；macOS 微信例外见第 5 条）；通过单点 `AXUIElementCopyElementAtPosition` 查找目标，仅当同一窗口内存在唯一可信目标时允许在 ±12pt 内吸附。
4. 严格排除相邻兄弟控件。存在歧义时禁止吸附到兄弟项。
5. 坐标输入默认通过窗口级 `RemoteWindowInput` / `BackgroundInputDispatcher` 提交，严禁 display HID；唯一窄范围例外为 macOS 微信（`com.tencent.xinWeChat`）防 per-PID 后台合成事件触发强制踢号：仅在前台且目标点未遮挡时走前台 HID 投递（文本输入经剪贴板无损保存恢复 + `⌘V` 粘贴），并在操作后恢复指针与原前台应用（若用户未接管且目标仍在前景）。
6. 并行驱动 `DaemonCursor`，静态整屏也保持 120fps 滑行（#7914）。不得等待动画结束才回执。
7. 在 SCK 帧源的同一单调时基记录 `post_action_ts_ms`。禁止比较不同主机的时钟。
8. 下一帧请求的 `min_frame_seq` 取最近交付的观察帧和动作提交时帧源已收到的最新帧两者的最大序号加 1。`min_capture_ts_ms` 取 `post_action_ts_ms`。
9. 只接受 `capture_ts_ms >= post_action_ts_ms` 的新帧。不得凭时间先后推断应用已完成动作。

每个活动设备会话只维护一条心跳和一个本地 5s 看门狗。
在 5s 内未收到有效续期时，Daemon 停止输入并释放本次控制权。
本机用户接管或按 Esc 时，必须在 50ms 内切断后续输入，不能等看门狗超时（鼠标按下仅在动作派发期间触发本机接管，`Esc` 键与远端接管始终生效）。空闲时按下鼠标，或任何阶段滚动，均使 Daemon 缓存的观察失效，不终止会话。滚动不中断已派发动作。后续仍引用失效帧的设备 `act` 返回 `stale_target`，Session 在重试预算内重新观察。此机制不撤回 Salix 的预推理或独立终态决策。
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
