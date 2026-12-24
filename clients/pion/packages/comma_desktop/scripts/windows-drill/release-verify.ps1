param(
  [Parameter(Mandatory)][string]$ProdArtifactDir,
  [Parameter(Mandatory)][string]$StagingArtifactDir,
  [Parameter(Mandatory)][string]$ExpectProdSha256,
  [Parameter(Mandatory)][string]$ExpectStagingSha256,
  [Parameter(Mandatory)][string]$OutDir,
  [string]$ExpectStagingCommit = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class RvWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder b, int n);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte sc, uint f, UIntPtr e);
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
  [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr h, IntPtr r, bool e);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  public static uint Pid(IntPtr h) { uint p = 0; GetWindowThreadProcessId(h, out p); return p; }
  public static string Title(IntPtr h) { var sb = new StringBuilder(256); GetWindowTextW(h, sb, sb.Capacity); return sb.ToString(); }
  public static List<IntPtr> All() { var res = new List<IntPtr>(); EnumWindows((h, l) => { res.Add(h); return true; }, IntPtr.Zero); return res; }
  public static void Click(int x, int y) { SetCursorPos(x, y); System.Threading.Thread.Sleep(120); mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60); mouse_event(4, 0, 0, 0, UIntPtr.Zero); }
  public static bool Front(IntPtr h) { keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero); return SetForegroundWindow(h); }
}

public static class RvCrash {
  const uint PROCESS_CREATE_THREAD = 0x0002;
  const uint PROCESS_QUERY_INFORMATION = 0x0400;
  const uint PROCESS_VM_OPERATION = 0x0008;
  const uint PROCESS_VM_WRITE = 0x0020;
  const uint PROCESS_VM_READ = 0x0010;
  const uint CRASH_PROC_ACCESS = PROCESS_CREATE_THREAD | PROCESS_QUERY_INFORMATION | PROCESS_VM_OPERATION | PROCESS_VM_WRITE | PROCESS_VM_READ;
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern IntPtr CreateRemoteThread(IntPtr hProcess, IntPtr lpThreadAttributes, UIntPtr dwStackSize, IntPtr lpStartAddress, IntPtr lpParameter, uint dwCreationFlags, out uint lpThreadId);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool CloseHandle(IntPtr hObject);
  public static uint TriggerNullThread(int pid) {
    IntPtr hProc = OpenProcess(CRASH_PROC_ACCESS, false, pid);
    if (hProc == IntPtr.Zero) {
      int err = Marshal.GetLastWin32Error();
      throw new InvalidOperationException("OpenProcess failed for pid " + pid + " (win32=" + err + ")");
    }
    try {
      uint tid = 0;
      IntPtr hThread = CreateRemoteThread(hProc, IntPtr.Zero, UIntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, out tid);
      if (hThread == IntPtr.Zero) {
        int err = Marshal.GetLastWin32Error();
        throw new InvalidOperationException("CreateRemoteThread failed for pid " + pid + " (win32=" + err + ")");
      }
      CloseHandle(hThread);
      return tid;
    } finally {
      CloseHandle(hProc);
    }
  }
}
"@
$null = [RvWin]::SetProcessDpiAwarenessContext([IntPtr](-4))

Add-Type -ReferencedAssemblies ([System.Windows.Automation.AutomationElement].Assembly.Location), ([System.Windows.Automation.ControlType].Assembly.Location) -TypeDefinition @'
using System.Windows.Automation;
public static class RvUia {
  static AutomationFocusChangedEventHandler h;
  public static void Listen() { if (h != null) return; h = (s, e) => { }; Automation.AddAutomationFocusChangedEventHandler(h); }
}
'@
[RvUia]::Listen()

$script:SecretLiterals = [System.Collections.Generic.List[string]]::new()
$script:ExitCode = 0
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Redact-Text([string]$Text) {
  if ([string]::IsNullOrEmpty($Text)) { return "" }
  $out = $Text
  foreach ($s in $script:SecretLiterals) {
    if (-not [string]::IsNullOrEmpty($s)) {
      $out = $out.Replace($s, "<redacted-secret>")
    }
  }
  $out = [regex]::Replace($out, 'phc_[A-Za-z0-9_-]{20,}', '<redacted-posthog-key>')
  $out = [regex]::Replace($out, '(?i)(Bearer\s+)[A-Za-z0-9._~+/=-]+', '$1<redacted>')
  $out = [regex]::Replace($out, '(?i)([A-Za-z]:\\+Users\\+)[^\\/\r\n"]+', '$1<user>')
  $out = [regex]::Replace($out, '(?i)(?<![A-Za-z0-9._%+-])(?!lin@example\.com\b)[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '<redacted-email>')
  return $out
}

function Say([string]$m) {
  Write-Host ("[verify $(Get-Date -Format 'HH:mm:ss')] " + (Redact-Text $m))
}

function Get-JsonString($Obj, [string]$Name) {
  if ($null -eq $Obj) { return "" }
  $prop = $Obj.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return "" }
  return [string]$prop.Value
}

function Format-ExitCodeHex([int]$Code) {
  $u = [System.BitConverter]::ToUInt32([System.BitConverter]::GetBytes($Code), 0)
  return ("0x{0:x8}" -f $u)
}

