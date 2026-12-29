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
#     [-Fix <dir>] [-Channel staging|prod]
#
# -Channel (default staging): the Electron app and feeds drilled, staging's or production's (Channel-Paths: the app id,
# program, data folders, API name, feed file and the release host's paths).
# Without -Fix, hop 2 is only asked (the transition build must ask its feed through the loopback route and get the
# server's 404). Runs as the runner's user, an administrator (hosts file, LocalMachine\Root, firewall rules).
param(
  [Parameter(Mandatory = $true)][string]$Work,
  [string]$ElectronExe = "",
  [string]$SeedBundle = "",
  [Parameter(Mandatory = $true)][string]$OldSetup,
  [Parameter(Mandatory = $true)][string]$OldVersion,
  [Parameter(Mandatory = $true)][string]$FeedBase,
  [string]$Transition = "",
  [string]$Fix = "",
  # (twohoph2 with a third package: after the failed swap, a newer package than the fix appears in the feed)
  [string]$Third = "",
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
  [switch]$PlainJournalRead,
  # (twohophold: a file in the Electron app's synchronicity folder held open without delete sharing from just before
  # hop 1's restart for this many seconds, as a scanner or a process still ending holds one: the folder cannot be
  # renamed meanwhile, and the takeover must finish in the same process once it is let go)
  [int]$HoldSeconds = 0,
  # (twohoph1 / twohoph2: hop 2 under a fault, hop2-faults.ps1: the old process does not end, or the swap cannot happen)
  [ValidateSet("", "H1", "H2")][string]$Hop2Fault = "",
  # (twohophand: the fix package is never served (its feed 404, as the real inherit feed before a release): after the
  # takeover, the transition build is quit as a person quits it, `Update.exe apply --norestart --package <fix nupkg>`
  # is run by hand, the app started from the Desktop shortcut, and then the way back, the transition package applied
  # the same way. -HandV4: the fix carries the connection file's Electron name, so a leftover of either name is retired)
  [switch]$HandApply,
  [switch]$HandV4,
  # (twohopqc: once the final version runs, its Quick Chat opened on this runner without a graphics card,
  # quickchat-probe.ps1: e1 open 300 s then Esc, e2 open 10 s then Esc; every window must keep taking messages)
  [switch]$QuickChat,
  # (twohoppa: once the final version runs, its Point to Ask hotkeys are exercised on this runner with real Win32
  # keyboard input and RegisterHotKey contention, pointask-probe.ps1: default Ctrl+Alt+Space + Esc, occupied
  # Ctrl+Shift+J failure log + Ctrl+Alt+Space rollback, and single Alt+Q record + persist + trigger + Esc)
  [switch]$PointAsk,
  # (restart-now: hop 2 by the running app's own "Restart now" button, restart-now.ps1: the button invoked through UI
  # Automation, the app never ended or started by the drill)
  [switch]$RestartNow,
  # (unified: after hop 2, the bridge build's own hop to Invar's updater and its faults, unified-hop.ps1: -Fix is the
  # bridge, -Third the build after it)
  [switch]$Unified,
  # (realhop: the released app as it is on a person's machine, nothing overridden or served here: no package read, no
  # outbound block, no hosts entry, no root, no loopback feed. Hop 1 is whatever its own address offers, waited for up
  # to -RealWaitSeconds; when that is a Pion build, T6 and hop 2 from the Pion build's own address follow, else the
  # drill ends after hop 1 (a dry run before a release: an Electron version))
  [switch]$Real,
  # (the steps whose build logs its cache, "cache: on the device" (comma_host's cache_said), e.g. T6,T7, or none: that
  # line must come within 60 s of its launch; a step not named is only looked at for the fallback lines. Not given:
  # T7, but for the production builds released before the line (settings-check.ps1 Cache-LogRequired))
  [ValidateSet("T6", "T7", "none")][string[]]$RequireCacheLog = @(),
  [int]$RealWaitSeconds = 1800,
  # (realhop: the whole drill's limit from its start; every realhop wait ends by it, less 3 minutes kept for the end's
  # log collection, so a run that does not finish still says what it saw and uploads its logs)
  [int]$RealCapMinutes = 25,
  # (realhop after a release: the packages that went out, "<bridge version>,<bridge sha256>,<follow-up version>,<follow-up
  # sha256>": hop 1 must bring exactly the bridge, hop 2 exactly the follow-up; any other newer package is a failure)
  [string]$RealExpect = "",
  # (realhop run on its own after a publish: hop 2 may also bring a follow-up strictly newer than -RealExpect's when the
  # public follow-up feed, read at that moment, holds exactly that Full package and SHA-256 (a publish while the drill
  # ran). Never given by hand: a run by hand keeps hop 2 exactly -RealExpect's)
  [switch]$AllowVerifiedFeedAdvance,
  # (twohoplent: the API's name on loopback too, the drill's server answering it as the API answers the made-up account,
  # and the accounts the Workspace lent the Electron app's station seeded where that station keeps them: once the
  # transition build has taken over and connected this computer, its station must find them for that Workspace
  # (GET /local/accounts). Red when the connection file is not named as the Electron app names it: the station keeps
  # the lent accounts under that name. Hop 1 uses -Hop1Override so the released Electron app reaches the loopback feed;
  # the transition build's API and hop 2 addresses are never overridden)
  [switch]$Lent,
  # (twohoprest: after the twohoplent checks, the app left alone this many minutes, its memory/CPU/VQ read every 30 s)
  [int]$RestMinutes = 0,
  [ValidateSet("staging", "prod")][string]$Channel = "staging"
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
$script:RealHop1Only = $false
$script:RelHost = ""
$script:FullNupkgRegex = '-(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)(?:-[a-z]+)?-full\.nupkg$'
$script:PionVersionRegex = '^2\.0\.0-pion\.([1-9][0-9]*)$'
$script:RealExpectVersionRegex = '^2\.0\.0-pion\.[1-9][0-9]*$'
$RealDeadline = (Get-Date).AddMinutes($RealCapMinutes).AddMinutes(-3)
$Expect = $null
if (-not $Real -and (-not $ElectronExe -or -not $SeedBundle)) {
  throw "A signed-in drill needs both -ElectronExe and -SeedBundle"
}
if ($RestMinutes -lt 0) {
  throw "-RestMinutes must be >= 0 (got $RestMinutes)"
}
if ($Real -and ($RealCapMinutes -lt 5 -or $RealCapMinutes -gt 45)) {
  throw "realhop -RealCapMinutes must be between 5 and 45 (got $RealCapMinutes)"
}
if ($AllowVerifiedFeedAdvance -and -not $Real) {
  throw "-AllowVerifiedFeedAdvance is for realhop only"
}
if ($Real -and $Hop1Override) {
  throw "realhop cannot use -Hop1Override (realhop must use the released app's real public address)"
}
if (-not $Real -and -not $BreakRoute -and -not $Fault -and -not $Hop1Override) {
  throw "loopback hop 1 requires -Hop1Override (the released Electron app's Velopack trusts only its bundled roots and rejects the loopback CA with UnknownIssuer)"
}
if (($QuickChat -or $PointAsk -or $HandApply -or $Hop2Fault -or $RestartNow) -and -not $Fix) {
  throw "scenario requires -Fix (twohopqc, twohoppa, twohophand, twohoph1, twohoph2, restart-now cannot run route-only without a fix package)"
}
if ($PointAsk -and ($QuickChat -or $HandApply -or $Hop2Fault -or $Lent -or $Real -or $RestartNow -or $BreakRoute -or $Fault -or $RestMinutes -gt 0)) {
  throw "-PointAsk runs the Point to Ask hotkey probe on hop 2: not with -QuickChat, -HandApply, -Hop2Fault, -Lent, -Real, -RestartNow, -BreakRoute, -Fault or -RestMinutes"
}
if ($Unified -and (-not $Fix -or -not $Third)) {
  throw "-Unified requires -Fix (the bridge build) and -Third (the build after it, its artifact with unified\)"
}
if ($Unified -and ($HandApply -or $Hop2Fault -or $RestartNow -or $Lent -or $Real)) {
  throw "-Unified follows a plain hop 2: not with -HandApply, -Hop2Fault, -RestartNow, -Lent or -Real"
}
if ($RestartNow -and ($HandApply -or $Hop2Fault -or $Lent -or $Real)) {
  throw "-RestartNow applies hop 2 by the app's button: not with -HandApply, -Hop2Fault, -Lent or -Real"
}
if ($Real) {
  $e = @($RealExpect -split "," | ForEach-Object { $_.Trim() })
  if ($e.Count -ne 4 -or $e[0] -cnotmatch $script:RealExpectVersionRegex -or $e[2] -cnotmatch $script:RealExpectVersionRegex -or $e[1] -notmatch '^[0-9A-Fa-f]{64}$' -or $e[3] -notmatch '^[0-9A-Fa-f]{64}$') { throw "realhop needs -RealExpect '<bridge version>,<sha256>,<follow-up version>,<sha256>' (got '$RealExpect')" }
  $Expect = [pscustomobject]@{ v1 = $e[0]; s1 = $e[1]; v2 = $e[2]; s2 = $e[3] }
}
# (realhop: a wait of $Seconds, ended by the drill's limit if that comes first)
function Real-Until([int]$Seconds) { $d = (Get-Date).AddSeconds($Seconds); if ($d -gt $RealDeadline) { $RealDeadline } else { $d } }
# (realhop: the whole-request limit in seconds for one read, connect to last byte, given to Real-Get as curl's --max-time:
# what is left to the drill's limit, 1 to 300, never past the limit; 0 once less than a second is left, and the read is
# not made)
function Real-ReadCap() { $left = [int][math]::Floor(($RealDeadline - (Get-Date)).TotalSeconds); if ($left -lt 1) { 0 } else { [math]::Min(300, $left) } }
# (realhop: one public GET into $Out, ended after $Cap seconds whatever the pace: curl's --max-time bounds the whole
# transfer, while Invoke-WebRequest's -OperationTimeoutSeconds bounds only each pause between reads; throws on any failure)
function Real-Get([string]$Url, [string]$Out, [int]$Cap) {
  if ($Cap -lt 1) { throw "not read, the drill's limit has passed" }
  $curl = $(if ($IsWindows) { Join-Path $env:SystemRoot "System32\curl.exe" } else { "curl" })
  $err = & $curl -fsSL --proto "=https,http" --connect-timeout ([math]::Min(20, $Cap)) --max-time $Cap -H "Cache-Control: no-cache" -o $Out $Url 2>&1
  if ($LASTEXITCODE -ne 0) { Remove-Item -LiteralPath $Out -Force -ErrorAction SilentlyContinue; throw "GET $Url failed (curl $LASTEXITCODE): $err" }
}

New-Item -ItemType Directory -Force -Path $Work | Out-Null
$Work = (Resolve-Path $Work).Path
$Logs = Join-Path $Work "logs"
New-Item -ItemType Directory -Force -Path $Logs | Out-Null

# (what differs by channel: the Electron app's Velopack id and program, its data folder's name, the API's name, the feed
# file, the release host's paths of the Electron feed and the switched build's feed, and the full package's name)
function Channel-Paths([string]$Channel) {
  if ($Channel -cnotin @("staging", "prod")) { throw "-Channel must be staging or prod (got '$Channel')" }
  $prod = $Channel -ceq "prod"
  $id = $(if ($prod) { "surf.comma.desktop" } else { "surf.comma.desktop.staging" })
  [pscustomobject]@{
    AppId = $id
    ExeName = $(if ($prod) { "comma.exe" } else { "comma-staging.exe" })
    ElectronDir = $(if ($prod) { "@comma" } else { "@comma-staging" })
    ApiHost = $(if ($prod) { "salix.comma.surf" } else { "salix-staging.comma.surf" })
    FeedFile = "releases.$Channel.json"
    OldPath = "/comma/electron/$Channel/win32"
    InheritPath = "/comma/pion/$Channel-inherit/win-x64"
    NupkgPrefix = "$id-"
    NupkgSuffix = "-$Channel-full.nupkg"
  }
}
$Paths = Channel-Paths $Channel
$CacheLogNamed = $PSBoundParameters.ContainsKey("RequireCacheLog")
$AppId = $Paths.AppId
$ExeName = $Paths.ExeName
$FeedFile = $Paths.FeedFile
$OldPath = $Paths.OldPath
$InheritPath = $Paths.InheritPath
$InstallRoot = Join-Path $env:LOCALAPPDATA $AppId
$PionData = Join-Path $env:LOCALAPPDATA "Comma\$AppId\$Channel"
$ElectronData = Join-Path $env:APPDATA $Paths.ElectronDir
$RealLocal = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
# (spelled in two halves: this script's own words never hold it)
$Canary = "LEAK" + "CANARY"

. (Join-Path $PSScriptRoot "firewall.ps1")
. (Join-Path $PSScriptRoot "hop2-faults.ps1")
. (Join-Path $PSScriptRoot "restart-now.ps1")
. (Join-Path $PSScriptRoot "unified-hop.ps1")
. (Join-Path $PSScriptRoot "settings-check.ps1")
. (Join-Path $PSScriptRoot "core-check.ps1")
$Results = [System.Collections.Generic.List[object]]::new()
$WorkspaceId = "ws-drill"
$Synch = $env:COMMA_SYNCH_BIN
$Summary = [ordered]@{ scenario = $(if ($Real) { "realhop" } elseif ($RestMinutes -gt 0) { "twohoprest" } elseif ($Lent) { "twohoplent" } elseif ($PointAsk) { "twohoppa" } elseif ($HandApply) { "twohophand" } elseif ($RestartNow) { "restart-now" } elseif ($Unified) { "unified" } else { "twohop" }) }
$ServeApi = $Lent -or $PointAsk
# (twohoplent: the channel's API name, as the transition build has it built in; the made-up account's bearer as the
# Electron seed wrote it, and the connector token the drill's API mints: each with the canary, so a leak of either is
# found by the same scan, and never printed)
$ApiHost = $Paths.ApiHost
$LentBearer = "tok-" + $Canary + "-drill-0001"
$LentConnector = "ctok-" + $Canary + "-lent-0001"
$LentProfile = "Drill lent account"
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
  # (never the parameterless WaitForExit: it also waits for the pipes to close, and a program this one started that
  # inherited them (the released app relaunched by its stub) holds them open for as long as it runs)
  if ($p.WaitForExit($Seconds * 1000)) { $code = $p.ExitCode } else { $p.Kill($true) }
  $sw.Stop()
  $o = if ($out.Wait(5000)) { $out.Result } else { "(still open after the exit: a child holds it)" }
  $e = if ($err.Wait(5000)) { $err.Result } else { "(still open after the exit: a child holds it)" }
  [System.IO.File]::WriteAllText((Join-Path $Logs "$Name.log"), "exit $code after $([int]$sw.ElapsedMilliseconds) ms`n--- stdout`n$o`n--- stderr`n$e")
  @{ Code = $code; Out = $o; Err = $e; Ms = [int]$sw.ElapsedMilliseconds }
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
  # (the program's own Drive node may still be starting: asked for up to 30 s before the drill starts one itself)
  $id = Run-Bounded "$Step-synch-id" $Synch @("--data-dir", $sy, "id") 30
  $until = (Get-Date).AddSeconds(30)
  while ($id.Code -ne 0 -and (Get-Date) -lt $until) { Start-Sleep -Seconds 2; $id = Run-Bounded "$Step-synch-id" $Synch @("--data-dir", $sy, "id") 30 }
  $started = $false
  if ($id.Code -ne 0) {
    $st = Run-Bounded "$Step-synch-daemon-start" $Synch @("--data-dir", $sy, "daemon", "start", "--offline") 60
    $started = $st.Code -eq 0
    $id = Run-Bounded "$Step-synch-id-2" $Synch @("--data-dir", $sy, "id") 30
    if ($id.Code -ne 0 -and ($st.Err -match 'already running|owns this data directory')) {
      $until2 = (Get-Date).AddSeconds(30)
      while ($id.Code -ne 0 -and (Get-Date) -lt $until2) { Start-Sleep -Seconds 2; $id = Run-Bounded "$Step-synch-id-2" $Synch @("--data-dir", $sy, "id") 30 }
    }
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
# twohoplent: this computer's station asked through its local admin interface (systems/station/src/accounts/
# local-admin.ts: the named pipe its run\local-admin.address names, its token from local-admin.token, never printed):
# its status and body, the body JSON.
function Local-Admin([string]$Path) {
  $sd = Join-Path $PionData "station"
  $addr = (Read-Shared (Join-Path $sd "run\local-admin.address")).Trim()
  $tok = (Read-Shared (Join-Path $sd "local-admin.token")).Trim()
  $pre = "\\.\pipe\"
  if (-not $addr.StartsWith($pre)) { throw "the local admin address is not a pipe: '$addr'" }
  $c = [System.IO.Pipes.NamedPipeClientStream]::new(".", $addr.Substring($pre.Length), [System.IO.Pipes.PipeDirection]::InOut)
  try {
    $c.Connect(5000)
    # (HTTP/1.0: the answer is whole when the station closes the pipe)
    $b = [System.Text.Encoding]::ASCII.GetBytes("GET $Path HTTP/1.0`r`nHost: localhost`r`nAuthorization: Bearer $tok`r`n`r`n")
    $c.Write($b, 0, $b.Length); $c.Flush()
    $m = [System.IO.MemoryStream]::new()
    if (-not $c.CopyToAsync($m).Wait(15000)) { throw "the station did not answer $Path within 15 s" }
    $t = [System.Text.Encoding]::UTF8.GetString($m.ToArray())
  } finally { $c.Dispose() }
  $head, $body = $t -split "`r`n`r`n", 2
  @{ Status = $(if ($head -cmatch '^HTTP/1\.[01] (\d{3})') { [int]$Matches[1] } else { 0 }); Body = "$body" }
}
# twohoplent: the transition build, signed in with what it took over, connects this computer to the Workspace (the
# drill's API mints its connector token; its connection file is written), and this computer's station then finds the
# account the Workspace lent the Electron app's station for that Workspace. Only names and booleans are said.
function Check-Lent([string]$Step) {
  $inst = Join-Path $PionData "station\connector\instances"
  $want = "$WsDir.json"
  $names = @(); $d = (Get-Date).AddSeconds(240)
  while ((Get-Date) -lt $d) {
    $names = @(if (Test-Path -LiteralPath $inst) { Get-ChildItem -LiteralPath $inst -File -Filter "*.json" -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike "*.status.json" } | ForEach-Object Name })
    if ($names.Count) { break }
    Start-Sleep -Seconds 1
  }
  $minted = Wait-Log ([regex]::Escape("api POST /v1/comma/workspaces/ws-drill/connector-token 200")) 1
  Verdict $Step "twohoplent: the transition build, signed in with what it took over, connects this computer to the Workspace (a connector token minted, a connection file written)" ($minted -and $names.Count -gt 0) "minted: $minted; files: $($names -join ', ')"
  Verdict $Step "twohoplent: the connection file is named as the Electron app names it ($want)" ($names -ccontains $want) "files: $($names -join ', ')"
  $seen = ""; $ok = $false; $d = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $d) {
    try {
      $r = Local-Admin "/local/accounts"
      $j = $r.Body | ConvertFrom-Json
      $w = @($j.workspaces | Where-Object { "$($_.workspaceId)" -ceq "ws-drill" })
      $cl = if ($w.Count) { $w[0].runtimes.claude } else { $null }
      $seen = "status $($r.Status); workspaces: $(@($j.workspaces | ForEach-Object { $_.workspaceId }) -join ', '); ws-drill's claude: $(if ($cl) { "workspaceAvailable $($cl.workspaceAvailable), accounts '$(@($cl.workspaceAccounts | ForEach-Object { $_.name }) -join "', '")'" } else { 'not listed' })"
      $ok = $r.Status -eq 200 -and $cl -and $cl.workspaceAvailable -eq $true -and @($cl.workspaceAccounts | Where-Object { "$($_.name)" -ceq $LentProfile }).Count -eq 1
    } catch { $seen = "not asked: $($_.Exception.Message)" }
    if ($ok) { break }
    Start-Sleep -Seconds 2
  }
  Verdict $Step "twohoplent: the station finds the account the Workspace lent for it (GET /local/accounts: ws-drill's claude has '$LentProfile')" $ok $seen
}
function Test-IsMainAppProcess([string]$ProcPath, [string]$ParentState, [string]$ParentPath, [string]$ExpectedExe) {
  if (-not $ProcPath -or -not $ExpectedExe) { return $false }
  $normProc = [System.IO.Path]::GetFullPath($ProcPath)
  $normExe = [System.IO.Path]::GetFullPath($ExpectedExe)
  if ($normProc -ine $normExe) { return $false }
  if ($ParentState -ceq "exited") { return $true }
  if ($ParentState -ceq "known") {
    if (-not $ParentPath) { return $false }
    try {
      return ([System.IO.Path]::GetFullPath($ParentPath) -ine $normExe)
    } catch {
      return $false
    }
  }
  # Never treat parent lookup errors or unknown states as an exited parent.
  $false
}
function Test-RestWindowComplete([int]$Minutes, [int]$Samples, [double]$SpanSeconds, [bool]$AliveAtEnd) {
  if (-not $AliveAtEnd) { return $false }
  if ($Samples -lt 3) { return $false }
  $minSpan = [math]::Max(1.0, $Minutes * 60.0 * 0.85)
  ($SpanSeconds -ge $minSpan)
}
function Get-ParentPathState($Proc) {
  $parent = $null
  try { $parent = $Proc.Parent } catch { return @{ State = "error"; Path = ""; Error = "Parent lookup failed: $($_.Exception.Message)" } }
  if ($null -eq $parent) {
    return @{ State = "exited"; Path = ""; Error = "" }
  }
  try {
    if ($parent.HasExited) { return @{ State = "exited"; Path = ""; Error = "" } }
  } catch { }
  try {
    if ($parent.Path) { return @{ State = "known"; Path = [string]$parent.Path; Error = "" } }
  } catch {
    $pathErr = $_.Exception.Message
    try {
      $cim = Get-CimInstance Win32_Process -Filter "ProcessId=$($parent.Id)" -ErrorAction Stop
      if ($null -eq $cim) { return @{ State = "exited"; Path = ""; Error = "" } }
      if ($cim.ExecutablePath) { return @{ State = "known"; Path = [string]$cim.ExecutablePath; Error = "" } }
      return @{ State = "error"; Path = ""; Error = "Parent pid $($parent.Id) alive but ExecutablePath empty ($pathErr)" }
    } catch {
      return @{ State = "error"; Path = ""; Error = "Parent pid $($parent.Id) path lookup failed: $pathErr; CIM: $($_.Exception.Message)" }
    }
  }
  @{ State = "error"; Path = ""; Error = "Parent pid $($parent.Id) alive with empty Path" }
}
function Format-Invariant([double]$Value, [int]$Decimals) {
  [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, "{0:F$Decimals}", $Value)
}
# twohoprest: each process of the install folder (and the station's node.exe), every 30 s: private bytes, working set,
# handles, threads, CPU seconds/%, and (for the locked main process PID) VirtualQueryEx MEM_COMMIT|MEM_PRIVATE and
# 64 KiB PAGE_READWRITE region counts/bytes; and how many requests the drill's server took in each interval. CSV in
# logs\rest-memory.csv; the main program's private bytes fitted to a line (least squares), its slope in MiB/min.
function Ensure-MemMapProbe() {
  if ("MemMapProbe" -as [type]) { return $true }
  try {
    Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class MemMapProbe {
  [StructLayout(LayoutKind.Sequential)]
  public struct MEMORY_BASIC_INFORMATION {
    public IntPtr BaseAddress;
    public IntPtr AllocationBase;
    public uint AllocationProtect;
    public uint Alignment1;
    public IntPtr RegionSize;
    public uint State;
    public uint Protect;
    public uint Type;
    public uint Alignment2;
  }
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern UIntPtr VirtualQueryEx(IntPtr hProc, IntPtr addr, out MEMORY_BASIC_INFORMATION mbi, UIntPtr len);
  [DllImport("kernel32.dll")]
  static extern bool CloseHandle(IntPtr h);
  public static long[] Snapshot(int pid) {
    long[] r = new long[4]; // privCommitBytes, privCommitCount, privRw64kBytes, privRw64kCount
    IntPtr h = OpenProcess(0x0400, false, pid);
    if (h == IntPtr.Zero) {
      throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenProcess(PROCESS_QUERY_INFORMATION) failed for pid " + pid);
    }
    try {
      ulong addr = 0;
      UIntPtr sz = (UIntPtr)Marshal.SizeOf(typeof(MEMORY_BASIC_INFORMATION));
      while (addr < 0x00007FFFFFFFFFFFUL) {
        MEMORY_BASIC_INFORMATION mbi;
        if (VirtualQueryEx(h, (IntPtr)(long)addr, out mbi, sz) == UIntPtr.Zero) {
          int err = Marshal.GetLastWin32Error();
          if (err == 87) break; // ERROR_INVALID_PARAMETER: normal end of user-mode address space
          throw new Win32Exception(err, "VirtualQueryEx failed at 0x" + addr.ToString("X") + " for pid " + pid);
        }
        ulong rsz = (ulong)mbi.RegionSize.ToInt64();
        if (rsz == 0) break;
        if (mbi.State == 0x1000 && mbi.Type == 0x20000) {
          r[0] += (long)rsz;
          r[1] += 1;
          if (rsz == 65536UL && (mbi.Protect & 0xFF) == 0x04) {
            r[2] += (long)rsz;
            r[3] += 1;
          }
        }
        ulong next = (ulong)mbi.BaseAddress.ToInt64() + rsz;
        if (next <= addr) break;
        addr = next;
      }
    } finally {
      CloseHandle(h);
    }
    if (r[1] <= 0) {
      throw new InvalidOperationException("VirtualQueryEx returned 0 private committed regions for pid " + pid);
    }
    return r;
  }
}
"@ -ErrorAction Stop
    return $true
  } catch {
    $script:MemMapProbeError = $_.Exception.Message
    return $false
  }
}
function Measure-Rest([string]$Step, [int]$Minutes) {
  $script:MemMapProbeError = ""
  $hasVq = Ensure-MemMapProbe
  $csv = Join-Path $Logs "rest-memory.csv"
  [System.IO.File]::WriteAllText($csv, "t_s,pid,name,private_mib,working_set_mib,handles,threads,server_requests,cpu_s,cpu_pct,vq_priv_commit_mib,vq_64k_rw_count,vq_64k_rw_mib`n")
  $exe = [System.IO.Path]::GetFullPath((Join-Path $InstallRoot "current\$ExeName"))
  $parentErrors = [System.Collections.Generic.List[string]]::new()

  # Lock onto the confirmed main process PID once before sampling (no cross-PID subtraction).
  $targetPid = $null
  $rf = Join-Path $PionData "running.json"
  if (Test-Path -LiteralPath $rf) {
    try {
      $rj = Read-Shared $rf | ConvertFrom-Json
      if ($rj -and $rj.pid) {
        $rp = Get-Process -Id ([int]$rj.pid) -ErrorAction SilentlyContinue
        if ($rp -and $rp.Path) {
          $ps = Get-ParentPathState $rp
          if ($ps.State -ceq "error") { $parentErrors.Add("pid=$($rp.Id): $($ps.Error)") }
          elseif (Test-IsMainAppProcess $rp.Path $ps.State $ps.Path $exe) { $targetPid = [int]$rp.Id }
        }
      }
    } catch { }
  }
  if ($null -eq $targetPid) {
    $cands = [System.Collections.Generic.List[int]]::new()
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) })) {
      if ([System.IO.Path]::GetFullPath($p.Path) -ieq $exe) {
        $ps = Get-ParentPathState $p
        if ($ps.State -ceq "error") { $parentErrors.Add("pid=$($p.Id): $($ps.Error)") }
        elseif (Test-IsMainAppProcess $p.Path $ps.State $ps.Path $exe) { $cands.Add([int]$p.Id) }
      }
    }
    if ($cands.Count -eq 1) { $targetPid = $cands[0] }
    elseif ($cands.Count -gt 1) { $parentErrors.Add("ambiguous main process candidates: $($cands -join ',')") }
  }

  $t0 = Get-Date
  $main = [System.Collections.Generic.List[object]]::new()
  $vqFailures = [System.Collections.Generic.List[string]]::new()
  $prevLines = @(Log-Lines).Count
  $prevMainSample = $null
  while (((Get-Date) - $t0).TotalMinutes -le $Minutes) {
    $t = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $lines = @(Log-Lines).Count; $req = $lines - $prevLines; $prevLines = $lines
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($InstallRoot, [System.StringComparison]::OrdinalIgnoreCase) })) {
      $pm = $p.PrivateMemorySize64 / 1MB
      $ws = $p.WorkingSet64 / 1MB
      $cpu = $null
      try { $cpu = [double]$p.TotalProcessorTime.TotalSeconds } catch { $cpu = $null }
      $isMain = ($null -ne $targetPid) -and ($p.Id -eq $targetPid) -and ([System.IO.Path]::GetFullPath($p.Path) -ieq $exe)
      $cpuPct = $null
      if ($isMain -and $null -ne $cpu) {
        if ($null -ne $prevMainSample) {
          $dtSample = $t - $prevMainSample.t
          if ($dtSample -gt 0 -and $cpu -ge $prevMainSample.cpu) { $cpuPct = ($cpu - $prevMainSample.cpu) / $dtSample * 100.0 }
        }
        $prevMainSample = @{ t = $t; cpu = $cpu }
      }
      $vqOk = $false; $vqPriv = $null; $vq64c = $null; $vq64m = $null
      if ($isMain) {
        if (-not $hasVq) {
          $vqFailures.Add("t=${t}s pid=$($p.Id): probe unavailable ($script:MemMapProbeError)")
        } else {
          try {
            $snap = [MemMapProbe]::Snapshot($p.Id)
            if ($snap[0] -lt 0 -or $snap[2] -lt 0 -or $snap[3] -lt 0) {
              throw "negative VirtualQueryEx counter ($($snap -join ','))"
            }
            $vqPriv = $snap[0] / 1MB
            $vq64m = $snap[2] / 1MB
            $vq64c = [int]$snap[3]
            $vqOk = $true
          } catch {
            $vqFailures.Add("t=${t}s pid=$($p.Id): $($_.Exception.Message)")
          }
        }
      }
      $cpuCell = if ($null -ne $cpu) { Format-Invariant $cpu 2 } else { "unknown" }
      $cpuPctCell = if ($null -ne $cpuPct) { Format-Invariant $cpuPct 2 } else { "" }
      $vqPrivCell = if ($isMain) { if ($vqOk) { Format-Invariant $vqPriv 1 } else { "unknown" } } else { "" }
      $vq64cCell = if ($isMain) { if ($vqOk) { "$vq64c" } else { "unknown" } } else { "" }
      $vq64mCell = if ($isMain) { if ($vqOk) { Format-Invariant $vq64m 1 } else { "unknown" } } else { "" }
      $row = "$(Format-Invariant $t 1),$($p.Id),$($p.ProcessName),$(Format-Invariant $pm 1),$(Format-Invariant $ws 1),$($p.HandleCount),$($p.Threads.Count),$req,$cpuCell,$cpuPctCell,$vqPrivCell,$vq64cCell,$vq64mCell"
      Add-Content -LiteralPath $csv -Value $row
      if ($isMain) {
        $main.Add([pscustomobject]@{
          t = [double]$t; pm = [double]$pm; ws = [double]$ws; cpu = $cpu
          vq_ok = $vqOk; vq_priv = $vqPriv; vq_64c = $vq64c; vq_64m = $vq64m
        })
      }
    }
    Start-Sleep -Seconds 30
  }
  $aliveAtEnd = ($null -ne $targetPid) -and ($null -ne (Get-Process -Id $targetPid -ErrorAction SilentlyContinue))
  $n = $main.Count; $slope = $null; $avgCpuPct = $null
  $spanS = if ($n -ge 2) { [math]::Round($main[$n - 1].t - $main[0].t, 1) } else { 0.0 }
  $minSpanS = [math]::Round([math]::Max(1.0, $Minutes * 60.0 * 0.85), 1)
  $windowComplete = Test-RestWindowComplete $Minutes $n $spanS $aliveAtEnd
  $vqMain = @($main | Where-Object { $_.vq_ok })
  $cpuMain = @($main | Where-Object { $null -ne $_.cpu })
  if ($n -ge 3) {
    $mx = ($main | ForEach-Object { $_.t } | Measure-Object -Average).Average
    $my = ($main | ForEach-Object { $_.pm } | Measure-Object -Average).Average
    $sxy = 0.0; $sxx = 0.0
    foreach ($r in $main) { $sxy += ($r.t - $mx) * ($r.pm - $my); $sxx += ($r.t - $mx) * ($r.t - $mx) }
    if ($sxx -gt 0) { $slope = $sxy / $sxx * 60.0 }
  }
  if ($cpuMain.Count -ge 2) {
    $dt = $cpuMain[$cpuMain.Count - 1].t - $cpuMain[0].t
    $dcpu = $cpuMain[$cpuMain.Count - 1].cpu - $cpuMain[0].cpu
    if ($dt -gt 0 -and $dcpu -ge 0) { $avgCpuPct = $dcpu / $dt * 100.0 }
  }
  $vqValid = $hasVq -and $n -ge 3 -and $vqMain.Count -eq $n -and $vqFailures.Count -eq 0
  $restOk = ($null -ne $targetPid) -and ($parentErrors.Count -eq 0) -and $windowComplete -and ($null -ne $avgCpuPct) -and $vqValid
  $Summary["rest"] = [ordered]@{
    minutes = $Minutes
    target_pid = $targetPid
    alive_at_end = $aliveAtEnd
    samples = $n
    span_s = $spanS
    min_span_s = $minSpanS
    parent_error = $(if ($parentErrors.Count) { ($parentErrors | Select-Object -First 3) -join "; " } else { "" })
    first_mib = $(if ($n) { [math]::Round($main[0].pm, 1) } else { $null })
    last_mib = $(if ($n) { [math]::Round($main[$n - 1].pm, 1) } else { $null })
    slope_mib_per_min = $(if ($null -ne $slope) { [math]::Round($slope, 2) } else { $null })
    first_ws_mib = $(if ($n) { [math]::Round($main[0].ws, 1) } else { $null })
    last_ws_mib = $(if ($n) { [math]::Round($main[$n - 1].ws, 1) } else { $null })
    first_cpu_s = $(if ($cpuMain.Count) { [math]::Round($cpuMain[0].cpu, 2) } else { $null })
    last_cpu_s = $(if ($cpuMain.Count) { [math]::Round($cpuMain[$cpuMain.Count - 1].cpu, 2) } else { $null })
    avg_cpu_pct = $(if ($null -ne $avgCpuPct) { [math]::Round($avgCpuPct, 2) } else { $null })
    avg_cpu_pct_text = $(if ($null -ne $avgCpuPct) { "$(Format-Invariant $avgCpuPct 2)%" } else { "unknown" })
    vq_status = $(if ($vqValid) { "ok" } else { "failed" })
    vq_samples = $vqMain.Count
    vq_error = $(if ($vqFailures.Count) { ($vqFailures | Select-Object -First 3) -join "; " } elseif (-not $hasVq) { $script:MemMapProbeError } else { "" })
    vq_first_priv_commit_mib = $(if ($vqValid) { [math]::Round($vqMain[0].vq_priv, 1) } else { $null })
    vq_last_priv_commit_mib = $(if ($vqValid) { [math]::Round($vqMain[$vqMain.Count - 1].vq_priv, 1) } else { $null })
    vq_first_64k_rw_count = $(if ($vqValid) { [int]$vqMain[0].vq_64c } else { $null })
    vq_last_64k_rw_count = $(if ($vqValid) { [int]$vqMain[$vqMain.Count - 1].vq_64c } else { $null })
    vq_delta_64k_rw_count = $(if ($vqValid -and $vqMain.Count -ge 2) { [int]($vqMain[$vqMain.Count - 1].vq_64c - $vqMain[0].vq_64c) } else { $null })
    vq_delta_64k_rw_mib = $(if ($vqValid -and $vqMain.Count -ge 2) { [math]::Round($vqMain[$vqMain.Count - 1].vq_64m - $vqMain[0].vq_64m, 1) } else { $null })
    gpu = "none (GitHub runner: software rendering)"
  }
  Verdict $Step "twohoprest: the locked main process PID survives and its private bytes, CPU% and VirtualQueryEx counters at rest are read across >=85% of $Minutes min" $restOk ($Summary["rest"] | ConvertTo-Json -Compress)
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
      # (read with sharing: the running Electron app keeps this log open for writing)
      $t = ""; try { $t = Read-Shared $l.FullName } catch { }
      if ($t -match $Pattern) { return $true }
    }
    Start-Sleep -Seconds 1
  }
  $false
}
# Velopack's own words on how it updates (newer release found, deltas or the full package, applied), each line as it
# is with the file it is in: Velopack's logs and the Electron app's.
function Velopack-Evidence() {
  $files = @(Velopack-Logs) + @(Get-ChildItem -LiteralPath (Join-Path $ElectronData "logs") -Recurse -File -ErrorAction SilentlyContinue)
  @(foreach ($f in $files) { $t = @(); try { $t = (Read-Shared $f.FullName) -split "`r?`n" } catch { }; foreach ($l in $t) { if ($l -match 'Found newer remote release|No matching delta update found|Found \d+ delta update|Beginning delta update process|Falling back to full update|Successfully applied delta update|applied successfully') { "$($f.Name): $l" } } })
}
# A Velopack version against another (SemVer 2: the numbers, then a release before its prerelease, then each
# prerelease part, numbers below words): 1 when $A is newer, -1 when older, 0 the same.
function Ver-Compare([string]$A, [string]$B) {
  if (-not $B) { return 1 }; if (-not $A) { return -1 }
  $pa = $A -split '-', 2; $pb = $B -split '-', 2
  $c = ([version]$pa[0]).CompareTo([version]$pb[0]); if ($c) { return [math]::Sign($c) }
  if ($pa.Count -lt 2 -and $pb.Count -lt 2) { return 0 }; if ($pa.Count -lt 2) { return 1 }; if ($pb.Count -lt 2) { return -1 }
  $xa = $pa[1] -split '\.'; $xb = $pb[1] -split '\.'
  for ($i = 0; $i -lt [math]::Min($xa.Count, $xb.Count); $i++) {
    $na = $xa[$i] -match '^\d+$'; $nb = $xb[$i] -match '^\d+$'
    if ($na -and $nb) { $c = ([long]$xa[$i]).CompareTo([long]$xb[$i]) } elseif ($na) { $c = -1 } elseif ($nb) { $c = 1 } else { $c = [string]::CompareOrdinal($xa[$i], $xb[$i]) }
    if ($c) { return [math]::Sign($c) }
  }
  [math]::Sign($xa.Count - $xb.Count)
}
function Velopack-Errors() { @(Velopack-Logs | ForEach-Object { try { (Read-Shared $_.FullName) -split "`r?`n" } catch { } } | Where-Object { $_ -cmatch '\b(ERROR|FATAL|WARN)\b|\[ERROR\]|\[WARN\]' } | Select-Object -Last 12) }

