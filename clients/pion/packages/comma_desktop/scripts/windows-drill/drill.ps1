# The Windows drill of the Electron app's replacement in place (.github/workflows/comma-pion-windows-drill.yml): on a
# throwaway runner, with made-up data and no credential, an inheriting build is packed, a wrong one refused, its
# Velopack hooks run, and a real Velopack install of the Electron app's identity (a stand-in program, old-app.c) is
# replaced by its own Update.exe with the inheriting build, whose first launch takes over the Electron app's data
# (written by the real Electron, electron-seed.ts). Every step's verdict goes to <Work>\drill-summary.json and the job
# summary; any verdict that fails fails the run. Never touches an update feed, a signing key or a real account.
#
#   pwsh windows-drill/drill.ps1 -Work <dir> -OwnExe <side-by-side comma_desktop.exe> -ElectronExe <electron.exe>
#     -SeedBundle <electron-seed.cjs> [-OldExe <stand-in .exe>]
#
# Needs PIONC (and the toolchain comma-pion-windows.yml sets up) for package-win.ps1's build, vpk 1.2.0 on PATH with
# DOTNET_ROOT, and clang. Runs as the runner's user: its own %LOCALAPPDATA% and %APPDATA% are the drill's.
param(
  [Parameter(Mandatory = $true)][string]$Work,
  [Parameter(Mandatory = $true)][string]$OwnExe,
  [Parameter(Mandatory = $true)][string]$ElectronExe,
  [Parameter(Mandatory = $true)][string]$SeedBundle,
  # plain: the replacement as a person gets it. locked: the Electron station's launcher lock held at the first launch
  # (nothing may move), let go, then the handoff again. conflict: a station folder already in this app's data directory
  # (nothing may be deleted). double: Update.exe told not to restart, then two launches at once (one hands off).
  # realold: the released Electron app itself (-OldSetup, its installer), told by COMMA_UPDATE_URL to look at a loopback
  # feed shaped as the real one (the released version's own Full, as its install keeps it, plus the inheriting build),
  # finds, downloads and,
  # at its next start, applies the inheriting build.
  # stall: the main instance's claim held past 60 s before it builds anything (the diagnosis entry stopped at its sync
  # point, COMMA_HANDOFF_MAIN_PAUSE_DIR), and a second, ordinary launch meanwhile: it must build and write nothing, and
  # end. Evidence of the claim and the loser's timeout only, not of two window launches.
  # slowwin: two ordinary launches while the winner waits in the takeover for the Electron app's Drive node (its stop
  # answered by nothing: COMMA_HELPER_SYNCH names hang.c; its lifecycle.lock held by the running node): the loser builds nothing and hands over once the window is up.
  # selfupdate: after the replacement, the inheriting build updates itself in drill mode (velopack-drill.json, its install
  # and data under one comma-velopack-drill folder): by Restart (restart_when_ready), by a cold start, and what it skips.
  # firewall / firewall0: the released app installed, then replaced by the inheriting build carrying the released app's
  # own station bundle: with allow rules made beforehand for the released app's listening programs, as a person who
  # clicked Allow has them (firewall), and without (firewall0): what the system records, what listens where.
  # frozen: two ordinary launches; the winner, once it holds the main claim and before its window, is suspended by the
  # drill (as a machine that stalls it): the loser, a real window entry, waits its 60 s and ends with code 3.
  # fwfail: the first outbound block rule turned off before it is read back: the drill stops, nothing installed or run.
  # leakcheck / unreadable (red by design, the upload's gate): a log and a verdict carrying the canary, or a log held
  # open with no sharing while the logs are scanned: the run fails and nothing is uploaded.
  [ValidateSet("plain", "locked", "conflict", "double", "realold", "stall", "slowwin", "selfupdate", "firewall", "firewall0", "frozen", "fwfail", "leakcheck", "unreadable", "link", "drivelist")][string]$Scenario = "plain",
  [string]$OldSetup = "",
  [string]$OldVersion = ""
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Scripts = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
New-Item -ItemType Directory -Force -Path $Work | Out-Null
$Work = (Resolve-Path $Work).Path
$Logs = Join-Path $Work "logs"
New-Item -ItemType Directory -Force -Path $Logs | Out-Null

$AppId = "surf.comma.desktop.staging"
# (where Velopack itself logs: the known folder, whatever %LOCALAPPDATA% says)
$RealLocal = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
if ($Scenario -ceq "selfupdate") {
  # (drill mode: the install root and the data folder in one comma-velopack-drill folder; every program started from
  # here on, Setup and the stub included, sees this %LOCALAPPDATA%)
  $env:LOCALAPPDATA = "C:\drill\comma-velopack-drill\Local"
  New-Item -ItemType Directory -Force -Path $env:LOCALAPPDATA | Out-Null
}
$ExeName = "comma-staging.exe"
$InstallRoot = Join-Path $env:LOCALAPPDATA $AppId
$PionData = Join-Path $env:LOCALAPPDATA "Comma\$AppId\staging"
# (the app's own logs: its data folder's host\logs, as the build says data_dir=...\staging\host; the known folder's too)
$AppLogDir = @((Join-Path $PionData "host\logs"), (Join-Path $RealLocal "$AppId\logs"))
$ElectronData = Join-Path $env:APPDATA "@comma-staging"
$SideBySide = Join-Path $env:LOCALAPPDATA "Comma Pion\staging"
# (spelled in two halves: this script's own words never hold it)
$Canary = "LEAK" + "CANARY"
$WorkspaceId = "ws-drill"

$Results = [System.Collections.Generic.List[object]]::new()
# (every word this script prints or writes to the summaries passes here first)
function Redact([string]$Text) { $Text -creplace "[A-Za-z0-9_-]*$Canary[A-Za-z0-9_-]*", "<redacted>" }
function Say([string]$Text) { Write-Host (Redact $Text) }
function Verdict([string]$Step, [string]$Check, [bool]$Ok, [string]$Detail = "") {
  $Detail = Redact $Detail
  $Results.Add([ordered]@{ step = $Step; check = $Check; ok = $Ok; detail = $Detail })
  $mark = if ($Ok) { "PASS" } else { "FAIL" }
  Write-Host "[$mark] $Step :: $Check$(if ($Detail) { " ($Detail)" })"
}
. (Join-Path $PSScriptRoot "firewall.ps1")
function Section([string]$Name) { Write-Host ""; Write-Host "==== $Name" }

# A program run to its end within $Seconds with its output kept in $Logs\<name>.log: its exit code, or killed (-999).
function Run-Bounded([string]$Name, [string]$File, [string[]]$Arguments, [int]$Seconds, [hashtable]$Env = @{}) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $File
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  foreach ($a in $Arguments) { $null = $psi.ArgumentList.Add($a) }
  foreach ($k in $Env.Keys) { if ($null -eq $Env[$k]) { $null = $psi.Environment.Remove($k) } else { $psi.Environment[$k] = $Env[$k] } }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $p = [System.Diagnostics.Process]::Start($psi)
  $out = $p.StandardOutput.ReadToEndAsync()
  $err = $p.StandardError.ReadToEndAsync()
  $code = -999
  if ($p.WaitForExit($Seconds * 1000)) { $p.WaitForExit(); $code = $p.ExitCode } else { $p.Kill($true) }
  $sw.Stop()
  $text = "exit $code after $([int]$sw.ElapsedMilliseconds) ms`n--- stdout`n$($out.Result)`n--- stderr`n$($err.Result)"
  [System.IO.File]::WriteAllText((Join-Path $Logs "$Name.log"), $text)
  @{ Code = $code; Out = $out.Result; Err = $err.Result; Ms = [int]$sw.ElapsedMilliseconds }
}
function Tree-Hashes([string]$Root) {
  $h = [ordered]@{}
  if (-not (Test-Path -LiteralPath $Root)) { return $h }
  foreach ($f in Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Sort-Object FullName) {
    # (read sharing what a running program holds open, as a Drive node its daemon.log)
    # (a range a running program holds locked, as a Drive node its lifecycle.lock, is noted by its size alone)
    try {
      $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
      try { $h[$f.FullName.Substring($Root.Length)] = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($fs)) } finally { $fs.Dispose() }
    } catch [System.IO.IOException] { $h[$f.FullName.Substring($Root.Length)] = "locked, $($f.Length) bytes" }
  }
  $h
}
function Same-Hashes($A, $B) {
  if ($A.Count -ne $B.Count) { return $false }
  foreach ($k in $A.Keys) { if (-not $B.Contains($k) -or $A[$k] -ne $B[$k]) { return $false } }
  $true
}
# The install folder's entries other than current\, each with its files' total size, and the whole list of its files
# (path, size) into $Logs\install-folder-<label>.txt: what the program keeps there (Invar's %LOCALAPPDATA%\<app id>).
function Install-Listing([string]$Label) {
  $out = [ordered]@{}
  $lines = @()
  if (Test-Path -LiteralPath $InstallRoot) {
    foreach ($e in Get-ChildItem -LiteralPath $InstallRoot -Force | Sort-Object Name) {
      if ($e.PSIsContainer) {
        $files = @(Get-ChildItem -LiteralPath $e.FullName -Recurse -File -Force -ErrorAction SilentlyContinue)
        $size = ($files | Measure-Object -Sum Length).Sum
        $out["$($e.Name)\"] = "$($files.Count) files, $([long]$size) bytes"
        if ($e.Name -cne "current") { foreach ($f in $files) { $lines += "$($f.FullName.Substring($InstallRoot.Length))`t$($f.Length)" } }
      } else {
        $out[$e.Name] = "$($e.Length) bytes"
        $lines += "$($e.FullName.Substring($InstallRoot.Length))`t$($e.Length)"
      }
    }
  } else { $out["(none)"] = "the install folder is gone" }
  [System.IO.File]::WriteAllText((Join-Path $Logs "install-folder-$Label.txt"), (($lines | Sort-Object) -join "`n") + "`n")
  $Summary["install_folder_$Label"] = $out
  Say "install folder ($Label): $(($out.GetEnumerator() | ForEach-Object { "$($_.Key) [$($_.Value)]" }) -join '; ')"
}

# The Electron app's connectors folder name for a workspace (connector-runtime/index.ts `workspaceStateDirName`).
function Workspace-Dir([string]$Id) {
  $safe = ($Id -creplace '[^A-Za-z0-9._-]', '_')
  if ($safe.Length -gt 64) { $safe = $safe.Substring(0, 64) }
  $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Id))
  "$safe-$(([System.Convert]::ToHexString($sha)).ToLowerInvariant().Substring(0, 12))"
}

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class DrillWin {
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string cls, string title);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr OpenMutexW(uint access, bool inherit, string name);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
  [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
  public static int Suspend(int pid, bool resume) {
    IntPtr h = OpenProcess(0x0800, false, pid);
    if (h == IntPtr.Zero) return -1;
    int r = resume ? NtResumeProcess(h) : NtSuspendProcess(h);
    CloseHandle(h);
    return r;
  }
  [StructLayout(LayoutKind.Sequential)] public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
  [StructLayout(LayoutKind.Sequential)] public struct PROPVARIANT { public ushort vt; public ushort r1, r2, r3; public IntPtr p; public IntPtr p2; }
  [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  public interface IPropertyStore {
    // (each returns its HRESULT as it is: PreserveSig, so a failure is a value here and never a thrown COMException)
    [PreserveSig] int GetCount(out uint c); [PreserveSig] int GetAt(uint i, out PROPERTYKEY k);
    [PreserveSig] int GetValue(ref PROPERTYKEY k, out PROPVARIANT v); [PreserveSig] int SetValue(ref PROPERTYKEY k, ref PROPVARIANT v);
    [PreserveSig] int Commit();
  }
  [DllImport("shell32.dll")] public static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);
  [DllImport("ole32.dll")] public static extern int PropVariantClear(ref PROPVARIANT v);
  [DllImport("ole32.dll")] public static extern void CoTaskMemFree(IntPtr p);
  [DllImport("propsys.dll")] public static extern int PropVariantToStringAlloc(ref PROPVARIANT v, out IntPtr ppsz);
  // PKEY_AppUserModel_ID from a property store: its string, "" when VT_EMPTY, or "error <hr>".
  // (VT_LPWSTR = 31 on a window; Velopack 1.2.0 shortcuts.rs writes a 1-element VT_VECTOR|VT_LPWSTR = 4127 via
  // InitPropVariantFromStringVector, which PropVariantToStringAlloc decodes to its string)
  static string ReadAppId(IPropertyStore s) {
    PROPERTYKEY k = new PROPERTYKEY { fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), pid = 5 };
    PROPVARIANT v;
    int hr = s.GetValue(ref k, out v);
    if (hr != 0) return "error 0x" + hr.ToString("x8");
    try {
      if (v.vt == 0) return "";
      if (v.vt == 31) return Marshal.PtrToStringUni(v.p);
      if (v.vt == 4127) {
        IntPtr ppsz;
        hr = PropVariantToStringAlloc(ref v, out ppsz);
        if (hr != 0) return "error 0x" + hr.ToString("x8");
        try { return Marshal.PtrToStringUni(ppsz); } finally { CoTaskMemFree(ppsz); }
      }
      return "vt " + v.vt;
    } finally { PropVariantClear(ref v); }
  }
  // The window's PKEY_AppUserModel_ID: its string, "" when the window has none of its own (VT_EMPTY), or "error <hr>".
  public static string WindowAppId(IntPtr hwnd) {
    Guid iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
    IPropertyStore s;
    int hr = SHGetPropertyStoreForWindow(hwnd, ref iid, out s);
    if (hr != 0) return "error 0x" + hr.ToString("x8");
    try { return ReadAppId(s); } finally { Marshal.ReleaseComObject(s); }
  }
  [ComImport, Guid("00021401-0000-0000-C000-000000000046")] public class ShellLink { }
  // A shortcut's PKEY_AppUserModel_ID, as WindowAppId says it.
  public static string ShortcutAppId(string lnk) {
    object o = new ShellLink();
    try {
      ((System.Runtime.InteropServices.ComTypes.IPersistFile)o).Load(lnk, 0);
      return ReadAppId((IPropertyStore)o);
    } finally { Marshal.ReleaseComObject(o); }
  }
  public static bool MutexExists(string name) {
    IntPtr h = OpenMutexW(0x00100000, false, name);
    if (h == IntPtr.Zero) return false;
    CloseHandle(h);
    return true;
  }
}
"@

$Summary = [ordered]@{ scenario = $Scenario }

