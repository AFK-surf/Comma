# The local station's life through the app's own wiring on real Windows, with the real launcher (comma-station.exe,
# systems/station/native/launcher), in a profile of its own: the app, started as a person starts it, runs its station
# (a comma-station.exe whose parent is the app); and a station the previous app still holds (run\station.lock taken
# by another process, as an update's restart can find it) is tried again until it is let go, each try in the app's
# log (local_station.pion's HELD window).
# Node and the station's own release are not needed: what is checked (the child, run\station.lock) is the launcher's,
# before it starts Node.
#
#   pwsh -NoProfile -File station-life-check.ps1 -Exe <comma_desktop.exe> -Launcher <comma-station.exe>
param(
  [Parameter(Mandatory = $true)][string]$Exe,
  [Parameter(Mandatory = $true)][string]$Launcher
)
$ErrorActionPreference = "Stop"

function Fail([string]$why) {
  Write-Output "station-life: FAILED: $why"
  # (what the app said, for the reason)
  if ($profileRoot) {
    Get-ChildItem -Path $profileRoot -File -Filter "app-*.txt" -ErrorAction SilentlyContinue | ForEach-Object {
      Write-Output "--- $($_.Name)"
      Get-Content -LiteralPath $_.FullName -Tail 20 -ErrorAction SilentlyContinue
    }
  }
  exit 1
}

# (a profile of its own: the app's data, its station's and its log live under it, nothing of the runner's)
$profileRoot = Join-Path ([IO.Path]::GetTempPath()) ("comma-station-life-" + [Guid]::NewGuid().ToString("N"))
# (the app, copied into it, finds its station beside an unpacked exe: <exe dir>\mesh\target\release\comma-station.exe)
$exeDir = Join-Path $profileRoot "app"
$mesh = Join-Path $exeDir "mesh\target\release"
New-Item -ItemType Directory -Force -Path $mesh | Out-Null
Copy-Item -LiteralPath $Exe -Destination (Join-Path $exeDir "comma_desktop.exe") -Force
Copy-Item -LiteralPath $Launcher -Destination (Join-Path $mesh "comma-station.exe") -Force
$Exe = Join-Path $exeDir "comma_desktop.exe"
foreach ($d in @("Local", "Roaming", "home")) { New-Item -ItemType Directory -Force -Path (Join-Path $profileRoot $d) | Out-Null }

# (the app's own log lines are on its stdout and stderr, kept per start in the profile: where the host also files them
# is its own, not necessarily under this profile)
$script:starts = 0
function Start-App {
  $script:starts++
  $env:LOCALAPPDATA = (Join-Path $profileRoot "Local")
  $env:APPDATA = (Join-Path $profileRoot "Roaming")
  $env:USERPROFILE = (Join-Path $profileRoot "home")
  $out = Join-Path $profileRoot ("app-" + $script:starts + ".out.txt")
  $err = Join-Path $profileRoot ("app-" + $script:starts + ".err.txt")
  return Start-Process -FilePath $Exe -WorkingDirectory $exeDir -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
}

# The comma-station.exe processes whose parent is $appPid.
function Station-Children([int]$appPid) {
  @(Get-CimInstance Win32_Process -Filter "Name = 'comma-station.exe'" | Where-Object { $_.ParentProcessId -eq $appPid })
}

function Wait-For([scriptblock]$cond, [int]$seconds) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    if (& $cond) { return $true }
    Start-Sleep -Milliseconds 250
  }
  return $false
}

# (closing the window leaves the app in the tray, and a quit is a person's act on its menu: the check ends the app and
# what it started, as a crash would. The quit's own wait for the station (main.pion `end_background`) is checked on a
# real package by the self-update drill, which quits through the updater.)
function Stop-App([System.Diagnostics.Process]$p) {
  & taskkill /PID $p.Id /T /F | Out-Null
  $null = $p.WaitForExit(10000)
}

