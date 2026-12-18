# Hop 2 under faults (twohop.ps1 -Hop2Fault, scenarios twohoph1 / twohoph2): dot-sourced by twohop.ps1 and run in
# its T7 once the transition build has the fix downloaded and its ledger says ready. Uses twohop.ps1's names
# ($InstallRoot, $PionData, $Logs, $Work, $ExeName, $FeedFile, $InheritPath, $Trans, $FixPkg, $Summary, Verdict, Say,
# Section, Read-Shared, Sq-Version, Check-Station, Check-Drive, Vault-Holds, Run-Bounded).
#
# H1, the old process does not end: a stand-in in current\ that ignores being asked to end and leaves by itself after
#   90 s is the process Update.exe is told to wait for, with the arguments the transition build's Velopack library
#   gives it (apply --package --waitPid --root --packageDir; restart on). The real transition build, its station and
#   its Drive node keep running. Shown: how long Update.exe waits, that it ends the stand-in and every other program
#   under the install root, that current\ becomes the fix and the fix is started, and how many seconds the fix's local
#   service and Drive node take to come back.
# H2, the swap cannot happen: a process outside the install root holds current\<exe> open without delete sharing for
#   90 s while the transition build's own start hands the fix to Update.exe. Shown: Update.exe gives up, current\ is
#   as it was and the transition build is started again and works; then what the person sees, whether a later start
#   tries again once the hold is gone, and whether the same apply succeeds then (Update.exe started as the button
#   starts it: no button can be clicked on a runner).

$Hop2HoldSeconds = 90
$Hop2Packages = Join-Path $InstallRoot "packages"

function Hop2-VeloLines() {
  @(Get-ChildItem -LiteralPath (Join-Path $RealLocal "velopack") -Filter "*.log" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | ForEach-Object {
    $fs = $null
    try { $fs = [System.IO.File]::Open($_.FullName, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete); ([System.IO.StreamReader]::new($fs).ReadToEnd()) -split "`r?`n" } catch { } finally { if ($fs) { $fs.Dispose() } }
  })
}
# (the Velopack log's lines written since $Mark lines were there, those that matter here)
function Hop2-VeloSince([int]$Mark) {
  @(Hop2-VeloLines | Select-Object -Skip $Mark | Where-Object { $_ -cmatch 'Waiting|wait for process|Killing|Skipping killing|Retrying|Unable to|applied successfully|Applying package|Backing up|Replacing current|An error|Apply error|Error applying|Starting|start_package|Command: Apply|Wait:|Restart:' })
}
function Hop2-RootProcs() {
  @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) } | ForEach-Object {
    [pscustomobject]@{ pid = [int]$_.ProcessId; name = $_.Name; path = $_.ExecutablePath; created = $_.CreationDate }
  })
}
function Hop2-AppProcs() { @(Hop2-RootProcs | Where-Object { $_.path -ieq (Join-Path $InstallRoot "current\$ExeName") }) }
function Hop2-Json([string]$Name) { $f = Join-Path $PionData $Name; if (Test-Path -LiteralPath $f) { try { return (Read-Shared $f | ConvertFrom-Json) } catch { } }; $null }
function Hop2-Shot([string]$Name) {
  try {
    Add-Type -AssemblyName System.Drawing, System.Windows.Forms
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = [System.Drawing.Bitmap]::new($b.Width, $b.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $bmp.Save((Join-Path $Logs "$Name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    "$Name.png"
  } catch { "no screenshot: $($_.Exception.Message)" }
}
# (the app's own log lines about updates since $Since, from its host and data logs)
function Hop2-AppUpdateLines() {
  @(foreach ($d in @((Join-Path $PionData "host\logs"), (Join-Path $PionData "logs"), (Join-Path $InstallRoot "logs"))) {
    if (Test-Path -LiteralPath $d) {
      foreach ($f in Get-ChildItem -LiteralPath $d -Filter "log-*.log" -File -ErrorAction SilentlyContinue) {
        try { (Read-Shared $f.FullName) -split "`r?`n" | Where-Object { $_ -cmatch '(?i)velopack|update' } } catch { }
      }
    }
  })
}
# Seconds from $Since until the local service is back (a station process from current\resources started after it and
# run\station.json written after it) and until the Drive node answers (`synch id` on the data folder's node).
function Hop2-Recovery([datetime]$Since, [int]$Seconds) {
  $sj = Join-Path $PionData "station\run\station.json"
  $sy = Join-Path $PionData "synchronicity"
  $out = [ordered]@{ station_s = $null; drive_process_s = $null; drive_answers_s = $null; drive_process = "" }
  $d = $Since.AddSeconds($Seconds); $nextId = Get-Date
  while ((Get-Date) -lt $d -and ($null -eq $out.station_s -or $null -eq $out.drive_answers_s)) {
    $el = [math]::Round(((Get-Date) - $Since).TotalSeconds, 1)
    $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.CreationDate -gt $Since })
    if ($null -eq $out.station_s) {
      $st = @($procs | Where-Object { $_.ExecutablePath -ilike (Join-Path $InstallRoot "current\resources\*") -and $_.Name -in @("comma-station.exe", "comma-station-w.exe", "node.exe") })
      if ($st.Count -and (Test-Path -LiteralPath $sj) -and (Get-Item -LiteralPath $sj).LastWriteTime -gt $Since) { $out.station_s = $el }
    }
    if ($null -eq $out.drive_process_s) {
      $sp = @($procs | Where-Object { $_.Name -ilike "synch*.exe" -and $_.ExecutablePath.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) })
      if ($sp.Count) { $out.drive_process_s = $el; $out.drive_process = $sp[0].ExecutablePath }
    }
    if ($null -eq $out.drive_answers_s -and (Get-Date) -ge $nextId -and (Test-Path -LiteralPath $sy)) {
      $r = Run-Bounded "hop2-synch-id" $Synch @("--data-dir", $sy, "id") 10
      if ($r.Code -eq 0) { $out.drive_answers_s = [math]::Round(((Get-Date) - $Since).TotalSeconds, 1) }
      $nextId = (Get-Date).AddSeconds(2)
    }
    Start-Sleep -Milliseconds 500
  }
  $out
}
# The arguments the transition build's Velopack library gives Update.exe (lib-rust manager.rs unsafe_apply_updates:
# apply --package <packages\file> [--waitPid <pid>] --root <root> --packageDir <packages>; restart on, not silent).
function Hop2-ApplyArgs([int]$WaitPid) {
  $a = @("apply", "--package", (Join-Path $Hop2Packages $FixPkg.file))
  if ($WaitPid -gt 0) { $a += @("--waitPid", "$WaitPid") }
  $a + @("--root", $InstallRoot, "--packageDir", $Hop2Packages)
}

