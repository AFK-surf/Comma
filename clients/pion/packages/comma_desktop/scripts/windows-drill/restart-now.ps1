# Hop 2 by the update toast's own button (twohop.ps1 -RestartNow, scenario restart-now): dot-sourced by twohop.ps1 and
# run in its T7 once the transition build has the fix downloaded and its ledger says ready. The running app is found
# through UI Automation, as a screen reader finds it, and its "Restart now" button is invoked once: the host hands that
# to the same press a click makes (Invar win_a11y.cpp Invoke -> the button's `press` -> RestartToUpdate ->
# Effect::ApplyUpdate). Nothing here ends or starts the app, and nothing falls back to another way in: no button, no pass.
#   shown: the app hands the fix to Update.exe because of the button, ends by itself (exit code 0, sooner than its own
#   forced end), leaves no process behind, Update.exe puts the fix in place and starts it, the fix keeps running with a
#   window that answers, and no crash is recorded. T7's own checks (Velopack's log, running.json, vault, device, Drive,
#   shortcuts, local service, cache, settings) then run as for any hop 2.
# This is the route of a build that updates through Velopack (an inheriting build, as every drill package is). A build
# with an identity of its own installs through Invar's updater as it quits (quit_flow.pion UpdateAtQuit): that one is
# restart-standalone.ps1's, which takes what is shared from here (Restart-FindButton, Restart-Steady, Test-RestartNow).
# Invoke-RestartNow uses twohop.ps1's names ($InstallRoot, $PionData, $Logs, $ExeName, $FixPkg, $Summary, $Hops, $Hop2At, Verdict, Say,
# Section, Sq-Version, Log-Mark) and hop2-faults.ps1's (Hop2-RootProcs, Hop2-Json, Hop2-Shot, Hop2-VeloLines,
# Hop2-VeloSince).

# (QUIT_LIMIT_MS, quit_flow.pion: a quit that did not finish is ended by the app itself then, also with exit code 0, so
# an end sooner than this after the hand-over is a quit that finished; Update.exe ends the app only after 60 s)
$RestartQuitLimitS = 22.0
$RestartButtonS = 120
$RestartWatchS = 240
$RestartSteadyS = 60
# (the new window silent this long is a hang, not a slow start)
$RestartSilentS = 10

# How the update is put in place: who does it, what shows the hand-over to it ($Seen.how must be `how`), and who ends an
# app still there at the quit's limit.
$RestartByVelopack = @{ updater = "Update.exe"; how = "button"; handed = "the button hands the fix to Update.exe (the ledger: starting, by 'button')"; forced = "its own forced end" }

# Whether $Process has ended, its ExitTime there to read. Not HasExited: that is true as soon as an exit code is set, while
# the process still lets go of what it holds and has no end's time yet (ExitTime then reads 1601-01-01, 2026-12-25).
function Restart-Ended($Process) { $Process.WaitForExit(0) }

# What was seen, judged: one row for each check (check, ok, detail). Read only from $Seen, so preflight.mjs holds it too.
function Test-RestartNow($Seen, [double]$QuitLimitS, [double]$SteadyS, [double]$SilentS, [hashtable]$By = $RestartByVelopack) {
  $row = { param($Check, $Ok, $Detail) [pscustomobject]@{ check = $Check; ok = [bool]$Ok; detail = "$Detail" } }
  $quitS = if ($null -ne $Seen.handed_at -and $null -ne $Seen.exit_at) { ($Seen.exit_at - $Seen.handed_at).TotalSeconds } else { $null }
  $quitSaid = if ($null -ne $quitS) { "$([math]::Round($quitS, 1)) s after the hand-over" } else { "not ended, or no hand-over seen" }
  # (an end before the press is no end of this quit: a time not read, or the app gone by itself)
  $quitAfter = $null -ne $Seen.exit_at -and $Seen.exit_at -ge $Seen.pressed_at
  if ($null -ne $Seen.exit_at -and -not $quitAfter) { $quitSaid = "its end's time, $($Seen.exit_at), is before the press" }
  $handedSaid = if ($null -ne $Seen.handed_at) { ", $([math]::Round(($Seen.handed_at - $Seen.pressed_at).TotalSeconds, 1)) s after the press" }
  & $row $By.handed ($null -ne $Seen.handed_at -and $Seen.how -ceq $By.how) "by '$($Seen.how)' at $($Seen.handed_at)$handedSaid"
  & $row "the app ends by itself: exit code 0, before $($By.forced) at $QuitLimitS s" ($null -ne $quitS -and $quitAfter -and $quitS -lt $QuitLimitS -and "$($Seen.exit_code)" -ceq "0") "$quitSaid, exit code '$($Seen.exit_code)'"
  & $row "no process of the version before is left (the app, its local service, its Drive node)" (@($Seen.left).Count -eq 0) $(if (@($Seen.left).Count) { @($Seen.left) -join "; " } else { "none left" })
  & $row "$($By.updater) runs and ends with 0" ("$($Seen.update_code)" -ceq "0") "exit code '$($Seen.update_code)'"
  & $row "the fix is started without the drill starting it, by a new process" ($Seen.new_pid -gt 0 -and $Seen.new_pid -ne $Seen.old_pid) "pid $($Seen.old_pid) -> $($Seen.new_pid), parent $($Seen.new_parent)"
  & $row "the fix keeps running $SteadyS s in the same process" ($Seen.steady_s -ge $SteadyS) "$([math]::Round($Seen.steady_s, 1)) s"
  & $row "the fix's window is up and answers, never silent for $SilentS s" ($Seen.answered -gt 0 -and $Seen.silent_s -lt $SilentS) "$($Seen.answered) answers; longest silence $([math]::Round($Seen.silent_s, 1)) s"
  & $row "no crash or hang is recorded from the press on" (@($Seen.crashes).Count -eq 0) $(if (@($Seen.crashes).Count) { @($Seen.crashes) -join "; " } else { "none" })
}

