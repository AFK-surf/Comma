# lsun-batch-verify.ps1 held to its rules without Windows or Comma (run by preflight.mjs and hand-verify.test.mjs):
# the whole of it on a made-up computer, its files real ones in a folder of their own, its registry folders there (the
# script's own code reads and clears it), its programs, its clock and its windows stand-ins. Above all: what was not seen is
# never said to have passed, whatever goes wrong nothing is left behind, and no run is longer than its limit.
#
#   pwsh -NoProfile -File windows-drill/lsun-batch-verify-check.ps1
#
# Each case is a whole run, some seconds on a busy computer: they are shared out among processes of its own.
param([int]$Share = -1, [int]$Shares = 8)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
if ($Share -lt 0) {
  $all = @(foreach ($i in 0..($Shares - 1)) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($a in @("-NoProfile", "-File", $PSCommandPath, "-Share", "$i", "-Shares", "$Shares")) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    @{ p = $p; out = $p.StandardOutput.ReadToEndAsync(); err = $p.StandardError.ReadToEndAsync() }
  })
  $cases = 0
  foreach ($x in $all) { $x.p.WaitForExit() }
  foreach ($x in $all) {
    $said = $x.out.Result.Trim()
    if ($x.p.ExitCode -ne 0 -or $said -notmatch '(?m)^share-ok (\d+) of (\d+)$') { throw "lsun-batch-verify-check: $said $($x.err.Result)" }
    $cases += [int]$Matches[1]; $of = [int]$Matches[2]
  }
  if ($cases -ne $of) { throw "lsun-batch-verify-check: $cases cases of $of were run" }
  Write-Output "lsun-batch-verify-ok"
  return
}
$script:Turn = 0; $script:Mine = 0; $script:W = @{ keys_stay = "none" }
function My-Turn() { $script:Turn++; if (($script:Turn - 1) % $Shares -eq $Share) { $script:Mine++; $true } else { $false } }
. (Join-Path $PSScriptRoot "lsun-batch-verify.ps1")
# (the script's own, before the stand-ins below take their names)
$Own = @{ run = ${function:Run-Program}; limit = ${function:Start-Limit}; stop = ${function:Stop-Limit}; stub = ${function:Start-Stub}; now = ${function:Now} }
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$Top = Join-Path (Resolve-LongPath ([System.IO.Path]::GetTempPath())) "lsun-check-$([guid]::NewGuid().ToString('N'))"
$Main40 = "f74e4c47d68b60dd2056148c3e6b66bda7d5ed7d"; $Cand40 = "d4f97622e3" + ("0" * 30)

function Pack([string]$Path, [hashtable]$Files) {
  $z = [System.IO.Compression.ZipFile]::Open($Path, "Create")
  try { foreach ($n in $Files.Keys) { $s = [System.IO.StreamWriter]::new($z.CreateEntry($n).Open()); $s.Write($Files[$n]); $s.Dispose() } } finally { $z.Dispose() }
}
function Put([string]$Path, [string]$Text) { $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path); [System.IO.File]::WriteAllText($Path, $Text) }

# The registry: its keys are folders of drives called as the registry's own, their values kept here by the key's path.
$global:LsunRegistry = @{}
Update-TypeData -Force -TypeName System.IO.DirectoryInfo -MemberType ScriptMethod -MemberName GetValue -Value { param($Name, $Default, $Options) $v = $global:LsunRegistry[$this.FullName]; if ($v -and $v.Contains($Name)) { $v[$Name] } else { $Default } }
Update-TypeData -Force -TypeName System.IO.DirectoryInfo -MemberType ScriptMethod -MemberName GetValueNames -Value { $v = $global:LsunRegistry[$this.FullName]; if ($v) { @($v.Keys) } else { @() } }
function Reg-Put([string]$Path, [string]$Name, [string]$Value) {
  $k = New-Item -ItemType Directory -Force -Path $Path
  if (-not $global:LsunRegistry.ContainsKey($k.FullName)) { $global:LsunRegistry[$k.FullName] = [ordered]@{} }
  $global:LsunRegistry[$k.FullName][$Name] = $Value
}
$Tray = "HKCU:\Control Panel\NotifyIconSettings"; $Classes = "HKCU:\Software\Classes"
$LoginKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
$MyClass = "{11111111-2222-3333-4444-555555555555}"; $TheirClass = "{99999999-2222-3333-4444-555555555555}"
function Remove-Item {
  [CmdletBinding()] param([string]$LiteralPath, [switch]$Recurse, [switch]$Force)
  if ($LiteralPath -like "HKCU:\$($W.keys_stay)") { throw "access denied" }
  Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
}

# ---- the stand-ins ----
function On-Windows() { $W.windows }
function Now() { $W.clock = $W.clock.AddSeconds(1); $W.clock }
function Start-Sleep { param($Seconds = 0, $Milliseconds = 0) $W.clock = $W.clock.AddMilliseconds(1000 * $Seconds + $Milliseconds) }
function Known-Folder([string]$Name) { Join-Path $W.home $Name }
function Gpu-Names() { @("Made-up GPU") }
function Machine-Os() { "Microsoft Windows 11 Pro 26100" }
function Find-Python() { "" }
function Find-Node() { $W.node_exe }
function Find-PionSmokeScript() { $W.pion_smoke_script }
function Fetch-FeedJson([string]$Url) { & $W.fetch_feed $Url }
function Download-FeedFile([string]$Url, [string]$DestPath) { & $W.download_feed $Url $DestPath }
function Restart-Types() { }
function Write-Host([string]$Text) { $W.said += $Text }
function Start-Limit([int]$Seconds) { $W.limit = $Seconds; $W.limited = $true }
function Stop-Limit() { $W.limited = $false }
# (Windows names no path of some programs: "")
function New-Proc([string]$Path, [bool]$Stuck = $false, [string]$Line = "", [int]$ParentId = 0, [string]$CreationDate = "", [bool]$ParentPidKnown = $true) {
  $W.pid++
  $p = [pscustomobject]@{ Id = $W.pid; ParentId = $ParentId; Name = (Leaf-Of $Path); Path = $Path; Line = $Line; CreationDate = $CreationDate; ParentPidKnown = $ParentPidKnown; HasExited = $false; stuck = $Stuck }
  $W.procs += $p; $p
}
function All-Procs() { @($W.procs | Where-Object { -not $_.HasExited }) }
function End-Proc([int]$Id) { $W.ended += $Id; foreach ($p in $W.procs) { if ($p.Id -eq $Id -and -not $p.stuck) { $p.HasExited = $true } } }
function Main-Procs() { @(All-Procs | Where-Object { $_.Path -ceq (Join-Path $InstallRoot "current\comma.exe") }) }
function Shoot-Window([int]$Id, [string]$Name) { if ($W.shot) { @{ file = "$Name.png"; flat = $W.flat } } else { $null } }
function Start-Stub([hashtable]$Env) { $script:Started.Add((New-Proc $Python)); $W.stub_port }
function Run-Program([string]$Name, [string]$File, [string[]]$Arguments, [int]$Seconds, [hashtable]$Env) {
  $W.runs += [pscustomobject]@{ name = $Name; file = $File; line = ($Arguments -join " "); seconds = $Seconds; env = $Env; there = (Test-Path -LiteralPath (Join-Path $InstallRoot "..\surf.comma.desktop\.portable")) }
  # (one that hangs is ended when its time is over, one that is slow ends just before)
  if ($W.hangs -ccontains $Name -or $W.slow -ccontains $Name) { $W.clock = $W.clock.AddSeconds($Seconds) }
  if ($W.hangs -ccontains $Name -and $Name -cne "hand-verify") { return @{ code = $null; out = ""; err = "" } }
  switch ($Name) {
    "quit" { if ($W.quits) { foreach ($p in Main-Procs) { $p.HasExited = $true }; @{ code = 0; out = "[INFO] quit after start 2 :: x`r`nQUIT 0`r`n"; err = "" } } else { @{ code = 1; out = ""; err = "Comma has quit and nothing of its install folder runs" } } }
    "smoke" { if ($Env["COMMA_REAL_SYNCH_BIN"] -and (Test-Inside $Env["COMMA_REAL_SYNCH_BIN"] $script:Work)) { $W.synch = [System.IO.File]::ReadAllText($Env["COMMA_REAL_SYNCH_BIN"]) }; @{ code = $W.smoke_code; out = "win: begun`n$($W.smoke)`n"; err = "" } }
    "native-probe" { @{ code = $W.native_code; out = (& $W.native $Arguments[1]); err = "" } }
    "pion-version" { @{ code = $W.pion_ver_code; out = $W.pion_ver_out; err = "" } }
    "pion-smoke" { & $W.pion_smoke_run $File $Arguments $Env }
    "hand-verify" {
      # (what Comma writes: Invar's win_life.h and win_notify.cpp; the class only where it could be registered)
      Reg-Put "HKCU:\Software\$($Env.INVAR_APP_ID)" "WindowPlacement" "1"
      Reg-Put "$Classes\AppUserModelId\$($Env.INVAR_APP_ID)" "DisplayName" "Comma"
      if ($W.class) { Reg-Put "$Classes\AppUserModelId\$($Env.INVAR_APP_ID)" "CustomActivator" $W.class }
      Reg-Put "$Classes\CLSID\$MyClass\LocalServer32" "" "`"$(Join-Path $InstallRoot "current\comma.exe")`" -Embedding"
      Reg-Put "$Tray\101" "ExecutablePath" (Join-Path $InstallRoot "current\comma.exe")
      Put (Join-Path (Known-Folder "LocalApplicationData") "velopack\velopack_surf.comma.desktop.log") "this run's`n"
      Put (Join-Path (Known-Folder "LocalApplicationData") "velopack\velopack_surf.comma.desktop.old.log") "this run's`n"
      # (another app writes its own meanwhile)
      Put (Join-Path (Known-Folder "LocalApplicationData") "velopack\velopack_other.app.log") "another app's, later`n"
      $null = New-Proc (Join-Path $InstallRoot "current\comma.exe") $W.stuck
      $null = New-Proc "C:\Program Files\EdgeWebView\msedgewebview2.exe" $false "--user-data-dir=$($Env.LOCALAPPDATA)"
      & $W.hand_also
      if ($W.hangs -ccontains $Name) { @{ code = $null; out = ""; err = "" } } else { @{ code = $W.hand_code; out = $W.hand; err = "" } }
    }
  }
}
# The program's answer where it reads each file as a person would: here with .NET, so the fixtures themselves are held too.
function Read-Right([string]$Dir) {
  $gb = [System.Text.Encoding]::GetEncoding(54936)
  $files = @(foreach ($f in Get-ChildItem -LiteralPath $Dir -File) {
    $b = [System.IO.File]::ReadAllBytes($f.FullName)
    $t = if ($f.Name -ceq "通用.csv") { [System.Text.Encoding]::UTF8.GetString($b) } else { $gb.GetString($b) }
    $words = switch ($f.Extension) {
      ".csv" { @($t -split "[,\r\n]+" | Where-Object { $_ }) }
      ".json" { @($t) }
      ".jsonl" { @("名称") + @($t.Trim() -split "`n" | ForEach-Object { ($_ | ConvertFrom-Json)."名称" }) }
      ".zip" {
        # (bit 11 of the flags would say UTF-8)
        if ($b[7] -band 8) { throw "the ZIP says its names are UTF-8" }
        $z = [System.IO.Compression.ZipFile]::Open($f.FullName, "Read", $gb); try { @($z.Entries | ForEach-Object { $_.FullName }) } finally { $z.Dispose() }
      }
    }
    @{ name = $f.Name; read = $true; words = @($words) }
  })
  $files
}
function Say-Native($Files, [hashtable]$Cancel = @{}) {
  $c = @{ tries = 40; slowest_ms = 12; slowest_at = "lookup"; not_cancelled = @(); heard = 13; handles_before = 200; handles_after = 203 }
  foreach ($k in $Cancel.Keys) { $c[$k] = $Cancel[$k] }
  @{ ok = $true; files = @($Files); cancel = $c } | ConvertTo-Json -Depth 5 -Compress
}
function Say-Smoke([string[]]$Marks, [string[]]$Failures = @()) { @{ ok = -not $Failures.Count; steps = @($Marks | ForEach-Object { @{ step = $_; at_ms = 1 } }); failures = @($Failures) } | ConvertTo-Json -Depth 4 -Compress }
$HandGood = @("[PASS] before :: the package's SHA-256 is the one expected (508d)", "[PASS] apply :: Update.exe apply ends with 0", "[PASS] start 1 of 2 :: its window answers", "[PASS] quit after start 1 :: Comma ended by itself with 0",
  "[PASS] start 2 of 2 :: its window answers", 'REAL_WINDOWS_RECEIPT="passed(tester=manual,restarts=2/2)"') -join "`r`n"

