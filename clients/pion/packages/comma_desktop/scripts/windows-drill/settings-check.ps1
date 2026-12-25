# The settings import in the two-hop drill (dot-sourced by twohop.ps1): the Electron app's own settings, none of them a
# default (electron-seed.ts DRILL_SETTINGS: dark theme, Chinese, the go-tasks shortcut turned off, Tasks first in the
# rail, usage analytics off), written by its AppPreferencesService at T4; after the takeover, the inheriting build's
# store must hold them, its log must say the import, and the Electron app's file must be as it was (read, never changed).
# Uses twohop.ps1's names ($ElectronData, $PionData, $InstallRoot, $ExeName, $Logs, $Summary, Verdict, Say, Run-Bounded,
# Read-Shared, Read-SharedBytes).

$script:PrefsFile = $null
$script:PrefsSeen = $null

function Settings-FirstRail($c) {
  $rail = @($c.sidebarNavOrder)
  if ($rail.Count -eq 0) { return "<empty>" }
  return [string]$rail[0]
}

# T4, after the seed: the file the Electron app wrote, its digest and time kept to compare with later.
function Settings-Record([string]$Step) {
  $script:PrefsFile = Join-Path $ElectronData "app-preferences.json"
  $ok = $false; $detail = "no file"
  if (Test-Path -LiteralPath $script:PrefsFile) {
    $bytes = Read-SharedBytes $script:PrefsFile
    $script:PrefsSeen = [ordered]@{ sha256 = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)); mtime = (Get-Item -LiteralPath $script:PrefsFile).LastWriteTimeUtc.ToString("o"); size = $bytes.Length }
    try {
      $c = ([System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json).clientSettings
      $firstRail = Settings-FirstRail $c
      $ok = "$($c.appearance.theme)" -ceq "dark" -and "$($c.localePreference)" -ceq "zh-CN" -and $c.usageAnalyticsEnabled -eq $false -and $firstRail -ceq "tasks"
      $detail = "theme $($c.appearance.theme), locale $($c.localePreference), usage analytics $($c.usageAnalyticsEnabled), rail first $firstRail, overrides $(if ($c.PSObject.Properties['appShortcutOverrides']) { $c.appShortcutOverrides | ConvertTo-Json -Compress } else { 'none' }); sha256 $($script:PrefsSeen.sha256), mtime $($script:PrefsSeen.mtime)"
    } catch { $detail = "does not parse: $($_.Exception.Message)" }
    Copy-Item -LiteralPath $script:PrefsFile -Destination (Join-Path $Logs "electron-app-preferences.json") -Force
  }
  $Summary["electron_settings"] = $script:PrefsSeen
  Verdict $Step "the Electron app's own settings are written by its AppPreferencesService, none a default (dark, zh-CN, Tasks first, usage analytics off)" $ok $detail
}

# T5, the old app ended and the inheriting build not yet started: the file as the released Electron app left it (it
# rewrites it as it runs, before hop 1), the one the import reads and must leave as it is; its values still the seed's.
function Settings-Rebase([string]$Step) {
  if (-not $script:PrefsSeen -or -not (Test-Path -LiteralPath $script:PrefsFile)) { return }
  $bytes = Read-SharedBytes $script:PrefsFile
  $was = $script:PrefsSeen
  $script:PrefsSeen = [ordered]@{ sha256 = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)); mtime = (Get-Item -LiteralPath $script:PrefsFile).LastWriteTimeUtc.ToString("o"); size = $bytes.Length }
  $Summary["electron_settings_at_hop1"] = $script:PrefsSeen
  $ok = $false; $detail = ""
  try {
    $c = ([System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json).clientSettings
    $firstRail = Settings-FirstRail $c
    $ok = "$($c.appearance.theme)" -ceq "dark" -and "$($c.localePreference)" -ceq "zh-CN" -and $c.usageAnalyticsEnabled -eq $false -and $firstRail -ceq "tasks"
    $detail = "theme $($c.appearance.theme), locale $($c.localePreference), usage analytics $($c.usageAnalyticsEnabled), rail first $firstRail"
  } catch { $detail = "does not parse: $($_.Exception.Message)" }
  Copy-Item -LiteralPath $script:PrefsFile -Destination (Join-Path $Logs "electron-app-preferences-at-hop1.json") -Force
  Verdict $Step "before hop 1's restart, the Electron app's settings file (as the released app left it) still holds the drill's values" $ok "$detail; $(if ($was.sha256 -ceq $script:PrefsSeen.sha256) { 'unchanged since T4' } else { "rewritten by the released app since T4 ($($was.mtime) -> $($script:PrefsSeen.mtime))" })"
}

