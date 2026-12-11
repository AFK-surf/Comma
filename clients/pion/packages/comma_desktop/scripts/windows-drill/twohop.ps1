# The two-hop drill (comma-pion-windows-drill.yml, scenario twohop): the released Electron app, as a person has it, finds
# the transition package at its own update URL and applies it; the transition build, signed in with what it took over,
# finds the fix package at its own feed and applies it at its next start. Both packages come as the packaging workflow
# made them (-Transition, -Fix: its artifact's folder), nothing in them is changed and no address is overridden: the
# release host's name points at loopback through the hosts file, a throwaway root CA is trusted for the drill's length,
# and a loopback HTTPS server serves the two feed folders laid out as the release host's paths. Whatever runs from the
# install folder has its outbound connections blocked before anything is installed. Made-up account only.
#
#   pwsh windows-drill/twohop.ps1 -Work <dir> -ElectronExe <electron.exe> -SeedBundle <electron-seed.cjs>
#     -OldSetup <Comma-<v>-Setup.exe> -OldVersion <v> -FeedBase <the release host's public base> -Transition <dir>
#     [-Fix <dir>]
#
# Without -Fix, hop 2 is only asked (the transition build must ask its feed through the loopback route and get the
# server's 404). Runs as the runner's user, an administrator (hosts file, LocalMachine\Root, firewall rules).
param(
  [Parameter(Mandatory = $true)][string]$Work,
  [Parameter(Mandatory = $true)][string]$ElectronExe,
  [Parameter(Mandatory = $true)][string]$SeedBundle,
  [Parameter(Mandatory = $true)][string]$OldSetup,
  [Parameter(Mandatory = $true)][string]$OldVersion,
  [Parameter(Mandatory = $true)][string]$FeedBase,
  [Parameter(Mandatory = $true)][string]$Transition,
  [string]$Fix = "",
  # (hop 1 over the released app's COMMA_UPDATE_URL, the same feed's bytes on loopback http: its Velopack client trusts
  # only the roots it carries (rustls: "invalid peer certificate: UnknownIssuer" under a throwaway root), so its own
  # https address cannot be served on a runner. Hop 2 stays on the transition build's own address either way)
  [switch]$Hop1Override,
  # (twohopbreak: a byte order mark added to the served hop 1 feed before the route is shown: the drill must stop there,
  # before the released app is installed)
  [switch]$BreakRoute,
  # (the packaging runs the two packages came from, shown in the summary)
  [string]$TransitionRun = "",
  [string]$FixRun = "",
  # (twohopt1 / twohopt2, red by design: the transition artifact's SHA256SUMS made wrong (T1 fails), or the first block
  # rule turned off (T2 fails): the outcome must say NOT PASSED, the summary and its JSON still written)
  [ValidateSet("", "t1", "t2")][string]$Fault = "",
  # (twohopplain: the journal read while the takeover runs as Get-Content opens it, without delete sharing, as the drill
  # read it before: an atomic replace that meets such a read is refused. Otherwise read with every sharing)
  [switch]$PlainJournalRead
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

New-Item -ItemType Directory -Force -Path $Work | Out-Null
$Work = (Resolve-Path $Work).Path
$Logs = Join-Path $Work "logs"
New-Item -ItemType Directory -Force -Path $Logs | Out-Null

$AppId = "surf.comma.desktop.staging"
$ExeName = "comma-staging.exe"
$InstallRoot = Join-Path $env:LOCALAPPDATA $AppId
$PionData = Join-Path $env:LOCALAPPDATA "Comma\$AppId\staging"
$ElectronData = Join-Path $env:APPDATA "@comma-staging"
$RealLocal = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
# (spelled in two halves: this script's own words never hold it)
$Canary = "LEAK" + "CANARY"

. (Join-Path $PSScriptRoot "firewall.ps1")
$Results = [System.Collections.Generic.List[object]]::new()
$WorkspaceId = "ws-drill"
$Synch = $env:COMMA_SYNCH_BIN
$Summary = [ordered]@{ scenario = "twohop" }
# (every word this script prints, writes to the summary or to the job summary passes here first)
function Redact([string]$Text) { $Text -creplace "[A-Za-z0-9_-]*$Canary[A-Za-z0-9_-]*", "<redacted>" }
function Say([string]$Text) { Write-Host (Redact $Text) }
function Verdict([string]$Step, [string]$Check, [bool]$Ok, [string]$Detail = "") {
  $Detail = Redact $Detail
  $Results.Add([ordered]@{ step = $Step; check = $Check; ok = $Ok; detail = $Detail })
  $mark = if ($Ok) { "PASS" } else { "FAIL" }
  Write-Host "[$mark] $Step :: $Check$(if ($Detail) { " ($Detail)" })"
}
function Section([string]$Name) { Write-Host ""; Write-Host "==== $Name" }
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
  [System.IO.File]::WriteAllText((Join-Path $Logs "$Name.log"), "exit $code after $([int]$sw.ElapsedMilliseconds) ms`n--- stdout`n$($out.Result)`n--- stderr`n$($err.Result)")
  @{ Code = $code; Out = $out.Result; Err = $err.Result; Ms = [int]$sw.ElapsedMilliseconds }
}
function Sq-Version() { $q = Join-Path $InstallRoot "current\sq.version"; if (Test-Path -LiteralPath $q) { try { return ([xml](Get-Content -Raw -LiteralPath $q)).package.metadata.version } catch { } }; "" }
function Wait-Sq([string]$Want, [int]$Seconds) { $d = (Get-Date).AddSeconds($Seconds); while ((Get-Date) -lt $d) { if ((Sq-Version) -ceq $Want) { return $true }; Start-Sleep -Milliseconds 500 }; $false }
function Install-Procs() { @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) }) }
# A folder's files copied as they are, read with sharing (a running program keeps its log open): what cannot be read is
# listed in <dest>.unread.txt, never skipped in silence.
# A file read whole while its writer may replace it at any moment: shared for reading, writing and deleting, so the
# writer's atomic replace is never refused because of this read.
function Read-Shared([string]$Path) {
  $fs = [System.IO.File]::Open($Path, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
  try { $r = [System.IO.StreamReader]::new($fs); $r.ReadToEnd() } finally { $fs.Dispose() }
}
function Read-SharedBytes([string]$Path) {
  $fs = [System.IO.File]::Open($Path, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
  try { $m = [System.IO.MemoryStream]::new(); $fs.CopyTo($m); , $m.ToArray() } finally { $fs.Dispose() }
}
function Copy-Shared([string]$From, [string]$To, [string]$Filter) {
  if (-not (Test-Path -LiteralPath $From)) { return }
  $miss = @()
  foreach ($f in Get-ChildItem -LiteralPath $From -Recurse -File -Force -Filter $Filter -ErrorAction Stop) {
    $dst = Join-Path $To $f.FullName.Substring($From.Length).TrimStart("\")
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
    try {
      $in = [System.IO.File]::Open($f.FullName, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
      try { $out = [System.IO.File]::Create($dst); try { $in.CopyTo($out) } finally { $out.Dispose() } } finally { $in.Dispose() }
    } catch { $miss += "$($f.FullName): $($_.Exception.Message)" }
  }
  if ($miss.Count) { [System.IO.File]::WriteAllText("$To.unread.txt", ($miss -join "`n")) }
}
function Workspace-Dir([string]$Id) {
  $safe = ($Id -creplace '[^A-Za-z0-9._-]', '_')
  if ($safe.Length -gt 64) { $safe = $safe.Substring(0, 64) }
  $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Id))
  "$safe-$(([System.Convert]::ToHexString($sha)).ToLowerInvariant().Substring(0, 12))"
}
$WsDir = Workspace-Dir $WorkspaceId
# The desktop's and the Start menu's shortcuts (the user's and everyone's) that start a program in the install folder.
# Read whole: a folder that cannot be listed, or a shortcut that cannot be read, throws rather than counting fewer.
function Shortcuts() {
  $sh = New-Object -ComObject WScript.Shell
  $root = [System.IO.Path]::GetFullPath($InstallRoot).TrimEnd("\") + "\"
  $where = [ordered]@{
    desktop = @([Environment]::GetFolderPath("Desktop"), [Environment]::GetFolderPath("CommonDesktopDirectory"))
    start_menu = @([Environment]::GetFolderPath("Programs"), [Environment]::GetFolderPath("CommonPrograms"))
  }
  $out = [ordered]@{}
  foreach ($k in $where.Keys) {
    $out[$k] = @(foreach ($dir in $where[$k]) {
      if ($dir -and (Test-Path -LiteralPath $dir)) {
        foreach ($l in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter "*.lnk" -ErrorAction Stop) {
          $t = $sh.CreateShortcut($l.FullName).TargetPath
          # (inside the install folder by its full path and a folder boundary: a neighbour sharing its name's start is not)
          if ($t -and [System.IO.Path]::GetFullPath($t).StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { "$($l.FullName) -> $t" }
        }
      }
    })
  }
  $out
}
function Check-Shortcuts([string]$Step) {
  $s = $null; $err = ""
  try { $s = Shortcuts } catch { $err = $_.Exception.Message }
  Verdict $Step "one icon: one desktop shortcut and one Start menu entry for the app, no more" (-not $err -and $s.desktop.Count -eq 1 -and $s.start_menu.Count -eq 1) $(if ($err) { "not all read: $err" } else { "desktop: $($s.desktop -join ', '); Start menu: $($s.start_menu -join ', ')" })
}
# The same device: the device id the drill wrote into the Electron app's folder (T4), inherited where this build keeps it.
function Check-Device([string]$Step) {
  $dev = Join-Path $PionData "connectors\$WsDir\device.json"
  $id = if (Test-Path -LiteralPath $dev) { try { (Read-Shared $dev | ConvertFrom-Json).deviceId } catch { "" } } else { "" }
  Verdict $Step "the same device: the device id the drill wrote into the Electron app's folder is inherited (connectors\$WsDir\device.json: dev-drill)" ($id -ceq "dev-drill") "deviceId '$id'"
}
# The Drive node: the same identity, and its file read offline with the folder it published taken away: what it gives
# back is what it holds (nothing fetched again, nothing read from the source).
function Check-Drive([string]$Step) {
  $sy = Join-Path $PionData "synchronicity"
  # (never a synch run on this build's side before the takeover says the folders are moved: a daemon started there
  # makes the folder, and the takeover then finds it on both sides)
  $jj = $null
  try { $jj = Read-Shared (Join-Path $PionData "electron-handoff.json") | ConvertFrom-Json } catch { }
  if (-not $jj -or "$($jj.dirs.state)" -cne "committed" -or -not (Test-Path -LiteralPath $sy -PathType Container)) {
    Verdict $Step "Drive: the same node; its file read offline from what it holds, the source folder gone" $false "not looked at: the folders are not moved (journal dirs '$(if ($jj) { $jj.dirs.state } else { 'none' })'; $sy $(if (Test-Path -LiteralPath $sy) { 'exists' } else { 'absent' })): nothing run there"
    return
  }
  $src = Join-Path $Work "drive-source"
  $away = Join-Path $Work "drive-source.away"
  Rename-Item -LiteralPath $src -NewName (Split-Path -Leaf $away) -ErrorAction Stop
  $id = Run-Bounded "$Step-synch-id" $Synch @("--data-dir", $sy, "id") 30
  $started = $false
  if ($id.Code -ne 0) {
    $st = Run-Bounded "$Step-synch-daemon-start" $Synch @("--data-dir", $sy, "daemon", "start", "--offline") 60
    $started = $st.Code -eq 0
    $id = Run-Bounded "$Step-synch-id-2" $Synch @("--data-dir", $sy, "id") 30
  }
  $cat = Run-Bounded "$Step-synch-cat" $Synch @("--data-dir", $sy, "cat", "drive/known.txt") 30
  $origin = (($id.Out -split "`r?`n" | Where-Object { $_ -match '^origin:|\(active\)' } | ForEach-Object { $_.Trim() }) -join " / ")
  Verdict $Step "Drive: the same node; its file read offline from what it holds, the source folder gone" ($id.Code -eq 0 -and [bool]$script:OriginOld -and $origin -ceq $script:OriginOld -and $cat.Code -eq 0 -and $cat.Out.TrimEnd() -ceq "drill known file" -and -not (Test-Path -LiteralPath $src)) "before '$script:OriginOld', now '$origin'; cat exit $($cat.Code)$(if ($started) { ' (daemon started by the drill, offline)' })"
  if ($started) { $null = Run-Bounded "$Step-synch-daemon-stop" $Synch @("--data-dir", $sy, "daemon", "stop") 30 }
  Rename-Item -LiteralPath $away -NewName (Split-Path -Leaf $src) -ErrorAction Stop
}
# This build's local service after a restart: its station running from current\resources, run\station.json written.
function Check-Station([string]$Step, [datetime]$Since) {
  $sj = Join-Path $PionData "station\run\station.json"
  $d = (Get-Date).AddSeconds(150); $st = @(); $fresh = $false
  while ((Get-Date) -lt $d) {
    $st = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ilike (Join-Path $InstallRoot "current\resources\*") -and $_.Name -in @("comma-station.exe", "comma-station-w.exe", "node.exe") -and $_.CreationDate -gt $Since })
    $fresh = (Test-Path -LiteralPath $sj) -and ((Get-Item -LiteralPath $sj).LastWriteTime -gt $Since)
    if ($st.Count -and $fresh) { break }
    Start-Sleep -Seconds 1
  }
  Verdict $Step "the local service is back after the update's restart: station running, run\station.json written" ($st.Count -gt 0 -and $fresh) "processes: $(@($st | ForEach-Object { $_.Name }) -join ', '); station.json since the restart: $fresh"
}
# (a request the server logged after line $script:LogMark: the drill's own proof of the route is not the app's)
$script:LogMark = 0
function Log-Lines() { if (Test-Path -LiteralPath $SrvLog) { @(Get-Content -LiteralPath $SrvLog) } else { @() } }
function Wait-Log([string]$Pattern, [int]$Seconds) {
  $d = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $d) {
    if (@(Log-Lines | Select-Object -Skip $script:LogMark | Where-Object { $_ -cmatch $Pattern }).Count) { return $true }
    Start-Sleep -Seconds 1
  }
  $false
}
function Velopack-Logs() { @(Get-ChildItem -LiteralPath (Join-Path $RealLocal "velopack") -Filter "*.log" -File -ErrorAction SilentlyContinue) }
function Velopack-Says([string]$Pattern, [int]$Seconds) {
  $d = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $d) {
    foreach ($l in Velopack-Logs) {
      $t = ""; try { $t = [System.IO.File]::ReadAllText($l.FullName) } catch { }
      if ($t -match $Pattern) { return $true }
    }
    Start-Sleep -Seconds 1
  }
  $false
}
function Velopack-Errors() { @(Velopack-Logs | ForEach-Object { try { [System.IO.File]::ReadAllLines($_.FullName) } catch { } } | Where-Object { $_ -cmatch '\b(ERROR|FATAL|WARN)\b|\[ERROR\]|\[WARN\]' } | Select-Object -Last 12) }

