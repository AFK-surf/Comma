# Pure verdict and incremental host-log helpers for pointask-probe.ps1 (dot-sourced by twohop.ps1 and preflight.mjs).
# Intentionally has no param(...) block so dot-sourcing never shadows caller variables such as $PionData or $HostLogs.

function Get-HostLogMarks([string]$Dir) {
  $marks = @{}
  if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { return $marks }
  foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Filter "*.log" -ErrorAction SilentlyContinue)) {
    try { $marks[$f.FullName] = [long]$f.Length } catch { }
  }
  $marks
}

function Read-HostLogDelta([string]$Dir, [hashtable]$Marks) {
  $out = [System.Collections.Generic.List[string]]::new()
  if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { return @() }
  foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Filter "*.log" -ErrorAction SilentlyContinue | Sort-Object FullName)) {
    try {
      $in = [System.IO.File]::Open($f.FullName, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
      try {
        $start = if ($Marks -and $Marks.ContainsKey($f.FullName)) { [long]$Marks[$f.FullName] } else { 0L }
        if ($start -gt $in.Length) { $start = 0L }
        if ($start -gt 0L) { $null = $in.Seek($start, [System.IO.SeekOrigin]::Begin) }
        $text = (New-Object System.IO.StreamReader($in, [System.Text.Encoding]::UTF8, $true)).ReadToEnd()
        if ($text) {
          foreach ($line in ($text -split "`r?`n")) {
            if ($line -ne "") { $out.Add($line) }
          }
        }
      } finally { $in.Dispose() }
    } catch { }
  }
  @($out)
}

function Test-SettingsSnapshotClosed($Elements, [string[]]$SettingsCloseWords, [string[]]$KeyboardTabWords, [string[]]$PointAskTitles) {
  $sawApp = $false
  $stillOpen = $false
  foreach ($e in @($Elements)) {
    if (-not $e) { continue }
    $fw = "$($e.FrameworkId)"
    if ($fw -ceq "mbui") { $sawApp = $true }
    if ($e.IsButton) {
      $nm = [string]$e.Name
      if ($nm -cin $SettingsCloseWords -or $nm -cin $KeyboardTabWords) {
        $stillOpen = $true
        break
      }
      foreach ($t in $PointAskTitles) {
        if ($nm.StartsWith("$t`: ", [System.StringComparison]::Ordinal)) {
          $stillOpen = $true
          break
        }
      }
      if ($stillOpen) { break }
    }
  }
  [pscustomobject]@{
    saw_app = $sawApp
    still_open = $stillOpen
    closed = ($sawApp -and (-not $stillOpen))
  }
}

function Test-IsElementNotAvailableException($Ex) {
  $cur = $Ex
  $depth = 0
  while ($null -ne $cur -and $depth -lt 16) {
    $typeName = ""
    try { $typeName = $cur.GetType().FullName } catch { $typeName = "" }
    if ($typeName -ceq "System.Windows.Automation.ElementNotAvailableException") {
      return $true
    }
    $next = $null
    try {
      if ($cur.PSObject.Properties["InnerException"]) {
        $next = $cur.InnerException
      }
    } catch { $next = $null }
    if ($null -eq $next -or [object]::ReferenceEquals($cur, $next)) { break }
    $cur = $next
    $depth++
  }
  $false
}

function Wait-SettingsModalClosed(
  [scriptblock]$SnapshotProvider,
  [scriptblock]$SendEsc,
  [string[]]$SettingsCloseWords,
  [string[]]$KeyboardTabWords,
  [string[]]$PointAskTitles,
  [int]$TimeoutMs = 5000,
  [int]$PollMs = 250
) {
  $sentEsc = $false
  $until = (Get-Date).AddMilliseconds($TimeoutMs)
  while ($true) {
    try {
      $snap = & $SnapshotProvider
    } catch {
      if (Test-IsElementNotAvailableException $_.Exception) {
        if ((Get-Date) -ge $until) { return $false }
        if ($PollMs -gt 0) { Start-Sleep -Milliseconds $PollMs }
        continue
      }
      return $false
    }
    $state = Test-SettingsSnapshotClosed $snap $SettingsCloseWords $KeyboardTabWords $PointAskTitles
    if ($state.closed) { return $true }
    if ($state.still_open -and (-not $sentEsc)) {
      $sentEsc = $true
      if ($SendEsc) { & $SendEsc }
    }
    if ((Get-Date) -ge $until) { return $false }
    if ($PollMs -gt 0) { Start-Sleep -Milliseconds $PollMs }
  }
}