# The app as a person starts it again: ended by its pid, the Start menu's stub started (Velopack's, beside Update.exe).
function Restart-App() {
  foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -ieq (Join-Path $InstallRoot "current\$ExeName") })) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 2
  $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
}
# The shortcuts to this install a person starts it from (Desktop, Start menu with Startup, the taskbar's and Start's
# pins: where Velopack's apply sets the package's shortcutAumid), each "<path> -> <its AppUserModelID>".
function Install-Shortcuts() {
  $wsh = New-Object -ComObject WScript.Shell
  $roots = @([Environment]::GetFolderPath("Desktop"), [Environment]::GetFolderPath("Programs"), (Join-Path $env:APPDATA "Microsoft\Internet Explorer\Quick Launch\User Pinned"))
  @(foreach ($r in $roots) {
    if (Test-Path -LiteralPath $r) {
      foreach ($l in @(Get-ChildItem -LiteralPath $r -Recurse -File -Filter "*.lnk" -ErrorAction SilentlyContinue)) {
        $t = "$($wsh.CreateShortcut($l.FullName).TargetPath)"
        if ($t -and $t.StartsWith($InstallRoot + "\", [StringComparison]::OrdinalIgnoreCase)) { "$($l.FullName) -> $([DrillWin]::ShortcutAppId($l.FullName))" }
      }
    }
  })
}
function Sq-Version() { $q = Join-Path $InstallRoot "current\sq.version"; if (Test-Path -LiteralPath $q) { try { return ([xml](Get-Content -Raw -LiteralPath $q)).package.metadata.version } catch { } }; "" }
function Wait-Sq([string]$Want, [int]$Seconds) { $d = (Get-Date).AddSeconds($Seconds); while ((Get-Date) -lt $d) { if ((Sq-Version) -ceq $Want) { return $true }; Start-Sleep -Milliseconds 500 }; $false }
function Read-Running() { $f = Join-Path $PionData "running.json"; if (Test-Path -LiteralPath $f) { try { return (Get-Content -Raw -LiteralPath $f | ConvertFrom-Json) } catch { } }; $null }
function Check-Running([string]$Step, [string]$Want) {
  $d = (Get-Date).AddSeconds(90); $r = $null
  while ((Get-Date) -lt $d) { $r = Read-Running; if ($r -and "$($r.sqVersion)" -ceq $Want -and (Get-Process -Id $r.pid -ErrorAction SilentlyContinue)) { break }; Start-Sleep -Milliseconds 500 }
  $live = if ($r) { Get-Process -Id $r.pid -ErrorAction SilentlyContinue } else { $null }
  Verdict $Step "the running process says $Want (running.json: its pid runs, from current\)" ($r -and "$($r.sqVersion)" -ceq $Want -and $live -and $live.Path -ieq (Join-Path $InstallRoot "current\$ExeName") -and "$($r.exe)" -ieq $live.Path) "$(if ($r) { $r | ConvertTo-Json -Compress })"
}
# This build's station after a restart: its launcher or Node running from current\resources, and run\station.json
# written since $Since (the person's machine after 0.1.120 -> 0.1.121 had neither: the launcher exited HELD, no retry).
function Check-Station([string]$Step, [datetime]$Since, [int]$Seconds = 120) {
  $sj = Join-Path $PionData "station\run\station.json"
  $d = (Get-Date).AddSeconds($Seconds); $proc = @(); $fresh = $false
  while ((Get-Date) -lt $d) {
    # (by name under current\resources, whichever layout the build has)
    $proc = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ilike (Join-Path $InstallRoot "current\resources\*") -and $_.Name -in @("comma-station.exe", "comma-station-w.exe", "node.exe") -and $_.CreationDate -gt $Since })
    $fresh = (Test-Path -LiteralPath $sj) -and ((Get-Item -LiteralPath $sj).LastWriteTime -gt $Since)
    if ($proc.Count -and $fresh) { break }
    Start-Sleep -Seconds 1
  }
  $ok = $proc.Count -gt 0 -and $fresh
  if (-not $ok) {
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath } | ForEach-Object { "$($_.ProcessId) $($_.ExecutablePath)" })
    [System.IO.File]::WriteAllText((Join-Path $Logs "$Step-station-missing-processes.txt"), ($all -join "`n"))
    $run = Join-Path $PionData "station\run"
    if (Test-Path -LiteralPath $run) { Copy-Item -Recurse -Force -LiteralPath $run -Destination (Join-Path $Logs "$Step-station-run") }
    foreach ($l in @(Get-ChildItem -LiteralPath (Join-Path $PionData "station") -Filter "*.log" -File -ErrorAction SilentlyContinue)) { Copy-Item -LiteralPath $l.FullName -Destination (Join-Path $Logs "$Step-$($l.Name)") -Force }
  }
  Verdict $Step "this build's station runs and run\station.json is written within $Seconds s of the restart" $ok "processes: $(@($proc | ForEach-Object { "$($_.ProcessId) $($_.Name)" }) -join ', '); station.json written since: $fresh"
}
$SelfUpdate = {
  Section "7. self-update ($Scenario)"
  $Port = 18089
  $FeedSU = Join-Path $Work "feed-su"
  New-Item -ItemType Directory -Force -Path $FeedSU | Out-Null
  $SrvLogSU = Join-Path $Logs "7-feed-server.log"
  $srvSU = Start-Process -FilePath "python" -ArgumentList @("-u", "-m", "http.server", "$Port", "--bind", "127.0.0.1", "--directory", $FeedSU) -PassThru -NoNewWindow -RedirectStandardError $SrvLogSU -RedirectStandardOutput (Join-Path $Logs "7-feed-server.out.log")
  $Gets = { @(if (Test-Path -LiteralPath $SrvLogSU) { Get-Content -LiteralPath $SrvLogSU | Where-Object { $_ -match '"GET ' } | ForEach-Object { ($_ -split '"')[1] } }) }
  $DrillFile = Join-Path $PionData "velopack-drill.json"
  $Pack = { param($v) $o = Join-Path $Work "bridge-$v"; $r = Run-Bounded "7-bridge-$v" "node" @((Join-Path $Scripts "velopack-bridge.mjs"), "--app", $Program, "--version", $v, "--out", $o) 900; $a = @((Get-Content -Raw -LiteralPath (Join-Path $o "releases.staging.json") | ConvertFrom-Json).Assets | Where-Object { $_.Type -ceq "Full" })[0]; Copy-Item -LiteralPath (Join-Path $o $a.FileName) -Destination $FeedSU -Force; @{ Code = $r.Code; Asset = $a } }
  $Publish = { param($assets) [System.IO.File]::WriteAllText((Join-Path $FeedSU "releases.staging.json"), (@{ Assets = @($assets) } | ConvertTo-Json -Depth 4)) }
  $p1 = & $Pack "2.0.0-pion.1"
  & $Publish @($p1.Asset)
  [System.IO.File]::WriteAllText($DrillFile, "{`"feed`":`"http://127.0.0.1:$Port/releases.staging.json`",`"restart_when_ready`":false}`n")
  if ($Scenario -ceq "plain") {
    # (the acceptance pair: the same file under an ordinary %LOCALAPPDATA% is not drill mode: no request to the loopback feed)
    Restart-App
    Start-Sleep -Seconds 45
    Verdict "7" "plain: velopack-drill.json outside a comma-velopack-drill folder is ignored (no request to its feed)" (@(& $Gets).Count -eq 0) "requests: $((& $Gets) -join '; ')"
    Stop-Process -Id $srvSU.Id -Force -ErrorAction SilentlyContinue
    return
  }
  # (the release gate: the library loads and binds; its imports; a fresh user's session loads it too)
  # (the host's log folder: %LOCALAPPDATA%\<id>\logs as the environment says it, or as the known folder is)
  $appLogs = @(Get-ChildItem -LiteralPath (Join-Path $InstallRoot "logs"), (Join-Path $RealLocal "$AppId\logs"), $PionData -Recurse -Filter "log-*.log" -File -ErrorAction SilentlyContinue)
  $Summary["app_log_files"] = @($appLogs | ForEach-Object FullName)
  $bound = @($appLogs | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match "velopack: 14/14 bound" }).Count -gt 0
  # (the release gate is --velopack-probe below: start_role says the bound count on stderr before the host's log
  # begins, so the app's own log need not hold it; noted only)
  $Summary["app_log_says_bound"] = $bound
  $dll = Join-Path $InstallRoot "current\velopack_libc_win_x64_msvc.dll"
  $ro = Run-Bounded "7-dll-imports" "C:\Program Files\LLVM\bin\llvm-readobj.exe" @("--coff-imports", $dll) 30
  $Summary["velopack_dll_imports"] = @($ro.Out -split "`r?`n" | Where-Object { $_ -match "Name: .*\.dll" } | ForEach-Object { $_.Trim() } | Select-Object -Unique)
  Verdict "7" "gate: the library's imports are read" ($ro.Code -eq 0) ($Summary["velopack_dll_imports"] -join ", ")
  try {
    $pw = "Dr1ll-" + [guid]::NewGuid().ToString("N").Substring(0, 12) + "!"
    $sec = ConvertTo-SecureString $pw -AsPlainText -Force
    $null = New-LocalUser -Name "commadrill" -Password $sec -ErrorAction Stop
    $cred = [pscredential]::new("$env:COMPUTERNAME\commadrill", $sec)
    $po = "C:\Users\Public\velopack-probe.txt"
    $pp = Start-Process -FilePath (Join-Path $InstallRoot "current\$ExeName") -ArgumentList "--velopack-probe" -Credential $cred -LoadUserProfile -RedirectStandardOutput $po -PassThru -WorkingDirectory "C:\Users\Public"
    $null = $pp.Handle; $null = $pp.WaitForExit(60000)
    $said = if (Test-Path -LiteralPath $po) { Get-Content -Raw -LiteralPath $po } else { "" }
    Verdict "7" "gate: --velopack-probe in a fresh user's session binds 14/14 and exits 0" ($pp.HasExited -and $pp.ExitCode -eq 0 -and $said -match "14/14 bound") "exit $(if ($pp.HasExited) { $pp.ExitCode } else { 'running' }): $($said.Trim())"
  } catch { Verdict "7" "gate: --velopack-probe in a fresh user's session" $false "could not run as a fresh user: $($_.Exception.Message)" }

  # ---- 4e hop 1: Restart (restart_when_ready), 2.0.0-pion.1 -> 2.0.0-pion.2, with the real exit watched
  $p2 = & $Pack "2.0.0-pion.2"
  & $Publish @($p1.Asset, $p2.Asset)
  [System.IO.File]::WriteAllText($DrillFile, "{`"feed`":`"http://127.0.0.1:$Port/releases.staging.json`",`"restart_when_ready`":true}`n")
  Restart-App
  $r0 = $null; $d = (Get-Date).AddSeconds(60)
  while ((Get-Date) -lt $d) { $r0 = Read-Running; if ($r0 -and (Get-Process -Id $r0.pid -ErrorAction SilentlyContinue)) { break }; Start-Sleep -Milliseconds 200 }
  $startPid = if ($r0) { [int]$r0.pid } else { 0 }
  $sw = [System.Diagnostics.Stopwatch]::StartNew(); $pidGoneAt = $null; $sqAt = $null; $updAfterGone = $false
  while ($sw.Elapsed.TotalSeconds -lt 180 -and -not $sqAt) {
    if (-not $pidGoneAt -and -not (Get-Process -Id $startPid -ErrorAction SilentlyContinue)) { $pidGoneAt = $sw.ElapsedMilliseconds }
    if ($pidGoneAt -and @(Get-Process -Name "Update" -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq (Join-Path $InstallRoot "Update.exe") }).Count) { $updAfterGone = $true }
    if ((Sq-Version) -ceq "2.0.0-pion.2") { $sqAt = $sw.ElapsedMilliseconds }
    Start-Sleep -Milliseconds 100
  }
  Verdict "4e" "hop 1 (Restart): current\sq.version becomes 2.0.0-pion.2" ([bool]$sqAt) "after $sqAt ms; requests: $((& $Gets) -join '; ')"
  Verdict "4e" "hop 1: the starting pid ($startPid) is gone before current\ changes, Update.exe alive after it" ($pidGoneAt -and $sqAt -and $pidGoneAt -le $sqAt -and $updAfterGone) "pid gone at $pidGoneAt ms, sq at $sqAt ms, Update.exe seen after: $updAfterGone"
  Check-Running "4e" "2.0.0-pion.2"
  # ---- 4e hop 2: a cold start applies a ready candidate, 2.0.0-pion.2 -> 2.0.0-pion.3
  # (no restart wanted from here on: written before the newer package is in the feed)
  [System.IO.File]::WriteAllText($DrillFile, "{`"feed`":`"http://127.0.0.1:$Port/releases.staging.json`",`"restart_when_ready`":false}`n")
  Restart-App
  Start-Sleep -Seconds 10
  $p3 = & $Pack "2.0.0-pion.3"
  & $Publish @($p1.Asset, $p2.Asset, $p3.Asset)
  Restart-App
  $ledger = Join-Path $PionData "velopack-candidate.drill.json"
  $d = (Get-Date).AddSeconds(180); $lj = $null
  while ((Get-Date) -lt $d) { if (Test-Path -LiteralPath $ledger) { try { $lj = Get-Content -Raw -LiteralPath $ledger | ConvertFrom-Json } catch { } }; if ($lj -and "$($lj.state)" -ceq "ready" -and "$($lj.version)" -ceq "2.0.0-pion.3") { break }; Start-Sleep -Milliseconds 500 }
  Verdict "4e" "hop 2: the candidate 2.0.0-pion.3 is ready, the app not restarted for it" ($lj -and "$($lj.state)" -ceq "ready" -and "$($lj.version)" -ceq "2.0.0-pion.3" -and (Sq-Version) -ceq "2.0.0-pion.2") "$(if ($lj) { $lj | ConvertTo-Json -Compress -Depth 4 })"
  Restart-App
  $hop2At = Get-Date
  Verdict "4e" "hop 2 (cold start): current\sq.version becomes 2.0.0-pion.3" (Wait-Sq "2.0.0-pion.3" 180) "now '$(Sq-Version)'"
  Check-Station "4e-hop2" $hop2At
  Check-Running "4e" "2.0.0-pion.3"
  # ---- 4f: a higher Electron-series version of the same id, and another id's asset, skipped; the pion Full chosen.
  # 4g: an ordinary quit with that candidate ready leaves the version as it is.
  $p4 = & $Pack "2.0.0-pion.4"
  $elec = $p4.Asset.PSObject.Copy(); $elec.Version = "2.1.0-staging.1"; $elec.FileName = "surf.comma.desktop.staging-2.1.0-staging.1-staging-full.nupkg"
  $prod = $p4.Asset.PSObject.Copy(); $prod.PackageId = "surf.comma.desktop"; $prod.Version = "3.0.0-pion.1"; $prod.FileName = "surf.comma.desktop-3.0.0-pion.1-staging-full.nupkg"
  & $Publish @($p1.Asset, $p2.Asset, $p3.Asset, $elec, $prod, $p4.Asset)
  $before = @(& $Gets).Count
  Restart-App
  $d = (Get-Date).AddSeconds(180); $lj = $null
  while ((Get-Date) -lt $d) { try { $lj = Get-Content -Raw -LiteralPath $ledger | ConvertFrom-Json } catch { }; if ($lj -and "$($lj.state)" -ceq "ready" -and "$($lj.version)" -ceq "2.0.0-pion.4") { break }; Start-Sleep -Milliseconds 500 }
  $new = @(& $Gets | Select-Object -Skip $before)
  Verdict "4f" "the pion Full is chosen; the Electron-series version and the other id's asset are not fetched" ($lj -and "$($lj.version)" -ceq "2.0.0-pion.4" -and -not @($new | Where-Object { $_ -match "2\.1\.0-staging\.1|surf\.comma\.desktop-3\.0\.0" }).Count) "requests: $($new -join '; ')"
  $run = Read-Running
  if ($run) { $pp2 = Get-Process -Id $run.pid -ErrorAction SilentlyContinue; if ($pp2) { $null = $pp2.CloseMainWindow(); $null = $pp2.WaitForExit(20000) } }
  Start-Sleep -Seconds 5
  Verdict "4g" "an ordinary quit with a candidate ready leaves current\ at 2.0.0-pion.3" ((Sq-Version) -ceq "2.0.0-pion.3") "now '$(Sq-Version)'"
  # (the station held: the previous station's run\station.lock still held 10 s after the app ended, as a slow
  # station's shutdown holds it; the new launcher must still come up once it is let go)
  $lockPath = Join-Path $PionData "station\run\station.lock"
  # (the app ended by its pid, and its station let to end by itself first: how long it outlives the app is noted; the
  # drill then takes the lock, as a slower one would still hold it)
  foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -ieq (Join-Path $InstallRoot "current\$ExeName") })) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  $endSw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($endSw.Elapsed.TotalSeconds -lt 90 -and @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ilike (Join-Path $InstallRoot "current\resources\*") -and $_.Name -in @("comma-station.exe", "comma-station-w.exe", "node.exe") }).Count) { Start-Sleep -Milliseconds 500 }
  $Summary["station_outlives_app_s"] = [int]$endSw.Elapsed.TotalSeconds
  # (A: a real station launcher from another unpacked copy of the station, on the same data directory, holding its lock;
  # a connection file of the real shape in it, hashed through B's retries; A ended after 20 s)
  $ACopy = Join-Path $Work "station-a"
  if (-not (Test-Path -LiteralPath $ACopy)) { Copy-Item -Recurse -Force -LiteralPath $Bundle -Destination $ACopy }
  $AData = Join-Path $PionData "station"
  $inst = Join-Path $AData "connector\instances"
  New-Item -ItemType Directory -Force -Path $inst | Out-Null
  $AConf = Join-Path $inst "ws-drill-a.json"
  $aJson = '{"comma":{"workspace_id":"ws-drill-a"},"connector":{"alias":"comma","connector_token":"tok-drill-a","name":"This computer","reconnect":true,"root":"C:\\drill-root","scope":"","device":true,"device_state_root":"C:\\drill-state","workspace_id":"ws-drill-a","server":"https://salix-staging.comma.surf"},"electron":{"local_file_index_root":"C:\\drill-index","bin_dir":"","env":{}}}'
  [System.IO.File]::WriteAllText((Join-Path $Work "a-conf.json"), $aJson)
  [System.IO.File]::WriteAllText($AConf, $aJson)
  $aLauncher = Join-Path $ACopy "mesh\target\release\comma-station.exe"
  Block-Outbound @($aLauncher, (Join-Path $ACopy "node\node.exe"))
  $A = Start-Process -FilePath $aLauncher -ArgumentList @("run", "--app", $ACopy, "--data", $AData) -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $Logs "4g-station-a.out.log") -RedirectStandardError (Join-Path $Logs "4g-station-a.err.log")
  $d = (Get-Date).AddSeconds(30); $aHolds = $false
  # (asked through the launcher's own status, never by touching the lock: a probe that takes it even for a moment
  # makes a starting launcher see another station and leave)
  $aSaid = ""
  while (-not $aHolds -and (Get-Date) -lt $d -and -not $A.HasExited) {
    $q = Run-Bounded "4g-station-a-status" $aLauncher @("status", "--data", $AData) 15
    $aSaid = ($q.Out -split "`r?`n" | Select-Object -First 3) -join " | "
    $aHolds = $q.Code -eq 0 -and $q.Out -match "pid $($A.Id)\b|pid\s*$($A.Id)\b"
    if (-not $aHolds) { Start-Sleep -Milliseconds 500 }
  }
  Verdict "4g" "held: a real station launcher (A) holds run\station.lock" $aHolds "A pid $($A.Id), exited: $($A.HasExited); its status: $aSaid; the previous station ended $($Summary['station_outlives_app_s']) s after the app was killed"
  # Earlier hops can leave retry lines in the same log that B appends to.
  $StationRetries = {
    Get-ChildItem -LiteralPath $AppLogDir -Filter "log-*.log" -File -ErrorAction SilentlyContinue |
      Select-String -Pattern "station:.*trying again" -ErrorAction SilentlyContinue
  }
  $priorRetries = @(& $StationRetries).Count
  $heldAt = Get-Date
  $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
  $null = Wait-Sq "2.0.0-pion.4" 60
  # (B's first start retires the connection files it finds (retire_leftovers, main's own, for another PR): the one placed
  # before B is noted only; the one whose hash counts is placed once B says it tries again)
  $d = (Get-Date).AddSeconds(40); $retrying = $false
  while (-not $retrying -and (Get-Date) -lt $d) {
    $retrying = @(& $StationRetries).Count -gt $priorRetries
    if (-not $retrying) { Start-Sleep -Milliseconds 500 }
  }
  $Summary["held_preplaced_config_survives_first_start"] = Test-Path -LiteralPath $AConf
  $AConf2 = Join-Path $inst "ws-drill-a2.json"
  [System.IO.File]::WriteAllText($AConf2, [System.IO.File]::ReadAllText((Join-Path $Work "a-conf.json")))
  $AHash2 = (Get-FileHash -LiteralPath $AConf2 -Algorithm SHA256).Hash
  $hashes = @(); $t0 = Get-Date
  while (((Get-Date) - $t0).TotalSeconds -lt 15) { $hashes += $(if (Test-Path -LiteralPath $AConf2) { (Get-FileHash -LiteralPath $AConf2 -Algorithm SHA256).Hash } else { "gone" }); Start-Sleep -Seconds 1 }
  Verdict "4g" "held: B says it tries again (station: … trying again)" $retrying
  Verdict "4g" "held: A's connection file placed after B's first try is unchanged through B's retries" (@($hashes | Where-Object { $_ -ne $AHash2 }).Count -eq 0) "$($hashes.Count) reads; the file placed before B's start survived it: $($Summary['held_preplaced_config_survives_first_start'])"
  # (A ends, as the other Comma's station does: the launcher and its Node)
  $aReleasedAt = Get-Date
  $null = & taskkill /PID $A.Id /T /F 2>&1
  Remove-Item -Force -LiteralPath $AConf, $AConf2 -ErrorAction SilentlyContinue
  Check-Station "4g-held" $heldAt 120
  # (the times the review asks for, from B's start: A let go, B's station up (its process, station.json), the app's
  # station: lines with their own clock)
  $sjF = Join-Path $PionData "station\run\station.json"
  $bUp = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ilike (Join-Path $InstallRoot "current\resources\*") -and $_.Name -eq "comma-station.exe" -and $_.CreationDate -gt $heldAt } | Sort-Object CreationDate | Select-Object -First 1)
  $Summary["held_times_s_from_b_start"] = [ordered]@{
    a_released = [math]::Round(($aReleasedAt - $heldAt).TotalSeconds, 1)
    b_station_process = $(if ($bUp) { [math]::Round(($bUp.CreationDate - $heldAt).TotalSeconds, 1) } else { $null })
    b_station_json = $(if (Test-Path -LiteralPath $sjF) { [math]::Round(((Get-Item -LiteralPath $sjF).LastWriteTime - $heldAt).TotalSeconds, 1) } else { $null })
  }
  $Summary["held_app_station_lines"] = @(Get-ChildItem -LiteralPath $AppLogDir -Filter "log-*.log" -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match "station:|quit:" } | Select-Object -Last 30)
  Say "held times: $($Summary['held_times_s_from_b_start'] | ConvertTo-Json -Compress) (B started $($heldAt.ToString('HH:mm:ss.fff')))"
  Say "held app lines: $($Summary['held_app_station_lines'] -join ' || ')"
  # (that station answers: its loopback port takes a connection, and its launcher's status says it runs)
  $tcpOk = $false; try { $c = [System.Net.Sockets.TcpClient]::new(); $c.Connect("127.0.0.1", 4760); $tcpOk = $c.Connected; $c.Dispose() } catch { }
  $launcher = @(Get-ChildItem -LiteralPath (Join-Path $InstallRoot "current\resources") -Recurse -Filter "comma-station.exe" -File -ErrorAction SilentlyContinue)[0]
  $st = if ($launcher) { Run-Bounded "4g-station-status" $launcher.FullName @("status", "--data", (Join-Path $PionData "station")) 30 } else { @{ Code = -1; Out = "no launcher" } }
  Verdict "4g" "held: once let go, this build's station answers (127.0.0.1:4760 and its status)" ($tcpOk -and $st.Code -eq 0) "tcp $tcpOk; status exit $($st.Code): $(($st.Out -split "`r?`n" | Select-Object -First 3) -join ' | ')"
  $slog = @(Get-ChildItem -LiteralPath (Join-Path $PionData "station") -Recurse -Filter "station*.log" -File -ErrorAction SilentlyContinue)
  $Summary["station_logs"] = @($slog | ForEach-Object FullName)
  $Summary["station_log_retries"] = @($slog | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match "(?i)held|trying again|retry" } | Select-Object -First 20)
  foreach ($l in $slog) { Copy-Item -LiteralPath $l.FullName -Destination (Join-Path $Logs "4g-$($l.Name)") -Force }
  Verdict "4g" "held: station.log says the launcher found it HELD" (@($slog | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match "(?i)held|另一个 Comma station" }).Count -gt 0) "logs: $(@($slog | ForEach-Object FullName) -join ', ')"
  # ---- the staged file across two checks in a row (a package whose bytes never verify: each check fetches it again)
  #  S1: an old, longer staged file that can be emptied: each package GET starts from 0, the file never grows past one
  #      package. S2: one that cannot be emptied (write denied): no package GET at all, the file as it was.
  $p5 = & $Pack "2.0.0-pion.5"
  $bad = $p5.Asset.PSObject.Copy(); $bad.SHA256 = ("0" * 64); $bad.SHA1 = ("0" * 40)
  & $Publish @($p1.Asset, $p2.Asset, $p3.Asset, $p4.Asset, $bad)
  $Staged = Join-Path $PionData "velopack-staging\$($p5.Asset.FileName)"
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Staged) | Out-Null
  $junk = [byte[]]::new(5MB); [System.Random]::new(7).NextBytes($junk)
  [System.IO.File]::WriteAllBytes($Staged, $junk)
  $size5 = [long]$p5.Asset.Size
  $lens = @(); $gets5 = @()
  foreach ($i in 1, 2) {
    $b0 = @(& $Gets | Where-Object { $_ -match [regex]::Escape($p5.Asset.FileName) }).Count
    Restart-App; Start-Sleep -Seconds 45
    $gets5 += @(& $Gets | Where-Object { $_ -match [regex]::Escape($p5.Asset.FileName) }).Count - $b0
    $lens += $(if (Test-Path -LiteralPath $Staged) { (Get-Item -LiteralPath $Staged).Length } else { -1 })
  }
  Verdict "7" "staged S1: two checks each fetch the package from 0, the staged file never past one package" ((@($gets5 | Where-Object { $_ -ge 1 }).Count -eq 2) -and (@($lens | Where-Object { $_ -gt $size5 }).Count -eq 0)) "package GETs per check: $($gets5 -join ', '); staged length after each: $($lens -join ', ') (package $size5, old file 5242880)"
  # (the app ended first: nothing of its holds the staged file while the drill writes it)
  foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -ieq (Join-Path $InstallRoot "current\$ExeName") })) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 3
  # (a file another process still had open when it was deleted stays "delete pending" a moment: tried again)
  $wrote = $false; $why = ""; $d = (Get-Date).AddSeconds(60)
  while (-not $wrote -and (Get-Date) -lt $d) { try { [System.IO.File]::WriteAllBytes($Staged, $junk); $wrote = $true } catch { $why = $_.Exception.Message; Start-Sleep -Seconds 2 } }
  if (-not $wrote) {
    $holders = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -like "*$AppId*" } | ForEach-Object { "$($_.ProcessId) $($_.ExecutablePath)" })
    throw "S2: the staged file could not be written for 60 s ($why); processes of the app: $($holders -join '; '); acl: $((& icacls $Staged) -join ' ')"
  }
  $null = & icacls $Staged /deny "*S-1-1-0:(WD,AD,WA,WEA,DE)" 2>&1
  $h0 = (Get-FileHash -LiteralPath $Staged -Algorithm SHA256).Hash
  $gets5 = @()
  foreach ($i in 1, 2) {
    $b0 = @(& $Gets | Where-Object { $_ -match [regex]::Escape($p5.Asset.FileName) }).Count
    Restart-App; Start-Sleep -Seconds 45
    $gets5 += @(& $Gets | Where-Object { $_ -match [regex]::Escape($p5.Asset.FileName) }).Count - $b0
  }
  $h1 = (Get-FileHash -LiteralPath $Staged -Algorithm SHA256).Hash
  Verdict "7" "staged S2: a staged file that cannot be emptied: no package GET in two checks, the file as it was" ((@($gets5 | Where-Object { $_ -ne 0 }).Count -eq 0) -and $h0 -eq $h1) "package GETs per check: $($gets5 -join ', '); unchanged: $($h0 -eq $h1)"
  $null = & icacls $Staged /remove:d "*S-1-1-0" 2>&1
  Copy-Item -LiteralPath $ledger -Destination (Join-Path $Logs "velopack-candidate.drill.json") -Force -ErrorAction SilentlyContinue
  # (both hops' logs together: Velopack's, and the app's host log from the known folder)
  foreach ($l in @(Get-ChildItem -LiteralPath (Join-Path $RealLocal "velopack") -Filter "*.log" -File -ErrorAction SilentlyContinue)) { Copy-Item -LiteralPath $l.FullName -Destination (Join-Path $Logs "7-velopack-$($l.Name)") -Force }
  foreach ($l in @(Get-ChildItem -LiteralPath ($AppLogDir + @(Join-Path $InstallRoot "logs")) -Filter "*.log" -File -ErrorAction SilentlyContinue)) { Copy-Item -LiteralPath $l.FullName -Destination (Join-Path $Logs "7-app-$($l.Name)") -Force }
  Stop-Process -Id $srvSU.Id -Force -ErrorAction SilentlyContinue
}