# 1. The app runs its station. (The launcher writes run\station.lock after it starts: both waited for, within 30 s.)
$app = Start-App
function Find-Lock { Get-ChildItem -Path $profileRoot -Recurse -Filter "station.lock" -ErrorAction SilentlyContinue | Select-Object -First 1 }
$ran = Wait-For { (Station-Children $app.Id).Count -gt 0 -and (Find-Lock) } 30
if (-not $ran) {
  $why = if ((Station-Children $app.Id).Count -gt 0) { "the station ran but wrote no run\station.lock under the app's profile within 30 s" } else { "no comma-station.exe child of the app (pid $($app.Id)) within 30 s" }
  & taskkill /PID $app.Id /T /F | Out-Null
  Fail $why
}
$lock = Find-Lock
$stationPids = @((Station-Children $app.Id) | ForEach-Object { $_.ProcessId })
Write-Output "station-life: the app (pid $($app.Id)) runs its station (pid $($stationPids -join ',')); lock $($lock.FullName)"

Stop-App $app
foreach ($sp in $stationPids) { Wait-Process -Id $sp -Timeout 10 -ErrorAction SilentlyContinue }

# (read while the app may still write them)
function Read-Shared([string]$path) {
  try {
    $f = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { return (New-Object IO.StreamReader($f)).ReadToEnd() } finally { $f.Close() }
  } catch { return "" }
}
# 2. The previous app's station still holds the directory: the new app tries again until it is let go. Let go once
# its log says its first retry was HELD too (`try 2 of`: `try 1 of` only says one is scheduled), within 30 s; never
# after a fixed wait.
$held = [IO.File]::Open($lock.FullName, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
$held.Lock(0, 1)
$app = Start-App
$heldClock = [Diagnostics.Stopwatch]::StartNew()
function Said-Held {
  @(Get-ChildItem -Path $profileRoot -File -Filter "app-2.*.txt" -ErrorAction SilentlyContinue | ForEach-Object { (Read-Shared $_.FullName) -split "`n" }) |
    Where-Object { $_ -match "another station runs" }
}
$tried = Wait-For { $app.HasExited -or (Said-Held | Where-Object { $_ -match "trying again in \d+ ms \(try 2 of " }) } 30
$heldFor = [int]$heldClock.Elapsed.TotalSeconds
$held.Unlock(0, 1)
$held.Close()
if ($app.HasExited) { Fail "the app ended while its station was held (exit $($app.ExitCode))" }
if (-not $tried) {
  & taskkill /PID $app.Id /T /F | Out-Null
  Fail "the app's log does not say within 30 s that its first retry of the held station was held too (try 2)"
}
# (the station's launcher holds run\station.lock once it gets past the HELD check: the lock is someone else's again)
function Lock-Taken {
  try {
    $f = [IO.File]::Open($lock.FullName, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
    try { $f.Lock(0, 1); $f.Unlock(0, 1); return $false } catch { return $true } finally { $f.Close() }
  } catch { return $true }
}
if (-not (Wait-For { (Station-Children $app.Id).Count -gt 0 -and (Lock-Taken) } 40)) {
  & taskkill /PID $app.Id /T /F | Out-Null
  Fail "the app's station did not take run\station.lock within 40 s of it being let go"
}
$said = Said-Held
if (-not ($said | Where-Object { $_ -match "trying again" })) {
  & taskkill /PID $app.Id /T /F | Out-Null
  Fail "the app's log does not say it tried the held station again"
}
if ($said | Where-Object { $_ -match "this app does not start one" }) {
  & taskkill /PID $app.Id /T /F | Out-Null
  Fail "the app gave the held station up"
}
Write-Output "station-life: held for $heldFor s (until its first retry was held too), then started; the log says: $(($said | Select-Object -First 2 | ForEach-Object { $_.Trim() }) -join ' / ')"
Stop-App $app
Write-Output "station-life: ok"
exit 0