function Restart-Types() {
  Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
  if (-not ("RestartWin" -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public static class RestartWin {
  delegate bool EnumProc(IntPtr h, IntPtr l);
  [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern int GetWindowLongW(IntPtr h, int i);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern void keybd_event(byte k, byte s, uint f, UIntPtr e);
  [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] static extern void mouse_event(uint f, int x, int y, uint d, UIntPtr e);
  [DllImport("uiautomationcore.dll")] public static extern bool UiaClientsAreListening();
  [DllImport("user32.dll")] static extern bool InvalidateRect(IntPtr h, IntPtr r, bool e);
  [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, int msg, IntPtr w, IntPtr l, int flags, int ms, out IntPtr r);
  // The process's visible window called "Comma…": the main one, or with `tool` the onboarding's sheet (a tool window).
  public static IntPtr Find(int pid, bool tool) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p != (uint)pid || !IsWindowVisible(h) || ((GetWindowLongW(h, -20) & 0x80) != 0) != tool) return true;
      var s = new StringBuilder(256); GetWindowTextW(h, s, 256);
      if (!s.ToString().StartsWith("Comma", StringComparison.Ordinal)) return true;
      found = h; return false;
    }, IntPtr.Zero);
    return found;
  }
  // The pointer moved over an empty part of the window and the window drawn again: a still page tells its widgets anew.
  public static void Nudge(IntPtr h, int n) {
    RECT r; if (!GetWindowRect(h, out r)) return;
    SetCursorPos(r.L + (int)((r.R - r.L) * (0.35 + 0.05 * (n % 3))), r.T + (int)((r.B - r.T) * 0.6));
    InvalidateRect(h, IntPtr.Zero, false);
  }
  // Minimized and restored: a window that tells a reader nothing makes its widgets' tree anew (as drivelist.ps1 does).
  public static void Bounce(IntPtr h) { ShowWindow(h, 6); System.Threading.Thread.Sleep(500); ShowWindow(h, 9); }
  // In front of the other windows (the Alt key let go lets this process ask for it), then Enter pressed there.
  public static bool Front(IntPtr h) { keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero); return SetForegroundWindow(h); }
  public static void Enter() { keybd_event(0x0D, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(40); keybd_event(0x0D, 0, 2, UIntPtr.Zero); }
  // The left button clicked at a share of the window's size and so many pixels on from there.
  public static void Click(IntPtr h, double fx, double fy, int dx, int dy) {
    RECT r; if (!GetWindowRect(h, out r)) return;
    SetCursorPos(r.L + (int)((r.R - r.L) * fx) + dx, r.T + (int)((r.B - r.T) * fy) + dy); System.Threading.Thread.Sleep(120);
    mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60); mouse_event(4, 0, 0, 0, UIntPtr.Zero);
  }
  public static bool Answers(IntPtr h) { IntPtr r; return SendMessageTimeout(h, 0, IntPtr.Zero, IntPtr.Zero, 2, 1000, out r) != IntPtr.Zero; }
}
'@
  }
  # (the app keeps its widget tree while a UI Automation client listens: a focus handler that does nothing makes this
  # script one, as a screen reader is)
  if (-not ("RestartUia" -as [type])) {
    Add-Type -ReferencedAssemblies ([System.Windows.Automation.AutomationElement].Assembly.Location), ([System.Windows.Automation.ControlType].Assembly.Location) -TypeDefinition @'
using System.Windows.Automation;
public static class RestartUia {
  static AutomationFocusChangedEventHandler h;
  public static void Listen() { if (h != null) return; h = (s, e) => { }; Automation.AddAutomationFocusChangedEventHandler(h); }
}
'@
  }
  [RestartUia]::Listen()
}

