# "Restart now" in a build with an identity of its own (comma-pion-windows-drill.yml, scenario restart-now-standalone):
# the route restart-now.ps1 does not show. Such a build updates through Invar's updater: the button asks the quit to
# apply the update as it ends (quit_flow.pion UpdateAtQuit, #8922), Invar starts the release's own NSIS installer with
# `--force-run --wait-pid <the app>` (win_update.h), and the installer puts the new build in place and opens it. An app
# that ends before Invar handed the update over still has it installed, but nothing opens it again: the defect #8922
# mends, red here at the hand-over and at the start of the new build.
#
#   pwsh windows-drill/restart-standalone.ps1 -Work <dir> -Source <dir> -Target <dir> [-Channel staging|prod]
#
# -Source, -Target: the comma-pion-<channel>-win-x64 artifacts (identity own) of two runs of the packaging workflow,
# the target's build number the larger; nothing in them is changed, only the installed source's update key. The source
# is the build whose button is pressed, so it is the one that must have #8922. Steps: both releases are what their build.json says; the source's installer is
# run silently and every program of either build has its outbound connections blocked; the source runs signed in to
# stub_api.py (made-up account lin@example.com) with the target's installer served on loopback as its update feed, under
# a manifest signed by a throwaway key that is pinned in the installed source's build.json (standalone-feed.mjs)
# (COMMA_UPDATE_FEED, which the reopened app is handed too); its button is invoked once through UI Automation; the rest
# is only watched. Nothing here ends or starts the app after the press, and there is no other way in: no button, no pass.
# The source runs on the dev channel's data folder (--api-base is that channel's); the installer opens the new build
# with no arguments, so it comes up on its own channel's folder, signed out. For a throwaway runner: it installs for the
# current user and adds firewall rules.
param(
  [Parameter(Mandatory = $true)][string]$Work,
  [Parameter(Mandatory = $true)][string]$Source,
  [Parameter(Mandatory = $true)][string]$Target,
  [string]$SourceRun = "",
  [string]$TargetRun = "",
  [ValidateSet("staging", "prod")][string]$Channel = "staging"
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# A packaging run's own-identity release in $Dir: its build.json's words, its installer and zip.
function Read-Release([string]$Dir, [string]$What) {
  $buildFile = Join-Path $Dir "build.json"
  if (-not (Test-Path -LiteralPath $buildFile -PathType Leaf)) { throw "$($What): no build.json in $Dir (an own-identity win-x64 artifact has one)" }
  $build = Get-Content -Raw -Encoding utf8 -LiteralPath $buildFile | ConvertFrom-Json
  if ("$($build.file)" -cnotmatch '^[A-Za-z0-9._-]+-x64-win\.exe$') { throw "$($What): build.json names '$($build.file)', not an x64 Windows installer" }
  $setup = Join-Path $Dir $build.file
  $zip = $setup -replace '\.exe$', '.zip'
  foreach ($f in @($setup, $zip)) { if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "$($What): no $(Split-Path -Leaf $f)" } }
  [pscustomobject]@{ dir = $Dir; setup = $setup; zip = $zip; code = [long]$build.build; version = "$($build.version)"; sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $setup).Hash }
}

# $Release in a feed folder of its own, $Dir: its installer and a manifest of it, `release.json`, not signed yet.
function New-Feed($Release, [string]$Dir) {
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  Copy-Item -LiteralPath $Release.setup -Destination $Dir
  $words = [ordered]@{ version = $Release.version; versionCode = $Release.code; file = (Split-Path -Leaf $Release.setup); sha256 = $Release.sha256.ToLowerInvariant(); size = (Get-Item -LiteralPath $Release.setup).Length }
  [System.IO.File]::WriteAllText((Join-Path $Dir "release.json"), ($words | ConvertTo-Json))
}

# The source must be older than the target: the app takes only a newer build.
function Assert-Newer($From, $To) {
  if ($To.code -le $From.code) { throw "the target's build $($To.code) is not newer than the source's $($From.code)" }
}