# The Electron app's file as it was just before hop 1's restart: same digest, same time.
function Settings-Untouched([string]$Step) {
  if (-not $script:PrefsSeen) { return }
  $now = $null
  if (Test-Path -LiteralPath $script:PrefsFile) {
    $bytes = Read-SharedBytes $script:PrefsFile
    $now = [ordered]@{ sha256 = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)); mtime = (Get-Item -LiteralPath $script:PrefsFile).LastWriteTimeUtc.ToString("o") }
  }
  Verdict $Step "the Electron app's app-preferences.json is as it was: same SHA-256, same modification time" ($now -and $now.sha256 -ceq $script:PrefsSeen.sha256 -and $now.mtime -ceq $script:PrefsSeen.mtime) "then $($script:PrefsSeen.sha256) $($script:PrefsSeen.mtime); now $(if ($now) { "$($now.sha256) $($now.mtime)" } else { 'gone' })$(if ($now -and $Hop1At) { "; last written $(if ([datetime]::Parse($now.mtime).ToUniversalTime() -lt $Hop1At.ToUniversalTime()) { 'before' } else { 'after' }) hop 1's restart" })"
}

# The inheriting build's store (cache.sqlite, read only): its preferences, its settings and the import's record.
function Settings-Store() {
  $db = @(Get-ChildItem -LiteralPath $PionData -Recurse -File -Filter "cache.sqlite" -ErrorAction SilentlyContinue | Select-Object -First 1)
  if (-not $db.Count) { return $null }
  $py = @'
import json, sqlite3, sys
c = sqlite3.connect("file:" + sys.argv[1].replace("\\", "/") + "?mode=ro", uri=True, timeout=10)
out = {}
for k in ("comma.client-prefs", "comma.client-settings", "comma.legacy-settings-done"):
    r = c.execute("SELECT v FROM kv WHERE k = ?", (k,)).fetchone()
    out[k] = r[0] if r else None
print(json.dumps(out))
'@
  $pyFile = Join-Path $Work "read-store.py"
  [System.IO.File]::WriteAllText($pyFile, $py)
  $r = Run-Bounded "settings-store" "python" @("-I", $pyFile, $db[0].FullName) 30
  if ($r.Code -ne 0) { return [ordered]@{ error = "python exit $($r.Code): $($r.Err.Trim())"; path = $db[0].FullName } }
  try { $j = $r.Out.Trim() | ConvertFrom-Json } catch { return [ordered]@{ error = "not JSON: $($r.Out.Trim())" } }
  $prefs = [ordered]@{}
  if ($j.'comma.client-prefs') { foreach ($row in ($j.'comma.client-prefs' | ConvertFrom-Json)) { if (@($row).Count -eq 2) { $prefs["$(@($row)[0])"] = "$(@($row)[1])" } } }
  $locale = ""
  if ($j.'comma.client-settings') { try { $locale = "$(($j.'comma.client-settings' | ConvertFrom-Json).locale)" } catch { } }
  [ordered]@{ path = $db[0].FullName; prefs = $prefs; locale = $locale; done = "$($j.'comma.legacy-settings-done')" }
}

