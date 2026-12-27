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
function Restart-Types() { }
function Write-Host([string]$Text) { $W.said += $Text }
function Start-Limit([int]$Seconds) { $W.limit = $Seconds; $W.limited = $true }
function Stop-Limit() { $W.limited = $false }
# (Windows names no path of some programs: "")
function New-Proc([string]$Path, [bool]$Stuck = $false, [string]$Line = "") {
  $W.pid++
  $p = [pscustomobject]@{ Id = $W.pid; Path = $Path; Line = $Line; HasExited = $false; stuck = $Stuck }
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
    smoke = (Say-Smoke @("sign_in", "synch_life_real")); smoke_code = 0; native = { param($Dir) Say-Native (Read-Right $Dir) }; native_code = 0; hand = $HandGood; hand_code = 0; hand_also = { } }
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
    @{ name = "too long"; change = { $script:LimitMinutes = 16 }; says = "-LimitMinutes is 3 to 15" }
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
