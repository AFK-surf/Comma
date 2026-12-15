# RFD: Salix Router 跨代语义连续性、能力发现与外发核验架构

- **状态**: Approved（三席讨论收敛，2026-12-15 拍板按默认推荐口径 D1–D4 开工）
- **Authors**: `jinfei@cue.surf`
- **基线提交**: `AFK-surf/Cue` `origin/main` @ `6bda3c3dacb61570c533b46bc55543551e064cfd`
- **参与审议席位**: `claude/claude-fable-5-2` (`high`) · `codex/gpt-6.3-astra` (`high`) · `agy/gemini-4-neon` (`xhigh`)
- **隐私声明**: 本文档所有人物、邮箱、账号与频道标识均为虚构示例（`lin` / `lin@example.com` / `U01LINEXMPL` / `D01LINEXMPL`）。

---

## 0. 执行摘要

本 RFD 针对 **Team Workspace / Personal Router 跨 0-LLM Handover 反复失忆与多渠道误路由** 问题，给出基于第一性原理的长期系统性架构设计，不采用提示词补丁或按领域打地鼠方案。

### 核心结论
1. **保留 0-LLM Handover，但确立“两层正交分工”**：
   - **语义连续性层（Plane 1）** 回答“用户此前确立过什么事实、偏好、决定与纠偏”。通过原位演进现有 `StatementList` / `condensed_workspaces` 为受众隔离的常驻工作记忆（`Standing Memory`）+ 回合结算后异步安全沉淀器 + 未消化区间的确定性原话兜底桥，彻底消除对“主模型自觉写、主模型自觉搜”的脆弱依赖。
   - **能力发现与执行核验层（Plane 2）** 回答“当前工作区有哪些通信/工具入口，以及本次外发目标在此刻是否存在、唯一且已授权”。修复 `mcp_delta` 零基线缺陷、消除 `MiniskillSelector` 对飞书/Lark 的通用私信单边劫持，并在受管外发入口执行实时目标与权限核验。**记忆永远只是线索，永不签发执行授权，永不绕过审批。**
2. **修复底层缓存与经济模型缺陷，并与连续性解耦验证**：
   - 在 Lean `VerifiedKernel` 中按构造来源（而非 role 字符串）分离静态 `system_prompt` 与每代变化的 `<context-handover>` 元数据块（默认 `1+3` 断点策略），消除温切代击穿静态前缀缓存；严禁把 `runtime` 资料前移提权进 `system` 块。
   - 在 Lean 中仅增设纯结构水位 `clear_floor`（防止 `mode: "clear"` 被下一次自动切代抹除），不把时钟、TTL、LRU 或业务实体塞进证明内核。
   - 修正 `cold_cache` 经济账口径（由总 token 改为边际可回收成本与真实写缓存单价），但**先影子验证、待 Phase 2 连续性全量达标后再于 Phase 3 独立 A/B 调优**，防止“少切代”遮蔽连续性回归。
3. **不新增多余存储与工具抽象**：不建独立加密联系人表、不建 Lean 业务账本、不新增第四套通用 IM 发送工具、不恢复同步 LLM 摘要压缩或 Anthropic 保活、不修改 `im.connects_list` 既有返回契约。

---

## 1. 问题陈述与已核验的源码根因

### 1.1 触发原型（三代连续失忆）
在单一所有者 Team Workspace Router 的连续使用中，用户在一天内三次发出“私信 `lin`”请求：
- **第 1 次（Generation 6，`cold_cache`）**：用户给出 `lin@example.com` 的 Slack 身份与截图，Router 通过 `mcp.slack.*` 发信成功，结束后 **0 次写记忆**。
- **第 2 次（约 11.5h 后，Generation 7，`cold_cache`）**：冷切代后上下文仅剩静态 `<context-handover>` 提示；`MiniskillSelector` 注入 `feishu` 强指令；Router **0 次查 `memory.*`/`history.*`**，查飞书失败后反问用户；用户再次确认 Slack `lin@example.com`，发信后仍 **0 次写记忆**。
- **第 3 次（约 7h 后，Generation 8，`cold_cache`）**：同路径第 3 次重演；即便调用 `mcp.list` 看到 `slack`，仍先连查飞书再反问用户，结束后仍 **0 次写记忆**。

### 1.2 已核验的结构性根因与源码证据

