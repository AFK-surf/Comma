# Runs an own build's installer (`<name>-Setup.exe`, package-win.ps1) as the app's updater does (Restart now:
# `--updated /S --force-run --wait-pid <pid>`; the app quitting with an update ready: `--updated /S`) over an install
# whose old programs are still running, and checks what it leaves: the marked files (Comma.exe, the Drive node's
# resources\native\win32\x64\synch.exe, resources\build.json), which program it opened, its exit code, how the old
# programs ended. Nine cases, in parallel, each in a folder of its own (`/D=`, unquoted and last, as NSIS takes it):
#   1 the old Comma.exe ends by itself 5 s after: the new build is put in place and opened
#   2 the old Comma.exe never ends: it is ended at 30 s, the new build put in place and opened
#   3 the process id is another program's (outside the folder), and a Comma.exe of the folder that is not that process
#     runs with its helper, its image readable but not open to being ended: an app opened again, not the one that
#     asked, so neither it nor its helper is ended (nor the other program), nothing is written, the old Comma.exe is
#     opened again, exit 2
#   4 the old Comma.exe ends, the helper (synch.exe, as the Drive node a quit left running) stays: it is ended within
#     15 s, the new build put in place and opened
#   5 the old Comma.exe ends, a file that is no program (resources\build.json) is held: the install stops with a
#     non-zero exit, nothing is opened, no uninstaller written
#   6 no process id, no --force-run (the app quit with an update ready): a helper that would end by itself only after
#     33 s is ended within 15 s, the new build put in place, nothing opened
#   7 the old Comma.exe ends, the helper stays, and a program outside the folder holds Comma.exe's file (read, shared
#     only for reading): the helper is ended, the outside one is not and still holds it, nothing is written, the old
#     Comma.exe is opened again, exit 2
#   8 by hand (no --updated): the helper stays and is not ended, the folder waited for 30 s, nothing written, exit 2
#   9 no process id, two helpers stay, each kept by a debugger from going for 10 s once ended: the one reached first is
#     ended and the 5 s are gone by the other, which is not ended; nothing written, nothing opened, exit 2
# The old programs are update-wait-fixture.c (built with CC, LLVM clang), each start of which it records. Its work
# goes into a new folder under -Work (default RUNNER_TEMP or TEMP); nothing already there is removed. Exit 0 if every
# case held; each case's lines are printed. Writes the current user's uninstall entry, link scheme and Start menu
# shortcut as the installer does: run it on a throwaway runner.
#
#   pwsh clients/pion/packages/comma_desktop/scripts/update-wait-check.ps1 -Setup <Comma-...-Setup.exe> [-Work <dir>]
param(
  [Parameter(Mandatory = $true)][string]$Setup,
  [string]$Work = "",
  [string]$CC = "",
  # (one case of a run, in the run's folder: how the script runs itself)
  [int]$Case = 0,
  [string]$Run = ""
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Install([string]$Dir) {
  $a = "/S /D=$Dir"
  $p = Start-Process -FilePath $Setup -ArgumentList $a -PassThru
  if (-not $p.WaitForExit(180000)) { $p.Kill(); throw "installer did not end in 180 s ($a)" }
  $p.ExitCode
}
function Hash([string]$Path) { if (Test-Path -LiteralPath $Path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash } else { "" } }
function StartIds([string]$Exe) {
  $f = "$Exe.starts"
  @(if (Test-Path -LiteralPath $f) { Get-Content -LiteralPath $f | Where-Object { $_ } | ForEach-Object { [int]$_ } })
}

$TokenType = @'
using System;
using System.Runtime.InteropServices;
public static class UwcToken {
  [StructLayout(LayoutKind.Sequential, Pack = 4)] struct Priv { public uint Count; public long Luid; public uint Attr; }
  [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr p, uint access, out IntPtr t);
  [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValue(string sys, string name, out long luid);
  [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr t, bool none, ref Priv p, uint len, IntPtr prev, IntPtr plen);
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  // whether this process may end that one (PROCESS_TERMINATE)
  public static bool CanEnd(int pid) { IntPtr h = OpenProcess(1, false, pid); if (h == IntPtr.Zero) return false; CloseHandle(h); return true; }
  // "removed", "not held", or what failed
  public static string DropDebug() {
    IntPtr t;
    if (!OpenProcessToken(GetCurrentProcess(), 0x28, out t)) return "OpenProcessToken " + Marshal.GetLastWin32Error();
    try {
      long luid;
      if (!LookupPrivilegeValue(null, "SeDebugPrivilege", out luid)) return "LookupPrivilegeValue " + Marshal.GetLastWin32Error();
      Priv p = new Priv { Count = 1, Luid = luid, Attr = 4 };
      if (!AdjustTokenPrivileges(t, false, ref p, 0, IntPtr.Zero, IntPtr.Zero)) return "AdjustTokenPrivileges " + Marshal.GetLastWin32Error();
      return Marshal.GetLastWin32Error() == 1300 ? "not held" : "removed";
    } finally { CloseHandle(t); }
  }
}
'@

if ($Case -eq 0) {
  # (a runner's token may hold SeDebugPrivilege, which opens any process whatever it allows: a person's app has it not.
  # It is taken out of this run's token, which each case and each installer it starts inherit.)
  Add-Type -TypeDefinition $TokenType
  $dbg = [UwcToken]::DropDebug()
  Write-Host "update-wait-check: SeDebugPrivilege $dbg"
  if ($dbg -notin @("removed", "not held")) { throw "update-wait-check: could not take SeDebugPrivilege out: $dbg" }
  if (-not $Work) { $Work = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP } }
  $Setup = (Resolve-Path -LiteralPath $Setup).Path
  $Run = Join-Path $Work ("update-wait-{0:yyyyMMddHHmmss}-{1}" -f (Get-Date), $PID)
  if ($Run -match '\s') { throw "update-wait-check: the work folder must have no spaces (NSIS takes /D= unquoted): $Run" }
  if (Test-Path -LiteralPath $Run) { throw "update-wait-check: $Run is there already" }
  New-Item -ItemType Directory -Path $Run | Out-Null
  if (-not $CC) { $CC = if ($env:CC) { $env:CC } else { "clang" } }
  & $CC -O2 -o (Join-Path $Run "fixture.exe") (Join-Path $PSScriptRoot "update-wait-fixture.c")
  if ($LASTEXITCODE -ne 0) { throw "update-wait-check: the fixture did not build" }
  $rc = Install (Join-Path $Run "ref")
  if ($rc -ne 0) { throw "update-wait-check: installing the reference folder exited $rc" }
  $t0 = Get-Date
  $runs = foreach ($n in 1..9) {
    $log = Join-Path $Run "case$n.log"
    $p = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow -RedirectStandardOutput $log -RedirectStandardError "$log.err" `
      -ArgumentList @("-NoProfile", "-File", $PSCommandPath, "-Setup", $Setup, "-Run", $Run, "-Case", "$n")
    [pscustomobject]@{ N = $n; P = $p; Log = $log }
  }
  $fail = 0
  foreach ($r in $runs) {
    if (-not $r.P.WaitForExit(300000)) { $r.P.Kill(); Write-Host "case $($r.N): did not end in 300 s"; $fail = 1 }
    elseif ($r.P.ExitCode -ne 0) { $fail = 1 }
    Get-Content -LiteralPath $r.Log, "$($r.Log).err" -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "case $($r.N): $_" }
  }
  Write-Host ("update-wait-check: {0:N0} s for the nine cases, {1}" -f ((Get-Date) - $t0).TotalSeconds, $(if ($fail) { "FAILED" } else { "all held" }))
  exit $fail
}

# ---- one case ----
$Fixture = Join-Path $Run "fixture.exe"
$Ref = Join-Path $Run "ref"
$Dir = Join-Path $Run "case$Case"
$App = Join-Path $Dir "Comma.exe"
$Json = Join-Path $Dir "resources\build.json"
$caseStart = Get-Date
# (what this case started, as process objects: only these are ended after)
$mine = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$hold = $null
$bad = 0
function Check([bool]$Ok, [string]$What) { if ($Ok) { Write-Host "ok   $What" } else { Write-Host "FAIL $What"; $script:bad = 1 } }
function Run([string]$Exe, [int]$Seconds, [string]$More = "") {
  $p = Start-Process -FilePath $Exe -ArgumentList "$Seconds $More".Trim() -PassThru -WindowStyle Hidden
  $null = $p.Handle  # (kept, so its exit code and time can be read once it is gone)
  $script:mine.Add($p)
  $p
}
# (a fixture started with more than its seconds: until it says that is in effect)
function Ready([System.Diagnostics.Process]$P, [string]$Exe) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while (-not (Test-Path -LiteralPath "$Exe.held")) {
    if ($P.HasExited) { throw "$Exe could not do what it was started for (exit $($P.ExitCode))" }
    if ($sw.Elapsed.TotalSeconds -gt 10) { throw "$Exe did not say it was ready in 10 s" }
    Start-Sleep -Milliseconds 50
  }
}
function Outside([string]$Name) {
  New-Item -ItemType Directory -Force -Path $outsideDir | Out-Null
  $e = Join-Path $outsideDir $Name
  Copy-Item -Force -LiteralPath $Fixture -Destination $e
  $e
}
try {
  $rc = Install $Dir
  if ($rc -ne 0) { throw "installing case $Case's folder exited $rc" }
  $Helper = Join-Path $Dir "resources\native\win32\x64\synch.exe"
  if (-not (Test-Path -LiteralPath $Helper)) { throw "the package has no Drive node at $Helper (pack it with -SynchBin)" }
  $RefHelper = Join-Path $Ref $Helper.Substring($Dir.Length + 1)
  # the old build: Comma.exe and the helper are the fixture, build.json says old; no uninstaller
  Copy-Item -Force -LiteralPath $Fixture -Destination $App
  Copy-Item -Force -LiteralPath $Fixture -Destination $Helper
  Set-Content -LiteralPath $Json -Value '{"old":true}' -NoNewline
  Remove-Item -Force -LiteralPath (Join-Path $Dir "Uninstall.exe")
  $old = @{ app = (Hash $App); helper = (Hash $Helper); json = (Hash $Json) }
  $new = @{ app = (Hash (Join-Path $Ref "Comma.exe")); helper = (Hash $RefHelper); json = (Hash (Join-Path $Ref "resources\build.json")) }

  $wait = $null
  $other = $null
  $held = $null
  $outside = $null
  $outsideDir = Join-Path $Run "case$Case-other"
  switch ($Case) {
    1 { $wait = Run $App 5 }
    2 { $wait = Run $App 600 }
    3 {
      # (the app opened again lets the installer read its image but not end it: what tells it apart is the read alone;
      # it ends by itself after 75 s, as it cannot be ended)
      $unnamed = Run $App 75 "--guard"
      Ready $unnamed $App
      Add-Type -TypeDefinition $TokenType
      if ([UwcToken]::CanEnd($unnamed.Id)) { throw "the app opened again can still be ended from here: its guard is not in effect" }
      $held = Run $Helper 600
      $wait = Run (Outside "Other.exe") 600
    }
    4 { $wait = Run $App 1; $held = Run $Helper 600 }
    5 { $wait = Run $App 1; $hold = [System.IO.File]::Open($Json, "Open", "ReadWrite", "None") }
    6 { $held = Run $Helper 33 }
    7 {
      $OtherExe = Outside "Other.exe"
      $outside = Run $OtherExe 600 "`"$App`""
      Ready $outside $OtherExe
      $wait = Run $App 1
      $held = Run $Helper 600
    }
    8 { $held = Run $Helper 600 }
    9 {
      # (two helpers, each under a debugger that keeps it from going for 10 s once it is ended: whichever the installer
      # reaches first takes the whole 5 s)
      $held = Run $Helper 600
      $second = Run $Helper 600
      $DebugExe = Outside "Debugger.exe"
      $DebugExe2 = Outside "Debugger2.exe"
      $debugger = Run $DebugExe 10 "--debug $($held.Id)"
      $debugger2 = Run $DebugExe2 10 "--debug $($second.Id)"
      Ready $debugger $DebugExe
      Ready $debugger2 $DebugExe2
    }
  }
  Start-Sleep -Milliseconds 500
  $setupArgs = if ($wait) { "--updated /S --force-run --wait-pid $($wait.Id) /D=$Dir" } elseif ($Case -eq 8) { "/S /D=$Dir" } else { "--updated /S /D=$Dir" }
  # (a second Comma.exe runs beside another case's: the app's own one-at-a-time handover is off for this test)
  $env:INVAR_NO_SINGLE_INSTANCE = "1"
  $setupStart = Get-Date
  $t = [Diagnostics.Stopwatch]::StartNew()
  $p = Start-Process -FilePath $Setup -ArgumentList $setupArgs -PassThru
  # (each Comma.exe of this folder seen running while the installer runs and 8 s after)
  $seen = @{}
  $until = $null
  $secs = 0
  while ($true) {
    foreach ($q in @(Get-Process -Name Comma -ErrorAction SilentlyContinue)) {
      try { if ($q.Path -ieq $App -and $q.StartTime -ge $setupStart -and -not $seen.ContainsKey($q.Id)) { $null = $q.Handle; $seen[$q.Id] = $q } } catch { }
    }
    if ($p.HasExited -and -not $until) { $secs = [math]::Round($t.Elapsed.TotalSeconds, 1); $until = $t.Elapsed.TotalSeconds + 8 }
    if ($until -and $t.Elapsed.TotalSeconds -ge $until) { break }
    if ($t.Elapsed.TotalSeconds -gt 150) { $p.Kill(); throw "the update did not end in 150 s" }
    Start-Sleep -Milliseconds 100
  }
  $took = [int]$p.ExitCode
  if ($hold) { $hold.Dispose(); $hold = $null }
  $fixtureIds = @(StartIds $App)
  $opened = @($seen.Values | Where-Object { $fixtureIds -notcontains $_.Id })
  foreach ($q in $seen.Values) { $mine.Add($q) }
  $reopened = $fixtureIds.Count - $(switch ($Case) { 6 { 0 } 8 { 0 } 9 { 0 } default { 1 } })
  $now = @{ app = (Hash $App); helper = (Hash $Helper); json = (Hash $Json) }
  $uninstaller = Test-Path -LiteralPath (Join-Path $Dir "Uninstall.exe")
  Write-Host "exit $took after $secs s; old Comma.exe opened again $reopened time(s); new build opened $($opened.Count) time(s)"
  $marksNew = $now.app -eq $new.app -and $now.helper -eq $new.helper -and $now.json -eq $new.json
  $marksOld = $now.app -eq $old.app -and $now.helper -eq $old.helper -and $now.json -eq $old.json
  switch ($Case) {
    { $_ -in 1, 2 } {
      Check ($took -eq 0) "exit 0"
      Check $marksNew "the three marked files are the new build's"
      Check $uninstaller "the uninstaller is written"
      Check ($opened.Count -gt 0) "the new build is opened"
      Check ($reopened -eq 0) "the old Comma.exe is not opened again"
      Check $wait.HasExited "the old Comma.exe is gone"
    }
    1 {
      $lived = ($wait.ExitTime - $setupStart).TotalSeconds
      Check ($wait.ExitCode -eq 0) "the old Comma.exe ended by itself (exit $($wait.ExitCode))"
      Check ($lived -ge 4) "it was not ended early ($([math]::Round($lived, 1)) s into the update)"
    }
    2 {
      $lived = ($wait.ExitTime - $setupStart).TotalSeconds
      Check ($wait.ExitCode -eq 1) "the old Comma.exe was ended by the installer (exit $($wait.ExitCode))"
      Check ($lived -ge 29.5 -and $lived -le 34) "it was ended at the 30 s limit ($([math]::Round($lived, 1)) s into the update)"
    }
    { $_ -in 3, 7, 8, 9 } {
      Check ($took -eq 2) "exit 2"
      Check $marksOld "the three marked files are still the old build's"
      Check (-not $uninstaller) "no uninstaller written"
      Check ($opened.Count -eq 0) "no new build opened"
    }
    { $_ -in 3, 7 } {
      Check ($reopened -eq 1) "the old Comma.exe is opened again"
      Check ($secs -ge 39) "the files were waited for 40 s ($secs s)"
    }
    3 {
      Check (-not $wait.HasExited) "the other program (the process id given) is not ended"
      Check (-not $unnamed.HasExited) "the folder's Comma.exe that did not ask is not ended"
      Check (-not $held.HasExited) "its helper is not ended"
    }
    { $_ -in 4, 6, 7 } {
      $lived = if ($held.HasExited) { ($held.ExitTime - $setupStart).TotalSeconds } else { -1 }
      Check ($held.HasExited -and $held.ExitCode -eq 1) "the helper was ended by the installer (exit $($held.ExitCode))"
      Check ($lived -ge 4.5 -and $lived -lt 15) "it was ended after the 5 s grace and within 15 s of the update ($([math]::Round($lived, 1)) s)"
    }
    { $_ -in 4, 6 } {
      Check ($took -eq 0) "exit 0"
      Check $marksNew "the three marked files are the new build's"
      Check $uninstaller "the uninstaller is written"
    }
    4 {
      Check ($opened.Count -gt 0) "the new build is opened"
      Check ($reopened -eq 0) "the old Comma.exe is not opened again"
    }
    7 {
      # (it closes its hold on Comma.exe's file only by ending)
      Check (-not $outside.HasExited) "the outside program is not ended and still holds Comma.exe's file"
    }
    8 {
      Check (-not $held.HasExited) "the helper is not ended"
      Check ($reopened -eq 0) "nothing is opened"
      Check ($secs -ge 29) "the files were waited for 30 s ($secs s)"
    }
    9 {
      $ended = @(@($held, $second) | Where-Object { $_.HasExited })
      $kept = @(@($held, $second) | Where-Object { -not $_.HasExited })
      Check ($ended.Count -eq 1 -and $ended[0].ExitCode -eq 1) "one helper was ended by the installer ($($ended.Count) ended)"
      # (its debugger's `.exit` is written as it is told the helper is ending: when the installer ended it)
      $dbg = if ($ended.Count -eq 1) { if ($ended[0].Id -eq $held.Id) { $DebugExe } else { $DebugExe2 } } else { "" }
      $told = if ($dbg -and (Test-Path -LiteralPath "$dbg.exit")) { (Get-Item -LiteralPath "$dbg.exit").LastWriteTime } else { $null }
      $endAt = if ($told) { [math]::Round(($told - $setupStart).TotalSeconds, 1) } else { -1 }
      $goneAfter = if ($told) { [math]::Round(($ended[0].ExitTime - $told).TotalSeconds, 1) } else { -1 }
      Write-Host "ended at $endAt s into the update, gone $goneAfter s after"
      Check ($endAt -ge 4.5 -and $endAt -lt 15) "it was ended after the 5 s grace ($endAt s)"
      Check ($goneAfter -ge 9) "it was gone only once its debugger let it go, 10 s later ($goneAfter s)"
      Check ($kept.Count -eq 1) "the other, reached after the 5 s had gone, is not ended"
      Check ($reopened -eq 0) "nothing is opened"
      Check ($secs -ge 39) "the files were waited for 40 s ($secs s)"
    }
    5 {
      Check ($took -ne 0) "a non-zero exit (got $took)"
      Check ($now.json -eq $old.json) "the held file is not written"
      Check (-not $uninstaller) "no uninstaller written"
      Check ($opened.Count -eq 0) "nothing of the new build opened"
      Check ($reopened -eq 0) "the old Comma.exe is not opened again"
    }
    6 { Check ($opened.Count -eq 0 -and $reopened -eq 0) "nothing is opened" }
  }
} catch {
  Write-Host "FAIL $($_.Exception.Message)"
  $bad = 1
} finally {
  if ($hold) { $hold.Dispose() }
  # (what this case started, and what the installer opened from this case's folder after the case began)
  foreach ($q in $mine) { try { if (-not $q.HasExited) { $q.Kill() } } catch { } }
  foreach ($id in (StartIds $App)) {
    $q = Get-Process -Id $id -ErrorAction SilentlyContinue
    try { if ($q -and $q.Path -ieq $App -and $q.StartTime -ge $caseStart) { $q.Kill() } } catch { }
  }
}
exit $bad