# One run on a made-up computer, changed by $Change: its receipt, and what is left of its folder.
function Try-Batch([scriptblock]$Change) {
  $dir = Join-Path $Top ([guid]::NewGuid().ToString("N"))
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $dir "Temp")
  foreach ($n in @("TMPDIR", "TEMP", "TMP")) { [Environment]::SetEnvironmentVariable($n, (Join-Path $dir "Temp")) }
  $script:W = @{ windows = $true; clock = [datetime]::new(2026, 12, 26, 10, 0, 0, [System.DateTimeKind]::Utc); home = (Join-Path $dir "person"); pid = 100; procs = @(); ended = @(); said = @(); runs = @()
    keys_stay = "none"; synch = ""; class = ""; hangs = @(); slow = @(); limit = 0; limited = $false; shot = $true; flat = $false; quits = $true; stuck = $false; stub_port = 4242
    smoke = (Say-Smoke @("sign_in", "synch_life_real")); smoke_code = 0; native = { param($Dir) Say-Native (Read-Right $Dir) }; native_code = 0; hand = $HandGood; hand_code = 0; hand_also = { }
    node_exe = ""; pion_smoke_script = ""; pion_ver_code = 0; pion_ver_out = "comma-station-pion 0.1.0 roles:host,connector commands:run,status"; pion_smoke_run = { param($f, $a, $e) @{ code = 0; out = ""; err = "" } }
    fetch_feed = { param($u) throw "unexpected fetch $u" }; download_feed = { param($u, $d) throw "unexpected download $u" } }
  foreach ($d in @("HKCU", "HKLM")) {
    if (Get-PSDrive -Name $d -Scope Script -ErrorAction SilentlyContinue) { Remove-PSDrive -Name $d -Scope Script -Force }
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $dir $d)
    $null = New-PSDrive -Name $d -PSProvider FileSystem -Root (Join-Path $dir $d) -Scope Script
  }
  Reg-Put "HKCU:\Software\surf.comma.desktop" "WindowPlacement" "7"
  Reg-Put "$Classes\CLSID\$TheirClass\LocalServer32" "" "`"C:\Tools\comma.exe`""
  Reg-Put "$Tray\202" "ExecutablePath" "C:\Tools\comma.exe"
  # (one whose path cannot be read)
  Reg-Put $FirewallRules "odd" "v2.32|Action=Allow|Dir=In|App=C:\a`0b.exe|Name=x|"
  Reg-Put $FirewallRules "one" "v2.32|Action=Allow|Dir=In|App=C:\Tools\comma.exe|Name=x|"
  $W.data = Join-Path (Known-Folder "LocalApplicationData") "Comma\surf.comma.desktop\prod\comma.db"
  Put $W.data "the person's"
  Put (Join-Path (Known-Folder "LocalApplicationData") "velopack\velopack_surf.comma.desktop.log") "the person's`n"
  Put (Join-Path (Known-Folder "LocalApplicationData") "velopack\velopack_other.app.log") "another app's`n"
  $null = New-Proc ""
  $W.neighbour = New-Proc "C:\Tools\comma.exe"; $W.edge = New-Proc "C:\Program Files\EdgeWebView\msedgewebview2.exe" $false "--user-data-dir=C:\Other"
  $script:CandidatePackage = Join-Path $dir "c.nupkg"
  Pack $CandidatePackage @{ "surf.comma.desktop.nuspec" = "<package><metadata><id>surf.comma.desktop</id><version>2.0.0-pion.6</version></metadata></package>"; "lib/app/comma.exe" = "p"; "lib/app/Squirrel.exe" = "u"; "lib/app/comma_ExecutionStub.exe" = "s"
    "lib/app/resources/build.json" = "{`"buildSha`":`"$Cand40`"}"; "lib/app/resources/a%20b.txt" = "x" }
  $script:MainZip = Join-Path $dir "m.zip"
  Pack $MainZip @{ "Comma/Comma.exe" = "p"; "Comma/resources/build.json" = "{`"buildSha`":`"$Main40`"}" }
  $script:CandidateSha256 = (Get-FileHash -LiteralPath $CandidatePackage).Hash; $script:MainZipSha256 = (Get-FileHash -LiteralPath $MainZip).Hash
  $script:CandidateVersion = "2.0.0-pion.6"; $script:CandidateSha = "d4f97622e3"; $script:MainSha = $Main40; $script:LimitMinutes = 15; $script:CheckKit = $false
  $script:StagingFeedUrl = ""; $script:NoAutoDownload = $true; $script:PionSmokeScript = ""; $script:SkipPionSmoke = $false; $script:RequirePionSmoke = $false
  $script:Python = Join-Path $dir "python.exe"; Put $Python "py"; $script:Synch = Join-Path $dir "synch.exe"; Put $Synch "s"; $script:Stub = ""; $script:Machine = "desk 1"; $script:Tester = ""
  $script:Steps.Clear(); $script:Started.Clear(); $script:Shots.Clear(); $Results.Clear(); $script:Work = ""; $script:InstallRoot = Join-Path $dir "none"
  . $Change
  $threw = ""; $came = ""
  try { $came = Invoke-LsunBatch } catch { $threw = $_.Exception.Message }
  $file = if ($script:Work) { Join-Path $script:Work "receipt\receipt.json" } else { "" }
  $r = if ($file -and (Test-Path -LiteralPath $file)) { [System.IO.File]::ReadAllText($file) | ConvertFrom-Json } else { $null }
  $of = @{}; if ($r) { foreach ($s in $r.steps) { $of[$s.id] = $s.status } }
  [pscustomobject]@{ threw = $threw; came = "$came"; r = $r; of = $of; left = $(if ($script:Work -and (Test-Path -LiteralPath $script:Work)) { @(Get-ChildItem -LiteralPath $script:Work | ForEach-Object { $_.Name }) -join "," } else { "" }) }
}
function Hold([string]$Name, [bool]$Ok, $Got) { if (-not $Ok) { throw "lsun-batch-verify, $($Name): $($Got | ConvertTo-Json -Compress -Depth 6)" } }
# Whatever went on: the person's things as they were, none of this run's programs, none of theirs ended, one folder left.
function Hold-Clean([string]$Name, $Got, [bool]$Velopack = $true) {
  $keys = @("HKCU:\Software\$($script:RunId2)", "$Classes\AppUserModelId\$($script:RunId2)", "$Tray\101") + $(if ($W.class -ceq $MyClass) { "$Classes\CLSID\$MyClass" } else { @() })
  Hold "$($Name): none of the run's own keys is left" (@($keys | Where-Object { $_ -notlike "HKCU:\$($W.keys_stay)" -and (Test-Path -LiteralPath $_) }).Count -eq 0) $keys
  Hold "$($Name): the person's keys are" (@(@("HKCU:\Software\surf.comma.desktop", "$Classes\CLSID\$TheirClass", "$Tray\202") | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0) $W.class
  Hold "$($Name): it is over within its limit, the last resort set within it and called off" ($Got.r.seconds -le 60 * $LimitMinutes -and $W.limit -gt 0 -and $W.limit -lt 60 * $LimitMinutes -and -not $W.limited) @($Got.r.seconds, $W.limit, $W.limited)
  Hold "$($Name): the receipt alone is left" ($Got.left -ceq "receipt") $Got.left
  Hold "$($Name): the person's data is there" ([System.IO.File]::ReadAllText($W.data) -ceq "the person's") $W.data
  $logs = Join-Path (Known-Folder "LocalApplicationData") "velopack"
  if ($Velopack) { Hold "$($Name): Velopack's own log is the person's again" (@(Get-ChildItem -LiteralPath $logs).Count -eq 2 -and [System.IO.File]::ReadAllText((Join-Path $logs "velopack_surf.comma.desktop.log")) -ceq "the person's`n") $logs }
  $other = if (@($W.runs | Where-Object { $_.name -ceq "hand-verify" }).Count) { "another app's, later`n" } else { "another app's`n" }
  Hold "$($Name): another app's log is as it wrote it" ([System.IO.File]::ReadAllText((Join-Path $logs "velopack_other.app.log")) -ceq $other) $logs
  Hold "$($Name): a neighbour and another program's page run on" (-not $W.neighbour.HasExited -and -not $W.edge.HasExited -and $W.ended -notcontains $W.neighbour.Id -and $W.ended -notcontains $W.edge.Id) $W.ended
}

$envWas = @{}; foreach ($n in @("TMPDIR", "TEMP", "TMP")) { $envWas[$n] = [Environment]::GetEnvironmentVariable($n) }
$null = New-Item -ItemType Directory -Path $Top
try {
  # ---- all goes well ----
  if (My-Turn) {
  $g = Try-Batch { }
  Hold "a good run ends" ($g.threw -ceq "" -and $g.came -ceq "partial") @($g.threw, $g.came, @($g.r.steps | ForEach-Object { $s = $_; $s.auto | Where-Object { $_.ok -eq $false } | ForEach-Object { "$($s.id) $($_.check): $($_.detail)" } }))
  Hold "nothing a person is to see is counted as done" ($g.r.steps_auto -ceq "0/10" -and $g.r.steps_partial -ceq "3/10" -and (@($g.r.person) -join ",") -ceq "C3,C4,C5,C6,C7,C8,C9") $g.r
  Hold "the ten steps, each once" (@($g.r.steps | Where-Object { $_.group -ceq "candidate" }).Count -eq 10) $g.r.steps
  Hold "what passed and what did not get tried" ($g.of.M1 -ceq "pass" -and $g.of.M2 -ceq "blocked" -and $g.of.M3 -ceq "partial" -and $g.of.M4 -ceq "pass" -and $g.of.E1 -ceq "pass") $g.of
  $e1 = @($g.r.steps | Where-Object { $_.id -ceq "E1" })[0]
  Hold "E1 emits the three stable check keys all passing" (((@($e1.auto | ForEach-Object { $_.key }) -join ",") -ceq "state_diff,processes,files_registry") -and (@($e1.auto | Where-Object { $_.ok -ne $true }).Count -eq 0)) $e1
  Hold "the receipt's own fields" ($g.r.os -and $g.r.machine -ceq "desk_1" -and @($g.r.gpu).Count -eq 1 -and $g.r.candidate_sha -ceq "d4f97622e3" -and $g.r.main_sha -ceq $Main40 -and (@($g.r.screenshots) -join ",") -ceq "candidate.png" -and @($g.r.leftover_procs).Count -eq 0 -and @($g.r.leftover_traces).Count -eq 0) $g.r
  Hold "a summary in Chinese beside it" (([System.IO.File]::ReadAllText((Join-Path $script:Work "receipt\summary.txt"))) -clike "真 Windows 批量核验：部分通过*0/10*3/10*") $W.said
  Hold-Clean "a good run" $g
  Hold "what was still running is told" (@($g.r.ended_by_force).Count -eq 1 -and $g.r.ended_by_force[0] -clike "*msedgewebview2.exe") $g.r.ended_by_force
  foreach ($r in $W.runs) {
    foreach ($k in @("LOCALAPPDATA", "APPDATA", "USERPROFILE", "TEMP", "TMP")) { Hold "$($r.name): $k is in the run's folder" (Test-Inside $r.env[$k] $script:Work) $r.env }
    Hold "$($r.name): its id is not the person's" ($r.env.INVAR_APP_ID -clike "surf.comma.lsunverify.*") $r.env
  }
  Hold "the smoke test is given a copy of synch.exe in the run's folder" ($W.synch -ceq "s") $W.synch
  $hand = @($W.runs | Where-Object { $_.name -ceq "hand-verify" })[0]
  Hold "hand-verify is given the run's own install, marked portable, and a log of its own" ($hand.there -and $hand.line -clike "*-InstallRoot $(Join-Path $script:Work 'Local\surf.comma.desktop') -VelopackLog $($script:Work)*") $hand
  Hold "a Comma that quits is not waited for longer than it may take" (@($W.runs | Where-Object { $_.name -ceq "quit" -and $_.seconds -le 100 }).Count -eq 1) $W.runs
  Hold "each program is given no longer than the run has" (@($W.runs | Where-Object { $_.seconds -gt 840 -or $_.seconds -lt 1 }).Count -eq 0) $W.runs
  }
  if (My-Turn) {
  $g = Try-Batch { $W.smoke = Say-Smoke @("sign_in", "synch_life_real", "win_mdns_loopback") }
  Hold "a smoke test that tries the local network is said to" ($g.of.M2 -ceq "partial") $g.of
  }

  # ---- each thing gone wrong, or not there ----
  foreach ($c in @(
    @{ name = "the smoke test fails"; change = { $W.smoke = Say-Smoke @("sign_in") @("no reply"); $W.smoke_code = 1 }; of = @{ M1 = "fail"; M4 = "pass"; E1 = "pass" } },
    @{ name = "the smoke test says ok and exits 1"; change = { $W.smoke_code = 1 }; of = @{ M1 = "fail" } },
    @{ name = "the smoke test says nothing"; change = { $W.smoke = "" }; of = @{ M1 = "fail"; M2 = "blocked" } },
    @{ name = "the smoke test does not end"; change = { $W.smoke_code = $null; $W.smoke = "" }; of = @{ M1 = "fail" } },
    @{ name = "the real synch did not run"; change = { $W.smoke = Say-Smoke @("sign_in") }; of = @{ M1 = "fail" } },
    @{ name = "no synch.exe given"; change = { $script:Synch = ""; $W.smoke = Say-Smoke @("sign_in") }; of = @{ M1 = "partial" }; came = "partial" },
    @{ name = "the local network fails"; change = { $W.smoke = Say-Smoke @("synch_life_real") @("win_mdns: 5353 in use"); $W.smoke_code = 1 }; of = @{ M2 = "fail" } },
    @{ name = "no Python"; change = { $script:Python = "" }; of = @{ M1 = "blocked"; M2 = "blocked"; M3 = "partial" }; came = "partial" },
    @{ name = "the stub does not start"; change = { $W.stub_port = 0 }; of = @{ M1 = "blocked" }; came = "partial" },
    @{ name = "a build of another commit"; change = { $script:MainSha = "a" * 40 }; of = @{ M1 = "fail" } },
    @{ name = "a build without the probe"; change = { $W.native = { "unknown argument --native-probe" }; $W.native_code = 2 }; of = @{ M3 = "blocked"; M4 = "blocked" }; came = "partial" },
    @{ name = "the probe says nothing"; change = { $W.native = { "" }; $W.native_code = -1073741819 }; of = @{ M3 = "fail"; M4 = "fail" } },
    @{ name = "a file read wrong, the program sure of it"; change = { $W.native = { param($Dir) $f = Read-Right $Dir; $f[0].words = @("µØÇø"); Say-Native $f } }; of = @{ M3 = "fail"; M4 = "pass" } },
    @{ name = "a file not told of"; change = { $W.native = { param($Dir) Say-Native @(Read-Right $Dir | Select-Object -Skip 1) } }; of = @{ M3 = "fail" } },
    @{ name = "a request that was not given up"; change = { $W.native = { param($Dir) Say-Native (Read-Right $Dir) @{ not_cancelled = @("localhost: answered") } } }; of = @{ M3 = "partial"; M4 = "fail" } },
    @{ name = "a request slow to end"; change = { $W.native = { param($Dir) Say-Native (Read-Right $Dir) @{ slowest_ms = 1001 } } }; of = @{ M4 = "fail" } },
    @{ name = "handles left open"; change = { $W.native = { param($Dir) Say-Native (Read-Right $Dir) @{ handles_after = 209 } } }; of = @{ M4 = "fail" } },
    @{ name = "handles not counted"; change = { $W.native = { param($Dir) Say-Native (Read-Right $Dir) @{ handles_before = -1; handles_after = -1 } } }; of = @{ M4 = "fail" } },
    @{ name = "nothing given up"; change = { $W.native = { param($Dir) Say-Native (Read-Right $Dir) @{ tries = 0 } } }; of = @{ M4 = "fail" } },
    @{ name = "no request got as far as waiting for a reply"; change = { $W.native = { param($Dir) Say-Native (Read-Right $Dir) @{ heard = 0 } } }; of = @{ M4 = "fail" } },
    @{ name = "a build with no program"; change = { Remove-Item -LiteralPath $MainZip; Pack $MainZip @{ "Comma/readme.txt" = "x" }; $script:MainZipSha256 = (Get-FileHash -LiteralPath $MainZip).Hash }; of = @{ M0 = "fail"; C1 = "partial" } },
    @{ name = "the candidate does not pass"; change = { $W.hand = "[PASS] apply :: Update.exe apply ends with 0`n[FAIL] start 1 of 2 :: no crash or hang is recorded"; $W.hand_code = 1 }; of = @{ C1 = "fail"; C2 = "person"; M4 = "pass" } },
    @{ name = "hand-verify ends well with no receipt"; change = { $W.hand = $HandGood -replace 'REAL_WINDOWS_RECEIPT.*', '' }; of = @{ C1 = "fail" } },
    @{ name = "hand-verify stopped by its time"; change = { $W.hangs = @("hand-verify") }; of = @{ C1 = "fail"; C2 = "person"; C10 = "partial"; E1 = "pass" }; shots = 0; forced = 2; quits = 0 },
    @{ name = "every program hangs"; change = { $W.hangs = @("smoke", "native-probe", "hand-verify") }; of = @{ M1 = "fail"; M4 = "fail"; C1 = "fail"; E1 = "pass" }; shots = 0; forced = 2; quits = 0 },
    @{ name = "every program is slow, and Comma hangs as it quits"; change = { $W.slow = @("smoke", "native-probe", "hand-verify"); $W.hangs = @("quit") }; of = @{ M1 = "pass"; C1 = "partial"; C10 = "fail"; E1 = "pass" }; forced = 2; quits = 1 },
    @{ name = "every program is slow, and Comma can neither quit nor be ended"; change = { $W.slow = @("smoke", "native-probe", "hand-verify"); $W.hangs = @("quit"); $W.stuck = $true }; of = @{ C10 = "fail"; E1 = "fail" }; left = 1 },
    @{ name = "a candidate of another commit"; change = { $script:CandidateSha = "a" * 10 }; of = @{ C1 = "fail" } },
    @{ name = "a blank window"; change = { $W.flat = $true }; of = @{ C1 = "fail" } },
    @{ name = "no picture"; change = { $W.shot = $false }; of = @{ C1 = "partial" }; shots = 0; came = "partial"; unseen = "C1" },
    @{ name = "Comma does not quit"; change = { $W.quits = $false }; of = @{ C10 = "fail"; E1 = "pass" }; forced = 2 },
    @{ name = "a program that cannot be ended"; change = { $W.quits = $false; $W.stuck = $true }; of = @{ E1 = "fail" }; left = 1 },
    @{ name = "the person's data changed"; change = { $W.hand_also = { Put "$($W.data)-wal" "x" } }; of = @{ E1 = "fail" } },
    @{ name = "the person's registry changed"; change = { $W.hand_also = { Reg-Put "$Classes\comma" "" "x" } }; of = @{ E1 = "fail" } },
    @{ name = "the empty shared Run key root appeared during the run"; change = {
      $W.hand_also = { $null = New-Item -ItemType Directory -Force -Path $LoginKey }
    }; of = @{ E1 = "pass" }; came = "partial" },
    @{ name = "Run gained an unrelated startup value"; change = {
      $W.hand_also = { Reg-Put $LoginKey "Example" "example.exe" }
    }; of = @{ E1 = "fail" } },
    @{ name = "a startup argument changed case"; change = {
      Reg-Put $LoginKey "Example" "example.exe -a"
      $W.hand_also = { Reg-Put $LoginKey "Example" "example.exe -A" }
    }; of = @{ E1 = "fail" } },
    @{ name = "Run lost its default value but the key stayed"; change = {
      Reg-Put $LoginKey "" "example.exe"
      $W.hand_also = { $global:LsunRegistry[(Get-Item -LiteralPath $LoginKey).FullName].Remove("") }
    }; of = @{ E1 = "fail" } },
    @{ name = "Run gained an empty subkey"; change = {
      $W.hand_also = { $null = New-Item -ItemType Directory -Force -Path "$LoginKey\Run" }
    }; of = @{ E1 = "fail" } },
    @{ name = "an empty Comma key was created"; change = {
      $W.hand_also = { $null = New-Item -ItemType Directory -Force -Path "HKCU:\Software\surf.comma.desktop.pion" }
    }; of = @{ E1 = "fail" } },
    @{ name = "more of the person's files than there is time to read"; change = { foreach ($i in 1..70) { Put (Join-Path (Known-Folder "LocalApplicationData") "Comma\cache\$i") "x" } }; of = @{ C1 = "partial"; E1 = "partial" }; came = "partial" },
    @{ name = "more of them after than before"; change = { foreach ($i in 1..50) { Put (Join-Path (Known-Folder "LocalApplicationData") "Comma\cache\$i") "x" } }; of = @{ C1 = "partial"; E1 = "partial" }; came = "partial" },
    @{ name = "a shortcut added"; change = { $W.hand_also = { Put (Join-Path (Known-Folder "Desktop") "Comma.lnk") "x" } }; of = @{ E1 = "fail" } },
    @{ name = "its notifications' class was registered"; change = { $W.class = $MyClass }; of = @{ E1 = "pass" }; came = "partial" },
    @{ name = "its notifications name another program's class"; change = { $W.class = $TheirClass }; of = @{ E1 = "pass" }; came = "partial" },
    @{ name = "the first of the run's own keys cannot be removed"; change = { $W.class = $MyClass; $W.keys_stay = "Software\Classes\CLSID\*" }; of = @{ E1 = "fail" }; trace = "*CLSID*access denied*" },
    @{ name = "none of the run's own keys can be removed"; change = { $W.keys_stay = "*" }; of = @{ E1 = "fail" }; trace = "registry: Control Panel\NotifyIconSettings\101" },
    @{ name = "firewall rules made for the run's program"; change = { $W.hand_also = {
      $exe = Join-Path $InstallRoot "current\comma.exe"
      Reg-Put $FirewallRules "two" "v2.32|Action=Block|Dir=In|App=$exe|Name=Comma In|"
      Reg-Put $FirewallRules "three" "v2.32|Name=Comma Out|App=$exe|Dir=Out|Action=Allow|"
      Reg-Put $FirewallRules "other" "v2.32|Action=Block|Dir=In|App=$($script:Work)-other\comma.exe|Name=Other|"
    } }; of = @{ E1 = "fail" }; trace = "firewall rule: comma.exe"; firewall = $true },
    @{ name = "the person's Comma runs"; change = { $W.own = New-Proc (Join-Path (Known-Folder "LocalApplicationData") "surf.comma.desktop\current\comma.exe") }; of = @{ C1 = "blocked"; C2 = "blocked"; C10 = "blocked"; M1 = "pass"; E1 = "partial" }; came = "partial"; hand = 0; shots = 0 },
    @{ name = "no time for the candidate"; change = { $script:LimitMinutes = 5 }; of = @{ C1 = "blocked"; M4 = "pass" }; came = "partial"; hand = 0; shots = 0 }
  )) {
    if (-not (My-Turn)) { continue }
    $r = Try-Batch $c.change
    Hold "$($c.name): there is a receipt" ($r.threw -ceq "" -and $null -ne $r.r) $r
    foreach ($k in $c.of.Keys) { Hold "$($c.name): $k is $($c.of[$k])" ($r.of.ContainsKey($k) -and $r.of[$k] -ceq $c.of[$k]) @($r.of, $r.r.steps) }
    $want = if ($c.ContainsKey("came")) { $c.came } else { "fail" }
    Hold "$($c.name): the whole is $want" ($r.came -ceq $want -and $r.r.result -ceq $want) $r.came
    Hold "$($c.name): no step is wholly done" ($r.r.steps_auto -ceq "0/10") $r.r.steps_auto
    if ($c.ContainsKey("hand")) { Hold "$($c.name): the candidate is not started" (@($W.runs | Where-Object { $_.name -ceq "hand-verify" }).Count -eq 0) $W.runs }
    if ($c.ContainsKey("trace")) { Hold "$($c.name): it is told" (@($r.r.leftover_traces | Where-Object { $_ -like $c.trace }).Count -eq 1) $r.r.leftover_traces } elseif ($r.of.E1 -cne "fail") { Hold "$($c.name): no trace is told" (@($r.r.leftover_traces).Count -eq 0) $r.r.leftover_traces }
    $report = Join-Path $script:Work "receipt\firewall-traces.txt"
    if ($c.ContainsKey("firewall")) {
      $rows = [System.IO.File]::ReadAllLines($report)
      $exe = Redact (Join-Path $InstallRoot "current\comma.exe")
      Hold "only the two matching rules are reported, including their paths" ($rows.Count -eq 2 -and
        $rows -ccontains "Rule=two`tName=Comma In`tDirection=In`tAction=Block`tApp=$exe" -and
        $rows -ccontains "Rule=three`tName=Comma Out`tDirection=Out`tAction=Allow`tApp=$exe") $rows
      Hold "the summary points to the report" ([System.IO.File]::ReadAllText((Join-Path $script:Work "receipt\summary.txt")).Contains("receipt/firewall-traces.txt")) $r
      Hold "all firewall rules are left alone" (@((Get-Item -LiteralPath $FirewallRules).GetValueNames()).Count -eq 5) $rows
    } else { Hold "no report for unrelated rules" (-not (Test-Path -LiteralPath $report)) $report }
    if ($c.ContainsKey("quits")) { Hold "$($c.name): Comma is asked to quit $($c.quits) times, with time to do it" (@($W.runs | Where-Object { $_.name -ceq "quit" -and $_.seconds -ge 90 }).Count -eq $c.quits) $W.runs }
    if ($c.ContainsKey("shots")) { Hold "$($c.name): no picture is named" (@($r.r.screenshots).Count -eq 0) $r.r.screenshots }
    if ($c.ContainsKey("unseen")) { Hold "$($c.name): it is said not to have been seen" (@($r.r.steps | Where-Object { $_.id -ceq $c.unseen } | ForEach-Object { $_.auto } | Where-Object { $null -eq $_.ok }).Count -eq 1) $r.r.steps }
    if ($c.ContainsKey("forced")) { Hold "$($c.name): what had to be ended is told" (@($r.r.ended_by_force).Count -eq $c.forced) $r.r.ended_by_force }
    Hold "$($c.name): what is left is told" (@($r.r.leftover_procs).Count -eq $(if ($c.ContainsKey("left")) { $c.left } else { 0 })) $r.r.leftover_procs
    Hold-Clean $c.name $r
    if ($W.ContainsKey("own")) { Hold "$($c.name): it runs on" (-not $W.own.HasExited -and $W.ended -notcontains $W.own.Id) $W.ended }
  }

  # ---- a run that does not begin: nothing made ----
  foreach ($c in @(
    @{ name = "not Windows"; change = { $W.windows = $false }; says = "*on Windows only*" },
    @{ name = "another package"; change = { $script:CandidateSha256 = "a" * 64 }; says = "-CandidatePackage is *" },
    @{ name = "another build"; change = { $script:MainZipSha256 = "a" * 64 }; says = "-MainZip is *" },
    @{ name = "no build"; change = { $script:MainZip = "" }; says = "-MainZip: no file*" },
    @{ name = "no commit"; change = { $script:MainSha = "main" }; says = "a commit is *" },
    @{ name = "another version"; change = { $script:CandidateVersion = "2.0.0-pion.7" }; says = "the candidate is *" },
    @{ name = "too long"; change = { $script:LimitMinutes = 16 }; says = "-LimitMinutes is 3 to 15" },
    @{ name = "conflicting pion flags"; change = { $script:SkipPionSmoke = $true; $script:RequirePionSmoke = $true }; says = "*cannot be used together*" },
    @{ name = "staging_feed with -SkipPionSmoke in full mode is rejected"; change = { $script:MainZip = ""; $script:MainZipSha256 = ""; $script:MainSha = ""; $script:NoAutoDownload = $false; $script:StagingFeedUrl = "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/releases.staging.json"; $script:SkipPionSmoke = $true }; says = "*-SkipPionSmoke cannot be used with dynamic staging_feed*" }
  )) {
    if (-not (My-Turn)) { continue }
    $r = Try-Batch $c.change
    Hold $c.name ($r.threw -clike $c.says -and -not $script:Work -and $W.runs.Count -eq 0) $r
  }
  if (My-Turn) {
  $r = Try-Batch { $W.windows = $false; $script:CheckKit = $true }
  Hold "the kit alone checked, anywhere: nothing made or started" ($r.came -ceq "kit" -and -not $script:Work -and $W.runs.Count -eq 0) $r

  }

  # ---- what is this run's own ----
  if (My-Turn) {
  Hold "Resolve-LongPath handles empty, temp, and missing paths safely" ((Resolve-LongPath "") -ceq "" -and (Resolve-LongPath $Top) -ceq $Top -and (Resolve-LongPath (Join-Path $Top "absent")) -ceq [System.IO.Path]::GetFullPath((Join-Path $Top "absent"))) $Top
  $null = Try-Batch { }
  $id = $script:RunId2
  Reg-Put "HKCU:\Software\$id" "WindowPlacement" "1"; Reg-Put "$Classes\AppUserModelId\$id" "DisplayName" "Comma"
  Hold "its keys are found by its id" (@(Own-Keys).Count -eq 2) @(Own-Keys)
  foreach ($no in @("", "surf.comma.desktop", "surf.comma.lsunverify.", "surf.comma.lsunverify.2\x")) { $script:RunId2 = $no; Hold "without its own id ($no) no key is" (@(Own-Keys).Count -eq 0) @(Own-Keys) }
  $script:RunId2 = $id; $was = $script:Work; $script:Work = ""
  Hold "nor without its folder" (@(Own-Keys).Count -eq 0) @(Own-Keys)
  # (its build.json at the top: the folder above it is not the build's)
  $script:Work = $was; Put (Join-Path $script:Work "other.exe") "x"
  Remove-Item -LiteralPath $MainZip; Pack $MainZip @{ "build.json" = "{}" }
  $said = try { Main-Program } catch { $_.Exception.Message }
  Hold "a program outside the build is not taken for it" ($said -clike "the build holds 0 programs*") $said
  }

  # ---- Main-Program: invar-updater.exe helper exclusion & strict build.json identity/channel checks ----
  if (My-Turn) {
  $mpBase = Join-Path $Top "main-program-cases"
  $savedWork = $script:Work
  $savedMainZip = $script:MainZip
  $savedMainAppDir = $script:MainAppDir
  $savedFeedAsset = $script:FeedAsset
  $savedMainSource = $script:MainSource
  try {
    # Verify both Read-BuildJsonTopKeys (JsonDocument on PS 7+) and Read-BuildJsonTopKeysXmlReader (PS 5.1 fallback) catch all duplicate-key variants
    foreach ($dupCase in @(
      @{ name = "exact duplicate channel"; json = "{`"identity`":`"inherit`",`"channel`":`"prod`",`"channel`":`"staging`"}" },
      @{ name = "unicode-escaped duplicate channel"; json = "{`"identity`":`"inherit`",`"ch\u0061nnel`":`"prod`",`"channel`":`"staging`"}" },
      @{ name = "case-variant duplicate channel"; json = "{`"identity`":`"inherit`",`"Channel`":`"prod`",`"channel`":`"staging`"}" }
    )) {
      $errPrimary = try { $null = Read-BuildJsonTopKeys $dupCase.json; "" } catch { $_.Exception.Message }
      Hold "Read-BuildJsonTopKeys rejects $($dupCase.name)" ($errPrimary -clike "the build's resources/build.json has duplicate top-level key*") $errPrimary
      $errXml = try { $null = Read-BuildJsonTopKeysXmlReader $dupCase.json; "" } catch { $_.Exception.Message }
      Hold "Read-BuildJsonTopKeysXmlReader rejects $($dupCase.name)" ($errXml -clike "the build's resources/build.json has duplicate top-level key*") $errXml
    }
    $mpCases = @(
      @{
        name = "1158+ staging inherit nupkg selects comma-staging.exe beside Squirrel/ExecutionStub/invar-updater"
        ext = ".nupkg"
        files = @{
          "surf.comma.desktop.staging.nuspec" = "<package><metadata><id>surf.comma.desktop.staging</id><version>2.0.0-pion.1160</version></metadata></package>"
          "lib/app/comma-staging.exe" = "app"
          "lib/app/Squirrel.exe" = "updater"
          "lib/app/comma-staging_ExecutionStub.exe" = "stub"
          "lib/app/invar-updater.exe" = "helper"
          "lib/app/resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"channel`":`"staging`",`"identity`":`"inherit`",`"buildSha`":`"$Main40`"}"
        }
        expectLeaf = "comma-staging.exe"
      },
      @{
        name = "1158+ staging inherit unified zip selects comma-staging.exe beside invar-updater"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"channel`":`"staging`",`"identity`":`"inherit`",`"buildSha`":`"$Main40`"}"
        }
        expectLeaf = "comma-staging.exe"
      },
      @{
        name = "prod inherit build selects comma.exe beside invar-updater"
        ext = ".zip"
        files = @{
          "comma.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"channel`":`"prod`",`"identity`":`"inherit`",`"buildSha`":`"$Main40`"}"
        }
        expectLeaf = "comma.exe"
      },
      @{
        name = "legacy own zip selects Comma.exe"
        ext = ".zip"
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"versionCode`":1103,`"channel`":`"staging`",`"identity`":`"own`",`"buildSha`":`"$Main40`"}"
        }
        expectLeaf = "Comma.exe"
      },
      @{
        name = "omitted identity with staging channel defaults to own and accepts Comma.exe"
        ext = ".zip"
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectLeaf = "Comma.exe"
      },
      @{
        name = "legacy local bare buildSha fixture selects Comma.exe"
        ext = ".zip"
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"buildSha`":`"$Main40`"}"
        }
        expectLeaf = "Comma.exe"
      },
      @{
        name = "extra rogue exe beside invar-updater still fails with 2 programs"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "rogue.exe" = "rogue"
          "resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"channel`":`"staging`",`"identity`":`"inherit`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build holds 2 programs beside resources, not one"
      },
      @{
        name = "only invar-updater.exe without main app fails with 0 programs"
        ext = ".zip"
        files = @{
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"channel`":`"staging`",`"identity`":`"inherit`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build holds 0 programs beside resources, not one"
      },
      @{
        name = "mismatched sole exe fails closed against build.json inherit+staging"
        ext = ".zip"
        files = @{
          "wrong.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"channel`":`"staging`",`"identity`":`"inherit`",`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's program 'wrong.exe' does not match resources/build.json expected 'comma-staging.exe'*"
      },
      @{
        name = "omitted identity with staging channel rejects placeholder.exe"
        ext = ".zip"
        files = @{
          "placeholder.exe" = "app"
          "resources/build.json" = "{`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's program 'placeholder.exe' does not match resources/build.json expected 'Comma.exe'*"
      },
      @{
        name = "duplicate channel prod then staging with comma-staging.exe fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"identity`":`"inherit`",`"channel`":`"prod`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's resources/build.json has duplicate top-level key 'channel'*"
      },
      @{
        name = "duplicate channel staging then prod with comma.exe fails closed"
        ext = ".zip"
        files = @{
          "comma.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"identity`":`"inherit`",`"channel`":`"staging`",`"channel`":`"prod`",`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's resources/build.json has duplicate top-level key 'channel'*"
      },
      @{
        name = "duplicate identical channel value with comma-staging.exe fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"identity`":`"inherit`",`"channel`":`"staging`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's resources/build.json has duplicate top-level key 'channel'*"
      },
      @{
        name = "unicode-escaped duplicate channel with comma-staging.exe fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"identity`":`"inherit`",`"ch\u0061nnel`":`"prod`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's resources/build.json has duplicate top-level key 'channel'*"
      },
      @{
        name = "duplicate identity own then inherit with comma-staging.exe fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"identity`":`"own`",`"identity`":`"inherit`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's resources/build.json has duplicate top-level key 'identity'*"
      },
      @{
        name = "inherit identity without channel fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"identity`":`"inherit`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json is missing required channel"
      },
      @{
        name = "own identity without channel with Comma.exe fails closed"
        ext = ".zip"
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"identity`":`"own`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json is missing required channel"
      },
      @{
        name = "versioned build.json without channel with Comma.exe fails closed"
        ext = ".zip"
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"versionCode`":1260,`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json is missing required channel"
      },
      @{
        name = "dynamic feed bare buildSha without channel with Comma.exe fails closed"
        ext = ".zip"
        asFeed = $true
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json is missing required channel"
      },
      @{
        name = "single-side invalid identity bogus fails closed"
        ext = ".zip"
        files = @{
          "Comma.exe" = "app"
          "resources/build.json" = "{`"identity`":`"bogus`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid identity"
      },
      @{
        name = "single-side invalid channel dev fails closed"
        ext = ".zip"
        files = @{
          "Comma.exe" = "app"
          "resources/build.json" = "{`"channel`":`"dev`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid channel"
      },
      @{
        name = "null identity value fails closed"
        ext = ".zip"
        files = @{
          "Comma.exe" = "app"
          "resources/build.json" = "{`"identity`":null,`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid identity"
      },
      @{
        name = "empty channel string fails closed"
        ext = ".zip"
        files = @{
          "Comma.exe" = "app"
          "resources/build.json" = "{`"channel`":`"`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid channel"
      },
      @{
        name = "whitespace-padded channel string fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "resources/build.json" = "{`"identity`":`"inherit`",`"channel`":`" staging `",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid channel"
      },
      @{
        name = "non-string array identity fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "resources/build.json" = "{`"identity`":[`"inherit`"],`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid identity"
      },
      @{
        name = "wrong-case Identity key fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "resources/build.json" = "{`"Identity`":`"inherit`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid identity"
      },
      @{
        name = "wrong-case Channel key fails closed"
        ext = ".zip"
        files = @{
          "comma-staging.exe" = "app"
          "resources/build.json" = "{`"identity`":`"inherit`",`"Channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectErr = "the build's resources/build.json has invalid channel"
      },
      @{
        name = "JSON null build.json fails closed as non-object"
        ext = ".zip"
        files = @{
          "Comma.exe" = "app"
          "resources/build.json" = "null"
        }
        expectErr = "the build's resources/build.json must be a JSON object"
      },
      @{
        name = "bare buildSha fixture rejects placeholder.exe"
        ext = ".zip"
        files = @{
          "Comma/placeholder.exe" = "app"
          "Comma/resources/build.json" = "{`"buildSha`":`"$Main40`"}"
        }
        expectErrLike = "the build's program 'placeholder.exe' does not match resources/build.json expected 'Comma.exe'*"
      }
    )
    $caseIdx = 0
    foreach ($mc in $mpCases) {
      $caseIdx++
      $caseDir = Join-Path $mpBase "case-$caseIdx"
      $null = New-Item -ItemType Directory -Force -Path $caseDir
      $pkgPath = Join-Path $caseDir "pkg$($mc.ext)"
      Pack $pkgPath $mc.files
      $script:Work = Join-Path $caseDir "work"
      $null = New-Item -ItemType Directory -Force -Path $script:Work
      $script:MainZip = $pkgPath
      $script:MainAppDir = ""
      if ($mc.ContainsKey("asFeed") -and $mc.asFeed) {
        $script:MainSource = "staging_feed"
        $script:FeedAsset = [ordered]@{ feed_kind = "invar" }
      } else {
        $script:MainSource = "local_zip"
        $script:FeedAsset = $null
      }
      if ($mc.ContainsKey("expectLeaf")) {
        $gotExe = Main-Program
        Hold $mc.name ((Split-Path -Leaf $gotExe) -ceq $mc.expectLeaf -and $script:MainAppDir -ceq (Split-Path -Parent $gotExe) -and (Test-Inside $script:MainAppDir $script:Work)) @($gotExe, $script:MainAppDir)
      } elseif ($mc.ContainsKey("expectErr")) {
        $said = try { $null = Main-Program; "" } catch { $_.Exception.Message }
        Hold $mc.name ($said -ceq $mc.expectErr) $said
      } else {
        $said = try { $null = Main-Program; "" } catch { $_.Exception.Message }
        Hold $mc.name ($said -clike $mc.expectErrLike) $said
      }
    }
    foreach ($e2e in @(
      @{
        name = "Try-Batch local M0 fails closed with zero launches on duplicate channel key"
        viaFeed = $false
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"identity`":`"inherit`",`"channel`":`"prod`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectDetailLike = "the build's resources/build.json has duplicate top-level key 'channel'*"
      },
      @{
        name = "Try-Batch local M0 fails closed with zero launches on versioned package missing channel"
        viaFeed = $false
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"versionCode`":1260,`"buildSha`":`"$Main40`"}"
        }
        expectDetailLike = "the build's resources/build.json is missing required channel*"
      },
      @{
        name = "Try-Batch feed M0 fails closed with zero launches on duplicate channel key"
        viaFeed = $true
        files = @{
          "comma-staging.exe" = "app"
          "invar-updater.exe" = "helper"
          "resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"identity`":`"inherit`",`"channel`":`"prod`",`"channel`":`"staging`",`"buildSha`":`"$Main40`"}"
        }
        expectDetailLike = "the build's resources/build.json has duplicate top-level key 'channel'*"
      },
      @{
        name = "Try-Batch feed M0 fails closed with zero launches on versioned package missing channel"
        viaFeed = $true
        files = @{
          "Comma/Comma.exe" = "app"
          "Comma/resources/build.json" = "{`"version`":`"2.0.0-pion.1160`",`"versionCode`":1260,`"buildSha`":`"$Main40`"}"
        }
        expectDetailLike = "the build's resources/build.json is missing required channel*"
      }
    )) {
      $badZip = Join-Path $mpBase "e2e-$([guid]::NewGuid().ToString('N')).zip"
      Pack $badZip $e2e.files
      $badSha = (Get-FileHash -LiteralPath $badZip -Algorithm SHA256).Hash.ToLowerInvariant()
      $badSize = (Get-Item -LiteralPath $badZip).Length
      $gBadM0 = Try-Batch {
        $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
        if ($e2e.viaFeed) {
          $script:MainZip = ""; $script:MainZipSha256 = ""; $script:MainSha = ""
          $script:NoAutoDownload = $false
          $script:StagingFeedUrl = "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/latest-windows-x64.json"
          $W.fetch_feed = { param($u) [pscustomobject]@{ version = "2.0.0-pion.1160"; file = "bad-feed.zip"; sha256 = $badSha; size = $badSize } }
          $W.download_feed = { param($u, $d) $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $d); Copy-Item -LiteralPath $badZip -Destination $d -Force }
        } else {
          $script:MainZip = $badZip; $script:MainZipSha256 = $badSha; $script:MainSha = $Main40
        }
      }
      $m0Step = @($gBadM0.r.steps | Where-Object { $_.id -ceq "M0" })[0]
      Hold $e2e.name ($gBadM0.threw -ceq "" -and $gBadM0.came -ceq "fail" -and $gBadM0.of.M0 -ceq "fail" -and $W.runs.Count -eq 0 -and $script:Started.Count -eq 0 -and $null -ne $m0Step -and $m0Step.auto[0].detail -clike $e2e.expectDetailLike) @($gBadM0.threw, $gBadM0.came, $gBadM0.of, $W.runs.Count, $script:Started.Count, $m0Step)
      Hold-Clean $e2e.name $gBadM0
    }
  } finally {
    $script:Work = $savedWork
    $script:MainZip = $savedMainZip
    $script:MainAppDir = $savedMainAppDir
    $script:FeedAsset = $savedFeedAsset
    $script:MainSource = $savedMainSource
  }
  }

  # ---- dynamic Staging feed + strict pure-Pion station smoke (P1) ----
  if (My-Turn) {
  # 1. Dynamic Velopack staging feed resolution + .nupkg with Squirrel/ExecutionStub + delegated Patch 1 verifier (pass)
  $feedPkg = Join-Path $Top "staging-feed.nupkg"
  $feedCommit = "4be8137ee60d8db1a2300ae9a02f899de3de6922"
  Pack $feedPkg @{
    "surf.comma.desktop.staging.nuspec" = "<package><metadata><id>surf.comma.desktop.staging</id><version>2.0.0-pion.1121</version></metadata></package>"
    "lib/app/comma-staging.exe" = "app"
    "lib/app/Squirrel.exe" = "updater"
    "lib/app/comma-staging_ExecutionStub.exe" = "stub"
    "lib/app/resources/build.json" = "{`"version`":`"2.0.0-pion.1121`",`"channel`":`"staging`",`"identity`":`"inherit`",`"buildSha`":`"$feedCommit`"}"
    "lib/app/resources/native/station/mesh/target/release/comma-station.exe" = "launcher"
    "lib/app/resources/native/station/station/comma-station-pion.exe" = "pion"
    "lib/app/resources/native/station/station/main.js" = "node-main"
    "lib/app/resources/native/station/node/node.exe" = "node"
  }
  $feedSha = (Get-FileHash -LiteralPath $feedPkg -Algorithm SHA256).Hash.ToLowerInvariant()
  $fakeSmoke = Join-Path $Top "verify-installed-pion-smoke.mjs"
  Put $fakeSmoke "// stub"
  $g = Try-Batch {
    $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
    $script:MainZip = ""; $script:MainZipSha256 = ""; $script:MainSha = ""
    $script:NoAutoDownload = $false
    $script:StagingFeedUrl = "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/releases.staging.json"
    $W.node_exe = "C:\tools\node.exe"
    $W.pion_smoke_script = $fakeSmoke
    $W.fetch_feed = { param($u) [pscustomobject]@{ Assets = @([pscustomobject]@{ PackageId = "surf.comma.desktop.staging"; Version = "2.0.0-pion.1121"; Type = "Full"; FileName = "surf.comma.desktop.staging-2.0.0-pion.1121-staging-full.nupkg"; SHA256 = $feedSha.ToUpperInvariant(); Size = (Get-Item -LiteralPath $feedPkg).Length }) } }
    $W.download_feed = { param($u, $d) $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $d); Copy-Item -LiteralPath $feedPkg -Destination $d -Force }
    $W.pion_smoke_run = {
      param($file, $argv, $envMap)
      $outIdx = [array]::IndexOf($argv, "--out-dir")
      $outDir = $argv[$outIdx + 1]
      Put (Join-Path $outDir "installed-pion-smoke-report.json") (@{
        ok = $true
        package = @{ commit = $feedCommit; version = "2.0.0-pion.1121" }
        phase_a = @{ ok = $true; circuit_breaker_tripped = $false; station_json_ready = $true; live_after_recheck = $true; same_pion_instance_after_recheck = $true; process_proof = @{ degraded_snapshot_count = 0 } }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = 0 }
        process_proof = @{ snapshots_taken = 4; degraded_snapshot_count = 0; pion_child_pids_seen = @(4001); node_child_count = 0; packaged_node_count = 0; packaged_node_exec_count = 0; expected_blackbox_process_start_node_count = 1 }
      } | ConvertTo-Json -Depth 6)
      @{ code = 0; out = "INSTALLED_PION_SMOKE: ok=true"; err = "" }
    }
  }
  Hold "dynamic staging feed + delegated P1 passes cleanly" ($g.threw -ceq "" -and $g.of.M1 -ceq "pass" -and $g.of.P1 -ceq "pass" -and $g.of.E1 -ceq "pass" -and $g.r.main_sha -ceq $feedCommit -and $g.r.main_version -ceq "2.0.0-pion.1121" -and $g.r.main_source -ceq "staging_feed" -and $g.r.pion_station.node_child_count -eq 0 -and $g.r.pion_station.engine -ceq "pion" -and $g.r.pion_station.strict -eq $true -and $g.r.pion_station.commit -ceq $feedCommit -and $g.r.pion_station.failed -eq 0 -and $g.r.pion_station.circuit_breaker_tripped -eq $false -and $g.r.pion_station.phase_a_ok -eq $true -and $g.r.pion_station.same_pion_instance_after_recheck -eq $true -and $g.r.pion_station.degraded_snapshot_count -eq 0) @($g.threw, $g.of, $g.r)
  $pRun = @($W.runs | Where-Object { $_.name -ceq "pion-smoke" })[0]
  Hold "P1 sets strict pure-Pion env and clears overrides" ($pRun.env["COMMA_STATION_ENGINE"] -ceq "pion" -and $pRun.env["COMMA_STATION_ENGINE_STRICT"] -ceq "1" -and $null -eq $pRun.env["COMMA_STATION_PION"] -and $null -eq $pRun.env["COMMA_STATION_NODE"]) $pRun.env
  Hold "summary separates Node/QCC main group and strict pure-Pion group" (([System.IO.File]::ReadAllText((Join-Path $script:Work "receipt\summary.txt"))).Contains("严格纯 Pion Station 冒烟组")) $g.r
  Hold-Clean "dynamic staging feed" $g

  # 2. Delegated P1 fails closed when node.exe child is reported
  $gBad = Try-Batch {
    $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
    $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
    $W.node_exe = "C:\tools\node.exe"
    $W.pion_smoke_script = $fakeSmoke
    $W.pion_smoke_run = {
      param($file, $argv, $envMap)
      $outIdx = [array]::IndexOf($argv, "--out-dir")
      $outDir = $argv[$outIdx + 1]
      Put (Join-Path $outDir "installed-pion-smoke-report.json") (@{
        ok = $false
        package = @{ commit = $feedCommit; version = "2.0.0-pion.1121" }
        phase_a = @{ circuit_breaker_tripped = $false }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = 0 }
        process_proof = @{ snapshots_taken = 4; pion_child_pids_seen = @(4001); node_child_count = 1; packaged_node_count = 1; packaged_node_exec_count = 1 }
      } | ConvertTo-Json -Depth 6)
      @{ code = 1; out = "INSTALLED_PION_SMOKE: ok=false"; err = "node.exe child detected" }
    }
  }
  Hold "delegated P1 fails closed when node.exe child detected" ($gBad.of.P1 -ceq "fail" -and $gBad.came -ceq "fail") @($gBad.of, $gBad.came)

  # 2b. Delegated P1 strict raw validation regressions:
  #     - missing package.commit (must NOT backfill with $MainSha)
  #     - missing phase_a.circuit_breaker_tripped (must NOT infer false from top-level ok=true)
  #     - phase_a.ok=false despite top-level ok=true
  #     - bool masquerading as int (failed=$false / node_child_count=$false / packaged_node_count=$false)
  $badDelegatedCases = @(
    @{
      name = "delegated report missing package.commit must not backfill MainSha"
      report = @{
        ok = $true
        package = @{ version = "2.0.0-pion.1121" }
        phase_a = @{ ok = $true; circuit_breaker_tripped = $false; station_json_ready = $true; live_after_recheck = $true; same_pion_instance_after_recheck = $true; process_proof = @{ degraded_snapshot_count = 0 } }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = 0 }
        process_proof = @{ snapshots_taken = 4; degraded_snapshot_count = 0; pion_child_pids_seen = @(4001); node_child_count = 0; packaged_node_count = 0 }
      }
      extraCheck = { param($res) $res.r.pion_station.commit -ceq "" }
    },
    @{
      name = "delegated report missing circuit_breaker_tripped must not infer false from ok=true"
      report = @{
        ok = $true
        package = @{ commit = $feedCommit; version = "2.0.0-pion.1121" }
        phase_a = @{ ok = $true; station_json_ready = $true; live_after_recheck = $true; same_pion_instance_after_recheck = $true; process_proof = @{ degraded_snapshot_count = 0 } }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = 0 }
        process_proof = @{ snapshots_taken = 4; degraded_snapshot_count = 0; pion_child_pids_seen = @(4001); node_child_count = 0; packaged_node_count = 0 }
      }
      extraCheck = { param($res) $null -eq $res.r.pion_station.circuit_breaker_tripped }
    },
    @{
      name = "delegated report phase_a.ok=false fails even when top-level ok=true"
      report = @{
        ok = $true
        package = @{ commit = $feedCommit; version = "2.0.0-pion.1121" }
        phase_a = @{ ok = $false; circuit_breaker_tripped = $false; station_json_ready = $true; live_after_recheck = $true; same_pion_instance_after_recheck = $true; process_proof = @{ degraded_snapshot_count = 0 } }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = 0 }
        process_proof = @{ snapshots_taken = 4; degraded_snapshot_count = 0; pion_child_pids_seen = @(4001); node_child_count = 0; packaged_node_count = 0 }
      }
      extraCheck = { param($res) $res.r.pion_station.phase_a_ok -eq $false }
    },
    @{
      name = "delegated report rejects bool-as-int counts (failed/node_child_count/packaged_node_count=false)"
      report = @{
        ok = $true
        package = @{ commit = $feedCommit; version = "2.0.0-pion.1121" }
        phase_a = @{ ok = $true; circuit_breaker_tripped = $false; station_json_ready = $true; live_after_recheck = $true; same_pion_instance_after_recheck = $true; process_proof = @{ degraded_snapshot_count = 0 } }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = $false }
        process_proof = @{ snapshots_taken = 4; degraded_snapshot_count = 0; pion_child_pids_seen = @(4001); node_child_count = $false; packaged_node_count = $false }
      }
      extraCheck = { param($res) $res.r.pion_station.failed -eq -1 -and $res.r.pion_station.node_child_count -eq -1 -and $res.r.pion_station.packaged_node_exec_count -eq -1 }
    },
    @{
      name = "delegated v2-shape report missing same_pion_instance_after_recheck and degraded_snapshot_count fails closed"
      report = @{
        ok = $true
        package = @{ commit = $feedCommit; version = "2.0.0-pion.1121" }
        phase_a = @{ ok = $true; circuit_breaker_tripped = $false; station_json_ready = $true; live_after_recheck = $true }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = 0 }
        process_proof = @{ snapshots_taken = 4; pion_child_pids_seen = @(4001); node_child_count = 0; packaged_node_count = 0 }
      }
      extraCheck = { param($res) $res.r.pion_station.same_pion_instance_after_recheck -eq $false -and $res.r.pion_station.degraded_snapshot_count -eq -1 }
    },
    @{
      name = "delegated report fails closed when phase_a degraded_snapshot_count=1 even if top-level process_proof degraded_snapshot_count=0"
      report = @{
        ok = $true
        package = @{ commit = $feedCommit; version = "2.0.0-pion.1121" }
        phase_a = @{ ok = $true; circuit_breaker_tripped = $false; station_json_ready = $true; live_after_recheck = $true; same_pion_instance_after_recheck = $true; process_proof = @{ degraded_snapshot_count = 1 } }
        scoreboard_summary = @{ station_engine = "pion"; station_engine_verified = $true; declared_supported_count = 22; passed = 22; failed = 0 }
        process_proof = @{ snapshots_taken = 4; degraded_snapshot_count = 0; pion_child_pids_seen = @(4001); node_child_count = 0; packaged_node_count = 0 }
      }
      extraCheck = { param($res) $res.r.pion_station.phase_a_ok -eq $false -and $res.r.pion_station.degraded_snapshot_count -eq 1 }
    }
  )
  foreach ($dc in $badDelegatedCases) {
    $caseRep = $dc.report
    $gCase = Try-Batch {
      $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
      $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
      $W.node_exe = "C:\tools\node.exe"
      $W.pion_smoke_script = $fakeSmoke
      $W.pion_smoke_run = {
        param($file, $argv, $envMap)
        $outIdx = [array]::IndexOf($argv, "--out-dir")
        $outDir = $argv[$outIdx + 1]
        Put (Join-Path $outDir "installed-pion-smoke-report.json") ($caseRep | ConvertTo-Json -Depth 6)
        @{ code = 0; out = "INSTALLED_PION_SMOKE: ok=true"; err = "" }
      }
    }
    Hold $dc.name ($gCase.threw -ceq "" -and $gCase.of.P1 -ceq "fail" -and $gCase.came -ceq "fail" -and $gCase.r.pion_station.ok -eq $false -and (& $dc.extraCheck $gCase)) @($gCase.of, $gCase.r.pion_station)
  }

  # 3. Legacy fixed -MainZip (1103-style: launcher + node, NO comma-station-pion.exe)
  #    - without -RequirePionSmoke -> P1 is cleanly skipped (not fail), preserving candidate_drill.py compatibility
  #    - with -RequirePionSmoke -> P1 fails closed
  #    - via dynamic staging_feed -> P1 fails closed even without -RequirePionSmoke
  $legacyZip = Join-Path $Top "legacy-1103.zip"
  Pack $legacyZip @{
    "Comma/Comma.exe" = "app"
    "Comma/resources/build.json" = "{`"versionCode`":1103,`"channel`":`"staging`",`"identity`":`"own`",`"buildSha`":`"$Main40`"}"
    "Comma/resources/native/station/mesh/target/release/comma-station.exe" = "launcher"
    "Comma/resources/native/station/node/node.exe" = "node"
    "Comma/resources/native/station/station/main.js" = "node-main"
  }
  $legacySha = (Get-FileHash -LiteralPath $legacyZip -Algorithm SHA256).Hash.ToLowerInvariant()
  $gLegacySkip = Try-Batch {
    $script:MainZip = $legacyZip; $script:MainZipSha256 = $legacySha; $script:MainSha = $Main40
    $script:RequirePionSmoke = $false
  }
  $p1SkipStep = @($gLegacySkip.r.steps | Where-Object { $_.id -ceq "P1" })[0]
  Hold "legacy 1103 local ZIP without -RequirePionSmoke records P1 skipped cleanly" ($gLegacySkip.threw -ceq "" -and $gLegacySkip.came -ceq "partial" -and $gLegacySkip.of.P1 -ceq "skipped" -and $p1SkipStep.skipped_reason -ceq "legacy_zip_without_pion" -and $null -eq $gLegacySkip.r.pion_station -and ($gLegacySkip.r.skipped -ccontains "P1") -and ($gLegacySkip.r.fail -cnotcontains "P1")) @($gLegacySkip.came, $gLegacySkip.of, $p1SkipStep)

  $gLegacyReq = Try-Batch {
    $script:MainZip = $legacyZip; $script:MainZipSha256 = $legacySha; $script:MainSha = $Main40
    $script:RequirePionSmoke = $true
  }
  Hold "legacy 1103 local ZIP with -RequirePionSmoke fails P1 closed" ($gLegacyReq.threw -ceq "" -and $gLegacyReq.of.P1 -ceq "fail" -and $gLegacyReq.came -ceq "fail" -and $gLegacyReq.r.pion_station.ok -eq $false) @($gLegacyReq.came, $gLegacyReq.of, $gLegacyReq.r.pion_station)

  $gFeedNoPion = Try-Batch {
    $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
    $script:MainZip = ""; $script:MainZipSha256 = ""; $script:MainSha = ""
    $script:NoAutoDownload = $false
    $script:StagingFeedUrl = "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/releases.staging.json"
    $W.fetch_feed = { param($u) [pscustomobject]@{ Assets = @([pscustomobject]@{ PackageId = "surf.comma.desktop.staging"; Version = "2.0.0-pion.1103"; Type = "Full"; FileName = "legacy-1103.zip"; SHA256 = $legacySha.ToUpperInvariant(); Size = (Get-Item -LiteralPath $legacyZip).Length }) } }
    $W.download_feed = { param($u, $d) $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $d); Copy-Item -LiteralPath $legacyZip -Destination $d -Force }
  }
  Hold "dynamic staging feed package missing comma-station-pion.exe fails P1 closed" ($gFeedNoPion.threw -ceq "" -and $gFeedNoPion.of.P1 -ceq "fail" -and $gFeedNoPion.came -ceq "fail") @($gFeedNoPion.came, $gFeedNoPion.of)

  # 4. Analyze-PionProcessTree pure checks + cross-frame exited-parent attribution
  $uRoot = "C:\Temp\unpacked"
  $lPath = "$uRoot\lib\app\resources\native\station\mesh\target\release\comma-station.exe"
  $piPath = "$uRoot\lib\app\resources\native\station\station\comma-station-pion.exe"
  $pnPath = "$uRoot\lib\app\resources\native\station\node\node.exe"
  $pmPath = "$uRoot\lib\app\resources\native\station\station\main.js"
  $cleanSnap = @(
    [pscustomobject]@{ Id = 500; ParentId = 100; Name = "comma-station.exe"; Path = $lPath; Line = "$lPath run --port 0"; ParentPidKnown = $true },
    [pscustomobject]@{ Id = 501; ParentId = 500; Name = "comma-station-pion.exe"; Path = $piPath; Line = "$piPath run --launcher-pipe p"; ParentPidKnown = $true }
  )
  $okTree = Analyze-PionProcessTree @([pscustomobject]@{ procs = $cleanSnap }) $lPath $piPath $pnPath $pmPath $uRoot @(500)
  Hold "Analyze-PionProcessTree passes on pure Pion run tree" ($okTree.snapshots_taken -eq 1 -and $okTree.degraded_snapshot_count -eq 0 -and $okTree.node_child_count -eq 0 -and $okTree.packaged_node_exec_count -eq 0 -and $okTree.pion_child_pids_seen.Count -eq 1) $okTree

  $verOnlySnap = @(
    [pscustomobject]@{ Id = 500; ParentId = 100; Name = "comma-station.exe"; Path = $lPath; Line = "$lPath run --port 0"; ParentPidKnown = $true },
    [pscustomobject]@{ Id = 501; ParentId = 500; Name = "comma-station-pion.exe"; Path = $piPath; Line = "$piPath --version"; ParentPidKnown = $true }
  )
  $verOnlyTree = Analyze-PionProcessTree @([pscustomobject]@{ procs = $verOnlySnap }) $lPath $piPath $pnPath $pmPath $uRoot @(500)
  Hold "Analyze-PionProcessTree excludes Pion --version probe from run instances" ($verOnlyTree.pion_child_pids_seen.Count -eq 0 -and $verOnlyTree.degraded_snapshot_count -eq 0) $verOnlyTree

  $degradedSnap = @(
    [pscustomobject]@{ Id = 500; ParentId = 0; Name = "comma-station.exe"; Path = $lPath; Line = ""; ParentPidKnown = $false },
    [pscustomobject]@{ Id = 509; ParentId = 0; Name = "node.exe"; Path = "C:\Program Files\nodejs\node.exe"; Line = ""; ParentPidKnown = $false }
  )
  $degradedTree = Analyze-PionProcessTree @([pscustomobject]@{ procs = $degradedSnap }) $lPath $piPath $pnPath $pmPath $uRoot @(500)
  Hold "Analyze-PionProcessTree marks CIM-degraded frames without parent PIDs" ($degradedTree.degraded_snapshot_count -eq 1) $degradedTree
  $badSnap = @(
    [pscustomobject]@{ Id = 500; ParentId = 100; Name = "comma-station.exe"; Path = $lPath; Line = "" },
    [pscustomobject]@{ Id = 502; ParentId = 500; Name = "cmd.exe"; Path = "C:\Windows\System32\cmd.exe"; Line = "" },
    [pscustomobject]@{ Id = 503; ParentId = 502; Name = "node.exe"; Path = $pnPath; Line = "$pnPath $pmPath" }
  )
  $badTree = Analyze-PionProcessTree @([pscustomobject]@{ procs = $badSnap }) $lPath $piPath $pnPath $pmPath $uRoot @(500)
  Hold "Analyze-PionProcessTree catches transitive node.exe fallback" ($badTree.snapshots_taken -eq 1 -and $badTree.node_child_count -eq 1 -and $badTree.packaged_node_exec_count -eq 1) $badTree

  # Cross-frame regression: launcher 500 -> cmd 502 in frame 1; both 500 & 502 exit before frame 2,
  # leaving surviving system node.exe 503 (parent=502) and direct node.exe 504 (parent=500).
  $crossFrame1 = @(
    [pscustomobject]@{ Id = 500; ParentId = 100; Name = "comma-station.exe"; Path = $lPath; Line = "" },
    [pscustomobject]@{ Id = 502; ParentId = 500; Name = "cmd.exe"; Path = "C:\Windows\System32\cmd.exe"; Line = "" }
  )
  $crossFrame2 = @(
    [pscustomobject]@{ Id = 503; ParentId = 502; Name = "node.exe"; Path = "C:\Program Files\nodejs\node.exe"; Line = "node.exe rogue.js" },
    [pscustomobject]@{ Id = 504; ParentId = 500; Name = "node.exe"; Path = "C:\Program Files\nodejs\node.exe"; Line = "node.exe direct.js" }
  )
  $crossTree = Analyze-PionProcessTree @(
    [pscustomobject]@{ procs = $crossFrame1 },
    [pscustomobject]@{ procs = $crossFrame2 }
  ) $lPath $piPath $pnPath $pmPath $uRoot @(500)
  Hold "Analyze-PionProcessTree tracks exited parents across frames" ($crossTree.snapshots_taken -eq 2 -and $crossTree.node_child_count -eq 2 -and @($crossTree.node_children_seen | Where-Object { $_.relation -ceq "launcher_descendant_parent_exited" }).Count -eq 2) $crossTree

  # 5. Test-StationJsonLive schema & freshness checks
  $sjDir = Join-Path $Top "sj-check"
  $sjFile = Join-Path $sjDir "station.json"
  Put $sjFile '{"pid":777,"startedAt":1798500005000,"version":"0.1.0","handoff":1,"drain":1,"channel":1}'
  $sjOk = Test-StationJsonLive $sjFile 777 1798500000000 1798500010000
  Hold "Test-StationJsonLive accepts matching live pid/startedAt/version" ($sjOk.ok -eq $true -and $sjOk.pid -eq 777 -and $sjOk.version -ceq "0.1.0") $sjOk
  Hold "Test-StationJsonLive rejects mismatched pid" ((Test-StationJsonLive $sjFile 888 1798500000000 1798500010000).ok -eq $false) $sjFile
  Put $sjFile '{"pid":777,"startedAt":1798490000000,"version":"0.1.0"}'
  Hold "Test-StationJsonLive rejects stale startedAt" ((Test-StationJsonLive $sjFile 777 1798500000000 1798500010000).ok -eq $false) $sjFile
  Put $sjFile '{"pid":true,"startedAt":1798500005000,"version":"0.1.0"}'
  Hold "Test-StationJsonLive rejects boolean pid" ((Test-StationJsonLive $sjFile 1 1798500000000 1798500010000).ok -eq $false) $sjFile
  Put $sjFile '{"pid":777,"startedAt":1798500005000,"version":""}'
  Hold "Test-StationJsonLive rejects empty version" ((Test-StationJsonLive $sjFile 777 1798500000000 1798500010000).ok -eq $false) $sjFile

  # 6. Standalone Test-PionStation live-instance + same Pion run 250ms recheck + CIM degradation (with local stand-ins)
  $savedStartProg = ${function:Start-Program}
  $savedAllProcs = ${function:All-Procs}
  try {
    $mkFakeProc = {
      param([int]$ProcId, [bool]$ExitImmediately)
      $obj = [pscustomobject]@{
        Id = $ProcId
        HasExited = $ExitImmediately
        StandardOutput = [pscustomobject]@{}
        StandardError = [pscustomobject]@{}
      }
      $obj | Add-Member -MemberType ScriptMethod -Name Kill -Value { param($Tree) $this.HasExited = $true }
      $obj | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($Ms) $true }
      $obj.StandardOutput | Add-Member -MemberType ScriptMethod -Name ReadToEndAsync -Value { [System.Threading.Tasks.Task]::FromResult("") }
      $obj.StandardError | Add-Member -MemberType ScriptMethod -Name ReadToEndAsync -Value { [System.Threading.Tasks.Task]::FromResult("") }
      $obj
    }
    $script:FakeStandaloneMode = "good"
    $script:FakeStandalonePoll = 0
    $script:FakeStandaloneLauncher = $null
    $script:FakeStandalonePion = $null
    $script:FakeStandalonePionPath = ""
    function All-Procs() {
      $script:FakeStandalonePoll++
      if ($script:FakeStandaloneMode -ceq "pion_exits_before_recheck" -and $script:FakeStandalonePoll -eq 2 -and $null -ne $script:FakeStandalonePion) {
        # Frame 1 had launcher=1, Pion=1; Frame 2 has launcher=1, Pion=0 (same station.json remains!)
        $script:FakeStandalonePion.HasExited = $true
      } elseif ($script:FakeStandaloneMode -ceq "pion_restarted_recheck" -and $script:FakeStandalonePoll -eq 2 -and $null -ne $script:FakeStandalonePion -and $null -ne $script:FakeStandaloneLauncher) {
        $script:FakeStandalonePion.HasExited = $true
        $script:FakeStandalonePion = New-Proc $script:FakeStandalonePionPath $false "`"$($script:FakeStandalonePionPath)`" run --launcher-pipe p" $script:FakeStandaloneLauncher.Id "2026-12-29T00:00:02.000Z" $true
      } elseif ($script:FakeStandaloneMode -ceq "missing_creation_ready" -and $script:FakeStandalonePoll -eq 2 -and $null -ne $script:FakeStandalonePion) {
        $script:FakeStandalonePion.CreationDate = "2026-12-29T00:00:01.000Z"
      } elseif ($script:FakeStandaloneMode -ceq "missing_creation_recheck" -and $script:FakeStandalonePoll -eq 2 -and $null -ne $script:FakeStandalonePion) {
        $script:FakeStandalonePion.CreationDate = ""
      } elseif ($script:FakeStandaloneMode -ceq "cim_degraded" -and $null -ne $script:FakeStandaloneLauncher) {
        return @(
          [pscustomobject]@{ Id = $script:FakeStandaloneLauncher.Id; ParentId = 0; Name = "comma-station.exe"; Path = $script:FakeStandaloneLauncher.Path; Line = ""; CreationDate = ""; ParentPidKnown = $false },
          [pscustomobject]@{ Id = 9901; ParentId = 0; Name = "node.exe"; Path = "C:\Program Files\nodejs\node.exe"; Line = ""; CreationDate = ""; ParentPidKnown = $false }
        )
      }
      @($W.procs | Where-Object { -not $_.HasExited })
    }
    function Start-Program($Info) {
      $script:FakeStandalonePoll = 0
      $dataIdx = $Info.ArgumentList.IndexOf("--data")
      $dataDir = if ($dataIdx -ge 0) { $Info.ArgumentList[$dataIdx + 1] } else { "" }
      $lProc = New-Proc $Info.FileName $false "`"$($Info.FileName)`" run --port 0" 100 "2026-12-29T00:00:00.000Z" $true
      $script:FakeStandaloneLauncher = $lProc
      $pionPath = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $Info.FileName)))) "station\comma-station-pion.exe"
      $script:FakeStandalonePionPath = $pionPath
      if ($script:FakeStandaloneMode -ceq "version_only") {
        $script:FakeStandalonePion = New-Proc $pionPath $false "`"$pionPath`" --version" $lProc.Id "2026-12-29T00:00:01.000Z" $true
      } elseif ($script:FakeStandaloneMode -in @("missing_creation_ready", "missing_creation_both")) {
        $script:FakeStandalonePion = New-Proc $pionPath $false "`"$pionPath`" run --launcher-pipe p" $lProc.Id "" $true
      } else {
        $script:FakeStandalonePion = New-Proc $pionPath $false "`"$pionPath`" run --launcher-pipe p" $lProc.Id "2026-12-29T00:00:01.000Z" $true
      }
      $ts = [long]([DateTimeOffset]$W.clock).ToUnixTimeMilliseconds()
      if ($script:FakeStandaloneMode -in @("good", "pion_exits_before_recheck", "pion_restarted_recheck", "version_only", "cim_degraded", "missing_creation_ready", "missing_creation_recheck", "missing_creation_both")) {
        Put (Join-Path $dataDir "run\station.json") "{`"pid`":$($lProc.Id),`"startedAt`":$ts,`"version`":`"0.1.0`"}"
        return (& $mkFakeProc $lProc.Id $false)
      } elseif ($script:FakeStandaloneMode -ceq "stale_pid") {
        Put (Join-Path $dataDir "run\station.json") "{`"pid`":999999,`"startedAt`":$ts,`"version`":`"0.1.0`"}"
        $lProc.HasExited = $true
        return (& $mkFakeProc $lProc.Id $true)
      }
      $lProc.HasExited = $true
      return (& $mkFakeProc $lProc.Id $true)
    }

    $gStandaloneOk = Try-Batch {
      $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
      $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
      $W.node_exe = ""; $W.pion_smoke_script = ""
    }
    Hold "standalone Test-PionStation passes with same live Pion run instance across ready and recheck" ($gStandaloneOk.threw -ceq "" -and $gStandaloneOk.of.P1 -ceq "pass" -and $gStandaloneOk.r.pion_station.mode -ceq "standalone_launcher_strict" -and $gStandaloneOk.r.pion_station.station_json_pid_match -eq $true -and $gStandaloneOk.r.pion_station.live_after_recheck -eq $true -and $gStandaloneOk.r.pion_station.same_pion_instance_after_recheck -eq $true -and $gStandaloneOk.r.pion_station.ready_pion_pid -gt 0 -and $gStandaloneOk.r.pion_station.recheck_pion_pid -eq $gStandaloneOk.r.pion_station.ready_pion_pid -and $gStandaloneOk.r.pion_station.degraded_snapshot_count -eq 0 -and $gStandaloneOk.r.pion_station.failed -eq 0 -and $gStandaloneOk.r.pion_station.circuit_breaker_tripped -eq $false -and $gStandaloneOk.r.pion_station.commit -ceq $feedCommit) @($gStandaloneOk.of, $gStandaloneOk.r.pion_station)

    $script:FakeStandaloneMode = "pion_exits_before_recheck"
    $gPionGone = Try-Batch {
      $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
      $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
      $W.node_exe = ""; $W.pion_smoke_script = ""
    }
    Hold "standalone Test-PionStation rejects frame-2 launcher=1/Pion=0 even when station.json stays" ($gPionGone.threw -ceq "" -and $gPionGone.of.P1 -ceq "fail" -and $gPionGone.came -ceq "fail" -and $gPionGone.r.pion_station.live_after_recheck -eq $false -and $gPionGone.r.pion_station.same_pion_instance_after_recheck -eq $false -and $gPionGone.r.pion_station.recheck_pion_pid -eq 0) @($gPionGone.of, $gPionGone.r.pion_station)

    $script:FakeStandaloneMode = "pion_restarted_recheck"
    $gPionRestarted = Try-Batch {
      $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
      $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
      $W.node_exe = ""; $W.pion_smoke_script = ""
    }
    Hold "standalone Test-PionStation rejects restarted Pion PID between ready and recheck" ($gPionRestarted.threw -ceq "" -and $gPionRestarted.of.P1 -ceq "fail" -and $gPionRestarted.came -ceq "fail" -and $gPionRestarted.r.pion_station.same_pion_instance_after_recheck -eq $false -and $gPionRestarted.r.pion_station.live_after_recheck -eq $false) @($gPionRestarted.of, $gPionRestarted.r.pion_station)

    $script:FakeStandaloneMode = "version_only"
    $gVerOnly = Try-Batch {
      $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
      $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
      $W.node_exe = ""; $W.pion_smoke_script = ""
    }
    Hold "standalone Test-PionStation rejects Pion --version-only probe without run child" ($gVerOnly.threw -ceq "" -and $gVerOnly.of.P1 -ceq "fail" -and $gVerOnly.came -ceq "fail" -and $gVerOnly.r.pion_station.pion_child_count -eq 0 -and $gVerOnly.r.pion_station.same_pion_instance_after_recheck -eq $false) @($gVerOnly.of, $gVerOnly.r.pion_station)

    $script:FakeStandaloneMode = "cim_degraded"
    $gCimDeg = Try-Batch {
      $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
      $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
      $W.node_exe = ""; $W.pion_smoke_script = ""
    }
    Hold "standalone Test-PionStation fails closed on CIM-degraded snapshots (ParentPidKnown=false)" ($gCimDeg.threw -ceq "" -and $gCimDeg.of.P1 -ceq "fail" -and $gCimDeg.came -ceq "fail" -and $gCimDeg.r.pion_station.degraded_snapshot_count -gt 0 -and $gCimDeg.r.pion_station.ok -eq $false) @($gCimDeg.of, $gCimDeg.r.pion_station)

    foreach ($mcMode in @("missing_creation_ready", "missing_creation_recheck", "missing_creation_both")) {
      $script:FakeStandaloneMode = $mcMode
      $gMissCreated = Try-Batch {
        $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
        $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
        $W.node_exe = ""; $W.pion_smoke_script = ""
      }
      Hold "standalone Test-PionStation rejects $mcMode (empty CreationDate cannot pass same-instance check)" ($gMissCreated.threw -ceq "" -and $gMissCreated.of.P1 -ceq "fail" -and $gMissCreated.came -ceq "fail" -and $gMissCreated.r.pion_station.same_pion_instance_after_recheck -eq $false -and $gMissCreated.r.pion_station.live_after_recheck -eq $false) @($gMissCreated.of, $gMissCreated.r.pion_station)
    }

    $script:FakeStandaloneMode = "stale_pid"
    $gStandaloneStale = Try-Batch {
      $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
      $script:MainZip = $feedPkg; $script:MainZipSha256 = $feedSha; $script:MainSha = $feedCommit
      $W.node_exe = ""; $W.pion_smoke_script = ""
    }
    Hold "standalone Test-PionStation rejects stale station.json PID / early exit" ($gStandaloneStale.threw -ceq "" -and $gStandaloneStale.of.P1 -ceq "fail" -and $gStandaloneStale.came -ceq "fail" -and $gStandaloneStale.r.pion_station.station_json_pid_match -eq $false -and $gStandaloneStale.r.pion_station.live_after_recheck -eq $false -and $gStandaloneStale.r.pion_station.failed -eq 1) @($gStandaloneStale.of, $gStandaloneStale.r.pion_station)
  } finally {
    ${function:Start-Program} = $savedStartProg
    ${function:All-Procs} = $savedAllProcs
  }

  # 7. Dynamic feed SHA-256 tamper is rejected fail-closed
  $gTamper = Try-Batch {
    $script:CandidatePackage = ""; $script:CandidateSha256 = ""; $script:CandidateVersion = ""; $script:CandidateSha = ""
    $script:MainZip = ""; $script:MainZipSha256 = ""; $script:MainSha = ""
    $script:NoAutoDownload = $false
    $script:StagingFeedUrl = "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/releases.staging.json"
    $W.fetch_feed = { param($u) [pscustomobject]@{ Assets = @([pscustomobject]@{ PackageId = "surf.comma.desktop.staging"; Version = "2.0.0-pion.1121"; Type = "Full"; FileName = "pkg.nupkg"; SHA256 = ("f" * 64); Size = 10 }) } }
    $W.download_feed = { param($u, $d) Put $d "tampered" }
  }
  Hold "tampered staging feed download fails M0" ($gTamper.of.M0 -ceq "fail" -and $gTamper.came -ceq "fail") @($gTamper.of, $gTamper.came)
  }

  # ---- the install made from a package ----
  if (My-Turn) {
  $null = Try-Batch { }
  $root = Join-Path $Top "install"
  New-Install $CandidatePackage $root
  $have = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object { [System.IO.Path]::GetRelativePath($root, $_.FullName).Replace("\", "/") } | Sort-Object) -join ","
  Hold "Update.exe, the mark, the program and its files" ($have -ceq ".portable,current/comma.exe,current/resources/a b.txt,current/resources/build.json,current/sq.version,Update.exe") $have
  Hold "under a version the apply replaces" ([System.IO.File]::ReadAllText((Join-Path $root "current\sq.version")) -clike "*<version>0.0.1</version>*") $root
  # StreamWriter here uses UTF-8 without a preamble, so include the BOM explicitly in the fixture.
  $declared = Join-Path $Top "declared.nupkg"
  $xml = [string][char]0xFEFF + '<?xml version="1.0" encoding="utf-8"?><package xmlns="http://schemas.microsoft.com/packaging/2010/07/nuspec.xsd"><metadata><id>surf.comma.desktop</id><version>2.0.0-pion.7</version></metadata></package>'
  Pack $declared @{ "surf.comma.desktop.nuspec" = $xml; "lib/app/Squirrel.exe" = "u"; "lib/app/comma.exe" = "p" }
  $InstallRoot = Join-Path $Top "declared"
  New-Install $declared $InstallRoot
  $bytes = Read-SharedBytes (Join-Path $InstallRoot "current\sq.version")
  Hold "the seeded sq.version has no UTF-8 BOM" ([BitConverter]::ToString($bytes, 0, 3) -cne "EF-BB-BF") $bytes.Length
  $installed = Read-Installed
  Hold "hand-verify reads the seeded package id and replaceable version" ($installed -and $installed.id -ceq "surf.comma.desktop" -and $installed.version -ceq "0.0.1") $installed
  $out = Join-Path $Top "out.nupkg"; Pack $out @{ "x.nuspec" = "<package><metadata><version>1</version></metadata></package>"; "lib/app/Squirrel.exe" = "u"; "lib/app/../../../out.txt" = "x" }
  $said = ""; try { New-Install $out (Join-Path $Top "i2") } catch { $said = $_.Exception.Message }
  Hold "a package that names a file outside its folder is refused" ($said -clike "*outside its folder*" -and -not (Test-Path -LiteralPath (Join-Path $Top "out.txt"))) $said
  }
  # ---- the script's own hold on time, with real programs and the real clock ----
  if (My-Turn) {
  $null = Try-Batch { }
  $null = New-Item -ItemType Directory -Force -Path $script:Work
  $self = (Get-Process -Id $PID).Path; $script:Started.Clear()
  $r = & $Own.run "kept" $self @("-NoProfile", "-Command", "'said'; exit 3") 60 @{}
  Hold "a program's end and its words" ($r.code -eq 3 -and $r.out.Trim() -ceq "said" -and [System.IO.File]::ReadAllText((Join-Path $script:Work "receipt\kept.log")) -clike "exit 3*said*") $r
  $t = [System.Diagnostics.Stopwatch]::StartNew()
  $kid = Join-Path $script:Work "kid"
  $r = & $Own.run "cut" $self @("-NoProfile", "-Command", "& '$self' -NoProfile -Command `"[System.IO.File]::WriteAllText('$kid', [string]```$PID); Start-Sleep 60`"") 20 @{}
  Hold "one that does not end is ended in its time" ($null -eq $r.code -and $t.Elapsed.TotalSeconds -lt 40 -and $script:Started[1].WaitForExit(5000)) $t.Elapsed.TotalSeconds
  $child = [int][System.IO.File]::ReadAllText($kid)
  for ($i = 0; $i -lt 50 -and (Get-Process -Id $child -ErrorAction SilentlyContinue); $i++) { [System.Threading.Thread]::Sleep(100) }
  Hold "and what it had started" (-not (Get-Process -Id $child -ErrorAction SilentlyContinue)) $child
  if (-not $IsWindows) {
    # (a stand-in for Python that says nothing and does not end)
    $script:Python = Join-Path $script:Work "python"; Put $Python "#!/usr/bin/env sh`nsleep 60`n"; [System.IO.File]::SetUnixFileMode($Python, 448); $n = $script:Started.Count
    Hold "a stub that says no port is ended, and there is none" ((& $Own.stub @{} 1500) -eq 0 -and $script:Started.Count -eq $n + 1 -and $script:Started[$n].WaitForExit(5000)) $script:Started.Count
  }
  # (its own command, given to a real PowerShell: nothing runs there, so nothing ended with a code)
  $script:InstallRoot = Join-Path $script:Work "it's"; $script:ExeName = "comma.exe"; $script:PionData = $script:Work; $script:Deadline = (Now).AddSeconds(300)
  ${function:Run-Program} = $Own.run
  $said = Quit-Last
  Hold "the last quit is hand-verify's own, asked in a process of its own" ($said -ceq "" -and [System.IO.File]::ReadAllText((Join-Path $script:Work "receipt\quit.log")) -clike "exit 0*quit after start 2*") $said
  }
  # (each case a script of its own, and a program it started that started another)
  $self = (Get-Process -Id $PID).Path
  $q = { "'" + $args[0].Replace("'", "''") + "'" }
  $gone = { for ($i = 0; $i -lt 100 -and (Get-Process -Id $args[0] -ErrorAction SilentlyContinue); $i++) { [System.Threading.Thread]::Sleep(100) }; -not (Get-Process -Id $args[0] -ErrorAction SilentlyContinue) }
  # (what is started writes its own process' number once it runs)
  $sleeper = { param($To) "[System.IO.File]::WriteAllText($(& $q "$To.part"), `"`$PID`"); [System.IO.File]::Move($(& $q "$To.part"), $(& $q $To)); Start-Sleep 60" }
  $parent = { param($To) "& $(& $q $self) -NoProfile -Command $(& $q (& $sleeper $To))" }
  foreach ($c in @(
    @{ name = "over"; seconds = 1; then = 'Stop-Limit; Start-Sleep 4; $p.Kill($true); exit 0' },
    # (as its program ends the script goes on to the next one: that is not begun any more)
    @{ name = "waits"; seconds = 1; then = '$p.WaitForExit(); $null = Start-Program (Start-Info $self @("-NoProfile", "-Command", $late) @{}); Start-Sleep 60; exit 0' },
    # (a start that hangs, and no time left at all: the words are there before anything is ended)
    @{ name = "hangs"; seconds = -5; hold = $true; then = 'while (-not (Test-Path -LiteralPath "$Work\receipt\summary.txt")) { [System.Threading.Thread]::Sleep(20) }; "RUNS $(-not $p.HasExited)"; Start-Sleep 60; exit 0' }
  )) {
    if (-not (My-Turn)) { continue }
    $work = Join-Path $Top "limit-$($c.name)"; $null = New-Item -ItemType Directory -Force -Path (Join-Path $work "receipt")
    $kid = Join-Path $work "kid"; $late = Join-Path $work "late"
    $do = ". $(& $q (Join-Path $PSScriptRoot 'lsun-batch-verify.ps1')); `$script:Work = $(& $q $work); `$self = $(& $q $self); `$late = $(& $q (& $sleeper $late)); " +
      "`$p = Start-Program (Start-Info `$self @('-NoProfile', '-Command', $(& $q (& $parent $kid))) @{}); while (-not (Test-Path -LiteralPath $(& $q $kid))) { Start-Sleep -Milliseconds 50 }; " +
      "$(if ($c.ContainsKey('hold')) { '[System.Threading.Monitor]::Enter([LsunLimit]::Gate); ' })Start-Limit $($c.seconds); $($c.then)"
    $t = [System.Diagnostics.Stopwatch]::StartNew()
    $said = & $self -NoProfile -Command $do
    $code = $LASTEXITCODE
    $note = Join-Path $work "receipt\summary.txt"
    $child = [int][System.IO.File]::ReadAllText($kid)
    if ($c.name -ceq "over") { Hold "a run that is over is not cut" ($code -eq 0 -and -not (Test-Path -LiteralPath $note)) @($code, "$said"); continue }
    Hold "$($c.name): at the limit the script ends, whatever it waits for, and says so once" ($code -eq 3 -and $t.Elapsed.TotalSeconds -lt 50 -and @([System.IO.File]::ReadAllLines($note)).Count -eq 1) @($code, $t.Elapsed.TotalSeconds, "$said")
    Hold "$($c.name): what its programs started is ended too" (& $gone $child) $child
    if ($c.ContainsKey("hold")) { Hold "it is said before anything is ended" ("$said" -clike "*RUNS True*") "$said" }
    else { [System.Threading.Thread]::Sleep(4000); Hold "nothing is begun once it cuts" (-not (Test-Path -LiteralPath $late)) $work }
  }
} finally {
  foreach ($n in $envWas.Keys) { [Environment]::SetEnvironmentVariable($n, $envWas[$n]) }
  if (Test-Path -LiteralPath $Top) { Remove-Item -Recurse -Force -LiteralPath $Top }
}
Write-Output "share-ok $($script:Mine) of $($script:Turn)"