| 编号 | 结构性根因 | 已核验源码证据（`@6bda3c3d`） |
|---|---|---|
| **R1 连续性真空** | PR #5881 以 0-LLM Handover 替换了旧 LLM 摘要链与 `living handoff`（`salix_session_handoffs`），形式化证明仅守住“工作不丢（队列/账本/回复义务）”，未守住“已确立语义仍可见”。`/memory` 明示永不自动加载，`memory.write` 限定为显式记忆；专为跨代常驻设计的 `CondensedWorkspace` 藏在 Debug 开关中默认关闭；而用户手册仍承诺跨会话语义连续。 | `systems/native/verified_kernel/proofs/VerifiedKernelProofs/Session/WorkHandover.lean:9-21`；`Session/History.lean:56-71`；`Session/Query/Handover.lean:43-81`；`salix_agent/tool_policy.ex:335-345`；`tools/memory.ex:184-190`；`condensed_workspace.ex:212,253`；`docs/user_manual/memory/manual_zh.tex:424-426,481-490` |
| **R2 写入与检索双盲** | 写入侧：上下文将在 1 小时后被冷切发生在模型不运行时，主模型发完私信后天然收敛至 `end_turn`；且 `CondensedWorkspace.Decision` 仅在带工具调用轮次运行、并在下一轮入口最多阻塞 5s（`cw_wait`）。检索侧：preamble 无条件样板句 `"read back what you need"` 信息熵为零，模型无法知道“自己不知道什么”。 | `condensed_workspace/decision.ex:8-28,133-147`；`round.ex:1088-1099,1948-1962`；`Query/Handover.lean:53-59` |
| **R3 能力基线缺失 + 技能劫持** | 换代后 `Lifecycle.lean` 重置 `retainedProviderStates` 意图重发基线，但 `mcp_delta/2` 在 `known_revision` 为空时直接返回 `[]`，导致新会话与切代后 MCP 永无基线。`im.connects_list` 不含 MCP/OAuth。同时 59 个 `per-message` skill 含 `feishu`/`lark` 却无 `slack`，`MiniskillSelector` 仅看近 6 条纯文本（不含工具调用）且以命令口吻 `"read ... and follow it"` 注入尾部，单边劫持无平台私信。 | `Session/Lifecycle.lean:319-321,343-348`；`context_providers.ex:102-110,562-581`；`tools/im_router.ex:103-110`；`Session/Query/Round.lean:472-493`；`miniskill_selector.ex:141-152,200-234`；`resources/salix-system-files/skills/feishu/SKILL.md:1-5` |
| **R4 缓存断点耦合与经济账错配** | `Session/Request.lean` 把固定 `system_prompt` 与 `<context-handover>` 都封装为 `role: "summary"`，`Provider/Messages.lean` 把开头所有 `["system","summary","runtime"]` 拼成单一字符串且 `Provider/Request.lean` 只打 1 个 `cache_control` 断点——温切代必击穿 91 KB 静态前缀缓存。同时 `HandoverPolicy.lean` 用 `coldFrom := 50000`（总 token，含约 26k 固定前缀）与 `$1` 门槛做 `OR`，且 `handover.ex` 按未缓存输入价（`$2/MTok`）而非 Claude 1h 写缓存价（`$4/MTok`）估算。 | `Session/Request.lean:59-61,114-119`；`Query/Handover.lean:87-89`；`Provider/Messages.lean:338-345,387-395`；`Provider/Request.lean:89-122`；`HandoverPolicy.lean:92-129`；`handover.ex:133-155,223-239`；`priv/model_catalog.json:4878-4883`；`model_reference_prices.ex:106-108` |
| **R5 权限与受众边界未闭环** | 同一 Router Session 在 `Materialize.lean` 中可合批不同来源（所有者私聊、外部群、同事任务、定时）；`LoopHost.lean` 会将 `ContextProviders` 增量正文持久化为 `runtime_message` 进入可回放历史与 `Fork`。此外，记忆召回只说明“上次发过谁”，不证明本次账号未换绑、权限仍有效或无同名冲突；通用 MCP 的 `completed` 文本亦不能单独证明 1:1 对端送达。 | `Session/Query/Materialize.lean:5-8`；`Session/LoopHost.lean:322-341`；`Session/Fork.lean:123-147`；`tools/mcp.ex:363-395,457-468`；`tools/personal_im_send.ex:7-34`；`tools/memory.ex:481-538` |

---

## 2. 核心架构不变量（Hard Invariants）

长期演进必须同时满足以下 8 条可检验不变量：

| 编号 | 不变量 | 可检验定义 |
|---|---|---|
| **I1 语义连续性** | 跨代后已确认的有效偏好/工作决定保证可见；后台尚未扫描覆盖的近期区间必须有确定性原话兜底与受控定位，不依赖无条件样板句。`mode: "clear"` 通过单调 `clear_floor` 跨代持久阻断旧上下文自动复用。 | 强制切代回归：跨代偏好/纠偏/强证据路由遵循率达标；`clear` 后再冷切代 0 复活。 |
| **I2 提示与授权分离** | 常驻记忆永远只是**语义线索（Recall Hint）**，绝不签发外发地址、绝不授予执行权限、绝不跳过确认卡或审批。外发副作用在执行边界实时核验主体、绑定版本、账号存活、目标唯一性与既有审批。 | 歧义、换绑、同名、越权、审批绕过负例全部为 0；结果未知仅按原幂等键对账，禁跨平台重试。 |
| **I3 权威与缓存边界** | 静态 `system_prompt` 与代级 `<context-handover>` 按构造来源拆块，静态块独立保持字节稳定；**严禁**将 `runtime` 资料或工作记忆前移进 Anthropic `system` 块（防止权限提权与缓存污染）。 | 跨代静态块字节等价单测；热轮系统前缀 cache-read 占比波动 ≤ 1pp。 |
| **I4 热路径零阻塞** | 用户消息到主模型首包（TTFT）关键路径上，**禁止新增同步 LLM 调用**，删除 `cw_wait` 5s 阻塞。所有辅助预备共享有界截止，超时 fail-open 跳过。 | 静态检查 0 同步 LLM；TTFT p95 增量 ≤ +25–50 ms。 |
| **I5 写入不靠自觉且防注入** | 持久事实有独立于主模型工具调用的异步沉淀路径，且**严格隔离不可信输入**：证据仅取经鉴权的所有者原话与服务端核验成功的动作结构化摘要，物理排除原始 `tool_result` 正文、网页抓取、失败调用与非授权第三方消息。 | 注入金丝雀集落盘数 = 0；失败调用生成路由断言数 = 0。 |
| **I6 受众与多租户隔离** | 读写严格锚定规范 `(tenant_id, group_id, agent_id)` 与实时 `team_binding_version`；三处分别鉴权（取证 G1 / 呈现 G2 / 执行核验）；私有常驻记忆仅在单一所有者工作区启用且遵守 G1–G4 护栏；多人 CFT `standard` Swarm 首期禁止自动写私有记忆；`privacy` Swarm 全程强制禁用。 | 跨租户/跨成员/隐私组泄露 = 0；Team 解绑/离职立即拒读拒写并清理。 |
| **I7 原语极简与单源** | 推送型热事实只有 `condensed_workspaces`（加 `scope` 分区）一套原语；长期长文资料唯一真源为 `/memory`（不做自动双写/自动搬家导致多处撤销冲突）；Lean 只持纯结构水位与编码，不存时钟、TTL、LRU 或 PII；不建独立通讯录/加密联系人表，不新增第四套发送工具。 | 架构评审清单：0 新增业务实体表、0 新增通用发送外观工具、0 新增 `<!-- comma:* -->` 标记段。 |
| **I8 活性与混合版本安全** | 任一辅助组件（异步沉淀器、存储读、局部能力探测）失败均 fail-open 不阻塞主会话；安全/隐私/CAS 边界在滚动升级期 fail-closed；投影游标与条目同事务原子提交，崩溃不跳洞、不重复应用。 | 故障注入与崩溃恢复属性测试 100% 通过。 |

