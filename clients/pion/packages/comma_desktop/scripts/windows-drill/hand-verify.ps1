# One package tried on a person's own Windows computer, by hand and offline: the packaging workflow's
# comma-pion-<channel>-win-x64-inherit artifact holds no Setup.exe, so the installed Comma's own Update.exe applies its
# nupkg, as twohop.ps1's T7h does on a runner. Then two cold starts, each watched, and one line that says it passed.
#
#   pwsh -File hand-verify.ps1 -PackagePath <surf.comma.desktop-<v>-prod-full.nupkg> -ExpectedVersion <v>
#     -ExpectedSha256 <64 hex> [-InstallRoot <dir>] [-Tester <name>] [-Machine <name>] [-VelopackLog <file>]
#   pwsh -File hand-verify.ps1 -RunId <run> ...        the package taken from that run with `gh`, the only step that asks
#                                                      GitHub; with -PackagePath this script asks no server for anything
#
# The receipt goes into a public pull request: it names neither the Windows account nor the computer, only Windows' version.
# -Tester and -Machine add a name the person chose to give. -VelopackLog has Update.exe write its log there, and not in the
# person's own %LOCALAPPDATA%\velopack (lsun-batch-verify.ps1, whose install is one of its own).
#
# The person may be signed in there, with their own data. So, unlike the drills on a throwaway runner, this script:
#   - writes only in a new folder of its own under %TEMP%, and has Update.exe change only the install folder. Of the data
#     folders it reads names, sizes and times (to show that the apply left them alone), running.json and the logs.
#     (Comma itself, started, writes its own data as at any start);
#   - begins only once the person has quit Comma from its icon by the clock: a Comma in use is never asked to end, and
#     while anything of the install folder runs, nothing is changed;
#   - ends no program of the install by force. Between its own two starts it has Comma end as an installer does (Quit-App
#     says how, and why not as the icon's Quit does);
#   - looks only at programs inside the install folder: a neighbour whose folder's name starts the same is not one;
#   - stops at the first thing that is not as expected, says whether the install was changed, and ends with 1.
# The second start is left open for the person to look at.
#
# Needs PowerShell 7 (winget install Microsoft.PowerShell), as the drills do. Beside it: restart-now.ps1 (windows and
# crashes) and settings-check.ps1 (the cache's line in the log). Its rules are held by hand-verify-check.ps1.
param(
  [string]$PackagePath = "",
  [string]$RunId = "",
  [string]$ExpectedVersion = "",
  [string]$ExpectedSha256 = "",
  [string]$InstallRoot = "",
  [string]$Tester = "",
  [string]$Machine = "",
  [string]$VelopackLog = ""
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot "restart-now.ps1")
. (Join-Path $PSScriptRoot "settings-check.ps1")

# (closing the window keeps Comma in the tray: after this long Windows asks it to end)
$CloseWaitMs = 20000
# (the app's quit takes 22 s at most; its station, told by its parent's end, stops after it)
$QuitWaitS = 90
$StartWaitS = 120
$ApplyWaitS = 300
# (`synch daemon stop` is given 20 s by Comma's own quit)
$DriveStopWaitS = 30
$DownloadWaitS = 180
$Restarts = 2

$Results = [System.Collections.Generic.List[object]]::new()
$Summary = [ordered]@{}
$script:Changed = $false
$script:HadLogin = $false

# (what is printed may be pasted into a chat: a home folder's name and an email address are left out)
function Redact([string]$Text) {
  $t = [regex]::Replace($Text, '(?i)([A-Z]:\\+Users\\+)[^\\/\r\n"'']+', '$1<user>')
  [regex]::Replace($t, '(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}', '<email>')
}
function Say([string]$Text) { Write-Host (Redact $Text) }
function Verdict([string]$Step, [string]$Check, [bool]$Ok, [string]$Detail = "") {
  $Results.Add([pscustomobject]@{ step = $Step; check = $Check; ok = $Ok })
  Say "[$(if ($Ok) { 'PASS' } else { 'FAIL' })] $Step :: $Check$(if ($Detail) { " ($Detail)" })"
}
# Nothing goes on past a check that failed.
function Settle([string]$Step) {
  $bad = @($Results | Where-Object { -not $_.ok })
  if ($bad.Count) { throw "$($Step): $(@($bad | ForEach-Object { $_.check }) -join '; ')" }
}