function Read-Shared([string]$p) {
  if (-not (Test-Path -LiteralPath $p)) { return "" }
  $fs = [System.IO.File]::Open($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
  try {
    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
    return $sr.ReadToEnd()
  } finally {
    $fs.Dispose()
  }
}

function Test-SecondRestartAuth([string]$NewStubText) {
  $authOk = ($NewStubText -match '(?m)^AUTH_OK GET /v1/comma/(me/profile|workspaces|me/bootstrap)(\?[^\s]*)?\r?$')
  $auth401 = ($NewStubText -match '(?m)^AUTH_401\b')
  $noRelogin = ($NewStubText -notmatch '/v1/comma/auth/email/login')
  return [ordered]@{
    ok = ($authOk -and (-not $auth401) -and $noRelogin)
    auth_ok = $authOk
    auth_401 = $auth401
    no_relogin = $noRelogin
  }
}

function Test-SqliteTablesOutput([int]$ExitCode, [string]$Output, [string[]]$RequiredTables) {
  if ($ExitCode -ne 0) {
    return [ordered]@{ ok = $false; count = 0; tables = @(); reason = "sqlite_exit_${ExitCode}" }
  }
  try {
    $obj = ($Output.Trim()) | ConvertFrom-Json -ErrorAction Stop
    $tables = @($obj.tables | ForEach-Object { [string]$_ })
    $count = [int]$obj.count
  } catch {
    return [ordered]@{ ok = $false; count = 0; tables = @(); reason = "sqlite_bad_json" }
  }
  if ($count -le 0 -or $tables.Count -le 0 -or $count -ne $tables.Count) {
    return [ordered]@{ ok = $false; count = $count; tables = $tables; reason = "sqlite_empty_or_mismatch" }
  }
  $missing = @($RequiredTables | Where-Object { $tables -cnotcontains $_ })
  if ($missing.Count -gt 0) {
    return [ordered]@{ ok = $false; count = $count; tables = $tables; reason = "missing_tables:$($missing -join ',')" }
  }
  return [ordered]@{ ok = $true; count = $count; tables = $tables; reason = "ok" }
}

function Test-CacheLogHealthy([string]$LogText) {
  $badRe = '(UnkeptStore|store does not open|cannot open the cache|cannot initialize the cache|cache:\s*damaged database preserved)'
  $onDevice = ($LogText -match 'cache: on the device')
  $bad = ($LogText -match $badRe)
  return [ordered]@{
    ok = ($onDevice -and (-not $bad))
    on_device = $onDevice
    bad_cache = $bad
  }
}

function Test-SecondRestartGate([bool]$Launch1DbOk, [bool]$Launch1Exited, [bool]$Launch2HwndOk, [bool]$Auth2Ok, [bool]$Cache2Ok, [bool]$Launch2DbOk) {
  return ($Launch1DbOk -and $Launch1Exited -and $Launch2HwndOk -and $Auth2Ok -and $Cache2Ok -and $Launch2DbOk)
}

function Read-SqliteTablesCheck($DbFile, [string[]]$RequiredTables) {
  if ($null -eq $DbFile) {
    return [ordered]@{ ok = $false; info = "missing"; result = [ordered]@{ ok = $false; count = 0; tables = @(); reason = "missing" } }
  }
  $pyOut = @(& python -c "import json,sqlite3,sys; c=sqlite3.connect('file:' + sys.argv[1].replace('\\','/') + '?mode=ro', uri=True, timeout=10); ts=[r[0] for r in c.execute('SELECT name FROM sqlite_master WHERE type=?', ('table',))]; print(json.dumps({'count': len(ts), 'tables': ts}))" $DbFile.FullName 2>&1)
  $pyExit = [int]$LASTEXITCODE
  $res = Test-SqliteTablesOutput $pyExit ($pyOut -join "`n") $RequiredTables
  $info = "ok=$($res.ok) count=$($res.count) tables=$($res.tables -join ',') reason=$($res.reason)"
  if (-not $res.ok -and $pyOut.Count -gt 0) {
    $rawJoined = Redact-Text ($pyOut -join " ")
    if ($rawJoined.Length -gt 200) { $rawJoined = $rawJoined.Substring(0, 200) }
    $info += " raw=${rawJoined}"
  }
  return [ordered]@{ ok = $res.ok; info = $info; result = $res }
}

function Get-HostLogMark([string[]]$Dirs) {
  $mark = @{}
  foreach ($d in $Dirs) {
    if ([string]::IsNullOrWhiteSpace($d) -or -not (Test-Path -LiteralPath $d -PathType Container)) { continue }
    $files = @(Get-ChildItem -LiteralPath $d -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.log', '.txt') })
    foreach ($f in $files) {
      $mark[$f.FullName] = [int64]$f.Length
    }
  }
  return $mark
}

function Read-NewHostLogs([string[]]$Dirs, [hashtable]$Mark) {
  $chunks = [System.Collections.Generic.List[string]]::new()
  foreach ($d in $Dirs) {
    if ([string]::IsNullOrWhiteSpace($d) -or -not (Test-Path -LiteralPath $d -PathType Container)) { continue }
    $files = @(Get-ChildItem -LiteralPath $d -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.log', '.txt') } | Sort-Object LastWriteTimeUtc)
    foreach ($f in $files) {
      try {
        $from = [int64]0
        if ($null -ne $Mark -and $Mark.ContainsKey($f.FullName)) { $from = [int64]$Mark[$f.FullName] }
        $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        try {
          if ($from -gt $fs.Length) { $from = 0 }
          if ($from -ge $fs.Length) { continue }
          $null = $fs.Seek($from, [System.IO.SeekOrigin]::Begin)
          $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, ($from -eq 0))
          $text = $sr.ReadToEnd()
          if ($text) { $chunks.Add($text) }
        } finally {
          $fs.Dispose()
        }
      } catch {
        Say "Read-NewHostLogs skipped $($f.Name): $($_.Exception.Message)"
      }
    }
  }
  return ($chunks -join "`n")
}

function Wait-Window([int]$ProcId, [int]$Sec) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $Sec) {
    $h = @([RvWin]::All() | Where-Object { [RvWin]::Pid($_) -eq [uint32]$ProcId -and [RvWin]::IsWindowVisible($_) -and [RvWin]::Title($_) -match "Comma" }) | Select-Object -First 1
    if ($h) { return $h }
    Start-Sleep -Milliseconds 300
  }
  return [IntPtr]::Zero
}