---

## 3. 现有原语处置矩阵

| 现有原语 | 处置 | 目标职责与变更边界 |
|---|---|---|
| **0-LLM Handover & `VerifiedKernel`** | **保留 + 精准补齐** | 保留 0-LLM 切代与完整转录。仅做 4 处纯内核改造：(1) 单调 `clear_floor`；(2) 按构造来源分离静态 prompt 块与 `<context-handover>` 块；(3) 精简未消化区间提示；(4) Phase 3 接入宿主估算的边际 `CacheFacts`。**不引入** Lean `SessionLedger` / `GenerationIndex`。 |
| **`CondensedWorkspace`** (`condensed_workspaces` + `StatementList`) | **原位演进（核心热层）** | 复用既有表与 `StatementList` 纯运算，增加 `scope` 分区键：`group`（保留既有 Group 共享产品语义）与 `agent`（Router 私有常驻记忆，单所有者工作区默认启用）。**删除**每工具轮 Jev 判定与 5s `cw_wait` 入口阻塞；改为回合结算后异步沉淀。 |
| **`/memory`** (`tools/memory.ex` / VFS) | **保留为长文资料真源** | 保持不自动预加载、人类/Agent 显式读写与 `memory_writers` 权限。不自动向 `/memory` 双向晋升或溢出搬家（避免删除/撤销不同步）。在 `memory.write` 说明中澄清其长文资料定位，与热工作记忆职责分明。 |
| **`ContextProviders`** (`mcp_delta` / `PluginCatalogContext`) | **修复基线缺陷 + 合并视图** | 确立通用契约：**任一代级 provider 在本代尚未成功送达基线时必须输出紧凑基线**（按自身送达状态判定，修复 `mcp_delta` 零基线）。汇总已过滤披露的通信与 MCP 入口（未实时验证者标 `unknown`，不杜撰 `ready`），保留 `PluginCatalogContext` 的插件安装请求职责。 |
| **`MiniskillSelector`** | **重构门控与权威** | 保留与 `round_config` 并行预备（不串行重排 `Drive.lean`）；在 `finish` 后、写入前按最终能力裁剪；技能声明 `requires_capability`；`feishu`/`lark` 退出无平台指向的通用私信 `per-message` 抢占；注入文案降级为非权威建议；近 6 条消息按受众与 `clear_floor` 过滤；不把 8 KB 列表塞进 64 KiB Jev 预算。 |
| **`im.connects_list` / `mcp.*` / `personal_im.*`** | **保留原契约 + 分级接入核验** | 不改 `im.connects_list` 返回契约（删掉提示词里手工打补丁的“另外去查 Slack”句）；不新增 `im.resolve_recipient` / `im.send_direct` 包装工具；按“通用插件 / 声明能力 / 可核验受管适配器”三级契约在现有执行边界落发送前核验。 |
| **`team_workspace`** (`comma_core`) | **保留 1:1 隔离 + 绑定联动** | 维持每成员独立 `(org_salix_tenant_id, salix_group_id, salix_router_agent_id)`；复用单一所有者判定端口；成员挂起、解绑、离职同步阻断读写并清理该 Group 常驻记忆行。 |
| **`salix_session_handoffs`** | **彻底删除** | 已退役表，按 contract migration 清理，保留凭据脱敏规则进 `StatementList` 复用。 |

---

## 4. 目标架构全景

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│  Anthropic / OpenAI Request Wire Layout (Lean VerifiedKernel)                │
├──────────────────────────────────────────────────────────────────────────────┤
│  [System Block 0] Static Immutable Prompt (from Request.prepend provenance)  │
│                   └─ Cache Breakpoint #1 (温切代跨代 100% 字节不变)             │
│  [System Block 1] <context-handover> Pure Kernel Metadata (~0.5 KB, 无断点*) │
│                   • generation, clear_floor, pending requests, async tools   │
│                   (*保留 3 个滚动消息断点；Phase 1A 实测对照 1+3 vs 2+2)       │
├──────────────────────────────────────────────────────────────────────────────┤
│  [Message Stream — Untrusted / Data Authority, Append-Only]                  │
│  1. Generation Capability Baseline (ContextProviders, 本代首轮必出, ~350 tok) │
│     • Connected messaging & MCP entrypoints + identity kind + readiness      │
│  2. Private Standing Memory (G2 仅纯所有者活动投递, ≤ 4 KiB / ~1k tok)        │
│     • 用户确认规则 / 偏好 / 暂行决定 / 联系人路由线索（G4 禁凭据与平台不透明 ID） │
│     • 若后台沉淀游标落后于切代水位：确定性附带最近 ≤ 6–8 条 G1 原话兜底（≤ 2 KiB）│
│  3. Live Turns + Mid-Gen Small Deltas + Advisory Miniskill Hints             │
└──────────────────────────────────────────────────────────────────────────────┘
          │                                                    │
          ▼ (执行边界：实时确定性核验)                           ▼ (回合结算后异步，0ms 热路径)
┌───────────────────────────────────────┐    ┌────────────────────────────────────────┐
│ Plane 2: Pre-Send Verification Gate   │    │ Plane 1: Async Memory Consolidator     │
│ • 复核 ActingPerson & binding_version │    │ • 45s 去抖 + 5m 积压兜底 + 卸载冲刷      │
│ • 目录现查唯一目标（G4 迫使不带死 ID）   │    │ • 仅读 SessionHistory.Source 连续已结算页│
│ • 完整保留既有审批/确认卡/白名单语义     │    │ • G1 严格白名单：所有者原话 + ok 动作摘要│
│ • 未知结果仅按幂等键对账，禁换平台重试   │    │ • 小型结构化抽取模型（非 Decide）        │
└───────────────────────────────────────┘    │ • 同事务 CAS 提交条目 + scanned_seq 游标 │
                                             └────────────────────────────────────────┘