# A package folder as the packaging workflow's artifact has it (release\: the full nupkg, releases.<channel>.json,
# assets.<channel>.json, RELEASES-<channel>; SHA256SUMS beside it): what it holds and what its build says.
function Read-Package([string]$Dir, [string]$Label) {
  $rel = Join-Path $Dir "release"
  $feed = Get-Content -Raw -LiteralPath (Join-Path $rel $FeedFile) | ConvertFrom-Json
  $assets = @($feed.Assets)
  if ($assets.Count -ne 1 -or $assets[0].Type -cne "Full") { throw "${Label}: $FeedFile does not hold exactly one Full" }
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
function Pion-Number([string]$V) { if ($V -cmatch $script:PionVersionRegex) { [int]$Matches[1] } else { -1 } }
# realhop T7: the follow-up the bridge made ready against the one expected: { ok; note }. The expected version and
# SHA-256 pass; with $AllowAdvance, also a strictly newer Pion version whose Full asset with that SHA-256 is in $LiveFeed
# (the public follow-up feed read now; $null when it could not be read), or, when the feed no longer (or not yet) names
# it, whose published per-version package hashes to it ($PublishedSha; "" when not read). Anything else fails.
function Test-RealHop2([string]$GotV, [string]$GotSha, [string]$WantV, [string]$WantSha, [bool]$AllowAdvance, $LiveFeed, [string]$PublishedSha = "") {
  if ($GotV -ceq $WantV) {
    if ($GotSha -ieq $WantSha) { return [pscustomobject]@{ ok = $true; note = "exactly $WantV" } }
    return [pscustomobject]@{ ok = $false; note = "$GotV with SHA-256 $GotSha, expected $WantSha" }
  }
  if (-not $AllowAdvance) { return [pscustomobject]@{ ok = $false; note = "got $GotV, expected exactly $WantV" } }
  if ((Pion-Number $GotV) -le (Pion-Number $WantV)) { return [pscustomobject]@{ ok = $false; note = "got $GotV, not newer than $WantV" } }
  if ($GotSha -notmatch '^[0-9A-Fa-f]{64}$') { return [pscustomobject]@{ ok = $false; note = "got $GotV with no SHA-256 ('$GotSha')" } }
  $assets = @(if ($null -ne $LiveFeed -and $LiveFeed.PSObject.Properties["Assets"]) { $LiveFeed.Assets })
  $hit = @($assets | Where-Object { $_ -and $_.PSObject.Properties["Type"] -and $_.PSObject.Properties["Version"] -and $_.PSObject.Properties["SHA256"] -and "$($_.Type)" -ceq "Full" -and "$($_.Version)" -ceq $GotV -and "$($_.SHA256)" -ieq $GotSha })
  if ($hit.Count) { return [pscustomobject]@{ ok = $true; note = "follow-up advanced mid-drill from $WantV to $GotV (verified on live feed, sha256=$GotSha)" } }
  if ($PublishedSha -match '^[0-9A-Fa-f]{64}$' -and $PublishedSha -ieq $GotSha) { return [pscustomobject]@{ ok = $true; note = "follow-up advanced mid-drill from $WantV to $GotV (verified against immutable published nupkg, sha256=$GotSha)" } }
  [pscustomobject]@{ ok = $false; note = "got $GotV with SHA-256 $GotSha; neither the live follow-up feed ($(if ($null -eq $LiveFeed) { 'unread' } else { 'no such Full asset' })) nor its published package ($(if ($PublishedSha) { "SHA-256 $PublishedSha" } else { 'unread' })) holds it" }
}

$script:Stopped = $false
$script:Watch = $null
$script:JournalWatch = $null
$script:Hold = $null
$script:OriginOld = ""
# twohophand (T7h): the fix applied by hand on the switched machine, as on a person's machine where no feed offers it,
# then the way back. Every value it sets for the summary is the script's own ($script:).
$script:BackApplied = $false
function Running-Of([string]$Version, [int]$Seconds) {
  $run = $null; $d = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $d) {
    $rf = Join-Path $PionData "running.json"
    if (Test-Path -LiteralPath $rf) { try { $run = Read-Shared $rf | ConvertFrom-Json } catch { $run = $null } }
    if ($run -and "$($run.sqVersion)" -ceq $Version -and (Get-Process -Id $run.pid -ErrorAction SilentlyContinue)) { return $run }
    Start-Sleep -Milliseconds 500
  }
  $run
}
function Instances() {
  $dir = Join-Path $PionData "station\connector\instances"
  @(if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -File -ErrorAction Stop | ForEach-Object Name | Sort-Object })
}
# (the window asked to close, 20 s to go: closing it keeps the app in the tray, as the Electron app does, and the tray's
# Quit cannot be pressed on a runner. What is left is said, and left for Update.exe, which ends every program of the
# install folder before it swaps current\: on a person's machine they choose Quit in the tray first)
function Quit-AsPerson([string]$Step) {
  $main = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -ieq (Join-Path $InstallRoot "current\$ExeName") })
  foreach ($p in $main) { $null = $p.CloseMainWindow() }
  foreach ($p in $main) { $null = $p.WaitForExit(20000) }
  $left = @(Install-Procs | ForEach-Object { "$($_.Id) $($_.Path)" })
  $Summary["$Step-left_after_quit"] = $left
  Say "[INFO] $Step :: the window closed; still running (Update.exe ends them): $(if ($left.Count) { $left -join ', ' } else { 'none' })"
}
function Apply-ByHand([string]$Step, $Pkg) {
  # (the package where a person keeps a download, then applied by the install's own Update.exe)
  $dl = Join-Path $Work "downloads"
  New-Item -ItemType Directory -Force -Path $dl | Out-Null
  $file = Join-Path $dl $Pkg.file
  Copy-Item -LiteralPath (Join-Path $Pkg.dir $Pkg.file) -Destination $file -Force
  $sha = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
  Verdict $Step "the package to apply is the one its feed names ($($Pkg.version))" ($sha -ieq $Pkg.sha256) "$($Pkg.file) $sha"
  $a = Run-Bounded "$Step-update-apply" (Join-Path $InstallRoot "Update.exe") @("apply", "--norestart", "--package", $file) 300
  $ok = Wait-Sq $Pkg.version 30
  Verdict $Step "Update.exe apply --norestart --package exits 0 and current\sq.version becomes $($Pkg.version)" ($a.Code -eq 0 -and $ok) "exit $($a.Code) after $($a.Ms) ms; now '$(Sq-Version)'; Velopack's warnings and errors: $((Velopack-Errors) -join ' || ')"
  Verdict $Step "Velopack's log says $($Pkg.version) applied successfully" (Velopack-Says ("Package version " + [regex]::Escape($Pkg.version) + " applied successfully") 30)
  $ok
}
# (the Desktop shortcut opened through the shell (ShellExecute), as a double-click opens it)
function Start-FromDesktop([string]$Step) {
  $lnk = @((Shortcuts).desktop | Select-Object -First 1)
  $path = if ($lnk.Count) { ($lnk[0] -split " -> ", 2)[0] } else { "" }
  Verdict $Step "the Desktop shortcut is there and its program exists" ($path -and (Test-Path -LiteralPath (($lnk[0] -split " -> ", 2)[1]))) "$(if ($lnk.Count) { $lnk[0] } else { 'none' })"
  if ($path) { $null = Start-Process -FilePath $path }
}
function Hand-Apply() {
  Section "T7h. the fix applied by hand"
  $Hops.hop2.address = "none: applied by hand (Update.exe apply --package), its feed 404"
  $Journal = Join-Path $PionData "electron-handoff.json"
  # (the journal settled by the takeover, kept to compare: the fix must not take over again)
  $jBefore = if (Test-Path -LiteralPath $Journal) { (Read-Shared $Journal).Trim() } else { "" }
  $jb = $null; try { $jb = $jBefore | ConvertFrom-Json } catch { }
  Verdict "T7h" "before: the takeover's journal says login imported, folders committed" ($jb -and "$($jb.login.state)" -ceq "imported" -and "$($jb.dirs.state)" -ceq "committed") $jBefore
  Quit-AsPerson "T7h"
  # (leftover connection files of both names, as an earlier run of this app and the Electron app name them, each with
  # its status: made-up tokens, never a real one)
  $inst = Join-Path $PionData "station\connector\instances"
  New-Item -ItemType Directory -Force -Path $inst | Out-Null
  $seeded = @("ws-drill-left-a", "drill-left-b")
  foreach ($n in $seeded) {
    [System.IO.File]::WriteAllText((Join-Path $inst "$n.json"), "{`"comma`":{`"workspace_id`":`"$n`"},`"connector`":{`"connector_token`":`"tok-$n`"}}`n")
    [System.IO.File]::WriteAllText((Join-Path $inst "$n.json.status.json"), "{}`n")
  }
  $Summary["instances_before"] = Instances
  $Hops.hop2.before = Sq-Version
  $Hop2At = Get-Date
  $Hops.hop2.applied = Apply-ByHand "T7h" $FixPkg
  $Hops.hop2.after = Sq-Version
  # (no restart by Update.exe: nothing of the install runs until the shortcut starts it)
  Verdict "T7h" "--norestart: nothing of the install folder runs after the apply" (@(Install-Procs).Count -eq 0) (@(Install-Procs | ForEach-Object { $_.Path }) -join ", ")
  Start-FromDesktop "T7h"
  $run = Running-Of $FixPkg.version 120
  Verdict "T7h" "the fix runs from current\ with the same data folder (running.json)" ($run -and "$($run.sqVersion)" -ceq $FixPkg.version -and "$($run.exe)" -ieq (Join-Path $InstallRoot "current\$ExeName")) $(if ($run) { $run | ConvertTo-Json -Compress } else { "" })
  Verdict "T7h" "the vault still opens and holds the account" (Vault-Holds)
  Check-Device "T7h"
  Check-Drive "T7h"
  Check-Shortcuts "T7h"
  Check-Station "T7h" $Hop2At
  Start-Sleep -Seconds 20
  $jAfter = if (Test-Path -LiteralPath $Journal) { (Read-Shared $Journal).Trim() } else { "" }
  Verdict "T7h" "the takeover is not run again: the journal is byte for byte as before the apply" ($jAfter -ceq $jBefore -and $jBefore) $jAfter
  $now = Instances
  $Summary["instances_after"] = $now
  $wsLeft = @($now | Where-Object { $_ -clike "ws-*.json" })
  Verdict "T7h" "no ws-*.json connection file is left (the seeded leftover retired)" ($wsLeft.Count -eq 0) "before: $($Summary['instances_before'] -join ', '); after: $($now -join ', ')"
  $bLeft = @($now | Where-Object { $_ -clike "drill-left-b.json*" })
  if ($HandV4) { Verdict "T7h" "a leftover of the Electron name (<dir>.json) is retired too, with its status (the V4 fix)" ($bLeft.Count -eq 0) "after: $($now -join ', ')" }
  else { Say "[INFO] T7h :: without -HandV4: the Electron-named leftover $(if ($bLeft.Count) { 'is still there' } else { 'is gone' }) ($($now -join ', '))" }
  $bj = Join-Path $InstallRoot "current\resources\build.json"
  $built = if (Test-Path -LiteralPath $bj) { try { (Read-Shared $bj | ConvertFrom-Json).version } catch { "" } } else { "" }
  $live = if ($run) { Get-Process -Id $run.pid -ErrorAction SilentlyContinue } else { $null }
  $script:FinalOnline = $run -and "$($run.sqVersion)" -ceq $FixPkg.version -and $live -and $live.Path -and ([System.IO.Path]::GetFullPath($live.Path) -ieq [System.IO.Path]::GetFullPath((Join-Path $InstallRoot "current\$ExeName")))
  Verdict "T7h" "the version is identifiable: sq.version, running.json and build.json all say $($FixPkg.version), its process running" ($script:FinalOnline -and (Sq-Version) -ceq $FixPkg.version -and $built -ceq $FixPkg.version) "sq.version '$(Sq-Version)', running.json '$(if ($run) { $run.sqVersion })', build.json '$built'"

  Section "T7b. the way back: the transition package applied by hand"
  Quit-AsPerson "T7b"
  $BackAt = Get-Date
  $back = Apply-ByHand "T7b" $Trans
  Start-FromDesktop "T7b"
  $run3 = Running-Of $Trans.version 120
  Verdict "T7b" "the transition build runs again from current\ (running.json)" ($run3 -and "$($run3.sqVersion)" -ceq $Trans.version -and "$($run3.exe)" -ieq (Join-Path $InstallRoot "current\$ExeName")) $(if ($run3) { $run3 | ConvertTo-Json -Compress } else { "" })
  Verdict "T7b" "the vault still opens and holds the account" (Vault-Holds)
  Check-Device "T7b"
  Check-Drive "T7b"
  Check-Shortcuts "T7b"
  Check-Station "T7b" $BackAt
  Start-Sleep -Seconds 20
  $jBack = if (Test-Path -LiteralPath $Journal) { (Read-Shared $Journal).Trim() } else { "" }
  Verdict "T7b" "the takeover is not run again on the way back: the journal is as before" ($jBack -ceq $jBefore -and $jBefore) $jBack
  $script:BackApplied = $back -and $run3 -and "$($run3.sqVersion)" -ceq $Trans.version
}
$Hops = [ordered]@{
  hop1 = [ordered]@{ run = $TransitionRun; version = ""; address = ""; before = ""; after = ""; applied = $false }
  hop2 = [ordered]@{ run = $FixRun; version = ""; address = "its own https address, unchanged"; before = ""; after = ""; applied = $false }
}
$script:FinalOnline = $false
$Summary["takeover_settled_s"] = "not reached"
$Summary["first_update_check_s"] = "not reached"
$Trans = $null
$ThirdPkg = $null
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
  $script:RelHost = $BaseUri.Host
  $RelHost = $script:RelHost
  $Prefix = $BaseUri.AbsolutePath.TrimEnd("/")
  $script:LogMark = 0
  if ($Real) { Verdict "T1" "realhop: no package is read; hop 1 is what the released app's own address offers" $true "base $Base" } else {
  if ($Fault -ceq "t1") { Add-Content -LiteralPath (Join-Path $Transition "SHA256SUMS") -Value ("0" * 64 + " *release/$FeedFile") }
  $Trans = Read-Package $Transition "transition"
  $Hops.hop1.version = $Trans.version
  $Summary["transition"] = [ordered]@{ version = $Trans.version; file = $Trans.file; sha256 = $Trans.sha256; build = $Trans.build }
  $tOk = $Trans.sha256 -ieq $Trans.feed_sha256 -and $Trans.sums_ok -and (Pion-Number $Trans.version) -gt 0 -and $Trans.build -and $Trans.build.identity -ceq "inherit" -and "$($Trans.build.feedBase)".TrimEnd("/") -ceq $Base
  Verdict "T1" "the transition package: one Full, its feed's SHA-256, SHA256SUMS, inherit, built with the release host's base" $tOk ($Summary["transition"] | ConvertTo-Json -Compress -Depth 4)
  if ($Fix) {
    $FixPkg = Read-Package $Fix "fix"
    if ($Unified) {
      Verdict "T1" "unified: the bridge package as the packaging workflow made it (its feed's SHA-256, SHA256SUMS), before this run's update key is put in it" ($FixPkg.sha256 -ieq $FixPkg.feed_sha256 -and $FixPkg.sums_ok) "$($FixPkg.file) $($FixPkg.sha256)"
      $Fix = Unified-Prepare $Fix $Third
      $FixPkg = Read-Package $Fix "fix"
    }
    if ($Third) { $script:ThirdPkg = Read-Package $Third "third"; $Summary["third"] = [ordered]@{ version = $ThirdPkg.version; file = $ThirdPkg.file; sha256 = $ThirdPkg.sha256 } }
    $Hops.hop2.version = $FixPkg.version
    $Summary["fix"] = [ordered]@{ version = $FixPkg.version; file = $FixPkg.file; sha256 = $FixPkg.sha256; build = $FixPkg.build }
    $fOk = $FixPkg.sha256 -ieq $FixPkg.feed_sha256 -and $FixPkg.sums_ok -and (Pion-Number $FixPkg.version) -gt (Pion-Number $Trans.version) -and $FixPkg.build -and $FixPkg.build.identity -ceq "inherit" -and "$($FixPkg.build.feedBase)".TrimEnd("/") -ceq $Base
    Verdict "T1" "the fix package: one Full, its feed's SHA-256, SHA256SUMS, inherit, the same base, a later version" $fOk ($Summary["fix"] | ConvertTo-Json -Compress -Depth 4)
  }
  if (@($Results | Where-Object { -not $_.ok }).Count) { throw "the packages are not as the drill needs them: it stops here" }
  }

  if (-not $Real) {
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
  $Hop1 = Join-Path $Srv0 (($Prefix + $OldPath).TrimStart("/").Replace("/", "\"))
  $Hop2 = Join-Path $Srv0 (($Prefix + $InheritPath).TrimStart("/").Replace("/", "\"))
  New-Item -ItemType Directory -Force -Path $Hop1, $Hop2 | Out-Null
  Copy-Item -Path (Join-Path $Trans.dir "*") -Destination $Hop1
  if ($FixPkg -and -not $HandApply) { Copy-Item -Path (Join-Path $FixPkg.dir "*") -Destination $Hop2 }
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
  if ($ServeApi) { $san.AddDnsName($ApiHost) }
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
  $HostsAdd = "`r`n127.0.0.1 $RelHost`r`n::1 $RelHost`r`n"
  if ($ServeApi) { $HostsAdd += "127.0.0.1 $ApiHost`r`n::1 $ApiHost`r`n" }
  [System.IO.File]::WriteAllText($Hosts, $HostsBefore.TrimEnd() + $HostsAdd)
  $null = & ipconfig /flushdns
  # (twohoplent: what the server answers the API with, given in its environment only, taken out of this one at once)
  $apiEnv = [ordered]@{ DRILL_API_HOST = $ApiHost; DRILL_API_BEARER = $LentBearer; DRILL_API_CTOKEN = $LentConnector }
  if ($ServeApi) { foreach ($k in $apiEnv.Keys) { [Environment]::SetEnvironmentVariable($k, $apiEnv[$k], "Process") } }
  try {
    $Srv = Start-Process -FilePath "node" -ArgumentList @((Join-Path $PSScriptRoot "feed-server.mjs"), $Srv0, "$Pki\leaf.crt", "$Pki\leaf.key", $SrvLog) -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $Logs "feed-server.out.log") -RedirectStandardError (Join-Path $Logs "feed-server.err.log")
  } finally {
    foreach ($k in $apiEnv.Keys) { [Environment]::SetEnvironmentVariable($k, $null, "Process") }
  }
  $d = (Get-Date).AddSeconds(20)
  while ((Get-Date) -lt $d -and -not ((Test-Path -LiteralPath (Join-Path $Logs "feed-server.out.log")) -and (Get-Content -Raw -LiteralPath (Join-Path $Logs "feed-server.out.log")) -match "listening")) { Start-Sleep -Milliseconds 300 }
  if (-not ((Test-Path -LiteralPath (Join-Path $Logs "feed-server.out.log")) -and (Get-Content -Raw -LiteralPath (Join-Path $Logs "feed-server.out.log")) -match "listening")) { throw "the drill's server is not listening: $(Get-Content -Raw -LiteralPath (Join-Path $Logs 'feed-server.err.log') -ErrorAction SilentlyContinue)" }
  # (twohopbreak: the served hop 1 feed given a UTF-8 byte order mark, the same text to a decoder, other bytes)
  if ($BreakRoute) { $served = Join-Path $Hop1 $FeedFile; [System.IO.File]::WriteAllBytes($served, [byte[]](0xEF, 0xBB, 0xBF) + [System.IO.File]::ReadAllBytes($served)) }
  # (the route shown before it counts: the name resolves to loopback only, and a client on the system's TLS and trust
  # store reads both feeds' exact bytes from the drill's server)
  $addrs = @([System.Net.Dns]::GetHostAddresses($RelHost) | ForEach-Object { "$_" })
  $loopOnly = $addrs.Count -gt 0 -and @($addrs | Where-Object { $_ -notin @("127.0.0.1", "::1") }).Count -eq 0
  $u1 = "https://$RelHost$Prefix$OldPath/$FeedFile"
  $u2 = "https://$RelHost$Prefix$InheritPath/$FeedFile"
  # (each answer saved as the raw bytes received and compared by SHA-256 with the artifact's own file: no decoding)
  function Sha([string]$Path) { if (Test-Path -LiteralPath $Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash } else { "none" } }
  function Fetch-Net([string]$Url, [string]$Out) { try { $null = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 20 -OutFile $Out; "200" } catch { "$($_.Exception.Message)" } }
  function Fetch-Curl([string]$Url, [string]$Out, [string]$Name) { $c = Run-Bounded $Name (Join-Path $env:SystemRoot "System32\curl.exe") @("-sS", "-o", $Out, "-w", "%{http_code}", $Url) 60; "exit $($c.Code) http $($c.Out) $($c.Err.Trim())" }
  $want1 = Sha (Join-Path $Trans.dir $FeedFile)
  $n1 = Fetch-Net $u1 "$Work\net-hop1.json"; $c1 = Fetch-Curl $u1 "$Work\curl-hop1.json" "T3-curl-hop1"
  $net1 = (Sha "$Work\net-hop1.json") -ceq $want1; $curl1 = (Sha "$Work\curl-hop1.json") -ceq $want1
  if ($FixPkg -and -not $HandApply) {
    $want2 = Sha (Join-Path $FixPkg.dir $FeedFile)
    $n2 = Fetch-Net $u2 "$Work\net-hop2.json"; $c2 = Fetch-Curl $u2 "$Work\curl-hop2.json" "T3-curl-hop2"
    $hop2Ok = ((Sha "$Work\net-hop2.json") -ceq $want2) -and ((Sha "$Work\curl-hop2.json") -ceq $want2)
    $hop2Said = "same SHA-256 (.NET, curl): $hop2Ok ($n2; $c2)"
  } else {
    $n2 = Fetch-Net $u2 "$Work\net-hop2.json"; $c2 = Fetch-Curl $u2 "$Work\curl-hop2.json" "T3-curl-hop2"
    $hop2Ok = ($n2 -match "404") -and ($c2 -match "http 404")
    $hop2Said = "404 as there is no fix$(if ($HandApply) { ' served (twohophand)' }) (.NET, curl): $hop2Ok ($n2; $c2)"
  }
  $routeOk = $loopOnly -and $net1 -and $curl1 -and $hop2Ok -and (Wait-Log ([regex]::Escape("https GET $Prefix$OldPath/$FeedFile 200")) 5)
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
  if ($ServeApi) {
    $apiTag = if ($Lent) { "twohoplent" } else { "twohoppa" }
    $apiAddrs = @([System.Net.Dns]::GetHostAddresses($ApiHost) | ForEach-Object { "$_" })
    $apiLoop = $apiAddrs.Count -gt 0 -and @($apiAddrs | Where-Object { $_ -notin @("127.0.0.1", "::1") }).Count -eq 0
    $ping = Fetch-Curl "https://$ApiHost/__drill/ping" "$Work\curl-api-ping.json" "T3-curl-api-ping"
    $apiOk = $apiLoop -and ($ping -match "exit 0 http 200") -and (Wait-Log ([regex]::Escape("api GET /__drill/ping 200")) 5)
    Verdict "T3" "${apiTag}: $ApiHost resolves to loopback only and the drill's API answers it over a trusted TLS" $apiOk "addresses $($apiAddrs -join ','); curl.exe Schannel with revocation: $ping"
    if (-not $apiOk) { throw "the API's loopback route is not shown: the released app is not started" }
  }
  $script:LogMark = @(Log-Lines).Count
  }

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
  # (realhop: no account is written: a made-up bearer would be sent to the channel's real service once nothing blocks it)
  if ($Real) { Verdict "T4" "realhop: no account is written into the released app (signed out, as it ships)" $true } else {
  foreach ($mode in @("write", "verify")) {
    $res = Join-Path $Work "seed-$mode.json"
    $e = Run-Bounded "T4-electron-$mode" $ElectronExe @($SeedBundle) 180 @{ DRILL_MODE = $mode; DRILL_USER_DATA = $ElectronData; DRILL_RESULT = $res; DRILL_AUDIENCE = "https://$ApiHost"; ELECTRON_RUN_AS_NODE = $null }
    $j = if (Test-Path -LiteralPath $res) { Get-Content -Raw -LiteralPath $res | ConvertFrom-Json } else { $null }
    Verdict "T4" "Electron's SecureSessionStore ($mode) reads back the made-up account" ($e.Code -eq 0 -and $j -and $j.ok -eq $true) $(if ($j) { $j | ConvertTo-Json -Compress } else { "exit $($e.Code)" })
  }
  }
  # (realhop: the seed that writes the drill's settings is not run (signed out, as it ships): nothing to follow)
  if ($Real) { Verdict "T4" "realhop: the drill's settings are not written (no seed), so the settings import is not followed" $true } else { Settings-Record "T4"; Core-Record "T4" }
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
  # (twohoplent: what the Electron app's station keeps of an account the Workspace lent it, as the station's share module
  # places one (systems/station/src/share/index.ts `placeProfile`): the profile in its config.json, borrowed from the
  # Workspace's host `salix:<the connection file's name>`, and that share in share\state.json. The takeover moves the
  # folder over as it is. A made-up key: nothing runs on it)
  if ($Lent) {
    $St = Join-Path $ElectronData "station"
    New-Item -ItemType Directory -Force -Path (Join-Path $St "share") | Out-Null
    $shareId = "sh-drilllent0001"
    $cfg = [ordered]@{ profiles = @([ordered]@{ id = $shareId; name = $LentProfile; runtime = "claude"; credential = "api_key"; source = "anthropic"; key = "drill-made-up-key"; home = "homes/$shareId"; env = @{}; share = [ordered]@{ id = $shareId; borrowed = $true; host = "salix:$WsDir" } }) }
    [System.IO.File]::WriteAllText((Join-Path $St "config.json"), ($cfg | ConvertTo-Json -Depth 6))
    $state = [ordered]@{ hosted = @{}; borrowed = [ordered]@{ $shareId = [ordered]@{ version = 1; hash = ""; kind = "profile"; name = $LentProfile; host = "salix:$WsDir"; allow = $null } }; moved = @{} }
    [System.IO.File]::WriteAllText((Join-Path $St "share\state.json"), ($state | ConvertTo-Json -Depth 6))
    Verdict "T4" "twohoplent: the Electron app's station keeps an account the Workspace lent it, under salix:$WsDir" $true "profile '$LentProfile' (claude)"
  }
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
  if ($Hop1Override) { $psi.Environment["COMMA_UPDATE_URL"] = "http://127.0.0.1:18080$Prefix$OldPath/"; $Hop1Scheme = "http" }
  $Summary["hop1_address"] = $(if ($Hop1Override) { "COMMA_UPDATE_URL (loopback http)" } else { "its own, unchanged" })
  $Hops.hop1.address = $(if ($Hop1Override) { "overridden: COMMA_UPDATE_URL, loopback http" } else { "its own https address, unchanged" })
  $Hops.hop1.before = Sq-Version
  if ($Real) { $Summary["hop1_address"] = "its own, unchanged (realhop: the real release host)"; $Hops.hop1.address = "its own https address, the real release host"; $Hops.hop1.run = "real" }
  $Pk = Join-Path $InstallRoot "packages"
  $PkBefore = @(if (Test-Path -LiteralPath $Pk) { Get-ChildItem -LiteralPath $Pk -File -Filter "*.nupkg" | ForEach-Object Name })
  $null = [System.Diagnostics.Process]::Start($psi)
  if ($Real) {
    # (the download done: a full package in packages\ of a version newer than the installed one, its size the same
    # three looks in a row. Velopack writes the full package it builds from deltas under the same name, so a delta
    # file is never the result)
    $new = $null; $ver = ""; $last = -1L; $same = 0
    $d = Real-Until $RealWaitSeconds
    while ((Get-Date) -lt $d) {
      $c = @(if (Test-Path -LiteralPath $Pk) { Get-ChildItem -LiteralPath $Pk -File -Filter "*-full.nupkg" | Where-Object { $_.Name -cmatch $script:FullNupkgRegex -and (Ver-Compare $Matches[1] $Hops.hop1.before) -gt 0 } })
      if ($c.Count) {
        $f = @($c | Sort-Object Length -Descending)[0]
        if ($f.Length -gt 0 -and $f.Length -eq $last) { $same++ } else { $same = 0; $last = $f.Length }
        if ($same -ge 3) { $new = $f; $null = $f.Name -cmatch $script:FullNupkgRegex; $ver = $Matches[1]; break }
      }
      Start-Sleep -Seconds 2
    }
    $gotS = [int]$sw.Elapsed.TotalSeconds
    $Trans = [pscustomobject]@{ version = $ver; file = $(if ($new) { $new.Name } else { "" }); size = $(if ($new) { $new.Length } else { 0 }); sha256 = $(if ($new) { (Get-FileHash -LiteralPath $new.FullName -Algorithm SHA256).Hash } else { "" }); exes = @() }
    $Hops.hop1.version = $ver
    $Summary["real_hop1"] = [ordered]@{ file = $Trans.file; version = $ver; size = $Trans.size; sha256 = $Trans.sha256; downloaded_after_s = $gotS; packages_before = $PkBefore }
    $Summary["real_hop1"]["packages_now"] = @(if (Test-Path -LiteralPath $Pk) { Get-ChildItem -LiteralPath $Pk -File -Filter "*.nupkg" | ForEach-Object { "$($_.Name) $($_.Length)" } })
    foreach ($l in Velopack-Evidence) { Say "velopack: $l" }
    Verdict "T5" "realhop: the released app, untouched, downloads exactly the bridge $($Expect.v1) (SHA-256 $($Expect.s1)) from its own address within $RealWaitSeconds s" ([bool]$new -and $ver -ceq $Expect.v1 -and $Trans.sha256 -ieq $Expect.s1) "after $gotS s: $($Trans.file) ($($Trans.size) bytes, $($Trans.sha256)); packages\ now: $($Summary['real_hop1']['packages_now'] -join ', '); Velopack's warnings and errors: $((Velopack-Errors) -join ' || ')"
    if (-not ($new -and $ver)) { throw "realhop: no newer full package came within $RealWaitSeconds s" }
  } else {
  $asked = Wait-Log ([regex]::Escape("$Hop1Scheme GET $Prefix$OldPath/$FeedFile 200")) 300
  Verdict "T5" "the released app asks $($Summary['hop1_address']) update URL, served on loopback" $asked "after $([int]$sw.Elapsed.TotalSeconds) s; Velopack's warnings and errors: $((Velopack-Errors) -join ' || ')"
  if (-not $asked) { throw "the released app never asked the loopback feed (see Velopack's lines above: TLS?)" }
  $Got = Join-Path $InstallRoot "packages\$($Trans.file)"
  $d = (Get-Date).AddSeconds(600)
  while ((Get-Date) -lt $d -and -not ((Test-Path -LiteralPath $Got) -and (Get-Item -LiteralPath $Got).Length -eq $Trans.size)) { Start-Sleep -Seconds 2 }
  Start-Sleep -Seconds 3
  $gotSha = if (Test-Path -LiteralPath $Got) { (Get-FileHash -LiteralPath $Got -Algorithm SHA256).Hash } else { "" }
  Verdict "T5" "it downloads the transition package, its feed's SHA-256" ($gotSha -ieq $Trans.sha256) "after $([int]$sw.Elapsed.TotalSeconds) s: $gotSha"
  }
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
  if ($HoldSeconds -gt 0) {
    $heldFile = Join-Path $ElectronData "synchronicity\drill-held.bin"
    $script:Hold = Start-ThreadJob -ArgumentList $heldFile, $HoldSeconds, (Join-Path $Logs "T5-hold.txt") -ScriptBlock {
      param($file, $secs, $log)
      $fs = [System.IO.File]::Open($file, "OpenOrCreate", "ReadWrite", [System.IO.FileShare]::Read)
      Add-Content -LiteralPath $log -Value "$([DateTime]::UtcNow.ToString('o')) held $file (no delete sharing) for $secs s"
      Start-Sleep -Seconds $secs
      $fs.Dispose()
      Add-Content -LiteralPath $log -Value "$([DateTime]::UtcNow.ToString('o')) let go"
    }
    $d = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $d -and -not (Test-Path -LiteralPath (Join-Path $Logs "T5-hold.txt"))) { Start-Sleep -Milliseconds 100 }
  }
  Settings-Rebase "T5"
  Core-Rebase "T5"
  Log-Mark "T6"
  $Hop1At = Get-Date
  Add-Content -LiteralPath $WatchLog -Value "hop 1 restart (the stub started) at $($Hop1At.ToString('HH:mm:ss.fff'))"
  $null = Run-Bounded "T5-stub-start" (Join-Path $InstallRoot $ExeName) @() 20
  $Hops.hop1.applied = Wait-Sq $Trans.version 180
  $Hops.hop1.after = Sq-Version
  Verdict "T5" "current\sq.version becomes $($Trans.version) within 180 s" $Hops.hop1.applied "now '$(Sq-Version)'"
  $appliedSays = Velopack-Says ("Package version " + [regex]::Escape($Trans.version) + " applied successfully") 30
  Verdict "T5" "Velopack's log says $($Trans.version) applied successfully" $appliedSays "warnings and errors: $((Velopack-Errors) -join ' || ')"
  if ($Real) { $Summary["real_hop1"]["applied_after_restart"] = $Hops.hop1.applied; $Summary["real_hop1"]["after"] = $Hops.hop1.after }
  if ($Real) {
    $Summary["real_hop1"]["velopack_lines"] = @(Velopack-Evidence)
    foreach ($l in $Summary["real_hop1"]["velopack_lines"]) { Say "velopack: $l" }
    # (realhop: a hop 1 that failed ends the drill here; nothing after it can be judged)
    if (-not ($Hops.hop1.applied -and $appliedSays)) { throw "realhop: hop 1 did not apply $($Trans.version)" }
  }

  if ($Real -and (Pion-Number $Hops.hop1.version) -lt 0) {
    $script:RealHop1Only = $true; $script:Stopped = $true
    throw "realhop: hop 1 brought $($Hops.hop1.version), not a Pion build: no takeover or hop 2 to look at"
  }
  # ---- T6. The takeover -------------------------------------------------------------------------------------------
  Section "T6. takeover"
  # (the observer's record, read once it holds a settled journal or 300 s after the restart: every time below is the
  # restart's own timestamp to when the observer saw it, unrounded until shown)
  $restartUtc = $Hop1At.ToUniversalTime()
  $Obs = {
    @(if (Test-Path -LiteralPath $JournalLog) { foreach ($l in (Read-Shared $JournalLog) -split "`r?`n") { if ($l -and -not $l.StartsWith("#")) { $ts, $raw = $l -split " ", 2; $j = $null; try { $j = $raw | ConvertFrom-Json } catch { }; [pscustomobject]@{ t = ([DateTime]::Parse($ts, $null, [System.Globalization.DateTimeStyles]::RoundtripKind) - $restartUtc).TotalSeconds; raw = $raw; j = $j } } } })
  }
  # (realhop: signed out, so the folders alone: the login's state is said as it is)
  $Ok = { param($x) $x.j -and ($Real -or "$($x.j.login.state)" -ceq "imported") -and "$($x.j.dirs.state)" -ceq "committed" }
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
  if ($Real) { Verdict "T6" "realhop: the takeover's login state, signed out (said, not judged)" $true "as seen by 90 s: $(if ($at90.Count) { $at90[0].raw } else { 'nothing seen' })" } else {
  Verdict "T6" "the transition build took the Electron app's sign-in over within 90 s of the restart (electron-handoff.json: login imported)" ($at90.Count -and "$($at90[0].j.login.state)" -ceq "imported") "read $($Summary['journal_read_mode'] -join ' '); as seen by 90 s: $(if ($at90.Count) { $at90[0].raw } else { 'nothing seen' }); trail: $($trail -join ' || ')"
  }
  Verdict "T6" "the takeover succeeds ($(if ($Real) { 'folders committed' } else { 'login imported, folders committed' })) within 30 s of the restart" ($okAt.Count -and (& $Within $okAt[0].t 30.0)) "$($Summary['takeover_settled_s'])$(if ($endAt.Count) { "; first ended state $($endAt[0].j.dirs.state) ($($endAt[0].j.dirs.reason)) at $('{0:0.0}' -f $endAt[0].t) s" })"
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
  if ($Real) { Verdict "T6" "realhop: no account in the vault (none was there to take)" (-not (Vault-Holds)) } else { Verdict "T6" "the vault opens and holds the made-up account" (Vault-Holds) }
  Check-Device "T6"
  Check-Drive "T6"
  Check-Shortcuts "T6"
  Check-Station "T6" $Hop1At
  Check-CacheOpened "T6" (Cache-LogRequired "T6")
  if (-not $Real) { Check-Settings "T6"; Check-Core "T6" }
  $TakeoverPid = if ($HoldSeconds -gt 0) { $r = Hop2-Json "running.json"; if ($r) { "$($r.pid)" } else { "" } } else { "" }
  if ($Lent) { Check-Lent "L" }
  if ($RestMinutes -gt 0) { Measure-Rest "R" $RestMinutes }

  # ---- T7. Hop 2: the transition build finds the fix at its own feed and applies it at its next start --------------
  # (twohoplent ends with its own checks: hop 2 is the plain twohop's)
  if (-not $Lent) {
  Section "T7. hop 2"
  if ($Real) { $asked2 = $true; $Hops.hop2.run = "real"; $Hops.hop2.address = "its own https address, the real release host" } else {
  $asked2 = Wait-Log ([regex]::Escape("https GET $Prefix$InheritPath/$FeedFile ")) 300
  # (when the transition build first asked, by the server's own clock, from the restart: red past 30 s)
  $firstAsk = @(Log-Lines | Select-Object -Skip $script:LogMark | Where-Object { $_ -cmatch [regex]::Escape("https GET $Prefix$InheritPath/$FeedFile ") } | Select-Object -First 1)
  $askS = if ($firstAsk.Count) { ([DateTimeOffset]::Parse(($firstAsk[0] -split " ", 2)[0]).UtcDateTime - $Hop1At.ToUniversalTime()).TotalSeconds } else { $null }
  $Summary["first_update_check_s"] = $(if ($null -ne $askS) { [math]::Round($askS, 1) } else { "never" })
  Verdict "T7" "the transition build asks its own feed, served on loopback" $asked2 "first asked $($Summary['first_update_check_s']) s after the restart (server clock)"
  Verdict "T7" "the transition build first asks for updates within 30 s of the restart" ($null -ne $askS -and (& $Within $askS 30.0)) "$($Summary['first_update_check_s']) s"
  }
  if ($FixPkg -and $HandApply) {
    Hand-Apply
  } elseif ($FixPkg -or $Real) {
    $Ledger = Join-Path $PionData "velopack-candidate.json"
    $lj = $null
    $d = $(if ($Real) { Real-Until $RealWaitSeconds } else { (Get-Date).AddSeconds(600) })
    while ((Get-Date) -lt $d) {
      if (Test-Path -LiteralPath $Ledger) { try { $lj = Read-Shared $Ledger | ConvertFrom-Json } catch { $lj = $null } }
      if ($lj -and "$($lj.state)" -ceq "ready") { break }
      Start-Sleep -Seconds 1
    }
    if ($Real) {
      $FixPkg = [pscustomobject]@{ version = $(if ($lj) { "$($lj.version)" } else { "" }); file = $(if ($lj) { "$($lj.file)" } else { "" }) }
      $Hops.hop2.version = $FixPkg.version
      $Summary["real_hop2"] = [ordered]@{ ledger = $lj; ready_after_s = [int]((Get-Date) - $Hop1At).TotalSeconds }
      $ready = [bool]($lj -and "$($lj.state)" -ceq "ready")
      $gotSha2 = $(if ($lj -and $lj.PSObject.Properties["sha256"]) { "$($lj.sha256)" } else { "" })
      $live = $null
      if ($ready -and $AllowVerifiedFeedAdvance -and (Pion-Number $FixPkg.version) -gt (Pion-Number $Expect.v2)) {
        $feedTmp = Join-Path $Work "live-follow-up-feed.json"
        try { Real-Get "$Base$InheritPath/$FeedFile" $feedTmp (Real-ReadCap); $live = Get-Content -Raw -LiteralPath $feedTmp | ConvertFrom-Json } catch { $live = $null; Say "the live follow-up feed: $($_.Exception.Message)" } finally { Remove-Item -LiteralPath $feedTmp -Force -ErrorAction SilentlyContinue }
      }
      $m2 = Test-RealHop2 $FixPkg.version $gotSha2 $Expect.v2 $Expect.s2 ([bool]$AllowVerifiedFeedAdvance) $live
      # (the feed is a pointer that a later publish moves on, and an edge may still serve an older one: the version's
      # own package, never rewritten once published, settles it)
      if (-not $m2.ok -and $ready -and $AllowVerifiedFeedAdvance -and (Pion-Number $FixPkg.version) -gt (Pion-Number $Expect.v2) -and $gotSha2 -match '^[0-9A-Fa-f]{64}$') {
        $pubSha = ""
        $tmp = Join-Path $Work "published-$($FixPkg.version).nupkg"
        try {
          Real-Get "$Base$InheritPath/$($Paths.NupkgPrefix)$($FixPkg.version)$($Paths.NupkgSuffix)" $tmp (Real-ReadCap)
          $pubSha = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
        } catch { Say "the published package of $($FixPkg.version): $($_.Exception.Message)" } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        $m2 = Test-RealHop2 $FixPkg.version $gotSha2 $Expect.v2 $Expect.s2 ([bool]$AllowVerifiedFeedAdvance) $live $pubSha
      }
      $Summary["real_hop2"]["match"] = $m2.note
      Verdict "T7" "realhop: the bridge downloads the follow-up $($Expect.v2) (SHA-256 $($Expect.s2))$(if ($AllowVerifiedFeedAdvance) { ', or a newer one the live feed holds as is,' }) from its own address and its ledger says ready within $RealWaitSeconds s" ($ready -and $m2.ok) "$($m2.note); $(if ($lj) { $lj | ConvertTo-Json -Compress } else { 'no ledger' })"
      if (-not ($lj -and "$($lj.state)" -ceq "ready")) { throw "realhop: hop 2 never got ready" }
    } else {
    $got2 = Wait-Log ([regex]::Escape("https GET $Prefix$InheritPath/$($FixPkg.file) 200")) 5
    Verdict "T7" "it downloads the fix and its ledger says ready" ($got2 -and $lj -and "$($lj.state)" -ceq "ready") $(if ($lj) { $lj | ConvertTo-Json -Compress } else { "no ledger" })
    }
    if ($Hop2Fault) { Invoke-Hop2Fault $Hop2Fault } else {
    if ($RestartNow) { Invoke-RestartNow } else {
    # (no button is clicked: the program is ended and started again, and its start hands the ready fix to Update.exe)
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -ieq (Join-Path $InstallRoot "current\$ExeName") })) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
    $Hops.hop2.before = Sq-Version
    if (-not $Real) { Core-Own "T7" }
    Log-Mark "T7"
    $Hop2SrvMark = @(Log-Lines).Count
    $Hop2At = Get-Date
    $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
    }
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
    if (-not $Real) { Verdict "T7" "the vault still opens and holds the account after the fix" (Vault-Holds) }
    Check-Device "T7"
    Check-Drive "T7"
    Check-Shortcuts "T7"
    Check-Station "T7" $Hop2At
    Check-CacheOpened "T7" (Cache-LogRequired "T7")
    if (-not $Real) { Check-Settings "T7"; Check-Core "T7" }
    # (the final version told the same by the install, the running process and the build itself)
    $bj = Join-Path $InstallRoot "current\resources\build.json"
    $built = if (Test-Path -LiteralPath $bj) { try { (Read-Shared $bj | ConvertFrom-Json).version } catch { "" } } else { "" }
    # (the process by its own path, not by what running.json says of itself: the install's main program)
    $live = if ($run) { Get-Process -Id $run.pid -ErrorAction SilentlyContinue } else { $null }
    $script:FinalOnline = $run -and "$($run.sqVersion)" -ceq $FixPkg.version -and $live -and $live.Path -and ([System.IO.Path]::GetFullPath($live.Path) -ieq [System.IO.Path]::GetFullPath((Join-Path $InstallRoot "current\$ExeName")))
    Verdict "T7" "the final version is identifiable: sq.version, running.json and build.json all say $($FixPkg.version), its process running" ($script:FinalOnline -and (Sq-Version) -ceq $FixPkg.version -and $built -ceq $FixPkg.version) "sq.version '$(Sq-Version)', running.json '$(if ($run) { $run.sqVersion })', build.json '$built'"
    if ($Unified) { Invoke-UnifiedHop }
    if ($QuickChat) {
      Section "quick chat"
      $qo = if ($script:FinalOnline) { & pwsh -NoProfile -File (Join-Path $PSScriptRoot "quickchat-probe.ps1") -AppPid $live.Id -HostLogs (Join-Path $PionData "host\logs") 2>&1 } else { @("the final version is not running") }
      $qj = $null; try { $qj = (@($qo) | Where-Object { "$_" -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
      [System.IO.File]::WriteAllText((Join-Path $Logs "quickchat.json"), (Redact ((@($qo) | ForEach-Object { "$_" }) -join "`n")))
      $Summary["quickchat"] = $qj
      foreach ($ph in @("e1", "e2")) {
        $x = if ($qj -and $qj.PSObject.Properties[$ph]) { $qj.$ph } else { $null }
        Verdict "QC" "$($ph): a second window opens with the double Ctrl" ($x -and $x.windows_open -gt $x.windows_before) $(if ($x) { "windows before $($x.windows_before), open $($x.windows_open), after Esc $($x.windows_after_esc)" } else { "no probe: $(if ($qj -and $qj.PSObject.Properties['error']) { $qj.error } else { (@($qo) -join ' ') })" })
        Verdict "QC" "$($ph): every window takes messages while it is open (no HUNG, no NO-ANSWER)" ($x -and $x.open_probes -gt 0 -and $x.open_bad -eq 0) $(if ($x) { "$($x.open_bad) of $($x.open_probes) probes not answered" } else { "" })
        Verdict "QC" "$($ph): after Esc, every window takes messages 5 s in a row within 60 s" ($x -and "$($x.steady_after_esc_s)" -match '^\d+$') $(if ($x) { "steady $($x.steady_after_esc_s) s after Esc; $($x.after_bad) probes not answered meanwhile" } else { "" })
      }
      foreach ($l in @(if ($qj -and $qj.PSObject.Properties["log_lines"]) { $qj.log_lines })) { Say "host log: $l" }
    }
    if ($PointAsk) {
      Section "point to ask"
      $paReady = $false
      if ($script:FinalOnline) {
        $paUntil = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $paUntil) {
          if (@(Log-Lines | Select-Object -Skip $Hop2SrvMark | Where-Object { $_ -cmatch [regex]::Escape("api GET /v1/comma/workspaces 200") }).Count -gt 0) {
            $paReady = $true
            break
          }
          Start-Sleep -Milliseconds 500
        }
        if ($paReady) { Start-Sleep -Seconds 2 }
      }
      Verdict "PA" "the final build received live /v1/comma/workspaces from the loopback API (enabling Point to Ask)" $paReady "final_online=$($script:FinalOnline)"
      $po = if ($script:FinalOnline) { & pwsh -NoProfile -File (Join-Path $PSScriptRoot "pointask-probe.ps1") -AppPid $live.Id -HostLogs (Join-Path $PionData "host\logs") -PionData $PionData 2>&1 } else { @("the final version is not running") }
      $pj = $null; try { $pj = (@($po) | Where-Object { "$_" -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
      [System.IO.File]::WriteAllText((Join-Path $Logs "pointask.json"), (Redact ((@($po) | ForEach-Object { "$_" }) -join "`n")))
      $Summary["pointask"] = $pj
      . (Join-Path $PSScriptRoot "pointask-probe-check.ps1")
      foreach ($row in @(Test-PointAskProbe $pj)) {
        $detail = $row.detail
        if (-not $pj) {
          $rawErr = ((@($po) | ForEach-Object { "$_" }) -join " ").Trim()
          if ($rawErr) { $detail = "no probe JSON: $rawErr" }
        }
        Verdict "PA" $row.check ([bool]$row.ok) $detail
      }
      if ($pj -and $pj.PSObject.Properties["error"] -and $pj.error) {
        Verdict "PA" "pointask-probe.ps1 completed without unhandled error" $false "$($pj.error)"
      }
      foreach ($l in @(if ($pj -and $pj.PSObject.Properties["log_lines"]) { $pj.log_lines })) { Say "host log: $l" }
    }
    }
  } else {
    $Hops.hop2.address = "its own https address, unchanged: route only"
    Verdict "T7" "hop 2 not applied: no fix package was given" $true "the route and trust for it are shown above"
    $script:RouteOnlyReached = $asked2
  }
  if ($HoldSeconds -gt 0) { Log-Probe "T6" $TakeoverPid }
  }
  $Summary["requests"] = @(if (Test-Path -LiteralPath $SrvLog) { Get-Content -LiteralPath $SrvLog | ForEach-Object { ($_ -split " ", 2)[1] } })
} catch {
  if (-not $script:Stopped) { Verdict "drill" "ran to its end" $false $_.Exception.Message }
} finally {
  Section "end"
  # (the machine put back first: the hosts file and the throwaway root, whatever else fails after)
  try { if ($null -ne $HostsBefore) { [System.IO.File]::WriteAllText($Hosts, $HostsBefore); $null = & ipconfig /flushdns } } catch { Verdict "end" "the hosts file is put back" $false $_.Exception.Message }
  try { if ($RootCa) { $store = [System.Security.Cryptography.X509Certificates.X509Store]::new("Root", "LocalMachine"); $store.Open("ReadWrite"); $store.Remove($RootCa); $store.Close() } } catch { Verdict "end" "the throwaway root is removed" $false $_.Exception.Message }
  # (twohoplent: both read back from the machine, whatever happened above: the hosts file as it was, no line for either
  # name, and no root of the drill's name in LocalMachine\Root)
  if ($ServeApi) {
    $apiTag = if ($Lent) { "twohoplent" } else { "twohoppa" }
    $names = @($ApiHost) + @(if ($script:RelHost) { $script:RelHost })
    $now = $null; $why = ""
    try { $now = [System.IO.File]::ReadAllText($Hosts) } catch { $why = $_.Exception.Message }
    $left = @(if ($null -ne $now) { $now -split "`r?`n" | Where-Object { $l = $_; @($names | Where-Object { $l -cmatch ("(^|\s)" + [regex]::Escape($_) + "(\s|$)") }).Count } })
    Verdict "end" "${apiTag}: the hosts file is read back as it was before the drill, no line for $($names -join ' or ')" ($null -ne $now -and ($null -eq $HostsBefore -or $now -ceq $HostsBefore) -and $left.Count -eq 0) "$(if ($why) { "not read: $why" } else { "$($left.Count) such lines; same as before: $($null -eq $HostsBefore -or $now -ceq $HostsBefore)" })"
    $roots = @(); $why = ""
    try { $st = [System.Security.Cryptography.X509Certificates.X509Store]::new("Root", "LocalMachine"); $st.Open("ReadOnly"); try { $roots = @($st.Certificates | Where-Object { $_.Subject -ceq "CN=comma drill throwaway root" } | ForEach-Object Thumbprint) } finally { $st.Close() } } catch { $why = $_.Exception.Message }
    Verdict "end" "${apiTag}: no throwaway root of the drill is left in LocalMachine\Root (read back by its name)" (-not $why -and $roots.Count -eq 0) "$(if ($why) { "not read: $why" } else { "$($roots.Count) left $($roots -join ',')" })"
  }
  [System.IO.File]::WriteAllText((Join-Path $Work "watch.stop"), "stop")
  foreach ($jb in @($script:Watch, $script:JournalWatch, $script:Hold)) { if ($jb) { $null = Wait-Job $jb -Timeout 15; Remove-Job $jb -Force -ErrorAction SilentlyContinue } }
  # (only logs and named diagnostic files: the host folder also holds the in-app browser's partitions, never taken)
  try {
    Copy-Shared (Join-Path $InstallRoot "logs") (Join-Path $Logs "pion-install-logs") "*.log"
    Copy-Shared (Join-Path $PionData "logs") (Join-Path $Logs "pion-data-logs") "*.log"
    Copy-Shared (Join-Path $PionData "host\logs") (Join-Path $Logs "pion-host-logs") "*.log"
    Copy-Shared (Join-Path $PionData "station\run") (Join-Path $Logs "pion-station-run") "station.json"
    if (Test-Path -LiteralPath (Join-Path $Work "journal-observed.txt")) { Copy-Shared $Work (Join-Path $Logs "journal") "journal-observed.txt" }
  } catch { Verdict "end" "the program's logs are collected" $false $_.Exception.Message }
  # (the program's own account of the takeover: its host log lines that start with "handoff:", in order)
  $Summary["handoff_lines"] = @(Get-ChildItem -LiteralPath (Join-Path $Logs "pion-host-logs") -Recurse -File -Filter "*.log" -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match " handoff: " })
  foreach ($h in $Summary["handoff_lines"]) { Say "host log: $h" }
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
    elseif ($Real) { if ($script:RealHop1Only -and $Hops.hop1.applied) { "REALHOP HOP 1 ONLY: $($Hops.hop1.before) -> $($Hops.hop1.after) from the real address ($($Summary['real_hop1']['downloaded_after_s']) s to the package)" } elseif ($Hops.hop1.applied -and $Hops.hop2.applied -and $script:FinalOnline) { "REALHOP: ALL THE WAY PASSED (both hops from the real addresses)" } else { "NOT PASSED" } }
    elseif ($RestMinutes -gt 0) { "twohoprest: PASSED (takeover, lent accounts and $RestMinutes-min rest memory/CPU/VQ measurement)" }
    elseif ($Lent) { "twohoplent: PASSED (connected as the Electron app named the connection; the station finds the account lent for the Workspace)" }
    elseif ($BreakRoute) { if ($script:BreakStopped) { "twohopbreak: the route check stopped a wrong feed before anything was installed" } else { "NOT PASSED" } }
    elseif (-not $FixPkg) { if ($script:RouteOnlyReached) { "NOT the two hops: hop 2 shows its route only (no fix package)" } else { "NOT PASSED" } }
    elseif ($Hop2Fault) { if ($Hops.hop1.applied -and $Hops.hop2.applied -and $script:FinalOnline) { "HOP 2 UNDER $($Hop2Fault): PASSED" } else { "NOT PASSED" } }
    elseif ($HandApply) { if ($Hops.hop1.applied -and $Hops.hop2.applied -and $script:FinalOnline -and $script:BackApplied) { "HAND APPLY: PASSED (hop 1 applied, the fix applied by hand and running, the way back applied)" } else { "NOT PASSED" } }
    elseif ($RestartNow) { if ($Hops.hop1.applied -and $Hops.hop2.applied -and $script:FinalOnline) { "RESTART NOW: PASSED (hop 2 applied by the app's own button, the final version running)" } else { "NOT PASSED" } }
    elseif ($Unified) { if ($Hops.hop1.applied -and $Hops.hop2.applied -and $script:UnifiedDone) { "UNIFIED: PASSED (the bridge applied through Velopack, the build after it by Invar's updater, a broken one taken back)" } else { "NOT PASSED" } }
    elseif ($Hops.hop1.applied -and $Hops.hop2.applied -and $script:FinalOnline) { "ALL THE WAY: PASSED (both hops applied, the final version running)" }
    else { "NOT PASSED" }
  # (said as it is: hop 1 over the released app's real address and real certificate is not what an override shows)
  $Summary["not_shown"] = @(
    $(if ($Hop1Override) { "hop 1 over the released app's own https address and the release host's real certificate (its address was overridden)" })
    $(if ($Unified) { "the release's own signing key: the two packages' build.json has a key of this run in its place" })
    $(if ($RestartNow) { "the button in a build with an identity of its own, which installs through Invar's updater as it quits (UpdateAtQuit): the drill's packages update through Velopack" })
    $(Core-NotShown)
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