function Stop-Clean($Proc, [IntPtr]$Hwnd, [string]$Label) {
  if ($null -eq $Proc) { return "missing_proc" }
  try {
    if ($Proc.HasExited) {
      $Proc.WaitForExit()
      $hex = Format-ExitCodeHex $Proc.ExitCode
      Say "${Label} pid=$($Proc.Id) close_behavior=already_exited exit_code=${hex}"
      return "already_exited:$hex"
    }
    $wmClose = "skipped_no_hwnd"
    if ($Hwnd -ne [IntPtr]::Zero) {
      $posted = [RvWin]::PostMessageW($Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
      $wmClose = if ($posted) { "posted" } else { "post_failed" }
    }
    if ($Proc.WaitForExit(15000)) {
      $Proc.WaitForExit()
      $hex = Format-ExitCodeHex $Proc.ExitCode
      Say "${Label} pid=$($Proc.Id) close_behavior=wm_close_exited wm_close=${wmClose} exit_code=${hex}"
      return "wm_close_exited:$hex"
    }
    Say "${Label} pid=$($Proc.Id) close_behavior=tray_or_timeout_force_stop wm_close=${wmClose} reason=`"WM_CLOSE did not exit within 15s (desktop app keeps running in tray on window close or quit timed out); forcing Stop-Process`""
    Stop-Process -Id $Proc.Id -Force -ErrorAction SilentlyContinue
    $forced = $Proc.WaitForExit(5000)
    if ($forced) { $Proc.WaitForExit() }
    Say "${Label} pid=$($Proc.Id) close_behavior=tray_or_timeout_force_stop forced_exit=${forced}"
    return "tray_or_timeout_force_stop:forced_exit=$forced"
  } catch {
    Say "${Label} pid=$($Proc.Id) close_behavior=error err=$($_.Exception.Message)"
    return "error"
  }
}

function Start-Stub([string]$OutLog, [string]$ErrLog) {
  $env:STUB_VERBOSE = "1"
  $p = Start-Process -FilePath "python" -ArgumentList @("-u", "clients/pion/packages/comma_desktop/scripts/stub_api.py") `
    -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog -PassThru -NoNewWindow
  $port = $null
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while (-not $port -and $sw.Elapsed.TotalSeconds -lt 20) {
    Start-Sleep -Milliseconds 150
    $txt = Read-Shared $OutLog
    if ($txt -match '(?m)^PORT (\d+)') { $port = [int]$Matches[1] }
  }
  if (-not $port) {
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    throw "stub_api.py did not print PORT within 20s"
  }
  return @{ Proc = $p; Port = $port }
}

function Stop-ProcForce($Proc) {
  if ($null -eq $Proc) { return }
  try {
    if (-not $Proc.HasExited) {
      Stop-Process -Id $Proc.Id -Force -ErrorAction SilentlyContinue
      $null = $Proc.WaitForExit(5000)
    }
  } catch {
    Say "Stop-ProcForce error: $($_.Exception.Message)"
  }
}

$Summary = [ordered]@{}
$Failed = [System.Collections.Generic.List[string]]::new()
$CloseBehaviors = [ordered]@{}
$prodVersion = "unknown"
$prodCommit = "unknown"
$stagVersion = "unknown"
$stagCommit = "unknown"
$stagChannel = "unknown"
$crashLocalQueueStatus = "not_run"
$backendReceiptStatus = "requires_posthog_query(not_run)"
# "http_2xx" only where the app itself logged the capture server's 2xx for the crash report; else a person must ask PostHog.
$backendReceipt = "requires_posthog_query"

function Check([string]$Name, [bool]$Ok, [string]$Scope, [string]$Receipt, [string]$Detail) {
  $cleanDetail = Redact-Text $Detail
  $Summary[$Name] = [ordered]@{
    ok = $Ok
    scope = $Scope
    receipt = $Receipt
    detail = $cleanDetail
  }
  if ($Ok) { Say "PASS [${Name}] scope=${Scope} receipt=${Receipt}: ${cleanDetail}" }
  else { Say "FAIL [${Name}] scope=${Scope} receipt=${Receipt}: ${cleanDetail}"; $Failed.Add("${Name} (scope=${Scope}, receipt=${Receipt}): ${cleanDetail}") }
}

function Write-SummaryAndLine([string]$OverallStatus) {
  $meta = [ordered]@{
    status = $OverallStatus
    prod_version = $prodVersion
    prod_commit = $prodCommit
    staging_version = $stagVersion
    staging_commit = $stagCommit
    staging_channel = $stagChannel
    upgraded_from_dot4 = "not_run"
    crash_local_queue = (Redact-Text $crashLocalQueueStatus)
    backend_receipt = (Redact-Text $backendReceiptStatus)
    close_behaviors = $CloseBehaviors
    checks = $Summary
  }
  $summaryPath = Join-Path $OutDir "summary.json"
  [System.IO.File]::WriteAllText($summaryPath, (($meta | ConvertTo-Json -Depth 6) + "`n"), $Utf8NoBom)
  Say "=== SUMMARY ==="
  Write-Host (Redact-Text ($meta | ConvertTo-Json -Depth 6))
  $parts = @()
  foreach ($k in $Summary.Keys) {
    $entry = $Summary[$k]
    $st = if ($entry.ok) { "ok" } else { "fail" }
    $parts += "${k}:${st}(scope=$($entry.scope),receipt=$($entry.receipt))"
  }
  $line = "RELEASE_VERIFY_SUMMARY status=${OverallStatus} prod_version=${prodVersion} prod_commit=${prodCommit} staging_version=${stagVersion} staging_commit=${stagCommit} upgraded_from_dot4=not_run | $($parts -join ' | ') | crash_local_queue=${crashLocalQueueStatus} | backend_receipt=${backendReceiptStatus}"
  Write-Host (Redact-Text $line)
}

try {
  $normProdSha = $ExpectProdSha256.Trim().ToLowerInvariant()
  $normStagSha = $ExpectStagingSha256.Trim().ToLowerInvariant()
  $normStagCommit = $ExpectStagingCommit.Trim().ToLowerInvariant()
  if ($normProdSha -notmatch '^[0-9a-f]{64}$') { throw "ExpectProdSha256 must be 64 hex chars" }
  if ($normStagSha -notmatch '^[0-9a-f]{64}$') { throw "ExpectStagingSha256 must be 64 hex chars" }
  if ($normStagCommit -and $normStagCommit -notmatch '^[0-9a-f]{40}$') { throw "ExpectStagingCommit must be 40 lowercase hex chars" }

  # === 1. Verify exact package hashes & unpack ===
  $prodNupkg = @(Get-ChildItem -LiteralPath $ProdArtifactDir -Recurse -File -Filter "*prod-full.nupkg") | Select-Object -First 1
  if (-not $prodNupkg) { throw "Prod full nupkg not found under $ProdArtifactDir" }
  $prodSha = (Get-FileHash -LiteralPath $prodNupkg.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($prodSha -ne $normProdSha) {
    Check "prod_identity" $false "artifact_sha256" "sha256_verified" "file=$($prodNupkg.Name) bytes=$($prodNupkg.Length) sha256=${prodSha} expect_match=false version=unpacked_skipped commit=unpacked_skipped channel=unpacked_skipped"
    throw "Prod artifact SHA-256 mismatch (got ${prodSha}, expected ${normProdSha}); refusing to unpack or execute"
  }

  $prodUnpack = Join-Path $env:RUNNER_TEMP "unpacked-prod-rv"
  if (Test-Path -LiteralPath $prodUnpack) { Remove-Item -Recurse -Force -LiteralPath $prodUnpack }
  [System.IO.Compression.ZipFile]::ExtractToDirectory($prodNupkg.FullName, $prodUnpack)
  $prodFiles = @(Get-ChildItem -LiteralPath $prodUnpack -Recurse -File)
  Say ("prod unpacked top exe/json: " + ((@($prodFiles | Where-Object { $_.Extension -in @('.exe', '.json') } | ForEach-Object { $_.FullName.Substring($prodUnpack.Length + 1) })) -join ", "))
  $prodExeItem = @($prodFiles | Where-Object { $_.Name -imatch '^(Comma|comma_desktop)\.exe$' }) | Select-Object -First 1
  if (-not $prodExeItem) { throw "Prod Comma exe missing under $prodUnpack" }
  $prodExe = $prodExeItem.FullName
  $prodSynchItem = @($prodFiles | Where-Object { $_.Name -ieq 'synch.exe' }) | Select-Object -First 1
  if (-not $prodSynchItem) { throw "Prod synch.exe missing under $prodUnpack" }
  $prodSynch = $prodSynchItem.FullName
  $prodBuildItem = @($prodFiles | Where-Object { $_.Name -ieq 'build.json' }) | Select-Object -First 1
  $prodChannel = "unknown"
  if ($prodBuildItem) {
    $prodBuildJson = [System.IO.File]::ReadAllText($prodBuildItem.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $prodVersion = Get-JsonString $prodBuildJson "version"
    $prodCommit = Get-JsonString $prodBuildJson "buildSha"
    $prodChannel = Get-JsonString $prodBuildJson "channel"
    $prodPhKey = Get-JsonString $prodBuildJson "posthogKey"
    if ($prodPhKey) { $script:SecretLiterals.Add($prodPhKey) }
  }
  $prodIdOk = ($prodSha -eq $normProdSha) -and ($prodChannel -ceq "prod")
  Check "prod_identity" $prodIdOk "artifact_sha256" "sha256_verified" "file=$($prodNupkg.Name) bytes=$($prodNupkg.Length) sha256=${prodSha} expect_match=true version=${prodVersion} commit=${prodCommit} channel=${prodChannel}"
  if (-not $prodIdOk) {
    throw "Prod artifact identity check failed (channel=${prodChannel}); refusing to execute"
  }

  $stagNupkg = @(Get-ChildItem -LiteralPath $StagingArtifactDir -Recurse -File -Filter "*staging-full.nupkg") | Select-Object -First 1
  if (-not $stagNupkg) { throw "Staging full nupkg not found under $StagingArtifactDir" }
  $stagSha = (Get-FileHash -LiteralPath $stagNupkg.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($stagSha -ne $normStagSha) {
    Check "staging_identity" $false "artifact_sha256" "sha256_verified" "file=$($stagNupkg.Name) bytes=$($stagNupkg.Length) sha256=${stagSha} expect_match=false version=unpacked_skipped commit=unpacked_skipped channel=unpacked_skipped"
    throw "Staging artifact SHA-256 mismatch (got ${stagSha}, expected ${normStagSha}); refusing to unpack or execute"
  }

  $stagUnpack = Join-Path $env:RUNNER_TEMP "unpacked-staging-rv"
  if (Test-Path -LiteralPath $stagUnpack) { Remove-Item -Recurse -Force -LiteralPath $stagUnpack }
  [System.IO.Compression.ZipFile]::ExtractToDirectory($stagNupkg.FullName, $stagUnpack)
  $stagFiles = @(Get-ChildItem -LiteralPath $stagUnpack -Recurse -File)
  Say ("staging unpacked top exe/json: " + ((@($stagFiles | Where-Object { $_.Extension -in @('.exe', '.json') } | ForEach-Object { $_.FullName.Substring($stagUnpack.Length + 1) })) -join ", "))
  $stagExeItem = @($stagFiles | Where-Object { $_.Name -imatch '^(Comma|comma-staging|comma_desktop)\.exe$' }) | Select-Object -First 1
  if (-not $stagExeItem) { throw "Staging Comma exe missing under $stagUnpack" }
  $stagExe = $stagExeItem.FullName
  $stagBuildItem = @($stagFiles | Where-Object { $_.Name -ieq 'build.json' }) | Select-Object -First 1
  if (-not $stagBuildItem) { throw "Staging build.json missing under $stagUnpack" }
  $stagBuildJson = [System.IO.File]::ReadAllText($stagBuildItem.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
  $stagVersion = Get-JsonString $stagBuildJson "version"
  $stagCommit = Get-JsonString $stagBuildJson "buildSha"
  $stagChannel = Get-JsonString $stagBuildJson "channel"
  $stagPosthogKey = Get-JsonString $stagBuildJson "posthogKey"
  $stagPosthogHost = Get-JsonString $stagBuildJson "posthogHost"
  if ($stagPosthogKey) { $script:SecretLiterals.Add($stagPosthogKey) }
  $stagPosthogKeyPresent = (-not [string]::IsNullOrWhiteSpace($stagPosthogKey))
  $stagCommitOk = ($stagCommit -cmatch '^[0-9a-f]{40}$') -and ((-not $normStagCommit) -or ($stagCommit -ceq $normStagCommit))
  $stagIdOk = ($stagSha -eq $normStagSha) -and ($stagChannel -ceq "staging") -and (-not [string]::IsNullOrWhiteSpace($stagVersion)) -and $stagCommitOk -and $stagPosthogKeyPresent -and ($stagPosthogHost -like "https://*")
  Check "staging_identity" $stagIdOk "artifact_sha256" "sha256_verified" "file=$($stagNupkg.Name) bytes=$($stagNupkg.Length) sha256=${stagSha} expect_match=true version=${stagVersion} commit=${stagCommit} channel=${stagChannel} posthogHost=${stagPosthogHost} posthogKeyPresent=${stagPosthogKeyPresent}"
  if (-not $stagIdOk) {
    throw "Staging artifact identity check failed (channel=${stagChannel}, version=${stagVersion}, commit_ok=${stagCommitOk}, posthogKeyPresent=${stagPosthogKeyPresent}, posthogHost=${stagPosthogHost}); refusing to execute"
  }

  # === 2. Bundled --smoke-test on Prod binary (browser_import + voice_ws) ===
  Say "Starting bundled --smoke-test on Prod binary (${prodVersion})..."
  $stubSmoke = Start-Stub (Join-Path $OutDir "stub-smoke.out") (Join-Path $OutDir "stub-smoke.err")
  $sp = $null
  try {
    $env:COMMA_REAL_SYNCH_BIN = $prodSynch
    $smokeOut = Join-Path $OutDir "smoke.json"
    $smokeErr = Join-Path $OutDir "smoke.err"
    $sp = Start-Process -FilePath $prodExe -ArgumentList @("--smoke-test", "http://127.0.0.1:$($stubSmoke.Port)") `
      -RedirectStandardOutput $smokeOut -RedirectStandardError $smokeErr -PassThru -NoNewWindow
    $exited = $sp.WaitForExit(180000)
    if (-not $exited) { Stop-ProcForce $sp } else { $sp.WaitForExit() }
    $smokeText = Read-Shared $smokeOut
    $smokeCode = if ($exited) { $sp.ExitCode } else { -999 }
    Say "smoke exit=$smokeCode"
    Write-Host (Redact-Text $smokeText)
    Check "prod_smoke_exit" ($smokeCode -eq 0) "bundled_smoke" "process_exit_code" "exit=${smokeCode}"
    Check "prod_browser_import" ($smokeCode -eq 0 -and $smokeText.Contains("browser_import_windows_dpapi_gcm_live_wal")) "bundled_smoke" "smoke_json_mark" "found=$($smokeText.Contains('browser_import_windows_dpapi_gcm_live_wal')) note=synthetic_live_wal_not_upgraded_profile"
    Check "prod_voice_ws" ($smokeCode -eq 0 -and $smokeText.Contains("voice_call_loopback_e2e")) "bundled_smoke" "smoke_json_mark" "found=$($smokeText.Contains('voice_call_loopback_e2e')) note=loopback_ws_not_live_backend"
  } finally {
    Stop-ProcForce $sp
    Stop-ProcForce $stubSmoke.Proc
    Remove-Item Env:COMMA_REAL_SYNCH_BIN -ErrorAction SilentlyContinue
  }

  # === 3. Fresh-dir stub new_key_second_restart on Prod binary ===
  Say "Starting fresh-dir stub new_key_second_restart on Prod binary (${prodVersion})..."
  $stubMainOut = Join-Path $OutDir "stub-main.out"
  $stubMainErr = Join-Path $OutDir "stub-main.err"
  $stubMain = Start-Stub $stubMainOut $stubMainErr
  $apiUrl = "http://127.0.0.1:$($stubMain.Port)"
  $p1 = $null
  $p2 = $null
  try {
    $dataNewKey = Join-Path $env:RUNNER_TEMP "data-prod-newkey-rv"
    if (Test-Path -LiteralPath $dataNewKey) { Remove-Item -Recurse -Force -LiteralPath $dataNewKey }
    New-Item -ItemType Directory -Force -Path $dataNewKey | Out-Null

    $prodHostLogDirs = @(
      (Join-Path $dataNewKey "host\logs"),
      (Join-Path $env:LOCALAPPDATA "Comma\surf.comma.desktop\prod\host\logs"),
      (Join-Path $env:LOCALAPPDATA "surf.comma.desktop\logs")
    )

    # Launch 1: sign in via UIA to write a brand-new DPAPI vault + cache.sqlite
    $r1LogMark = Get-HostLogMark $prodHostLogDirs
    $r1Out = Join-Path $OutDir "run1.out"
    $r1Err = Join-Path $OutDir "run1.err"
    $p1 = Start-Process -FilePath $prodExe -ArgumentList @("--data-dir", $dataNewKey, "--api-base", $apiUrl) `
      -RedirectStandardOutput $r1Out -RedirectStandardError $r1Err -PassThru
    $h1 = Wait-Window $p1.Id 60
    if ($h1 -eq [IntPtr]::Zero) {
      $CloseBehaviors["prod_launch1"] = Stop-Clean $p1 $h1 "prod_launch1"
      throw "Launch 1 main window did not appear within 60s"
    }
    $null = [RvWin]::ShowWindow($h1, 9)
    $null = [RvWin]::Front($h1)
    Start-Sleep -Seconds 3

    $TS = [System.Windows.Automation.TreeScope]
    $Cond = [System.Windows.Automation.PropertyCondition]
    $A = [System.Windows.Automation.AutomationElement]
    function Nudge($hwnd) {
      $rc = New-Object RvWin+RECT
      $null = [RvWin]::GetWindowRect($hwnd, [ref]$rc)
      $null = [RvWin]::SetCursorPos([int]($rc.L + ($rc.R - $rc.L) * 0.2), [int]($rc.T + ($rc.B - $rc.T) * 0.85))
      $null = [RvWin]::InvalidateRect($hwnd, [IntPtr]::Zero, $false)
    }
    function Main-El($hwnd) { try { $A::FromHandle($hwnd) } catch { $null } }
    function All-Named($hwnd) {
      $r = Main-El $hwnd; if (-not $r) { return @() }
      try { @($r.FindAll($TS::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name } | Select-Object -First 40) } catch { @() }
    }
    function Edits($hwnd) {
      $r = Main-El $hwnd; if (-not $r) { return @() }
      try { @($r.FindAll($TS::Descendants, (New-Object $Cond($A::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)))) } catch { @() }
    }
    function Buttons($hwnd) {
      $r = Main-El $hwnd; if (-not $r) { return @() }
      try { @($r.FindAll($TS::Descendants, (New-Object $Cond($A::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))) } catch { @() }
    }
    function Wait-Edit($hwnd, [int]$ms) {
      $sw = [System.Diagnostics.Stopwatch]::StartNew()
      do {
        Nudge $hwnd
        $e = @(Edits $hwnd)
        if ($e.Count -gt 0) { return $e[0] }
        Start-Sleep -Milliseconds 300
      } while ($sw.ElapsedMilliseconds -lt $ms)
      return $null
    }
    function Click-El($e) {
      $b = $e.Current.BoundingRectangle
      if ($b.Width -gt 0 -and $b.Height -gt 0) {
        [RvWin]::Click([int]($b.X + $b.Width / 2), [int]($b.Y + $b.Height / 2))
        return $true
      }
      return $false
    }
    function Type-And-Enter($hwnd, $e, [string]$text) {
      $null = [RvWin]::Front($hwnd)
      Start-Sleep -Milliseconds 150
      if ($e) {
        try { $e.SetFocus() } catch { }
        $null = Click-El $e
        Start-Sleep -Milliseconds 250
      }
      [System.Windows.Forms.SendKeys]::SendWait($text)
      Start-Sleep -Milliseconds 350
      [RvWin]::keybd_event(0x0D, 0, 0, [UIntPtr]::Zero)
      Start-Sleep -Milliseconds 40
      [RvWin]::keybd_event(0x0D, 0, 2, [UIntPtr]::Zero)
    }

    $em = Wait-Edit $h1 10000
    $dump1 = @(All-Named $h1 | ForEach-Object { "$($_.Current.ControlType.ProgrammaticName):'$($_.Current.Name)'" })
    Say ("UIA step1 elements (" + $dump1.Count + "): " + ($dump1 -join " | "))
    if ($em) {
      Say "UIA email input found ($($em.Current.Name) rect=$($em.Current.BoundingRectangle)); typing lin@example.com..."
      Type-And-Enter $h1 $em "lin@example.com"
      Start-Sleep -Milliseconds 1200
      if ((Read-Shared $stubMainErr) -notmatch '/v1/comma/auth/email') {
        $btns = @(Buttons $h1 | Where-Object { $_.Current.Name -match 'Continue' -and $_.Current.Name -notmatch 'Google' })
        if ($btns.Count -gt 0) {
          Say "Clicking submit button '$($btns[0].Current.Name)'..."
          $ip = $null
          if ($btns[0].TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$ip)) { try { $ip.Invoke() } catch { } }
          $null = Click-El $btns[0]
        }
      }
      $swCode = [System.Diagnostics.Stopwatch]::StartNew()
      while ($swCode.Elapsed.TotalSeconds -lt 15) {
        if ((Read-Shared $stubMainErr) -match '/v1/comma/auth/email') { break }
        Start-Sleep -Milliseconds 300
      }
      Say ("After email submit stub_err_len=" + (Read-Shared $stubMainErr).Length)
      Start-Sleep -Seconds 2
      $cf = Wait-Edit $h1 8000
      $dump2 = @(All-Named $h1 | ForEach-Object { "$($_.Current.ControlType.ProgrammaticName):'$($_.Current.Name)'" })
      Say ("UIA step2 elements (" + $dump2.Count + "): " + ($dump2 -join " | "))
      Type-And-Enter $h1 $cf "424242"
    } else {
      Say "UIA email input not found; using window-center click + SendKeys fallback..."
      $rc = New-Object RvWin+RECT
      $null = [RvWin]::GetWindowRect($h1, [ref]$rc)
      $cx = [int](($rc.L + $rc.R) / 2)
      $hh = $rc.B - $rc.T
      $null = [RvWin]::Front($h1)
      Start-Sleep -Milliseconds 300
      [RvWin]::Click($cx, [int]($rc.T + $hh * 0.58))
      Start-Sleep -Milliseconds 400
      [System.Windows.Forms.SendKeys]::SendWait("lin@example.com")
      Start-Sleep -Milliseconds 400
      [RvWin]::keybd_event(0x0D, 0, 0, [UIntPtr]::Zero)
      Start-Sleep -Milliseconds 40
      [RvWin]::keybd_event(0x0D, 0, 2, [UIntPtr]::Zero)
      Start-Sleep -Seconds 3
      [System.Windows.Forms.SendKeys]::SendWait("424242")
      Start-Sleep -Milliseconds 400
      [RvWin]::keybd_event(0x0D, 0, 0, [UIntPtr]::Zero)
      Start-Sleep -Milliseconds 40
      [RvWin]::keybd_event(0x0D, 0, 2, [UIntPtr]::Zero)
    }

    $vaultPath = Join-Path $dataNewKey "comma.bearer-vault.secret"
    $sw1 = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw1.Elapsed.TotalSeconds -lt 45) {
      $stub1 = Read-Shared $stubMainErr
      $db1 = @(Get-ChildItem -LiteralPath $dataNewKey -Recurse -File -Filter "cache.sqlite" -ErrorAction SilentlyContinue) | Select-Object -First 1
      if ((Test-Path -LiteralPath $vaultPath) -and $db1 -and ($stub1 -match "/v1/comma/me/bootstrap")) { break }
      Start-Sleep -Milliseconds 500
    }
    Start-Sleep -Seconds 3
    $cb1 = Stop-Clean $p1 $h1 "prod_launch1"
    $CloseBehaviors["prod_launch1"] = $cb1
    $p1Exited = $p1.HasExited
    $db1 = @(Get-ChildItem -LiteralPath $dataNewKey -Recurse -File -Filter "cache.sqlite" -ErrorAction SilentlyContinue) | Select-Object -First 1
    $r1DbExists = ($null -ne $db1)
    $r1Sqlite = Read-SqliteTablesCheck $db1 @("kv")
    $r1DbOk = $r1DbExists -and $r1Sqlite.ok

    $vault1Ok = $false
    $vault1Detail = "missing"
    if (Test-Path -LiteralPath $vaultPath) {
      $plain1 = [System.Text.Encoding]::UTF8.GetString([System.Security.Cryptography.ProtectedData]::Unprotect([System.IO.File]::ReadAllBytes($vaultPath), [System.Text.Encoding]::ASCII.GetBytes("surf.comma.desktop.secret.v1"), [System.Security.Cryptography.DataProtectionScope]::CurrentUser))
      $vault1Ok = $plain1.Contains("lin@example.com") -and $plain1.Contains("bearer-smoke-5d1c")
      $vault1Detail = "decrypted len=$($plain1.Length) has_email=$($plain1.Contains('lin@example.com')) has_bearer=$($plain1.Contains('bearer-smoke-5d1c'))"
    }
    $r1HostLogs = Read-NewHostLogs $prodHostLogDirs $r1LogMark
    $r1Log = (Read-Shared $r1Out) + "`n" + (Read-Shared $r1Err) + "`n" + $r1HostLogs
    $r1Cache = Test-CacheLogHealthy $r1Log
    Check "prod_launch1_new_key_write" ($vault1Ok -and $r1Cache.ok -and $r1DbOk -and $p1Exited) "fresh_dir_stub" "dpapi_vault_and_cache_log" "vault=(${vault1Detail}) db_exists=${r1DbExists} sqlite=($($r1Sqlite.info)) p1_exited=${p1Exited} cache_on_device=$($r1Cache.on_device) bad_cache=$($r1Cache.bad_cache) close_behavior=${cb1} note=not_upgraded_from_dot4"

    # Launch 2 (2nd restart): MUST reuse DPAPI vault & cache.sqlite with ZERO sign-in interaction
    $stubBefore2 = @((Read-Shared $stubMainErr) -split "`r?`n")
    $offset2 = $stubBefore2.Count
    if ($offset2 -gt 0 -and $stubBefore2[$offset2 - 1] -eq "") { $offset2 -= 1 }
    $r2LogMark = Get-HostLogMark $prodHostLogDirs
    $r2Out = Join-Path $OutDir "run2.out"
    $r2Err = Join-Path $OutDir "run2.err"
    $p2 = Start-Process -FilePath $prodExe -ArgumentList @("--data-dir", $dataNewKey, "--api-base", $apiUrl) `
      -RedirectStandardOutput $r2Out -RedirectStandardError $r2Err -PassThru
    $h2 = Wait-Window $p2.Id 60
    $r2HwndOk = ($h2 -ne [IntPtr]::Zero)
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw2.Elapsed.TotalSeconds -lt 40) {
      $allLines = @((Read-Shared $stubMainErr) -split "`r?`n")
      $newLines = if ($allLines.Count -gt $offset2) { @($allLines[$offset2..($allLines.Count - 1)]) } else { @() }
      if ((Test-SecondRestartAuth ($newLines -join "`n")).auth_ok) { break }
      Start-Sleep -Milliseconds 500
    }
    Start-Sleep -Seconds 3
    $cb2 = Stop-Clean $p2 $h2 "prod_launch2"
    $CloseBehaviors["prod_launch2"] = $cb2

    $allLines2 = @((Read-Shared $stubMainErr) -split "`r?`n")
    $newLines2 = if ($allLines2.Count -gt $offset2) { @($allLines2[$offset2..($allLines2.Count - 1)]) } else { @() }
    $newText2 = $newLines2 -join "`n"
    $auth2 = Test-SecondRestartAuth $newText2
    $r2HostLogs = Read-NewHostLogs $prodHostLogDirs $r2LogMark
    $r2Log = (Read-Shared $r2Out) + "`n" + (Read-Shared $r2Err) + "`n" + $r2HostLogs
    $r2Cache = Test-CacheLogHealthy $r2Log
    $dbFile = @(Get-ChildItem -LiteralPath $dataNewKey -Recurse -File -Filter "cache.sqlite" -ErrorAction SilentlyContinue) | Select-Object -First 1
    $r2DbExists = ($null -ne $dbFile)
    $r2Sqlite = Read-SqliteTablesCheck $dbFile @("kv")
    $r2DbOk = $r2DbExists -and $r2Sqlite.ok
    $r2Ok = Test-SecondRestartGate $r1DbOk $p1Exited $r2HwndOk $auth2.ok $r2Cache.ok $r2DbOk
    Check "prod_new_key_second_restart" $r2Ok "fresh_dir_stub" "stub_auth_ok_and_sqlite_kv" "r1_db_ok=${r1DbOk} r1_sqlite=($($r1Sqlite.info)) p1_exited=${p1Exited} h2_ok=${r2HwndOk} auth_ok=$($auth2.auth_ok) auth_401=$($auth2.auth_401) no_relogin=$($auth2.no_relogin) cache_on_device=$($r2Cache.on_device) bad_cache=$($r2Cache.bad_cache) sqlite=($($r2Sqlite.info)) close_behavior=${cb2} note=not_upgraded_from_dot4"
  } finally {
    Stop-ProcForce $p1
    Stop-ProcForce $p2
    Stop-ProcForce $stubMain.Proc
  }

  # === 4. Gate #4: Real native crash trigger & local queue verification on unmodified Staging package ===
  Say "Starting Gate #4 (real native crash trigger via CreateRemoteThread -> native/crash_diag.c) on unmodified Staging binary (${stagVersion})..."
  $dataCrash = Join-Path $env:RUNNER_TEMP "data-staging-crash-rv"
  if (Test-Path -LiteralPath $dataCrash) { Remove-Item -Recurse -Force -LiteralPath $dataCrash }
  New-Item -ItemType Directory -Force -Path $dataCrash | Out-Null
  $crashDir = Join-Path $dataCrash "crashes"
  if ($crashDir.Length -ge 212) {
    throw "crashDir path length $($crashDir.Length) exceeds crash_diag.c MAX_PATH-48 bound (212): $crashDir"
  }
  if (Test-Path -LiteralPath $crashDir) {
    throw "expected crashes directory to not exist before Launch 1: $crashDir"
  }

  $stagHostLogDirs = @(
    (Join-Path $dataCrash "host\logs"),
    (Join-Path $env:LOCALAPPDATA "Comma\surf.comma.desktop.staging\staging\host\logs"),
    (Join-Path $env:LOCALAPPDATA "surf.comma.desktop.staging\logs")
  )

  # Never override COMMA_API_BASE or pass --api-base so Staging runs with its real channel and PostHog project.
  $hadApiBase = Test-Path Env:COMMA_API_BASE
  $origApiBase = if ($hadApiBase) { $env:COMMA_API_BASE } else { $null }
  Remove-Item Env:COMMA_API_BASE -ErrorAction SilentlyContinue
  $pc1 = $null
  $pc2 = $null
  try {
    # Launch 1: start unmodified Staging binary, wait for window + native crashes dir, then trigger null-address thread AV
    $triggerStartUtc = [DateTimeOffset]::UtcNow.ToString("o")
    $ctOut = Join-Path $OutDir "crash-trigger.out"
    $ctErr = Join-Path $OutDir "crash-trigger.err"
    $pc1 = Start-Process -FilePath $stagExe -ArgumentList @("--data-dir", $dataCrash) `
      -RedirectStandardOutput $ctOut -RedirectStandardError $ctErr -PassThru
    $realPid = [int]$pc1.Id
    $hc1 = Wait-Window $realPid 60
    $swDir = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $crashDir -PathType Container) -and $swDir.Elapsed.TotalSeconds -lt 30) {
      if ($pc1.HasExited) { break }
      Start-Sleep -Milliseconds 250
    }
    $crashDirCreated = Test-Path -LiteralPath $crashDir -PathType Container
    if ($hc1 -eq [IntPtr]::Zero -or -not $crashDirCreated) {
      $CloseBehaviors["staging_crash_launch1"] = Stop-Clean $pc1 $hc1 "staging_crash_launch1"
      Check "staging_crash_native_dump" $false "unmodified_process_remote_thread_av" "local_txt_and_dmp_on_disk" "launch1_not_ready pid=${realPid} hwnd_found=$($hc1 -ne [IntPtr]::Zero) crash_dir_created=${crashDirCreated} exited=$($pc1.HasExited)"
      $crashLocalQueueStatus = "skipped(launch1_not_ready)"
      $backendReceiptStatus = "requires_posthog_query(version=${stagVersion},commit=${stagCommit},channel=${stagChannel},utc_window=not_relaunch)"
    } else {
      # Allow window:open and route breadcrumbs to land before injecting the crash thread.
      Start-Sleep -Seconds 5
      if ($pc1.HasExited) {
        $pc1.WaitForExit()
        $earlyHex = Format-ExitCodeHex $pc1.ExitCode
        throw "Staging process pid=${realPid} exited unexpectedly before crash injection (exit_code=${earlyHex})"
      }
      $injectUtc = [DateTimeOffset]::UtcNow.ToString("o")
      Say "Injecting null-address CreateRemoteThread into unmodified Staging pid=${realPid} at ${injectUtc}..."
      $remoteTid = [RvCrash]::TriggerNullThread($realPid)
      Say "CreateRemoteThread started remote_tid=${remoteTid} in pid=${realPid}; waiting for crash exit..."
      $crashExited = $pc1.WaitForExit(60000)
      $crashExitUtc = [DateTimeOffset]::UtcNow.ToString("o")
      if (-not $crashExited) {
        $CloseBehaviors["staging_crash_launch1"] = Stop-Clean $pc1 $hc1 "staging_crash_launch1"
        throw "Staging pid=${realPid} did not exit within 60s after CreateRemoteThread(remote_tid=${remoteTid})"
      }
      $pc1.WaitForExit()
      $crashExitHex = Format-ExitCodeHex $pc1.ExitCode
      $CloseBehaviors["staging_crash_launch1"] = "crashed_exit:$crashExitHex"
      Say "Staging pid=${realPid} exited at ${crashExitUtc} with exit_code=${crashExitHex} (remote_tid=${remoteTid})"

      # Wait briefly for filesystem visibility of crash-*-<realPid>.txt and .dmp
      $txtPattern = "^crash-(\d+)-${realPid}\.txt$"
      $txtMatches = @()
      $swFiles = [System.Diagnostics.Stopwatch]::StartNew()
      while ($swFiles.Elapsed.TotalSeconds -lt 5) {
        $txtMatches = @(Get-ChildItem -LiteralPath $crashDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $txtPattern })
        if ($txtMatches.Count -gt 0) {
          $candDmp = Join-Path $crashDir ([System.IO.Path]::GetFileNameWithoutExtension($txtMatches[0].Name) + ".dmp")
          if (Test-Path -LiteralPath $candDmp -PathType Leaf) { break }
        }
        Start-Sleep -Milliseconds 200
      }

      $allCrashEntries = @(Get-ChildItem -LiteralPath $crashDir -Force -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name):$(if ($_.PSIsContainer) { 'dir' } else { $_.Length })" }) -join ","
      $txtFile = if ($txtMatches.Count -eq 1) { $txtMatches[0] } else { $null }
      $dmpFile = $null
      $txtText = ""
      $txtBytes = 0L
      $dmpBytes = 0L
      $hasPid = $false
      $hasAv = $false
      $hasVer = $false
      $hasCommit = $false
      $hasChannel = $false
      $threadMatch = $false
      $txtSizeOk = $false
      $dmpOk = $false
      $txtName = "missing"
      $dmpName = "missing"
      if ($txtFile) {
        $txtName = $txtFile.Name
        $txtBytes = [long]$txtFile.Length
        $txtSizeOk = ($txtBytes -gt 0L -and $txtBytes -le 4095L)
        $txtText = [System.IO.File]::ReadAllText($txtFile.FullName, [System.Text.Encoding]::UTF8)
        $redactedTxt = Redact-Text $txtText
        [System.IO.File]::WriteAllText((Join-Path $OutDir "crash-native-report.txt"), $redactedTxt, $Utf8NoBom)
        Say "=== NATIVE CRASH REPORT ($txtName, $txtBytes bytes) ==="
        Write-Host $redactedTxt
        $hasPid = ($txtText -match "(?m)^pid=${realPid}\r?$")
        $hasAv = ($txtText -match '(?m)^exception=0xc0000005\r?$')
        $hasVer = ($txtText -match "(?m)^version=$([regex]::Escape($stagVersion))\r?$")
        $hasCommit = ($txtText -match "(?m)^commit=$([regex]::Escape($stagCommit))\r?$")
        $hasChannel = ($txtText -match "(?m)^channel=$([regex]::Escape($stagChannel))\r?$")
        $threadMatch = ($txtText -match "(?m)^thread=${remoteTid}\r?$")
        $dmpPath = Join-Path $crashDir ([System.IO.Path]::GetFileNameWithoutExtension($txtFile.Name) + ".dmp")
        if (Test-Path -LiteralPath $dmpPath -PathType Leaf) {
          $dmpFile = Get-Item -LiteralPath $dmpPath
          $dmpName = $dmpFile.Name
          $dmpBytes = [long]$dmpFile.Length
          $dmpOk = ($dmpBytes -gt 0L)
        }
        Say "Native minidump: name=${dmpName} bytes=${dmpBytes} exists=$($null -ne $dmpFile)"
      }

      $nativeCrashOk = ($txtMatches.Count -eq 1) -and $txtSizeOk -and $hasPid -and $threadMatch -and $hasAv -and $hasVer -and $hasCommit -and $hasChannel -and $dmpOk
      Check "staging_crash_native_dump" $nativeCrashOk "unmodified_process_remote_thread_av" "local_txt_and_dmp_on_disk" "pid=${realPid} remote_tid=${remoteTid} thread_match=${threadMatch} exit_code=${crashExitHex} trigger_utc=${triggerStartUtc} inject_utc=${injectUtc} crash_exit_utc=${crashExitUtc} txt_count=$($txtMatches.Count) txt=${txtName} txt_bytes=${txtBytes} dmp=${dmpName} dmp_bytes=${dmpBytes} has_pid=${hasPid} has_0xc0000005=${hasAv} has_version=${hasVer} has_commit=${hasCommit} has_channel=${hasChannel} entries=[${allCrashEntries}]"

      if (-not $nativeCrashOk) {
        $crashLocalQueueStatus = "skipped(native_dump_failed)"
        $backendReceiptStatus = "requires_posthog_query(version=${stagVersion},commit=${stagCommit},channel=${stagChannel},utc_window=not_relaunch)"
      } else {
        # Ensure wall clock second is >= crash epoch before Launch 2 scans crashes/
        Start-Sleep -Seconds 2

        # Launch 2: relaunch unmodified Staging binary on SAME --data-dir to observe diagnostics.pion consuming the real crash report
        $cLogMark = Get-HostLogMark $stagHostLogDirs
        $relaunchUtc = [DateTimeOffset]::UtcNow.ToString("o")
        $cuOut = Join-Path $OutDir "crash-upload.out"
        $cuErr = Join-Path $OutDir "crash-upload.err"
        $pendingMarker = "$($txtFile.FullName).pending"
        $sentMarker = "$($txtFile.FullName).sent"
        $pendingUtc = "not_observed"
        $sentUtc = "missing"
        $pendingSeen = $false
        $sentSeen = $false
        Say "Relaunching unmodified Staging binary (${stagVersion}) on same --data-dir at ${relaunchUtc} to observe diagnostics.pion..."
        $swConsume = [System.Diagnostics.Stopwatch]::StartNew()
        $pc2 = Start-Process -FilePath $stagExe -ArgumentList @("--data-dir", $dataCrash) `
          -RedirectStandardOutput $cuOut -RedirectStandardError $cuErr -PassThru
        $hc2 = [IntPtr]::Zero
        while ($swConsume.Elapsed.TotalSeconds -lt 120) {
          if ($hc2 -eq [IntPtr]::Zero) {
            $candH2 = @([RvWin]::All() | Where-Object { [RvWin]::Pid($_) -eq [uint32]$pc2.Id -and [RvWin]::IsWindowVisible($_) -and [RvWin]::Title($_) -match "Comma" }) | Select-Object -First 1
            if ($candH2) { $hc2 = $candH2 }
          }
          if (-not $pendingSeen -and (Test-Path -LiteralPath $pendingMarker -PathType Container)) {
            $pendingSeen = $true
            $pendingUtc = [DateTimeOffset]::UtcNow.ToString("o")
            Say ".pending marker observed at ${pendingUtc} (+$([math]::Round($swConsume.Elapsed.TotalSeconds, 2))s)"
          }
          if (Test-Path -LiteralPath $sentMarker -PathType Container) {
            $sentSeen = $true
            $sentUtc = [DateTimeOffset]::UtcNow.ToString("o")
            Say ".sent marker observed at ${sentUtc} (+$([math]::Round($swConsume.Elapsed.TotalSeconds, 2))s)"
            break
          }
          Start-Sleep -Milliseconds 100
        }
        $sentElapsedS = [math]::Round($swConsume.Elapsed.TotalSeconds, 2)
        $flushWaitS = 20
        if ($sentSeen) {
          Say "Waiting ${flushWaitS}s for background async PostHog HTTPS request to flush..."
          Start-Sleep -Seconds $flushWaitS
        }
        $flushDoneUtc = [DateTimeOffset]::UtcNow.ToString("o")
        $cbCrash2 = Stop-Clean $pc2 $hc2 "staging_crash_launch2"
        $CloseBehaviors["staging_crash_launch2"] = $cbCrash2

        $cHostLogs = Read-NewHostLogs $stagHostLogDirs $cLogMark
        $cLog = (Read-Shared $cuOut) + "`n" + (Read-Shared $cuErr) + "`n" + $cHostLogs
        $analyticsLines = (@($cLog -split "`r?`n" | Where-Object { $_ -match 'analytics|crash|posthog|cache' } | Select-Object -First 80) -join " || ")
        $analyticsLines = Redact-Text $analyticsLines
        if ($analyticsLines.Length -gt 2000) { $analyticsLines = $analyticsLines.Substring(0, 2000) + "...(truncated)" }
        $cEntriesAfter = @(Get-ChildItem -LiteralPath $crashDir -Force -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name):$(if ($_.PSIsContainer) { 'dir' } else { $_.Length })" }) -join ","

        $utcWindow = "${relaunchUtc}..${flushDoneUtc}"
        # A build that settles a report on the server's 2xx says so in its log as it renames .pending to .sent. An older one
        # (.651 and before) renames as the report enters its memory queue and never logs this line. Read from Launch 2's own
        # stdout alone (Invar's Windows host writes each log line there and flushes it): the host log folders above include
        # ones that any run of the app shares.
        $receiptLogged = (Read-Shared $cuOut) -match '(?m)diagnostics: crash_upload_http_2xx\s*$'
        if ($sentSeen -and $receiptLogged) { $backendReceipt = "http_2xx" }
        if ($sentSeen) {
          $crashLocalQueueStatus = "passed(real_crash_txt+dmp,pid=${realPid},txt=${txtName},dmp_bytes=${dmpBytes},pending_utc=${pendingUtc},sent_utc=${sentUtc},flush_wait_s=${flushWaitS},sent_marker=true)"
        } else {
          $crashLocalQueueStatus = "failed(real_crash_txt+dmp,pid=${realPid},txt=${txtName},dmp_bytes=${dmpBytes},pending_utc=${pendingUtc},sent_utc=missing,elapsed_s=${sentElapsedS},sent_marker=false)"
        }
        $backendReceiptStatus = "${backendReceipt}(version=${stagVersion},commit=${stagCommit},channel=${stagChannel},utc_window=${utcWindow})"
        $receiptNote = if ($backendReceipt -eq "http_2xx") {
          "note=the app logged diagnostics: crash_upload_http_2xx and renamed .pending to .sent: the PostHog capture endpoint answered comma_crash_summary with HTTP 2xx; it does NOT confirm the event is queryable in PostHog"
        } else {
          "note=local .sent marker without the http_2xx log line confirms at most that diagnostics.pion handed comma_crash_summary to the analytics queue; it does NOT confirm PostHog backend receipt"
        }

        $evidenceText = @(
          "crash_local_queue=$crashLocalQueueStatus",
          "receipt=$backendReceipt",
          "backend_receipt=$backendReceiptStatus",
          $receiptNote,
          "relaunch_utc=$relaunchUtc",
          "pending_utc=$pendingUtc",
          "sent_utc=$sentUtc",
          "flush_done_utc=$flushDoneUtc",
          "close_behavior=$cbCrash2",
          "crashes_entries=$cEntriesAfter",
          "analytics_log_lines=$(Redact-Text $analyticsLines)"
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $OutDir "crash-upload-evidence.txt"), ($evidenceText + "`n"), $Utf8NoBom)

        Check "staging_crash_local_queue" $sentSeen "unmodified_process_fresh_dir_no_api_override" $backendReceipt "pid=${realPid} txt=${txtName} dmp_bytes=${dmpBytes} pending_seen=${pendingSeen} pending_utc=${pendingUtc} sent_marker=${sentSeen} sent_utc=${sentUtc} sent_elapsed_s=${sentElapsedS} flush_wait_s=${flushWaitS} utc_window=${utcWindow} close_behavior=${cbCrash2} crashes=[${cEntriesAfter}] log=[${analyticsLines}] backend_receipt=${backendReceiptStatus}"
      }
    }
  } finally {
    Stop-ProcForce $pc1
    Stop-ProcForce $pc2
    if ($hadApiBase) { $env:COMMA_API_BASE = $origApiBase } else { Remove-Item Env:COMMA_API_BASE -ErrorAction SilentlyContinue }
  }

  if ($Failed.Count -gt 0) {
    Write-SummaryAndLine "failed"
    $script:ExitCode = 1
    Write-Host ("Release verify failed: " + (Redact-Text ($Failed -join " ; ")))
  } else {
    Write-SummaryAndLine "passed"
    Say "RELEASE VERIFY LOCAL CHECKS PASSED (fresh/bundled/local-queue scopes; upgraded_from_dot4=not_run; backend_receipt=${backendReceipt})"
  }
} catch {
  $script:ExitCode = 1
  $errMsg = Redact-Text $_.Exception.Message
  Say "FATAL: ${errMsg}"
  $Failed.Add("fatal: ${errMsg}")
  try { Write-SummaryAndLine "failed" } catch { try { Say "Could not write summary: $($_.Exception.Message)" } catch { } }
} finally {
  # Defense-in-depth redaction & secret check across every file in $OutDir before artifact upload.
  try {
    $scanOk = $true
    $outFiles = @(Get-ChildItem -LiteralPath $OutDir -Recurse -File -ErrorAction Stop | Where-Object { $_.Name -cne "scan-ok" })
    foreach ($f in $outFiles) {
      $raw = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
      $red = Redact-Text $raw
      if ($red -cne $raw) {
        [System.IO.File]::WriteAllText($f.FullName, $red, $Utf8NoBom)
      }
      $check = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
      if ($check -match 'phc_[A-Za-z0-9_-]{20,}') { $scanOk = $false }
      foreach ($s in $script:SecretLiterals) {
        if (-not [string]::IsNullOrEmpty($s) -and $check.Contains($s)) { $scanOk = $false }
      }
    }
    if ($scanOk) {
      [System.IO.File]::WriteAllText((Join-Path $OutDir "scan-ok"), "ok`n", $Utf8NoBom)
    } else {
      $script:ExitCode = 1
      try { Say "ERROR: secret remained after redaction; scan-ok NOT written" } catch { }
    }
  } catch {
    $script:ExitCode = 1
    try { Say "ERROR: redaction scan failed: $($_.Exception.Message)" } catch { }
  }
}

exit $script:ExitCode