function On-Windows() { $IsWindows }
function Read-SharedBytes([string]$Path) {
  $fs = [System.IO.File]::Open($Path, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
  try { $m = [System.IO.MemoryStream]::new(); $fs.CopyTo($m); , $m.ToArray() } finally { $fs.Dispose() }
}
# GetString retains a UTF-8 BOM. The XML parser expects the declaration first.
function Read-Shared([string]$Path) { [System.Text.Encoding]::UTF8.GetString((Read-SharedBytes $Path)).TrimStart([char]0xFEFF) }

# Whether $Path is inside $Root: by whole folder names (surf.comma.desktop.staging is not inside surf.comma.desktop).
function Test-Inside([string]$Path, [string]$Root) {
  if (-not $Path -or -not $Root) { return $false }
  $sep = [System.IO.Path]::DirectorySeparatorChar
  $r = [System.IO.Path]::GetFullPath($Root).TrimEnd($sep) + $sep
  [System.IO.Path]::GetFullPath($Path).StartsWith($r, [System.StringComparison]::OrdinalIgnoreCase)
}
function Install-Procs() { @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and (Test-Inside $_.Path $InstallRoot) }) }
# Comma itself, without the processes it starts of its own program (the Electron app's renderers).
function Main-Procs() {
  $exe = Join-Path $InstallRoot "current\$ExeName"
  @(Install-Procs | Where-Object {
    $parent = ""
    try { if ($_.Parent) { $parent = "$($_.Parent.Path)" } } catch { }
    $_.Path -ieq $exe -and $parent -ine $exe
  })
}

function Proc-Names($Procs) { @($Procs | ForEach-Object { "$($_.Id) $(Split-Path -Leaf $_.Path)" }) -join ", " }

# What the package says it is, from its own nuspec.
function Read-Nupkg([string]$File) {
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = [System.IO.Compression.ZipFile]::OpenRead($File)
  try {
    $spec = @($zip.Entries | Where-Object { $_.FullName -like "*.nuspec" -and $_.FullName -notlike "*/*" })
    if ($spec.Count -ne 1) { throw "the package holds $($spec.Count) nuspec files, not one" }
    $r = [System.IO.StreamReader]::new($spec[0].Open())
    try { $m = ([xml]$r.ReadToEnd()).package.metadata } finally { $r.Dispose() }
    [pscustomobject]@{ id = "$($m.id)"; version = "$($m.version)" }
  } finally { $zip.Dispose() }
}
# What is installed, from the nuspec Velopack keeps beside the program; $null where there is none to read.
function Read-Installed() {
  $q = Join-Path $InstallRoot "current\sq.version"
  try { $m = ([xml](Read-Shared $q)).package.metadata; [pscustomobject]@{ id = "$($m.id)"; version = "$($m.version)" } } catch { $null }
}

# The app's names by its package id; another app's package is refused.
function App-Names([string]$Id) {
  $channel = switch -CaseSensitive ($Id) { "surf.comma.desktop" { "prod" } "surf.comma.desktop.staging" { "staging" } default { throw "'$Id' is not Comma's package" } }
  $prod = $channel -ceq "prod"
  [pscustomobject]@{
    channel = $channel
    exe = $(if ($prod) { "comma.exe" } else { "comma-staging.exe" })
    electron = $(if ($prod) { "@comma" } else { "@comma-staging" })
  }
}

# Every file under the data folders: its size and time. A folder that cannot be listed throws, rather than counting fewer.
function Data-Listing() {
  $seen = @{}
  foreach ($dir in @($PionData, $ElectronData)) {
    if (-not (Test-Path -LiteralPath $dir)) { continue }
    foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction Stop) { $seen[$f.FullName] = "$($f.Length) $($f.LastWriteTimeUtc.Ticks)" }
  }
  $seen
}
function Listing-Changes([hashtable]$Before, [hashtable]$After) {
  @(foreach ($k in $Before.Keys) { if (-not $After.ContainsKey($k)) { "gone: $k" } elseif ($After[$k] -cne $Before[$k]) { "changed: $k" } }) +
  @(foreach ($k in $After.Keys) { if (-not $Before.ContainsKey($k)) { "new: $k" } })
}

