# Second pass on a Windows desktop, with PowerShell 7. The receipt covers isolation, shutdown, and optional y/n/s human results.
#   pwsh -NoProfile -File .\lsun-phase2-hand.ps1 -CandidatePackage <prod-full.nupkg> [-AutoCloseSeconds 30] [-PromptTimeoutSeconds 120] [-NoPrompt]
#   ... -CheckKit   check paths and, if supplied, the package. Do not extract or start anything.
# See lsun-phase2-hand.md for the VM Docs / report.md steps. Only -ApiBase selects a different service.
param(
  [string]$CandidatePackage,
  [string]$CandidateSha256 = "c7e7d4f27d598fe802e58997ad26b43ad6ce35c87ea8320f21d6e6f4eb5c8ef3",
  [string]$CandidateVersion = "2.0.0-pion.8",
  [string]$CandidateSha = "3e580a84ad4d9dd39f08f724f80a816a5ad0b776",
  [string]$Python,
  [string]$Stub,
  [string]$ApiBase = "",
  [int]$AutoCloseSeconds = 0,
  [int]$LimitMinutes = 15,
  [int]$PromptTimeoutSeconds = 120,
  [switch]$NoPrompt,
  [switch]$CheckKit
)

# Use the batch's process ownership, redirected environment, portable extraction,
# graceful quit (closing the window alone leaves Comma in the tray), registry cleanup and read-only trace scan.
$batchArgs = @{
  CandidateSha256 = $CandidateSha256
  CandidateVersion = $CandidateVersion
  CandidateSha = $CandidateSha
}
foreach ($key in $PSBoundParameters.Keys) {
  if ($key -notin @("ApiBase", "AutoCloseSeconds", "NoPrompt", "PromptTimeoutSeconds")) { $batchArgs[$key] = $PSBoundParameters[$key] }
}
. (Join-Path $PSScriptRoot "lsun-batch-verify.ps1") @batchArgs
$FixtureStub = Join-Path $PSScriptRoot "winvm_stub.py"

function Check-Phase2Inputs() {
  if (-not $CheckKit -and -not (On-Windows)) { throw "this runs on Windows only" }
  if ($LimitMinutes -lt 1 -or $LimitMinutes -gt 15 -or $AutoCloseSeconds -lt 0 -or $PromptTimeoutSeconds -lt 1) {
    throw "-LimitMinutes must be 1 to 15, -AutoCloseSeconds must be nonnegative, and -PromptTimeoutSeconds must be at least 1"
  }
  if ($ApiBase) {
    $url = $null
    if (-not [uri]::TryCreate($ApiBase, [UriKind]::Absolute, [ref]$url) -or $url.Scheme -notin @("http", "https") -or
        -not $url.Host -or $url.UserInfo -or $url.Fragment -or $url.Query) { throw "expected an HTTP(S) test API base" }
  } else {
    if (-not $Stub) { $script:Stub = $FixtureStub }
    $script:Stub = (Get-Item -LiteralPath $Stub -ErrorAction Stop).FullName
    if ($Stub -eq $FixtureStub -and -not (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "stub_api.py") -PathType Leaf)) {
      throw "winvm_stub.py requires ../stub_api.py"
    }
    if (-not $Python) { $script:Python = Find-Python }
    if (-not $Python -and -not $IsWindows) { $script:Python = "python3" }
    if (-not $Python) { throw "Python 3 is required for the local stub" }
    $script:Python = (Get-Command -Name $Python -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
  }
  if (-not $CandidatePackage -and -not $CheckKit) { throw "-CandidatePackage is required" }
  if ($CandidateSha -cnotmatch '^[0-9a-f]{40}$' -or $CandidateSha256 -notmatch '^[0-9a-f]{64}$' -or -not $CandidateVersion.Trim()) {
    throw "expected a full commit, SHA-256 and version"
  }
}

# The caller holds the package open for reading from the hash check through extraction.
function Read-Phase2Package($File) {
  if ((Get-FileHash -InputStream $File -Algorithm SHA256).Hash -ine $CandidateSha256) { throw "candidate SHA-256 mismatch" }
  $File.Position = 0
  $zip = [IO.Compression.ZipArchive]::new($File, [IO.Compression.ZipArchiveMode]::Read, $true)
  try {
    $entries = @($zip.Entries | Where-Object { $_.FullName -match '^lib/[^/]+/resources/build\.json$' })
    if ($entries.Count -ne 1) { throw "expected one resources/build.json" }
    $prefix = $entries[0].FullName.Substring(0, $entries[0].FullName.Length - "resources/build.json".Length)
    if (@($zip.Entries | Where-Object { $_.FullName -ieq ($prefix + "comma.exe") }).Count -ne 1) {
      throw "expected one comma.exe beside resources"
    }
    $reader = [IO.StreamReader]::new($entries[0].Open())
    try { $build = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable } finally { $reader.Dispose() }
    if ($build.version -cne $CandidateVersion -or $build.buildSha -cne $CandidateSha -or
        $build.channel -cne "prod" -or $build.identity -cne "inherit") { throw "unexpected candidate build.json" }
    # analytics_host.pion reads this separately from the API origin. Disable reporting in the temporary copy only.
    $build.Remove("posthogKey")
    $build.Remove("posthogHost")
    $build.Remove("feedBase")
    @{ prefix = $prefix; build = $build }
  } finally { $zip.Dispose() }
}