function Invoke-Hop2H1() {
  Section "H1. the old process does not end for $Hop2HoldSeconds s"
  # (the stand-in: a console program that ignores Ctrl+C, Ctrl+Break and close, notes its start, sleeps, notes its end)
  $src = @'
using System; using System.IO; using System.Threading; using System.Runtime.InteropServices;
public static class Hold {
  public delegate bool Handler(int t);
  [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(Handler h, bool add);
  static Handler keep = t => true;
  public static int Main(string[] a) {
    SetConsoleCtrlHandler(keep, true);
    File.AppendAllText(a[1], "started " + DateTime.UtcNow.ToString("o") + "\n");
    Thread.Sleep(int.Parse(a[0]) * 1000);
    File.AppendAllText(a[1], "ended by itself " + DateTime.UtcNow.ToString("o") + "\n");
    return 0;
  }
}
'@
  $srcFile = Join-Path $Work "hold.cs"; $built = Join-Path $Work "hold.exe"
  [System.IO.File]::WriteAllText($srcFile, $src)
  $cmd = "Add-Type -TypeDefinition ([System.IO.File]::ReadAllText('$srcFile')) -OutputAssembly '$built' -OutputType ConsoleApplication"
  $c = Run-Bounded "H1-build-hold" "powershell.exe" @("-NoProfile", "-NonInteractive", "-Command", $cmd) 120
  $hold = Join-Path $InstallRoot "current\comma-hold.exe"
  if (Test-Path -LiteralPath $built) { Copy-Item -LiteralPath $built -Destination $hold -Force }
  Verdict "H1" "the stand-in is built and put in current\" (Test-Path -LiteralPath $hold) "build exit $($c.Code)"
  if (-not (Test-Path -LiteralPath $hold)) { return }
  $mark = Join-Path $Work "hold-mark.txt"
  $before = @(Hop2-RootProcs)
  $Summary["h1_root_processes_before"] = @($before | ForEach-Object { "$($_.pid) $($_.name) $($_.path)" })
  $h = Start-Process -FilePath $hold -ArgumentList @("$Hop2HoldSeconds", $mark) -WindowStyle Hidden -PassThru
  $null = $h.Handle
  Start-Sleep -Seconds 2
  Verdict "H1" "the stand-in runs from current\ and has noted its start" (-not $h.HasExited -and (Test-Path -LiteralPath $mark)) "pid $($h.Id)"
  $vmark = @(Hop2-VeloLines).Count
  $args1 = Hop2-ApplyArgs $h.Id
  $Summary["h1_update_args"] = $args1 -join " "
  $t0 = Get-Date
  $u = Start-Process -FilePath (Join-Path $InstallRoot "Update.exe") -ArgumentList $args1 -PassThru
  $null = $u.Handle
  $gone = [ordered]@{}; $holdGone = $null; $sqAt = $null; $updEnd = $null; $newApp = $null
  while (((Get-Date) - $t0).TotalSeconds -lt 300) {
    $el = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    if ($null -eq $holdGone -and $h.HasExited) { $holdGone = $el }
    foreach ($p in $before) { if (-not $gone.Contains("$($p.pid)") -and -not (Get-Process -Id $p.pid -ErrorAction SilentlyContinue)) { $gone["$($p.pid)"] = "$($p.name) gone at $el s" } }
    if ($null -eq $sqAt -and (Sq-Version) -ceq $FixPkg.version) { $sqAt = $el }
    if ($null -eq $updEnd -and $u.HasExited) { $updEnd = $el }
    # (only once Update.exe has ended, and only a live one: Velopack's short `--veloapp-updated` hook runs the same exe
    # before Update.exe starts the fix)
    if ($null -eq $newApp -and $null -ne $updEnd) { $n = @(Hop2-AppProcs | Where-Object { $_.created -gt $t0 -and (Get-Process -Id $_.pid -ErrorAction SilentlyContinue) }); if ($n.Count) { $newApp = [ordered]@{ s = $el; pid = $n[0].pid } } }
    if ($null -ne $holdGone -and $null -ne $sqAt -and $null -ne $updEnd -and $null -ne $newApp) { break }
    Start-Sleep -Milliseconds 100
  }
  $marked = if (Test-Path -LiteralPath $mark) { [System.IO.File]::ReadAllText($mark).Trim() -replace "`n", " | " } else { "" }
  $holdCode = if ($h.HasExited) { $h.ExitCode } else { "running" }
  $updCode = if ($u.HasExited) { $u.ExitCode } else { "running" }
  $Summary["h1"] = [ordered]@{
    stand_in_gone_s = $holdGone; stand_in_exit_code = $holdCode; stand_in_marks = $marked
    sq_version_fix_s = $sqAt; update_exe_ended_s = $updEnd; update_exe_exit_code = $updCode
    fix_started_s = $(if ($newApp) { $newApp.s }); root_processes_gone = $gone
  }
  [System.IO.File]::WriteAllText((Join-Path $Logs "H1-velopack-lines.txt"), ((Hop2-VeloSince $vmark) -join "`n"))
  $Summary["h1_velopack_lines"] = @(Hop2-VeloSince $vmark)
  Verdict "H1" "Update.exe waits for the stand-in about 60 s: it is still there at 55 s" ($null -ne $holdGone -and $holdGone -ge 55) "gone at $holdGone s"
  Verdict "H1" "Update.exe ends the stand-in before its own $Hop2HoldSeconds s are up (exit code 1, no 'ended by itself' note)" ($null -ne $holdGone -and $holdGone -lt $Hop2HoldSeconds -and "$holdCode" -eq "1" -and $marked -notmatch "ended by itself") "gone at $holdGone s, exit code $holdCode; marks: $marked"
  Verdict "H1" "current\sq.version becomes $($FixPkg.version)" ($null -ne $sqAt) "at $sqAt s"
  Verdict "H1" "Update.exe ends with 0 and starts the fix" ("$updCode" -eq "0" -and $null -ne $newApp) "Update.exe ended at $updEnd s, code $updCode; fix started at $(if ($newApp) { "$($newApp.s) s, pid $($newApp.pid)" } else { 'never' })"
  $others = @($before | Where-Object { $_.pid -ne $h.Id })
  Verdict "H1" "every other program under the install root (the transition build, its station, its Drive node) was ended too" (@($others | Where-Object { -not $gone.Contains("$($_.pid)") }).Count -eq 0) (($gone.Values) -join "; ")
  if ($newApp) {
    # (the fix seen may have ended since: then the newest live one; `$null.StartTime` throws under StrictMode)
    $proc = Get-Process -Id $newApp.pid -ErrorAction SilentlyContinue
    if (-not $proc) { $alive = @(Hop2-AppProcs | Where-Object { $_.created -gt $t0 -and (Get-Process -Id $_.pid -ErrorAction SilentlyContinue) } | Sort-Object created | Select-Object -Last 1); if ($alive.Count) { $proc = Get-Process -Id $alive[0].pid -ErrorAction SilentlyContinue } }
    $since = if ($proc) { $proc.StartTime } else { $t0.AddSeconds($newApp.s) }
    $rec = Hop2-Recovery $since 180
    $Summary["h1_recovery"] = $rec
    Verdict "H1" "the fix's local service is back (station process, station.json written)" ($null -ne $rec.station_s) "$($rec.station_s) s after the fix started"
    Verdict "H1" "the fix's Drive node answers" ($null -ne $rec.drive_answers_s) "process seen at $($rec.drive_process_s) s ($($rec.drive_process)); answers at $($rec.drive_answers_s) s after the fix started"
    $run = Hop2-Json "running.json"
    Verdict "H1" "running.json says the fix runs" ($run -and "$($run.sqVersion)" -ceq $FixPkg.version) $(if ($run) { $run | ConvertTo-Json -Compress } else { "none" })
    Verdict "H1" "the vault still opens and holds the account" (Vault-Holds)
    Check-Drive "H1"
    $script:FinalOnline = $true
    $Hops.hop2.applied = $true
  }
  $Hops.hop2.after = Sq-Version
}

function Invoke-Hop2H2() {
  Section "H2. current\$ExeName held open by a process outside the install root for $Hop2HoldSeconds s"
  $exe = Join-Path $InstallRoot "current\$ExeName"
  $mark = Join-Path $Work "h2-hold-mark.txt"
  if (Test-Path -LiteralPath $mark) { Remove-Item -LiteralPath $mark -Force -ErrorAction SilentlyContinue }
  $stopFlag = $null
  if ($ThirdPkg) {
    $stopFlag = Join-Path $Work "h2-hold-stop.flag"
    if (Test-Path -LiteralPath $stopFlag) { Remove-Item -LiteralPath $stopFlag -Force -ErrorAction SilentlyContinue }
    $holdCmd = "`$ErrorActionPreference = 'Stop'; `$fs = [System.IO.File]::Open('$exe', 'Open', 'Read', 'Read'); Add-Content -LiteralPath '$mark' ('held ' + (Get-Date).ToUniversalTime().ToString('o')); `$lim = (Get-Date).AddSeconds(600); while ((Get-Date) -lt `$lim -and -not (Test-Path -LiteralPath '$stopFlag')) { Start-Sleep -Milliseconds 200 }; `$fs.Dispose(); Add-Content -LiteralPath '$mark' ('released ' + (Get-Date).ToUniversalTime().ToString('o'))"
  } else {
    $holdCmd = "`$ErrorActionPreference = 'Stop'; `$fs = [System.IO.File]::Open('$exe', 'Open', 'Read', 'Read'); Add-Content -LiteralPath '$mark' ('held ' + (Get-Date).ToUniversalTime().ToString('o')); Start-Sleep -Seconds $Hop2HoldSeconds; `$fs.Dispose(); Add-Content -LiteralPath '$mark' ('released ' + (Get-Date).ToUniversalTime().ToString('o'))"
  }
  $holder = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @("-NoProfile", "-NonInteractive", "-EncodedCommand", [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($holdCmd))) -WindowStyle Hidden -PassThru
  $null = $holder.Handle
  try {
  $d = (Get-Date).AddSeconds(20); while ((Get-Date) -lt $d -and -not ((Test-Path -LiteralPath $mark) -and ([System.IO.File]::ReadAllText($mark) -match "held"))) { Start-Sleep -Milliseconds 200 }
  $heldAt = Get-Date
  Verdict "H2" "a process outside the install root holds current\$ExeName open without delete sharing" ((Test-Path -LiteralPath $mark) -and ([System.IO.File]::ReadAllText($mark) -match "held") -and -not $holder.HasExited) "holder pid $($holder.Id): $((Get-Process -Id $holder.Id -ErrorAction SilentlyContinue).Path)"
  $vmark = @(Hop2-VeloLines).Count
  $before = @(Hop2-RootProcs)
  $Summary["h2_root_processes_before"] = @($before | ForEach-Object { "$($_.pid) $($_.name) $($_.path)" })
  # (as T7 does: the program ended and started again; its start hands the ready fix to Update.exe)
  foreach ($p in @(Hop2-AppProcs)) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 2
  $t0 = Get-Date
  $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
  $seenUpd = $null; $updGone = $null; $apps = [ordered]@{}
  while (((Get-Date) - $t0).TotalSeconds -lt 150) {
    $el = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $upd = @(Get-Process -Name "Update" -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq (Join-Path $InstallRoot "Update.exe") })
    if ($upd.Count -and $null -eq $seenUpd) { $seenUpd = $el }
    if ($null -ne $seenUpd -and -not $upd.Count -and $null -eq $updGone) { $updGone = $el }
    foreach ($a in @(Hop2-AppProcs | Where-Object { $_.created -gt $t0 })) { if (-not $apps.Contains("$($a.pid)")) { $apps["$($a.pid)"] = "seen at $el s" } }
    if ($null -ne $updGone -and ((Get-Date) - $t0).TotalSeconds -gt $updGone + 10) { break }
    Start-Sleep -Milliseconds 200
  }
  $vl = @(Hop2-VeloSince $vmark)
  [System.IO.File]::WriteAllText((Join-Path $Logs "H2-velopack-lines.txt"), ($vl -join "`n"))
  $Summary["h2_velopack_lines"] = $vl
  $Summary["h2"] = [ordered]@{ update_exe_seen_s = $seenUpd; update_exe_gone_s = $updGone; app_processes_after_start = $apps }
  Verdict "H2" "Update.exe gives up: its log says the swap could not start" (@($vl | Where-Object { $_ -cmatch "Unable to start the update" }).Count -gt 0) "Update.exe seen at $seenUpd s, gone at $updGone s"
  Verdict "H2" "current\ is as it was: sq.version still $($Trans.version), its program in place" ((Sq-Version) -ceq $Trans.version -and (Test-Path -LiteralPath $exe)) "sq.version '$(Sq-Version)'"
  # (the transition build started again by Update.exe: a process from current\ started after Update.exe ended)
  $run = $null; $d = (Get-Date).AddSeconds(60)
  while ((Get-Date) -lt $d) {
    $run = Hop2-Json "running.json"
    if ($run -and "$($run.sqVersion)" -ceq $Trans.version -and (Get-Process -Id $run.pid -ErrorAction SilentlyContinue) -and (Get-Process -Id $run.pid).StartTime -gt $t0) { break }
    Start-Sleep -Milliseconds 500
  }
  $reopened = $run -and "$($run.sqVersion)" -ceq $Trans.version -and (Get-Process -Id $run.pid -ErrorAction SilentlyContinue) -and (Get-Process -Id $run.pid).StartTime -gt $t0
  Verdict "H2" "the transition build is started again and runs (running.json)" $reopened $(if ($run) { $run | ConvertTo-Json -Compress } else { "none" })
  if ($reopened) {
    $since = (Get-Process -Id $run.pid).StartTime
    $rec = Hop2-Recovery $since 150
    $Summary["h2_recovery_after_failed_swap"] = $rec
    Verdict "H2" "its local service is back (station process, station.json written)" ($null -ne $rec.station_s) "$($rec.station_s) s after it started again"
    Verdict "H2" "its Drive node answers" ($null -ne $rec.drive_answers_s) "$($rec.drive_answers_s) s after it started again"
    Verdict "H2" "the vault still opens and holds the account" (Vault-Holds)
  }
  # ① what the person sees: the ledger, the program's own update lines, the screen once its next check has run
  Start-Sleep -Seconds 20
  $l1 = Hop2-Json "velopack-candidate.json"
  $Summary["h2_ledger_after_failure"] = $l1
  $Summary["h2_screen_after_failure"] = Hop2-Shot "H2-1-after-failure"
  [System.IO.File]::WriteAllText((Join-Path $Logs "H2-1-app-update-lines.txt"), ((Hop2-AppUpdateLines) -join "`n"))
  Say "H2 ①: ledger after the failure: $(if ($l1) { $l1 | ConvertTo-Json -Compress } else { 'none' })"
  Verdict "H2" "① ledger after failed swap records $($FixPkg.version) as failed" ($null -ne $l1 -and "$($l1.version)" -ceq $FixPkg.version -and "$($l1.state)" -ceq "failed") $(if ($l1) { $l1 | ConvertTo-Json -Compress } else { "none" })
  # ② the hold let go; a later start, as a person's next launch: bounded auto-retry applies the previously failed fix
  if ($ThirdPkg) {
    # When testing H2+ ($ThirdPkg supersedes a permanently-failed fix), keep the single controlled holder alive across
    # both bounded next-start auto-retries, assert each retry fails under hold with start-retry count 1 and 2 while
    # sq.version stays $Trans.version, then release the hold cleanly before Invoke-Hop2Third.
    for ($retryIdx = 1; $retryIdx -le 2; $retryIdx++) {
      foreach ($p in @(Hop2-AppProcs)) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
      Start-Sleep -Seconds 2
      $tr = Get-Date
      $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
      $lr = $null; $retryCount = 0; $retryMatched = $false
      while (((Get-Date) - $tr).TotalSeconds -lt 90) {
        $lr = Hop2-Json "velopack-candidate.json"
        if ($lr -and "$($lr.version)" -ceq $FixPkg.version -and "$($lr.state)" -ceq "failed") {
          $retryCount = @($lr.attempts | Where-Object { $_.how -ceq "start-retry" -and $_.result -ceq "failed" }).Count
          if ($retryCount -ge $retryIdx) { $retryMatched = $true; break }
        }
        Start-Sleep -Milliseconds 500
      }
      $stillHeld = -not $holder.HasExited
      $sqNow = Sq-Version
      Verdict "H2+" "auto-retry #$retryIdx fails under hold (start-retry count=$retryIdx, sq.version still $($Trans.version))" ($retryMatched -and $stillHeld -and $retryCount -eq $retryIdx -and $sqNow -ceq $Trans.version) "count=$retryCount, held=$stillHeld, sq='$sqNow', ledger=$(if ($lr) { $lr | ConvertTo-Json -Compress } else { 'none' })"
    }
    [System.IO.File]::WriteAllText($stopFlag, "stop")
    $null = $holder.WaitForExit(30000)
    $holdReleased = $holder.HasExited -and $holder.ExitCode -eq 0 -and (Test-Path -LiteralPath $mark) -and ([System.IO.File]::ReadAllText($mark) -match "released")
    Verdict "H2" "the hold is let go" $holdReleased "exit=$(if ($holder.HasExited) { $holder.ExitCode } else { 'running' }); $(if (Test-Path -LiteralPath $mark) { [System.IO.File]::ReadAllText($mark).Trim() -replace "`r?`n", ' | ' } else { 'no mark' })"
    $lExhausted = Hop2-Json "velopack-candidate.json"
    $exhaustCount = if ($lExhausted) { @($lExhausted.attempts | Where-Object { $_.how -ceq "start-retry" -and $_.result -ceq "failed" }).Count } else { 0 }
    Verdict "H2+" "fix ledger stays failed with 2 exhausted start-retries before switching feed to $($ThirdPkg.version)" ($null -ne $lExhausted -and "$($lExhausted.version)" -ceq $FixPkg.version -and "$($lExhausted.state)" -ceq "failed" -and $exhaustCount -eq 2) $(if ($lExhausted) { $lExhausted | ConvertTo-Json -Compress } else { "none" })
    Invoke-Hop2Third
    return
  }
  $rest = $heldAt.AddSeconds($Hop2HoldSeconds + 5) - (Get-Date)
  if ($rest.TotalSeconds -gt 0) { Start-Sleep -Seconds ([math]::Ceiling($rest.TotalSeconds)) }
  $null = $holder.WaitForExit(30000)
  Verdict "H2" "the hold is let go" ($holder.HasExited -and $holder.ExitCode -eq 0 -and (Test-Path -LiteralPath $mark) -and ([System.IO.File]::ReadAllText($mark) -match "released")) "exit=$(if ($holder.HasExited) { $holder.ExitCode } else { 'running' }); $(if (Test-Path -LiteralPath $mark) { [System.IO.File]::ReadAllText($mark).Trim() -replace "`r?`n", ' | ' } else { 'no mark' })"
  $vmark2 = @(Hop2-VeloLines).Count
  foreach ($p in @(Hop2-AppProcs)) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 2
  $t2 = Get-Date
  $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
  $updAgain = $false
  $ok2 = $false
  while (((Get-Date) - $t2).TotalSeconds -lt 180) {
    if (@(Get-Process -Name "Update" -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq (Join-Path $InstallRoot "Update.exe") }).Count) { $updAgain = $true }
    if ((Sq-Version) -ceq $FixPkg.version) { $ok2 = $true; break }
    Start-Sleep -Milliseconds 500
  }
  $l2 = Hop2-Json "velopack-candidate.json"
  $Summary["h2_ledger_after_next_start"] = $l2
  $Summary["h2_screen_after_next_start"] = Hop2-Shot "H2-2-after-next-start"
  $Summary["h2_next_start"] = [ordered]@{ update_exe_started = $updAgain; applied = $ok2; sq_version = (Sq-Version); velopack_lines = @(Hop2-VeloSince $vmark2) }
  [System.IO.File]::WriteAllText((Join-Path $Logs "H2-2-app-update-lines.txt"), ((Hop2-AppUpdateLines) -join "`n"))
  Say "H2 ②: a start after the hold was let go: Update.exe started $updAgain; sq.version '$(Sq-Version)'; ledger $(if ($l2) { $l2 | ConvertTo-Json -Compress } else { 'none' })"
  Verdict "H2" "② the next start once the hold is gone auto-retries and applies $($FixPkg.version)" $ok2 "Update.exe started $updAgain; sq.version '$(Sq-Version)'"
  if ($ok2) {
    $ledgerPath = Join-Path $PionData "velopack-candidate.json"
    $run2 = $null; $p2 = $null; $ledgerCleared2 = $false; $d = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $d) {
      $run2 = Hop2-Json "running.json"
      $ledgerCleared2 = try { -not (Test-Path -LiteralPath $ledgerPath) } catch { $false }
      $p2 = if ($run2) { Get-Process -Id $run2.pid -ErrorAction SilentlyContinue } else { $null }
      if ($run2 -and "$($run2.sqVersion)" -ceq $FixPkg.version -and $p2 -and -not $p2.HasExited -and $p2.StartTime -gt $t2 -and $p2.Path -ieq $exe -and $ledgerCleared2) { break }
      Start-Sleep -Milliseconds 500
    }
    $p2 = if ($run2) { Get-Process -Id $run2.pid -ErrorAction SilentlyContinue } else { $null }
    $runs2 = $null -ne $run2 -and "$($run2.sqVersion)" -ceq $FixPkg.version -and $null -ne $p2 -and -not $p2.HasExited -and $p2.StartTime -gt $t2 -and $p2.Path -ieq $exe
    $ledgerCleared2 = try { -not (Test-Path -LiteralPath $ledgerPath) } catch { $false }
    $l2End = if ($ledgerCleared2) { $null } else { Hop2-Json "velopack-candidate.json" }
    $Summary["h2_ledger_after_next_start"] = $l2End
    Verdict "H2" "② the fix is started after next launch from current\ and runs (running.json)" $runs2 $(if ($run2) { "$($run2 | ConvertTo-Json -Compress); path=$(if ($p2) { $p2.Path } else { 'gone' }); start=$(if ($p2) { $p2.StartTime.ToUniversalTime().ToString('o') } else { 'gone' })" } else { "none" })
    Verdict "H2" "② velopack-candidate.json is cleared after successful auto-retry" $ledgerCleared2 $(if ($ledgerCleared2) { "removed" } elseif ($l2End) { $l2End | ConvertTo-Json -Compress } else { "still present (unreadable): $ledgerPath" })
    if ($runs2) { Check-Station "H2" $p2.StartTime }
    Verdict "H2" "② the vault still opens and holds the account" (Vault-Holds)
    if ($runs2 -and $ledgerCleared2) {
      $script:FinalOnline = $true
      $Hops.hop2.applied = $true
    }
    $Hops.hop2.after = Sq-Version
    return
  }
  # ③ fallback: manual apply if automatic next-start retry did not complete
  $app = @(Hop2-AppProcs | Sort-Object created | Select-Object -Last 1)
  $vmark3 = @(Hop2-VeloLines).Count
  $t3 = Get-Date
  $u = Start-Process -FilePath (Join-Path $InstallRoot "Update.exe") -ArgumentList (Hop2-ApplyArgs $(if ($app.Count) { $app[0].pid } else { 0 })) -PassThru
  $null = $u.Handle
  # (the button ends the program once Update.exe is started: Shell::feed_said VeloHandedOver -> on_quit)
  Start-Sleep -Seconds 1
  foreach ($p in $app) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
  $ok3 = Wait-Sq $FixPkg.version 180
  $null = $u.WaitForExit(60000)
  $vl3 = @(Hop2-VeloSince $vmark3)
  $Summary["h2_retry"] = [ordered]@{ applied = $ok3; seconds = [math]::Round(((Get-Date) - $t3).TotalSeconds, 1); update_exe_exit_code = $(if ($u.HasExited) { $u.ExitCode } else { "running" }); velopack_lines = $vl3 }
  Verdict "H2" "③ the same apply once the hold is gone: current\sq.version becomes $($FixPkg.version)" $ok3 "Update.exe exit $(if ($u.HasExited) { $u.ExitCode } else { 'running' })"
  if ($ok3) {
    $run3 = $null; $d = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $d) { $run3 = Hop2-Json "running.json"; if ($run3 -and "$($run3.sqVersion)" -ceq $FixPkg.version -and (Get-Process -Id $run3.pid -ErrorAction SilentlyContinue)) { break }; Start-Sleep -Milliseconds 500 }
    Verdict "H2" "③ the fix is started and runs (running.json)" ($run3 -and "$($run3.sqVersion)" -ceq $FixPkg.version) $(if ($run3) { $run3 | ConvertTo-Json -Compress } else { "none" })
    if ($run3) { Check-Station "H2" (Get-Process -Id $run3.pid).StartTime }
    Verdict "H2" "③ the vault still opens and holds the account" (Vault-Holds)
    $script:FinalOnline = $true
    $Hops.hop2.applied = $true
  }
  $Hops.hop2.after = Sq-Version
  } finally {
    if ($stopFlag -and -not (Test-Path -LiteralPath $stopFlag)) {
      try { [System.IO.File]::WriteAllText($stopFlag, "stop") } catch { }
    }
    if ($holder -and -not $holder.HasExited) {
      $null = $holder.WaitForExit(5000)
      if (-not $holder.HasExited) { Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue }
    }
  }
}