function Velopack-Logs() { if ($VelopackLog) { @(Get-Item -LiteralPath $VelopackLog -ErrorAction SilentlyContinue) } else { @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA "velopack") -Filter "*.log" -File -ErrorAction SilentlyContinue) } }
function Velopack-Mark() { $m = @{}; foreach ($f in Velopack-Logs) { $m[$f.FullName] = [int64]$f.Length }; $m }
# The lines Velopack's logs gained since the mark (a log shorter than then was begun anew: read whole).
function Velopack-Since([hashtable]$Mark) {
  @(foreach ($f in Velopack-Logs) {
    $bytes = Read-SharedBytes $f.FullName
    $from = if ($Mark.ContainsKey($f.FullName) -and $Mark[$f.FullName] -le $bytes.Length) { [int]$Mark[$f.FullName] } else { 0 }
    [System.Text.Encoding]::UTF8.GetString($bytes, $from, $bytes.Length - $from) -split "`r?`n" | Where-Object { $_ }
  })
}

# Windows' own way to have a program end for an installer: it is asked (WM_QUERYENDSESSION, WM_ENDSESSION), never ended.
# Only the processes given, each by its pid and its start, so a pid taken by another program since is not asked.
function Ask-ToEnd($Procs) {
  if (-not ("HandVerifyRm" -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text;
public static class HandVerifyRm {
  [StructLayout(LayoutKind.Sequential)] struct Unique { public uint Pid; public System.Runtime.InteropServices.ComTypes.FILETIME Start; }
  [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmStartSession(out uint session, uint flags, StringBuilder key);
  [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmRegisterResources(uint session, uint files, string[] names, uint apps, [In] Unique[] list, uint services, string[] serviceNames);
  [DllImport("rstrtmgr.dll")] static extern int RmShutdown(uint session, uint flags, IntPtr progress);
  [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint session);
  // 0, or the first error's number. (flags 0: no RmForceShutdown)
  public static int Ask(int[] pids, long[] starts) {
    uint s; int e = RmStartSession(out s, 0, new StringBuilder(33));
    if (e != 0) return e;
    try {
      var list = new Unique[pids.Length];
      for (int i = 0; i < pids.Length; i++) {
        list[i].Pid = (uint)pids[i];
        list[i].Start.dwLowDateTime = unchecked((int)starts[i]);
        list[i].Start.dwHighDateTime = (int)(starts[i] >> 32);
      }
      e = RmRegisterResources(s, 0, null, (uint)list.Length, list, 0, null);
      return e != 0 ? e : RmShutdown(s, 0, IntPtr.Zero);
    } finally { RmEndSession(s); }
  }
}
'@
  }
  [HandVerifyRm]::Ask([int[]]@($Procs | ForEach-Object { $_.Id }), [long[]]@($Procs | ForEach-Object { $_.StartTime.ToFileTimeUtc() }))
}

# The Drive node told to stop by its own command, as Comma's quit tells it (synch_life.pion `close`: `daemon stop`).
function Stop-Drive() {
  $synch = @(Install-Procs | Where-Object { (Split-Path -Leaf $_.Path) -ieq "synch.exe" } | ForEach-Object { $_.Path } | Select-Object -Unique)
  foreach ($exe in $synch) {
    $p = Start-Process -FilePath $exe -ArgumentList @("--data-dir", "`"$(Join-Path $PionData "synchronicity")`"", "daemon", "stop") -PassThru -WindowStyle Hidden
    $null = Exit-Code $p ($DriveStopWaitS * 1000)
  }
}

# The Comma this script started, ended before the next start; what Comma itself ended with is given back.
#
# Nothing but a hand on the icon by the clock runs Comma's whole quit (quit_flow.pion: begun, then waited for up to 22 s):
#   - its window closed puts it in the tray (Invar's win_life.h `put_away`), unless its icon is turned off, when it quits;
#   - the icon's menu is a panel of the app's own, which tells UI Automation nothing (restart-now.ps1 Restart-FindButton);
#   - Windows asking it to end (Restart Manager: WM_QUERYENDSESSION, WM_ENDSESSION) runs the quit's hooks once (drafts and
#     the like are written), then ends it with 0 at once: what the quit would wait for is not waited for.
# So the window is closed, Windows asks, and what the quit would have waited for is seen to here: the local station ends
# by itself with its parent (`--with-parent`, local_station.pion), and the Drive node, a program of its own that Comma
# starts signed in or not (main.pion `SynchCmd::Start`), is told to stop. Then nothing of the install folder may be left.
function Quit-App([string]$Step) {
  $main = @(Main-Procs)
  # (their handles held from now: the exit codes are read after they are gone)
  foreach ($p in $main) { $null = $p.Handle }
  foreach ($p in $main) { $null = $p.CloseMainWindow() }
  $until = (Get-Date).AddMilliseconds($CloseWaitMs)
  foreach ($p in $main) { $null = $p.WaitForExit([int][math]::Max(0, ($until - (Get-Date)).TotalMilliseconds)) }
  $tray = @($main | Where-Object { -not (Restart-Ended $_) })
  if ($tray.Count) {
    Say "[INFO] $Step :: the window is closed and Comma stays in the tray: Windows asks it to end"
    $e = Ask-ToEnd $tray
    if ($e) { Say "[INFO] $Step :: Windows' Restart Manager answers $e" }
    # (only once Comma itself is gone: its own node is not taken from under it)
    if (-not @($tray | Where-Object { -not $_.WaitForExit($CloseWaitMs) }).Count) { Stop-Drive }
  }
  $until = (Get-Date).AddSeconds($QuitWaitS)
  while (($left = @(Install-Procs)).Count -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 500 }
  Verdict $Step "Comma has quit and nothing of its install folder runs" ($left.Count -eq 0) $(if ($left.Count) { "still running, not ended by this script: $(Proc-Names $left)" })
  Settle $Step
  @($main | ForEach-Object { $_.ExitCode })
}

# What $P ended with; $null: still running after $Ms ms, and left to run.
function Exit-Code($P, [int]$Ms) { $null = $P.Handle; if ($P.WaitForExit($Ms)) { $P.ExitCode } else { $null } }
# The run's artifact, with the person's own `gh`: what it ended with, $null where it did not in time (this script's own
# download, so ended then).
function Download-Artifact([string]$Run, [string]$Name, [string]$Dir) {
  $p = Start-Process -FilePath "gh" -ArgumentList @("run", "download", $Run, "-R", "AFK-surf/Cue", "-n", $Name, "-D", "`"$Dir`"") -PassThru -NoNewWindow
  $code = Exit-Code $p ($DownloadWaitS * 1000)
  if ($null -eq $code) { $p.Kill() }
  $code
}
function Update-Arguments([string]$File) { @("apply", "--norestart", "--package", "`"$File`"") + $(if ($VelopackLog) { @("--log", "`"$VelopackLog`"") } else { @() }) }
# The install's own Update.exe with the package. It is waited for and never ended: ended in the middle of its swap, it
# would leave half an install.
function Run-Update([string]$File) {
  $p = Start-Process -FilePath (Join-Path $InstallRoot "Update.exe") -ArgumentList (Update-Arguments $File) -PassThru -WindowStyle Hidden
  Exit-Code $p ($ApplyWaitS * 1000)
}
# (Velopack's own way in beside Update.exe, what Comma's shortcuts start)
function Start-App() { $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) }
# (the program says that its Velopack library loads, and ends before it reads or starts anything: main.pion)
function Run-Probe() {
  $p = Start-Process -FilePath (Join-Path $InstallRoot "current\$ExeName") -ArgumentList "--velopack-probe" -PassThru -WindowStyle Hidden
  Exit-Code $p 30000
}

# The process started since $Since that says it is $Want (running.json, written once its window is up): $null in time.
function Wait-Running([string]$Want, [datetime]$Since) {
  $until = (Get-Date).AddSeconds($StartWaitS)
  while ((Get-Date) -lt $until) {
    $r = try { Read-Shared (Join-Path $PionData "running.json") | ConvertFrom-Json } catch { $null }
    if ($r -and $r.PSObject.Properties["sqVersion"] -and $r.PSObject.Properties["pid"] -and "$($r.sqVersion)" -ceq $Want) {
      $p = @(Main-Procs | Where-Object { $_.Id -eq $r.pid -and $_.StartTime -ge $Since })
      if ($p.Count) { return $p[0] }
    }
    Start-Sleep -Milliseconds 500
  }
  $null
}

# A cold start, watched $RestartSteadyS s.
function Cold-Start([int]$N) {
  $step = "start $N of $Restarts"
  Log-Mark $step
  $since = Get-Date
  Start-App
  $app = Wait-Running $ExpectedVersion $since
  Verdict $step "Comma $ExpectedVersion runs from current\ with its window up (running.json), within $StartWaitS s" ($null -ne $app)
  Settle $step
  $null = $app.Handle
  $seen = @{ steady_s = 0.0; answered = 0; silent_s = 0.0 }
  Restart-Steady $app $seen
  Verdict $step "it keeps running $RestartSteadyS s in the same process" ($seen.steady_s -ge $RestartSteadyS -and -not (Restart-Ended $app)) "$([math]::Round($seen.steady_s, 1)) s"
  Verdict $step "its window answers, never silent for $RestartSilentS s" ($seen.answered -gt 0 -and $seen.silent_s -lt $RestartSilentS) "$($seen.answered) answers; longest silence $([math]::Round($seen.silent_s, 1)) s"
  $crashes = @(Restart-Crashes $since)
  Verdict $step "no crash or hang is recorded" ($crashes.Count -eq 0) ($crashes -join "; ")
  Check-CacheOpened $step $true
  $main = @(Main-Procs)
  Verdict $step "one Comma runs, the one just started" ($main.Count -eq 1 -and $main[0].Id -eq $app.Id) "$(@($main | ForEach-Object { $_.Id }) -join ', ')"
  if ($script:HadLogin) { Verdict $step "the sign-in kept on this computer is still there (its file; not opened)" (Has-Login) }
  $now = Read-Installed
  Verdict $step "current\sq.version is still $ExpectedVersion" ($now -and $now.version -ceq $ExpectedVersion)
  Settle $step
}

# Whether a sign-in is kept (its sealed file, never opened here).
function Has-Login() { $f = Get-Item -LiteralPath (Join-Path $PionData "comma.bearer-vault.secret") -Force -ErrorAction SilentlyContinue; [bool]($f -and $f.Length -gt 0) }

function Machine-Os() { $o = Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 10; "$($o.Caption) $($o.BuildNumber)" }
# Windows' name and build alone: "Microsoft Windows 11 Pro 26100" is Windows_11_26100.
function Os-Name([string]$Os) { if ($Os -match '(Windows(?: Server)? \d+)\b.* (\d+)$') { Receipt-Field "$($Matches[1]) $($Matches[2])" } else { "Windows" } }
# (what would end a field or the line early becomes `_`)
function Receipt-Field([string]$Text) { ($Text.Trim() -replace '[\s"(),=]+', '_') }
function Receipt([string]$Os) {
  $utc = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", [cultureinfo]::InvariantCulture)
  $who = if ($Tester) { Receipt-Field $Tester } else { "manual" }
  $where = "$(if ($Machine) { "$(Receipt-Field $Machine)/" })$(Os-Name $Os)"
  "REAL_WINDOWS_RECEIPT=`"passed(tester=$who,machine=$where,utc=$utc,version=$ExpectedVersion,sha256=$($ExpectedSha256.Substring(0, 12).ToLowerInvariant()),restarts=$Restarts/$Restarts)`""
}

function Invoke-HandVerify() {
  if (-not (On-Windows)) { throw "this runs on Windows only" }
  if ([bool]$PackagePath -eq [bool]$RunId) { throw "give one of -PackagePath and -RunId" }
  if ($RunId -and $RunId -notmatch '^[0-9]+$') { throw "-RunId is a run's number (got '$RunId')" }
  if ($ExpectedVersion -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$') { throw "-ExpectedVersion must be a version, e.g. 2.0.0-pion.6 (got '$ExpectedVersion')" }
  if ($ExpectedSha256 -notmatch '^[0-9A-Fa-f]{64}$') { throw "-ExpectedSha256 must be 64 hex digits" }

  $step = "before"
  if (-not (Test-Path -LiteralPath (Join-Path $InstallRoot "Update.exe") -PathType Leaf)) {
    throw "no Update.exe in ${InstallRoot}: install a released Comma first (Comma-1.0.24-Setup.exe, or 2.0.0-pion.5), start it once, then run this again"
  }
  $was = Read-Installed
  if (-not $was) { throw "current\sq.version in $InstallRoot cannot be read: this is no whole install; install a released Comma first (Comma-1.0.24-Setup.exe)" }

  $running = @(Install-Procs)
  if ($running.Count) { throw "Comma is running: right-click its icon by the clock, choose Quit, see that it is gone, then run this again (still running: $(Proc-Names $running))" }

  $work = Join-Path ([System.IO.Path]::GetTempPath()) "comma-hand-verify-$([guid]::NewGuid().ToString('N'))"
  $null = New-Item -ItemType Directory -Path $work
  $from = $PackagePath
  if ($RunId) {
    $app = App-Names $was.id
    $dl = Join-Path $work "artifact"
    $code = Download-Artifact $RunId "comma-pion-$($app.channel)-win-x64-inherit" $dl
    if ("$code" -cne "0") { throw "gh run download $(if ($null -eq $code) { "did not end within $DownloadWaitS s" } else { "ended with $code" })" }
    $found = @(Get-ChildItem -LiteralPath $dl -Recurse -File -Filter "*-full.nupkg")
    if ($found.Count -ne 1) { throw "run $RunId holds $($found.Count) full packages, not one" }
    $from = $found[0].FullName
  }
  if (-not (Test-Path -LiteralPath $from -PathType Leaf)) { throw "no package at $from" }
  # (a copy of its own is checked and applied: the person's file stays, and what was checked is what is applied)
  $file = Join-Path $work "package.nupkg"
  Copy-Item -LiteralPath $from -Destination $file
  $sha = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
  Verdict $step "the package's SHA-256 is the one expected" ($sha -ieq $ExpectedSha256) $sha.ToLowerInvariant()
  Settle $step
  $pkg = Read-Nupkg $file
  Verdict $step "the package is $ExpectedVersion" ($pkg.version -ceq $ExpectedVersion) "its nuspec: $($pkg.version)"
  Verdict $step "the package is the installed app's own" ($pkg.id -ceq $was.id) "package $($pkg.id), installed $($was.id) $($was.version)"
  Settle $step
  $names = App-Names $was.id
  $script:ExeName = $names.exe
  $script:PionData = Join-Path $env:LOCALAPPDATA "Comma\$($was.id)\$($names.channel)"
  $script:ElectronData = Join-Path $env:APPDATA $names.electron

  # (it may have been started since, the download took its time)
  $running = @(Install-Procs)
  Verdict $step "nothing of the install folder runs" ($running.Count -eq 0) (Proc-Names $running)
  Settle $step

  $step = "apply"
  $before = Data-Listing
  $script:HadLogin = Has-Login
  $mark = Velopack-Mark
  $script:Changed = $true
  $code = Run-Update $file
  $lines = @(Velopack-Since $mark)
  [System.IO.File]::WriteAllLines((Join-Path $work "velopack.log"), [string[]]$lines)
  Verdict $step "Update.exe apply --norestart --package ends with 0" ("$code" -ceq "0") $(if ($null -eq $code) { "still running after $ApplyWaitS s: left to finish, do not start Comma yet" } else { "exit code $code" })
  $now = Read-Installed
  Verdict $step "current\sq.version is $ExpectedVersion" ($now -and $now.version -ceq $ExpectedVersion) "was $($was.version), now $(if ($now) { $now.version } else { 'not read' })"
  Verdict $step "Velopack's log says $ExpectedVersion applied successfully" (@($lines | Where-Object { $_ -match ("Package version " + [regex]::Escape($ExpectedVersion) + " applied successfully") }).Count -gt 0)
  $errors = @($lines | Where-Object { $_ -cmatch '\b(ERROR|FATAL)\b' })
  Verdict $step "Velopack's log has no error" ($errors.Count -eq 0) (($errors | Select-Object -First 3) -join " || ")
  $touched = @(Listing-Changes $before (Data-Listing))
  Verdict $step "the apply left every file of the data folders as it was" ($touched.Count -eq 0) "$($before.Count) files$(if ($touched.Count) { "; $($touched.Count) differ: $(($touched | Select-Object -First 3) -join ', ')" })"
  Settle $step
  # (this script's own copies, some hundred MB: applied, not needed any more)
  Remove-Item -LiteralPath $file
  if ($RunId) { Remove-Item -LiteralPath $from }
  $probe = Run-Probe
  Verdict $step "the new program loads its Velopack library (--velopack-probe)" ("$probe" -ceq "0") "exit code $probe"
  Settle $step

  Restart-Types
  for ($n = 1; $n -le $Restarts; $n++) {
    Cold-Start $n
    if ($n -lt $Restarts) {
      $codes = @(Quit-App "quit after start $n")
      Verdict "quit after start $n" "Comma ended by itself with 0" ($codes.Count -eq 1 -and "$($codes[0])" -ceq "0") "exit code $($codes -join ', ')"
      Settle "quit after start $n"
    }
  }
  Say "Comma $ExpectedVersion is left open: look at it now. This run's own folder: $work"
  Write-Host (Receipt (Machine-Os))
}

# (dot-sourced by hand-verify-check.ps1: the functions alone)
if ($MyInvocation.InvocationName -ceq ".") { return }
if (-not $InstallRoot -and $env:LOCALAPPDATA) { $InstallRoot = Join-Path $env:LOCALAPPDATA "surf.comma.desktop" }
try { Invoke-HandVerify } catch {
  Say "hand-verify: NOT PASSED: $($_.Exception.Message)"
  Say $(if ($script:Changed) { "hand-verify: the package was handed to Update.exe: the installed version may be the new one" } else { "hand-verify: the installed Comma was not changed" })
  exit 1
}