function Is-InputRedirected() {
  try { [Console]::IsInputRedirected } catch { $true }
}

function Read-HumanLine([string]$Prompt, [int]$TimeoutMs) {
  if ($TimeoutMs -le 0) { return @{ status = "timeout"; value = $null } }
  Write-Host -NoNewline $Prompt
  try {
    if (-not ("LsunLineReader" -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Threading;
public static class LsunLineReader {
  public static int Read(int timeoutMs, out string value) {
    value = null;
    if (timeoutMs <= 0) return 0;
    string result = null;
    bool failed = false;
    var done = new ManualResetEventSlim(false);
    var thread = new Thread(() => {
      try { result = Console.In.ReadLine(); }
      catch { failed = true; }
      finally { try { done.Set(); } catch { } }
    }) { IsBackground = true };
    thread.Start();
    if (!done.Wait(timeoutMs)) return 0;
    done.Dispose();
    if (failed || result == null) return -1;
    value = result;
    return 1;
  }
}
'@
    }
    $val = $null
    $rc = [LsunLineReader]::Read($TimeoutMs, [ref]$val)
    if ($rc -eq 0) {
      Write-Host ""
      return @{ status = "timeout"; value = $null }
    }
    if ($rc -eq 1) { return @{ status = "ok"; value = $val } }
    return @{ status = "eof"; value = $null }
  } catch {
    return @{ status = "eof"; value = $null }
  }
}

function Parse-HumanAnswer($Raw) {
  if ($null -eq $Raw) { return "not_run" }
  switch ($Raw.Trim().ToLowerInvariant()) {
    "y" { "pass" }
    "n" { "fail" }
    "" { "not_run" }
    "s" { "not_run" }
    default { "not_run" }
  }
}

function Save-Phase2Receipt($Receipt) {
  $dir = Join-Path $script:Work "receipt"
  $dest = Join-Path $dir "phase2-receipt.json"
  $tmp = Join-Path $dir "phase2-receipt.json.tmp"
  [System.IO.File]::WriteAllText($tmp, (Redact ($Receipt | ConvertTo-Json -Depth 5)))
  [System.IO.File]::Move($tmp, $dest, $true)
}

function Prompt-Phase2Human($Receipt, [int]$BudgetSeconds, [scriptblock]$OnUpdate = $null) {
  if ($AutoCloseSeconds -ne 0 -or $NoPrompt -or -not $Receipt.window_shown -or -not $Receipt.clean_exit) { return }
  if ($BudgetSeconds -le 0 -or (Is-InputRedirected)) { return }
  $until = (Now).AddSeconds($BudgetSeconds)
  $questions = @(
    @{ key = "chinese_ime"; text = "中文输入法组字按 Esc 仅取消组字未关任务？(y=pass / n=fail / 回车或 s=not_run): " },
    @{ key = "microphone"; text = "真实麦克风开始/暂停/停止录音正常？(y=pass / n=fail / 回车或 s=not_run): " }
  )
  foreach ($q in $questions) {
    $leftMs = [int][math]::Floor(($until - (Now)).TotalMilliseconds)
    if ($leftMs -le 0) {
      Say "人工问答超时，保留已记录结果与其余 not_run。"
      return
    }
    $res = Read-HumanLine $q.text $leftMs
    if ($res.status -eq "timeout") {
      Say "人工问答超时，保留已记录结果与其余 not_run。"
      return
    }
    if ($res.status -ne "ok") { return }
    $Receipt.human_only[$q.key] = Parse-HumanAnswer $res.value
    if ($null -ne $OnUpdate) { & $OnUpdate }
  }
}

function Assert-CommaStopped() {
  # A portable copy may be outside the installed folders. Process names also work without access to the path.
  if ((Get-Process -Name comma,comma-staging -ErrorAction SilentlyContinue) -or @(Person-Procs).Count) {
    throw "请先退出 Comma 和 Comma Staging，包括托盘进程。脚本不会关闭现有进程。"
  }
}

function Run-Phase2Window([hashtable]$Env, $Receipt) {
  $base = $ApiBase
  $server = $null
  if (-not $base) {
    $stubArgs = @()
    if ($Stub -eq $FixtureStub) { $stubArgs = @((Join-Path $Env.USERPROFILE "Comma Drive"), $script:PionData) }
    $port = Start-Stub $Env -StubArgs $stubArgs
    if ($port -lt 1 -or $port -gt 65535) { throw "local stub did not start" }
    $server = $script:Started[-1]
    if ($server.HasExited) { throw "local stub stopped before launch" }
    $base = "http://127.0.0.1:$port"
    if (-not $AutoCloseSeconds) { Write-Host "本机测试账号 lin@example.com，验证码 424242。请勿输入真实账号。" }
  } else { Say "本次使用您指定的测试服务，请仅用测试账号。" }

  Assert-CommaStopped
  # opts.pion selects Dev for --api-base. main.pion passes this origin to NetApp and the explicit
  # --data-dir to handoff_refusal, so no existing Electron account or settings are imported.
  $exe = Join-Path $script:InstallRoot "current\comma.exe"
  $app = Start-Program (Start-Info $exe @("--api-base", $base, "--data-dir", $script:PionData) $Env)
  $null = $app.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
  $null = $app.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
  if ($AutoCloseSeconds) {
    Say "自动彩排仅检查窗口和退出，跳过中文输入法和麦克风。"
  } else {
    Say "① 在首页聊天框和新建任务（Ctrl+N）里分别用中文输入法打拼音。候选词出现时按一次 Esc，应只取消组字，输入框仍在。"
    if (-not $ApiBase -and $Stub -eq $FixtureStub) {
      Say "关闭新建任务，进入任务（Tasks）→ VM Docs → 打开 report.md。在右栏正文里重复组字和 Esc。"
      Say "双击右栏公式 x^2，在源码里重复组字和 Esc，应保留源码框。候选词消失后再按 Esc，应恢复公式，任务和文档仍在（#9002）。"
    }
    Say "② 用麦克风开始/暂停/停止录音一次后关闭窗口。退出后将依次询问输入法与麦克风结果写入回执（-NoPrompt 可跳过）。"
  }

  # Check only this process's window, at most four times per second. Leave time for the tray quit and cleanup.
  $until = $script:Deadline.AddSeconds(-[math]::Min($QuitLimitS, 15 * $LimitMinutes))
  $shown = $null
  while (-not $app.WaitForExit(250)) {
    if ($server -and $server.HasExited) { throw "local stub exited during the check" }
    if ((Now) -ge $until) { throw "time limit reached" }
    $app.Refresh()
    if ($app.MainWindowHandle -ne [IntPtr]::Zero) {
      if (-not $shown) { $shown = Now; $Receipt.window_shown = $true }
      if ($AutoCloseSeconds -gt 0 -and (Now) -ge $shown.AddSeconds($AutoCloseSeconds)) {
        $Receipt.auto_close_triggered = $true
        break
      }
    } elseif ($shown) { break }
  }
  if (-not $shown) { throw "Comma exited without a visible window" }
  if ($AutoCloseSeconds -and -not $Receipt.auto_close_triggered) { throw "window closed before the scheduled quit" }
  if (-not $app.HasExited) {
    $code = Quit-Last
    if ($code -cne "0" -and ($code -or -not $app.HasExited)) { throw "Comma did not quit normally: $code" }
  }
  if (-not $app.WaitForExit(1000) -or $app.ExitCode -ne 0) { throw "Comma did not exit with code 0" }
  if ($server -and $Stub -eq $FixtureStub) {
    if ($server.HasExited) { throw "local stub exited before Comma" }
    $server.StandardInput.Close()
    if (-not $server.WaitForExit(5000) -or $server.ExitCode -ne 0) { throw "local stub did not exit cleanly" }
  }
}

function Invoke-Phase2() {
  $from = Now
  Check-Phase2Inputs
  if (-not $CandidatePackage) { Say "kit ok: scripts only, no candidate package checked"; return }
  if (-not $CheckKit) {
    Say "第二段手点检查期间，请保持已安装的 Comma 和 Comma Staging 退出，包括托盘进程。"
    Assert-CommaStopped
  }
  $script:CandidatePackage = (Get-Item -LiteralPath $CandidatePackage -ErrorAction Stop).FullName
  $file = [IO.File]::OpenRead($CandidatePackage)
  try {
    $kit = Read-Phase2Package $file
    if ($CheckKit) { Say "kit ok: candidate $CandidateVersion ($CandidateSha)"; return }
    $stamp = $from.ToString("yyyyMMddTHHmmssfffffff", [cultureinfo]::InvariantCulture)
    $script:RunId2 = "surf.comma.lsunverify.$stamp"
    $script:Work = Join-Path (Resolve-LongPath ([IO.Path]::GetTempPath())) "comma-phase2-hand-$stamp"
    $script:InstallRoot = Join-Path $script:Work "app"
    $script:ExeName = "comma.exe"
    $script:PionData = Join-Path $script:Work "data"
    $script:Deadline = $from.AddMinutes($LimitMinutes).AddSeconds(-[math]::Min($CleanupReserveS, 20 * $LimitMinutes))
    $null = New-Item -ItemType Directory -Path $script:Work
    $null = New-Item -ItemType Directory -Path (Join-Path $script:Work "receipt")
    $before = $null
    $owned = $false
    $r = [ordered]@{
      candidate_version = $CandidateVersion; candidate_sha = $CandidateSha; candidate_sha256 = $CandidateSha256.ToLowerInvariant()
      api_mode = $(if ($ApiBase) { "explicit" } else { "loopback_stub" })
      window_shown = $false; auto_close_seconds = $AutoCloseSeconds; auto_close_triggered = $false
      # winvm-cases.ps1 #9002 sends Esc outside IME composition. Only the operator can verify composition and audio.
      human_only = [ordered]@{ chinese_ime = "not_run"; microphone = "not_run" }
      clean_exit = $false; leftover_procs = @(); leftover_traces = @(); error = ""
    }
    $hardCutoff = $from.AddMinutes($LimitMinutes).AddSeconds(-$LimitSlackS)
    try {
      Start-Limit ([int]($hardCutoff - (Now)).TotalSeconds)
      if (@(Own-Keys).Count) { throw "the test identity is already in use" }
      $owned = $true
      $before = Real-State $ReadBeforeS
      foreach ($d in @("Local", "Roaming", "home", "Temp")) { $null = New-Item -ItemType Directory -Path (Join-Path $script:Work $d) }
      # winvm_stub.seed creates the data directory itself and refuses to reuse an existing profile.
      if ($ApiBase -or $Stub -ne $FixtureStub) { $null = New-Item -ItemType Directory -Path $script:PionData }
      New-Install $CandidatePackage $script:InstallRoot -AppPrefix $kit.prefix
      [IO.File]::WriteAllText((Join-Path $script:InstallRoot "current\resources\build.json"), ($kit.build | ConvertTo-Json -Depth 32 -Compress))
      $env2 = Own-Env
      $env2.HOME = $env2.USERPROFILE
      $env2.COMMA_AUDIO_FAKE = "0"
      Run-Phase2Window $env2 $r
      $r.clean_exit = $true
    } catch { $r.error = $_.Exception.Message }
    finally {
      try {
        $r.leftover_procs = @(try { Own-Names (End-Own) } catch { "not read: $($_.Exception.Message)" })
        if ($owned) { $r.leftover_traces += @(try { Remove-OwnKeys } catch { "registry: $($_.Exception.Message)" }) }
        $r.leftover_traces += @(try { Own-Traces } catch { "not read: $($_.Exception.Message)" })
        foreach ($d in @(Get-ChildItem -LiteralPath $script:Work -Force | Where-Object { $_.Name -cne "receipt" })) {
          try { Remove-Item -LiteralPath $d.FullName -Recurse -Force } catch { $r.leftover_traces += "folder: $($d.Name)" }
        }
        if ($null -ne $before) {
          try { Assert-CommaStopped } catch {
            $msg = $_.Exception.Message
            $r.error = if ($r.error) { "$($r.error); $msg" } else { $msg }
          }
          try { if (@(Listing-Changes $before (Real-State $ReadAfterS)).Count) { $r.leftover_traces += "existing Comma state changed" } }
          catch { $r.leftover_traces += "state check: $($_.Exception.Message)" }
        }
        # Persist cleanup results, errors and initial not_run human_only BEFORE prompting,
        # so an interrupted or timed-out prompt can never lose the receipt.
        Save-Phase2Receipt $r
        $promptBudgetS = [math]::Min($PromptTimeoutSeconds, [int][math]::Floor(($hardCutoff - (Now)).TotalSeconds) - 15)
        if ($promptBudgetS -gt 0) {
          Prompt-Phase2Human $r $promptBudgetS { Save-Phase2Receipt $r }
        }
        Say "receipt: $(Join-Path $script:Work 'receipt\phase2-receipt.json')"
        if ($r.leftover_traces -like "firewall rule:*") { Say "防火墙规则明细（只读）：receipt/firewall-traces.txt" }
      } finally { Stop-Limit }
    }
    if ($r.error -or -not $r.clean_exit -or $r.leftover_procs.Count -or $r.leftover_traces.Count) {
      throw "启动、退出或清理未通过。$($r.error) 请查看回执。"
    }
  } finally { $file.Dispose() }
}

if ($MyInvocation.InvocationName -ceq ".") { return }
try { Invoke-Phase2 } catch { Say "lsun-phase2-hand: $($_.Exception.Message)"; exit 1 }
