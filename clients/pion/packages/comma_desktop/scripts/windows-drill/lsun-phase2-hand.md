# Windows 第二段手点检查

请先退出 Comma 和 Comma Staging，包括托盘中的进程。两段检查期间都不要另开这两个应用。
使用 PowerShell 7 和 Python 3。保留脚本目录结构，上一层的 `stub_api.py` 也要保留。

在本目录打开 PowerShell。把 `$pkg` 设为生产候选包的实际路径。

```powershell
$pkg = "$HOME\Downloads\surf.comma.desktop-2.0.0-pion.8-prod-full.nupkg"
pwsh -NoProfile -File .\lsun-phase2-hand.ps1 -CandidatePackage $pkg -CheckKit
pwsh -NoProfile -File .\lsun-phase2-hand.ps1 -CandidatePackage $pkg
```

第一条脚本命令只读校验包。校验通过后再执行第二条。
脚本只在临时目录解包。默认服务 `winvm_stub.py` 只监听 `127.0.0.1`。
使用测试邮箱 `lin@example.com` 和验证码 `424242` 登录。请勿输入真实账号。
本次检查请保留默认服务。显式指定 `-ApiBase` 会改用指定地址。

## 1. 中文输入法和 Esc

1. 在首页聊天框输入拼音。候选词出现时，按一次 Esc。确认只取消组字，焦点仍在聊天框。
2. 按 Ctrl+N 打开新建任务。重复组字和 Esc。确认对话框保持打开。再按 Esc 关闭对话框。
3. 进入任务（Tasks），选择 **VM Docs**。在对话中找到附件 **report.md**，点打开或预览。
4. 在右栏文档的正文里重复组字和 Esc。确认文档保持打开。
5. 双击公式 **x²**。在公式的 Markdown 源码框内重复组字和 Esc。确认源码框仍在。
6. 确认已无候选词，再按一次 Esc。确认公式恢复显示，任务和右栏文档仍在。

第 6 步对应 #9002。`winvm-cases.ps1` 只自动检查非组字状态下的 Esc。
请单独记录前 5 步的真人输入法结果。

## 2. 麦克风与退出回执

1. 回到聊天框，启动一次麦克风录音，测试开始、暂停和停止录音。只录一小段测试语音，无需发送。
2. 关闭窗口，等待脚本完成清理。
3. 清理完成后脚本会先落盘初始 `receipt/phase2-receipt.json`（含清理结果与初始 `not_run`）。交互终端下（未传 `-AutoCloseSeconds` 且未传 `-NoPrompt`），随后限时依次询问两项（`-PromptTimeoutSeconds`，默认 120 秒且不超过总时限余量），每答一题即原子更新回执：
   - `chinese_ime`：中文输入法组字按 `Esc` 仅取消组字未关任务（`y`=pass / `n`=fail / 回车或 `s`=not_run）
   - `microphone`：真实麦克风开始/暂停/停止录音正常（`y`=pass / `n`=fail / 回车或 `s`=not_run）
4. 如需跳过退出后问答，加 `-NoPrompt` 参数。传入 `-AutoCloseSeconds > 0`、重定向输入、遇到 EOF 或问答超时时，脚本不阻塞，干净退出并保留已记录结果与其余 `not_run`。

脚本默认限时 15 分钟，预留部分时间退出和清理。检测到残留时，脚本返回非零退出码。
若有防火墙规则命中本次临时目录，请查看 `receipt/firewall-traces.txt`。脚本只读取规则。

`batch_rehearsal` 使用同一生产包，窗口显示 10 秒后自动退出（`-AutoCloseSeconds 10`），不弹问答。
回执中的 `human_only` 记录这两项的人工实测结果；未问答或跳过时保持 `not_run`。
