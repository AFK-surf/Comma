# Everything that waits for a real Windows computer, tried on a person's own one in one go while they are away from it: at
# most 15 minutes, and nothing of theirs changed. What came of it is one receipt.json, with a summary in Chinese beside it.
#
#   pwsh -File lsun-batch-verify.ps1
#     -CandidatePackage <surf.comma.desktop-<v>-prod-full.nupkg> [-CandidateSha256 <64 hex>] [-CandidateVersion <v>] [-CandidateSha <commit>]
#     -MainZip <Comma-Staging-1103-x64-win.zip> -MainZipSha256 <64 hex> -MainSha <commit>
#     [-Python <python.exe>] [-Stub <stub_api.py>] [-Synch <synch.exe>] [-Tester <name>] [-Machine <name>] [-LimitMinutes 15]
#   ... -CheckKit      the inputs alone are read and checked: nothing is unpacked, started or changed
#
# Three parts, each told apart in the receipt; one that fails does not stop the others:
#   1. the candidate: its package applied by its own Update.exe to an install made for this run, then two cold starts, all
#      by hand-verify.ps1 as it is. Of the ten steps a person does on the candidate, each says what was seen here and what is
#      left to a person; `steps_auto` counts those with nothing left to a person, `steps_partial` those begun;
#   2. a build of main: its --smoke-test (with what it says of the local network's listening, where it says it);
#   3. the same build's --native-probe: files as Excel and an archiver write them on a Chinese Windows, and HTTP requests
#      given up. The words expected and the limits are this script's, never the program's own word.
#
# The person's own things. All this run writes is in one new folder, %TEMP%\comma-lsun-verify-<time>, removed at the end
# but for its `receipt`: the install, and by LOCALAPPDATA, APPDATA, USERPROFILE and TEMP every program's data. More is needed:
#   - Velopack's `.portable` beside Update.exe: no uninstall entry and no shortcut is written (apply_windows_impl.rs);
#   - INVAR_APP_ID, an id of this run's own: the host's window place, its notifications' name and its single instance are
#     that id's (Invar win_life.h, win_notify.cpp), so the person's Comma is neither found nor handed anything. Its keys in
#     the registry are removed at the end, by that id;
#   - Velopack's own log is in the person's known folder whatever the environment says: kept, and put back as it was.
# The person's data folders, registry entries and shortcuts are read (names, sizes, times) before and after, and a change is
# a failure. Where the person's Comma runs, part 1 is left out and that comparison is not made, and both are said.
# E1 ignores only the shared HKCU\Software\Microsoft\Windows\CurrentVersion\Run container itself.
# Changes to any Run value, subkey or Comma-owned key (even an empty one) still fail the comparison.
# In the end every program this run started is ended: those in its folder or started by it, each by its process id.
# A picture is of Comma's own window alone, never of the screen.
# It ends within -LimitMinutes whatever goes wrong: every part, the last quit and the cleanup are given what is left and no
# more; were one of Windows' own answers never to come, Start-Limit ends this run's programs and this script.
#
# Needs PowerShell 7 and, for part 2, Python 3. Beside it: hand-verify.ps1 and what that needs. Its rules are held by
# lsun-batch-verify-check.ps1.
param(
  [string]$CandidatePackage = "",
  [string]$CandidateSha256 = "c7e7d4f27d598fe802e58997ad26b43ad6ce35c87ea8320f21d6e6f4eb5c8ef3",
  [string]$CandidateVersion = "2.0.0-pion.8",
  [string]$CandidateSha = "3e580a84ad4d9dd39f08f724f80a816a5ad0b776",
  [string]$MainZip = "",
  [string]$MainZipSha256 = "",
  [string]$MainSha = "",
  [string]$Python = "",
  [string]$Stub = "",
  [string]$Synch = "",
  [string]$Tester = "",
  [string]$Machine = "",
  [int]$LimitMinutes = 15,
  [switch]$CheckKit
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# (what the cleanup and the receipt may take, kept from the parts: ending programs 45 s, reading the person's folders again
# 40, Windows' own answers 30, the rest files of its own)
$CleanupReserveS = 150
$EndWaitS = 25
$ReadBeforeS = 60
$ReadAfterS = 40
$AskWindowsS = 10
# (Start-Limit's, before the limit itself)
$LimitSlackS = 10
$SmokeWaitS = 180
$ProbeWaitS = 120
# (its window closed 20 s before Windows asks it to end, then its quit's own 22 s and the Drive node's 20)
$QuitLimitS = 100
# (a request given up ends at once; a host that refuses would take Windows about 2 s to say so)
$GiveUpMs = 1000
$HandlesSlack = 8
# (steps a smoke test marks once it listens on the local network on Windows; none on a build before that)
$LanSteps = '(?i)winsock|mdns|nearby|listen_any'

# (its functions alone, its names filled in here: Main-Procs, Read-Nupkg, Test-Inside, Redact, Say ...)
. (Join-Path $PSScriptRoot "hand-verify.ps1") -Tester $Tester -Machine $Machine

$script:Steps = [System.Collections.Generic.List[object]]::new()
$script:Started = [System.Collections.Generic.List[object]]::new()
$script:Shots = [System.Collections.Generic.List[string]]::new()
$script:Work = ""
$script:RunId2 = ""
$script:Deadline = [datetime]::MaxValue
$script:ReadLate = $false

# The ten steps of the candidate's checklist: what a run without a person cannot see is `person`.
$Checklist = @(
  @{ id = "C1"; name = "启动与版本核对"; person = @("设置 › 关于里显示的版本号", "启动过程无闪烁、无报错弹窗") },
  @{ id = "C2"; name = "登录态与二次重启"; person = @("已登录账号、草稿、未发消息与设备配对在重启后仍在") },
  @{ id = "C3"; name = "主聊天收发"; person = @("发文字与附件、流式回复、Markdown 与代码高亮") },
  @{ id = "C4"; name = "新文档编辑器：编辑与往返保真"; person = @("编辑、保存、重新打开后内容与格式不丢") },
  @{ id = "C5"; name = "新文档编辑器：大纲、版本对比、逐字回放"; person = @("大纲跳转、版本对比、Agent 改文档的逐字显示") },
  @{ id = "C6"; name = "快捷聊天与系统托盘"; person = @("快捷键唤出收起、托盘菜单各项") },
  @{ id = "C7"; name = "侧栏浏览器与外链"; person = @("外链与 Mini App 在侧栏打开关闭") },
  @{ id = "C8"; name = "Drive 与本地文件"; person = @("切换空间与目录、预览、上传、下载") },
  @{ id = "C9"; name = "语音/听写或会议入口"; person = @("麦克风权限、取消、会议入口") },
  @{ id = "C10"; name = "桌面设置与退出"; person = @("改一项设置，从托盘图标完全退出再打开后仍保留") }
)

# A path's last name, Windows names none of some programs: "" of "".
function Leaf-Of([string]$Path) { ($Path -split '[\\/]')[-1] }

# Expand Windows 8.3 short paths (e.g. RUNNER~1) so Test-Inside matches long process and firewall paths.
# Safe no-op fallback on non-Windows or if P/Invoke / GetLongPathNameW is unavailable.
function Resolve-LongPath([string]$Path) {
  if (-not $Path) { return $Path }
  $full = try { [System.IO.Path]::GetFullPath($Path) } catch { $Path }
  if (-not $IsWindows) { return $full }
  try {
    if (-not ("LsunLongPath" -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class LsunLongPath {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern uint GetLongPathNameW(string lpszShortPath, StringBuilder lpszLongPath, uint cchBuffer);
  public static string Resolve(string path) {
    if (string.IsNullOrEmpty(path)) return path;
    uint needed = GetLongPathNameW(path, null, 0);
    if (needed == 0) return path;
    var buf = new StringBuilder((int)needed);
    uint written = GetLongPathNameW(path, buf, needed);
    if (written == 0 || written >= needed) return path;
    return buf.ToString(0, (int)written);
  }
}
'@
    }
    $long = [LsunLongPath]::Resolve($full)
    if ($long) { return $long }
  } catch { }
  $full
}

# ---- what is asked of the computer (stand-ins in lsun-batch-verify-check.ps1) ----
function Now() { [datetime]::UtcNow }
function Known-Folder([string]$Name) { [Environment]::GetFolderPath([Environment+SpecialFolder]::$Name) }
function Gpu-Names() { @(Get-CimInstance Win32_VideoController -OperationTimeoutSec $AskWindowsS | ForEach-Object { "$($_.Name)".Trim() } | Where-Object { $_ }) }
function All-Procs() {
  try { @(Get-CimInstance Win32_Process -OperationTimeoutSec $AskWindowsS -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ Id = [int]$_.ProcessId; Path = "$($_.ExecutablePath)"; Line = "$($_.CommandLine)" } }) }
  # (their command lines are not known then: what is this run's by its folder is still found)
  catch { @(Get-Process | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Path = "$($_.Path)"; Line = "" } }) }
}
function End-Proc([int]$Id) { Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue }
# After $Seconds this run's programs and this script are ended, whatever they wait for, and the summary says so first (exit 3);
# not once Stop-Limit was called. Each program is started through it, so none is missed and none begins once it cuts.
function Limit-Type() {
  if ("LsunLimit" -as [type]) { return }
  Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Diagnostics; using System.IO; using System.Threading;
public static class LsunLimit {
  public static readonly object Gate = new object();
  static int turn;
  static bool cut;
  public static Process Begin(ProcessStartInfo info, List<object> started) {
    lock (Gate) {
      if (cut) Thread.Sleep(Timeout.Infinite);
      Process p = Process.Start(info);
      started.Add(p);
      return p;
    }
  }
  public static void Start(int seconds, string work, string note, List<object> started) {
    int mine = Interlocked.Increment(ref turn);
    Run(() => { Thread.Sleep(Math.Max(0, seconds) * 1000); if (Volatile.Read(ref turn) == mine) Cut(work, note, started); });
  }
  public static void Stop() { Interlocked.Increment(ref turn); }
  static void Run(ThreadStart f) { new Thread(f) { IsBackground = true }.Start(); }
  static void Say(string work, string note) {
    string file = Path.Combine(work, "receipt", "summary.txt");
    try { if (!File.Exists(file) || !File.ReadAllText(file).Contains(note)) File.AppendAllText(file, note + "\n"); } catch { }
  }
  static void Cut(string work, string note, List<object> started) {
    // (whatever one of these waits for)
    Run(() => { Thread.Sleep(8000); Process.GetCurrentProcess().Kill(); });
    try {
      Say(work, note);
      object[] mine = new object[0];
      // (a start that hangs holds the gate: not waited for long)
      bool held = Monitor.TryEnter(Gate, 2000);
      try { cut = true; mine = started.ToArray(); } finally { if (held) Monitor.Exit(Gate); }
      foreach (object o in mine) { try { ((Process)o).Kill(true); } catch { } }
      int me = Process.GetCurrentProcess().Id;
      foreach (Process p in Process.GetProcesses()) { try { if (p.Id != me && p.MainModule.FileName.StartsWith(work + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) p.Kill(true); } catch { } }
      // (this script's own may have been written over it meanwhile)
      Say(work, note);
    } finally { Environment.Exit(3); }
  }
}
'@
}
function Start-Limit([int]$Seconds) {
  Limit-Type
  [LsunLimit]::Start($Seconds, $script:Work, "到时限被强行结束：没有完整回执，这个文件夹以外可能还留着这次运行的注册表项。", $script:Started)
}
function Start-Program($Info) { Limit-Type; [LsunLimit]::Begin($Info, $script:Started) }
function Stop-Limit() { if ("LsunLimit" -as [type]) { [LsunLimit]::Stop() } }
# A program's end with what it wrote (UTF-8), $Seconds in all; `code` $null where it did not end, and it is ended then.
function Run-Program([string]$Name, [string]$File, [string[]]$Arguments, [int]$Seconds, [hashtable]$Env) {
  $p = Start-Program (Start-Info $File $Arguments $Env)
  $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
  $code = if ($p.WaitForExit([math]::Max(1, $Seconds - 5) * 1000)) { $p.ExitCode } else { try { $p.Kill($true) } catch { }; $null }
  # (a program it left running may hold its output open: not waited for)
  $null = [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($out, $err), 4000)
  $o = if ($out.IsCompletedSuccessfully) { $out.Result } else { "" }
  $e = if ($err.IsCompletedSuccessfully) { $err.Result } else { "" }
  Keep-Text "$Name.log" "exit $code`n--- stdout`n$o`n--- stderr`n$e"
  @{ code = $code; out = $o; err = $e }
}
function Start-Info([string]$File, [string[]]$Arguments, [hashtable]$Env) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $File; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $script:Work
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
  foreach ($a in $Arguments) { $null = $psi.ArgumentList.Add($a) }
  foreach ($k in $Env.Keys) { $psi.Environment[$k] = $Env[$k] }
  $psi
}
# The scripted API, listening: its port, 0 where it does not say one within 20 s.
function Start-Stub([hashtable]$Env, [int]$WaitMs = 20000, [string[]]$StubArgs = @()) {
  $info = Start-Info $Python (@("-I", "-B", "-u", $Stub) + $StubArgs) $Env
  # winvm_stub.py exits on EOF if the parent disappears.
  $info.RedirectStandardInput = $true
  $p = Start-Program $info
  $null = $p.StandardError.ReadToEndAsync()
  $line = $p.StandardOutput.ReadLineAsync()
  if ($line.Wait($WaitMs) -and "$($line.Result)" -match '^PORT (\d+)$') { return [int]$Matches[1] }
  try { $p.Kill($true) } catch { }
  0
}
# Comma's own window drawn into a picture (never the screen, where the person's own windows are): its file's name and
# whether it is all one color; $null where there is no window or no picture.
function Shoot-Window([int]$Id, [string]$Name) {
  Restart-Types
  Add-Type -AssemblyName System.Drawing
  if (-not ("LsunShot" -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class LsunShot {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
  [DllImport("user32.dll")] public static extern bool IsHungAppWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c);
  public static int[] Size(IntPtr h) { SetThreadDpiAwarenessContext(new IntPtr(-4)); RECT r; return GetWindowRect(h, out r) ? new[] { r.R - r.L, r.B - r.T } : new[] { 0, 0 }; }
}
'@
  }
  $h = [RestartWin]::Find($Id, $false)
  if ($h -eq [IntPtr]::Zero) { $h = [RestartWin]::Find($Id, $true) }
  # (one that does not answer would not draw itself either, and be waited for)
  if ($h -eq [IntPtr]::Zero -or [LsunShot]::IsHungAppWindow($h)) { return $null }
  $size = [LsunShot]::Size($h)
  if ($size[0] -lt 50 -or $size[1] -lt 50) { return $null }
  $bmp = [System.Drawing.Bitmap]::new($size[0], $size[1])
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $dc = $g.GetHdc()
    # (2: PW_RENDERFULLCONTENT, what the GPU drew too)
    try { $drawn = [LsunShot]::PrintWindow($h, $dc, 2) } finally { $g.ReleaseHdc($dc) }
    if (-not $drawn) { return $null }
    $colors = [System.Collections.Generic.HashSet[int]]::new()
    for ($y = 40; $y -lt $size[1] - 10; $y += [math]::Max(1, [int]($size[1] / 90))) { for ($x = 10; $x -lt $size[0] - 10; $x += [math]::Max(1, [int]($size[0] / 90))) { $null = $colors.Add($bmp.GetPixel($x, $y).ToArgb()) } }
    $bmp.Save((Join-Path $script:Work "receipt\$Name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
  } finally { $g.Dispose(); $bmp.Dispose() }
  @{ file = "$Name.png"; flat = $colors.Count -lt 4 }
}
# The shared Run container can appear on a fresh desktop. Keep every value and subkey,
# and the existence of each Comma key even when it is empty.
$SharedRunKey = "Software\Microsoft\Windows\CurrentVersion\Run"
function Registry-Lines([string]$Key) {
  if (-not (Test-Path -LiteralPath "HKCU:\$Key")) { return @() }
  $root = Get-Item -LiteralPath "HKCU:\$Key"
  foreach ($k in @($root) + @(Get-ChildItem -LiteralPath "HKCU:\$Key" -Recurse)) {
    if ($Key -ne $SharedRunKey -or $k.PSPath -ne $root.PSPath) { "$($k.Name)|" }
    foreach ($n in $k.GetValueNames()) { "$($k.Name)|$n=$(@($k.GetValue($n, $null, 'DoNotExpandEnvironmentNames')) -join ',')" }
  }
}
# The person's keys that are this run's, by their path: those that bear its id, the class its notifications name (where that
# starts a program of this run's), and the tray's entries for its programs.
function Own-Keys() {
  # (without this run's own id and folder nothing is known to be its)
  if ($script:RunId2 -notmatch '^surf\.comma\.lsunverify\.[0-9T]+$' -or -not $script:Work) { return }
  $id = "Software\Classes\AppUserModelId\$($script:RunId2)"
  if (Test-Path -LiteralPath "HKCU:\$id") {
    # (written only where Comma could register the class)
    $class = "$((Get-Item -LiteralPath "HKCU:\$id").GetValue('CustomActivator'))"
    if ($class -match '^\{[0-9A-Fa-f-]{36}\}$' -and (Test-Path -LiteralPath "HKCU:\Software\Classes\CLSID\$class\LocalServer32")) {
      $run = "$((Get-Item -LiteralPath "HKCU:\Software\Classes\CLSID\$class\LocalServer32").GetValue(''))"
      if ($run -match '^"([^"]+)"' -and (Test-Inside $Matches[1] $script:Work)) { "Software\Classes\CLSID\$class" }
    }
    $id
  }
  if (Test-Path -LiteralPath "HKCU:\Software\$($script:RunId2)") { "Software\$($script:RunId2)" }
  foreach ($k in @(Get-ChildItem -LiteralPath "HKCU:\Control Panel\NotifyIconSettings" -ErrorAction SilentlyContinue)) {
    if (Test-Inside "$($k.GetValue('ExecutablePath'))" $script:Work) { "Control Panel\NotifyIconSettings\$($k.PSChildName)" }
  }
}
# Each of them removed, whatever became of the one before; those that could not be, with why.
function Remove-OwnKeys() {
  foreach ($k in @(Own-Keys)) { try { Remove-Item -LiteralPath "HKCU:\$k" -Recurse -Force -ErrorAction Stop } catch { "registry: $k ($($_.Exception.Message))" } }
}
# What of this run's is still in the registry, and the firewall's rules Windows made for its programs (an administrator's to
# remove: said, not hidden). The rules are read where Windows keeps them: asked of the firewall they take up to a minute.
$FirewallRules = "HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules"
function Own-Traces() {
  foreach ($k in @(Own-Keys)) { "registry: $k" }
  if (Test-Path -LiteralPath $FirewallRules) {
    $rules = Get-Item -LiteralPath $FirewallRules
    $details = [System.Collections.Generic.List[string]]::new()
    @(foreach ($n in $rules.GetValueNames()) {
        $raw = "$($rules.GetValue($n))"
        if ($raw -notmatch '\|App=([^|]+)(\||$)') { continue }
        $app = [Environment]::ExpandEnvironmentVariables($Matches[1].Trim('"'))
        # Other applications' rules can contain paths Windows cannot parse.
        try { if (-not (Test-Inside $app $script:Work)) { continue } } catch { continue }
        $fields = @{}
        foreach ($part in $raw -split '\|') {
          if ($part -match '^(Name|Dir|Action)=(.*)$') { $fields[$Matches[1]] = $Matches[2] }
        }
        $details.Add("Rule=$n`tName=$($fields['Name'])`tDirection=$($fields['Dir'])`tAction=$($fields['Action'])`tApp=$app")
        "firewall rule: $(Leaf-Of $app)"
      }) | Select-Object -Unique
    if ($details.Count) { Keep-Text "firewall-traces.txt" (($details -join "`n") + "`n") }
  }
}

# ---- the receipt ----
function Keep-Text([string]$Name, [string]$Text) { [System.IO.File]::WriteAllText((Join-Path $script:Work "receipt\$Name"), (Redact $Text)) }
# A step: what was seen (`auto`: each {check, ok, detail}), and what is left to a person. `fail` one thing seen was wrong;
# `pass` all seen right and nothing left; `partial` something left, or some of it not there to see; `person` nothing seen here,
# a person's; `blocked` it could not be tried (why).
function Add-Step([string]$Id, [string]$Group, [string]$Name, $Auto, [string[]]$Person = @(), [string]$Blocked = "") {
  $seen = @($Auto | Where-Object { $_ })
  $status = if (@($seen | Where-Object { $_.ok -eq $false }).Count) { "fail" }
    elseif ($Blocked) { "blocked" }
    elseif (-not $seen.Count) { "person" }
    elseif ($Person.Count -or @($seen | Where-Object { $null -eq $_.ok }).Count) { "partial" }
    else { "pass" }
  $script:Steps.Add([ordered]@{ id = $Id; group = $Group; name = $Name; status = $status; auto = $seen; person = @($Person); blocked = (Redact $Blocked) })
  Say "[$($status.ToUpperInvariant())] $Id $Name$(if ($Blocked) { "：$Blocked" })"
}
# (ok $null: not there to see)
function Seen([string]$Check, $Ok, [string]$Detail = "", [string]$Key = "") {
  $item = [ordered]@{ check = $Check; ok = $Ok; detail = (Redact $Detail) }
  if ($Key) { $item.key = $Key }
  $item
}
function Left-Seconds() { [int]($script:Deadline - (Now)).TotalSeconds }

# ---- the person's own things ----
function Real-Folders() {
  $local = Known-Folder "LocalApplicationData"; $roaming = Known-Folder "ApplicationData"
  @((Join-Path $local "Comma"), (Join-Path $local "Comma Pion"), (Join-Path $local "surf.comma.desktop"), (Join-Path $local "surf.comma.desktop.staging"), (Join-Path $local "surf.comma.desktop.pion"),
    (Join-Path $local "Programs\Comma"), (Join-Path $roaming "@comma"), (Join-Path $roaming "@comma-staging"))
}
$RealKeys = @("Software\surf.comma.desktop", "Software\surf.comma.desktop.pion", "Software\Classes\comma", "Software\Classes\AppUserModelId\surf.comma.desktop",
  "Software\Microsoft\Windows\CurrentVersion\Uninstall\surf.comma.desktop", $SharedRunKey)
# Sizes and times of the files, the registry's lines and the shortcuts that are called Comma: nothing of theirs is opened.
# Not read to the end within $Seconds: it throws, and $ReadLate is set.
function Real-State([int]$Seconds) {
  $s = @{}
  $script:ReadLate = $false
  $until = (Now).AddSeconds($Seconds)
  $take = { param($File) if ((Now) -gt $until) { $script:ReadLate = $true; throw "$Seconds 秒内没读完" }; $s[$File.FullName] = "$($File.Length) $($File.LastWriteTimeUtc.Ticks)" }
  foreach ($d in Real-Folders) {
    if (-not (Test-Path -LiteralPath $d)) { continue }
    Get-ChildItem -LiteralPath $d -Recurse -File -Force -ErrorAction Stop | ForEach-Object { & $take $_ }
  }
  foreach ($k in $RealKeys) {
    foreach ($l in @(Registry-Lines $k)) {
      # Hashtable keys ignore case. Preserve the Run command for case-sensitive argument changes.
      $s["registry: $l"] = if ($k -eq $SharedRunKey) { $l } else { "" }
    }
  }
  foreach ($d in @((Known-Folder "Desktop"), (Known-Folder "Programs"))) {
    if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
    Get-ChildItem -LiteralPath $d -Recurse -File -Force -Filter "Comma*.lnk" -ErrorAction Stop | ForEach-Object { & $take $_ }
  }
  $s
}
function Person-Procs() { @(All-Procs | Where-Object { $p = $_.Path; $p -and @(Real-Folders | Where-Object { Test-Inside $p $_ }).Count }) }
# Comma's Velopack logs in the person's known folder (its library and its stub write there): bytes and times. Another app's
# are not touched.
$VelopackLogs = "velopack*surf.comma*"
function Velopack-Kept() {
  $m = @{}
  foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path (Known-Folder "LocalApplicationData") "velopack") -Filter $VelopackLogs -File -ErrorAction SilentlyContinue)) {
    $m[$f.FullName] = @{ bytes = (Read-SharedBytes $f.FullName); time = $f.LastWriteTimeUtc }
  }
  $m
}
function Velopack-PutBack([hashtable]$Kept, [bool]$Folder) {
  $dir = Join-Path (Known-Folder "LocalApplicationData") "velopack"
  foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter $VelopackLogs -File -ErrorAction SilentlyContinue)) { if (-not $Kept.ContainsKey($f.FullName)) { Remove-Item -LiteralPath $f.FullName -Force } }
  foreach ($name in $Kept.Keys) {
    $f = Get-Item -LiteralPath $name -ErrorAction SilentlyContinue
    if ($f -and $f.Length -eq $Kept[$name].bytes.Length -and $f.LastWriteTimeUtc -eq $Kept[$name].time) { continue }
    [System.IO.File]::WriteAllBytes($name, $Kept[$name].bytes)
    [System.IO.File]::SetLastWriteTimeUtc($name, $Kept[$name].time)
  }
  if (-not $Folder -and (Test-Path -LiteralPath $dir) -and -not @(Get-ChildItem -LiteralPath $dir -Force).Count) { Remove-Item -LiteralPath $dir }
}