$NewPid = 0
$FwStopped = $false
try {
  # ---- 0. Before anything is built or installed: whatever will run from the install folder reaches no server --------
  Section "0. outbound blocked"
  if ($Scenario -cin @("leakcheck", "unreadable")) {
    # (the upload's own gate, shown red: a log and a verdict carrying the canary, or a log that cannot be read)
    if ($Scenario -ceq "leakcheck") {
      [System.IO.File]::WriteAllText((Join-Path $Logs "leak.log"), "a line with tok-$Canary-drill-0001`n")
      Verdict "0" "leakcheck: a verdict whose detail carries the canary is printed redacted" $true "tok-$Canary-drill-0001"
    } else {
      $Held = [System.IO.File]::Open((Join-Path $Logs "held.log"), "Create", "ReadWrite", "None")
    }
    throw "$($Scenario): the drill stops here, its logs to be judged"
  }
  $res = "current\resources"
  $BlockFirst = @((Join-Path $InstallRoot "Update.exe"), (Join-Path $InstallRoot $ExeName), (Join-Path $InstallRoot "current\$ExeName")) + @(
    "native\win32\x64\synch.exe", "native\win32\x64\cua-driver.exe", "native\win32\x64\native\windows\cua-driver.exe",
    "native\station\mesh\target\release\comma-station.exe", "native\station\mesh\target\release\comma-station-w.exe",
    "native\station\node\node.exe", "native\station\station\comma-runner.exe", "native\station\station\comma-desktop-screen.exe",
    "mesh\target\release\comma-station.exe", "mesh\target\release\comma-station-w.exe", "node\node.exe"
  ).ForEach({ Join-Path $InstallRoot "$res\$_" })
  try {
    Block-Outbound $BlockFirst -Break:($Scenario -ceq "fwfail")
  } catch {
    if ($Scenario -cne "fwfail") { throw }
    $FwStopped = $true
    Verdict "0" "fwfail: a block rule not in effect stops the drill" $true $_.Exception.Message
    Verdict "0" "fwfail: nothing was installed and nothing runs from the install folder" (-not (Test-Path -LiteralPath $InstallRoot) -and -not @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) }).Count)
    throw "fwfail: stopped before anything was installed, as it must"
  }
  if ($Scenario -ceq "fwfail") { throw "fwfail: a rule turned off was not seen: the drill would have gone on" }
  Verdict "0" "outbound connections of every program the install folder will hold are blocked, each rule read back" $true "$($BlockFirst.Count) rules"

  # ---- 1. The inheriting build, packed (and built) here ----------------------------------------------------------
  Section "1. inheriting build"
  $Dist = Join-Path $Work "dist-inherit"
  # (built at the version 4c installs it as, so the program's version resource and build.json say what sq.version says)
  $FirstHop = "2.0.0-pion.1"
  $env:COMMA_FEED_BASE = ""
  $pkg = Run-Bounded "1-package-win-inherit" "pwsh" @("-NoProfile", "-File", (Join-Path $Scripts "package-win.ps1"), "-OutDir", $Dist, "-Identity", "inherit", "-Channel", "staging", "-Version", $FirstHop, "-DrillOnly") 2400
  Verdict "1" "package-win.ps1 -Identity inherit exits 0" ($pkg.Code -eq 0) "exit $($pkg.Code), $($pkg.Ms) ms"
  $Program = ""
  foreach ($l in ($pkg.Out -split "`r?`n")) { if ($l.StartsWith("program_folder ")) { $Program = $l.Substring(15).Trim() } }
  Verdict "1" "it names the program folder" ([bool]$Program -and (Test-Path -LiteralPath (Join-Path $Program $ExeName))) $Program
  if (-not $Program) { throw "no program folder: the rest of the drill needs it" }
  $id = Run-Bounded "1-build-identity" (Join-Path $Program $ExeName) @("--build-identity") 5 @{ LOCALAPPDATA = (Join-Path $Work "id-home"); APPDATA = (Join-Path $Work "id-home"); USERPROFILE = (Join-Path $Work "id-home") }
  Verdict "1" "the program says app_id=$AppId" ($id.Out -cmatch "(?m)^app_id=surf\.comma\.desktop\.staging\r?$") (($id.Out -split "`r?`n") -join " | ")
  # (as package-win.ps1 packs an inheriting program: its data, the shaders' cache with it, under INVAR_DATA_DIR, and no INVAR_SHADERS keeping them apart)
  Verdict "1" "its data is under %LOCALAPPDATA%\Comma\$AppId\staging\host, no shaders= apart" (($id.Out -cmatch ("(?m)^" + [regex]::Escape("data_dir=%LOCALAPPDATA%\Comma\$AppId\staging\host") + "\r?$")) -and -not ($id.Out -cmatch "(?m)^shaders=")) (($id.Out -split "`r?`n") -join " | ")
  $bj = Get-Content -Raw -LiteralPath (Join-Path $Program "resources\build.json") | ConvertFrom-Json
  Verdict "1" "build.json identity is inherit, feedBase empty" (($bj.identity -ceq "inherit") -and ($bj.feedBase -ceq "") -and ($bj.channel -ceq "staging")) "identity=$($bj.identity) channel=$($bj.channel) feedBase='$($bj.feedBase)'"
  Verdict "1" "it carries synch.exe (the Drive daemon the takeover stops)" (Test-Path -LiteralPath (Join-Path $Program "resources\native\win32\x64\synch.exe"))
  $extra = @(Get-ChildItem -LiteralPath $Dist -File | Where-Object { ($_.Name -like "*.zip" -and $_.Name -notlike "velopack_libc_*.zip") -or $_.Name -like "*Setup*.exe" })
  Verdict "1" "no zip and no Setup" ($extra.Count -eq 0) (($extra | ForEach-Object Name) -join ", ")

  # ---- 2. A side-by-side program refused --------------------------------------------------------------------------
  Section "2. wrong identity refused"
  $Wrong = Join-Path $Work "dist-wrong"
  $w = Run-Bounded "2-package-win-wrong" "pwsh" @("-NoProfile", "-File", (Join-Path $Scripts "package-win.ps1"), "-OutDir", $Wrong, "-Identity", "inherit", "-Channel", "staging", "-DrillOnly", "-Exe", $OwnExe) 300
  Verdict "2" "package-win.ps1 -Identity inherit -Exe <own program> exits non-zero" ($w.Code -ne 0 -and $w.Code -ne -999) "exit $($w.Code)"
  Verdict "2" "it says the program is 'surf.comma.desktop.pion'" (("$($w.Out)`n$($w.Err)") -cmatch [regex]::Escape("says it is 'surf.comma.desktop.pion'"))
  $wb = Join-Path $Wrong "build.json"
  $wrote = (Test-Path -LiteralPath $wb) -and ((Get-Content -Raw -LiteralPath $wb) -match '"identity":\s*"inherit"')
  Verdict "2" "no build.json saying inherit was written" (-not $wrote)

  # ---- 3. Velopack's hooks --------------------------------------------------------------------------------------
  Section "3. hooks"
  foreach ($hook in @("install", "updated", "obsolete", "uninstall")) {
    $home3 = Join-Path $Work "hook-home-$hook"
    New-Item -ItemType Directory -Force -Path $home3 | Out-Null
    $r = Run-Bounded "3-hook-$hook" (Join-Path $Program $ExeName) @("--veloapp-$hook", "1.0.0") 5 @{ LOCALAPPDATA = $home3; APPDATA = $home3; USERPROFILE = $home3 }
    $left = @(Get-ChildItem -LiteralPath $home3 -Force -Recurse)
    Verdict "3" "--veloapp-$hook ends within 5 s with 0 and writes nothing" (($r.Code -eq 0) -and ($r.Ms -lt 5000) -and ($left.Count -eq 0)) "exit $($r.Code), $($r.Ms) ms, $($left.Count) entries written"
  }

  # ---- 4a. The installed Electron app's stand-in, a real Velopack install ----------------------------------------
  Section "4a. the installed Electron app"
  if (Test-Path -LiteralPath $InstallRoot) { throw "$InstallRoot exists before the drill: not a fresh runner" }
  $sq = Join-Path $InstallRoot "current\sq.version"
  # (whatever runs from the install folder reaches no server for the whole drill: the made-up sign-in is never sent, and
  # the released app never reads the real update feed: step 0's rules, read back again here)
  Block-Outbound $BlockFirst
  $Released = $Scenario -cin @("realold", "firewall", "firewall0", "selfupdate")
  if ($Released) {
    $sig = Get-AuthenticodeSignature -LiteralPath $OldSetup
    $Summary["old_setup"] = [ordered]@{ file = (Split-Path -Leaf $OldSetup); sha256 = (Get-FileHash -LiteralPath $OldSetup -Algorithm SHA256).Hash; bytes = (Get-Item -LiteralPath $OldSetup).Length; signature = "$($sig.Status)"; signer = $(if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { "" }) }
    # (its hash is what the drill vouches for; its Authenticode state is noted as it is: staging builds may be unsigned)
    Verdict "4a" "the released installer is read and its SHA-256 noted" ([bool]$Summary["old_setup"].sha256) ($Summary["old_setup"] | ConvertTo-Json -Compress)
    $oldArgs = @("--silent")
    if ($Scenario -ceq "selfupdate") { $oldArgs += @("--installto", $InstallRoot) }
    $si = Run-Bounded "4a-setup" $OldSetup $oldArgs 600
    Verdict "4a" "the released Setup.exe --silent exits 0" ($si.Code -eq 0) "exit $($si.Code), $($si.Ms) ms"
    # (Setup starts the app once it is in: ended here, its start noted, so the drill starts it with the loopback feed)
    Start-Sleep -Seconds 10
    $started = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $Summary["old_app_started_by_setup"] = $started.Count
    foreach ($p in $started) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 3
    $ver = if (Test-Path -LiteralPath $sq) { ([xml](Get-Content -Raw -LiteralPath $sq)).package.metadata.version } else { "" }
    Verdict "4a" "the released app $OldVersion is installed" ($ver -ceq $OldVersion) "version '$ver'"
  } else {
  $OldDir = Join-Path $Work "old-app"
  New-Item -ItemType Directory -Force -Path $OldDir | Out-Null
  $cc = Run-Bounded "4a-clang" $env:CC @("-O2", "-o", (Join-Path $OldDir $ExeName), (Join-Path $PSScriptRoot "old-app.c")) 120
  Verdict "4a" "the stand-in builds" ($cc.Code -eq 0) "exit $($cc.Code)"
  $OldOut = Join-Path $Work "old-releases"
  $vp = Run-Bounded "4a-vpk-pack" "vpk" @("--skip-updates", "pack", "--packId", $AppId, "--packTitle", "Comma Staging", "--packVersion", "0.0.1", "--channel", "staging", "--packDir", $OldDir, "--mainExe", $ExeName, "--outputDir", $OldOut) 600
  Verdict "4a" "vpk packs $AppId 0.0.1" ($vp.Code -eq 0) "exit $($vp.Code)"
  $setup = @(Get-ChildItem -LiteralPath $OldOut -File -Filter "*Setup.exe")
  Verdict "4a" "vpk made a Setup.exe" ($setup.Count -eq 1) (($setup | ForEach-Object Name) -join ", ")
  $setupArgs = @("--silent")
  if ($Scenario -ceq "selfupdate") { $setupArgs += @("--installto", $InstallRoot) }
  $si = Run-Bounded "4a-setup" $setup[0].FullName $setupArgs 300
  Verdict "4a" "Setup.exe --silent exits 0" ($si.Code -eq 0) "exit $($si.Code)"
  $okInstall = (Test-Path -LiteralPath (Join-Path $InstallRoot "Update.exe")) -and (Test-Path -LiteralPath (Join-Path $InstallRoot "current\$ExeName")) -and (Test-Path -LiteralPath $sq)
  $ver = if (Test-Path -LiteralPath $sq) { ([xml](Get-Content -Raw -LiteralPath $sq)).package.metadata.version } else { "" }
  Verdict "4a" "Update.exe, current\$ExeName and sq.version 0.0.1 are installed" ($okInstall -and $ver -ceq "0.0.1") "version '$ver'"
  }

  # ---- 4b. The Electron app's data, written by the real Electron ---------------------------------------------------
  Section "4b. Electron's data"
  New-Item -ItemType Directory -Force -Path $ElectronData | Out-Null
  foreach ($mode in @("write", "verify")) {
    $res = Join-Path $Work "electron-seed-$mode.json"
    $e = Run-Bounded "4b-electron-$mode" $ElectronExe @($SeedBundle) 180 @{ DRILL_MODE = $mode; DRILL_USER_DATA = $ElectronData; DRILL_RESULT = $res; ELECTRON_RUN_AS_NODE = $null }
    $j = if (Test-Path -LiteralPath $res) { Get-Content -Raw -LiteralPath $res | ConvertFrom-Json } else { $null }
    $detail = if ($j) { ($j | ConvertTo-Json -Compress) } else { "no result file, exit $($e.Code)" }
    Verdict "4b" "Electron's SecureSessionStore ($mode) reads back the account" ($e.Code -eq 0 -and $j -and $j.ok -eq $true) $detail
  }
  $ls = Join-Path $ElectronData "Local State"
  $lsOk = $false
  if (Test-Path -LiteralPath $ls) {
    $key = (Get-Content -Raw -LiteralPath $ls | ConvertFrom-Json).os_crypt.encrypted_key
    $lsOk = [bool]$key -and ([System.Text.Encoding]::ASCII.GetString([System.Convert]::FromBase64String($key), 0, 5) -ceq "DPAPI")
  }
  Verdict "4b" "Local State has a DPAPI-sealed os_crypt key" $lsOk
  $bin = Join-Path $ElectronData "secure-session.bin"
  $binOk = (Test-Path -LiteralPath $bin) -and ([System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($bin), 0, 3) -ceq "v10")
  Verdict "4b" "secure-session.bin is a v10 envelope" $binOk
  # (the connectors' device ids and the station's and Drive's folders, as connector-runtime writes them)
  $WsDir = Workspace-Dir $WorkspaceId
  New-Item -ItemType Directory -Force -Path (Join-Path $ElectronData "connectors\$WsDir") | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $ElectronData "connectors\$WsDir\device.json"), "{`"deviceId`":`"dev-drill`"}`n")
  New-Item -ItemType Directory -Force -Path (Join-Path $ElectronData "station") | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $ElectronData "station\marker.txt"), "station`n")
  # (the Electron app's connection files in its station's instances directory, and the static connector's, kept)
  $einst = Join-Path $ElectronData "station\connector\instances"
  New-Item -ItemType Directory -Force -Path $einst | Out-Null
  foreach ($f in @("ws_1-0123456789ab.json", "ws_1-0123456789ab.json.status.json", "static.json")) { [System.IO.File]::WriteAllText((Join-Path $einst $f), "{}`n") }
  # (the Electron app's Drive node, a real one: the bundled synch, offline, a delegate of a made-up zone, publishing a
  # folder with one known file, its daemon left running as the Electron app leaves it)
  $Synch = $env:COMMA_SYNCH_BIN
  $OriginOld = ""
  # (the released app runs its own Drive node when signed in; with the made-up account offline it has none here)
  $DriveNode = -not $Released
  if ($DriveNode) {
  $SyOld = Join-Path $ElectronData "synchronicity"
  $DriveSrc = Join-Path $Work "drive-source"
  New-Item -ItemType Directory -Force -Path $DriveSrc | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $DriveSrc "known.txt"), "drill known file`n")
  # (no membership domain: the device key is its identity, origin key:<nk>, and it needs no DNS)
  $sy = @(
    @("init"),
    @("daemon", "start", "--offline"),
    @("source", "add", "drive", $DriveSrc),
    @("source", "scan", "drive")
  )
  $i = 0
  $syOk = $true
  foreach ($a in $sy) {
    $i++
    $r = Run-Bounded "4b-synch-$i-$($a[0])" $Synch (@("--data-dir", $SyOld) + $a) 60
    if ($r.Code -ne 0) { $syOk = $false; Say "synch $($a -join ' '): exit $($r.Code): $($r.Err.Trim())" }
  }
  $idOld = Run-Bounded "4b-synch-id" $Synch @("--data-dir", $SyOld, "id") 30
  $lsOld = Run-Bounded "4b-synch-ls" $Synch @("--data-dir", $SyOld, "ls", "drive") 30
  # (its identity: the origin line and its active key)
  $OriginOld = (($idOld.Out -split "`r?`n" | Where-Object { $_ -match '^origin:|\(active\)' } | ForEach-Object { $_.Trim() }) -join " / ")
  $Summary["drive_origin_before"] = "$OriginOld"
  $dlOld = Join-Path $SyOld "daemon.log"
  $Summary["drive_daemon_log_bytes_before"] = if (Test-Path -LiteralPath $dlOld) { (Get-Item -LiteralPath $dlOld).Length } else { $null }
  Verdict "4b" "a real Drive node runs for the Electron app, publishing known.txt" ($syOk -and $idOld.Code -eq 0 -and $lsOld.Out -match "known\.txt") "id: $(($idOld.Out -split "`r?`n") -join ' | '); ls: $(($lsOld.Out -split "`r?`n") -join ' | ')"
  }
  # (launch at login, as the person's machine has it: off. What the per-user Run key names now, kept to compare)
  $RunKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
  $RunBefore = @((Get-ItemProperty -LiteralPath $RunKey -ErrorAction SilentlyContinue).PSObject.Properties | Where-Object { $_.Name -notlike "PS*" } | ForEach-Object { "$($_.Name)=$($_.Value)" })
  $Summary["run_key_before"] = $RunBefore
  $BinHash = (Get-FileHash -LiteralPath $bin -Algorithm SHA256).Hash
  # (a side-by-side build's folder, never to be touched)
  New-Item -ItemType Directory -Force -Path $SideBySide | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $SideBySide "desktop-prefs.json"), "{`"drill`":true}`n")
  [System.IO.File]::WriteAllText((Join-Path $SideBySide "marker.txt"), "side by side`n")
  $SideHashes = Tree-Hashes $SideBySide

  # ---- 4c. The stand-in's own Update.exe replaces it --------------------------------------------------------------
  Section "4c. replacement"
  if ($Scenario -cin @("firewall", "firewall0", "selfupdate")) {
    # ---- the listening programs: the released app's paths, and the inheriting build carrying the same station bundle --
    $OldNative = Join-Path $InstallRoot "current\resources\native"
    $OldPaths = [ordered]@{
      synch = Join-Path $OldNative "win32\x64\synch.exe"
      "comma-station" = Join-Path $OldNative "station\mesh\target\release\comma-station.exe"
      node = Join-Path $OldNative "station\node\node.exe"
      "cua-driver" = Join-Path $OldNative "win32\x64\native\windows\cua-driver.exe"
    }
    $Summary["released_paths"] = [ordered]@{}
    foreach ($k in $OldPaths.Keys) { $Summary["released_paths"][$k] = "$($OldPaths[$k]) (there: $(Test-Path -LiteralPath $OldPaths[$k]))" }
    $Bundle = Join-Path $Work "station-bundle"
    Copy-Item -Recurse -Force -LiteralPath (Join-Path $OldNative "station") -Destination $Bundle
    $DistFw = Join-Path $Work "dist-firewall"
    $env:COMMA_STATION_BUNDLE = $Bundle
    $pk2 = Run-Bounded "4c-package-win-with-station" "pwsh" @("-NoProfile", "-File", (Join-Path $Scripts "package-win.ps1"), "-OutDir", $DistFw, "-Identity", "inherit", "-Channel", "staging", "-Version", $FirstHop, "-DrillOnly", "-Exe", (Join-Path $Dist "comma_desktop.unstripped.exe")) 900
    Remove-Item Env:\COMMA_STATION_BUNDLE
    $Program2 = ""
    foreach ($l in ($pk2.Out -split "`r?`n")) { if ($l.StartsWith("program_folder ")) { $Program2 = $l.Substring(15).Trim() } }
    Verdict "4c" "firewall: the inheriting build packed with the released app's station bundle" ($pk2.Code -eq 0 -and [bool]$Program2) "exit $($pk2.Code): $Program2"
    if ($Program2) { $Program = $Program2 }
    # (the staging package's own bundle check, on an inheriting staging-full package made of the released app's parts)
    if ($Scenario -ceq "firewall") {
      $DistFull = Join-Path $Work "dist-full"
      $env:COMMA_STATION_BUNDLE = $Bundle
      $pk3 = Run-Bounded "4c-package-win-staging-full" "pwsh" @("-NoProfile", "-File", (Join-Path $Scripts "package-win.ps1"), "-OutDir", $DistFull, "-Identity", "inherit", "-Channel", "staging", "-Version", $FirstHop, "-DrillOnly", "-StagingFull", "-CuaDriverDir", (Join-Path $OldNative "win32\x64\native\windows"), "-Exe", (Join-Path $Dist "comma_desktop.unstripped.exe")) 900
      Remove-Item Env:\COMMA_STATION_BUNDLE
      $pf = ""; foreach ($l in ($pk3.Out -split "`r?`n")) { if ($l.StartsWith("program_folder ")) { $pf = $l.Substring(15).Trim() } }
      Verdict "4c" "firewall: an inheriting -StagingFull package of the released app's parts" ($pk3.Code -eq 0 -and [bool]$pf) "exit $($pk3.Code): $(@($pk3.Err -split "`r?`n" | Where-Object { $_ -match 'package-win' }) -join ' ')"
      if ($pf) {
        # (Git's bash: a bare `bash` on the runner is WSL's, with no distribution)
        $cb = Run-Bounded "4c-check-package-bundle" "C:\Program Files\Git\bin\bash.exe" @((Join-Path $Scripts "check-package-bundle.sh"), ($pf -replace '\\', '/'), "--arch", "x64", "--staging-full") 300
        Verdict "4c" "firewall: check-package-bundle.sh --staging-full passes on it" ($cb.Code -eq 0) "exit $($cb.Code): $(($cb.Out + $cb.Err).Trim() -replace "`r?`n", ' | ')"
      }
    }
    # (the rules a person who clicked Allow has: inbound, allow, any profile, one per protocol, by the program's full path)
    $RuleTable = { @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction SilentlyContinue | ForEach-Object { $r = $_; $a = ($r | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue).Program; if ($a -and $a -ne "Any") { "$([Environment]::ExpandEnvironmentVariables($a).ToLowerInvariant()) | $($r.Direction) $($r.Action) $($r.Profile) $($r.Enabled) | $($r.DisplayName)" } } | Sort-Object) }
    $RulesBefore = & $RuleTable
    $Summary["filters_before"] = @(Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue | Where-Object { $_.Program -like "*$AppId*" } | ForEach-Object Program | Sort-Object -Unique)
    if ($Scenario -ceq "firewall") {
      foreach ($k in @("synch", "comma-station", "node")) {
        foreach ($proto in @("TCP", "UDP")) {
          $null = New-NetFirewallRule -DisplayName "$k ($proto, as a person allowed it)" -Direction Inbound -Action Allow -Profile Any -Protocol $proto -Program $OldPaths[$k] -ErrorAction SilentlyContinue
        }
      }
    }
    # (what lets a listener in: an enabled inbound Allow rule for its exact path and protocol, in effect before the
    # replacement; outbound rules and blocks never count)
    $Summary["allow_rules_made"] = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Allow -Enabled True -ErrorAction Stop | ForEach-Object {
      $prog = ($_ | Get-NetFirewallApplicationFilter -ErrorAction Stop).Program
      $proto = "$(($_ | Get-NetFirewallPortFilter -ErrorAction Stop).Protocol)".ToUpperInvariant()
      if ($prog -and $prog -ne "Any" -and $prog -like "*$AppId*") { foreach ($pr in $(if ($proto -in @("TCP", "UDP")) { @($proto) } elseif ($proto -eq "ANY") { @("TCP", "UDP") } else { @() })) { "$pr $([Environment]::ExpandEnvironmentVariables($prog).ToLowerInvariant())" } }
    } | Sort-Object -Unique)
    # (none of them reaches a server either: outbound blocked by path, the released app's and this build's)
    Block-Outbound @($OldPaths.Values)
    $FwStart = Get-Date
  }
  # (and every program of the inheriting build, at the place it will have once applied)
  Block-Outbound @(Get-ChildItem -LiteralPath $Program -Recurse -File -Filter "*.exe" | ForEach-Object { Join-Path $InstallRoot ("current" + $_.FullName.Substring($Program.Length)) })
  $Bridge = Join-Path $Work "bridge-out"
  $b = Run-Bounded "4c-velopack-bridge" "node" @((Join-Path $Scripts "velopack-bridge.mjs"), "--app", $Program, "--version", $FirstHop, "--out", $Bridge) 900
  Verdict "4c" "velopack-bridge.mjs packs 2.0.0-pion.1" ($b.Code -eq 0) "exit $($b.Code)"
  $full = @(Get-ChildItem -LiteralPath $Bridge -File -Filter "*-full.nupkg")
  Verdict "4c" "one full package" ($full.Count -eq 1) (($full | ForEach-Object Name) -join ", ")
  $Packages = Join-Path $InstallRoot "packages"
  New-Item -ItemType Directory -Force -Path $Packages | Out-Null
  Copy-Item -LiteralPath $full[0].FullName -Destination $Packages -Force
  $Nupkg = Join-Path $Packages $full[0].Name
  # (a browser partition's data where the program keeps it, made up here: driving the app's in-app browser needs its
  # window; this shows whether a replacement keeps what is in that folder)
  $Part = Join-Path $InstallRoot "browser-partitions\drill0000"
  New-Item -ItemType Directory -Force -Path $Part | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $Part "Cookies.drill"), "made-up partition data`n")
  $PartHash = (Get-FileHash -LiteralPath (Join-Path $Part "Cookies.drill") -Algorithm SHA256).Hash
  Install-Listing "before-apply"
  $Exe = Join-Path $InstallRoot "current\$ExeName"
  $LockStream = $null
  $ConflictHashes = $null
  $ConflictDir = Join-Path $PionData "station"
  switch -CaseSensitive ($Scenario) {
    "locked" {
      # (as the station's launcher holds it while it runs: LockFileEx on run\station.lock)
      New-Item -ItemType Directory -Force -Path (Join-Path $ElectronData "station\run") | Out-Null
      $LockStream = [System.IO.File]::Open((Join-Path $ElectronData "station\run\station.lock"), "OpenOrCreate", "ReadWrite", "ReadWrite")
      $LockStream.Lock(0, 1)
      Say "holding station\run\station.lock"
    }
    "conflict" {
      New-Item -ItemType Directory -Force -Path (Join-Path $ConflictDir "connector\instances") | Out-Null
      [System.IO.File]::WriteAllText((Join-Path $ConflictDir "unrelated.txt"), "not the handoff's`n")
      [System.IO.File]::WriteAllText((Join-Path $ConflictDir "connector\instances\static.json"), "{}`n")
      [System.IO.File]::WriteAllText((Join-Path $ConflictDir "connector\instances\ws_9-0123456789ab.json"), "{}`n")
      $ConflictHashes = Tree-Hashes $ConflictDir
    }
  }
  if ($Scenario -ceq "realold") {
    # ---- the released app finds, downloads and applies it itself, from a loopback feed shaped as the real one -------
    Remove-Item -Force -LiteralPath $Nupkg
    $Feed = Join-Path $Work "feed"
    New-Item -ItemType Directory -Force -Path $Feed | Out-Null
    Copy-Item -LiteralPath $full[0].FullName -Destination $Feed
    $ours = @((Get-Content -Raw -LiteralPath (Join-Path $Bridge "releases.staging.json") | ConvertFrom-Json).Assets)
    # (the released version's own Full beside ours, as the real feed lists it: taken from what its Setup left in
    # packages\, so the drill reads nothing more from the release host than the installer)
    $real = @(Get-ChildItem -LiteralPath $Packages -File -Filter "*-full.nupkg" -ErrorAction SilentlyContinue | Where-Object { $_.Name -cne $full[0].Name } | ForEach-Object {
      [ordered]@{ PackageId = $AppId; Version = $OldVersion; Type = "Full"; FileName = $_.Name; SHA1 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA1).Hash; SHA256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash; Size = $_.Length }
    })
    $Summary["feed"] = [ordered]@{ real_full = @($real | Where-Object { $_.Type -ceq "Full" } | ForEach-Object Version); real_delta = @($real | Where-Object { $_.Type -ceq "Delta" }).Count; ours = @($ours | ForEach-Object { "$($_.Type) $($_.Version) $($_.FileName) sha256 $($_.SHA256)" }) }
    [System.IO.File]::WriteAllText((Join-Path $Feed "releases.staging.json"), (@{ Assets = @($real + $ours) } | ConvertTo-Json -Depth 4))
    Say "feed: $($Summary['feed'] | ConvertTo-Json -Compress)"
    $FirstHopSha = "$($ours[0].SHA256)"
    $Port = 18088
    $SrvLog = Join-Path $Logs "4c-feed-server.log"
    $srv = Start-Process -FilePath "python" -ArgumentList @("-u", "-m", "http.server", "$Port", "--bind", "127.0.0.1", "--directory", $Feed) -PassThru -NoNewWindow -RedirectStandardError $SrvLog -RedirectStandardOutput (Join-Path $Logs "4c-feed-server.out.log")
    Start-Sleep -Seconds 2
    # (the released app, as a person starts it but for COMMA_UPDATE_URL: its build leaves that name to the environment)
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.Environment["COMMA_UPDATE_URL"] = "http://127.0.0.1:$Port/"
    $applyStart = [System.Diagnostics.Stopwatch]::StartNew()
    $old = [System.Diagnostics.Process]::Start($psi)
    $seen = $false
    $deadline = (Get-Date).AddSeconds(240)
    while ((Get-Date) -lt $deadline) {
      if ((Test-Path -LiteralPath $SrvLog) -and ((Get-Content -Raw -LiteralPath $SrvLog) -match "GET /releases\.staging\.json")) { $seen = $true; break }
      Start-Sleep -Seconds 1
    }
    Verdict "4c" "realold: the released app asks the loopback feed (its update URL is the loopback one)" $seen "after $([int]$applyStart.Elapsed.TotalSeconds) s"
    if (-not $seen) { throw "the released app never asked the loopback feed: its routing is not shown, the drill stops here" }
    $Got = Join-Path $Packages $full[0].Name
    $size = [long]$ours[0].Size
    $deadline = (Get-Date).AddSeconds(600)
    while ((Get-Date) -lt $deadline) {
      if ((Test-Path -LiteralPath $Got) -and (Get-Item -LiteralPath $Got).Length -eq $size) { break }
      Start-Sleep -Seconds 2
    }
    Start-Sleep -Seconds 3
    $gotOk = (Test-Path -LiteralPath $Got) -and (Get-Item -LiteralPath $Got).Length -eq $size
    Verdict "4c" "realold: it downloads the inheriting build into packages\" $gotOk "after $([int]$applyStart.Elapsed.TotalSeconds) s"
    $gotSha = if ($gotOk) { (Get-FileHash -LiteralPath $Got -Algorithm SHA256).Hash } else { "" }
    $Summary["first_hop_full_sha256"] = $FirstHopSha
    Verdict "4c" "realold: what it downloaded is the feed's SHA-256" ($gotSha -ieq $FirstHopSha) "feed $FirstHopSha, file $gotSha"
    $gets = @((Get-Content -LiteralPath $SrvLog) | Where-Object { $_ -match '"GET ' } | ForEach-Object { ($_ -split '"')[1] })
    $Summary["feed_requests"] = $gets
    $other = @($gets | Where-Object { $_ -notmatch "GET /releases\.staging\.json" -and $_ -notmatch [regex]::Escape("GET /$($full[0].Name)") })
    Verdict "4c" "realold: it asked for nothing else (no delta, none of its own fulls)" ($other.Count -eq 0) "requests: $($gets -join '; ')"
    # (it offers a restart, which a person clicks; the drill cannot: the app is ended and started again, as a person
    # who does not click and opens it the next day)
    $olds = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    foreach ($p in $olds) { $null = $p.CloseMainWindow() }
    Start-Sleep -Seconds 10
    foreach ($p in $olds) { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
    Start-Sleep -Seconds 2
    $stub = Run-Bounded "4c-stub-start" (Join-Path $InstallRoot $ExeName) @() 20
    Say "stub: exit $($stub.Code)"
    $applyStart = [System.Diagnostics.Stopwatch]::StartNew()
    Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue
  } else {
  $applyStart0 = Get-Date
  $applyArgs = @("apply", "--package", $Nupkg)
  if ($Scenario -cin @("double", "stall", "slowwin", "frozen")) { $applyArgs += "--norestart" }
  $applyStart = [System.Diagnostics.Stopwatch]::StartNew()
  $ap = Run-Bounded "4c-update-apply" (Join-Path $InstallRoot "Update.exe") $applyArgs 120
  Verdict "4c" "Update.exe apply exits 0" ($ap.Code -eq 0) "exit $($ap.Code), $($ap.Ms) ms"
  }
  $deadline = (Get-Date).AddSeconds(180)
  $ver = ""
  while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $sq) { try { $ver = ([xml](Get-Content -Raw -LiteralPath $sq)).package.metadata.version } catch { } }
    if ($ver -ceq "2.0.0-pion.1") { break }
    Start-Sleep -Milliseconds 500
  }
  Verdict "4c" "current\sq.version becomes 2.0.0-pion.1 within 180 s" ($ver -ceq "2.0.0-pion.1") "version '$ver'"
  # (Update.exe 1.2.0 logs to %LOCALAPPDATA%\velopack\velopack_<id>.log, as its own first lines say)
  $vlogs = @(Get-ChildItem -LiteralPath (Join-Path $RealLocal "velopack") -Filter "*.log" -File -ErrorAction SilentlyContinue)
  $vErr = @($vlogs | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -cmatch '\b(ERROR|FATAL|Error|Fatal)\b' })
  if ($Released) {
    # (the released app's own Velopack log also holds its blocked tries at the real feed: the apply is what counts here)
    # (Update.exe may still be writing it as current\ changes: read again for up to 30 s)
    $applied = $false
    $until = (Get-Date).AddSeconds(30)
    while (-not $applied -and (Get-Date) -lt $until) {
      $applied = @($vlogs | Where-Object { (Get-Content -Raw -LiteralPath $_.FullName) -match "Package version 2\.0\.0-pion\.1 applied successfully" }).Count -gt 0
      if (-not $applied) { Start-Sleep -Seconds 1 }
    }
    $errLines = @($vlogs | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -cmatch '\b(ERROR|FATAL)\b|\[ERROR\]' } | Select-Object -First 8)
    Verdict "4c" "realold: Velopack's log says 2.0.0-pion.1 applied successfully" $applied "error lines (first 8): $($errLines -join ' || ')"
  } else {
  Verdict "4c" "Velopack's log is there and says no error" ($vlogs.Count -gt 0 -and $vErr.Count -eq 0) "$($vlogs.Count) log(s): $(($vlogs | ForEach-Object FullName) -join ', '); with errors: $(($vErr | ForEach-Object Name) -join ', ')"
  }
  foreach ($l in $vlogs) { Copy-Item -LiteralPath $l.FullName -Destination (Join-Path $Logs "velopack-$($l.Name)") -Force }

  if ($Scenario -ceq "stall") {
    # ---- the winner holds the main instance's claim, stopped before it builds anything; the loser starts as a person does
    $Pause = Join-Path $Work "pause"
    New-Item -ItemType Directory -Force -Path $Pause | Out-Null
    $wpsi = [System.Diagnostics.ProcessStartInfo]::new()
    $wpsi.FileName = $Exe
    $null = $wpsi.ArgumentList.Add("--electron-handoff")
    $wpsi.UseShellExecute = $false
    $wpsi.RedirectStandardOutput = $true
    $wpsi.RedirectStandardError = $true
    # (the main claim's sync point, main / go-main, and the takeover's own, paused / go and renamed / go-commit)
    $wpsi.Environment["COMMA_HANDOFF_MAIN_PAUSE_DIR"] = $Pause
    $wpsi.Environment["COMMA_HANDOFF_PAUSE_DIR"] = $Pause
    $winner = [System.Diagnostics.Process]::Start($wpsi)
    $wOut = $winner.StandardOutput.ReadToEndAsync(); $wErr = $winner.StandardError.ReadToEndAsync()
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path -LiteralPath (Join-Path $Pause "main")) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    Verdict "4c" "stall: the winner holds the main claim and waits (pause\main)" (Test-Path -LiteralPath (Join-Path $Pause "main"))
    $before = Tree-Hashes $PionData
    $beforeElectron = Tree-Hashes $ElectronData
    $lsw = [System.Diagnostics.Stopwatch]::StartNew()
    $loser = Start-Process -FilePath $Exe -PassThru
    $kids = @{}
    while (-not $loser.HasExited -and $lsw.Elapsed.TotalSeconds -lt 100) {
      foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($loser.Id)" -ErrorAction SilentlyContinue)) { $kids["$($c.ProcessId) $($c.Name)"] = $true }
      Start-Sleep -Milliseconds 500
    }
    $lCode = if ($loser.HasExited) { $loser.ExitCode } else { Stop-Process -Id $loser.Id -Force -ErrorAction SilentlyContinue; "still running at 100 s" }
    $lSec = [int]$lsw.Elapsed.TotalSeconds
    Verdict "4c" "stall: the ordinary launch ends with code 3 after about 60 s" (("$lCode" -ceq "3") -and $lSec -ge 55 -and $lSec -le 95) "exit $lCode after $lSec s"
    Verdict "4c" "stall: it started no process" ($kids.Count -eq 0) (($kids.Keys) -join ", ")
    Verdict "4c" "stall: it wrote nothing in this app's data directory nor the Electron app's" ((Same-Hashes $before (Tree-Hashes $PionData)) -and (Same-Hashes $beforeElectron (Tree-Hashes $ElectronData)))
    foreach ($g in @("go-main", "go", "go-commit")) { [System.IO.File]::WriteAllText((Join-Path $Pause $g), ""); Start-Sleep -Seconds 1 }
    $wDone = $winner.WaitForExit(120000)
    $wCode = if ($wDone) { $winner.ExitCode } else { Stop-Process -Id $winner.Id -Force -ErrorAction SilentlyContinue; "killed at 120 s" }
    [System.IO.File]::WriteAllText((Join-Path $Logs "4c-stall-winner.log"), "exit $wCode`n--- stdout`n$($wOut.Result)`n--- stderr`n$($wErr.Result)")
    Verdict "4c" "stall: the winner then hands off and exits 0" ("$wCode" -ceq "0") "exit $wCode"
    # (the app as a person starts it next, for the checks that follow)
    $null = Start-Process -FilePath $Exe -PassThru
  }
  if ($Scenario -ceq "slowwin") {
    $Hang = Join-Path $Work "hang.exe"
    $hc = Run-Bounded "4c-clang-hang" $env:CC @("-O2", "-o", $Hang, (Join-Path $PSScriptRoot "hang.c")) 120
    Verdict "4c" "slowwin: the stand-in stop that never answers builds" ($hc.Code -eq 0) "exit $($hc.Code)"
    $spsi = { param($e) $x = [System.Diagnostics.ProcessStartInfo]::new(); $x.FileName = $e; $x.UseShellExecute = $false; $x.Environment["COMMA_HELPER_SYNCH"] = $Hang; $x }
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $win = [System.Diagnostics.Process]::Start((& $spsi $Exe))
    Start-Sleep -Milliseconds 1500
    $lose = [System.Diagnostics.Process]::Start((& $spsi $Exe))
    $lkids = @{}; $wkids = @{}; $winAt = $null
    while (-not $lose.HasExited -and $sw2.Elapsed.TotalSeconds -lt 100) {
      foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($lose.Id)" -ErrorAction SilentlyContinue)) { $lkids["$($c.ProcessId) $($c.Name)"] = $true }
      foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($win.Id)" -ErrorAction SilentlyContinue)) { $wkids["$($c.ProcessId) $($c.Name)"] = $true }
      if (-not $winAt -and [DrillWin]::FindWindowW("mbui $AppId", [NullString]::Value) -ne [IntPtr]::Zero) { $winAt = [int]$sw2.Elapsed.TotalSeconds }
      Start-Sleep -Milliseconds 500
    }
    $loseAt = [int]$sw2.Elapsed.TotalSeconds
    while (-not $winAt -and $sw2.Elapsed.TotalSeconds -lt 120) {
      if ([DrillWin]::FindWindowW("mbui $AppId", [NullString]::Value) -ne [IntPtr]::Zero) { $winAt = [int]$sw2.Elapsed.TotalSeconds }
      Start-Sleep -Milliseconds 200
    }
    $lc = if ($lose.HasExited) { $lose.ExitCode } else { "still running" }
    $Summary["slowwin"] = [ordered]@{ window_at_s = $winAt; loser_exit_at_s = $loseAt; loser_exit = "$lc"; loser_children = @($lkids.Keys); winner_children = @($wkids.Keys) }
    Verdict "4c" "slowwin: the winner's window comes only after its wait (about 20 s)" ($winAt -and $winAt -ge 15) "window at $winAt s"
    Verdict "4c" "slowwin: the loser started no process" ($lkids.Count -eq 0) (($lkids.Keys) -join ", ")
    Verdict "4c" "slowwin: the loser hands over once the window is up, and ends" ($lose.HasExited -and $winAt -and $loseAt + 1 -ge $winAt) "loser exit $lc at $loseAt s, window at $winAt s"
    Verdict "4c" "slowwin: the winner started neither station nor Drive node (only the stop it waited on)" (@($wkids.Keys | Where-Object { $_ -match "comma-station|synch\.exe" }).Count -eq 0) (($wkids.Keys) -join ", ")
    # (what the loser wrote cannot be told from the winner's writes by a folder snapshot: not claimed here)
    Get-Process -Name "hang" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  }
  if ($Scenario -ceq "frozen") {
    # (the winner made slow first, as slowwin: its window comes after the Drive node's wait, so it is caught before it)
    $Hang = Join-Path $Work "hang.exe"
    $null = Run-Bounded "4c-clang-hang" $env:CC @("-O2", "-o", $Hang, (Join-Path $PSScriptRoot "hang.c")) 120
    $fpsi = [System.Diagnostics.ProcessStartInfo]::new(); $fpsi.FileName = $Exe; $fpsi.UseShellExecute = $false; $fpsi.Environment["COMMA_HELPER_SYNCH"] = $Hang
    $fwin = [System.Diagnostics.Process]::Start($fpsi)
    $claim = "Local\comma-main-$AppId"
    $d = (Get-Date).AddSeconds(15)
    while (-not [DrillWin]::MutexExists($claim) -and (Get-Date) -lt $d) { Start-Sleep -Milliseconds 100 }
    $claimed = [DrillWin]::MutexExists($claim)
    $winBefore = [DrillWin]::FindWindowW("mbui $AppId", [NullString]::Value) -ne [IntPtr]::Zero
    $sr = [DrillWin]::Suspend($fwin.Id, $false)
    Verdict "4c" "frozen: the winner holds $claim and is suspended before its window" ($claimed -and -not $winBefore -and $sr -eq 0) "claimed $claimed, window already $winBefore, suspend $sr"
    $b1 = Tree-Hashes $PionData; $b2 = Tree-Hashes $ElectronData
    $fsw = [System.Diagnostics.Stopwatch]::StartNew()
    $flose = Start-Process -FilePath $Exe -PassThru
    $fk = @{}
    while (-not $flose.HasExited -and $fsw.Elapsed.TotalSeconds -lt 120) {
      foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($flose.Id)" -ErrorAction SilentlyContinue)) { $fk["$($c.ProcessId) $($c.Name)"] = $true }
      Start-Sleep -Milliseconds 500
    }
    $fc = if ($flose.HasExited) { $flose.ExitCode } else { Stop-Process -Id $flose.Id -Force -ErrorAction SilentlyContinue; "still running at 120 s" }
    $fs = [int]$fsw.Elapsed.TotalSeconds
    Verdict "4c" "frozen: the loser (a window entry) ends with code 3 after about 60 s" (("$fc" -ceq "3") -and $fs -ge 55 -and $fs -le 95) "exit $fc after $fs s"
    Verdict "4c" "frozen: the loser started no process" ($fk.Count -eq 0) (($fk.Keys) -join ", ")
    Verdict "4c" "frozen: the loser wrote nothing in either data directory (the winner was frozen meanwhile)" ((Same-Hashes $b1 (Tree-Hashes $PionData)) -and (Same-Hashes $b2 (Tree-Hashes $ElectronData)))
    $null = [DrillWin]::Suspend($fwin.Id, $true)
    Get-Process -Name "hang" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  }
  $Twins = @()
  if ($Scenario -ceq "double") {
    # (two launches at once, as a double click and a shortcut can make them: one hands off, the other hands over)
    $Twins = @((Start-Process -FilePath $Exe -PassThru), (Start-Process -FilePath $Exe -PassThru))
  }
  # (Update.exe starts the new program: its window, by the class a second launch finds it by)
  $Cls = "mbui $AppId"
  $hwnd = [IntPtr]::Zero
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline) {
    $hwnd = [DrillWin]::FindWindowW($Cls, [NullString]::Value)
    if ($hwnd -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 500
  }
  $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and ($_.Path -ieq $Exe) })
  Verdict "4c" "the new program runs from current\$ExeName" ($procs.Count -ge 1) "$($procs.Count) process(es): $(($procs | ForEach-Object { "$($_.Id) $($_.Path)" }) -join '; ')"
  $Summary["apply_to_window_ms"] = if ($hwnd -ne [IntPtr]::Zero) { [int]$applyStart.ElapsedMilliseconds } else { $null }
  Verdict "4c" "its window of class '$Cls' is there within 90 s" ($hwnd -ne [IntPtr]::Zero) "from Update.exe apply's start to the window: $($Summary['apply_to_window_ms']) ms"
  if ($hwnd -ne [IntPtr]::Zero) {
    [uint32]$wpid = 0
    $null = [DrillWin]::GetWindowThreadProcessId($hwnd, [ref]$wpid)
    $NewPid = [int]$wpid
    $wproc = Get-Process -Id $NewPid -ErrorAction SilentlyContinue
    Verdict "4c" "that window is the program's from current\" ($wproc -and $wproc.Path -ieq $Exe) "pid $NewPid $(if ($wproc) { $wproc.Path })"
    $wid = [DrillWin]::WindowAppId($hwnd)
    # (Invar sets the process's AppUserModelID, SetCurrentProcessExplicitAppUserModelID, not the window's own: a window
    # that has none of its own goes by the process's, "" here)
    Verdict "4c" "the window's PKEY_AppUserModel_ID is the process's ('' ) or $AppId" ($wid -ceq "" -or $wid -ceq $AppId) "window value '$wid'"
  }
  Verdict "4c" "the single-instance mutex Local\mbui $AppId exists" ([DrillWin]::MutexExists("Local\mbui $AppId"))
  $cid = Run-Bounded "4c-build-identity" $Exe @("--build-identity") 5 @{ LOCALAPPDATA = (Join-Path $Work "id-home"); APPDATA = (Join-Path $Work "id-home"); USERPROFILE = (Join-Path $Work "id-home") }
  Verdict "4c" "current\$ExeName --build-identity says app_id=$AppId" ($cid.Out -cmatch "(?m)^app_id=surf\.comma\.desktop\.staging\r?$")
  # (the name Windows shows for it, the taskbar's, Task Manager's: the version resource's FileDescription, else the file's
  # name; and the version it and build.json beside it say is the one installed, sq.version's)
  $vi = (Get-Item -LiteralPath $Exe).VersionInfo
  $cbj = Get-Content -Raw -LiteralPath (Join-Path $InstallRoot "current\resources\build.json") | ConvertFrom-Json
  $sqv = Sq-Version
  # (the shortcuts after the apply: each names the id the running program gives its process, so the shell shows one
  # button for both; the package's manifest says that id too)
  $links = @(Install-Shortcuts)
  $sqa = ""; try { $sqa = "$(([xml](Get-Content -Raw -LiteralPath (Join-Path $InstallRoot "current\sq.version"))).package.metadata.shortcutAumid)" } catch { }
  Verdict "4c" "every shortcut to the install names $AppId (the process's), and sq.version's shortcutAumid is $AppId" (($links.Count -gt 0) -and @($links | Where-Object { -not $_.EndsWith(" -> $AppId") }).Count -eq 0 -and ($sqa -ceq $AppId)) "shortcutAumid '$sqa'; $($links -join ' | ')"
  Verdict "4c" "current\$ExeName is named Comma Staging (FileDescription, ProductName) at the installed version (ProductVersion, build.json = sq.version)" (($vi.FileDescription -ceq "Comma Staging") -and ($vi.ProductName -ceq "Comma Staging") -and $sqv -and ($vi.ProductVersion -ceq $sqv) -and ("$($cbj.version)" -ceq $sqv)) "FileDescription '$($vi.FileDescription)', ProductName '$($vi.ProductName)', ProductVersion '$($vi.ProductVersion)', build.json '$($cbj.version)', sq.version '$sqv'"
  $second = Run-Bounded "4c-second-launch" $Exe @() 5
  $after = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and ($_.Path -ieq $Exe) })
  Verdict "4c" "a second launch ends within 5 s, handing over" (($second.Code -ne -999) -and ($second.Out -match "runs already")) "exit $($second.Code), $($second.Ms) ms: $($second.Out.Trim())"
  Verdict "4c" "one process is left" ($after.Count -eq 1) "$($after.Count)"
  Verdict "4c" "the data directory is %LOCALAPPDATA%\Comma\$AppId\staging" (Test-Path -LiteralPath $PionData) $PionData
  Verdict "4c" "the side-by-side build's folder is untouched" (Same-Hashes $SideHashes (Tree-Hashes $SideBySide))

  Install-Listing "after-apply"
  $pf = Join-Path $Part "Cookies.drill"
  Verdict "4c" "a browser partition's file in the install folder outlives the replacement" ((Test-Path -LiteralPath $pf) -and ((Get-FileHash -LiteralPath $pf -Algorithm SHA256).Hash -eq $PartHash))

  # ---- 4d. The takeover ------------------------------------------------------------------------------------------
  Section "4d. takeover"
  $Journal = Join-Path $PionData "electron-handoff.json"
  $jr = $null
  $deadline = (Get-Date).AddSeconds(60)
  while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $Journal) {
      try { $jr = Get-Content -Raw -LiteralPath $Journal | ConvertFrom-Json } catch { $jr = $null }
      if ($jr -and $jr.login.state -cne "pending") { break }
    }
    Start-Sleep -Milliseconds 500
  }
  if (Test-Path -LiteralPath $Journal) { Copy-Item -LiteralPath $Journal -Destination (Join-Path $Logs "electron-handoff.json") -Force }
  Verdict "4d" "electron-handoff.json is written" ([bool]$jr) $(if ($jr) { $jr | ConvertTo-Json -Compress -Depth 6 } else { "" })
  $Moves = $Scenario -cnotin @("conflict", "slowwin", "frozen")
  $Group = @("station", "synchronicity", "connectors")
  $InElectron = { @($Group | Where-Object { Test-Path -LiteralPath (Join-Path $ElectronData $_) }) }
  if ($Scenario -ceq "locked" -and $jr) {
    # (the station's launcher still holding its lock: the plan waits, nothing moved, no station or Drive node started)
    Verdict "4d" "locked: the plan waits on the station's lock (decide, station-held)" (("$($jr.dirs.state)" -ceq "decide") -and ("$($jr.dirs.reason)" -ceq "station-held") -and ("$($jr.programs.station_lock)" -ceq "held")) "dirs: $($jr.dirs | ConvertTo-Json -Compress -Depth 4); programs: $($jr.programs | ConvertTo-Json -Compress)"
    Verdict "4d" "locked: nothing moved, the Electron app's three folders still there" (@(& $InElectron).Count -eq 3)
    $kids = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ParentProcessId -eq $NewPid } | ForEach-Object { "$($_.Name)" })
    Verdict "4d" "locked: it started no Drive node and no station" (@($kids | Where-Object { $_ -match '^(synch|comma-station)' }).Count -eq 0) "children: $($kids -join ', ')"
    # (let go, as the station's launcher ends; the app ended; the handoff alone through its diagnosis entry, no window)
    $LockStream.Unlock(0, 1); $LockStream.Close(); $LockStream = $null
    if ($NewPid -gt 0) { Stop-Process -Id $NewPid -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 }
    $again = Run-Bounded "4d-electron-handoff-again" $Exe @("--electron-handoff") 90
    Verdict "4d" "locked: --electron-handoff after the lock is let go exits 0" ($again.Code -eq 0) "exit $($again.Code): $($again.Out.Trim())"
    try { $jr = Get-Content -Raw -LiteralPath $Journal | ConvertFrom-Json } catch { $jr = $null }
    if (Test-Path -LiteralPath $Journal) { Copy-Item -LiteralPath $Journal -Destination (Join-Path $Logs "electron-handoff-after-release.json") -Force }
  }
  if ($Scenario -ceq "slowwin" -and $jr) {
    Verdict "4d" "slowwin: the takeover is deferred on the Drive node (decide, synch-held)" (("$($jr.dirs.state)" -ceq "decide") -and ("$($jr.dirs.reason)" -ceq "synch-held")) "dirs: $($jr.dirs | ConvertTo-Json -Compress -Depth 4); programs: $($jr.programs | ConvertTo-Json -Compress)"
    Verdict "4d" "slowwin: nothing moved" (@(& $InElectron).Count -eq 3)
  }
  if ($Scenario -ceq "conflict" -and $jr) {
    # (this app has data of its own in the group: both sides kept as they are, a person decides)
    Verdict "4d" "conflict: the group is a conflict" ("$($jr.dirs.state)" -ceq "conflict") "dirs: $($jr.dirs | ConvertTo-Json -Compress -Depth 4)"
    Verdict "4d" "conflict: nothing in this app's station folder was deleted or changed" (Same-Hashes $ConflictHashes (Tree-Hashes $ConflictDir))
    Verdict "4d" "conflict: the Electron app's three folders are left as they were" (@(& $InElectron).Count -eq 3)
  }
  if ($Scenario -ceq "double") {
    $ends = @($Twins | ForEach-Object { if ($_.WaitForExit(5000)) { "exit $($_.ExitCode)" } else { "runs" } })
    Verdict "4d" "double: of two launches at once one runs and one ends" ((@($ends | Where-Object { $_ -ceq "runs" }).Count -eq 1) -and (@($ends | Where-Object { $_ -ceq "exit 0" -or $_ -ceq "exit 3" }).Count -eq 1)) ($ends -join ", ")
    if ($jr) { Verdict "4d" "double: the sign-ins were imported once" ($jr.login.attempts -eq 1) "attempts $($jr.login.attempts)" }
  }
  if ($jr -and $Moves) {
    Verdict "4d" "login is imported" ("$($jr.login.state)" -cin @("imported")) "$($jr.login | ConvertTo-Json -Compress)"
    Verdict "4d" "the group is committed" ("$($jr.dirs.state)" -ceq "committed") "$($jr.dirs | ConvertTo-Json -Compress -Depth 4)"
    foreach ($n in $Group) {
      $here = Test-Path -LiteralPath (Join-Path $PionData $n)
      $there = Test-Path -LiteralPath (Join-Path $ElectronData $n)
      $ok = ($here -and -not $there) -or ($n -ceq "synchronicity" -and -not $DriveNode -and -not $there)
      Verdict "4d" "$n is this app's now, gone from the Electron app's" $ok "here: $here, there: $there"
    }
    # (the Electron app's connection files moved aside, never deleted; static.json and anything not listed kept)
    $q = Join-Path $PionData "electron-handoff-quarantine"
    $inst = Join-Path $PionData "station\connector\instances"
    $quar = @(if (Test-Path -LiteralPath $q) { Get-ChildItem -LiteralPath $q -Recurse -File | ForEach-Object Name })
    Verdict "4d" "the Electron app's connection files are in electron-handoff-quarantine, static.json kept" ((@($quar | Where-Object { $_ -like "ws_1-0123456789ab.json*" }).Count -eq 2) -and (Test-Path -LiteralPath (Join-Path $inst "static.json")) -and -not (Test-Path -LiteralPath (Join-Path $inst "ws_1-0123456789ab.json"))) "quarantine: $($quar -join ', '); instances: $(@(if (Test-Path -LiteralPath $inst) { Get-ChildItem -LiteralPath $inst -File | ForEach-Object Name }) -join ', ')"
  }
  if ($jr -and $Moves -and $DriveNode) {
    # (the Electron app's Drive node, running, stopped as it stops it: its lifecycle.lock let go before anything moved)
    Verdict "4d" "the running Drive node was stopped and let its lock go" (("$($jr.programs.synch_lock)" -ceq "free")) "programs: $($jr.programs | ConvertTo-Json -Compress)"
    $dl = Join-Path $PionData "synchronicity\daemon.log"
    $Summary["drive_daemon_log_bytes_after"] = if (Test-Path -LiteralPath $dl) { (Get-Item -LiteralPath $dl).Length } else { $null }
  }
  # (the same Drive node here: its identity and its published file, read offline: nothing fetched again)
  $SyNew = Join-Path $PionData "synchronicity"
  if ($Moves -and $DriveNode) {
  $idNew = Run-Bounded "4d-synch-id" $Synch @("--data-dir", $SyNew, "id") 30
  $startedHere = $false
  if ($idNew.Code -ne 0) {
    $st = Run-Bounded "4d-synch-daemon-start" $Synch @("--data-dir", $SyNew, "daemon", "start", "--offline") 60
    $startedHere = $st.Code -eq 0
    $idNew = Run-Bounded "4d-synch-id-2" $Synch @("--data-dir", $SyNew, "id") 30
  }
  $lsNew = Run-Bounded "4d-synch-ls" $Synch @("--data-dir", $SyNew, "ls", "drive") 30
  $catNew = Run-Bounded "4d-synch-cat" $Synch @("--data-dir", $SyNew, "cat", "drive/known.txt") 30
  $OriginNew = (($idNew.Out -split "`r?`n" | Where-Object { $_ -match '^origin:|\(active\)' } | ForEach-Object { $_.Trim() }) -join " / ")
  $Summary["drive_origin_after"] = "$OriginNew"
  $Summary["drive_daemon_started_by_drill_after"] = $startedHere
  Verdict "4d" "the Drive node keeps its identity" ($idNew.Code -eq 0 -and [bool]$OriginOld -and "$OriginNew" -ceq "$OriginOld") "before '$OriginOld', after '$OriginNew'$(if ($startedHere) { ' (daemon started by the drill, offline)' } else { ' (a daemon was running)' })"
  Verdict "4d" "it still publishes drive/known.txt with its bytes" (($lsNew.Out -match "known\.txt") -and ($catNew.Out -ceq "drill known file`n" -or $catNew.Out.TrimEnd() -ceq "drill known file")) "ls exit $($lsNew.Code), cat exit $($catNew.Code)"
  if ($startedHere) { $null = Run-Bounded "4d-synch-daemon-stop" $Synch @("--data-dir", $SyNew, "daemon", "stop") 30 }
  }
  $dev = Join-Path $PionData "connectors\$WsDir\device.json"
  $devOk = (Test-Path -LiteralPath $dev) -and ((Get-Content -Raw -LiteralPath $dev | ConvertFrom-Json).deviceId -ceq "dev-drill")
  if ($Moves) {
  Verdict "4d" "connectors\$WsDir\device.json says dev-drill here" $devOk
  Verdict "4d" "the Electron app's station, synchronicity and connectors are gone from it" (-not (Test-Path -LiteralPath (Join-Path $ElectronData "station")) -and -not (Test-Path -LiteralPath (Join-Path $ElectronData "synchronicity")) -and -not (Test-Path -LiteralPath (Join-Path $ElectronData "connectors")))
  }
  Verdict "4d" "secure-session.bin stays where it was, unchanged" ((Test-Path -LiteralPath $bin) -and ((Get-FileHash -LiteralPath $bin -Algorithm SHA256).Hash -eq $BinHash))
  # (the vault, opened as the app opens it: DPAPI for this user with its entropy, comma_net native/secret_win.c)
  $vault = Join-Path $PionData "comma.bearer-vault.secret"
  $vaultOk = $false; $vaultDetail = "no vault file"
  if (Test-Path -LiteralPath $vault) {
    try {
      Add-Type -AssemblyName System.Security
      $plain = [System.Security.Cryptography.ProtectedData]::Unprotect([System.IO.File]::ReadAllBytes($vault), [System.Text.Encoding]::ASCII.GetBytes("surf.comma.desktop.secret.v1"), [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
      $text = [System.Text.Encoding]::UTF8.GetString($plain)
      $null = $text | ConvertFrom-Json
      $vaultOk = ($text -cmatch ('"bearer"\s*:\s*"tok-' + $Canary + '-drill-0001"')) -and ($text -cmatch '"email"\s*:\s*"lin@example\.com"')
      # (values left out: whether the drill's email and bearer are in it, and the document's top-level fields)
      $doc = $text | ConvertFrom-Json
      $fields = @($doc.PSObject.Properties | ForEach-Object Name) -join ","
      $vaultDetail = "opened; fields $fields; email present: $($text.Contains('lin@example.com')); bearer present: $($text.Contains("tok-$Canary-drill-0001"))"
    } catch { $vaultDetail = "does not open: $($_.Exception.Message)" }
  }
  Verdict "4d" "the vault opens and holds the Electron app's account" $vaultOk $vaultDetail

  $RunAfter = @((Get-ItemProperty -LiteralPath $RunKey -ErrorAction SilentlyContinue).PSObject.Properties | Where-Object { $_.Name -notlike "PS*" } | ForEach-Object { "$($_.Name)=$($_.Value)" })
  $Summary["run_key_after"] = $RunAfter
  Verdict "4d" "launch at login stays off: nothing of Comma's added to the Run key" (@($RunAfter | Where-Object { $_ -match "(?i)comma" -and $RunBefore -notcontains $_ }).Count -eq 0) "before: $($RunBefore -join '; '); after: $($RunAfter -join '; ')"

  if ($Scenario -cin @("firewall", "firewall0", "selfupdate")) { Check-Station "4d" $applyStart0 }
  if ($Scenario -cin @("firewall", "firewall0")) {
    Section "8. firewall"
    Start-Sleep -Seconds 60
    $cur = Join-Path $InstallRoot "current"
    # (every program the build carries, where it is)
    $Summary["inheriting_paths"] = @(Get-ChildItem -LiteralPath $cur -Recurse -File -Filter "*.exe" -ErrorAction SilentlyContinue | ForEach-Object FullName | Sort-Object)
    foreach ($k in $OldPaths.Keys) { $Summary["same_path_as_released_$k"] = @($Summary["inheriting_paths"]) -contains $OldPaths[$k] }
    # (the package's own synch.exe as a Drive node of a scratch data folder, online: it listens on every interface without
    # a sign-in, as the Drive node does on a person's machine)
    $pkgSynch = @($Summary["inheriting_paths"] | Where-Object { $_ -like "*\synch.exe" })[0]
    $SyTmp = Join-Path $Work "synch-fw"
    if ($pkgSynch) {
      $null = Run-Bounded "8-synch-init" $pkgSynch @("--data-dir", $SyTmp, "init") 60
      $null = Run-Bounded "8-synch-start" $pkgSynch @("--data-dir", $SyTmp, "daemon", "start") 60
      Start-Sleep -Seconds 10
      $null = Run-Bounded "8-synch-status" $pkgSynch @("--data-dir", $SyTmp, "daemon", "status") 30
    }
    $Summary["firewall_profiles"] = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | ForEach-Object { "$($_.Name) enabled=$($_.Enabled) inbound=$($_.DefaultInboundAction) notify=$($_.NotifyOnListen)" })
    $procs = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $Summary["running_from_install"] = @($procs | ForEach-Object { "$($_.ProcessId) $($_.ExecutablePath)" })
    $byPid = @{}; foreach ($p in $procs) { $byPid[[int]$p.ProcessId] = $p.ExecutablePath }
    # (a query that fails throws; one that finds nothing is an empty set: the system says ObjectNotFound for it)
    $Endpoints = {
      param($kind)
      try { if ($kind -eq "TCP") { @(Get-NetTCPConnection -State Listen -ErrorAction Stop) } else { @(Get-NetUDPEndpoint -ErrorAction Stop) } }
      catch { if ("$($_.CategoryInfo.Category)" -eq "ObjectNotFound") { @() } else { throw "the $kind endpoints could not be read: $($_.Exception.Message)" } }
    }
    $Summary["listening"] = @(
      @(& $Endpoints "TCP" | Where-Object { $byPid.ContainsKey([int]$_.OwningProcess) } | ForEach-Object { "TCP $($_.LocalAddress):$($_.LocalPort) $($byPid[[int]$_.OwningProcess])" }) +
      @(& $Endpoints "UDP" | Where-Object { $byPid.ContainsKey([int]$_.OwningProcess) } | ForEach-Object { "UDP $($_.LocalAddress):$($_.LocalPort) $($byPid[[int]$_.OwningProcess])" })
    )
    $RulesAfter = & $RuleTable
    [System.IO.File]::WriteAllText((Join-Path $Logs "8-rules-before.txt"), ($RulesBefore -join "`n"))
    [System.IO.File]::WriteAllText((Join-Path $Logs "8-rules-after.txt"), ($RulesAfter -join "`n"))
    $Summary["rules_added"] = @($RulesAfter | Where-Object { $RulesBefore -notcontains $_ -and $_ -notmatch "comma drill:|as a person allowed it" })
    $Summary["rules_removed"] = @($RulesBefore | Where-Object { $RulesAfter -notcontains $_ })
    Say "rules added: $($Summary['rules_added'] -join ' ; ')"
    $after = @(Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue | Where-Object { $_.Program -like "*$AppId*" } | ForEach-Object Program | Sort-Object -Unique)
    $Summary["filters_after"] = $after
    $newFilters = @($after | Where-Object { @($Summary["filters_before"]) + @($Summary["allow_rules_made"] | ForEach-Object { ($_ -split " ", 2)[1] }) -notcontains $_ })
    $Summary["filters_new"] = $newFilters
    $Summary["rules_on_install"] = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | ForEach-Object { $r = $_; $f = $r | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue; if ($f -and $f.Program -like "*$AppId*") { "$($r.DisplayName) | $($r.Direction) $($r.Action) $($r.Profile) | $($f.Program)" } })
    $Summary["firewall_events"] = @(Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-Windows Firewall With Advanced Security/Firewall"; StartTime = $FwStart } -ErrorAction SilentlyContinue | Select-Object -First 40 | ForEach-Object { "$($_.TimeCreated.ToString('HH:mm:ss')) $($_.Id) $(($_.Message -split "`r?`n")[0..6] -join ' ')" })
    $Summary["security_wfp_events"] = @(Get-WinEvent -FilterHashtable @{ LogName = "Security"; Id = 5031, 5157, 5152; StartTime = $FwStart } -ErrorAction SilentlyContinue | Select-Object -First 20 | ForEach-Object { "$($_.TimeCreated.ToString('HH:mm:ss')) $($_.Id) $(($_.Message -split "`r?`n")[0..2] -join ' ')" })
    Say "inheriting paths: $($Summary['inheriting_paths'] | ConvertTo-Json -Compress)"
    Say "listening: $($Summary['listening'] -join ' ; ')"
    Say "new filters: $($newFilters -join ' ; ')"
    Say "rules on the install: $($Summary['rules_on_install'] -join ' ; ')"
    Say "firewall events: $($Summary['firewall_events'] -join ' ; ')"
    # (each program listening beyond loopback, and whether an inbound allow rule names its exact path)
    $allowIn = @(Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -ErrorAction SilentlyContinue | ForEach-Object { ($_ | Get-NetFirewallApplicationFilter).Program } | Where-Object { $_ -and $_ -ne "Any" } | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).ToLowerInvariant() })
    $outside = @($Summary["listening"] | Where-Object { $_ -notmatch " (127\.0\.0\.1|::1):" })
    $Summary["listening_beyond_loopback"] = @($outside | ForEach-Object { $path = ($_ -split " ", 3)[2]; "$_ | inbound allow rule for this path: $($allowIn -contains $path.ToLowerInvariant())" })
    Say "firewall profiles: $($Summary['firewall_profiles'] -join ' ; ')"
    Say "beyond loopback: $($Summary['listening_beyond_loopback'] -join ' ; ')"
    Verdict "8" "$($Scenario): what listens and what the firewall recorded are noted" $true "listening $(@($Summary['listening']).Count); new filters $($newFilters.Count); events $(@($Summary['firewall_events']).Count)"
    if ($Scenario -ceq "firewall") {
      $nonLoop = @($Summary["listening"] | Where-Object { $_ -notmatch " (127\.0\.0\.1|::1|\[::1\]):" })
      # ("TCP 0.0.0.0:4750 C:\...\x.exe": allowed when "TCP c:\...\x.exe" is one of the rules above)
      $Allowed = { param($line) $w = $line -split " ", 3; @($Summary["allow_rules_made"]) -ccontains "$($w[0]) $($w[2].ToLowerInvariant())" }
      $unallowed = @($nonLoop | Where-Object { -not (& $Allowed $_) })
      # (the judge itself, on a path the drill gave only an outbound block: it must not be taken as allowed)
      $probe = "UDP 0.0.0.0:1 $(Join-Path $InstallRoot 'Update.exe')"
      Verdict "8" "firewall: a listener whose path has only an outbound block is not taken as allowed" (-not (& $Allowed $probe)) "rules: $($Summary['allow_rules_made'] -join ' ; ')"
      Verdict "8" "firewall: nothing listens beyond loopback from a path the person had not allowed" ($unallowed.Count -eq 0) ($unallowed -join " ; ")
      $synchOut = @($nonLoop | Where-Object { $_ -match "\\synch\.exe$" })
      Verdict "8" "firewall: the package's synch.exe listens beyond loopback, each at a path and protocol the person allowed" ($synchOut.Count -gt 0 -and @($synchOut | Where-Object { -not (& $Allowed $_) }).Count -eq 0) ($synchOut -join " ; ")
    }
  }

  # ---- link. (drill only) an app link while the app is minimized, fresh, after its tray menu, after Quick Chat ------
  if ($Scenario -ceq "link") { . (Join-Path $PSScriptRoot "link.ps1") }
  # ---- drivelist. (drill only) Drive's node file listed while Task Files come in slow pages ---------------------------
  if ($Scenario -ceq "drivelist") { . (Join-Path $PSScriptRoot "drivelist.ps1") }

  # ---- 7. The inheriting build's own updates (drill mode), and the drill file ignored outside it ----------------------
  if ($Scenario -cin @("plain", "selfupdate")) { & $SelfUpdate }

  # ---- 6. Velopack's uninstall (Update.exe uninstall), the program still running: what it removes of the install folder ----------------------
  Section "6. uninstall"
  Install-Listing "before-uninstall"
  if (Test-Path -LiteralPath (Join-Path $InstallRoot "logs")) { Copy-Item -Recurse -Force -LiteralPath (Join-Path $InstallRoot "logs") -Destination (Join-Path $Logs "pion-logs-before-uninstall") }
  # (its output to files, not pipes: a helper it leaves behind holding a pipe would look like Update.exe hanging)
  $unOut = Join-Path $Logs "6-update-uninstall.out.log"
  $unSw = [System.Diagnostics.Stopwatch]::StartNew()
  $unP = Start-Process -FilePath (Join-Path $InstallRoot "Update.exe") -ArgumentList "uninstall" -PassThru -NoNewWindow -RedirectStandardOutput $unOut -RedirectStandardError (Join-Path $Logs "6-update-uninstall.err.log")
  $null = $unP.Handle
  $unCode = if ($unP.WaitForExit(120000)) { $unP.ExitCode } else { -999 }
  $un = @{ Code = $unCode; Ms = [int]$unSw.ElapsedMilliseconds }
  $Summary["uninstall_update_exe_processes_after"] = @(Get-Process -Name "Update" -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Id) $($_.Path)" })
  if ($unCode -eq -999) { Stop-Process -Id $unP.Id -Force -ErrorAction SilentlyContinue }
  $alive = $NewPid -gt 0 -and [bool](Get-Process -Id $NewPid -ErrorAction SilentlyContinue)
  Start-Sleep -Seconds 3
  Install-Listing "after-uninstall"
  $unLog = if (Test-Path -LiteralPath $unOut) { Get-Content -Raw -LiteralPath $unOut } else { "" }
  $Summary["uninstall_update_exe_exit"] = $un.Code
  Verdict "6" "Update.exe uninstall says it finished, the install folder gone but for Update.exe" (($unLog -match "Finished successfully") -and (@(Get-ChildItem -LiteralPath $InstallRoot -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -cne "Update.exe" }).Count -eq 0)) "exit $($un.Code), $($un.Ms) ms; the program $(if ($alive) { 'still runs' } else { 'is gone' }) after it"
  Verdict "6" "the Pion data directory outside the install folder is kept" (Test-Path -LiteralPath (Join-Path $PionData "electron-handoff.json"))
  $Summary["uninstall_left"] = @(if (Test-Path -LiteralPath $InstallRoot) { Get-ChildItem -LiteralPath $InstallRoot -Recurse -Force | ForEach-Object { $_.FullName.Substring($InstallRoot.Length) } })
} catch {
  if (-not $FwStopped) { Verdict "drill" "ran to its end" $false $_.Exception.Message }
} finally {
  # ---- 5. End the new program by its pid; gather the logs; look for the canary before anything is uploaded ---------
  Section "5. end"
  if ($NewPid -gt 0) { Stop-Process -Id $NewPid -Force -ErrorAction SilentlyContinue }
  foreach ($d in @((Join-Path $InstallRoot "logs"), (Join-Path $PionData "logs"))) {
    if (Test-Path -LiteralPath $d) {
      $dst = Join-Path $Logs ("pion-" + ($d.Replace($env:LOCALAPPDATA, "").Trim('\').Replace('\', '_')))
      Copy-Item -Recurse -Force -LiteralPath $d -Destination $dst
    }
  }
  # (where the program's logs went: Invar keeps them in %LOCALAPPDATA%\<app id>\logs, the Velopack install folder)
  $Summary["pion_logs_in_install_folder"] = Test-Path -LiteralPath (Join-Path $InstallRoot "logs")
  $Summary["install_folder_entries"] = @(Get-ChildItem -LiteralPath $InstallRoot -Force -ErrorAction SilentlyContinue | ForEach-Object Name)
  # (every file read whole; one that cannot be read fails as a leak does, and neither lets the logs be uploaded)
  $unread = @(); $leaks = @()
  foreach ($f in Get-ChildItem -LiteralPath $Logs -Recurse -File) {
    try { if ([System.IO.File]::ReadAllText($f.FullName) -cmatch $Canary) { $leaks += $f } } catch { $unread += $f.FullName.Substring($Logs.Length) }
  }
  Verdict "5" "every log file reads" ($unread.Count -eq 0) ($unread -join ", ")
  Verdict "5" "no log or journal holds the canary" ($leaks.Count -eq 0) (($leaks | ForEach-Object { $_.FullName.Substring($Logs.Length) }) -join ", ")
  foreach ($f in $leaks) { [System.IO.File]::WriteAllText($f.FullName, (Redact ([System.IO.File]::ReadAllText($f.FullName)))) }
  # (the upload's gate, which the workflow checks: written only when every file read and none held the canary)
  if ($unread.Count -eq 0 -and $leaks.Count -eq 0) { [System.IO.File]::WriteAllText((Join-Path $Work "scan-ok"), "ok`n") }
  $Summary["results"] = $Results
  $Summary["failed"] = @($Results | Where-Object { -not $_.ok }).Count
  [System.IO.File]::WriteAllText((Join-Path $Logs "drill-summary.json"), (Redact ($Summary | ConvertTo-Json -Depth 6)))
  if ($env:GITHUB_STEP_SUMMARY) {
    $md = @("## Windows upgrade drill", "", "| step | check | result | detail |", "|---|---|---|---|")
    foreach ($r in $Results) { $md += "| $($r.step) | $($r.check.Replace('|', '\|')) | $(if ($r.ok) { 'PASS' } else { '**FAIL**' }) | $($r.detail.Replace('|', '\|').Replace("`n", ' ')) |" }
    $md += ""; $md += "Program logs in the Velopack install folder: $($Summary['pion_logs_in_install_folder'])"
    $md += "Install folder before apply: $($Summary['install_folder_before_apply'] -join ', '); at the end: $($Summary['install_folder_entries'] -join ', ')"
    $md += "From Update.exe apply's start to the new window: $($Summary['apply_to_window_ms']) ms"
    $md += "System dialogs: not observable on an unattended runner (no interactive desktop is watched)."
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value (Redact ($md -join "`n"))
  }
}
$failed = @($Results | Where-Object { -not $_.ok }).Count
Say ""
Say "drill: $($Results.Count - $failed)/$($Results.Count) checks passed"
if ($failed -gt 0) { exit 1 }