# A message's words in the languages the drill's app may run in, from the app's own catalogs.
function Restart-Words([string]$Key) {
  $dir = Join-Path $PSScriptRoot "../../../../../shared/i18n/messages"
  @(foreach ($lang in @("zh-CN", "en")) { (Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $dir "$lang.json") | ConvertFrom-Json -AsHashtable)[$Key] })
}

# The enabled button on screen in window $Window that says one of $Words; none: $null.
function Restart-Button([IntPtr]$Window, [string[]]$Words) {
  if ($Window -eq [IntPtr]::Zero) { return $null }
  try {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($Window)
    $isButton = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
    foreach ($e in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $isButton)) {
      if ($e.Current.Name -cin $Words -and $e.Current.IsEnabled -and -not $e.Current.IsOffscreen) { return $e }
    }
  } catch { }
  $null
}

function Restart-Named([IntPtr]$Window) {
  if ($Window -eq [IntPtr]::Zero) { return "(no window)" }
  try {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($Window)
    @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name } | Select-Object -First 80 | ForEach-Object { "$($_.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '') '$($_.Current.Name)'" }) -join "; "
  } catch { "(not read: $($_.Exception.Message))" }
}

# How many of $Elements are the app's own widgets (Invar's, FrameworkId "mbui"): the window's frame (its title bar, system
# menu, Minimize, Maximize, Close) is Windows' and there whether or not the app tells anything.
function Restart-Own($Elements) { @($Elements | Where-Object { "$($_.Current.FrameworkId)" -ceq "mbui" }).Count }

# The app's own widgets a reader is told of in window $Window (Restart-Read: it throws where they are not read).
function Restart-Read([IntPtr]$Window) {
  $root = [System.Windows.Automation.AutomationElement]::FromHandle($Window)
  Restart-Own @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition))
}
function Restart-Told([IntPtr]$Window) { if ($Window -eq [IntPtr]::Zero) { return 0 }; try { Restart-Read $Window } catch { 0 } }

# What UI Automation has of $Window, for the record of one that tells nothing.
function Restart-Uia([IntPtr]$Window) {
  if ($Window -eq [IntPtr]::Zero) { return "no window" }
  try { "clients listening $([RestartWin]::UiaClientsAreListening()), the window's framework '$([System.Windows.Automation.AutomationElement]::FromHandle($Window).Current.FrameworkId)', $(Restart-Read $Window) of the app's widgets told" } catch { "not read: $($_.Exception.Message)" }
}

# Whether $Command is an installer's told to wait for the app $AppPid, and no other whose number starts so.
function Restart-WaitsFor([string]$Command, [int]$AppPid) { $Command -cmatch "--updated.* --wait-pid $AppPid(\s|$)" }

function Restart-Invoke($Element) {
  $Element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

# Crashes and hangs of the app or of its updater since $Since: the app's own reports in its data folders $Data, and Windows' (Application Error,
# Windows Error Reporting, Application Hang).
function Restart-Crashes([datetime]$Since, [string[]]$Data = @($PionData), [string]$Updater = "Update.exe") {
  foreach ($d in $Data) {
    $dir = Join-Path $d "crashes"
    if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -File -Filter "crash-*" | Where-Object { $_.CreationTime -gt $Since } | ForEach-Object { $_.Name } }
  }
  try {
    Get-WinEvent -FilterHashtable @{ LogName = "Application"; Id = 1000, 1001, 1002; StartTime = $Since } -ErrorAction Stop | Where-Object { $_.Message -match ([regex]::Escape($ExeName) + "|" + [regex]::Escape($Updater)) } | ForEach-Object { "event $($_.Id): $(($_.Message -split "`r?`n")[0])" }
  } catch {
    if ($_.FullyQualifiedErrorId -notlike "NoMatchingEventsFound*") { "the Application log was not read: $($_.Exception.Message)" }
  }
}