# The package in a release's zip: each program's path in the install folder, and Comma.exe's SHA-256.
function Read-Package([string]$Zip) {
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $z = [System.IO.Compression.ZipFile]::OpenRead($Zip)
  try {
    $programs = @(); $sha = ""
    foreach ($e in $z.Entries) {
      if ($e.FullName -notmatch '^[^/]+/(.+\.exe)$') { continue }
      $rel = $Matches[1]
      $programs += $rel
      if ($rel -ceq "Comma.exe") { $s = $e.Open(); try { $sha = (Get-FileHash -Algorithm SHA256 -InputStream $s).Hash } finally { $s.Dispose() } }
    }
  } finally { $z.Dispose() }
  if (-not $sha) { throw "no Comma.exe in $Zip" }
  [pscustomobject]@{ programs = $programs; app_sha256 = $sha }
}

# What Invar's host said in host-update.log ($Lines, those since the press): when it handed the update to the installer.
function Read-HandOver([string[]]$Lines) {
  foreach ($l in $Lines) {
    if ($l -cmatch '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) .+-x64-win(\.raw)?\.exe run: this one quits\s*$') {
      return [datetime]::ParseExact($Matches[1], "yyyy-MM-ddTHH:mm:ssZ", [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]"AssumeUniversal,AdjustToUniversal").ToLocalTime()
    }
  }
  $null
}

# What was seen, judged: restart-now.ps1's rows with the installer in Update.exe's place, then this route's own two.
function Test-RestartStandalone($Seen, $Want, [double]$QuitLimitS, [double]$SteadyS, [double]$SilentS) {
  $by = @{ updater = "the release's installer"; how = "force-run"; handed = "the button has Invar hand the update to the installer, to open the app again (host-update.log; --force-run --wait-pid the app)"; forced = "the installer's end of it" }
  Test-RestartNow $Seen $QuitLimitS $SteadyS $SilentS $by
  $row = { param($Check, $Ok, $Detail) [pscustomobject]@{ check = $Check; ok = [bool]$Ok; detail = "$Detail" } }
  & $row "the new build is opened by the installer" ($Seen.installer_pid -gt 0 -and "$($Seen.new_parent)" -ceq "$($Seen.installer_pid)") "installer $($Seen.installer_pid), the new process's parent $($Seen.new_parent)"
  & $row "the folder holds build $($Want.code) and the very Comma.exe of its package" ("$($Seen.installed_code)" -ceq "$($Want.code)" -and "$($Seen.installed_sha256)" -ieq $Want.app_sha256) "build $($Seen.installed_code), Comma.exe $($Seen.installed_sha256)"
}

$From = Read-Release $Source "source"
$To = Read-Release $Target "target"
Assert-Newer $From $To
$FromPackage = Read-Package $From.zip
$ToPackage = Read-Package $To.zip

New-Item -ItemType Directory -Force -Path $Work | Out-Null
$Work = (Resolve-Path $Work).Path
$Logs = Join-Path $Work "logs"
New-Item -ItemType Directory -Force -Path $Logs | Out-Null
$Prod = $Channel -ceq "prod"
$AppId = $(if ($Prod) { "surf.comma.desktop.pion" } else { "surf.comma.desktop.pion.staging" })
$ExeName = "Comma.exe"
$InstallRoot = Join-Path $env:LOCALAPPDATA "Programs\$(if ($Prod) { 'Comma Pion' } else { 'Comma Pion Staging' })"
$Exe = Join-Path $InstallRoot $ExeName
$HostData = Join-Path $env:LOCALAPPDATA $AppId
$HostUpdateLog = Join-Path $HostData "updater\host-update.log"
# (the source's data folder, the dev channel's; the new build's, its own channel's)
$PionData = Join-Path $env:LOCALAPPDATA "Comma Pion\dev"
$NewData = Join-Path $env:LOCALAPPDATA "Comma Pion\$Channel"
$RealLocal = $env:LOCALAPPDATA
$Results = [System.Collections.Generic.List[object]]::new()
$Summary = [ordered]@{ scenario = "restart-now-standalone"; channel = $Channel
  source = [ordered]@{ run = $SourceRun; version = $From.version; code = $From.code; sha256 = $From.sha256 }
  target = [ordered]@{ run = $TargetRun; version = $To.version; code = $To.code; sha256 = $To.sha256 } }

