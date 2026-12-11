# TS station 的原生部分：启动器、runner、mesh 插件、Windows 的桌面画面

预编译程序经 `scripts/native.ts` 获取。

## 1. runner（`native/runner`，`comma-runner`）

`comma-runner --dir <run/runners> --id <id> [--cwd <dir>] -- <program> <args…>`：每个 agent 进程一个 runner，station 重启或崩溃不影响 agent。runner 先 `setsid()`，agent 自成进程组（station 按 pgid 结束）；写 `<id>.json`（0600），输出追加到 `<id>.out`/`<id>.err`，stdin 由 runner 持有；就绪后在 stdout 写一行 `{"ready":true,…}`，失败非 0 退出。
**runner 在不在只看 `<id>.sock` 是否应答，不看 json 里的 pid**（pid 可能已被复用）；连得上就拒绝启动（`<id> is already kept by a runner`，退出码 1）。
socket 每条消息一行 JSON，只服务最新发过消息的连接。客户端 → runner：`attach`、`ack {out, err}`、`write {data}`、`close_stdin`、`signal {signal: TERM|KILL|INT, group}`、`done`；runner → 客户端：`out {stream, at, data}`（偏移连续）、`exit {code, signal}`（输出全部推完后）、`error`。未收到 `done` 时 runner 保留文件 `LINGER` 后自清理。

### LAN 脚本（`comma-runner --lan-script`）

`src/connector/lan-script.ts` 每次一个 runner 跑一个脚本，运行时与网关固件同一份（Micro QuickJS，编译时由 `native/runner/build.rs` 调用 `native/runner/lan-script/fetch.sh` 按 `HARDWARE_COMMIT` + `SHA256SUMS` 从 AFK-surf/Hardware `firmware/components/lan_script` 拉取校验；升级时先改 Hardware 源，再同步更新 Cue 的 `HARDWARE_COMMIT` 与 `SHA256SUMS`）。网络请求由 station 执行并受限，runner 只跑脚本和加解密；超过 `timeout_ms` + 2 s 被杀。

## 2. 启动器（`native/launcher`，`comma-station`）

- `run --app DIR [--port N] [--data DIR] [--with-parent]`（`--handoff FILE` 仅删除该文件）；`enroll`、`status`、`id`、`channel`、`comma-client`、`computer-use` 直接 exec Node（`$COMMA_STATION_NODE` 可替换）；`handoff-version` 打印 `2`。
- 数据目录：`--data` > `$COMMA_STATION_DATA` > `$EMBER_DATA` > `~/.comma-station`（`~/.ember` 首次迁移并留链接）。`flock` `<data>/run/station.lock`，拿不到退出码 3（桌面 app 依赖）。
- 启动器 bind MCP 端口和回环口并以继承 fd 交给 Node，交接时端口不空档；指定端口拿不到即失败。
- `<data>/run/station.json` 一行 `{"pid","startedAt","version","handoff":1,"drain":1,"channel":1}`，安装器用 sed 读，格式不能变。
- 信号：SIGUSR2 交接（失败写 `run/handoff-failed`，成功更新 `startedAt`、pid 不变）；SIGUSR1、SIGHUP 转给 Node（drain 完写 `run/drained`）；SIGTERM、SIGINT 停止。Node 意外退出按递增间隔重启，连续就绪前退出则交给 launchd。`--with-parent` 父进程消失即按 SIGTERM。

## 3. mesh 插件（`native/mesh`，`mesh.node`）

station 和桌面 core 共用（接口见 `native/mesh/src/lib.rs`）：iroh endpoint、relay、mDNS/DHT 发现、keeper（ALPN `stillfail/keep/1`）、经 Salix 的自定义传输（`salix.rs`）、缩略图与 thumbhash、跨进程归档锁、Markdown 链接解析、不跟随符号链接的打开、Profile 逻辑。所有异步操作不阻塞 Node 主线程。

## 4. Windows 桌面画面（`native/desktop-screen`，`comma-desktop-screen.exe`）

移植自 still.fail `station/native/screen`（只改名）：Windows.Graphics.Capture、Media Foundation H.265/H.264、SendInput；见 [desktop-screen.md](desktop-screen.md)。cargo-zigbuild 交叉编译，`bundle.sh win32-x64` 放到 `main.js` 旁；采集、编码、HDR 测试只在 Windows 上跑。
