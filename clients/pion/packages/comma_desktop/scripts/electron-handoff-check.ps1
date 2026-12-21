# The inheriting build's handoff from the Electron app (src/electron_handoff.pion) on real Windows: real DPAPI, NTFS
# renames and file locks, in throwaway user folders, with made-up accounts only (lin@example.com, tokens marked
# LEAKCANARY). Each case makes an Electron app's data as it keeps it (`Local State` with its DPAPI-sealed key,
# `secure-session.bin` sealed v10 AES-256-GCM, station, Drive and connectors folders), runs
# `comma-staging.exe --electron-handoff` (the main instance's handoff without the window) and checks what it did:
#   import      accounts imported whole and read back after a restart, the sealed file left as it was, the group
#               committed, the listed connection files moved to the quarantine and nothing else, no marked secret printed
#   locked      a file held open in one of the folders: the plan waits as it is ("rename"), nothing runs; done once closed
#   drivelive   a Drive node still holding its lifecycle.lock (as synch's daemon holds it): nothing moved, deferred;
#               moved once it lets go
#   stationlive the station's launcher still holding run/station.lock: the same
#   cut         a power cut after each change on disk: every file on both sides as it was, the next launch carries on
#   reopen      a writer that opens a file once the locks are let go, just before the renames: the plan waits
#   recreated   a writer that makes its folder again after the renames: halted, never committed
#   conflict    this app's own data beside the Electron app's: both kept, nothing runs
#   double      two at once: one is the main instance, the other ends (3); nothing done twice
#   second      a second while the first holds the main instance's role and has done nothing yet: it ends (3) and
#               writes nothing
#   resume      a plan written down, its first rename done, the launch ended: carried on
#   vault       a vault already here: never overwritten ("kept")
#
param([Parameter(Mandatory = $true)][string]$Exe)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
# (DPAPI: System.Security.Cryptography.ProtectedData, shipped with PowerShell 7; Windows PowerShell's System.Security)
foreach ($asm in @("System.Security.Cryptography.ProtectedData", "System.Security")) { try { Add-Type -AssemblyName $asm -ErrorAction Stop } catch { } }

$Marker = "LEAKCANARY"
$AppId = "surf.comma.desktop.staging"
$Envelope = '{"version":3,"vaultRevision":7,"active":{"audience":"https://salix-staging.comma.surf","email":"lin@example.com","expiresAtEpochSeconds":1800000000,"sessionId":"ses_' + $Marker + '","token":"tok-' + $Marker + '","userId":"usr_b"},"kept":[{"audience":"https://salix-staging.comma.surf","email":"mo@example.com","expiresAtEpochSeconds":1800000100,"sessionId":"ses_a","token":"tok-a-' + $Marker + '","userId":"usr_a"}],"pendingRevocations":[{"audience":"https://salix-staging.comma.surf","token":"old-' + $Marker + '"}]}'
$Failed = 0
$ExeHash = (Get-FileHash -LiteralPath $Exe -Algorithm SHA256).Hash

# The program this checks is an inheriting build: the one given with its own settings (RCDATA "INVAR_ENV", "MBUI_ENV"
# in a program packed before the rename, read by src/release.pion packed_identity) copied once, here only, with
# INVAR_APP_ID the Electron app's. It never leaves this
# script's temporary folder (removed at the end), and the program given is checked unchanged at the end, so what is
# packed or uploaded after this step is never it.
function Fail([string]$Case, [string]$Why) { Write-Host "FAIL $Case`: $Why"; $script:Failed++ }
# (each part's time and the program's launches in it, said as it ends: "time <part> <s> s, <n> launches")
$Clock = [System.Diagnostics.Stopwatch]::StartNew(); $LapAt = 0; $LapName = "setup"; $Launches = 0; $LapLaunches = 0
function Lap([string]$Next) {
  $ms = $Clock.ElapsedMilliseconds
  Write-Host ("time {0} {1:F1} s, {2} launches" -f $script:LapName, (($ms - $script:LapAt) / 1000), ($script:Launches - $script:LapLaunches))
  $script:LapAt = $ms; $script:LapName = $Next; $script:LapLaunches = $script:Launches
}