# A package folder as the packaging workflow's artifact has it (release\: the full nupkg, releases.staging.json,
# assets.staging.json, RELEASES-staging; SHA256SUMS beside it): what it holds and what its build says.
function Read-Package([string]$Dir, [string]$Label) {
  $rel = Join-Path $Dir "release"
  $feed = Get-Content -Raw -LiteralPath (Join-Path $rel "releases.staging.json") | ConvertFrom-Json
  $assets = @($feed.Assets)
  if ($assets.Count -ne 1 -or $assets[0].Type -cne "Full") { throw "${Label}: releases.staging.json does not hold exactly one Full" }
  $a = $assets[0]
  $nupkg = Join-Path $rel $a.FileName
  $sha = (Get-FileHash -LiteralPath $nupkg -Algorithm SHA256).Hash
  # (the artifact's own list of its files, each checked: provenance of what is served, not a security boundary)
  $sums = @(Get-Content -LiteralPath (Join-Path $Dir "SHA256SUMS") | Where-Object { $_ })
  $sumsOk = $sums.Count -gt 0
  foreach ($line in $sums) {
    $hex, $name = $line -split '\s+\*?', 2
    if ((Get-FileHash -LiteralPath (Join-Path $Dir $name) -Algorithm SHA256).Hash -ine $hex) { $sumsOk = $false }
  }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = [System.IO.Compression.ZipFile]::OpenRead($nupkg)
  try {
    $bj = $zip.GetEntry("lib/app/resources/build.json")
    $build = if ($bj) { $r = [System.IO.StreamReader]::new($bj.Open()); try { $r.ReadToEnd() | ConvertFrom-Json } finally { $r.Dispose() } } else { $null }
    $exes = @($zip.Entries | Where-Object { $_.FullName -like "lib/app/*.exe" } | ForEach-Object { $_.FullName.Substring(8).Replace("/", "\") })
  } finally { $zip.Dispose() }
  [ordered]@{ dir = $rel; version = "$($a.Version)"; file = "$($a.FileName)"; sha256 = $sha; feed_sha256 = "$($a.SHA256)"; size = [long]$a.Size; sums_ok = $sumsOk; build = $build; exes = $exes }
}
function Pion-Number([string]$V) { if ($V -cmatch '^2\.0\.0-pion\.([1-9][0-9]*)$') { [int]$Matches[1] } else { -1 } }

$script:Stopped = $false
$script:Watch = $null
$script:JournalWatch = $null
$script:OriginOld = ""
$Hops = [ordered]@{
  hop1 = [ordered]@{ run = $TransitionRun; version = ""; address = ""; before = ""; after = ""; applied = $false }
  hop2 = [ordered]@{ run = $FixRun; version = ""; address = "its own https address, unchanged"; before = ""; after = ""; applied = $false }
}
$FinalOnline = $false
$Summary["takeover_settled_s"] = "not reached"
$Summary["first_update_check_s"] = "not reached"
$Trans = $null
$FixPkg = $null
$script:RouteOnlyReached = $false
$script:BreakStopped = $false
$Hosts = Join-Path $env:SystemRoot "System32\drivers\etc\hosts"
$HostsBefore = $null
$RootCa = $null
$Srv = $null
$SrvLog = Join-Path $Logs "feed-server.log"
try {
  # ---- T1. The two packages, as the packaging workflow made them -------------------------------------------------
  Section "T1. the packages"
  $Base = $FeedBase.TrimEnd("/")
  $BaseUri = [uri]$Base
  if ($BaseUri.Scheme -cne "https") { throw "the release host's base is not https: '$Base'" }
  $RelHost = $BaseUri.Host
  $Prefix = $BaseUri.AbsolutePath.TrimEnd("/")
  if ($Fault -ceq "t1") { Add-Content -LiteralPath (Join-Path $Transition "SHA256SUMS") -Value ("0" * 64 + " *release/releases.staging.json") }
  $Trans = Read-Package $Transition "transition"
  $Hops.hop1.version = $Trans.version
  $Summary["transition"] = [ordered]@{ version = $Trans.version; file = $Trans.file; sha256 = $Trans.sha256; build = $Trans.build }
  $tOk = $Trans.sha256 -ieq $Trans.feed_sha256 -and $Trans.sums_ok -and (Pion-Number $Trans.version) -gt 0 -and $Trans.build -and $Trans.build.identity -ceq "inherit" -and "$($Trans.build.feedBase)".TrimEnd("/") -ceq $Base
  Verdict "T1" "the transition package: one Full, its feed's SHA-256, SHA256SUMS, inherit, built with the release host's base" $tOk ($Summary["transition"] | ConvertTo-Json -Compress -Depth 4)
  if ($Fix) {
    $FixPkg = Read-Package $Fix "fix"
    $Hops.hop2.version = $FixPkg.version
    $Summary["fix"] = [ordered]@{ version = $FixPkg.version; file = $FixPkg.file; sha256 = $FixPkg.sha256; build = $FixPkg.build }
    $fOk = $FixPkg.sha256 -ieq $FixPkg.feed_sha256 -and $FixPkg.sums_ok -and (Pion-Number $FixPkg.version) -gt (Pion-Number $Trans.version) -and $FixPkg.build -and $FixPkg.build.identity -ceq "inherit" -and "$($FixPkg.build.feedBase)".TrimEnd("/") -ceq $Base
    Verdict "T1" "the fix package: one Full, its feed's SHA-256, SHA256SUMS, inherit, the same base, a later version" $fOk ($Summary["fix"] | ConvertTo-Json -Compress -Depth 4)
  }
  if (@($Results | Where-Object { -not $_.ok }).Count) { throw "the packages are not as the drill needs them: it stops here" }

  # ---- T2. Nothing from the install folder reaches a server -------------------------------------------------------
  Section "T2. outbound blocked"
  # (by path, made before anything is there; every program of the released app and of both packages)
  $paths = [System.Collections.Generic.List[string]]::new()
  foreach ($p in @("Update.exe", $ExeName)) { $paths.Add((Join-Path $InstallRoot $p)) }
  foreach ($p in @("$ExeName", "resources\native\station\mesh\target\release\comma-station.exe", "resources\native\station\mesh\target\release\comma-station-w.exe", "resources\native\station\node\node.exe", "resources\native\station\station\comma-runner.exe", "resources\native\station\station\comma-desktop-screen.exe", "resources\native\win32\x64\synch.exe", "resources\native\win32\x64\cua-driver.exe", "resources\native\win32\x64\native\windows\cua-driver.exe") + $Trans.exes + $(if ($FixPkg) { $FixPkg.exes } else { @() })) {
    $q = Join-Path $InstallRoot "current\$p"
    if (-not $paths.Contains($q)) { $paths.Add($q) }
  }
  Block-Outbound @($paths) -Break:($Fault -ceq "t2")
  Verdict "T2" "outbound connections of every program of the install folder are blocked, each rule read back from the policy in effect" $true "$($paths.Count) rules"

  # ---- T3. The release host's name on loopback, its certificate trusted for the drill -----------------------------
  Section "T3. the loopback route"
  $Srv0 = Join-Path $Work "srv"
  $Hop1 = Join-Path $Srv0 (($Prefix + "/comma/electron/staging/win32").TrimStart("/").Replace("/", "\"))
  $Hop2 = Join-Path $Srv0 (($Prefix + "/comma/pion/staging-inherit/win-x64").TrimStart("/").Replace("/", "\"))
  New-Item -ItemType Directory -Force -Path $Hop1, $Hop2 | Out-Null
  Copy-Item -Path (Join-Path $Trans.dir "*") -Destination $Hop1
  if ($FixPkg) { Copy-Item -Path (Join-Path $FixPkg.dir "*") -Destination $Hop2 }
  # (a throwaway root and a leaf for the release host's name, made here and never kept: .NET's own X.509 builder)
  $Pki = Join-Path $Work "pki"
  New-Item -ItemType Directory -Force -Path $Pki | Out-Null
  $X = "System.Security.Cryptography.X509Certificates"
  $now = [DateTimeOffset]::UtcNow
  $caKey = [System.Security.Cryptography.RSA]::Create(2048)
  $caReq = New-Object "$X.CertificateRequest" "CN=comma drill throwaway root", $caKey, ([System.Security.Cryptography.HashAlgorithmName]::SHA256), ([System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
  $caReq.CertificateExtensions.Add((New-Object "$X.X509BasicConstraintsExtension" $true, $true, 0, $true))
  $caReq.CertificateExtensions.Add((New-Object "$X.X509KeyUsageExtension" ([System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]"KeyCertSign, CrlSign"), $true))
  $caReq.CertificateExtensions.Add((New-Object "$X.X509SubjectKeyIdentifierExtension" $caReq.PublicKey, $false))
  $ca = $caReq.CreateSelfSigned($now.AddHours(-1), $now.AddDays(2))
  # (its revocation list, served on the same loopback name over http, port 18080 (80 is the system's http.sys): Schannel checks revocation before it trusts the
  # leaf, and a leaf naming no list, or one it cannot fetch, leaves a client that checks waiting or refusing)
  $crlPath = "/comma-drill/ca.crl"
  $crl = ([System.Security.Cryptography.X509Certificates.CertificateRevocationListBuilder]::new()).Build($ca, [System.Numerics.BigInteger]::One, $now.AddDays(2), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1, $now.AddHours(-1))
  New-Item -ItemType Directory -Force -Path (Join-Path $Srv0 "comma-drill") | Out-Null
  [System.IO.File]::WriteAllBytes((Join-Path $Srv0 "comma-drill\ca.crl"), $crl)
  $leafKey = [System.Security.Cryptography.RSA]::Create(2048)
  $leafReq = New-Object "$X.CertificateRequest" "CN=$RelHost", $leafKey, ([System.Security.Cryptography.HashAlgorithmName]::SHA256), ([System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
  $leafReq.CertificateExtensions.Add((New-Object "$X.X509BasicConstraintsExtension" $false, $false, 0, $true))
  $leafReq.CertificateExtensions.Add((New-Object "$X.X509KeyUsageExtension" ([System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]"DigitalSignature, KeyEncipherment"), $true))
  $eku = New-Object System.Security.Cryptography.OidCollection
  $null = $eku.Add((New-Object System.Security.Cryptography.Oid "1.3.6.1.5.5.7.3.1"))
  $leafReq.CertificateExtensions.Add((New-Object "$X.X509EnhancedKeyUsageExtension" $eku, $false))
  $san = New-Object "$X.SubjectAlternativeNameBuilder"
  $san.AddDnsName($RelHost)
  $leafReq.CertificateExtensions.Add($san.Build())
  $leafReq.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509AuthorityKeyIdentifierExtension]::CreateFromCertificate($ca, $true, $false))
  $leafReq.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.CertificateRevocationListBuilder]::BuildCrlDistributionPointExtension([string[]]@("http://${RelHost}:18080$crlPath"), $false))
  $serial = [byte[]]::new(16); [System.Security.Cryptography.RandomNumberGenerator]::Fill($serial); $serial[0] = $serial[0] -band 0x7F
  $leaf = $leafReq.Create($ca, $now.AddHours(-1), $now.AddDays(1), $serial)
  [System.IO.File]::WriteAllText("$Pki\leaf.crt", $leaf.ExportCertificatePem())
  [System.IO.File]::WriteAllText("$Pki\leaf.key", $leafKey.ExportPkcs8PrivateKeyPem())
  $RootCa = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($ca.Export("Cert"))
  $store = [System.Security.Cryptography.X509Certificates.X509Store]::new("Root", "LocalMachine")
  $store.Open("ReadWrite"); $store.Add($RootCa); $store.Close()
  $Summary["root_ca"] = $RootCa.Thumbprint
  $HostsBefore = [System.IO.File]::ReadAllText($Hosts)
  [System.IO.File]::WriteAllText($Hosts, $HostsBefore.TrimEnd() + "`r`n127.0.0.1 $RelHost`r`n::1 $RelHost`r`n")
  $null = & ipconfig /flushdns
  $Srv = Start-Process -FilePath "node" -ArgumentList @((Join-Path $PSScriptRoot "feed-server.mjs"), $Srv0, "$Pki\leaf.crt", "$Pki\leaf.key", $SrvLog) -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $Logs "feed-server.out.log") -RedirectStandardError (Join-Path $Logs "feed-server.err.log")
  $d = (Get-Date).AddSeconds(20)
  while ((Get-Date) -lt $d -and -not ((Test-Path -LiteralPath (Join-Path $Logs "feed-server.out.log")) -and (Get-Content -Raw -LiteralPath (Join-Path $Logs "feed-server.out.log")) -match "listening")) { Start-Sleep -Milliseconds 300 }
  if (-not ((Test-Path -LiteralPath (Join-Path $Logs "feed-server.out.log")) -and (Get-Content -Raw -LiteralPath (Join-Path $Logs "feed-server.out.log")) -match "listening")) { throw "the drill's server is not listening: $(Get-Content -Raw -LiteralPath (Join-Path $Logs 'feed-server.err.log') -ErrorAction SilentlyContinue)" }
  # (twohopbreak: the served hop 1 feed given a UTF-8 byte order mark, the same text to a decoder, other bytes)
  if ($BreakRoute) { $served = Join-Path $Hop1 "releases.staging.json"; [System.IO.File]::WriteAllBytes($served, [byte[]](0xEF, 0xBB, 0xBF) + [System.IO.File]::ReadAllBytes($served)) }
  # (the route shown before it counts: the name resolves to loopback only, and a client on the system's TLS and trust
  # store reads both feeds' exact bytes from the drill's server)
  $addrs = @([System.Net.Dns]::GetHostAddresses($RelHost) | ForEach-Object { "$_" })
  $loopOnly = $addrs.Count -gt 0 -and @($addrs | Where-Object { $_ -notin @("127.0.0.1", "::1") }).Count -eq 0
  $u1 = "https://$RelHost$Prefix/comma/electron/staging/win32/releases.staging.json"
  $u2 = "https://$RelHost$Prefix/comma/pion/staging-inherit/win-x64/releases.staging.json"
  # (each answer saved as the raw bytes received and compared by SHA-256 with the artifact's own file: no decoding)
  function Sha([string]$Path) { if (Test-Path -LiteralPath $Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash } else { "none" } }
  function Fetch-Net([string]$Url, [string]$Out) { try { $null = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 20 -OutFile $Out; "200" } catch { "$($_.Exception.Message)" } }
  function Fetch-Curl([string]$Url, [string]$Out, [string]$Name) { $c = Run-Bounded $Name (Join-Path $env:SystemRoot "System32\curl.exe") @("-sS", "-o", $Out, "-w", "%{http_code}", $Url) 60; "exit $($c.Code) http $($c.Out) $($c.Err.Trim())" }
  $want1 = Sha (Join-Path $Trans.dir "releases.staging.json")
  $n1 = Fetch-Net $u1 "$Work\net-hop1.json"; $c1 = Fetch-Curl $u1 "$Work\curl-hop1.json" "T3-curl-hop1"
  $net1 = (Sha "$Work\net-hop1.json") -ceq $want1; $curl1 = (Sha "$Work\curl-hop1.json") -ceq $want1
  if ($FixPkg) {
    $want2 = Sha (Join-Path $FixPkg.dir "releases.staging.json")
    $n2 = Fetch-Net $u2 "$Work\net-hop2.json"; $c2 = Fetch-Curl $u2 "$Work\curl-hop2.json" "T3-curl-hop2"
    $hop2Ok = ((Sha "$Work\net-hop2.json") -ceq $want2) -and ((Sha "$Work\curl-hop2.json") -ceq $want2)
    $hop2Said = "same SHA-256 (.NET, curl): $hop2Ok ($n2; $c2)"
  } else {
    $n2 = Fetch-Net $u2 "$Work\net-hop2.json"; $c2 = Fetch-Curl $u2 "$Work\curl-hop2.json" "T3-curl-hop2"
    $hop2Ok = ($n2 -match "404") -and ($c2 -match "http 404")
    $hop2Said = "404 as there is no fix (.NET, curl): $hop2Ok ($n2; $c2)"
  }
  $routeOk = $loopOnly -and $net1 -and $curl1 -and $hop2Ok -and (Wait-Log ([regex]::Escape("https GET $Prefix/comma/electron/staging/win32/releases.staging.json 200")) 5)
  $routeDetail = "hop 1 same SHA-256 as the artifact: .NET $net1 ($n1), curl.exe Schannel with revocation $curl1 ($c1); hop 2 $hop2Said; "
  if ($BreakRoute) {
    Verdict "T3" "twohopbreak: a served feed that is not the package's bytes is not taken as the route" (-not $routeOk) $routeDetail
    Verdict "T3" "twohopbreak: nothing was installed" (-not (Test-Path -LiteralPath $InstallRoot))
    # (a stop that counts: reached here, and both said so)
    $script:BreakStopped = (-not $routeOk) -and -not (Test-Path -LiteralPath $InstallRoot)
    $script:Stopped = $true
    throw "twohopbreak: stopped before the released app is installed, as it must"
  }
  Verdict "T3" "$RelHost resolves to loopback only and serves both feeds' exact bytes over a trusted TLS" $routeOk "$($routeDetail)addresses $($addrs -join ',')"
  if (-not $routeOk) { throw "the loopback route is not shown: the released app is not started" }
  $script:LogMark = @(Log-Lines).Count

  # ---- T4. The released Electron app, as a person has it ----------------------------------------------------------
  Section "T4. the released app"
  if (Test-Path -LiteralPath $InstallRoot) { throw "$InstallRoot exists before the drill: not a fresh runner" }
  $Summary["old_setup"] = [ordered]@{ file = (Split-Path -Leaf $OldSetup); sha256 = (Get-FileHash -LiteralPath $OldSetup -Algorithm SHA256).Hash }
  $si = Run-Bounded "T4-setup" $OldSetup @("--silent") 600
  Verdict "T4" "the released Setup.exe --silent exits 0" ($si.Code -eq 0) "exit $($si.Code), $($si.Ms) ms; $($Summary['old_setup'] | ConvertTo-Json -Compress)"
  Start-Sleep -Seconds 10
  foreach ($p in Install-Procs) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 3
  Verdict "T4" "the released app $OldVersion is installed" ((Sq-Version) -ceq $OldVersion) "version '$(Sq-Version)'"
  foreach ($mode in @("write", "verify")) {
    $res = Join-Path $Work "seed-$mode.json"
    $e = Run-Bounded "T4-electron-$mode" $ElectronExe @($SeedBundle) 180 @{ DRILL_MODE = $mode; DRILL_USER_DATA = $ElectronData; DRILL_RESULT = $res; ELECTRON_RUN_AS_NODE = $null }
    $j = if (Test-Path -LiteralPath $res) { Get-Content -Raw -LiteralPath $res | ConvertFrom-Json } else { $null }
    Verdict "T4" "Electron's SecureSessionStore ($mode) reads back the made-up account" ($e.Code -eq 0 -and $j -and $j.ok -eq $true) $(if ($j) { $j | ConvertTo-Json -Compress } else { "exit $($e.Code)" })
  }
  # (the connectors' device id, as connector-runtime writes it, and a real Drive node: the bundled synch, offline,
  # publishing a folder with one known file, its daemon left running as the Electron app leaves it)
  New-Item -ItemType Directory -Force -Path (Join-Path $ElectronData "connectors\$WsDir") | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $ElectronData "connectors\$WsDir\device.json"), "{`"deviceId`":`"dev-drill`"}`n")
  $SyOld = Join-Path $ElectronData "synchronicity"
  $DriveSrc = Join-Path $Work "drive-source"
  New-Item -ItemType Directory -Force -Path $DriveSrc | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $DriveSrc "known.txt"), "drill known file`n")
  $syOk = $true; $i = 0
  foreach ($a in @(@("init"), @("daemon", "start", "--offline"), @("source", "add", "drive", $DriveSrc), @("source", "scan", "drive"))) {
    $i++
    $r = Run-Bounded "T4-synch-$i-$($a[0])" $Synch (@("--data-dir", $SyOld) + $a) 60
    if ($r.Code -ne 0) { $syOk = $false }
  }
  $idOld = Run-Bounded "T4-synch-id" $Synch @("--data-dir", $SyOld, "id") 30
  $script:OriginOld = (($idOld.Out -split "`r?`n" | Where-Object { $_ -match '^origin:|\(active\)' } | ForEach-Object { $_.Trim() }) -join " / ")
  Verdict "T4" "a real Drive node runs for the Electron app, publishing known.txt; the device id written" ($syOk -and $idOld.Code -eq 0 -and [bool]$script:OriginOld) "origin '$script:OriginOld'"
  $Summary["shortcuts_after_setup"] = Shortcuts
  # (a made-up browser partition file under the host folder, without the canary: it must never reach the upload)
  New-Item -ItemType Directory -Force -Path (Join-Path $PionData "host\browser-partitions\drill0000") | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $PionData "host\browser-partitions\drill0000\drill-partition-sentinel.txt"), "made-up partition data`n")

  # ---- T5. Hop 1: the released app finds, downloads and applies the transition package ----------------------------
  Section "T5. hop 1"
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = Join-Path $InstallRoot $ExeName
  $psi.UseShellExecute = $false
  # (no override of any kind: none of the names the Electron app reads for its update URL is set)
  foreach ($k in @("COMMA_UPDATE_URL", "COMMA_R2_PUBLIC_BASE_URL", "CLOUDFLARE_R2_PUBLIC_BASE_URL", "COMMA_API_BASE_URL")) { $null = $psi.Environment.Remove($k) }
  $Hop1Scheme = "https"
  if ($Hop1Override) { $psi.Environment["COMMA_UPDATE_URL"] = "http://127.0.0.1:18080$Prefix/comma/electron/staging/win32/"; $Hop1Scheme = "http" }
  $Summary["hop1_address"] = $(if ($Hop1Override) { "COMMA_UPDATE_URL (loopback http)" } else { "its own, unchanged" })
  $Hops.hop1.address = $(if ($Hop1Override) { "overridden: COMMA_UPDATE_URL, loopback http" } else { "its own https address, unchanged" })
  $Hops.hop1.before = Sq-Version
  $null = [System.Diagnostics.Process]::Start($psi)
  $asked = Wait-Log ([regex]::Escape("$Hop1Scheme GET $Prefix/comma/electron/staging/win32/releases.staging.json 200")) 300
  Verdict "T5" "the released app asks $($Summary['hop1_address']) update URL, served on loopback" $asked "after $([int]$sw.Elapsed.TotalSeconds) s; Velopack's warnings and errors: $((Velopack-Errors) -join ' || ')"
  if (-not $asked) { throw "the released app never asked the loopback feed (see Velopack's lines above: TLS?)" }
  $Got = Join-Path $InstallRoot "packages\$($Trans.file)"
  $d = (Get-Date).AddSeconds(600)
  while ((Get-Date) -lt $d -and -not ((Test-Path -LiteralPath $Got) -and (Get-Item -LiteralPath $Got).Length -eq $Trans.size)) { Start-Sleep -Seconds 2 }
  Start-Sleep -Seconds 3
  $gotSha = if (Test-Path -LiteralPath $Got) { (Get-FileHash -LiteralPath $Got -Algorithm SHA256).Hash } else { "" }
  Verdict "T5" "it downloads the transition package, its feed's SHA-256" ($gotSha -ieq $Trans.sha256) "after $([int]$sw.Elapsed.TotalSeconds) s: $gotSha"
  # (from here every 2 s: each process of the install folder and every synch, its start and when it is gone. The
  # Electron station's lock is never probed here: taking it even for a moment changes what a starting launcher sees;
  # whether the takeover found it held is the journal's programs.station_lock)
  $WatchStop = Join-Path $Work "watch.stop"
  $WatchLog = Join-Path $Logs "T5-process-watch.txt"
  $script:Watch = Start-ThreadJob -ArgumentList $InstallRoot, $WatchStop, $WatchLog -ScriptBlock {
    param($root, $stop, $log)
    $t0 = Get-Date; $live = @{}
    while (-not (Test-Path -LiteralPath $stop) -and ((Get-Date) - $t0).TotalSeconds -lt 600) {
      $now = Get-Date; $s = [int]($now - $t0).TotalSeconds
      # (a query that fails is a gap in the watch, said as one: the last set is kept, nothing is called gone)
      try { $all = @(Get-CimInstance Win32_Process -ErrorAction Stop) } catch { Add-Content -LiteralPath $log -Value "+$s s gap: the process query failed: $($_.Exception.Message)"; Start-Sleep -Seconds 2; continue }
      $ps = @($all | Where-Object { $_.ExecutablePath -and ($_.ExecutablePath.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) -or $_.Name -ieq "synch.exe") })
      $ids = @{}
      foreach ($p in $ps) {
        $ids[[int]$p.ProcessId] = $true
        if (-not $live.ContainsKey([int]$p.ProcessId)) { $live[[int]$p.ProcessId] = $p.ExecutablePath; Add-Content -LiteralPath $log -Value "+$s s up $($p.ProcessId) (parent $($p.ParentProcessId), started $($p.CreationDate.ToString('HH:mm:ss.fff'))) $($p.CommandLine)" }
      }
      foreach ($id in @($live.Keys)) { if (-not $ids.ContainsKey($id)) { Add-Content -LiteralPath $log -Value "+$s s gone $id $($live[$id])"; $live.Remove($id) } }
      Start-Sleep -Seconds 2
    }
  }
  # (the journal observed from before the restart, read with every sharing (or as Get-Content in twohopplain): each
  # distinct content with the UTC time it was seen, so every timing is taken against the restart's own timestamp)
  $Journal = Join-Path $PionData "electron-handoff.json"
  $JournalLog = Join-Path $Work "journal-observed.txt"
  $script:JournalWatch = Start-ThreadJob -ArgumentList $Journal, $WatchStop, $JournalLog, ([bool]$PlainJournalRead) -ScriptBlock {
    param($path, $stop, $log, $plain)
    $t0 = Get-Date; $seen = ""
    # (the reading this observer really uses, said first: a value passed in wrong would show here)
    Add-Content -LiteralPath $log -Value "# mode $(if ($plain -is [bool] -and $plain) { 'plain: Get-Content' } elseif ($plain -is [bool]) { 'shared: ReadWrite|Delete' } else { "unknown: $($plain.GetType().Name) '$plain'" })"
    while (-not (Test-Path -LiteralPath $stop) -and ((Get-Date) - $t0).TotalSeconds -lt 900) {
      $raw = ""
      if (Test-Path -LiteralPath $path) {
        try {
          if ($plain) { $raw = Get-Content -Raw -LiteralPath $path }
          else { $fs = [System.IO.File]::Open($path, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete); try { $raw = [System.IO.StreamReader]::new($fs).ReadToEnd() } finally { $fs.Dispose() } }
        } catch { $raw = "" }
      }
      if ($raw -and $raw.Trim() -cne $seen) { $seen = $raw.Trim(); Add-Content -LiteralPath $log -Value "$([DateTime]::UtcNow.ToString('o')) $seen" }
      Start-Sleep -Milliseconds 250
    }
  }
  Add-Content -LiteralPath $WatchLog -Value "watch from $((Get-Date).ToString('HH:mm:ss.fff')); the old app closed next"
  # (it offers a restart a person would click; the drill ends it and starts it again, as the next day)
  foreach ($p in Install-Procs) { $null = $p.CloseMainWindow() }
  Start-Sleep -Seconds 10
  foreach ($p in Install-Procs) { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
  Start-Sleep -Seconds 2
  $Hop1At = Get-Date
  Add-Content -LiteralPath $WatchLog -Value "hop 1 restart (the stub started) at $($Hop1At.ToString('HH:mm:ss.fff'))"
  $null = Run-Bounded "T5-stub-start" (Join-Path $InstallRoot $ExeName) @() 20
  $Hops.hop1.applied = Wait-Sq $Trans.version 180
  $Hops.hop1.after = Sq-Version
  Verdict "T5" "current\sq.version becomes $($Trans.version) within 180 s" $Hops.hop1.applied "now '$(Sq-Version)'"
  Verdict "T5" "Velopack's log says $($Trans.version) applied successfully" (Velopack-Says ("Package version " + [regex]::Escape($Trans.version) + " applied successfully") 30) "warnings and errors: $((Velopack-Errors) -join ' || ')"

  # ---- T6. The takeover -------------------------------------------------------------------------------------------
  Section "T6. takeover"
  # (the observer's record, read once it holds a settled journal or 300 s after the restart: every time below is the
  # restart's own timestamp to when the observer saw it, unrounded until shown)
  $restartUtc = $Hop1At.ToUniversalTime()
  $Obs = {
    @(if (Test-Path -LiteralPath $JournalLog) { foreach ($l in (Read-Shared $JournalLog) -split "`r?`n") { if ($l -and -not $l.StartsWith("#")) { $ts, $raw = $l -split " ", 2; $j = $null; try { $j = $raw | ConvertFrom-Json } catch { }; [pscustomobject]@{ t = ([DateTime]::Parse($ts, $null, [System.Globalization.DateTimeStyles]::RoundtripKind) - $restartUtc).TotalSeconds; raw = $raw; j = $j } } } })
  }
  $Ok = { param($x) $x.j -and "$($x.j.login.state)" -ceq "imported" -and "$($x.j.dirs.state)" -ceq "committed" }
  $Terminal = { param($x) $x.j -and "$($x.j.login.state)" -cne "pending" -and "$($x.j.dirs.state)" -cin @("committed", "conflict", "halted") }
  # (one rule for every time limit: 0 <= elapsed <= limit; what was seen before the restart is kept, never judged)
  $Within = { param($t, $limit) $t -ge 0 -and $t -le $limit }
  Verdict "T6" "the time rule itself: -0.1 s and 30.4 s are out, 0 s and 30.0 s are in, for a 30 s limit" (-not (& $Within -0.1 30.0) -and (& $Within 0.0 30.0) -and (& $Within 30.0 30.0) -and -not (& $Within 30.4 30.0))
  while (((Get-Date).ToUniversalTime() - $restartUtc).TotalSeconds -lt 300 -and -not @(& $Obs | Where-Object { $_.t -ge 0 -and (& $Terminal $_) }).Count) { Start-Sleep -Seconds 1 }
  $seenAll = @(& $Obs)
  $trail = @($seenAll | ForEach-Object { "+$('{0:0.0}' -f $_.t) s $($_.raw)" })
  [System.IO.File]::WriteAllText((Join-Path $Logs "T6-journal-trail.txt"), ($trail -join "`n"))
  $Summary["journal_trail"] = $trail
  $after = @($seenAll | Where-Object { $_.t -ge 0 })
  $at90 = @($after | Where-Object { & $Within $_.t 90.0 } | Select-Object -Last 1)
  $okAt = @($after | Where-Object { & $Ok $_ } | Select-Object -First 1)
  $endAt = @($after | Where-Object { & $Terminal $_ } | Select-Object -First 1)
  $Summary["journal_read_mode"] = @(if (Test-Path -LiteralPath $JournalLog) { (Read-Shared $JournalLog) -split "`r?`n" | Where-Object { $_.StartsWith("# mode") } })
  $Summary["takeover_settled_s"] = $(if ($okAt.Count) { [math]::Round($okAt[0].t, 1) } elseif ($endAt.Count) { "never imported+committed; ended $($endAt[0].j.dirs.state) at $([math]::Round($endAt[0].t, 1))" } else { "not within 300 s" })
  Verdict "T6" "the transition build took the Electron app's sign-in over within 90 s of the restart (electron-handoff.json: login imported)" ($at90.Count -and "$($at90[0].j.login.state)" -ceq "imported") "read $($Summary['journal_read_mode'] -join ' '); as seen by 90 s: $(if ($at90.Count) { $at90[0].raw } else { 'nothing seen' }); trail: $($trail -join ' || ')"
  Verdict "T6" "the takeover succeeds (login imported, folders committed) within 30 s of the restart" ($okAt.Count -and (& $Within $okAt[0].t 30.0)) "$($Summary['takeover_settled_s'])$(if ($endAt.Count) { "; first ended state $($endAt[0].j.dirs.state) ($($endAt[0].j.dirs.reason)) at $('{0:0.0}' -f $endAt[0].t) s" })"
  # (no sync point of the takeover's test hooks is left anywhere in either data folder)
  $hooks = @(); $hookErr = ""
  try { $hooks = @(foreach ($dir in @($PionData, $ElectronData)) { if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Recurse -Force -ErrorAction Stop | Where-Object { $_.Name -cin @("main", "go-main", "paused", "go", "renamed", "go-commit") } | ForEach-Object FullName } }) } catch { $hookErr = $_.Exception.Message }
  $hookEnv = @(Get-ChildItem Env: | Where-Object { $_.Name -like "COMMA_HANDOFF*" } | ForEach-Object Name)
  Verdict "T6" "no takeover test hook in play: no sync-point file in either data folder, no COMMA_HANDOFF_* variable" (-not $hookErr -and $hooks.Count -eq 0 -and $hookEnv.Count -eq 0) $(if ($hookErr) { "not verified: the folders could not all be listed: $hookErr" } else { "files: $($hooks -join ', '); variables: $($hookEnv -join ', ')" })
  $Vault = Join-Path $PionData "comma.bearer-vault.secret"
  function Vault-Holds() {
    if (-not (Test-Path -LiteralPath $Vault)) { return $false }
    try {
      Add-Type -AssemblyName System.Security
      $t = [System.Text.Encoding]::UTF8.GetString([System.Security.Cryptography.ProtectedData]::Unprotect((Read-SharedBytes $Vault), [System.Text.Encoding]::ASCII.GetBytes("surf.comma.desktop.secret.v1"), [System.Security.Cryptography.DataProtectionScope]::CurrentUser))
      return ($t -cmatch ('"bearer"\s*:\s*"tok-' + $Canary + '-drill-0001"')) -and ($t -cmatch '"email"\s*:\s*"lin@example\.com"')
    } catch { return $false }
  }
  Verdict "T6" "the vault opens and holds the made-up account" (Vault-Holds)
  Check-Device "T6"
  Check-Drive "T6"
  Check-Shortcuts "T6"
  Check-Station "T6" $Hop1At

  # ---- T7. Hop 2: the transition build finds the fix at its own feed and applies it at its next start --------------
  Section "T7. hop 2"
  $asked2 = Wait-Log ([regex]::Escape("https GET $Prefix/comma/pion/staging-inherit/win-x64/releases.staging.json ")) 300
  # (when the transition build first asked, by the server's own clock, from the restart: red past 30 s)
  $firstAsk = @(Log-Lines | Select-Object -Skip $script:LogMark | Where-Object { $_ -cmatch [regex]::Escape("https GET $Prefix/comma/pion/staging-inherit/win-x64/releases.staging.json ") } | Select-Object -First 1)
  $askS = if ($firstAsk.Count) { ([DateTimeOffset]::Parse(($firstAsk[0] -split " ", 2)[0]).UtcDateTime - $Hop1At.ToUniversalTime()).TotalSeconds } else { $null }
  $Summary["first_update_check_s"] = $(if ($null -ne $askS) { [math]::Round($askS, 1) } else { "never" })
  Verdict "T7" "the transition build asks its own feed, served on loopback" $asked2 "first asked $($Summary['first_update_check_s']) s after the restart (server clock)"
  Verdict "T7" "the transition build first asks for updates within 30 s of the restart" ($null -ne $askS -and (& $Within $askS 30.0)) "$($Summary['first_update_check_s']) s"
  if ($FixPkg) {
    $Ledger = Join-Path $PionData "velopack-candidate.json"
    $lj = $null
    $d = (Get-Date).AddSeconds(600)
    while ((Get-Date) -lt $d) {
      if (Test-Path -LiteralPath $Ledger) { try { $lj = Read-Shared $Ledger | ConvertFrom-Json } catch { $lj = $null } }
      if ($lj -and "$($lj.state)" -ceq "ready") { break }
      Start-Sleep -Seconds 1
    }
    $got2 = Wait-Log ([regex]::Escape("https GET $Prefix/comma/pion/staging-inherit/win-x64/$($FixPkg.file) 200")) 5
    Verdict "T7" "it downloads the fix and its ledger says ready" ($got2 -and $lj -and "$($lj.state)" -ceq "ready") $(if ($lj) { $lj | ConvertTo-Json -Compress } else { "no ledger" })
    # (no button is clicked: the program is ended and started again, and its start hands the ready fix to Update.exe)
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -ieq (Join-Path $InstallRoot "current\$ExeName") })) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
    $Hops.hop2.before = Sq-Version
    $Hop2At = Get-Date
    $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
    $Hops.hop2.applied = Wait-Sq $FixPkg.version 240
    $Hops.hop2.after = Sq-Version
    Verdict "T7" "current\sq.version becomes $($FixPkg.version) within 240 s" $Hops.hop2.applied "now '$(Sq-Version)'"
    Verdict "T7" "Velopack's log says $($FixPkg.version) applied successfully" (Velopack-Says ("Package version " + [regex]::Escape($FixPkg.version) + " applied successfully") 60) "warnings and errors: $((Velopack-Errors) -join ' || ')"
    $run = $null
    $d = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $d) {
      $rf = Join-Path $PionData "running.json"
      if (Test-Path -LiteralPath $rf) { try { $run = Read-Shared $rf | ConvertFrom-Json } catch { $run = $null } }
      if ($run -and "$($run.sqVersion)" -ceq $FixPkg.version -and (Get-Process -Id $run.pid -ErrorAction SilentlyContinue)) { break }
      Start-Sleep -Milliseconds 500
    }
    Verdict "T7" "the fix runs from current\ with the same data folder (running.json)" ($run -and "$($run.sqVersion)" -ceq $FixPkg.version -and "$($run.exe)" -ieq (Join-Path $InstallRoot "current\$ExeName")) $(if ($run) { $run | ConvertTo-Json -Compress } else { "" })
    Verdict "T7" "the vault still opens and holds the account after the fix" (Vault-Holds)
    Check-Device "T7"
    Check-Drive "T7"
    Check-Shortcuts "T7"
    Check-Station "T7" $Hop2At
    # (the final version told the same by the install, the running process and the build itself)
    $bj = Join-Path $InstallRoot "current\resources\build.json"
    $built = if (Test-Path -LiteralPath $bj) { try { (Read-Shared $bj | ConvertFrom-Json).version } catch { "" } } else { "" }
    # (the process by its own path, not by what running.json says of itself: the install's main program)
    $live = if ($run) { Get-Process -Id $run.pid -ErrorAction SilentlyContinue } else { $null }
    $FinalOnline = $run -and "$($run.sqVersion)" -ceq $FixPkg.version -and $live -and $live.Path -and ([System.IO.Path]::GetFullPath($live.Path) -ieq [System.IO.Path]::GetFullPath((Join-Path $InstallRoot "current\$ExeName")))
    Verdict "T7" "the final version is identifiable: sq.version, running.json and build.json all say $($FixPkg.version), its process running" ($FinalOnline -and (Sq-Version) -ceq $FixPkg.version -and $built -ceq $FixPkg.version) "sq.version '$(Sq-Version)', running.json '$(if ($run) { $run.sqVersion })', build.json '$built'"
  } else {
    $Hops.hop2.address = "its own https address, unchanged: route only"
    Verdict "T7" "hop 2 not applied: no fix package was given" $true "the route and trust for it are shown above"
    $script:RouteOnlyReached = $asked2
  }
  $Summary["requests"] = @(if (Test-Path -LiteralPath $SrvLog) { Get-Content -LiteralPath $SrvLog | ForEach-Object { ($_ -split " ", 2)[1] } })
} catch {
  if (-not $script:Stopped) { Verdict "drill" "ran to its end" $false $_.Exception.Message }
} finally {
  Section "end"
  # (the machine put back first: the hosts file and the throwaway root, whatever else fails after)
  try { if ($null -ne $HostsBefore) { [System.IO.File]::WriteAllText($Hosts, $HostsBefore); $null = & ipconfig /flushdns } } catch { Verdict "end" "the hosts file is put back" $false $_.Exception.Message }
  try { if ($RootCa) { $store = [System.Security.Cryptography.X509Certificates.X509Store]::new("Root", "LocalMachine"); $store.Open("ReadWrite"); $store.Remove($RootCa); $store.Close() } } catch { Verdict "end" "the throwaway root is removed" $false $_.Exception.Message }
  [System.IO.File]::WriteAllText((Join-Path $Work "watch.stop"), "stop")
  foreach ($jb in @($script:Watch, $script:JournalWatch)) { if ($jb) { $null = Wait-Job $jb -Timeout 15; Remove-Job $jb -Force -ErrorAction SilentlyContinue } }
  # (only logs and named diagnostic files: the host folder also holds the in-app browser's partitions, never taken)
  try {
    Copy-Shared (Join-Path $InstallRoot "logs") (Join-Path $Logs "pion-install-logs") "*.log"
    Copy-Shared (Join-Path $PionData "logs") (Join-Path $Logs "pion-data-logs") "*.log"
    Copy-Shared (Join-Path $PionData "host\logs") (Join-Path $Logs "pion-host-logs") "*.log"
    Copy-Shared (Join-Path $PionData "station\run") (Join-Path $Logs "pion-station-run") "station.json"
    if (Test-Path -LiteralPath (Join-Path $Work "journal-observed.txt")) { Copy-Shared $Work (Join-Path $Logs "journal") "journal-observed.txt" }
  } catch { Verdict "end" "the program's logs are collected" $false $_.Exception.Message }
  $sentinel = @(Get-ChildItem -LiteralPath $Logs -Recurse -File -Filter "drill-partition-sentinel.txt" -ErrorAction SilentlyContinue)
  Verdict "end" "no browser partition file is among what is uploaded" ($sentinel.Count -eq 0) (($sentinel | ForEach-Object FullName) -join ", ")
  # (ended and waited for: the server's redirected output and the program's files are let go before they are read)
  $ending = @(Install-Procs) + @(if ($Srv) { $Srv })
  foreach ($p in $ending) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  foreach ($p in $ending) { try { $null = $p.WaitForExit(15000) } catch { } }
  foreach ($l in Velopack-Logs) { Copy-Item -LiteralPath $l.FullName -Destination (Join-Path $Logs "velopack-$($l.Name)") -Force -ErrorAction SilentlyContinue }
  foreach ($d in @((Join-Path $ElectronData "logs"))) { if (Test-Path -LiteralPath $d) { Copy-Item -Recurse -Force -LiteralPath $d -Destination (Join-Path $Logs "electron-logs") -ErrorAction SilentlyContinue } }
  foreach ($jf in @("electron-handoff.json", "velopack-candidate.json", "running.json")) { $s = Join-Path $PionData $jf; if (Test-Path -LiteralPath $s) { Copy-Item -LiteralPath $s -Destination (Join-Path $Logs $jf) -Force } }
  # (every file read whole; one that cannot be read is a failure as a leak is: neither is uploaded)
  $unread = @(); $leaks = @()
  foreach ($lf in Get-ChildItem -LiteralPath $Logs -Recurse -File) {
    try { if ([System.IO.File]::ReadAllText($lf.FullName) -cmatch $Canary) { $leaks += $lf } } catch { $unread += $lf.FullName.Substring($Logs.Length) }
  }
  Verdict "5" "every log file reads" ($unread.Count -eq 0) ($unread -join ", ")
  Verdict "5" "no log holds the canary" ($leaks.Count -eq 0) (($leaks | ForEach-Object { $_.FullName.Substring($Logs.Length) }) -join ", ")
  foreach ($lf in $leaks) { [System.IO.File]::WriteAllText($lf.FullName, (Redact ([System.IO.File]::ReadAllText($lf.FullName)))) }
  # (the upload's gate: written only when every file read and none held the canary)
  if ($unread.Count -eq 0 -and $leaks.Count -eq 0) { [System.IO.File]::WriteAllText((Join-Path $Work "scan-ok"), "ok`n") }
  $Summary["results"] = $Results
  $Summary["failed"] = @($Results | Where-Object { -not $_.ok }).Count
  # (what was drilled, read at a glance: "all the way" only when both hops were applied, the final version runs and
  # nothing failed; without a fix package, hop 2 is its route only)
  $Summary["hops"] = $Hops
  # (any failure first; a negative case counts only when it reached its stop and that stop held)
  $Summary["outcome"] = if ($Summary["failed"] -gt 0 -or $Fault) { "NOT PASSED" }
    elseif ($BreakRoute) { if ($script:BreakStopped) { "twohopbreak: the route check stopped a wrong feed before anything was installed" } else { "NOT PASSED" } }
    elseif (-not $FixPkg) { if ($script:RouteOnlyReached) { "NOT the two hops: hop 2 shows its route only (no fix package)" } else { "NOT PASSED" } }
    elseif ($Hops.hop1.applied -and $Hops.hop2.applied -and $FinalOnline) { "ALL THE WAY: PASSED (both hops applied, the final version running)" }
    else { "NOT PASSED" }
  # (said as it is: hop 1 over the released app's real address and real certificate is not what an override shows)
  $Summary["not_shown"] = @(
    $(if ($Hop1Override) { "hop 1 over the released app's own https address and the release host's real certificate (its address was overridden)" })
    "the released app's local service (station launcher, Node) running while it is replaced: offline with a made-up account it starts none, so that timing is shown only on a person's machine"
  ) | Where-Object { $_ }
  Write-Host ""
  Say "outcome: $($Summary['outcome'])"
  foreach ($n in $Summary["not_shown"]) { Say "not shown: $n" }
  Say "takeover settled: $($Summary['takeover_settled_s']) s; first update check: $($Summary['first_update_check_s']) s"
  foreach ($h in $Hops.Keys) { Say "$($h): run $($Hops[$h].run), package $($Hops[$h].version), address $($Hops[$h].address), before '$($Hops[$h].before)', after '$($Hops[$h].after)', applied $($Hops[$h].applied)" }
  [System.IO.File]::WriteAllText((Join-Path $Logs "drill-summary.json"), (Redact ($Summary | ConvertTo-Json -Depth 6)))
  if ($env:GITHUB_STEP_SUMMARY) {
    $md = @("## Windows two-hop drill", "", "**$($Summary['outcome'])**", "") + @($Summary["not_shown"] | ForEach-Object { "Not shown: $_." }) + @("Takeover settled $($Summary['takeover_settled_s']) s after the restart; first update check $($Summary['first_update_check_s']) s after it (red past 30 s).", "") + @( "| hop | packaging run | package version | address | version before | version after | applied |", "|---|---|---|---|---|---|---|")
    foreach ($h in $Hops.Keys) { $x = $Hops[$h]; $md += "| $h | $(if ($x.run) { $x.run } else { 'none' }) | $(if ($x.version) { $x.version } else { 'none' }) | $($x.address) | $($x.before) | $($x.after) | $($x.applied) |" }
    $md += @("", "| step | check | result | detail |", "|---|---|---|---|")
    foreach ($r in $Results) { $md += "| $($r.step) | $($r.check.Replace('|', '\|')) | $(if ($r.ok) { 'PASS' } else { '**FAIL**' }) | $($r.detail.Replace('|', '\|').Replace("`n", ' ')) |" }
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value (Redact ($md -join "`n"))
  }
}
$failed = @($Results | Where-Object { -not $_.ok }).Count
Write-Host ""
Write-Host "two-hop drill: $($Results.Count - $failed)/$($Results.Count) checks passed"
if ($failed -gt 0) { exit 1 }