# (the package's analytics key is public, but not for a log; the account and its bearer are made up)
function Redact([string]$Text) { ($Text -creplace 'phc_[A-Za-z0-9_-]{20,}', '<redacted>') -creplace 'bearer-smoke-[A-Za-z0-9-]+', '<redacted>' }
function Say([string]$Text) { Write-Host (Redact $Text) }
function Section([string]$Name) { Write-Host ""; Write-Host "==== $Name" }
function Verdict([string]$Step, [string]$Check, [bool]$Ok, [string]$Detail = "") {
  $Detail = Redact $Detail
  $Results.Add([ordered]@{ step = $Step; check = $Check; ok = $Ok; detail = $Detail })
  Write-Host "[$(if ($Ok) { 'PASS' } else { 'FAIL' })] $Step :: $Check$(if ($Detail) { " ($Detail)" })"
}
# (a check nothing after it can do without)
function Need([string]$Step, [string]$Check, [bool]$Ok, [string]$Detail = "") { Verdict $Step $Check $Ok $Detail; if (-not $Ok) { throw "stopped: $Check" } }
function Read-Shared([string]$Path) {
  $fs = [System.IO.File]::Open($Path, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
  try { [System.IO.StreamReader]::new($fs).ReadToEnd() } finally { $fs.Dispose() }
}
function Update-Lines() { if (Test-Path -LiteralPath $HostUpdateLog) { @((Read-Shared $HostUpdateLog) -split "`r?`n" | Where-Object { $_ }) } else { @() } }
function Installed-Code() { try { "$((Read-Shared (Join-Path $InstallRoot 'resources\build.json') | ConvertFrom-Json).versionCode)" } catch { "none: $($_.Exception.Message)" } }
function Installed-Sha() { try { (Get-FileHash -Algorithm SHA256 -LiteralPath $Exe).Hash } catch { "none: $($_.Exception.Message)" } }

. (Join-Path $PSScriptRoot "firewall.ps1")
. (Join-Path $PSScriptRoot "hop2-faults.ps1")
. (Join-Path $PSScriptRoot "restart-now.ps1")
# (the installer waits 30 s for the app it was told of, then ends it with exit code 1: package-win.ps1)
$InstallerWaitS = 30.0

# A python server on loopback, its port read from the first line $Pattern matches.
function Start-Loopback([string]$Name, [string[]]$Arguments, [string]$Pattern) {
  $out = Join-Path $Logs "$Name-out.txt"; $err = Join-Path $Logs "$Name-err.txt"
  $p = Start-Process -FilePath "python" -ArgumentList $Arguments -PassThru -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden
  $script:Servers += $p
  $port = ""
  $until = (Get-Date).AddSeconds(20)
  while (-not $port -and -not $p.HasExited -and (Get-Date) -lt $until) {
    Start-Sleep -Milliseconds 200
    if ((Read-Shared $out) -match $Pattern) { $port = $Matches[1] }
  }
  Need "3" "the $Name server is up on loopback" ([bool]$port) "port $port"
  "http://127.0.0.1:$port"
}

# The field on screen in $Window named one of $Words; none: $null.
function Named-Field([IntPtr]$Window, [string[]]$Words) {
  if ($Window -eq [IntPtr]::Zero) { return $null }
  try {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($Window)
    $isEdit = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)
    foreach ($e in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $isEdit)) { if ($e.Current.Name -cin $Words) { return $e } }
  } catch { }
  $null
}