# The build's cache as each launch opened it (T6, T7). A cache it does not open (an old one its SQLite does not read) is
# kept in memory for the run and every setting is lost at the next start: the net worker's line in the host log says
# which (comma_host's cache_said). Only what the logs gained since the step's launch is read: `Log-Mark` before it.
$script:LogMarks = @{}
function Cache-LogFiles() {
  @(foreach ($dir in @((Join-Path $PionData "host\logs"), (Join-Path $PionData "logs"))) {
    if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Filter "*.log" -File -ErrorAction SilentlyContinue }
  })
}
function Log-Mark([string]$Step) {
  $m = @{}
  foreach ($f in Cache-LogFiles) { $m[$f.FullName] = [int64]$f.Length }
  $script:LogMarks[$Step] = $m
}
# The lines the logs gained since the step's mark (a file not there then is read whole; one shorter than then, too).
function Log-NewLines([string]$Step) {
  $m = $script:LogMarks[$Step]
  @(foreach ($f in Cache-LogFiles) {
    $from = [int64]0
    if ($m -and $m.ContainsKey($f.FullName)) { $from = [int64]$m[$f.FullName] }
    $bytes = $null; try { $bytes = Read-SharedBytes $f.FullName } catch { continue }
    if ($from -gt $bytes.Length) { $from = 0 }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes, [int]$from, $bytes.Length - [int]$from)
    foreach ($l in $text -split "`r?`n") { if ($l) { "$($f.Name): $l" } }
  })
}
# Whether the step's build must log its cache: as twohop.ps1 -RequireCacheLog names (none: no step), else T7 always,
# but for the four production builds released before the line (realhop on prod, 2.0.0-pion.1 to .4).
function Cache-LogRequired([string]$Step) {
  if ($CacheLogNamed) { return ($RequireCacheLog -contains $Step) }
  if ($Step -cne "T7") { return $false }
  $v = if ($FixPkg) { "$($FixPkg.version)" } else { "" }
  -not ($Real -and $Channel -ceq "prod" -and $v -match '^2\.0\.0-pion\.[1-4]$')
}

# $Require: this step's build is one that logs its cache (twohop.ps1 -RequireCacheLog): its line must come within 60 s.
# Otherwise (a build older than that line) only the fallback lines are looked for, in what the logs hold now.
function Check-CacheOpened([string]$Step, [bool]$Require) {
  $bad = '(UnkeptStore|store does not open|cannot open the cache|cannot initialize the cache)'
  if (-not $script:LogMarks.ContainsKey($Step)) { Say "$($Step): no log mark before its launch: the logs are read whole" }
  # (the net worker opens the cache once the window is up and says so then: read until this launch has, up to 60 s)
  $fail = @(); $kept = @(); $d = (Get-Date).AddSeconds(60)
  do {
    $lines = Log-NewLines $Step
    $fail = @($lines | Where-Object { $_ -match $bad })
    $kept = @($lines | Where-Object { $_ -match 'cache: on the device' })
    if ($fail.Count -gt 0 -or $kept.Count -gt 0 -or -not $Require) { break }
    Start-Sleep -Seconds 2
  } while ((Get-Date) -lt $d)
  $Summary["cache_open_$Step"] = [ordered]@{ on_device = $kept; failures = $fail; required = $Require }
  Verdict $Step "this launch's log says no cache fell back to memory (no UnkeptStore, 'cannot open the cache', 'cannot initialize the cache', 'store does not open')" ($fail.Count -eq 0) $(if ($fail.Count) { ($fail | Select-Object -First 3) -join " || " } else { "none" })
  if ($Require) {
    Verdict $Step "this launch's log says its cache opened on the device ('cache: on the device')" ($kept.Count -gt 0) $(if ($kept.Count) { ($kept | Select-Object -First 2) -join " || " } else { "not in this launch's log (waited up to 60 s for it or a fallback line)" })
  } else {
    Say "$($Step): this step's build is not required to log its cache (Cache-LogRequired): only the fallback lines are looked for ($($kept.Count) success line(s) seen)"
  }
}

# What the import's record says once this build's import is done (comma_core's LEGACY_SETTINGS_DONE_ALL): "2" by a build
# that takes the Electron app's own small files too, whose log lines ("config import: ") came with that word; "true" by
# one before it. Such a record is kept over an update until the newer build's own.
function Settings-DoneWord([string]$ExeText) {
  if ($ExeText.Contains("config import: ")) { return "2" }
  return "true"
}