# The running app's "Restart now" button, looked for up to $RestartButtonS s and not pressed: `button` ($null: none),
# `words` looked for, `said` what was seen. An account new to this device's app: its onboarding opens over the desktop
# with the main window put away, and a person closes it before anything in the main window can be pressed. By the pointer
# (as drivelist.ps1): Invar answers UI Automation for the app's first window alone (win_app.c WM_GETOBJECT), so the
# sheet tells no widgets; and only while the main window is put away, so no click can reach the button.
function Restart-FindButton([int]$AppPid) {
  $closeWords = Restart-Words "onboarding_close"
  $restartWords = Restart-Words "update_restart_now"
  $button = $null; $n = 0; $closed = 0; $bounced = 0; $clicked = 0
  $until = (Get-Date).AddSeconds($RestartButtonS)
  while (-not $button -and (Get-Date) -lt $until) {
    $sheet = [RestartWin]::Find($AppPid, $true)
    $main = [RestartWin]::Find($AppPid, $false)
    $x = Restart-Button $sheet $closeWords
    if ($x) {
      try { Restart-Invoke $x; $closed++ } catch { Say "the onboarding's close button: $($_.Exception.Message)" }
      Start-Sleep -Seconds 2
      continue
    }
    $button = Restart-Button $main $restartWords
    if (-not $button) {
      $n++
      foreach ($h in @($sheet, $main)) {
        if ($h -eq [IntPtr]::Zero) { continue }
        if ($n % $(if ($h -eq $sheet) { 4 } else { 10 }) -ne 0 -or (Restart-Told $h)) { [RestartWin]::Nudge($h, $n) }
        elseif ($h -eq $sheet) { if ($main -ne [IntPtr]::Zero) { continue }; $null = [RestartWin]::Front($h); [RestartWin]::Click($h, 1, 0, -44, 44); $clicked++ }
        else { [RestartWin]::Bounce($h); $bounced++ }
      }
      Start-Sleep -Milliseconds 500
    }
  }
  $did = "onboarding closed $closed time(s), its corner clicked $clicked time(s); main window with no widgets told, restored $bounced time(s)"
  $said = if ($button) { "'$($button.Current.Name)'; $did" }
    else { "$did; main window ($(Restart-Uia ([RestartWin]::Find($AppPid, $false)))): $(Restart-Named ([RestartWin]::Find($AppPid, $false))); sheet: $(Restart-Named ([RestartWin]::Find($AppPid, $true)))" }
  [pscustomobject]@{ button = $button; words = $restartWords; said = $said }
}

# The version put in place, watched $RestartSteadyS s in its one process: `steady_s`, `answered` and `silent_s` of $Seen.
# Each window it has up must answer: the main one, or the onboarding's sheet where it opens again and puts that one away.
function Restart-Steady($New, $Seen) {
  $quietFrom = Get-Date; $aliveAt = $quietFrom; $t0 = $quietFrom
  while (($aliveAt - $t0).TotalSeconds -lt $RestartSteadyS -and -not $New.HasExited) {
    $aliveAt = Get-Date
    $up = @(@([RestartWin]::Find($New.Id, $false), [RestartWin]::Find($New.Id, $true)) | Where-Object { $_ -ne [IntPtr]::Zero })
    if ($up.Count -and -not @($up | Where-Object { -not [RestartWin]::Answers($_) }).Count) { $Seen.answered++; $quietFrom = Get-Date }
    else { $Seen.silent_s = [math]::Max($Seen.silent_s, ((Get-Date) - $quietFrom).TotalSeconds) }
    Start-Sleep -Milliseconds 500
  }
  $Seen.steady_s = ($aliveAt - $t0).TotalSeconds
}