# Whether the scripted API was asked $What ("<METHOD> <path>", its log of each request).
function Api-Asked([string]$What) { try { (Read-Shared (Join-Path $Logs "api-err.txt")).Contains($What) } catch { $false } }

function Type-Text([string]$Text) { Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.SendKeys]::SendWait($Text) }

# One step of the sign-in by the pointer and the keys, where the window's widgets are not told: the page's address field
# and its button by where they stand (as drivelist.ps1), then the code, whose field has the keys once it is there.
function Sign-InByHand([IntPtr]$Window) {
  $null = [RestartWin]::Front($Window)
  Start-Sleep -Milliseconds 300
  if (Api-Asked "POST /v1/comma/auth/email/login") { Type-Text "424242"; Start-Sleep -Milliseconds 400; [RestartWin]::Enter() }
  else {
    [RestartWin]::Click($Window, 0.5, 0.575, 0, 0); Start-Sleep -Milliseconds 400
    Type-Text "^a"; Type-Text "lin@example.com"; Start-Sleep -Milliseconds 400
    [RestartWin]::Click($Window, 0.5, 0.645, 0, 0)
  }
  Start-Sleep -Seconds 3
}

# Signed in on the scripted API as a person does: the address, then the code it always takes, through UI Automation;
# by hand where the page's widgets are still not told after the window was restored twice (the sign-in is not what this
# drill is about; the button is, and has no such way). `ok` once the API served the account, `by` how, `restored` times.
function Sign-In([int]$AppPid) {
  $email = Restart-Words "auth_email_label"; $go = Restart-Words "auth_continue_email"; $code = Restart-Words "auth_verification_code_label"
  $said = [ordered]@{ ok = $false; by = "UI Automation"; restored = 0 }
  $n = 0
  $until = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $until) {
    if (Api-Asked "AUTH_OK POST /v1/comma/me/bootstrap") { $said.ok = $true; break }
    $w = [RestartWin]::Find($AppPid, $false)
    $c = Named-Field $w $code
    $f = if ($c) { $c } else { Named-Field $w $email }
    if ($f) {
      try {
        $null = [RestartWin]::Front($w)
        $f.SetFocus()
        $f.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($(if ($c) { "424242" } else { "lin@example.com" }))
        Start-Sleep -Milliseconds 500
        Say "sign-in: words put in a field through UI Automation; $(Restart-Uia $w)"
        $b = if ($c) { $null } else { Restart-Button $w $go }
        if ($b) { Restart-Invoke $b } elseif (Named-Field $w $(if ($c) { $code } else { $email })) { [RestartWin]::Enter() }
      } catch { Say "sign-in: $($_.Exception.Message)" }
      Start-Sleep -Seconds 3
      continue
    }
    $n++
    if ($w -ne [IntPtr]::Zero) {
      if ($n % 10 -ne 0 -or (Restart-Told $w)) { [RestartWin]::Nudge($w, $n) }
      elseif ($said.restored -lt 2) { Say "sign-in: $(Restart-Uia $w)"; [RestartWin]::Bounce($w); $said.restored++ }
      else { $said.by = "the pointer and the keys"; Sign-InByHand $w }
    }
    Start-Sleep -Milliseconds 500
  }
  [pscustomobject]$said
}

