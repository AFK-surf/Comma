# TS station 的结构

station 逻辑全部是 TypeScript，原生约定见 [station-ts-native.md](station-ts-native.md)，存储见 [station-storage.md](station-storage.md)，轮次规则见 [design.md](design.md) 第 7 节。

## 进程结构

启动器持有锁、端口和稳定 PID；SIGUSR2 在新站就绪后退出旧站，安装器以 `station.json` 的 `startedAt` 变化确认交接。runner 保持 agent 的输入输出，站重启后从 `run/runners/<id>.sock` 重新接入。

## 写法

异步与编排用 Effect 4（组合根 `src/main.ts`）。station 自己的时间只走 Effect `Clock` 或 `src/ops/fibers.ts` 的 `Fibers`；与外部共用的时间（mtime、凭证到期、锁心跳、对端期限）只走 `wall`，别处不写 `Date.now`、`new Date()`、`setTimeout`、`setInterval`。能推送就不让客户端请求；只对外部系统（Slack、额度、更新源）保留定时。`GET /events` 的事件名和数据形状不变，另带 `id:` 行。

## 兼容约束清单

安装器、桌面 app、客户端和 cloud 依赖下面这些。改动只能向后兼容地追加。

- 命令行：`run --app --port --data --with-parent --handoff`、`enroll`、`status`、`id`、`handoff-version`、`channel`。退出码 3、2。`bin/comma-station` 的用法。
- 信号与文件：SIGTERM/USR1/USR2/HUP。`run/station.json`（单行，安装器用 sed 读）、`presence.json`、`ports.json`、`drained`、`handoff-failed`、`channel-ask/answer`、`update.*`。
- 数据目录：`mesh/secret.key`、`mesh/cloud.json`（字段和权限）、`config.json`（保留未知字段，0600）、`station.db`、`slack-names.json`、`sessions/`、`jobs/`、`thumbs/`、`uploads/`、`archive/`、`remote/`。
- `station.db` 的 `user_version` 是 12。station 拒绝打开别的版本。
- mesh：ALPN（`comma-station/admin/1`，含旧名 `ember/admin/1`）、首个流的 credential/续期、请求头行格式、关闭码、mDNS 两个名字、DHT、keeper、peer 协议。
- cloud：still.fail cloud 的 `/v1/stations/enroll|connect|notify`、`/v1/feedback`、`/v1/feedback/fixed`、`/v1/telemetry/traces`，Comma 控制面的 `/v1/comma/stations/enroll|connect|notify`，以及它们的签名和头。
- admin API：全部路由与字段（含给老客户端留的 `decision`、`declared` 旧词、`footprint`、`follows`）、幂等、语言头。
- MCP：全部工具名和参数、旧写法。
- 本地管理接口：`run/local-admin.sock`（Windows：`\\.\pipe\stillfail-local-admin-<hash>`）、`run/local-admin.address`、`local-admin.token`（0600）、`/local/accounts` 的路由和视图（RFC43 §3.3）。

## 已定

重启不断轮次（启动器 + runner）；随 station 发固定版本 Node；成员按 credential 角色授权，`viewer` 只读，共享账号等操作限 owner / admin（`src/mesh/credential.ts`、`src/api/`）。