# Read RCDATA "INVAR_ENV" (else its old name "MBUI_ENV", as native/browser_import_native.c comma_packed_identity
# looks), its name and its language ID directly from the PE resource table, and write it back under that name via
# kernel32's UpdateResourceW bound with Reflection.Emit (no Add-Type / Roslyn compile at check startup).
function Read-PackedEnv([string]$File, [ref]$Lang, [ref]$ResName) {
  $fs = [System.IO.File]::OpenRead($File)
  $br = [System.IO.BinaryReader]::new($fs)
  try {
    $fs.Position = 0x3C
    $pe = [int64]$br.ReadUInt32()
    $fs.Position = $pe
    if ($br.ReadUInt32() -ne 0x00004550) { throw "not a PE file" }
    $fs.Position = $pe + 6
    $nSec = $br.ReadUInt16()
    $fs.Position = $pe + 20
    $optSize = $br.ReadUInt16()
    $optStart = $pe + 24
    $fs.Position = $optStart
    $magic = $br.ReadUInt16()
    $ddOff = if ($magic -eq 0x20B) { 112 } elseif ($magic -eq 0x10B) { 96 } else { throw "PE magic $magic" }
    $fs.Position = $optStart + $ddOff + 16
    $rsrcRva = $br.ReadUInt32(); $rsrcSize = $br.ReadUInt32()
    if ($rsrcRva -eq 0 -or $rsrcSize -eq 0) { throw "no resource table" }
    $secs = @()
    $secStart = $optStart + $optSize
    for ($i = 0; $i -lt $nSec; $i++) {
      $fs.Position = $secStart + $i * 40 + 8
      $vsize = $br.ReadUInt32(); $va = $br.ReadUInt32(); $rsize = $br.ReadUInt32(); $raw = $br.ReadUInt32()
      $secs += [pscustomobject]@{ VA = [uint64]$va; Span = [uint64][Math]::Max($vsize, $rsize); Raw = [uint64]$raw }
    }
    $rvaToOff = {
      param([uint32]$rva)
      foreach ($s in $secs) {
        if ([uint64]$rva -ge $s.VA -and [uint64]$rva -lt ($s.VA + $s.Span)) { return [int64]($s.Raw + ([uint64]$rva - $s.VA)) }
      }
      throw "RVA $rva not in any section"
    }
    $rsrcBase = & $rvaToOff $rsrcRva
    $readDir = {
      param([int64]$off)
      $fs.Position = $off + 12
      $nNamed = $br.ReadUInt16(); $nId = $br.ReadUInt16()
      $out = @()
      for ($i = 0; $i -lt ($nNamed + $nId); $i++) {
        $id = $br.ReadUInt32(); $data = $br.ReadUInt32()
        $out += [pscustomobject]@{ Id = $id; Data = $data }
      }
      $out
    }
    $hi = [uint32]2147483648; $mask = [uint32]0x7FFFFFFF
    $rcdata = @(& $readDir $rsrcBase) | Where-Object { ($_.Id -band $hi) -eq 0 -and $_.Id -eq 10 } | Select-Object -First 1
    if (-not $rcdata -or ($rcdata.Data -band $hi) -eq 0) { throw "no RT_RCDATA" }
    $found = @{}
    foreach ($e in @(& $readDir ($rsrcBase + [int64]($rcdata.Data -band $mask)))) {
      if (($e.Id -band $hi) -eq 0) { continue }
      $fs.Position = $rsrcBase + [int64]($e.Id -band $mask)
      $len = $br.ReadUInt16()
      $name = [System.Text.Encoding]::Unicode.GetString($br.ReadBytes($len * 2))
      foreach ($want in @("INVAR_ENV", "MBUI_ENV")) {
        if ([string]::Equals($name, $want, [System.StringComparison]::OrdinalIgnoreCase) -and -not $found.ContainsKey($want)) { $found[$want] = $e }
      }
    }
    $picked = if ($found.ContainsKey("INVAR_ENV")) { "INVAR_ENV" } elseif ($found.ContainsKey("MBUI_ENV")) { "MBUI_ENV" } else { $null }
    if (-not $picked -or ($found[$picked].Data -band $hi) -eq 0) { throw "no INVAR_ENV (nor MBUI_ENV)" }
    $nameEntry = $found[$picked]
    $langEntry = @(& $readDir ($rsrcBase + [int64]($nameEntry.Data -band $mask))) | Where-Object { ($_.Data -band $hi) -eq 0 } | Select-Object -First 1
    if (-not $langEntry) { throw "no $picked language entry" }
    $ResName.Value = $picked
    $Lang.Value = [uint16]($langEntry.Id -band [uint32]0xFFFF)
    $fs.Position = $rsrcBase + [int64]$langEntry.Data
    $dataRva = $br.ReadUInt32(); $dataSize = $br.ReadUInt32()
    $fs.Position = & $rvaToOff $dataRva
    [System.Text.Encoding]::UTF8.GetString($br.ReadBytes([int]$dataSize))
  } finally {
    $br.Dispose(); $fs.Dispose()
  }
}
$ab = [System.Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly([System.Reflection.AssemblyName]::new("PackedEnvWin32"), [System.Reflection.Emit.AssemblyBuilderAccess]::Run)
$tb = $ab.DefineDynamicModule("m").DefineType("PackedEnvWin32", [System.Reflection.TypeAttributes]"Public, Abstract, Sealed")
$dllAttr = [System.Reflection.Emit.CustomAttributeBuilder]::new(
  [System.Runtime.InteropServices.DllImportAttribute].GetConstructor(@([string])),
  [object[]]@("kernel32.dll"),
  [System.Reflection.FieldInfo[]]@(
    [System.Runtime.InteropServices.DllImportAttribute].GetField("CharSet"),
    [System.Runtime.InteropServices.DllImportAttribute].GetField("SetLastError"),
    [System.Runtime.InteropServices.DllImportAttribute].GetField("ExactSpelling")
  ),
  [object[]]@([System.Runtime.InteropServices.CharSet]::Unicode, $true, $true)
)
foreach ($sig in @(
  @("BeginUpdateResourceW", [IntPtr], [type[]]@([string], [bool])),
  @("UpdateResourceW",      [bool],   [type[]]@([IntPtr], [IntPtr], [string], [uint16], [byte[]], [uint32])),
  @("EndUpdateResourceW",   [bool],   [type[]]@([IntPtr], [bool]))
)) {
  $m = $tb.DefineMethod($sig[0], [System.Reflection.MethodAttributes]"Public, Static, PinvokeImpl", $sig[1], $sig[2])
  $m.SetImplementationFlags([System.Reflection.MethodImplAttributes]::PreserveSig)
  $m.SetCustomAttribute($dllAttr)
}
$PackedEnvWin32 = $tb.CreateType()
function Write-PackedEnv([string]$File, [string]$Text, [uint16]$Lang, [string]$ResName) {
  $h = $PackedEnvWin32::BeginUpdateResourceW($File, $false)
  if ($h -eq [IntPtr]::Zero) { throw "begin $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
  $b = [System.Text.Encoding]::UTF8.GetBytes($Text)
  if (-not $PackedEnvWin32::UpdateResourceW($h, [IntPtr]10, $ResName, $Lang, $b, [uint32]$b.Length)) { throw "update $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
  if (-not $PackedEnvWin32::EndUpdateResourceW($h, $false)) { throw "end $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
}
Lap "setup-copy"
# (everything this run makes, the inheriting copy and every case, under one root of its own, removed by that exact path
# at the end; a folder outside it, of the same prefix, is there before and must be there after)
$RunRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-run-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $RunRoot | Out-Null
$Sentinel = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-sentinel-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $Sentinel | Out-Null
try {
$Fixture = Join-Path $RunRoot "program"
New-Item -ItemType Directory -Force -Path $Fixture | Out-Null
$Inheriting = Join-Path $Fixture "comma-staging.exe"
Copy-Item -LiteralPath $Exe -Destination $Inheriting
$lang = [uint16]0
$resName = ""
$settings = Read-PackedEnv $Inheriting ([ref]$lang) ([ref]$resName)
# (the app id by the resource's own names: INVAR_APP_ID in INVAR_ENV, MBUI_APP_ID in an older program's MBUI_ENV)
$idKey = if ($resName -eq "MBUI_ENV") { "MBUI_APP_ID" } else { "INVAR_APP_ID" }
$lines = @($settings -split "`n" | Where-Object { $_ -notmatch '^(INVAR|MBUI)_APP_ID=' })
$nul = if ($settings.EndsWith([string][char]0)) { [string][char]0 } else { "" }
Write-PackedEnv $Inheriting (((@("$idKey=$AppId") + @($lines | Where-Object { $_ -ne "" -and $_ -ne [string][char]0 })) -join "`n") + "`n" + $nul) $lang $resName
Lap "setup-identity"
# (what the program now says it was packed as: the Electron app's id, or nothing here is a check of the handoff)
$said = (& $Inheriting --build-identity 2>&1 | Out-String)
if ($said -notmatch "(?m)^app_id=$([regex]::Escape($AppId))\s*$") { throw "the program copied does not say it is $AppId`: $said" }
# Shared read-only program folder for all cases: none modifies the binary or build.json, and each case isolates
# its own APPDATA / LOCALAPPDATA / USERPROFILE, avoiding 22x 30 MiB binary copies (~665 MiB of disk writes).
New-Item -ItemType Directory -Force -Path (Join-Path $Fixture "resources") | Out-Null
'{"version":"2.0.0-pion.1","versionCode":1,"channel":"staging","feedBase":"","identity":"inherit"}' |
  Set-Content -LiteralPath (Join-Path $Fixture "resources/build.json") -Encoding utf8


# A home of its own: the Electron app's data and this app's isolated profile folders, sharing the read-only $Inheriting binary.
function New-Case([string]$Name, [switch]$Drive) {
  $root = Join-Path $RunRoot $Name
  $roaming = Join-Path $root "Roaming"; $local = Join-Path $root "Local"
  $electron = Join-Path $roaming "@comma-staging"
  New-Item -ItemType Directory -Force -Path $electron, $local | Out-Null
  # (Chromium's OSCrypt on Windows: a random key sealed with DPAPI for this user, "DPAPI" before it, in Local State)
  $key = [byte[]]::new(32); [System.Security.Cryptography.RandomNumberGenerator]::Fill($key)
  $sealedKey = [System.Security.Cryptography.ProtectedData]::Protect($key, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
  $blob = [System.Text.Encoding]::ASCII.GetBytes("DPAPI") + $sealedKey
  ('{"os_crypt":{"encrypted_key":"' + [Convert]::ToBase64String($blob) + '"}}') | Set-Content -LiteralPath (Join-Path $electron "Local State") -Encoding utf8 -NoNewline
  # (safeStorage: "v10", a 12-byte nonce, AES-256-GCM, its 16-byte tag)
  $nonce = [byte[]]::new(12); [System.Security.Cryptography.RandomNumberGenerator]::Fill($nonce)
  $plain = [System.Text.Encoding]::UTF8.GetBytes($Envelope)
  $cipher = [byte[]]::new($plain.Length); $tag = [byte[]]::new(16)
  $gcm = [System.Security.Cryptography.AesGcm]::new($key, 16); $gcm.Encrypt($nonce, $plain, $cipher, $tag); $gcm.Dispose()
  [System.IO.File]::WriteAllBytes((Join-Path $electron "secure-session.bin"), [System.Text.Encoding]::ASCII.GetBytes("v10") + $nonce + $cipher + $tag)
  $inst = Join-Path $electron "station/connector/instances"
  New-Item -ItemType Directory -Force -Path $inst, (Join-Path $electron "station/run"), (Join-Path $electron "connectors/ws_1-0123456789ab") | Out-Null
  foreach ($f in @("ws_1-0123456789ab.json", "ws_1-0123456789ab.json.status.json", "ws-team.json", "static.json")) { "{}" | Set-Content -LiteralPath (Join-Path $inst $f) }
  '{"deviceId":"dev-ci"}' | Set-Content -LiteralPath (Join-Path $electron "connectors/ws_1-0123456789ab/device.json") -NoNewline
  if ($Drive) { New-Item -ItemType Directory -Force -Path (Join-Path $electron "synchronicity") | Out-Null; "x" | Set-Content (Join-Path $electron "synchronicity/known.txt") }
  [pscustomobject]@{ Root = $root; App = $Inheriting; Roaming = $roaming; Local = $local; Electron = $electron
    Pion = (Join-Path $local "Comma\$AppId\staging") }
}

function Start-Handoff($c, [hashtable]$Env = @{}) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $c.App; $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $null = $psi.ArgumentList.Add("--electron-handoff")
  $psi.Environment["APPDATA"] = $c.Roaming; $psi.Environment["LOCALAPPDATA"] = $c.Local; $psi.Environment["USERPROFILE"] = $c.Root
  foreach ($k in @("COMMA_SYNCH_BIN", "COMMA_HELPER_SYNCH", "INVAR_APP_ID", "MBUI_APP_ID", "COMMA_HANDOFF_PAUSE_DIR", "COMMA_HANDOFF_MAIN_PAUSE_DIR", "COMMA_HANDOFF_STOP_AFTER", "COMMA_HANDOFF_FOLLOW", "COMMA_HANDOFF_RETRY_EVERY_MS")) { $null = $psi.Environment.Remove($k) }
  # Shorten the diagnostic entry's follow-retry interval (production remains HANDOFF_RETRY_EVERY_MS = 2000 ms).
  $psi.Environment["COMMA_HANDOFF_RETRY_EVERY_MS"] = "250"
  foreach ($k in $Env.Keys) { if ($null -eq $Env[$k]) { $null = $psi.Environment.Remove($k) } else { $psi.Environment[$k] = $Env[$k] } }
  $script:Launches++
  [System.Diagnostics.Process]::Start($psi)
}

# Runs the handoff once (60 s at most): what it printed, read as JSON.
function Invoke-Handoff($c, [string]$Case, [hashtable]$Env = @{}) {
  $p = Start-Handoff $c $Env
  $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit(90000)) { $p.Kill($true); Fail $Case "did not end in 90 s"; return $null }
  $p.WaitForExit()
  $text = $out.Result + $err.Result
  if ($text.Contains($Marker)) { Fail $Case "a marked secret in what it printed" }
  if ($p.ExitCode -ne 0) { Fail $Case "exit $($p.ExitCode): $($err.Result)"; return $null }
  $out.Result | ConvertFrom-Json
}

function Hash([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
# Every file under the Electron app's and this app's folders for the group, by its path within the group, with its hash
# (where it is does not count: what is in it does).
function Tree($c) {
  $all = @{}
  foreach ($side in @($c.Electron, $c.Pion)) {
    foreach ($d in @("station", "synchronicity", "connectors")) {
      $top = Join-Path $side $d
      if (Test-Path $top) { Get-ChildItem -LiteralPath $top -Recurse -File | ForEach-Object { $all[$d + $_.FullName.Substring($top.Length)] = Hash $_.FullName } }
    }
  }
  $all
}
function Same($a, $b) { ($a.Count -eq $b.Count) -and -not ($a.Keys | Where-Object { $b[$_] -ne $a[$_] }) }
# Both sides whole (the Electron app's user folder and this app's, every entry under them): by side, relative path,
# kind and, for a file, its hash.
function Snapshot($c) {
  $all = @{}
  foreach ($side in @(@{ Name = "electron"; Root = $c.Roaming }, @{ Name = "pion"; Root = $c.Local })) {
    if (Test-Path $side.Root) {
      Get-ChildItem -LiteralPath $side.Root -Recurse -Force | ForEach-Object {
        $rel = $side.Name + ":" + $_.FullName.Substring($side.Root.Length)
        $all[$rel] = if ($_.PSIsContainer) { "dir" } else { "file:" + (Hash $_.FullName) }
      }
    }
  }
  $all
}
# Waits for the file at $Path or for $Proc to end, 60 s at most: whether the file is there.
function Wait-FileOrExit([string]$Path, $Proc) { $t = [DateTime]::UtcNow.AddSeconds(60); while (-not (Test-Path $Path) -and -not $Proc.HasExited -and [DateTime]::UtcNow -lt $t) { Start-Sleep -Milliseconds 50 }; Test-Path $Path }
function Wait-File([string]$Path) { $t = [DateTime]::UtcNow.AddSeconds(60); while (-not (Test-Path $Path) -and [DateTime]::UtcNow -lt $t) { Start-Sleep -Milliseconds 50 }; Test-Path $Path }
function Here($c, [string]$Dir) { (Test-Path (Join-Path $c.Pion $Dir)) -and -not (Test-Path (Join-Path $c.Electron $Dir)) }
function There($c, [string]$Dir) { (Test-Path (Join-Path $c.Electron $Dir)) -and -not (Test-Path (Join-Path $c.Pion $Dir)) }

Lap "import"
# import, then a restart: read back from the vault, nothing done twice
$c = New-Case "import"
$sealedHash = Hash (Join-Path $c.Electron "secure-session.bin")
$r = Invoke-Handoff $c "import"
if ($r) {
  if ($r.journal.login.state -ne "imported") { Fail "import" "login $($r.journal.login.state)" }
  if ($r.vault.active -ne 1 -or $r.vault.kept -ne 1 -or $r.vault.pending -ne 1) { Fail "import" "vault $($r.vault | ConvertTo-Json -Compress)" }
  if ($r.journal.dirs.state -ne "committed" -or $r.station -ne "" -or $r.drive -ne "") { Fail "import" ($r | ConvertTo-Json -Compress -Depth 6) }
  foreach ($d in @("station", "connectors")) { if (-not (Here $c $d)) { Fail "import" "$d not moved on disk" } }
  $inst = Join-Path $c.Pion "station/connector/instances"
  $q = Join-Path $c.Pion "electron-handoff-quarantine"
  foreach ($f in @("ws_1-0123456789ab.json", "ws_1-0123456789ab.json.status.json", "ws-team.json")) {
    if ((Test-Path (Join-Path $inst $f)) -or -not (Test-Path (Join-Path $q $f))) { Fail "import" "$f not in the quarantine" }
  }
  if (-not (Test-Path (Join-Path $inst "static.json"))) { Fail "import" "static.json moved" }
  if ((Get-Content -Raw (Join-Path $c.Pion "connectors/ws_1-0123456789ab/device.json")) -notmatch "dev-ci") { Fail "import" "device.json" }
  if ((Hash (Join-Path $c.Electron "secure-session.bin")) -ne $sealedHash) { Fail "import" "secure-session.bin changed" }
  $again = Invoke-Handoff $c "import (restart)"
  if ($again -and ($again.vault.active -ne 1 -or $again.vault.kept -ne 1 -or $again.vault.pending -ne 1 -or $again.journal.dirs.state -ne "committed")) { Fail "import" "after a restart: $($again | ConvertTo-Json -Compress -Depth 6)" }
}

Lap "locked"
# locked: a file held open in connectors (renamed after station): the plan waits as it is; then done
$c = New-Case "locked"
$held = [System.IO.File]::Open((Join-Path $c.Electron "connectors/ws_1-0123456789ab/device.json"), "Open", "Read", "None")
$r = Invoke-Handoff $c "locked"
$held.Dispose()
if ($r) {
  # (a folder with a file held open in it: Windows refuses its move as a sharing violation or as access denied)
  $why = $r.journal.dirs.reason
  if ($r.journal.dirs.state -ne "renaming" -or ($why -ne "rename-busy" -and $why -ne "rename-denied") -or $r.station -ne "deferred:$why" -or $r.drive -ne "deferred:$why") { Fail "locked" ($r | ConvertTo-Json -Compress -Depth 6) }
  if (-not (Here $c "station") -or -not (There $c "connectors")) { Fail "locked" "not as the plan left it" }
  $r = Invoke-Handoff $c "locked (released)"
  if ($r -and ($r.journal.dirs.state -ne "committed" -or -not (Here $c "connectors"))) { Fail "locked" "not done once released" }
}

Lap "lockedfollow"
# lockedfollow / stationfollow: tried again within the launch (COMMA_HANDOFF_FOLLOW=1, as the window's launch is): a
# file held open in connectors, the launcher's lock; each let go once the launch says its retry was held again (its
# first try, `HANDOFF_RETRY_EVERY_MS` after the start: connectors `renaming (rename-busy|rename-denied)`, the station
# `decide (station-held)`; a try that moved them is no hold), never after a fixed wait; the same process then moves
# them within 6 s of the let-go, no restart. (One after the other: the main instance's role is one per app id, not per
# data folder.)
foreach ($case in @("lockedfollow", "stationfollow")) {
  $c = New-Case $case -Drive
  if ($case -eq "lockedfollow") {
    $held = [System.IO.File]::Open((Join-Path $c.Electron "connectors/ws_1-0123456789ab/device.json"), "Open", "Read", "None")
  } else {
    $held = [System.IO.File]::Open((Join-Path $c.Electron "station/run/station.lock"), "OpenOrCreate", "ReadWrite", "ReadWrite")
    $held.Lock(0, 1)
  }
  $heldTry = if ($case -eq "lockedfollow") { "handoff: tried again: directories renaming \(rename-(busy|denied)\)" } else { "handoff: tried again: directories decide \(station-held\)" }
  $start = [System.Diagnostics.Stopwatch]::StartNew()
  $p = Start-Handoff $c @{ COMMA_HANDOFF_FOLLOW = "1" }
  $out = $p.StandardOutput.ReadToEndAsync()
  $errBuf = [System.Text.StringBuilder]::new()
  $nextErr = $p.StandardError.ReadLineAsync(); $errEof = $false
  $drainErr = {
    while (-not $errEof -and $nextErr.IsCompleted) {
      $l = $nextErr.Result
      if ($null -eq $l) { $errEof = $true; break }
      $null = $errBuf.AppendLine($l)
      $nextErr = $p.StandardError.ReadLineAsync()
    }
  }
  $t = [DateTime]::UtcNow.AddSeconds(60)
  while ($true) {
    . $drainErr
    if ($errBuf.ToString() -match $heldTry -or $p.HasExited -or [DateTime]::UtcNow -ge $t) { break }
    if (-not $errEof) { $null = $nextErr.Wait(50) } else { Start-Sleep -Milliseconds 50 }
  }
  $heldFor = $start.Elapsed.TotalSeconds
  if ($p.HasExited) {
    $et = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $errEof -and [DateTime]::UtcNow -lt $et) { . $drainErr; if (-not $errEof) { $null = $nextErr.Wait(50) } }
    Fail $case "ended while held: $($errBuf.ToString())"
  }
  elseif ($errBuf.ToString() -notmatch $heldTry) { Fail $case "no try held again said in 60 s while held: $($errBuf.ToString())" }
  if ($case -eq "stationfollow") { $held.Unlock(0, 1) }
  $held.Dispose()
  $letGo = [System.Diagnostics.Stopwatch]::StartNew()
  $waitEnd = [DateTime]::UtcNow.AddSeconds(30)
  while (-not $p.HasExited -and [DateTime]::UtcNow -lt $waitEnd) {
    . $drainErr
    if (-not $errEof) { $null = $nextErr.Wait(50) } else { $null = $p.WaitForExit(50) }
  }
  if (-not $p.HasExited) { $p.Kill($true); Fail $case "not done 30 s after it was let go"; continue }
  $p.WaitForExit()
  $after = $letGo.Elapsed.TotalSeconds
  $et = [DateTime]::UtcNow.AddSeconds(5)
  while (-not $errEof -and [DateTime]::UtcNow -lt $et) { . $drainErr; if (-not $errEof) { $null = $nextErr.Wait(50) } }
  $errText = $errBuf.ToString()
  $r = $out.Result | ConvertFrom-Json
  if (-not $r -or $r.journal.dirs.state -ne "committed" -or $r.station -ne "" -or $r.drive -ne "" -or -not (Here $c "connectors") -or -not (Here $c "station")) { Fail $case "not moved within the launch: $($out.Result) $errText" }
  elseif ($after -gt 6) { Fail $case ("moved only {0:F1} s after it was let go" -f $after) }
  Write-Host ("{0}: held {1:F1} s (until its first try was held again: {2}), moved {3:F1} s after the let-go" -f $case, $heldFor, ([regex]::Match($errText, "$heldTry[^\r\n]*").Value), $after)
}

Lap "drivelive"
# drivelive / stationlive: a writer still holding its lock (synch's lifecycle.lock, the launcher's run/station.lock)
foreach ($live in @(@{ Case = "drivelive"; Lock = "synchronicity/lifecycle.lock"; Key = "synch_lock"; Why = "synch-held" },
                    @{ Case = "stationlive"; Lock = "station/run/station.lock"; Key = "station_lock"; Why = "station-held" })) {
  $c = New-Case $live.Case -Drive
  $fs = [System.IO.File]::Open((Join-Path $c.Electron $live.Lock), "OpenOrCreate", "ReadWrite", "ReadWrite")
  $fs.Lock(0, 1)
  $r = Invoke-Handoff $c $live.Case
  if ($r) {
    foreach ($d in @("station", "synchronicity", "connectors")) { if (-not (There $c $d)) { Fail $live.Case "$d moved under a live writer" } }
    if ($r.journal.programs.($live.Key) -ne "held" -or $r.journal.dirs.state -ne "decide" -or $r.journal.dirs.reason -ne $live.Why) { Fail $live.Case ($r.journal | ConvertTo-Json -Compress -Depth 6) }
    if ($r.station -ne "deferred:$($live.Why)" -or $r.drive -ne "deferred:$($live.Why)") { Fail $live.Case "what the pages are told: $($r.station), $($r.drive)" }
  }
  $fs.Unlock(0, 1); $fs.Dispose()
  $r = Invoke-Handoff $c "$($live.Case) (let go)"
  if ($r -and ($r.journal.dirs.state -ne "committed" -or -not (Here $c "synchronicity") -or -not (Here $c "station"))) { Fail $live.Case "not moved once the writer let go" }
}

Lap "cut"
# cut: a power cut after change n (three renames, then the three connection files moved out)
foreach ($n in 1..6) {
  $c = New-Case "cut$n" -Drive
  $before = Tree $c
  $p = Start-Handoff $c @{ COMMA_HANDOFF_STOP_AFTER = "$n" }
  if (-not $p.WaitForExit(60000)) { $p.Kill($true); Fail "cut$n" "did not end" }
  $j = Get-Content -Raw (Join-Path $c.Pion "electron-handoff.json") | ConvertFrom-Json
  $mid = Tree $c
  # (the connection files moved out are the only ones not where the group's tree has them)
  $q = Join-Path $c.Pion "electron-handoff-quarantine"
  if (Test-Path $q) { Get-ChildItem -LiteralPath $q -File | ForEach-Object { $mid["station\connector\instances\" + $_.Name] = Hash $_.FullName } }
  if (-not (Same $before $mid)) { Fail "cut$n" "a file changed or lost at the cut" }
  if ($n -le 3 -and $j.dirs.state -ne "renaming") { Fail "cut$n" "journal $($j.dirs.state)" }
  if ($n -gt 3 -and $j.dirs.state -ne "committed") { Fail "cut$n" "journal $($j.dirs.state)" }
  $r = Invoke-Handoff $c "cut$n (next launch)"
  if ($r -and ($r.journal.dirs.state -ne "committed" -or $r.station -ne "" -or $r.drive -ne "")) { Fail "cut$n" "not carried on: $($r | ConvertTo-Json -Compress -Depth 6)" }
}

Lap "reopen"
# reopen: the locks let go, a writer opens a file in connectors before the renames
$c = New-Case "reopen"
$pause = Join-Path $c.Root "pause"; New-Item -ItemType Directory -Force -Path $pause | Out-Null
$p = Start-Handoff $c @{ COMMA_HANDOFF_PAUSE_DIR = $pause }
if (Wait-File (Join-Path $pause "paused")) {
  $held = [System.IO.File]::Open((Join-Path $c.Electron "connectors/ws_1-0123456789ab/device.json"), "Open", "Read", "None")
  New-Item -ItemType File -Path (Join-Path $pause "go") | Out-Null
  # (the rename refused ends the run before `renamed`: whichever comes first)
  if (Wait-FileOrExit (Join-Path $pause "renamed") $p) { New-Item -ItemType File -Path (Join-Path $pause "go-commit") | Out-Null }
  if (-not $p.WaitForExit(60000)) { $p.Kill($true); Fail "reopen" "did not end" } elseif ($p.ExitCode -ne 0) { Fail "reopen" "exit $($p.ExitCode)" }
  $held.Dispose()
  $j = Get-Content -Raw (Join-Path $c.Pion "electron-handoff.json") | ConvertFrom-Json
  if ($j.dirs.state -ne "renaming" -or ($j.dirs.reason -ne "rename-busy" -and $j.dirs.reason -ne "rename-denied") -or -not (There $c "connectors")) { Fail "reopen" ($j | ConvertTo-Json -Compress -Depth 6) }
} else { Fail "reopen" "never paused"; $p.Kill($true) }

Lap "recreated"
# recreated: a writer makes the station folder again after the renames, before the commit
$c = New-Case "recreated"
$pause = Join-Path $c.Root "pause"; New-Item -ItemType Directory -Force -Path $pause | Out-Null
$p = Start-Handoff $c @{ COMMA_HANDOFF_PAUSE_DIR = $pause }
if (Wait-File (Join-Path $pause "paused")) {
  New-Item -ItemType File -Path (Join-Path $pause "go") | Out-Null
  if (Wait-File (Join-Path $pause "renamed")) {
    New-Item -ItemType Directory -Force -Path (Join-Path $c.Electron "station/run") | Out-Null
    New-Item -ItemType File -Path (Join-Path $pause "go-commit") | Out-Null
  }
  $null = $p.WaitForExit(60000)
  $j = Get-Content -Raw (Join-Path $c.Pion "electron-handoff.json") | ConvertFrom-Json
  if ($j.dirs.state -ne "halted" -or $j.dirs.reason -ne "recreated") { Fail "recreated" ($j | ConvertTo-Json -Compress -Depth 6) }
  $r = Invoke-Handoff $c "recreated (next launch)"
  if ($r -and ($r.station -notlike "halted:*" -or $r.drive -notlike "halted:*")) { Fail "recreated" "runs after halting" }
} else { Fail "recreated" "never paused"; $p.Kill($true) }

Lap "unlocated"
# unlocated: APPDATA not set, empty, or not absolute: the Electron app's folder cannot be located: nothing written (no
# journal, no "absent"), nothing of this app's made, both services wait; with APPDATA back, the next launch takes it over
$i = 0
foreach ($v in @($null, "", "Roaming")) {
  $i++
  $c = New-Case "unlocated$i"
  $before = Tree $c
  $r = Invoke-Handoff $c "unlocated$i" @{ APPDATA = $v }
  if ($r) {
    if ("$($r.journal)" -ne "none" -or $r.station -ne "deferred:unreadable" -or $r.drive -ne "deferred:unreadable") { Fail "unlocated$i" ($r | ConvertTo-Json -Compress -Depth 6) }
    if (-not (Same $before (Tree $c)) -or (Test-Path (Join-Path $c.Pion "station")) -or (Test-Path (Join-Path $c.Pion "electron-handoff.json"))) { Fail "unlocated$i" "something written while the folder could not be located" }
  }
  $r = Invoke-Handoff $c "unlocated$i (APPDATA back)"
  if ($r -and ($r.journal.dirs.state -ne "committed" -or $r.journal.login.state -ne "imported" -or -not (Here $c "station"))) { Fail "unlocated$i" "not taken over once located: $($r | ConvertTo-Json -Compress -Depth 6)" }
}

Lap "conflict"
# conflict: connectors of this app's own beside the Electron app's station
$c = New-Case "conflict"
New-Item -ItemType Directory -Force -Path (Join-Path $c.Pion "connectors") | Out-Null
"pion" | Set-Content -LiteralPath (Join-Path $c.Pion "connectors/own.txt")
$before = Tree $c
$r = Invoke-Handoff $c "conflict"
if ($r -and ($r.journal.dirs.state -ne "conflict" -or $r.station -ne "conflict" -or $r.drive -ne "conflict" -or -not (Same $before (Tree $c)))) { Fail "conflict" ($r | ConvertTo-Json -Compress -Depth 6) }

Lap "double"
# double: two at once
$c = New-Case "double"
$a = Start-Handoff $c; $b = Start-Handoff $c
$codes = @()
foreach ($p in @($a, $b)) { if (-not $p.WaitForExit(60000)) { $p.Kill($true); Fail "double" "did not end" } else { $codes += $p.ExitCode } }
if (-not ($codes -contains 0) -or ($codes | Where-Object { $_ -ne 0 -and $_ -ne 3 })) { Fail "double" "exits $($codes -join ',')" }
$r = Invoke-Handoff $c "double (after)"
if ($r) {
  if ($r.vault.active -ne 1 -or $r.vault.kept -ne 1) { Fail "double" "vault $($r.vault | ConvertTo-Json -Compress)" }
  if ($r.journal.dirs.state -ne "committed" -or $r.journal.login.attempts -ne 1) { Fail "double" ($r.journal | ConvertTo-Json -Compress -Depth 6) }
}

Lap "second"
# second: the first holds the role, kept before anything else; a second ends (3) and nothing on disk changes
$c = New-Case "second"
$mp = Join-Path $c.Root "main-pause"; New-Item -ItemType Directory -Force -Path $mp | Out-Null
$first = Start-Handoff $c @{ COMMA_HANDOFF_MAIN_PAUSE_DIR = $mp }
if (Wait-File (Join-Path $mp "main")) {
  $before = Snapshot $c
  $p2 = Start-Handoff $c
  if (-not $p2.WaitForExit(30000)) { $p2.Kill($true); Fail "second" "did not end" } elseif ($p2.ExitCode -ne 3) { Fail "second" "exit $($p2.ExitCode)" }
  # (both users folders whole: every entry by side, path, kind and hash, the sealed sign-ins and Local State included)
  if (-not (Same $before (Snapshot $c))) { Fail "second" "something changed on disk" }
  New-Item -ItemType File -Path (Join-Path $mp "go-main") | Out-Null
  if (-not $first.WaitForExit(60000)) { $first.Kill($true); Fail "second" "the first did not end" } elseif ($first.ExitCode -ne 0) { Fail "second" "the first: exit $($first.ExitCode)" }
} else { Fail "second" "the first never held the role"; $first.Kill($true) }

Lap "resume"
# resume: the plan written down, station renamed, the launch ended there
$c = New-Case "resume"
New-Item -ItemType Directory -Force -Path $c.Pion | Out-Null
'{"v":2,"login":{"state":"pending","attempts":0,"wrote":false},"dirs":{"state":"renaming","reason":"","group":["station","connectors"],"placeholders":[]},"programs":{},"instances":[]}' |
  Set-Content -LiteralPath (Join-Path $c.Pion "electron-handoff.json") -NoNewline
Move-Item -LiteralPath (Join-Path $c.Electron "station") -Destination (Join-Path $c.Pion "station")
$r = Invoke-Handoff $c "resume"
if ($r -and ($r.journal.dirs.state -ne "committed" -or -not (Here $c "connectors") -or -not (Test-Path (Join-Path $c.Pion "station/connector/instances/static.json")))) { Fail "resume" ($r.journal | ConvertTo-Json -Compress -Depth 6) }

Lap "vault"
# vault: one already here is never overwritten
$c = New-Case "vault"
$r = Invoke-Handoff $c "vault (first)"
Remove-Item -LiteralPath (Join-Path $c.Pion "electron-handoff.json")
$r2 = Invoke-Handoff $c "vault (second)"
if ($r2 -and ($r2.journal.login.state -ne "kept" -or $r2.vault.active -ne 1 -or $r2.vault.kept -ne 1)) { Fail "vault" ($r2 | ConvertTo-Json -Compress -Depth 6) }

Lap ""
} catch {
  Fail "run" $_.Exception.Message
} finally {
  # (this run's root, by its exact path, and nothing else)
  Remove-Item -Recurse -Force -LiteralPath $RunRoot -ErrorAction SilentlyContinue
}
if ((Get-FileHash -LiteralPath $Exe -Algorithm SHA256).Hash -ne $ExeHash) { Fail "program" "the program given changed" }
if (Test-Path -LiteralPath $RunRoot) { Fail "cleanup" "this run's folder was not removed" }
if (-not (Test-Path -LiteralPath $Sentinel)) { Fail "cleanup" "a folder this run did not make was removed" }
Remove-Item -Force -LiteralPath $Sentinel
Write-Host ("time all {0:F1} s, {1} launches" -f ($Clock.ElapsedMilliseconds / 1000), $Launches)
if ($Failed -ne 0) { Write-Host "electron-handoff-check: $Failed failed"; exit 1 }
Write-Host "electron-handoff-check: every case as it must be"
