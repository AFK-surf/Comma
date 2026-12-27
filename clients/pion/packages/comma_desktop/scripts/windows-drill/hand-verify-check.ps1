# hand-verify.ps1 held to its rules without Windows, Comma or a clock (run by preflight.mjs and hand-verify.test.mjs):
# the whole of it on a made-up computer, its files real ones in a folder of their own, its programs, its clock and what
# Windows answers stand-ins. A good computer gets the receipt; each thing gone wrong stops the run at its own check, with
# no receipt, and says rightly whether the install was changed.
#
#   pwsh -NoProfile -File windows-drill/hand-verify-check.ps1
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot "hand-verify.ps1")
Add-Type -AssemblyName System.IO.Compression.FileSystem

$Top = Join-Path ([System.IO.Path]::GetTempPath()) "hand-verify-check-$([guid]::NewGuid().ToString('N'))"
$Old = "1.0.24"; $New = "2.0.0-pion.6"
$Id = "surf.comma.desktop"

function Put([string]$Path, [string]$Text) {
  $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path)
  [System.IO.File]::WriteAllText($Path, $Text)
}
function Spec([string]$SpecId, [string]$Version) { "<package><metadata><id>$SpecId</id><version>$Version</version></metadata></package>" }
function Pack([string]$Path, [string]$SpecId, [string]$Version) {
  $z = [System.IO.Compression.ZipFile]::Open($Path, "Create")
  try { $w = [System.IO.StreamWriter]::new($z.CreateEntry("$SpecId.nuspec").Open()); $w.Write((Spec $SpecId $Version)); $w.Dispose() } finally { $z.Dispose() }
}