# After H2's failed swap (the fix's ledger failed, no retry at a start): a package newer than the fix appears in the feed
# beside it. A normal start must download it and make it the ready candidate, and a start hand it to Update.exe.
function Invoke-Hop2Third() {
  Section "H2+. a newer package ($($ThirdPkg.version)) appears while the fix is failed"
  $fixFeed = Get-Content -Raw -LiteralPath (Join-Path $FixPkg.dir $FeedFile) | ConvertFrom-Json
  $thirdFeed = Get-Content -Raw -LiteralPath (Join-Path $ThirdPkg.dir $FeedFile) | ConvertFrom-Json
  Copy-Item -LiteralPath (Join-Path $ThirdPkg.dir $ThirdPkg.file) -Destination (Join-Path $Hop2 $ThirdPkg.file) -Force
  [System.IO.File]::WriteAllText((Join-Path $Hop2 $FeedFile), (@{ Assets = @(@($fixFeed.Assets)[0], @($thirdFeed.Assets)[0]) } | ConvertTo-Json -Depth 4))
  $before = Hop2-Json "velopack-candidate.json"
  Verdict "H2+" "before: the fix's ledger is failed, current\ is the transition build" ($before -and "$($before.state)" -ceq "failed" -and "$($before.version)" -ceq $FixPkg.version -and (Sq-Version) -ceq $Trans.version) "ledger $(if ($before) { "$($before.version) $($before.state)" }); sq.version '$(Sq-Version)'"
  # (start 1: a person's next launch)
  $vm = @(Hop2-VeloLines).Count
  foreach ($p in @(Hop2-AppProcs)) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 2
  $t1 = Get-Date
  $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
  $l = $null; $applied1 = $null; $upd1 = $false
  while (((Get-Date) - $t1).TotalSeconds -lt 300) {
    $l = Hop2-Json "velopack-candidate.json"
    if (@(Get-Process -Name "Update" -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq (Join-Path $InstallRoot "Update.exe") }).Count) { $upd1 = $true }
    if ($null -eq $applied1 -and (Sq-Version) -ceq $ThirdPkg.version) { $applied1 = [math]::Round(((Get-Date) - $t1).TotalSeconds, 1) }
    if ($l -and "$($l.version)" -ceq $ThirdPkg.version -and "$($l.state)" -cin @("ready", "starting")) { break }
    Start-Sleep -Milliseconds 500
  }
  $readyAt = [math]::Round(((Get-Date) - $t1).TotalSeconds, 1)
  $got = Wait-Log ([regex]::Escape("https GET $Prefix$InheritPath/$($ThirdPkg.file) 200")) 5
  Verdict "H2+" "start 1: it downloads $($ThirdPkg.version) and its ledger becomes that version, ready" ($got -and $l -and "$($l.version)" -ceq $ThirdPkg.version -and "$($l.state)" -cin @("ready", "starting")) "at $readyAt s: $(if ($l) { $l | ConvertTo-Json -Compress } else { 'no ledger' })"
  # (the same launch: does it hand over by itself, or only at the next start? watched 30 s more)
  $d = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $d -and $null -eq $applied1) {
    if (@(Get-Process -Name "Update" -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq (Join-Path $InstallRoot "Update.exe") }).Count) { $upd1 = $true }
    if ((Sq-Version) -ceq $ThirdPkg.version) { $applied1 = [math]::Round(((Get-Date) - $t1).TotalSeconds, 1) }
    Start-Sleep -Milliseconds 500
  }
  $Summary["h2_third_start1"] = [ordered]@{ ready_s = $readyAt; update_exe_started = $upd1; applied_s = $applied1; velopack_lines = @(Hop2-VeloSince $vm) }
  Say "H2+ start 1: ledger ready at $readyAt s; Update.exe started in the same launch: $upd1; applied in it: $(if ($null -ne $applied1) { "$applied1 s" } else { 'no' })"
  # (start 2, when start 1 did not apply it: the next launch hands the ready candidate over)
  $t2 = $t1
  if ($null -eq $applied1) {
    $vm = @(Hop2-VeloLines).Count
    foreach ($p in @(Hop2-AppProcs)) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
    $t2 = Get-Date
    $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
    $ok = Wait-Sq $ThirdPkg.version 240
    $Summary["h2_third_start2"] = [ordered]@{ applied = $ok; seconds = [math]::Round(((Get-Date) - $t2).TotalSeconds, 1); velopack_lines = @(Hop2-VeloSince $vm) }
    Verdict "H2+" "start 2: the start hands it to Update.exe and current\sq.version becomes $($ThirdPkg.version)" $ok "after $([math]::Round(((Get-Date) - $t2).TotalSeconds, 1)) s"
  } else {
    Verdict "H2+" "current\sq.version becomes $($ThirdPkg.version) (in start 1)" $true "at $applied1 s"
  }
  if ((Sq-Version) -ceq $ThirdPkg.version) {
    $run = $null; $d = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $d) { $run = Hop2-Json "running.json"; if ($run -and "$($run.sqVersion)" -ceq $ThirdPkg.version -and (Get-Process -Id $run.pid -ErrorAction SilentlyContinue)) { break }; Start-Sleep -Milliseconds 500 }
    $runs = $run -and "$($run.sqVersion)" -ceq $ThirdPkg.version -and (Get-Process -Id $run.pid -ErrorAction SilentlyContinue)
    Verdict "H2+" "$($ThirdPkg.version) is started and runs (running.json)" $runs $(if ($run) { $run | ConvertTo-Json -Compress } else { "none" })
    if ($runs) {
      $rec = Hop2-Recovery (Get-Process -Id $run.pid).StartTime 150
      $Summary["h2_third_recovery"] = $rec
      Verdict "H2+" "its local service is back (station process, station.json written)" ($null -ne $rec.station_s) "$($rec.station_s) s after it started"
      Verdict "H2+" "its Drive node answers" ($null -ne $rec.drive_answers_s) "$($rec.drive_answers_s) s after it started"
    }
    Verdict "H2+" "the vault still opens and holds the account" (Vault-Holds)
    Check-Drive "H2+"
    $script:FinalOnline = [bool]$runs
    $Hops.hop2.applied = [bool]$runs
  }
  $Summary["h2_third_ledger_end"] = Hop2-Json "velopack-candidate.json"
  $Hops.hop2.after = Sq-Version
}

function Invoke-Hop2Fault([string]$Case) {
  $Hops.hop2.before = Sq-Version
  if ($Case -ceq "H1") { Invoke-Hop2H1 } else { Invoke-Hop2H2 }
}