# After the takeover (T6) or an update (T7): the import as the build took it.
function Check-Settings([string]$Step) {
  Settings-Untouched $Step
  if (-not $script:PrefsSeen) { return }
  $exe = Join-Path $InstallRoot "current\$ExeName"
  $exeText = ""
  try { $exeText = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($exe)) } catch { }
  if (-not $exeText.Contains("settings import: ")) {
    Say "$($Step): this build has no settings import (no 'settings import: ' in $ExeName): its settings are not judged"
    $Summary["settings_import_$Step"] = "not in this build"
    return
  }
  $doneWord = Settings-DoneWord $exeText
  # (the store read until this build's record is there, up to 60 s: the import's batch is answered after the start)
  $st = $null; $d = (Get-Date).AddSeconds(60)
  while ((Get-Date) -lt $d) { $st = Settings-Store; if ($st -and -not $st.Contains("error") -and $st.done -ceq $doneWord) { break }; Start-Sleep -Seconds 2 }
  $Summary["settings_store_$Step"] = $st
  $lines = @(foreach ($dir in @((Join-Path $PionData "host\logs"), (Join-Path $PionData "logs"))) { if (Test-Path -LiteralPath $dir) { foreach ($f in Get-ChildItem -LiteralPath $dir -Filter "*.log" -File -ErrorAction SilentlyContinue) { try { (Read-Shared $f.FullName) -split "`r?`n" | Where-Object { $_ -match "settings import: " } } catch { } } } })
  $Summary["settings_import_log_$Step"] = $lines
  Verdict $Step "the build's log says the settings import ('settings import: <n> found')" (@($lines | Where-Object { $_ -match "settings import: [1-9][0-9]* found" }).Count -gt 0) (($lines | Select-Object -First 3) -join " || ")
  if (-not $st -or $st.Contains("error")) { Verdict $Step "the build's store holds the Electron app's settings" $false "$(if ($st) { $st.error } else { 'no cache.sqlite under the data folder' })"; return }
  $p = $st.prefs
  $get = { param($k) if ($p.Contains($k)) { $p[$k] } else { "<absent>" } }
  Verdict $Step "the import is recorded done (comma.legacy-settings-done)" ($st.done -ceq $doneWord) "'$($st.done)', '$doneWord' by this build"
  Verdict $Step "theme: dark" ((& $get "theme") -ceq "dark") "theme '$(& $get 'theme')'"
  Verdict $Step "language: Chinese (comma.client-settings locale zh)" ($st.locale -ceq "zh") "locale '$($st.locale)'"
  Verdict $Step "usage analytics: off" ((& $get "usageAnalyticsEnabled") -ceq "false") "usageAnalyticsEnabled '$(& $get 'usageAnalyticsEnabled')'"
  Verdict $Step "the go-tasks shortcut: off (appShortcuts go-tasks=-)" ((& $get "appShortcuts") -match '(^|,)go-tasks=-(,|$)') "appShortcuts '$(& $get 'appShortcuts')'"
  Verdict $Step "the rail: Tasks first" ((& $get "railOrder") -match '^nav_tasks(,|$)') "railOrder '$(& $get 'railOrder')'"
}