function Test-PointAskProbe($Result) {
  $row = { param($Check, $Ok, $Detail) [pscustomobject]@{ check = $Check; ok = [bool]$Ok; detail = "$Detail" } }
  if (-not $Result) {
    return @(
      & $row "s1 default_trigger_and_focus: Ctrl+Alt+Space opens Point to Ask overlay, responds to WM_NULL, and Esc closes cleanly" $false "no probe result"
      & $row "s2 occupied_hotkey_rollback: RegisterHotKey contention logs failure and preserves Ctrl+Alt+Space rollback trigger" $false "no probe result"
      & $row "s3 single_alt_record_and_trigger: single Alt+Q records, persists, triggers Point to Ask, and Esc closes cleanly" $false "no probe result"
      & $row "s4 external_foreground_trigger: Ctrl+Alt+Space opens Point to Ask while external process owns foreground, responds to WM_NULL, and Esc closes cleanly" $false "no probe result"
    )
  }

  $appAlive = [bool]($Result.PSObject.Properties["app_alive"] -and $Result.app_alive -eq $true)
  $appPidVal = if ($Result.PSObject.Properties["app_pid"]) { [int]$Result.app_pid } else { 0 }

  $s1 = if ($Result.PSObject.Properties["default_trigger_and_focus"]) { $Result.default_trigger_and_focus } else { $null }
  $s1Target = $s1 -and $s1.target_opened -and $s1.target_stayed_open -and $s1.target_closed -and $s1.main_survived
  $s1Open = $s1 -and ($s1.windows_open -gt $s1.windows_before)
  $s1Alive = $s1 -and ($s1.open_probes -gt 0) -and ($s1.open_bad -eq 0) -and ($s1.after_bad -eq 0)
  $s1NoDiagErr = $s1 -and (-not $s1.front_no_activate_false) -and (-not $s1.overlay_open_failed)
  $s1Esc = $s1 -and ($s1.windows_after_esc -le $s1.windows_before)
  $s1Ok = [bool]($appAlive -and $s1Target -and $s1Open -and $s1Alive -and $s1NoDiagErr -and $s1Esc)
  $s1Titles = if ($s1 -and $s1.PSObject.Properties["overlay_titles_open"]) {
    (@($s1.overlay_titles_open) | ForEach-Object { "'$_'" }) -join ", "
  } else {
    ""
  }
  $s1Detail = if ($s1) {
    $s1Geom = if ($s1.PSObject.Properties["target_width"] -and $s1.PSObject.Properties["target_mon_width"]) {
      " '$($s1.target_title)' $($s1.target_width)x$($s1.target_height)/$($s1.target_mon_width)x$($s1.target_mon_height)"
    } else {
      ""
    }
    $s1Focused = if ($s1.PSObject.Properties["target_focused"]) { [bool]$s1.target_focused } else { $false }
    $s1Fg = if ($s1.PSObject.Properties["foreground_hwnd_open"]) { "$($s1.foreground_hwnd_open)" } else { "" }
    $s1GuiFocus = if ($s1.PSObject.Properties["gui_focus_hwnd_open"]) { "$($s1.gui_focus_hwnd_open)" } else { "" }
    "app_alive=$appAlive target=$($s1.target_hwnd)$s1Geom (opened=$($s1.target_opened) stayed=$($s1.target_stayed_open) closed=$($s1.target_closed) main_survived=$($s1.main_survived)) focused=$s1Focused fg=$s1Fg gui_focus=$s1GuiFocus; windows before=$($s1.windows_before), open=$($s1.windows_open), after_esc=$($s1.windows_after_esc); titles=[$s1Titles]; probes=$($s1.open_probes) open_bad=$($s1.open_bad) after_bad=$($s1.after_bad); front_no_activate_false=$($s1.front_no_activate_false) overlay_open_failed=$($s1.overlay_open_failed)"
  } else {
    "missing default_trigger_and_focus (app_alive=$appAlive)"
  }

  $s2 = if ($Result.PSObject.Properties["occupied_hotkey_rollback"]) { $Result.occupied_hotkey_rollback } else { $null }
  $s2Held = $s2 -and $s2.occupied_registered -and $s2.recorder_entered
  $s2Log = $s2 -and $s2.failure_log_found
  $s2Closed = [bool]($s2 -and $s2.PSObject.Properties["settings_closed"] -and $s2.settings_closed -eq $true)
  $s2Target = $s2 -and $s2.rollback_target_opened -and $s2.rollback_target_stayed_open -and $s2.rollback_target_closed -and $s2.rollback_main_survived
  $s2Rollback = $s2 -and $s2Target -and ($s2.rollback_windows_open -gt $s2.rollback_windows_before) -and ($s2.rollback_open_bad -eq 0) -and (-not $s2.rollback_front_no_activate_false) -and (-not $s2.rollback_overlay_open_failed) -and ($s2.rollback_windows_after_esc -le $s2.rollback_windows_before) -and ($s2.rollback_after_bad -eq 0)
  $s2Ok = [bool]($appAlive -and $s2Held -and $s2Log -and $s2Closed -and $s2Rollback)
  $s2Detail = if ($s2) {
    $s2PrefsStatus = if ($s2.PSObject.Properties["prefs_status"]) { [string]$s2.prefs_status } else { "" }
    $s2PrefsHeld = if ($s2.PSObject.Properties["prefs_held"]) { [string]$s2.prefs_held } else { "" }
    $s2Focused = if ($s2.PSObject.Properties["rollback_target_focused"]) { [bool]$s2.rollback_target_focused } else { $false }
    $s2Fg = if ($s2.PSObject.Properties["rollback_foreground_hwnd_open"]) { "$($s2.rollback_foreground_hwnd_open)" } else { "" }
    "app_alive=$appAlive chord=$($s2.occupied_chord) occupied_registered=$($s2.occupied_registered) recorder=$($s2.recorder_entered) failure_log=$($s2.failure_log_found) settings_closed=$s2Closed; rollback target=$($s2.rollback_target_hwnd) (opened=$($s2.rollback_target_opened) stayed=$($s2.rollback_target_stayed_open) closed=$($s2.rollback_target_closed) main_survived=$($s2.rollback_main_survived)) focused=$s2Focused fg=$s2Fg windows=$($s2.rollback_windows_before)->$($s2.rollback_windows_open)->$($s2.rollback_windows_after_esc) bad=$($s2.rollback_open_bad)/$($s2.rollback_after_bad); prefs status='$s2PrefsStatus' held='$s2PrefsHeld'"
  } else {
    "missing occupied_hotkey_rollback (app_alive=$appAlive)"
  }

  $s3 = if ($Result.PSObject.Properties["single_alt_record_and_trigger"]) { $Result.single_alt_record_and_trigger } else { $null }
  $s3Closed = [bool]($s3 -and $s3.PSObject.Properties["settings_closed"] -and $s3.settings_closed -eq $true)
  $s3PrefsChecked = $s3 -and $s3.PSObject.Properties["prefs_checked"] -and $s3.prefs_checked -is [bool] -and $s3.prefs_checked
  $s3Pref = if ($s3 -and $s3.PSObject.Properties["persisted_pref"] -and $s3.persisted_pref -is [string]) { $s3.persisted_pref } else { "" }
  $s3AfterClose = if ($s3 -and $s3.PSObject.Properties["persisted_after_close"] -and $s3.persisted_after_close -is [string]) { $s3.persisted_after_close } else { "" }
  $s3PrefOk = $s3 -and $s3.PSObject.Properties["persisted_pref_ok"] -and $s3.persisted_pref_ok -is [bool] -and $s3.persisted_pref_ok -and ($s3Pref -ceq "Alt+Q")
  $s3AfterCloseOk = $s3 -and $s3.PSObject.Properties["persisted_after_close_ok"] -and $s3.persisted_after_close_ok -is [bool] -and $s3.persisted_after_close_ok -and ($s3AfterClose -ceq "Alt+Q")
  $s3PersistOk = $s3PrefsChecked -and $s3PrefOk -and $s3AfterCloseOk
  $s3Recorded = $s3 -and $s3.recorder_entered -and $s3.recorded_label_ok -and $s3Closed -and $s3PersistOk
  $s3Target = $s3 -and $s3.trigger_target_opened -and $s3.trigger_target_stayed_open -and $s3.trigger_target_closed -and $s3.trigger_main_survived
  $s3Triggered = $s3 -and $s3Target -and ($s3.trigger_windows_open -gt $s3.trigger_windows_before) -and ($s3.trigger_open_bad -eq 0) -and (-not $s3.trigger_front_no_activate_false) -and (-not $s3.trigger_overlay_open_failed) -and ($s3.trigger_windows_after_esc -le $s3.trigger_windows_before) -and ($s3.trigger_after_bad -eq 0)
  $s3RevOk = [bool](
    $s3 -and
    $s3.PSObject.Properties["reverse_release_ok"] -and $s3.reverse_release_ok -eq $true -and
    $s3.PSObject.Properties["reverse_release_target_opened"] -and $s3.reverse_release_target_opened -and
    $s3.reverse_release_target_stayed_open -and
    $s3.reverse_release_target_closed -and
    $s3.reverse_release_main_survived -and
    ($s3.reverse_release_windows_open -gt $s3.reverse_release_windows_before) -and
    ($s3.reverse_release_open_bad -eq 0) -and
    (-not $s3.reverse_release_front_no_activate_false) -and
    (-not $s3.reverse_release_overlay_open_failed) -and
    ($s3.reverse_release_windows_after_esc -le $s3.reverse_release_windows_before) -and
    ($s3.reverse_release_after_bad -eq 0)
  )
  $s3Ok = [bool]($appAlive -and $s3Recorded -and $s3Triggered -and $s3RevOk)
  $s3Detail = if ($s3) {
    $s3Focused = if ($s3.PSObject.Properties["trigger_target_focused"]) { [bool]$s3.trigger_target_focused } else { $false }
    $s3Fg = if ($s3.PSObject.Properties["trigger_foreground_hwnd_open"]) { "$($s3.trigger_foreground_hwnd_open)" } else { "" }
    $s3RevTarget = if ($s3.PSObject.Properties["reverse_release_target_hwnd"]) { "$($s3.reverse_release_target_hwnd)" } else { "" }
    "app_alive=$appAlive chord=$($s3.target_chord) recorder=$($s3.recorder_entered) label='$($s3.recorded_label)' label_ok=$($s3.recorded_label_ok) settings_closed=$s3Closed prefs_checked=$s3PrefsChecked persisted='$s3Pref' persisted_ok=$s3PrefOk after_close='$s3AfterClose' after_close_ok=$s3AfterCloseOk; trigger target=$($s3.trigger_target_hwnd) (opened=$($s3.trigger_target_opened) stayed=$($s3.trigger_target_stayed_open) closed=$($s3.trigger_target_closed) main_survived=$($s3.trigger_main_survived)) focused=$s3Focused fg=$s3Fg windows=$($s3.trigger_windows_before)->$($s3.trigger_windows_open)->$($s3.trigger_windows_after_esc) bad=$($s3.trigger_open_bad)/$($s3.trigger_after_bad); reverse_release_ok=$s3RevOk rev_target=$s3RevTarget"
  } else {
    "missing single_alt_record_and_trigger (app_alive=$appAlive)"
  }

  $s4 = if ($Result.PSObject.Properties["external_foreground_trigger"]) { $Result.external_foreground_trigger } else { $null }
  $s4Ok = $false
  $s4Detail = if (-not $s4) {
    "missing external_foreground_trigger (app_alive=$appAlive)"
  } elseif ($s4.PSObject.Properties["error"]) {
    "app_alive=$appAlive error=$($s4.error)"
  } else {
    $s4ExtPid = if ($s4.PSObject.Properties["external_pid"]) { [int]$s4.external_pid } else { 0 }
    $s4ExtFg = $s4.PSObject.Properties["external_foreground_verified"] -and ($s4.external_foreground_verified -eq $true)
    $s4ExtAlive = $s4.PSObject.Properties["external_alive"] -and ($s4.external_alive -eq $true)
    $s4ExtOk = ($s4ExtPid -gt 0) -and ($s4ExtPid -ne $appPidVal) -and $s4ExtFg -and $s4ExtAlive
    $s4Target = $s4.target_opened -and $s4.target_stayed_open -and $s4.target_closed -and $s4.main_survived
    $s4Open = $s4.windows_open -gt $s4.windows_before
    $s4Alive = ($s4.open_probes -gt 0) -and ($s4.open_bad -eq 0) -and ($s4.after_bad -eq 0)
    $s4NoDiagErr = (-not $s4.front_no_activate_false) -and (-not $s4.overlay_open_failed)
    $s4Esc = $s4.windows_after_esc -le $s4.windows_before
    $s4Ok = $appAlive -and $s4ExtOk -and $s4Target -and $s4Open -and $s4Alive -and $s4NoDiagErr -and $s4Esc
    $s4Focused = if ($s4.PSObject.Properties["target_focused"]) { [bool]$s4.target_focused } else { $false }
    $s4Fg = if ($s4.PSObject.Properties["foreground_hwnd_open"]) { "$($s4.foreground_hwnd_open)" } else { "" }
    $s4GuiFocus = if ($s4.PSObject.Properties["gui_focus_hwnd_open"]) { "$($s4.gui_focus_hwnd_open)" } else { "" }
    $s4ExtHwnd = if ($s4.PSObject.Properties["external_hwnd"]) { "$($s4.external_hwnd)" } else { "" }
    "app_alive=$appAlive ext_pid=$s4ExtPid ext_hwnd=$s4ExtHwnd ext_fg_verified=$s4ExtFg ext_alive=$s4ExtAlive; target=$($s4.target_hwnd) (opened=$($s4.target_opened) stayed=$($s4.target_stayed_open) closed=$($s4.target_closed) main_survived=$($s4.main_survived)) focused=$s4Focused fg=$s4Fg gui_focus=$s4GuiFocus; windows before=$($s4.windows_before), open=$($s4.windows_open), after_esc=$($s4.windows_after_esc); probes=$($s4.open_probes) open_bad=$($s4.open_bad) after_bad=$($s4.after_bad); front_no_activate_false=$($s4.front_no_activate_false) overlay_open_failed=$($s4.overlay_open_failed)"
  }

  @(
    & $row "s1 default_trigger_and_focus: Ctrl+Alt+Space opens Point to Ask overlay, responds to WM_NULL, and Esc closes cleanly" $s1Ok $s1Detail
    & $row "s2 occupied_hotkey_rollback: RegisterHotKey contention logs failure and preserves Ctrl+Alt+Space rollback trigger" $s2Ok $s2Detail
    & $row "s3 single_alt_record_and_trigger: single Alt+Q records, persists, triggers Point to Ask, and Esc closes cleanly" $s3Ok $s3Detail
    & $row "s4 external_foreground_trigger: Ctrl+Alt+Space opens Point to Ask while external process owns foreground, responds to WM_NULL, and Esc closes cleanly" $s4Ok $s4Detail
  )
}