function Invoke-RestartNow() {
  Section "restart-now. the toast's button"
  Restart-Types
  $exe = Join-Path $InstallRoot "current\$ExeName"
  $updater = Join-Path $InstallRoot "Update.exe"
  $running = Hop2-Json "running.json"
  $app = if ($running) { Get-Process -Id $running.pid -ErrorAction SilentlyContinue } else { $null }
  if (-not $app -or $app.Path -ine $exe) { throw "restart-now: the transition build does not run (running.json: $($running | ConvertTo-Json -Compress))" }
  # (its handle held from now: its end's time and exit code are read after it is gone)
  $null = $app.Handle

  $found = Restart-FindButton $app.Id
  $button = $found.button
  $Summary["restart_now_shot"] = Hop2-Shot "restart-now-1-toast"
  Verdict "T7" "restart-now: the running app offers the fix, its button '$($found.words -join "' or '")' on screen within $RestartButtonS s" ([bool]$button) $found.said
  if (-not $button) { throw "restart-now: no button to press" }

  $before = @(Hop2-RootProcs)
  $veloMark = @(Hop2-VeloLines).Count
  $Hops.hop2.before = Sq-Version
  Log-Mark "T7"
  $pressed = Get-Date
  $script:Hop2At = $pressed
  Restart-Invoke $button

  # (from here on only watched)
  $seen = [ordered]@{ old_pid = $app.Id; pressed_at = $pressed; handed_at = $null; how = ""; exit_at = $null; exit_code = $null; left = @(); update_code = $null; new_pid = 0; new_parent = ""; new_at = $null; steady_s = 0.0; answered = 0; silent_s = 0.0; crashes = @() }
  $upd = $null; $new = $null
  $until = $pressed.AddSeconds($RestartWatchS)
  while ((Get-Date) -lt $until) {
    if ($null -eq $seen.handed_at) {
      # (only a press writes 'button' here: the drills' own way in, restart_when_ready, keeps a ledger of its own,
      # velopack-candidate.drill.json)
      $ledger = Hop2-Json "velopack-candidate.json"
      if ($ledger -and "$($ledger.state)" -ceq "starting") {
        $file = Get-Item -LiteralPath (Join-Path $PionData "velopack-candidate.json") -ErrorAction SilentlyContinue
        $seen.handed_at = if ($file) { $file.LastWriteTime } else { Get-Date }
        $seen.how = "$(@($ledger.attempts | ForEach-Object { $_.how }) | Select-Object -Last 1)"
      }
    }
    if (-not $upd) {
      $upd = Get-Process -Name "Update" -ErrorAction SilentlyContinue | Where-Object { $_.Path -ieq $updater } | Select-Object -First 1
      if ($upd) { try { $null = $upd.Handle } catch { } }
    }
    if ($null -eq $seen.exit_at -and (Restart-Ended $app)) {
      $seen.exit_at = $app.ExitTime
      $seen.exit_code = $app.ExitCode
    }
    # (running.json is written by the fix's own main process once its window is up; Update.exe's short runs of the same
    # program (its --veloapp hooks) never write it)
    $running = Hop2-Json "running.json"
    if ($running -and "$($running.sqVersion)" -ceq $FixPkg.version -and $running.pid -ne $app.Id) {
      $new = Get-Process -Id $running.pid -ErrorAction SilentlyContinue
    }
    if ($null -ne $seen.exit_at -and $upd -and $upd.HasExited -and $new) { break }
    Start-Sleep -Milliseconds 100
  }
  if ($upd -and $upd.HasExited) { $seen.update_code = $upd.ExitCode }
  if ($new) {
    $seen.new_pid = $new.Id
    $seen.new_at = $new.StartTime
    $script:Hop2At = $new.StartTime
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId = $($new.Id)" -ErrorAction SilentlyContinue
    $seen.new_parent = "$(if ($parent) { $parent.ParentProcessId })$(if ($parent -and $upd -and $parent.ParentProcessId -eq $upd.Id) { ' (Update.exe)' })"
    $null = Hop2-Shot "restart-now-2-new"
    Restart-Steady $new $seen
    $null = Hop2-Shot "restart-now-3-steady"
  }
  $now = @(Hop2-RootProcs)
  $seen.left = @($before | Where-Object { $o = $_; @($now | Where-Object { $_.pid -eq $o.pid -and $_.created -eq $o.created }).Count } | ForEach-Object { "$($_.pid) $($_.name)" })
  $seen.crashes = @(Restart-Crashes $pressed)
  $seen["velopack"] = @(Hop2-VeloSince $veloMark)
  $seen["processes_before"] = @($before | ForEach-Object { "$($_.pid) $($_.name)" })
  $Summary["restart_now"] = $seen
  # (Update.exe itself ends what still runs from the install folder once the app is gone: its lines say whether it had to)
  foreach ($l in $seen["velopack"]) { Say "velopack: $l" }
  foreach ($r in @(Test-RestartNow ([pscustomobject]$seen) $RestartQuitLimitS $RestartSteadyS $RestartSilentS)) { Verdict "T7" "restart-now: $($r.check)" $r.ok $r.detail }
}