# The takeover's own lines in the build's log (twohophold), read from the host's log file by launch (each launch's lines
# run from its "logs: begun, pid=<pid>" line to the next one's): in the takeover's launch, (a) the lines said before the
# log began, written when it began ("[+N ms, before the log began] handoff: …"), the settings import's line among them,
# (b) the retry thread's ("handoff: tried again: …") and (c) the frame callback's ("handoff: within the launch: …"); in
# a later launch, the control: the app ended alone and started again while its station still runs ("station: another
# station runs …"). Each kind missing is red.
function Log-Segments() {
  $segs = [ordered]@{}
  $cur = "before any launch"
  foreach ($dir in @((Join-Path $PionData "host\logs"))) {
    if (-not (Test-Path -LiteralPath $dir)) { continue }
    foreach ($f in Get-ChildItem -LiteralPath $dir -Filter "*.log" -File -ErrorAction SilentlyContinue | Sort-Object Name) {
      $text = ""; try { $text = Read-Shared $f.FullName } catch { }
      foreach ($l in $text -split "`r?`n") {
        if ($l -match 'logs: begun, pid=(\d+)') { $cur = "pid $($Matches[1])"; if (-not $segs.Contains($cur)) { $segs[$cur] = [System.Collections.Generic.List[string]]::new() } }
        if (-not $segs.Contains($cur)) { $segs[$cur] = [System.Collections.Generic.List[string]]::new() }
        if ($l) { $segs[$cur].Add($l) }
      }
    }
  }
  $segs
}
function Log-Probe([string]$Step, [string]$InitialPid = "") {
  $takeoverPid = if ($InitialPid) { $InitialPid } else { $run = Hop2-Json "running.json"; if ($run) { "$($run.pid)" } else { "" } }
  $exe = Join-Path $InstallRoot "current\$ExeName"
  $main = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ieq $exe -and $_.CommandLine -notmatch '--type=|--veloapp' })
  $station = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ilike (Join-Path $InstallRoot "current\resources\*") -and $_.Name -in @("comma-station.exe", "comma-station-w.exe") })
  $oldStationPids = @($station | ForEach-Object { [int]$_.ProcessId })
  foreach ($p in $main) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
  $restartAt = Get-Date
  $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
  Start-Sleep -Seconds 25
  $again = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ieq $exe -and $_.CommandLine -notmatch '--type=|--veloapp' -and $_.CreationDate -gt $restartAt } | Select-Object -First 1)
  $againPid = if ($again.Count) { "$($again[0].ProcessId)" } else { "" }
  $oldStillAlive = @($oldStationPids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
  $stationAfter = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath -and $_.ExecutablePath -ilike (Join-Path $InstallRoot "current\resources\*") -and $_.Name -in @("comma-station.exe", "comma-station-w.exe") })
  $freshStation = @($stationAfter | Where-Object { ($oldStationPids -notcontains [int]$_.ProcessId) -and $_.CreationDate -ge $restartAt })
  $segs = Log-Segments
  $first = if ($takeoverPid -and $segs.Contains("pid $takeoverPid")) { @($segs["pid $takeoverPid"]) } else { @() }
  $later = if ($againPid -and $segs.Contains("pid $againPid")) { @($segs["pid $againPid"]) } else { @() }
  $kinds = [ordered]@{
    a_before_log_began = @($first | Where-Object { $_ -match "before the log began\] handoff: " })
    a_settings_import = @($first | Where-Object { $_ -match "settings import: " })
    b_tried_again = @($first | Where-Object { $_ -match "handoff: tried again: " })
    c_within_the_launch = @($first | Where-Object { $_ -match "handoff: within the launch: " })
    control_station_runs = @($later | Where-Object { $_ -match "station: another station runs" })
  }
  $Summary["log_probe"] = [ordered]@{ takeover_launch = "pid $takeoverPid"; restarted_launch = "pid $againPid"; launches = @($segs.Keys); app_ended = @($main | ForEach-Object ProcessId); station_before_restart = $oldStationPids; old_station_still_alive = $oldStillAlive; fresh_station_after_restart = @($freshStation | ForEach-Object ProcessId); kinds = $kinds }
  [System.IO.File]::WriteAllText((Join-Path $Logs "$Step-log-probe.txt"), (@(foreach ($k in $segs.Keys) { "==== $k"; $segs[$k] }) -join "`n"))
  Say "$($Step) log probe: the takeover's launch is pid $takeoverPid, the one started again pid $againPid; launches in the log: $(@($segs.Keys) -join ', '); station before: $($oldStationPids -join ','); old still alive: $($oldStillAlive -join ','); fresh after restart: $((@($freshStation | ForEach-Object ProcessId)) -join ',')"
  foreach ($k in $kinds.Keys) {
    $where = if ($k -like "control*") { "the launch started again (pid $againPid)" } else { "the takeover's launch (pid $takeoverPid)" }
    if ($k -eq "control_station_runs") {
      if ($oldStationPids.Count -eq 0 -or -not $againPid) {
        Verdict $Step "the build's log, $($where): $k" $false "precondition unmet: station_before=$($oldStationPids.Count), restarted_app='$againPid'"
      } elseif ($kinds[$k].Count -gt 0) {
        Verdict $Step "the build's log, $($where): $k" $true (($kinds[$k] | Select-Object -First 3) -join " || ")
      } elseif ($oldStillAlive.Count -eq 0 -and $freshStation.Count -gt 0) {
        # (old comma-station.exe exited cleanly on parent kill and the restarted app started a fresh station)
        Verdict $Step "the build's log, $($where): $k" $true "previous station ($($oldStationPids -join ',')) exited cleanly on parent kill; fresh station pids after restart: $((@($freshStation | ForEach-Object ProcessId)) -join ',')"
      } else {
        Verdict $Step "the build's log, $($where): $k" $false "no 'station: another station runs' line; old_still_alive=$($oldStillAlive -join ','); fresh_station=$($freshStation.Count)"
      }
    } else {
      Verdict $Step "the build's log, $($where): $k" ($kinds[$k].Count -gt 0) $(if ($kinds[$k].Count) { ($kinds[$k] | Select-Object -First 3) -join " || " } else { "none" })
    }
  }
}