```

### 端到端走读（验证四类核心场景）
1. **Staging 三代“私信 `lin`”原型**：
   - **Gen 6**：用户告知 Slack `lin@example.com` 并发信成功。回合结束后异步 Consolidator（经 G1）写入 `StandingMemory(agent)` 一条带来源/日期的线索：`lin (lin@example.com)：私信优先用 Slack`（遵守 G4，不存 `D01...` 不透明 ID），同事务推进 `scanned_seq`。
   - **Gen 7（11.5h 后冷切代）**：(a) Capability Baseline 在首轮即给出 `slack (mcp.slack.*)` 与 `feishu (im_api.feishu.*)`；(b) `feishu` 不再单边抢占无平台私信；(c) G2 核验本轮为所有者私聊后注入 `StandingMemory`（若 45s 内极速切代或沉淀未跑完，则由确定性近期 G1 原话桥兜底）；(d) Router 直接查 Slack 目录验证 `lin@example.com` 当前存在且唯一，按既有策略发信——**0 次反问、0 次飞书误搜**。
   - **Gen 8（7h 后冷切代）**：同路径稳定命中；若期间 `lin` 离职或 Slack 换绑，实时目录核验失败并明确告知用户，绝不带旧 ID 误发。
2. **纯对话长期偏好（“以后周报用英文”）**：无工具调用回合也能被异步 Consolidator 从 G1 原话提炼为带原话定位的 `preference` 条目；跨代“写周报”自动生效，且不污染普通中文回复；委托 Worker 时仅按任务最小化传递“用英文写”，不泄露整份私有列表。
3. **频道路由与一次性覆盖（“以后反馈都发 Slack #feedback” / “这次发邮件”）**：长期偏好进入 `StandingMemory`；一次性覆盖不覆写长期条目；外发前仍核验频道存在性、发件身份与既有审批。
4. **显式纠偏与 `clear`**：用户说“以后找 `lin` 改走飞书”先冻结/失效旧 Slack 条目，冲突显式保留，不靠最近一次或淘汰残余制造假唯一；执行 `clear` 后 Lean 单调推进 `clear_floor`，阻止旧上下文与旧自动沉淀条目在后续切代中复活。

---

## 5. 详细设计与模块接口

### 5.1 Lean (`VerifiedKernel`) 精准改动（保持纯粹，零领域逻辑）

1. **单调 `clear_floor`**：
   - `InternalSession.State` 新增 `clear_floor : Nat := 0`。
   - `applyClear`（`mode == "clear"` 的 handover reducer）单调更新 `clear_floor := max clear_floor handover_through`。
   - 后续自动切代（`cold_cache` / `context_cap` / `window`）只读不回退 `clear_floor`；`Query/Round.lean:miniskillInputs` 与兜底原话查询均以 `seq > clear_floor` 为硬下界。
   - 新增 Lean 定理：`clear_floor` 单调不减；普通 handover 不降低 `clear_floor`；保留 `WorkHandover` 与 `CacheEpoch` 全部既有定理。
2. **按构造来源拆分静态 Prompt 与代头（修复 R4 缓存耦合与提权隐患）**：
   - 核验发现 `Session/Request.lean:59-61` 与 `Query/Handover.lean:88-89` 均使用 `role: "summary"`，不能靠 role 拆分。
   - 在 `Request.prepend` 仍掌握来源时为静态 `system_prompt` 打内部结构标记 `system_part: "static_prompt"`，为 `HandoverQuery.message` 标 `system_part: "handover_preamble"`。
   - `Provider/Messages.lean:anthropicParts` **仅**将 `static_prompt` 与 `handover_preamble` 分别序列化为 Anthropic `system` 数组中的 Block 0 与 Block 1；**严禁**将任何 `runtime` 消息（包括 Capability Baseline、Standing Memory、Miniskill）合入 `system` 块——它们保留在正常消息流的不可信数据位。
   - `Provider/Request.lean:cache`：默认采用 **`1+3` 策略**（仅在 Block 0 静态块打 `cache_control`，Block 1 仅 ~0.5 KB 随消息滚动断点覆盖，完整保留 3 个滚动断点）；Phase 1A 同步用受控开关对照 `2+2` 实测数据。
3. **边际成本 `HandoverPolicy.lean`（Phase 3 启用，Phase 2 影子）**：
   - 保持 `CacheFacts` 纯整数输入契约：宿主基于真实可切边界（扣除固定前缀、不可切工具组与未完成后缀）和真实 `cache_write` 费率（Anthropic 1h 为 `2× input`），在同一预算期内估算 `estimated_keep_cost_micros` 与 `estimated_handover_cost_micros`（含恢复预期）并传入 `CacheFacts`。
   - `coldWorth` 在 `override == none` 且 `threshold > 0` 时要求：`evictable_tokens >= marginal_min_tokens && (keep_cost - handover_cost) >= threshold_micros`；显式保留 `override` 优先与 `threshold == 0` 语义；不新增重复的 `marginalColdForce`（已有 `context_cap` 与 `window`）。

### 5.2 Elixir：`StandingMemory` 与单事务异步沉淀器（`salix_store` + `salix_agent`）

1. **存储演进（`salix_store/condensed_workspaces.ex` + `statement_list.ex`）**：
   - 原位扩展 `condensed_workspaces` 表（expand migration，零新实体表）：
     - 新增 `scope_kind`（`"group"` | `"agent"`，默认 `"group"` 兼容现有行）、`scope_id`（`group_id` 或 `agent_id`），主键/唯一键迁移为 `(tenant_id, group_id, scope_kind, scope_id)`；
     - 新增同表列 `policy_epoch`（单调整数，受 Team `binding_version`、撤销与“忘记”推进）及 `cursors` JSONB（`%{session_id => %{"scanned_through_seq" => integer(), "clear_floor" => integer()}}`）。
   - 语句结构（沿用 `StatementList` 原子操作与凭据脱敏）：
     ```elixir
     %{
       "id" => "s_01a9",
       "text" => "lin (lin@example.com)：私信优先用 Slack",
       "kind" => "preference | decision | routing_hint | correction",
       "origin" => "owner | agent | auto",       # 优先级 owner > agent > auto
       "source_session_id" => "ses1_...",
       "source_seq_range" => [1841, 1867],       # 精确回溯原文
       "pinned" => false,                        # owner 编辑默认 true，自动流程禁删改
       "created_at" => "2026-12-15T05:22:00Z",
       "confirmed_at" => "2026-12-15T12:12:00Z",
       "expires_at" => nil                       # decision / 未确认项带确定性 TTL
     }
     ```
   - **容量与防饿死**：Agent 私有列表硬限 **4 KiB 渲染正文**（单条 ≤ 384 B，保留至少 512 B 纠正/否定专享空间，防止满额 `pinned` 饿死新纠偏）；超硬限整批拒绝并返回当前列表；淘汰仅作用于非 `pinned` 自动项（先过期、再最久未确认），**不自动搬家到 `/memory`**，仅保留原文 seq 溯源。
2. **单事务 CAS 异步沉淀器（修复两步提交跳洞与 `Decide` 误用）**：
   - **调度**：活动结算且队列空闲后 45s 去抖触发；另设 5 分钟最大积压兜底（防高频连续输入无限推迟）与 Actor 优雅卸载前投递持久化目标（复用 `SessionHistory.Worker` 的持久目标模式，Actor 驱逐不丢进度），在独立有界 `DependencyJob` 通道执行，设置 per-Group 速率上限（如 12 次/小时、60 次/天）。
   - **输入取证（修复 `request_conversation_tail` 漏洞）**：从 `SessionHistory.Source` 按序读取 `(max(scanned_through_seq, clear_floor), settled_through_seq]` 的连续已提交源页（切代后仍可完整读到被切走的区间！），严格执行 **G1 过滤**：
     - 仅保留通过 `owner_comma_interaction_v1` 谓词的所有者原话（剥离外部转发块/非所有者输入）；
     - 仅保留已结算且 `status == :ok` 的动作结构化摘要（**严禁读取失败的 `tool_calls`、原始 `tool_result` 正文、网页抓取或工具报错文本**）。
   - **抽取模型**：使用独立小型结构化输出 LLM 调用（明确**不**复用仅支持 `choice/noul/score` 的 `Decide`），输出受 schema 校验的 `add / supersede / confirm / remove` 增量操作；禁止生成动作指令、禁止删改 `owner`/`pinned`、禁止对失败查找生成永久否定（如“飞书里没有此人”）。
   - **原子提交**：单事务 CAS 检查 `(expected_revision, expected_scanned_seq, expected_policy_epoch)`，同时落盘语句操作与新 `scanned_through_seq`；冲突则重读重试至多 1 次，失败则安全丢弃等待下次，**游标只证明已连续扫描到哪，绝不宣称零遗漏**。
3. **未消化区间确定性原话桥（Zero-LLM Fallback）**：
   - 当换代后首轮激活发现 `scanned_through_seq < previous_seq_through`（如沉淀器在 45s 去抖中、超时或全挂），通过 `SessionHistory.Source` 在 ≤ 20 ms 预算内读取 `(max(scanned_through_seq, clear_floor), previous_seq_through]` 内最近 **≤ 6 条 G1 所有者原话**（总量 ≤ 1.5 KiB，与 Standing Memory 共用单次注入预算），并附精确未消化区间提示；超时 fail-open 仅渲染区间提示。

### 5.3 四道隐私与受众隔离门（G1–G4）

| 门 | 强制规则 | 代码落点 |
|---|---|---|
| **G1 证据门** | 抽离 `tools/personal_im_send.ex:13-20` 的 `owner_comma_interaction_v1` 谓词为公用守卫：仅人写、`internal`、`user_chat`、匹配 Router 对话与精确 `{:comma_user, uid}`，加 `status == :ok` 动作摘要，拒绝群聊、访客、定时、Loop、任务回执与工具输出。 | `SalixAgent.OwnerOrigin`（新抽公用模块） |
| **G2 投递门** | Agent 私有 `StandingMemory` 与兜底原话桥，**仅**在本次激活的全部人类来源均通过 G1 且为非 `privacy` 单一所有者工作区时投递；外部来源激活绝不触发私有投递。 | `ContextProviders`（按 `origins` 收窄后） |
| **G3 回放与分叉门** | 为私有常驻增量标注专用 `runtime_message_type: "private_standing_memory"`；非 G1 主体调用 `history.*`、`Fork` 复制窗口、`MiniskillSelector` 近 6 条摘录、以及所有 Worker / Triage / CXO 全局读接口均确定性剥离该类消息。 | `tools/history.ex`、`Session/Fork.lean`、`Query/Round.lean`、`read_memory` |
| **G4 内容最小化门** | `StatementList` 写前校验：拒绝凭据/Token 形态，同时拒绝平台不透明目标 ID（Slack `D01...`/`U01...`、Feishu `ou_...`/`oc_...`），仅存人可读标识（姓名/邮箱）+ 渠道名 + 偏好/决定。强制发送前实时查目录核验，天然防死 ID 误发且缩小暴露面。 | `SalixStore.StatementList` |

> **残余暴露面坦诚说明（对应 §10 开放决策 D1）**：在单一所有者 Router 中，若所有者刚在当前代内完成对话（本代窗口内已含所有者原话及 G2 投递的常驻块），随后一条外部群消息在同一代内合批进入同一 Session，模型可见本代窗口。该暴露面与现状“所有者原话本就在同一 Session 转录内”一致；G1–G4 将额外暴露压至不超过原文，且绝不在外部激活主动注入或跨代回放。若产品要求零同代共享，则需另立“Router 按受众拆上下文”的独立 RFD。

### 5.4 能力发现、技能路由与三级外发核验

1. **Generation Capability Baseline（`ContextProviders`）**：
   - 修复 `context_providers.ex:562-581`：在每个 provider 内维护独立于全局 `known` 的“本代是否已送达基线”状态；新会话、换代（无论是否保留活跃 assistant 边界）首次激活必输出紧凑能力基线（≤ 350 tokens），代内仅拓扑变化时发 delta。
   - **诚实呈现就绪态**：基于 `ToolDisclosure` 已过滤候选、`round_inputs`（`mcp_entries` / `mcp_state`）与 IM connects 汇总入口与发件身份类型；不杜撰 `"ready"`，未实时验证或出错降级的通道明确标 `unknown` / `degraded`，执行时实时校验。保留 `PluginCatalogContext` 的插件安装请求职责与 `im.connects_list` 原有返回契约。
2. **`MiniskillSelector` 重构**：
   - `feishu` / `lark` 的 `SKILL.md` 退出无平台指向的通用“发消息/私信” `per-message` 触发，仅保留显式点名该平台或垂直功能（云文档、多维表格、审批等）；
   - `SKILL.md` frontmatter 支持 `requires_capability`，在 `MiniskillSelector.finish` 后、写入前按最终已过滤能力集裁剪不可用技能（保持与 `round_config` 并行，不串行重排 `Drive.lean`）；
   - `selection_text/1` 改为非权威建议语气（优先服从用户原话、常驻事实与已连通能力基线）；
   - 不塞 8 KB 常驻列表进 64 KiB Jev 预算；`Query/Round.lean` 近 6 条消息补齐 `seq > clear_floor` 与受众过滤。
3. **三级外发核验契约（零通用 MCP 生态税）**：
   - **Level 0（通用/未改造 MCP）**：零适配器要求，通过能力基线可发现、按既有工具帮助与确认策略正常使用，但不宣称可证伪 1:1 投递保证；
   - **Level 1（声明能力插件）**：版本化声明用途（`lookup`/`direct_send`）、发件身份类型与命名空间，用于能力分组与技能门控；
   - **Level 2（受信受管适配器：`personal_im.send_message`、`im_api.*`、官方 Slack MCP）**：执行前复用实时权限核验（`ActingPerson`、`team_binding_version`、账号存活、目录唯一匹配、既有白名单/确认卡策略），成功后发出结构化 `status == :ok` 摘要；结果未知仅按原幂等键只读对账，**严禁自动切换其他平台补发**。

---

## 6. 明确拒绝的临时修复与反模式

| 被拒绝方案 | 长期腐化原因 |
|---|---|
| **在 91 KB System Prompt 叠规则（“先查 memory/history/mcp.list”）** | 写入端为 0 时查也查不到；在热缓存场景对所有正常消息强加 2–3 轮串行探查（+3–6s 延迟）；稀释本就过重的系统指令。 |
| **给 Slack 补 `per-message` miniskill 或微调飞书阈值** | 典型打地鼠。未来接入 Teams/WeCom/Telegram 后多条强制指令互相打架，且解决不了“用户偏好走哪条通道”的记忆缺失。 |
| **直接把现有 `condensed_workspace_enabled` 全局打开** | 引入每工具轮 Jev 调用与最高 5s `cw_wait` 同步阻塞；向 Group 全员与所有 Worker 广播私人事实造成越权泄露；无来源/过期/冲突语义。 |
| **在 Lean `VerifiedKernel` 内建 `SessionLedger` / `GenerationIndex`** | 违反 `docs/verification.md` 宿主/内核边界，将时钟、TTL、LRU 与 PII 耦合进形式化证明，并与热工作记忆制造双真源冲突。 |
| **新建独立加密联系人表 + 第四套发送工具（`im.resolve_recipient`/`im.send_direct`）** | 仅覆盖 1:1 DM（按领域打地鼠，纯对话偏好/决策继续失忆）；对开放 MCP 生态施加过重适配器改造税；精确摘要键扛不住自然语言指称；剥夺用户查看/编辑透明度。 |
| **将工作记忆或 `runtime` 资料前移塞进 Anthropic `system` 块** | `Provider/Messages.lean` 会将前导 `runtime` 提权为可信 `system` 指令，制造提示词注入提权漏洞，且破坏 G2 按来源门控。 |
| **用“调高 `cold_cache` 阈值 / 关冷切代 / 恢复保活”替代连续性** | 花钱买时间；手动切代、`context_cap`、90% 窗口、换模型仍 100% 失忆；且在连续性正常后，切代反而比冷重读更省钱。 |
| **恢复切代同步 LLM 摘要或向量记忆主链路** | 同步摘要在最冷路径叠加 5–15s TTFT 毛刺与链式失真；向量检索不解决写入侧与权限/失效顺序，且增加 2-vCPU PG 索引负担。 |

---

## 7. 经济性、延迟与退化量化账

> **定价依据**（`systems/apps/salix_agent/priv/model_catalog.json:4878-4883`、`model_reference_prices.ex:106-108`）：`claude-sonnet-5-5` 输入 `$2.00/MTok`、输出 `$10.00/MTok`、缓存读 `$0.10/MTok`、普通写 `$2.50/MTok`、1h 缓存写 `$4.00/MTok`（`2× input`）。当前固定系统前缀 `F ≈ 26k tokens`（~91 KB）。以下延迟与成本均为设计预算，须于 Phase 0/1/2 实测校准。

| 维度 | 现状 | 新架构目标预算 | 关键说明 |
|---|---|---|---|
| **温切代静态前缀成本** | 每次重写 26k：`~$0.104` | 静态块独立断点读缓存：`~$0.0026`（降 **~97%**） | Phase 1A 实测对照 `1+3` vs `2+2`，以服务商实际计费为准 |
| **冷切代后首轮新增注入** | 0（但常触发 3–5 轮盲搜反问，浪费 `$0.05–$0.10` + 分钟级人工等待） | 能力基线 (~350 tok) + 常驻块 (≤ 1,000 tok) ≈ 1.35k tok：冷写 `+$0.0054`/代，代内读 `+$0.00014`/轮 | 远低于单次误路由/反问浪费的轮次费用；避免 1 次事故即可覆盖数天沉淀成本 |
| **异步沉淀器成本** | 若开旧 CW：每工具轮 1 次 Jev + 写前 1 次 Suitability（5 步回合 6–8 次） | 每完整结算活动最多 1 次小模型（45s 去抖 + 60 次/天硬顶），日均活跃 Router 预算 `p50 ≤ $0.05/天`，`p95 ≤ $0.20/天` | 完全异步，**0 影响主对话 Prompt Cache** |
| **主路径 TTFT 延迟** | 开启旧 CW 时最高阻塞 **+5,000 ms**（`cw_wait`） | 删 `cw_wait`；换代首轮最多 1 次主键读 + 可选 20 ms 兜底读，**`p50 ≤ +10 ms`，`p95 ≤ +25–50 ms`**，新增同步 LLM = **0** | 非相关/热轮零额外外查 |
| **PG 17 (2-vCPU) 负载** | — | 零新表、零新 GIN 索引；单主键点读 + 异步去抖 CAS 点更新，CPU 增量 `< 3%` | 队列溢出丢提示靠游标补追，永不反压主会话 |

### 最坏退化（Fail-Open / Fail-Closed 矩阵）
- **异步沉淀器全挂/限流**：主链路 0 阻塞；换代首轮自动启用“确定性 G1 原话兜底桥 + 精确未消化区间行”，热路径仍保留近期连续性。
- **Standing Memory 存储读超时**：跳过本轮注入、保留旧 provider 状态、下轮重试，不阻塞回复。
- **能力探测局部失败**：标注 `unknown/degraded`，不隐藏已存在绑定，执行时实时核验。
- **沉淀器误抽取**：受 G1（无工具输出/无失败调用）+ G4（无不透明 ID，发送前必查目录）+ `owner/pinned` 不可覆写 + 95% 上线精确率门禁 + 一键开关兜底。

---

## 8. 分阶段落地计划、三平面解耦验证与止损线

为防止“减少切代频次”遮蔽“跨代连续性是否真正修好”，实施按 **三平面正交分期** 推进（每档灰度至少 48h 且达标样本量，混合版本期安全边界 fail-closed）：

| 阶段 | 交付范围 | 独立验收门禁（出口） |
|---|---|---|
| **Phase 0：评测床与基线**（0.5 周） | 1. 建 `evalens:continuity-v1`（强制手动切代 + 虚拟时钟冷切代两条独立路径）：覆盖 Staging 三代原样回放、3 类纯对话语义偏好/纠偏/暂行决定、45s 前极速切代、同名冲突、离职重绑、A 私聊后 B 进同 Session、3,000+ 安全/注入/越权负例；<br>2. 上线全分母观测指标；contract migration 清理退役表 `salix_session_handoffs`。 | 基线数据齐全；强制切代与自然时序事故回放均复现为红。 |
| **Phase 1A：纯基建 · 静态块缓存分离**（0.5 周） | 仅改 Lean `Request.prepend` + `Provider/Messages.lean` + `Request.lean`，按构造来源拆分静态块与代头块，对照验证 `1+3` 与 `2+2`。**不动切代阈值、不动提示语义。** | 跨代静态块字节等价 100%；温切代静态前缀 cache-read 命中显著提升；热轮命中率下降 ≤ 1pp；行为 0 回归。 |
| **Phase 1B：能力基线 + 技能去劫持 + 内核 `clear_floor` + 受管核验**（1.5 周） | 上线 Generation Capability Baseline（修 `mcp_delta` 零基线、诚实 `unknown` 态）；`feishu`/`lark` 退出通用私信 `per-message` + `requires_capability` + `finish` 后裁剪 + 建议文案；Lean 落 `clear_floor`；Level 2 受管适配器接入发送前核验与未知结果只读对账。 | 首查错通道率显著下降；`clear` 后再冷切 0 复活；误发/越权/审批绕过 = 0；TTFT p95 增量 ≤ +25 ms。 |
| **Phase 2：热工作记忆 + 异步安全沉淀器 + 确定性原话桥**（2 周） | **维持现有 `50k cold_cache` 不变（作为最严压力场）**：`condensed_workspaces` 加 `scope` / `cursors` / `policy_epoch`；删 `cw_wait` 与逐工具轮判定；落 G1–G4 护栏与确定性原话兜底桥；先启显式写入与影子沉淀，再在单一所有者 Personal & Team Workspace 灰度异步沉淀（1% → 10% → 50% → 100%），同步做“仅原话兜底桥 vs +异步沉淀”消融对照；`cold_cache` 边际模型同步影子计量。 | 强制切代下：强证据路由 ≥ 98%、纯语义偏好/纠偏 ≥ 95%、**全分母**重复反问率较基线降 ≥ 50%（目标 ≥ 80%）、沉淀精确率 ≥ 95%、注入/越权/跨来源回放 = 0、p95 沉淀成本 ≤ $0.20/天。 |
| **Phase 3：经济模型调优与静态前缀瘦身**（2 周） | 基于 Phase 2 实测恢复成本，独立 A/B 灰度边际 `HandoverPolicy`；随后配合 `evalens` 全集将 91 KB 静态 system prompt 瘦身至 ≤ 45 KB；同步更新用户手册使产品承诺与实现对齐。 | 单活跃会话日均总成本持平或降 10%–25%；冷启动写缓存成本再降 ~50%；全量 `evalens` 零回归。 |
| **Phase 4（另立独立 RFD）** | `user.md` 画像段与 `glossary.md` 术语段向统一存储收敛；多人 CFT Swarm 按受众隔离上下文；`off_track` 偏题提醒去留。 | — |

### 自动止损线（触发即熔断降级，无需回滚数据结构）
- **安全零容忍（任一 1 例即停）**：跨租户/跨成员泄露、未授权读取、错人/错账号误发、审批绕过、重复外发、工具输出注入落盘。
- **质量与性能（连续 2 个 48h 足量窗口超线即关开关退化至纯显式 + 原话桥）**：全分母反问率改善 `< 50%`；沉淀精确率 `< 90%`；TTFT p95 增量 `> +75 ms`（或线上相对基线劣化 `> +300 ms` 持续 10 分钟）；热轮 cache-read 占比下降 `> 1pp`；沉淀 p95 日成本 `> $0.50/Router`；PG CPU 持续 `> 75%`。

---

## 9. 三席审议与源码核实裁决记录

三席在严格信息隔离下完成 Round 1 独立盲设，再互读全文完成 Round 2 交叉质询，主控逐条对照 `6bda3c3d` 源码核实后裁决如下：

| 议题 | 三席关键交锋与实证反例 | 主控源码核实与最终裁决 |
|---|---|---|
| **通用语义记忆 vs 仅 1:1 收件人索引** | Astra R1 仅解 1:1 私信收件人；Fable & Neon 指出会沦为按领域打地鼠、纯对话偏好继续失忆。Astra R2 接受通用语义连续性，撤回 `im.resolve_recipient`/`im.send_direct` 两个新工具。 | **采纳两层正交融合**：Plane 1 管通用语义连续性，Plane 2 管能力发现与发送前确定性核验，互不越权。 |
| **Lean 内核是否放 `SessionLedger` / `GenerationIndex`** | Neon R1 提出 Lean 存 32 条带 14 天 TTL/LRU 的账本；Fable & Astra 指其违背 `docs/verification.md:13` 且制造双真源。Neon R2 主动撤回。 | **砍掉 Lean `SessionLedger` 与 `GenerationIndex`**；Lean 仅增单调 `clear_floor`、构造来源分块与 Phase 3 边际输入公式。 |
| **Anthropic `system` 缓存分块与权限提权** | Neon R1 发现 `Messages.lean:387-395` 单块合并击穿 91 KB 缓存；Astra R2 核实 `Request.lean:59-61` 静态 prompt 与代头均为 `"summary"`，且 `Messages.lean:338-345` 会把前导 `runtime` 提权为 `system`。 | **按构造来源拆块，严禁 `runtime` 进 `system` 块**；采纳 Fable 极简 `1+3` 断点为默认方案，Phase 1A 对照 `2+2`。 |
| **沉淀器取证与游标原子性** | Neon & Astra 核实 `Query/Compaction.lean:357-399` 的 `request_conversation_tail` 包含失败 `tool_calls` 且只看水位后现场；Astra 指出 Fable 两步提交 + `max` 水位可跳洞/重放，且 `Decide` 只支持 `choice/noul/score`。 | **全面修正**：从 `SessionHistory.Source` 连续源页按 G1 取证（仅 `status == :ok` 动作摘要），小结构化模型抽取，单事务 PG CAS 原子更新条目与 `scanned_through_seq`，辅以零 LLM 近期原话桥。 |
| **多来源转录回放隐私（`LoopHost.lean` + `Materialize.lean`）** | Astra 核实 `ContextProviders` 正文入持久历史、单所有者 Router 仍可能合批外部来源；Fable 补充所有者原话本就在同转录内，提出 G1–G4 四道门。 | **落地 G1–G4 硬护栏**（禁不透明 ID 入热记忆、非所有者活动不投递/不回放），多人 Swarm 首期禁自动写；同代残余列为开放决策 D1。 |
| **`cold_cache` 50k 总 token 边际模型何时改** | Neon 指出 50k 总 token 误切；Fable & Astra 警告同步改阈值会混淆连续性归因，且连续性正常后切代更省钱。 | **采纳三平面解耦**：Phase 2 保持 50k 压力场验连续性 + 边际影子计量，Phase 3 独立 A/B 调优。 |
| **`MiniskillSelector` 8 KB 预算溢出 & `mcp_delta` 零基线** | Neon 核实 `mcp_delta` 零基线，并指出 Fable 塞 8 KB 列表超 64 KiB 上限；Astra 核实 `round_inputs` 不含实时 IM 就绪态、不能杜撰 `ready`。 | **修 `mcp_delta` 零基线（诚实标 `unknown`）**；`feishu`/`lark` 退出通用私信 `per-message`；`finish` 后裁剪；不塞 8 KB 列表进 Jev。 |

---

## 10. 已拍板的产品 / 策略决策（2026-12-15 确认）

| 编号 | 决策项 | 拍板结论 | 依据 |
|---|---|---|---|
| **D1** | **单一所有者 Router 的同代残余跨来源可见性** | **已拍板：选 A**（接受 G1–G4 后的同代残余，暴露面不超过同上下文内已存在的所有者原话；多人 CFT Swarm 首期禁自动私有记忆） | 选 B 会推翻既有“Router 单规范 Session 合批”基础架构，不阻塞本次根治；如需零同代共享另立专项。 |
| **D2** | **单一所有者工作区自动沉淀的默认开关** | **已拍板：选 A**（Personal 与 Team 单一所有者工作区默认开启；提供 UI 查看、单条编辑/置顶、忘记与一键关闭；组织策略页可统一关闭） | 对齐用户手册跨会话连续性承诺，配合 Phase 2 灰度与止损线风险可控。 |
| **D3** | **成员私有常驻记忆对组织管理者 / CXO 全局读的可见性** | **已拍板：选 A**（严格成员私有，组织管理员与 CXO 全局读不可见，离职/解绑随 Group 同步删除） | 三席一致建议，保护成员隐私与信任边界。 |
| **D4** | **Level 2 受管外发核验的首期适配器清单** | **已拍板：覆盖原生 `personal_im` + `im_api.*`（飞书/Lark）+ 官方 Slack**；**严禁新增任何 Slack OAuth 权限**（完全复用既有 `users:read`/`users:read.email`/`chat:write` 等 scope，无需客户重新授权）；其余第三方 MCP 保持 Level 0 诚实边界 | 覆盖主力团队与客户高频外发场景，零 OAuth 迁移打扰。 |