# ---- this run's own programs ----
function Own-Procs() {
  $ids = @($script:Started | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Id })
  # (a page's WebView2 is Windows' own program: its data folder, in this run's, is on its command line)
  @(All-Procs | Where-Object { $_.Id -ne $PID -and ($ids -contains $_.Id -or (Test-Inside $_.Path $script:Work) -or ((Leaf-Of $_.Path) -ieq "msedgewebview2.exe" -and $_.Line.Contains($script:Work, [System.StringComparison]::OrdinalIgnoreCase))) })
}
function Own-Names($Procs) { @($Procs | Where-Object { $_ } | ForEach-Object { "$($_.Id) $(if ($_.Path) { Leaf-Of $_.Path } else { '?' })" }) }
# Every one ended, by its id; those that are left all the same.
function End-Own() {
  $until = (Now).AddSeconds($EndWaitS)
  while (($left = @(Own-Procs)).Count) {
    if ((Now) -gt $until) { return $left }
    foreach ($p in $left) { End-Proc $p.Id }
    Start-Sleep -Milliseconds 500
  }
}

# ---- the parts ----
function Own-Env() {
  @{
    LOCALAPPDATA = (Join-Path $script:Work "Local"); APPDATA = (Join-Path $script:Work "Roaming"); USERPROFILE = (Join-Path $script:Work "home")
    TEMP = (Join-Path $script:Work "Temp"); TMP = (Join-Path $script:Work "Temp"); INVAR_APP_ID = $script:RunId2; INVAR_DOWNLOADS_DIR = (Join-Path $script:Work "home")
  }
}
# For an apply, seed a lower version and its Update.exe. For the hand check, extract only the verified application
# folder: without Update.exe or sq.version, velo_find_install cannot start the packaged updater.
function New-Install([string]$Package, [string]$Root, [string]$AppPrefix = "") {
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $current = Join-Path $Root "current"
  $null = New-Item -ItemType Directory -Force -Path $current
  [System.IO.File]::WriteAllText((Join-Path $Root ".portable"), "")
  $zip = [System.IO.Compression.ZipFile]::OpenRead($Package)
  try {
    foreach ($e in $zip.Entries) {
      $name = [uri]::UnescapeDataString($e.FullName) -replace '\\', '/'
      $to = if ($AppPrefix) {
          if (-not $name.StartsWith($AppPrefix, [StringComparison]::Ordinal) -or $name.EndsWith("/")) { continue }
          $path = $name.Substring($AppPrefix.Length)
          if ($path -match '^(Squirrel\.exe|sq\.version)$|_ExecutionStub\.exe$') { continue }
          if ($path -match '(^|/)(\.{1,2}|)(/|$)|:') { throw "invalid application path: $name" }
          Join-Path $current $path
        }
        elseif ($name -cmatch '^lib/[^/]+/Squirrel\.exe$') { Join-Path $Root "Update.exe" }
        elseif ($name -cmatch '^lib/[^/]+/(.+[^/])$' -and $name -cnotlike "*_ExecutionStub.exe") { Join-Path $current $Matches[1] }
        elseif ($name -clike "*.nuspec" -and $name -cnotlike "*/*") { Join-Path $current "sq.version" }
        else { continue }
      if (-not (Test-Inside $to $Root)) { throw "the package names a file outside its folder: $name" }
      $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to)
      [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $to, (-not $AppPrefix))
    }
  } finally { $zip.Dispose() }
  if ($AppPrefix) { return }
  $q = Join-Path $current "sq.version"
  $spec = [xml][System.IO.File]::ReadAllText($q)
  $spec.package.metadata.version = "0.0.1"
  # Save(path) adds a BOM when the nuspec declares utf-8. Keep sq.version readable as plain UTF-8.
  [System.IO.File]::WriteAllText($q, $spec.OuterXml, [System.Text.UTF8Encoding]::new($false))
  if (-not (Test-Path -LiteralPath (Join-Path $Root "Update.exe") -PathType Leaf)) { throw "the package holds no Update.exe" }
}
# hand-verify.ps1's own lines of the steps named, as things seen.
function Hand-Seen([string]$Said, [string[]]$Of) {
  @(foreach ($l in $Said -split "`r?`n") { if ($l -cmatch '^\[(PASS|FAIL)\] (.+?) :: (.+)$' -and $Of -ccontains $Matches[2]) { Seen "$($Matches[2])：$($Matches[3])" ($Matches[1] -ceq "PASS") } })
}
function Commit-Seen([string]$Resources, [string]$Want) {
  $has = try { "$((Read-Shared (Join-Path $Resources "build.json") | ConvertFrom-Json).buildSha)" } catch { "" }
  if ($has -notmatch '^[0-9a-f]{40}$') { $has = "" }
  Seen "包内 build.json 的提交是 $Want" $(if ($has) { $has.StartsWith($Want, [System.StringComparison]::Ordinal) } else { $null }) $(if ($has) { $has } else { "包内没写提交" })
}
# hand-verify.ps1's own quit of the Comma it left running, in a process of its own: what it waits for (Windows' Restart
# Manager, the Drive node) is given $QuitLimitS and no more. What Comma ended with, or why it did not.
function Quit-Last() {
  $said = { "'" + $args[0].Replace("'", "''") + "'" }
  $do = ". $(& $said (Join-Path $PSScriptRoot 'hand-verify.ps1')) -InstallRoot $(& $said $script:InstallRoot); `$script:ExeName = $(& $said $script:ExeName); `$script:PionData = $(& $said $script:PionData); `"QUIT `$(@(Quit-App 'quit after start 2') -join ', ')`""
  $r = Run-Program "quit" ((Get-Process -Id $PID).Path) @("-NoProfile", "-Command", $do) ([math]::Min($QuitLimitS, (Left-Seconds))) (Own-Env)
  if ($null -eq $r.code) { "没有在时限内退完" }
  elseif ($r.out -cmatch '(?m)^QUIT ([-\d, ]*)\r?$') { $Matches[1] }
  else { "没有退出：$("$($r.out)`n$($r.err)".Trim())" }
}
function Test-Candidate() {
  $blocked = ""; $said = ""; $first = @(); $final = @(); $receipt = ""
  $busy = @(Person-Procs)
  if ($busy.Count) { $blocked = "本机的 Comma 或 Comma Staging 正在运行（$((Own-Names $busy) -join ', ')），为不打扰它，候选版没有启动" }
  elseif ((Left-Seconds) -lt 400) { $blocked = "剩余时间不足（$(Left-Seconds) 秒）" }
  if (-not $blocked) {
    $script:InstallRoot = Join-Path $script:Work "Local\surf.comma.desktop"
    New-Install $CandidatePackage $script:InstallRoot
    $names = App-Names (Read-Nupkg $CandidatePackage).id
    $script:ExeName = $names.exe
    $script:PionData = Join-Path $script:Work "Local\Comma\surf.comma.desktop\$($names.channel)"
    $r = Run-Program "hand-verify" ((Get-Process -Id $PID).Path) (@("-NoProfile", "-File", (Join-Path $PSScriptRoot "hand-verify.ps1"), "-PackagePath", $CandidatePackage, "-ExpectedVersion", $CandidateVersion,
        "-ExpectedSha256", $CandidateSha256, "-InstallRoot", $script:InstallRoot, "-VelopackLog", (Join-Path $script:Work "update.log")) + $(if ($Tester) { @("-Tester", $Tester) }) + $(if ($Machine) { @("-Machine", $Machine) })) ((Left-Seconds) - $QuitLimitS - 10) (Own-Env)
    $said = $r.out
    $receipt = @($said -split "`r?`n" | Where-Object { $_ -clike "REAL_WINDOWS_RECEIPT=*" }) -join ""
    $first = @(Seen "hand-verify.ps1 走完并给出回执（重启 2/2）" ("$($r.code)" -ceq "0" -and $receipt -clike "*restarts=2/2*") "exit $($r.code)") + @(Hand-Seen $said @("before", "apply", "start 1 of 2")) + @(Commit-Seen (Join-Path $script:InstallRoot "current\resources") $CandidateSha)
    # (one that was cut off: its Comma is not waited for any more, and ended with the rest)
    $main = @(if ($null -ne $r.code) { Main-Procs })
    $shot = if ($main.Count -eq 1) { try { Shoot-Window $main[0].Id "candidate" } catch { Say "picture: $($_.Exception.Message)"; $null } } else { $null }
    if ($shot) { $script:Shots.Add($shot.file); $first += Seen "窗口画面不是一片纯色（见截图 $($shot.file)）" (-not $shot.flat) }
    else { $first += Seen "窗口画面不是一片纯色" $null "没拍到窗口" }
    $final = @(Hand-Seen $said @("quit after start 1"))
    $check = "第二次启动后也能正常退出，安装目录里不再有进程"
    if ($main.Count) { $code = Quit-Last; $final += Seen $check ($code -ceq "0") "exit $code" }
    else { $final += Seen $check $null "没有在运行的窗口可退" }
  }
  foreach ($c in $Checklist) {
    $auto = switch -CaseSensitive ($c.id) { "C1" { $first } "C2" { @(Hand-Seen $said @("start 2 of 2")) } "C10" { $final } default { @() } }
    Add-Step $c.id "candidate" $c.name $auto $c.person $blocked
  }
  $receipt
}

function Main-Program() {
  $dir = Join-Path $script:Work "main"
  [System.IO.Compression.ZipFile]::ExtractToDirectory($MainZip, $dir)
  $exe = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter "build.json" | ForEach-Object { Get-ChildItem -LiteralPath (Split-Path -Parent (Split-Path -Parent $_.FullName)) -File -Filter "*.exe" } | Where-Object { Test-Inside $_.FullName $dir })
  if ($exe.Count -ne 1) { throw "the build holds $($exe.Count) programs beside resources, not one" }
  $exe[0].FullName
}
function Json-Of([string]$Text) { try { @($Text -split "`r?`n" | Where-Object { $_.StartsWith("{") })[-1] | ConvertFrom-Json } catch { $null } }

function Test-Smoke([string]$Exe) {
  $sha = Commit-Seen (Join-Path (Split-Path -Parent $Exe) "resources") $MainSha
  $port = if ($Python) { Start-Stub (Own-Env) } else { 0 }
  if (-not $port) {
    $why = if ($Python) { "桩后端没有起来" } else { "这台电脑没有 Python 3，桩后端起不来" }
    Add-Step "M1" "main" "主干构建 --smoke-test" @($sha) @() $why
    Add-Step "M2" "main" "局域网监听与 mDNS 自检（#9174）" @() @() $why
    return
  }
  $env2 = Own-Env
  if ($Synch) {
    # (a copy in the run's folder: what it starts is found, and ended, there)
    $env2["COMMA_REAL_SYNCH_BIN"] = Join-Path $script:Work "Temp\synch.exe"
    Copy-Item -LiteralPath $Synch -Destination $env2["COMMA_REAL_SYNCH_BIN"]
  }
  $r = Run-Program "smoke" $Exe @("--smoke-test", "http://127.0.0.1:$port") ([math]::Min($SmokeWaitS, (Left-Seconds))) $env2
  $j = Json-Of $r.out
  $steps = @(if ($j -and $j.PSObject.Properties["steps"]) { $j.steps | ForEach-Object { "$($_.step)" } })
  $fails = @(if ($j -and $j.PSObject.Properties["failures"]) { $j.failures | ForEach-Object { "$_" } })
  $auto = @($sha, (Seen "--smoke-test 全部走通" ("$($r.code)" -ceq "0" -and $j -and $j.ok -eq $true -and -not $fails.Count -and $steps.Count -gt 0) "exit $($r.code)；$($steps.Count) 步；$(if ($fails.Count) { $fails -join ' | ' } else { '无失败' })"))
  $auto += Seen "真 synch.exe 的启停（synch_life_real）" $(if ($Synch) { $steps -ccontains "synch_life_real" } else { $null }) $(if ($Synch) { "" } else { "没给 synch.exe" })
  Add-Step "M1" "main" "主干构建 --smoke-test" $auto
  # (a build whose smoke test does not try it says nothing of it: that is not a pass)
  $lan = @($steps | Where-Object { $_ -match $LanSteps }); $bad = @($fails | Where-Object { $_ -match $LanSteps })
  if ($bad.Count) { Add-Step "M2" "main" "局域网监听与 mDNS 自检（#9174）" @(Seen "冒烟里的局域网自检" $false ($bad -join " | ")) }
  elseif ($lan.Count) { Add-Step "M2" "main" "局域网监听与 mDNS 自检（#9174）" @(Seen "冒烟里的局域网自检" $true ($lan -join ", ")) @("两台真设备互相发现、防火墙弹窗后的收发") }
  else { Add-Step "M2" "main" "局域网监听与 mDNS 自检（#9174）" @() @("两台真设备互相发现、防火墙弹窗后的收发") "这个构建的冒烟里没有这项自检，没有跑" }
}

# The files a Chinese Windows makes, by .NET's own GB18030 (code page 54936), and what each holds; one in UTF-8 beside them.
$FixtureWords = [ordered]@{
  "报表.csv" = @("地区", "金额", "华东", "1200"); "名称.json" = @("{`"名称`":`"季度`"}`n"); "记录.jsonl" = @("名称", "季度", "年度")
  "资料.zip" = @("文档/年度报告.csv", "说明.txt"); "通用.csv" = @("地区", "金额", "华南", "800")
}
function Write-Fixtures([string]$Dir) {
  Add-Type -AssemblyName System.IO.Compression
  [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
  $gb = [System.Text.Encoding]::GetEncoding(54936)
  $null = New-Item -ItemType Directory -Force -Path $Dir
  $put = { param($Name, $Text, $Enc) [System.IO.File]::WriteAllBytes((Join-Path $Dir $Name), $Enc.GetBytes($Text)) }
  & $put "报表.csv" "地区,金额`r`n华东,1200`r`n" $gb
  & $put "名称.json" "{`"名称`":`"季度`"}`n" $gb
  & $put "记录.jsonl" "{`"名称`":`"季度`"}`n{`"名称`":`"年度`"}`n" $gb
  & $put "通用.csv" "地区,金额`n华南,800`n" ([System.Text.UTF8Encoding]::new($false))
  $fs = [System.IO.File]::Create((Join-Path $Dir "资料.zip"))
  try {
    # (names in the encoding given, and no flag that says UTF-8)
    $zip = [System.IO.Compression.ZipArchive]::new($fs, [System.IO.Compression.ZipArchiveMode]::Create, $true, $gb)
    try { foreach ($n in $FixtureWords["资料.zip"]) { $s = $zip.CreateEntry($n).Open(); try { $s.WriteByte(49) } finally { $s.Dispose() } } } finally { $zip.Dispose() }
  } finally { $fs.Dispose() }
}
function Test-Native([string]$Exe) {
  $dir = Join-Path $script:Work "fixtures"
  Write-Fixtures $dir
  $r = Run-Program "native-probe" $Exe @("--native-probe", $dir) ([math]::Min($ProbeWaitS, (Left-Seconds))) (Own-Env)
  $j = Json-Of $r.out
  if (-not $j) {
    $why = if ($r.out -clike "*unknown argument --native-probe*") { "这个构建还没有 --native-probe" } else { "" }
    foreach ($s in @(@("M3", "中文 Windows 的 CSV/JSON/ZIP 解码（#9067）"), @("M4", "HTTP 取消与句柄回收（#9146）"))) { Add-Step $s[0] "main" $s[1] $(if ($why) { @() } else { @(Seen "--native-probe 有输出" $false "exit $($r.code)") }) @() $why }
    return
  }
  $files = @(foreach ($n in $FixtureWords.Keys) {
    $got = @($j.files | Where-Object { "$($_.name)" -ceq $n })
    $words = @(if ($got.Count -eq 1) { $got[0].words | ForEach-Object { "$_" } })
    Seen "$n 读出的文字一字不差" (($words -join "`u{1}") -ceq ($FixtureWords[$n] -join "`u{1}")) $(($words -join " / ").Trim())
  })
  Add-Step "M3" "main" "中文 Windows 的 CSV/JSON/ZIP 解码（#9067）" $files @("真 Excel 另存的 CSV、资源管理器压缩的 ZIP 拖进预览看一眼")
  $c = $j.cancel
  $other = @($c.not_cancelled | ForEach-Object { "$_" })
  $grew = [int]$c.handles_after - [int]$c.handles_before
  Add-Step "M4" "main" "HTTP 取消与句柄回收（#9146）" @(
    (Seen "$($c.tries) 次请求中途取消（连接中、查地址中、等回包中），全部以取消结束" ([int]$c.tries -gt 0 -and [int]$c.heard -gt 0 -and -not $other.Count) ((@("$($c.heard) 次发到了不回包的端口") + $other) -join " | ")),
    (Seen "最慢的一次在取消后 $GiveUpMs 毫秒内结束" ([int]$c.slowest_ms -le $GiveUpMs) "$($c.slowest_ms) ms（$($c.slowest_at)）"),
    (Seen "取消之后句柄数回到原来（多不过 $HandlesSlack）" ([int]$c.handles_before -gt 0 -and [int]$c.handles_after -gt 0 -and $grew -le $HandlesSlack) "$($c.handles_before) → $($c.handles_after)")
  )
}

# ---- the inputs ----
function Check-Inputs() {
  if (-not (On-Windows) -and -not $CheckKit) { throw "this runs on Windows only" }
  foreach ($p in @(@("CandidatePackage", $CandidatePackage, $CandidateSha256), @("MainZip", $MainZip, $MainZipSha256))) {
    if (-not $p[1] -or -not (Test-Path -LiteralPath $p[1] -PathType Leaf)) { throw "-$($p[0]): no file '$($p[1])'" }
    if ($p[2] -notmatch '^[0-9A-Fa-f]{64}$') { throw "-$($p[0])'s SHA-256 must be 64 hex digits" }
    $sha = (Get-FileHash -LiteralPath $p[1] -Algorithm SHA256).Hash
    if ($sha -ine $p[2]) { throw "-$($p[0]) is $($sha.ToLowerInvariant()), not the one expected" }
  }
  foreach ($s in @($CandidateSha, $MainSha)) { if ($s -notmatch '^[0-9a-f]{10,40}$') { throw "a commit is 10 to 40 hex digits (got '$s')" } }
  $pkg = Read-Nupkg $CandidatePackage
  if ($pkg.version -cne $CandidateVersion -or $pkg.id -cne "surf.comma.desktop") { throw "the candidate is $($pkg.id) $($pkg.version), not surf.comma.desktop $CandidateVersion" }
  if ($LimitMinutes -lt 3 -or $LimitMinutes -gt 15) { throw "-LimitMinutes is 3 to 15" }
  if (-not $Stub) { $script:Stub = Join-Path $PSScriptRoot "..\stub_api.py".Replace("\", [System.IO.Path]::DirectorySeparatorChar) }
  if (-not (Test-Path -LiteralPath $Stub -PathType Leaf)) { throw "no stub_api.py at $Stub" }
  foreach ($f in @($Python, $Synch)) { if ($f -and -not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "no file $f" } }
  if (-not $Python) { $script:Python = Find-Python }
}
# (Windows' own `python.exe` in WindowsApps only opens the Store)
function Find-Python() { @(Get-Command python.exe, python3.exe -CommandType Application -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike "*\WindowsApps\*" } | ForEach-Object { $_.Source }) | Select-Object -First 1 }

function Write-Receipt([string]$HandReceipt, $Ended, $Left, $Traces, [datetime]$From) {
  $of = { param($Status) @($script:Steps | Where-Object { $_.status -ceq $Status } | ForEach-Object { $_.id }) }
  $ten = @($script:Steps | Where-Object { $_.group -ceq "candidate" })
  $auto = @($ten | Where-Object { $_.status -ceq "pass" }).Count; $part = @($ten | Where-Object { $_.status -ceq "partial" }).Count
  $fail = @(& $of "fail")
  $os = try { Machine-Os } catch { "unknown" }; $gpu = @(try { Gpu-Names } catch { })
  $r = [ordered]@{
    schema = 1
    result = $(if ($fail.Count) { "fail" } elseif (@($script:Steps | Where-Object { $_.status -cne "pass" }).Count -or -not $script:Steps.Count) { "partial" } else { "pass" })
    utc = $From.ToString("yyyy-MM-ddTHH:mm:ssZ", [cultureinfo]::InvariantCulture); seconds = [int]((Now) - $From).TotalSeconds
    os = $os; machine = $(if ($Machine) { Receipt-Field $Machine } else { "unnamed" }); tester = $(if ($Tester) { Receipt-Field $Tester } else { "unattended" }); gpu = $gpu
    candidate_sha = $CandidateSha; candidate_version = $CandidateVersion; candidate_sha256 = $CandidateSha256.ToLowerInvariant()
    main_sha = $MainSha; main_zip_sha256 = $MainZipSha256.ToLowerInvariant()
    steps_auto = "$auto/10"; steps_partial = "$part/10"
    pass = @(& $of "pass"); partial = @(& $of "partial"); fail = $fail; person = @(& $of "person"); blocked = @(& $of "blocked")
    steps = @($script:Steps)
    # (what this install is not: the person's own, updated in place, signed in)
    isolation = "独立目录里的安装（Velopack 便携标记、独立应用标识、未登录）；没有验证真安装的卸载项、快捷方式、升级时的数据接管"
    hand_verify_receipt = $HandReceipt
    screenshots = @($script:Shots); ended_by_force = @($Ended); leftover_procs = @($Left); leftover_traces = @($Traces)
  }
  if ($Machine -ceq "cloud_windows_vm") {
    $r.env = $Machine
    $r.hand_verify_receipt = $HandReceipt -creplace '^REAL_WINDOWS_RECEIPT=', 'CLOUD_WINDOWS_VM_RECEIPT='
  }
  Keep-Text "receipt.json" ($r | ConvertTo-Json -Depth 8)
  $word = @{ pass = "通过"; partial = "部分通过"; fail = "未通过"; person = "要人点"; blocked = "没跑成" }
  $where = if ($Machine -ceq "cloud_windows_vm") { "云端 Windows VM 批跑彩排" } else { "真 Windows 批量核验" }
  $lines = @("${where}：$($word[$r.result])（$($r.os)，用时 $($r.seconds) 秒）",
    "候选 $CandidateVersion（$CandidateSha）十步：全自动完成 $($r.steps_auto)，自动做了一部分 $($r.steps_partial)，其余要人点。", "主干构建 $MainSha：") +
    @($script:Steps | Where-Object { $_.group -cne "candidate" } | ForEach-Object { "  $($_.id) $($_.name)：$($word[$_.status])$(if ($_.blocked) { "（$($_.blocked)）" })" }) +
    @($script:Steps | ForEach-Object { $s = $_; $s.auto | Where-Object { $_.ok -eq $false } | ForEach-Object { "  ✗ $($s.id) $($_.check) $($_.detail)" } }) +
    @("残留进程：$(if (@($Left).Count) { @($Left) -join ', ' } else { '无' })；残留痕迹：$(if (@($Traces).Count) { @($Traces) -join ', ' } else { '无' })")
  if ($Machine -ceq "cloud_windows_vm") { $lines += "Staging own $(Leaf-Of $MainZip) SHA-256 $($r.main_zip_sha256)" }
  if ($Traces -like "firewall rule:*") { $lines += "防火墙规则明细（只读）：receipt/firewall-traces.txt" }
  Keep-Text "summary.txt" (($lines -join "`n") + "`n")
  $lines | ForEach-Object { Say $_ }
  $r.result
}

function Invoke-LsunBatch() {
  # (the inputs' check is part of the time)
  $from = Now
  Check-Inputs
  if ($CheckKit) { Say "kit ok: candidate $CandidateVersion, main $MainSha, python $(if ($Python) { 'found' } else { 'NOT found: the smoke test will not run' })"; return "kit" }
  Say "第一段批量检查期间，请保持 Comma 和 Comma Staging 退出，包括托盘进程。"
  $script:Deadline = $from.AddMinutes($LimitMinutes).AddSeconds(-$CleanupReserveS)
  $stamp = $from.ToString("yyyyMMddTHHmmss", [cultureinfo]::InvariantCulture)
  $script:RunId2 = "surf.comma.lsunverify.$stamp"
  $script:Work = Join-Path (Resolve-LongPath ([System.IO.Path]::GetTempPath())) "comma-lsun-verify-$stamp"
  if (Test-Path -LiteralPath $script:Work) { throw "$($script:Work) is there already" }
  foreach ($d in @("receipt", "Local", "Roaming", "home", "Temp")) { $null = New-Item -ItemType Directory -Force -Path (Join-Path $script:Work $d) }
  Start-Limit ([int]($from.AddMinutes($LimitMinutes).AddSeconds(-$LimitSlackS) - (Now)).TotalSeconds)
  $hand = ""; $ended = @(); $left = @(); $traces = @()
  $busy = @(Person-Procs).Count -gt 0
  $unread = if ($busy) { "本机的 Comma 或 Comma Staging 正在运行，数据可能变化，无法比较" } else { "" }
  $before = if ($busy) { $null } else { try { Real-State $ReadBeforeS } catch { $unread = "没读全，没有比：$($_.Exception.Message)"; $null } }
  $veloFolder = Test-Path -LiteralPath (Join-Path (Known-Folder "LocalApplicationData") "velopack")
  $velo = if ($busy) { $null } else { Velopack-Kept }
  try {
    # (main's parts first: short, and none opens a window)
    try {
      $exe = Main-Program
      foreach ($part in @("Test-Smoke", "Test-Native")) { try { & $part $exe } catch { Add-Step $part "main" $part @(Seen "这一部分走完" $false $_.Exception.Message) } }
    } catch { Add-Step "M0" "main" "主干构建解包" @(Seen "解包出一个程序" $false $_.Exception.Message) }
    try { $hand = "$(Test-Candidate)" } catch { Add-Step "C0" "candidate" "候选版核验" @(Seen "这一部分走完" $false $_.Exception.Message) }
  } finally {
    # (each in turn, whatever the one before it did)
    $ended = @(try { Own-Names (Own-Procs | Where-Object { $_.Path -ine $Python }) } catch { "not read: $($_.Exception.Message)" })
    $left = @(try { Own-Names (End-Own) } catch { "not read: $($_.Exception.Message)" })
    $traces += @(try { Remove-OwnKeys } catch { "registry: $($_.Exception.Message)" })
    if ($null -ne $velo) { try { Velopack-PutBack $velo $veloFolder } catch { $traces += "velopack log: $($_.Exception.Message)" } }
    $traces += @(try { Own-Traces } catch { "not read: $($_.Exception.Message)" })
    foreach ($d in @(Get-ChildItem -LiteralPath $script:Work -Force | Where-Object { $_.Name -cne "receipt" })) { try { Remove-Item -LiteralPath $d.FullName -Recurse -Force } catch { $traces += "folder: $($d.Name)" } }
    $check = "本机 Comma 的数据、注册表与快捷方式前后一致"
    $same = if ($null -eq $before) { Seen $check $null $unread "state_diff" } else {
      try { $diff = @(Listing-Changes $before (Real-State $ReadAfterS)); Seen $check ($diff.Count -eq 0) "$($before.Count) 项$(if ($diff.Count) { "，变了 $($diff.Count)：$(($diff | Select-Object -First 3) -join '；')" })" "state_diff" }
      catch { Seen $check $(if ($script:ReadLate) { $null } else { $false }) $_.Exception.Message "state_diff" }
    }
    Add-Step "E1" "environment" "不碰本机、不留东西" @(
      $same,
      (Seen "没有残留进程与窗口" ($left.Count -eq 0) ($left -join ", ") "processes"),
      (Seen "没有残留文件与注册表项" ($traces.Count -eq 0) ($traces -join ", ") "files_registry")
    )
    $script:Result = Write-Receipt $hand $ended $left $traces $from
    Stop-Limit
    Say "receipt: $(Join-Path $script:Work "receipt")"
  }
  $script:Result
}

# (dot-sourced by lsun-batch-verify-check.ps1: the functions alone)
if ($MyInvocation.InvocationName -ceq ".") { return }
try { $came = Invoke-LsunBatch } catch { Say "lsun-batch-verify: NOT RUN: $($_.Exception.Message)"; exit 2 }
if ($came -ceq "fail") { exit 1 }