# ---- the stand-ins ----
function On-Windows() { $W.windows }
function Get-Date { $W.clock }
# (at least 10 s a wait: a limit of a minute or two is reached in a few looks)
function Start-Sleep { param([double]$Seconds = 0, [double]$Milliseconds = 0) $W.clock = $W.clock.AddSeconds([math]::Max(10, $Seconds + $Milliseconds / 1000)) }
function Get-Process { @($W.procs | Where-Object { -not $_.gone }) }
# A program running from $Path. $Ends: what has it end by itself ("close", "ask", "parent" with its parent, "never").
function New-Proc([string]$Path, [string]$Ends, $Parent = $null, [int]$Code = 0) {
  $W.pid++
  $p = [pscustomobject]@{ Id = $W.pid; Path = $Path; Parent = $Parent; StartTime = $W.clock; Handle = 1; ends = $Ends; gone = $false; ExitCode = $Code }
  $p | Add-Member ScriptMethod End { $this.gone = $true; foreach ($c in $W.procs) { if ($c.ends -ceq "parent" -and $c.Parent -eq $this) { $c.gone = $true } } }
  $p | Add-Member ScriptMethod CloseMainWindow { $W.closed += $this.Id; if ($this.ends -ceq "close") { $this.End() }; $true }
  $p | Add-Member ScriptMethod WaitForExit { param($Ms) if (-not $this.gone) { $W.clock = $W.clock.AddMilliseconds($Ms) }; $this.gone }
  $p | Add-Member ScriptMethod Kill { $W.killed += $this.Path; $this.End() }
  $p | Add-Member ScriptProperty HasExited { $this.gone }
  $W.procs += $p
  $p
}
function Ask-ToEnd($Procs) { foreach ($p in $Procs) { $W.asked += $p.Id; if ($p.ends -ceq "ask") { $p.End() } }; 0 }
# The programs the script starts and waits for: `gh`, and the Drive node's own command, which ends the node of the data
# folder it is given.
function Start-Process { param($FilePath, $ArgumentList, [switch]$PassThru, [switch]$NoNewWindow, $WindowStyle)
  $line = $ArgumentList -join " "
  $W.commands += "$(Split-Path -Leaf $FilePath) $line"
  $p = New-Proc $FilePath "never" $null $W.gh_code
  if ($FilePath -ceq "gh") {
    if ($W.gh_hangs) { return $p }
    & $W.on_download
    $W.gh_files | ForEach-Object { $to = Join-Path $ArgumentList[-1].Trim('"') "release/$_"; $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to); Copy-Item -LiteralPath $W.published -Destination $to }
  } else {
    $p.ExitCode = 0
    foreach ($n in $W.procs) { if ($n.ends -ceq "daemon stop" -and $line -ceq "--data-dir `"$($W.node_data)`" daemon stop") { $n.End() } }
  }
  $p.End()
  $p
}
function Run-Update([string]$File) {
  $W.applied += (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash
  if ($W.apply_version) { Put (Join-Path $InstallRoot "current\sq.version") (Spec $Id $W.apply_version) }
  [System.IO.File]::AppendAllText($W.velopack, $W.apply_log)
  & $W.apply_also
  $W.apply_code
}
function Run-Probe() { $W.probe }
function Start-App() {
  $W.starts++
  & $W.on_start
  if (-not $W.runs) { return }
  $exe = Join-Path $InstallRoot "current\comma.exe"
  $app = New-Proc $exe $W.app_ends $null $W.app_code
  if ($W.starts -eq 1) { $W.first = $app.Id }
  $null = New-Proc $exe "parent" $app
  $null = New-Proc (Join-Path $InstallRoot "current\resources\comma-station.exe") $W.station_ends $app
  if ($W.drive) { $W.node_data = Join-Path $W.data "synchronicity"; Put (Join-Path $W.node_data "synchronicity.db") "d"; $null = New-Proc (Join-Path $InstallRoot "current\resources\native\win32\x64\synch.exe") $W.drive_ends }
  Put (Join-Path $W.data "running.json") (@{ pid = $app.Id; sqVersion = $W.says_version } | ConvertTo-Json)
  [System.IO.File]::AppendAllText((Join-Path $W.data "host\logs\log-1.log"), "$($W.cache_line)`n")
}
function Restart-Types() { }
function Restart-Steady($App, $Seen) {
  $Seen.steady_s = $W.steady; $Seen.answered = $W.answered; $Seen.silent_s = $W.silent
  if ($W.steady -lt $RestartSteadyS) { $App.End() }
}
function Restart-Crashes([datetime]$Since) { $W.crashes }
function Machine-Os() { "Microsoft Windows 11 Pro 26100" }
function Write-Host([string]$Text) { $W.said += $Text }

# One run on a computer made good, then changed by $Change: what it threw, and what it said.
function Try-Verify([scriptblock]$Change) {
  $dir = Join-Path $Top ([guid]::NewGuid().ToString("N"))
  $env:LOCALAPPDATA = Join-Path $dir "Local"; $env:APPDATA = Join-Path $dir "Roaming"
  $script:InstallRoot = Join-Path $env:LOCALAPPDATA $Id
  $script:W = @{
    windows = $true; clock = [datetime]"2026-12-26T10:00:00"; pid = 100; procs = @(); closed = @(); asked = @(); applied = @(); starts = 0; first = 0; said = @(); killed = @(); commands = @()
    on_download = { }; gh_code = 0; gh_hangs = $false; gh_files = @("$Id-$New-prod-full.nupkg"); drive = $false; node_data = ""
    data = (Join-Path $env:LOCALAPPDATA "Comma\$Id\prod"); velopack = (Join-Path $env:LOCALAPPDATA "velopack\velopack.log")
    apply_version = $New; apply_code = 0; apply_also = { }; apply_log = "[INFO] Package version $New applied successfully.`n"; probe = 0
    runs = $true; app_ends = "ask"; app_code = 0; station_ends = "parent"; says_version = $New; on_start = { }
    drive_ends = "daemon stop"; cache_line = "cache: on the device"; steady = 60.5; answered = 110; silent = 1.0; crashes = @()
  }
  Put (Join-Path $InstallRoot "Update.exe") "u"
  Put (Join-Path $InstallRoot "current\sq.version") (Spec $Id $Old)
  Put (Join-Path $W.data "comma.bearer-vault.secret") "sealed"
  Put (Join-Path $W.data "host\logs\log-1.log") "cache: UnkeptStore, kept in memory for this run only`n"
  Put (Join-Path $env:APPDATA "@comma\app-preferences.json") "{}"
  # (what is there from before this run is not this run's)
  Put $W.velopack "[ERROR] an earlier update failed`n"
  $W.neighbour = New-Proc (Join-Path $env:LOCALAPPDATA "$Id.staging\current\comma-staging.exe") "ask"
  $W.other = New-Proc (Join-Path $dir "comma.exe") "ask"
  $script:PackagePath = Join-Path $dir "download.nupkg"; $script:RunId = ""; $script:Tester = ""; $script:Machine = ""
  $W.published = $PackagePath
  Pack $PackagePath $Id $New
  $script:ExpectedVersion = $New
  $script:ExpectedSha256 = (Get-FileHash -LiteralPath $PackagePath -Algorithm SHA256).Hash.ToLowerInvariant()
  $script:Changed = $false; $script:HadLogin = $false; $script:LogMarks = @{}; $Results.Clear(); $Summary.Clear()
  . $Change
  $threw = ""
  try { Invoke-HandVerify } catch { $threw = $_.Exception.Message }
  [pscustomobject]@{ threw = $threw; receipt = @($W.said | Where-Object { $_ -like "REAL_WINDOWS_RECEIPT=*" }) -join "|"; changed = $script:Changed }
}
function Hold([string]$Name, [bool]$Ok, $Got) { if (-not $Ok) { throw "hand-verify, $($Name): $($Got | ConvertTo-Json -Compress -Depth 3)" } }

$envNames = @("LOCALAPPDATA", "APPDATA", "TMPDIR", "TEMP", "TMP")
$envWas = @{}; foreach ($n in $envNames) { $envWas[$n] = [Environment]::GetEnvironmentVariable($n) }
$null = New-Item -ItemType Directory -Path $Top
try {
  # (what the script itself writes goes there too)
  foreach ($n in @("TMPDIR", "TEMP", "TMP")) { [Environment]::SetEnvironmentVariable($n, $Top) }
  # ---- a good computer ----
  $r = Try-Verify { }
  $line = '^REAL_WINDOWS_RECEIPT="passed\(tester=manual,machine=Windows_11_26100,utc=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ,version=2\.0\.0-pion\.6,sha256=' + $ExpectedSha256.Substring(0, 12) + ',restarts=2/2\)"$'
  Hold "a good computer passes" ($r.threw -ceq "" -and $r.receipt -cmatch $line) $r
  Hold "the package applied is the one checked, once" ($W.applied.Count -eq 1 -and $W.applied[0] -ieq $ExpectedSha256) $W.applied
  Hold "the person's own download stays" (Test-Path -LiteralPath $PackagePath) $PackagePath
  Hold "started twice, the second left open" ($W.starts -eq 2 -and @(Main-Procs).Count -eq 1) $W.starts
  Hold "the Comma started first is asked to end, once, and no other program" ($W.asked.Count -eq 1 -and $W.asked[0] -eq $W.first) $W.asked
  Hold "a neighbour and another comma.exe are left alone" (-not $W.neighbour.gone -and -not $W.other.gone -and $W.closed -notcontains $W.neighbour.Id -and $W.closed -notcontains $W.other.Id) $W.closed

  $r = Try-Verify {
    $declared = '<?xml version="1.0" encoding="utf-8"?>' + (Spec $Id $Old)
    [IO.File]::WriteAllText((Join-Path $InstallRoot "current\sq.version"), $declared, [Text.UTF8Encoding]::new($true))
  }
  Hold "an installed UTF-8 nuspec with a BOM allows both restarts" ($r.receipt -and $W.starts -eq 2) $r
  $r = Try-Verify { $W.app_ends = "close" }
  Hold "a Comma that ends as its window closes is not asked again" ($r.receipt -and $W.asked.Count -eq 0) $r
  $r = Try-Verify { Remove-Item -LiteralPath (Join-Path $W.data "comma.bearer-vault.secret") }
  Hold "nobody signed in" ([bool]$r.receipt) $r

  $r = Try-Verify { $W.drive = $true }
  Hold "the Drive node is told to stop, once Comma is gone" ($r.receipt -and $W.commands.Count -eq 1 -and $W.commands[0] -clike "synch.exe --data-dir *") @($r, $W.commands)
  $r = Try-Verify { $script:PackagePath = ""; $script:RunId = "51" }
  Hold "a run's package" ($r.receipt -and $W.commands.Count -eq 1 -and $W.commands[0] -clike "gh run download 51 -R AFK-surf/Cue -n comma-pion-prod-win-x64-inherit -D *") @($r, $W.commands)
  $r = Try-Verify { $script:Tester = "lin"; $script:Machine = "desk 1" }
  Hold "the names given stand in the receipt" ($r.receipt -clike '*(tester=lin,machine=desk_1/Windows_11_26100,*') $r

  # ---- each thing gone wrong ----
  # (changed: whether Update.exe had the package by then)
  foreach ($c in @(
    @{ name = "not Windows"; change = { $W.windows = $false }; says = "*on Windows only*"; changed = $false },
    @{ name = "no package named"; change = { $script:PackagePath = "" }; says = "*one of -PackagePath and -RunId*"; changed = $false },
    @{ name = "a package and a run"; change = { $script:RunId = "51" }; says = "*one of -PackagePath and -RunId*"; changed = $false },
    @{ name = "a run that is no number"; change = { $script:PackagePath = ""; $script:RunId = "--repo=x" }; says = "*-RunId is a run's number*"; changed = $false },
    @{ name = "a download that does not end"; change = { $script:PackagePath = ""; $script:RunId = "51"; $W.gh_hangs = $true }; says = "gh run download did not end within 180 s"; changed = $false; killed = 1 },
    @{ name = "a download that fails"; change = { $script:PackagePath = ""; $script:RunId = "51"; $W.gh_code = 1 }; says = "gh run download ended with 1"; changed = $false },
    @{ name = "a run with two packages"; change = { $script:PackagePath = ""; $script:RunId = "51"; $W.gh_files += "other-full.nupkg" }; says = "run 51 holds 2 full packages, not one"; changed = $false },
    @{ name = "no version"; change = { $script:ExpectedVersion = "" }; says = "*-ExpectedVersion must be*"; changed = $false },
    @{ name = "a SHA-256 cut short"; change = { $script:ExpectedSha256 = $ExpectedSha256.Substring(0, 12) }; says = "*-ExpectedSha256 must be*"; changed = $false },
    @{ name = "no Update.exe"; change = { Remove-Item -LiteralPath (Join-Path $InstallRoot "Update.exe") }; says = "*no Update.exe*Comma-1.0.24-Setup.exe*"; changed = $false },
    @{ name = "no whole install"; change = { Remove-Item -LiteralPath (Join-Path $InstallRoot "current\sq.version") }; says = "*no whole install*"; changed = $false },
    @{ name = "no such package"; change = { Remove-Item -LiteralPath $PackagePath }; says = "*no package at*"; changed = $false },
    @{ name = "another SHA-256"; change = { $script:ExpectedSha256 = "a" * 64 }; says = "before: the package's SHA-256 *"; changed = $false },
    @{ name = "another version's package"; change = { $script:ExpectedVersion = "2.0.0-pion.7" }; says = "before: the package is 2.0.0-pion.7"; changed = $false },
    @{ name = "another app's package"; change = { Remove-Item -LiteralPath $PackagePath; Pack $PackagePath "$Id.staging" $New; $script:ExpectedSha256 = (Get-FileHash -LiteralPath $PackagePath -Algorithm SHA256).Hash }; says = "before: the package is the installed app's own"; changed = $false },
    @{ name = "Comma in use"; change = { $W.used = New-Proc (Join-Path $InstallRoot "current\comma.exe") "ask" }; says = "Comma is running: right-click its icon by the clock, choose Quit*comma.exe)"; changed = $false; asked = 0 },
    @{ name = "its station left running"; change = { $null = New-Proc (Join-Path $InstallRoot "current\resources\comma-station.exe") "never" }; says = "Comma is running:*comma-station.exe)"; changed = $false; asked = 0 },
    @{ name = "Comma started during the download"; change = { $script:PackagePath = ""; $script:RunId = "51"; $W.on_download = { $null = New-Proc (Join-Path $InstallRoot "current\comma.exe") "ask" } }; says = "before: nothing of the install folder runs"; changed = $false; asked = 0 },
    @{ name = "Comma does not end after its first start"; change = { $W.app_ends = "never"; $W.drive = $true }; says = "quit after start 1: Comma has quit*"; changed = $true; commands = 0 },
    @{ name = "its Drive node does not stop"; change = { $W.drive = $true; $W.drive_ends = "never" }; says = "quit after start 1: Comma has quit*"; changed = $true },
    @{ name = "Update.exe fails"; change = { $W.apply_code = 1 }; says = "apply: Update.exe apply * ends with 0"; changed = $true },
    @{ name = "Update.exe does not end"; change = { $W.apply_code = $null }; says = "apply: Update.exe apply * ends with 0"; changed = $true },
    @{ name = "the old version stays"; change = { $W.apply_version = "" }; says = "apply: current\sq.version is $New"; changed = $true },
    @{ name = "Velopack does not say it applied"; change = { $W.apply_log = "" }; says = "apply: Velopack's log says*"; changed = $true },
    @{ name = "Velopack says an error"; change = { $W.apply_log += "[ERROR] a file is in use`n" }; says = "apply: Velopack's log has no error"; changed = $true },
    @{ name = "the apply loses a data file"; change = { $W.apply_also = { Remove-Item -LiteralPath (Join-Path $env:APPDATA "@comma\app-preferences.json") } }; says = "apply: the apply left every file*"; changed = $true },
    @{ name = "the apply rewrites a data file"; change = { $W.apply_also = { Put (Join-Path $W.data "comma.bearer-vault.secret") "" } }; says = "apply: the apply left every file*"; changed = $true },
    @{ name = "the apply adds a data file"; change = { $W.apply_also = { Put (Join-Path $W.data "new.json") "{}" } }; says = "apply: the apply left every file*"; changed = $true },
    @{ name = "the new program is not whole"; change = { $W.probe = 1 }; says = "apply: the new program loads*"; changed = $true },
    @{ name = "nothing starts"; change = { $W.runs = $false }; says = "start 1 of 2: Comma $New runs*"; changed = $true },
    @{ name = "another version starts"; change = { $W.says_version = $Old }; says = "start 1 of 2: Comma $New runs*"; changed = $true },
    @{ name = "a Comma from before this start"; change = { $W.runs = $false; $W.on_start = { $p = New-Proc (Join-Path $InstallRoot "current\comma.exe") "ask"; $p.StartTime = $W.clock.AddHours(-1); Put (Join-Path $W.data "running.json") (@{ pid = $p.Id; sqVersion = $New } | ConvertTo-Json) } }; says = "start 1 of 2: Comma $New runs*"; changed = $true },
    @{ name = "a running.json that names no version"; change = { $W.runs = $false; $W.on_start = { Put (Join-Path $W.data "running.json") '{"pid":1}' } }; says = "start 1 of 2: Comma $New runs*"; changed = $true },
    @{ name = "the second start does not come"; change = { $W.on_start = { if ($W.starts -eq 2) { $W.runs = $false } } }; says = "start 2 of 2: Comma $New runs*"; changed = $true },
    @{ name = "it ends soon after its start"; change = { $W.steady = 12.0 }; says = "start 1 of 2: it keeps running*"; changed = $true },
    @{ name = "no window"; change = { $W.answered = 0 }; says = "start 1 of 2: its window answers*"; changed = $true },
    @{ name = "hung"; change = { $W.silent = 10.5 }; says = "start 1 of 2: its window answers*"; changed = $true },
    @{ name = "a crash at the second start"; change = { $W.on_start = { if ($W.starts -eq 2) { $W.crashes = @("crash-1-20.txt") } } }; says = "start 2 of 2: no crash or hang*"; changed = $true },
    @{ name = "the cache in memory only"; change = { $W.cache_line = "cache: UnkeptStore, kept in memory for this run only" }; says = "start 1 of 2: this launch's log says no cache fell back*"; changed = $true },
    @{ name = "the cache not told"; change = { $W.cache_line = "" }; says = "start 1 of 2: this launch's log says its cache opened*"; changed = $true },
    @{ name = "two Commas run"; change = { $W.on_start = { if ($W.starts -eq 1) { $null = New-Proc (Join-Path $InstallRoot "current\comma.exe") "ask" } } }; says = "start 1 of 2: one Comma runs*"; changed = $true },
    @{ name = "the start signs the person out"; change = { $W.on_start = { Remove-Item -Force -LiteralPath (Join-Path $W.data "comma.bearer-vault.secret") } }; says = "start 1 of 2: the sign-in kept*"; changed = $true },
    @{ name = "another version put in place meanwhile"; change = { $W.on_start = { Put (Join-Path $InstallRoot "current\sq.version") (Spec $Id "2.0.0-pion.7") } }; says = "start 1 of 2: current\sq.version is still*"; changed = $true },
    @{ name = "a process left after the first start"; change = { $W.station_ends = "never" }; says = "quit after start 1: Comma has quit*"; changed = $true },
    @{ name = "it crashes as it quits"; change = { $W.app_code = -1073741819 }; says = "quit after start 1: Comma ended by itself with 0"; changed = $true }
  )) {
    $r = Try-Verify $c.change
    Hold $c.name ($r.threw -clike $c.says -and -not $r.receipt -and $r.changed -eq $c.changed -and $W.applied.Count -eq [int]$c.changed) $r
    foreach ($k in @("asked", "commands")) { if ($c.ContainsKey($k)) { Hold "$($c.name): $k" ($W[$k].Count -eq $c[$k]) $W[$k] } }
    if ($W.starts -eq 0) { Hold "$($c.name): what runs is not even asked to close" ($W.closed.Count -eq 0) $W.closed }
    Hold "$($c.name): no program is ended by force (its own download but), none outside the install asked" ($W.killed.Count -eq $(if ($c.ContainsKey("killed")) { $c.killed } else { 0 }) -and @($W.killed | Where-Object { $_ -cne "gh" }).Count -eq 0 -and -not $W.neighbour.gone -and -not $W.other.gone -and $W.asked -notcontains $W.neighbour.Id -and $W.asked -notcontains $W.other.Id) $W.asked
  }

  # ---- a program waited for ----
  $slow = New-Proc "Update.exe" "never"
  Hold "a program still running has no exit code, and is left to run" ($null -eq (Exit-Code $slow 1000) -and -not $slow.gone) $slow.gone
  $slow.End(); $slow.ExitCode = 7
  Hold "a program that ended has its own" ((Exit-Code $slow 1000) -eq 7) $slow.ExitCode

  # ---- Velopack's log where the caller wants it ----
  $VelopackLog = ""
  Hold "Update.exe is told no log of its own accord" ((Update-Arguments "p") -join " " -ceq 'apply --norestart --package "p"') (Update-Arguments "p")
  $VelopackLog = Join-Path $Top "update.log"
  Hold "a log named is the one Update.exe writes" ((Update-Arguments "p") -join " " -ceq "apply --norestart --package `"p`" --log `"$VelopackLog`"") (Update-Arguments "p")
  Hold "one not there yet has no lines" (@(Velopack-Logs).Count -eq 0) (Velopack-Logs)
  Put $VelopackLog "x"
  Hold "and is the only one read" ((@(Velopack-Logs) | ForEach-Object { $_.FullName }) -join "," -ceq $VelopackLog) (Velopack-Logs)

  # ---- what is printed ----
  Hold "a home folder and an address are left out" ((Redact 'C:\Users\lin\AppData for lin@example.com') -ceq 'C:\Users\<user>\AppData for <email>') (Redact 'C:\Users\lin\AppData for lin@example.com')
  Hold "Windows' name and build alone" ((Os-Name "Microsoft Windows Server 2025 Datacenter 26100") -ceq "Windows_Server_2025_26100" -and (Os-Name "?") -ceq "Windows") (Os-Name "Microsoft Windows Server 2025 Datacenter 26100")
  Hold "a name cannot end the receipt early" ((Receipt-Field ' Lin (dev),x="1" ') -cmatch '^[^(),="\s]+$') (Receipt-Field ' Lin (dev),x="1" ')
} finally {
  foreach ($n in $envNames) { [Environment]::SetEnvironmentVariable($n, $envWas[$n]) }
  if (Test-Path -LiteralPath $Top) { Remove-Item -Recurse -Force -LiteralPath $Top }
}
Write-Output "hand-verify-ok"