$script:Servers = @()
$Reached = $false
try {
  Section "1. the two releases"
  Verdict "1" "each installer is there as its build.json says, the target newer" $true "source $($From.version) ($($From.code)), target $($To.version) ($($To.code))"
  Need "1" "nothing of this app is installed yet" (-not (Test-Path -LiteralPath $InstallRoot)) $InstallRoot

  Section "2. the source installed, its programs and the target's kept off the network"
  Block-Outbound @(@($FromPackage.programs) + @($ToPackage.programs) | Sort-Object -Unique | ForEach-Object { Join-Path $InstallRoot ($_ -replace '/', '\') })
  $setup = Start-Process -FilePath $From.setup -ArgumentList "/S" -PassThru
  $null = $setup.Handle
  if (-not $setup.WaitForExit(300000)) { Stop-Process -Id $setup.Id -Force; throw "the source's installer did not end in 300 s" }
  Need "2" "the source's installer ends with 0" ($setup.ExitCode -eq 0) "exit code $($setup.ExitCode)"
  Need "2" "the folder holds the source's build" ((Installed-Code) -ceq "$($From.code)" -and (Installed-Sha) -ieq $FromPackage.app_sha256) "build $(Installed-Code), Comma.exe $(Installed-Sha)"

  Section "3. the source running, signed in, the target its feed's"
  # (each request it is asked, in its log: how the drill knows the sign-in went through)
  $env:STUB_VERBOSE = "1"
  $api = Start-Loopback "api" @("-u", "`"$(Join-Path (Split-Path -Parent $PSScriptRoot) 'stub_api.py')`"", "0") '(?m)^PORT (\d+)'
  Remove-Item Env:STUB_VERBOSE
  $feedDir = Join-Path $Work "feed"
  New-Feed $To $feedDir
  $said = & node (Join-Path $PSScriptRoot "standalone-feed.mjs") (Join-Path $InstallRoot "resources\build.json") (Join-Path $feedDir "release.json") $Channel
  Need "3" "the feed is signed by a key the installed source pins" ($LASTEXITCODE -eq 0) "$said"
  $feed = Start-Loopback "feed" @("-u", "-m", "http.server", "0", "--protocol", "HTTP/1.1", "--bind", "127.0.0.1", "--directory", "`"$feedDir`"") 'port (\d+)'
  $env:COMMA_UPDATE_FEED = "$feed/release.json"
  try { $app = Start-Process -FilePath $Exe -ArgumentList @("--api-base", $api) -WorkingDirectory $InstallRoot -PassThru } finally { Remove-Item Env:COMMA_UPDATE_FEED }
  # (its handle held from now: its end's time and exit code are read after it is gone)
  $null = $app.Handle
  # (UI Automation listens only once its window has been up a while, as in restart-now.ps1's runs, which are told the
  # widgets at once; listening from before the start, 2026-12-25, the sign-in page's were never told)
  $until = (Get-Date).AddSeconds(60)
  while (-not $app.HasExited -and $app.MainWindowHandle -eq [IntPtr]::Zero -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 250; $app.Refresh() }
  Start-Sleep -Seconds 3
  Restart-Types
  Say "the main window as the sign-in begins: $(Restart-Uia ([RestartWin]::Find($app.Id, $false)))"
  $signed = Sign-In $app.Id
  $Summary["sign_in"] = $signed
  $Summary["signed_in_shot"] = Hop2-Shot "restart-standalone-1-signed-in"
  Need "3" "signed in on the scripted API" $signed.ok "by $($signed.by), restored $($signed.restored) time(s); $(Restart-Uia ([RestartWin]::Find($app.Id, $false))); window: $(Restart-Named ([RestartWin]::Find($app.Id, $false)))"

  Section "4. the toast's button"
  $found = Restart-FindButton $app.Id
  $Summary["toast_shot"] = Hop2-Shot "restart-standalone-2-toast"
  Need "4" "the running app offers the update, its button '$($found.words -join "' or '")' on screen within $RestartButtonS s" ([bool]$found.button) "$($found.said); host-update.log: $(@(Update-Lines | Select-Object -Last 3) -join ' | ')"
  $before = @(Hop2-RootProcs)
  $mark = @(Update-Lines).Count
  $pressed = Get-Date
  $Reached = $true
  Restart-Invoke $found.button

  # (from here on only watched)
  $seen = [ordered]@{ old_pid = $app.Id; pressed_at = $pressed; handed_at = $null; how = ""; exit_at = $null; exit_code = $null; helpers_at_exit = @(); left = @(); update_code = $null; installer_pid = 0; installer_command = ""; new_pid = 0; new_parent = ""; new_at = $null; steady_s = 0.0; answered = 0; silent_s = 0.0; installed_code = ""; installed_sha256 = ""; crashes = @() }
  $setup = $null; $new = $null
  $until = $pressed.AddSeconds($RestartWatchS)
  while ((Get-Date) -lt $until) {
    if (-not $setup) {
      $c = Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%--updated%--wait-pid $($app.Id)%'" -ErrorAction SilentlyContinue | Where-Object { Restart-WaitsFor $_.CommandLine $app.Id } | Select-Object -First 1
      if ($c) {
        $setup = Get-Process -Id $c.ProcessId -ErrorAction SilentlyContinue
        if ($setup) { try { $null = $setup.Handle } catch { }; $seen.installer_pid = $setup.Id; $seen.installer_command = $c.CommandLine }
      }
    }
    if ($null -eq $seen.exit_at -and (Restart-Ended $app)) {
      $seen.exit_at = $app.ExitTime
      $seen.exit_code = $app.ExitCode
      # (what the quit left for the installer to end: told, not judged)
      $seen.helpers_at_exit = @(Hop2-RootProcs | Where-Object { $_.path -ine $Exe } | ForEach-Object { "$($_.pid) $($_.name)" })
    }
    if (-not $new -and $null -ne $seen.exit_at) {
      $c = @(Hop2-RootProcs | Where-Object { $_.path -ieq $Exe -and $_.pid -ne $app.Id -and $_.created -gt $pressed } | Sort-Object created) | Select-Object -First 1
      if ($c) { $new = Get-Process -Id $c.pid -ErrorAction SilentlyContinue; if ($new) { $null = $new.Handle } }
    }
    if ($null -ne $seen.exit_at -and $setup -and $setup.HasExited -and $new) { break }
    Start-Sleep -Milliseconds 100
  }
  if ($setup -and $setup.HasExited) { $seen.update_code = $setup.ExitCode }
  $said = @(Update-Lines | Select-Object -Skip $mark)
  $seen.handed_at = Read-HandOver $said
  $seen.how = if ($seen.installer_command -cmatch ' --force-run ') { "force-run" } elseif ($seen.installer_pid) { "not to open the app again" } else { "no installer told to wait for the app" }
  if ($new) {
    $seen.new_pid = $new.Id
    $seen.new_at = $new.StartTime
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId = $($new.Id)" -ErrorAction SilentlyContinue
    $seen.new_parent = "$(if ($parent) { $parent.ParentProcessId })"
    # (its window first: a new build's first start is not a silence)
    $until = (Get-Date).AddSeconds(60)
    while ([RestartWin]::Find($new.Id, $false) -eq [IntPtr]::Zero -and -not $new.HasExited -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 250 }
    $null = Hop2-Shot "restart-standalone-3-new"
    Restart-Steady $new $seen
    $null = Hop2-Shot "restart-standalone-4-steady"
  }
  $seen.installed_code = Installed-Code
  $seen.installed_sha256 = Installed-Sha
  $now = @(Hop2-RootProcs)
  $seen.left = @($before | Where-Object { $o = $_; @($now | Where-Object { $_.pid -eq $o.pid -and $_.created -eq $o.created }).Count } | ForEach-Object { "$($_.pid) $($_.name)" })
  $seen.crashes = @(Restart-Crashes $pressed @($PionData, $NewData) (Split-Path -Leaf $To.setup))
  $seen["host_update_lines"] = $said
  $seen["processes_before"] = @($before | ForEach-Object { "$($_.pid) $($_.name)" })
  $Summary["restart_now"] = $seen
  foreach ($l in $said) { Say "host-update.log: $l" }
  Say "still running as the app ended: $(if ($seen.helpers_at_exit.Count) { $seen.helpers_at_exit -join '; ' } else { 'none' })"
  $want = [pscustomobject]@{ code = $To.code; app_sha256 = $ToPackage.app_sha256 }
  foreach ($r in @(Test-RestartStandalone ([pscustomobject]$seen) $want $InstallerWaitS $RestartSteadyS $RestartSilentS)) { Verdict "4" $r.check $r.ok $r.detail }
} catch {
  Verdict "drill" "ran to its end" $false $_.Exception.Message
} finally {
  Section "end"
  foreach ($p in @(Hop2-RootProcs)) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
  foreach ($p in $script:Servers) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; try { $null = $p.WaitForExit(15000) } catch { } }
  # (only logs: the data folders also hold the vault and the browser's partitions, never taken)
  foreach ($c in @(@{ from = (Join-Path $HostData "logs"); to = "host" }, @{ from = (Join-Path $HostData "updater"); to = "updater" }, @{ from = (Join-Path $PionData "logs"); to = "source-data" }, @{ from = (Join-Path $NewData "logs"); to = "new-data" })) {
    foreach ($f in @(Get-ChildItem -LiteralPath $c.from -Filter "*.log" -File -ErrorAction SilentlyContinue)) {
      try { [System.IO.File]::WriteAllText((Join-Path $Logs "$($c.to)-$($f.Name).txt"), (Read-Shared $f.FullName)) } catch { Verdict "end" "the app's log $($f.Name) is collected" $false $_.Exception.Message }
    }
  }
  $Summary["results"] = $Results
  $Summary["failed"] = @($Results | Where-Object { -not $_.ok }).Count
  $Summary["outcome"] = if ($Reached -and $Summary["failed"] -eq 0) { "RESTART NOW, STANDALONE: PASSED (build $($From.code) -> $($To.code) by the app's own button, the new build opened by the installer)" } else { "NOT PASSED" }
  $Summary["not_shown"] = @(
    "a release host over https: the feed is on loopback (COMMA_UPDATE_FEED)"
    "the person still signed in after the update: the source runs on the dev channel's data, the new build opens on its own channel's"
    "a delta: these artifacts carry none, the whole installer is downloaded"
  )
  Say "outcome: $($Summary['outcome'])"
  foreach ($n in $Summary["not_shown"]) { Say "not shown: $n" }
  [System.IO.File]::WriteAllText((Join-Path $Logs "drill-summary.json"), ($Summary | ConvertTo-Json -Depth 6))
  # (every text file read and redacted; the upload's gate is written only when each was)
  try {
    foreach ($f in @(Get-ChildItem -LiteralPath $Logs -Recurse -File | Where-Object { $_.Extension -cne ".png" })) {
      $raw = [System.IO.File]::ReadAllText($f.FullName); $clean = Redact $raw
      if ($clean -cne $raw) { [System.IO.File]::WriteAllText($f.FullName, $clean) }
    }
    [System.IO.File]::WriteAllText((Join-Path $Work "scan-ok"), "ok`n")
  } catch { Verdict "end" "every log is read for what may not be uploaded" $false $_.Exception.Message }
  if ($env:GITHUB_STEP_SUMMARY) {
    $md = @("## Windows Restart now, own identity", "", "**$($Summary['outcome'])**", "", "Source: run $SourceRun, build $($From.code). Target: run $TargetRun, build $($To.code).", "") + @($Summary["not_shown"] | ForEach-Object { "Not shown: $_." }) + @("", "| step | check | result | detail |", "|---|---|---|---|")
    foreach ($r in $Results) { $md += "| $($r.step) | $($r.check.Replace('|', '\|')) | $(if ($r.ok) { 'PASS' } else { '**FAIL**' }) | $($r.detail.Replace('|', '\|').Replace("`n", ' ')) |" }
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value (Redact ($md -join "`n"))
  }
}
$failed = @($Results | Where-Object { -not $_.ok }).Count
Write-Host ""
Write-Host "restart-now-standalone: $($Results.Count - $failed)/$($Results.Count) checks passed"
exit $(if ($failed -gt 0) { 1 } else { 0 })
