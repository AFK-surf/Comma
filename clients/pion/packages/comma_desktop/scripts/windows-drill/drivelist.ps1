# Drill only (scenario drivelist, dot-sourced by drill.ps1 after 4d): the Drive page of a person whose Agents left many
# Task Files. A defect on a real machine (2026-12-11): the node's own file never appeared, the page staying on "Loading
# Drive…", because the Task Files pages took the node's rows with them. Here the installed app is started again on the
# scripted API (stub_api.py, any bearer: the account it took over is made up) whose Task Files come in 3 pages of 40,
# each 3 s late; its own Drive node publishes known.txt in its default space comma-drive (%USERPROFILE%\Comma Drive). Drive opened through UI Automation, then every
# 250 ms for 20 s: whether known.txt is listed and whether "Loading Drive…" is shown.
#   pass: known.txt listed within 5 s of opening Drive; still listed at 15 s, after the 3 pages; no "Loading Drive…"
#         once it was listed; the stub's hosted notes.md never shown (the node's comma-drive takes the hosted one's
#         place, as in Electron: a hosted row could otherwise stand in for the node's and hide the defect).
# Uses drill.ps1's $NewPid, $hwnd, $Exe, $Logs, $Summary, $PionData, $InstallRoot, $Work, Verdict, Say and Section.

Section "drivelist. Drive with slow Task Files pages"
Add-Type -AssemblyName System.Drawing, System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text; using System.Collections.Generic;
public static class DlWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr h, IntPtr r, bool e);
  [DllImport("uiautomationcore.dll")] public static extern bool UiaClientsAreListening();
  [DllImport("user32.dll")] static extern void mouse_event(uint f, int x, int y, uint d, UIntPtr e);
  [DllImport("user32.dll")] public static extern void keybd_event(byte k, byte s, uint f, UIntPtr e);
  [DllImport("user32.dll")] public static extern int GetWindowLongW(IntPtr h, int i);
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
  public static List<IntPtr> All() { var r = new List<IntPtr>(); EnumWindows((h, l) => { r.Add(h); return true; }, IntPtr.Zero); return r; }
  public static uint Pid(IntPtr h) { uint p; GetWindowThreadProcessId(h, out p); return p; }
  public static string Title(IntPtr h) { var s = new StringBuilder(512); GetWindowTextW(h, s, 512); return s.ToString(); }
  public static string Cls(IntPtr h) { var s = new StringBuilder(256); GetClassNameW(h, s, 256); return s.ToString(); }
  public static void Click(int x, int y) { SetCursorPos(x, y); System.Threading.Thread.Sleep(120); mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60); mouse_event(4, 0, 0, 0, UIntPtr.Zero); }
  public static bool Front(IntPtr h) { keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero); return SetForegroundWindow(h); }
}
'@
$null = [DlWin]::SetProcessDpiAwarenessContext([IntPtr](-4))
$D = [ordered]@{}
$Summary["drivelist"] = $D
function DNote([string]$Key, $Value) { $D[$Key] = $Value; Say "$Key = $(if ($Value -is [string]) { $Value } else { $Value | ConvertTo-Json -Compress -Depth 4 })" }
$DShots = 0
function DShot([string]$Name) {
  $script:DShots++
  try {
    $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp); $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size); $g.Dispose()
    $bmp.Save((Join-Path $Logs ("drivelist-{0:d2}-{1}.png" -f $script:DShots, $Name)), [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
  } catch { Say "shot $Name failed: $($_.Exception.Message)" }
}
$A = [System.Windows.Automation.AutomationElement]
# (the app makes its widget tree only while a UI Automation client listens, UiaClientsAreListening: a client that only
# reads, as FindAll does, does not count. A focus handler that does nothing makes this script one, as a screen reader is)
Add-Type -ReferencedAssemblies ([System.Windows.Automation.AutomationElement].Assembly.Location), ([System.Windows.Automation.ControlType].Assembly.Location) -TypeDefinition @'
using System.Windows.Automation;
public static class DlUia {
  static AutomationFocusChangedEventHandler h;
  public static void Listen() { if (h != null) return; h = (s, e) => { }; Automation.AddAutomationFocusChangedEventHandler(h); }
}
'@
[DlUia]::Listen()
$TS = [System.Windows.Automation.TreeScope]
$Cond = [System.Windows.Automation.PropertyCondition]
$DlFile = "known.txt"
$DlLoading = @("Loading Drive…", "正在载入 Drive…")
$DlWithinMs = 5000
$DlStillMs = 15000

# (the app tells its widgets to a reader once one listens, and anew after a frame: the pointer moved over the window
# makes one where the page is still)
$NudgeN = 0
function Nudge() {
  if ($hwnd -eq [IntPtr]::Zero) { return }
  $rc = New-Object DlWin+RECT; $null = [DlWin]::GetWindowRect($hwnd, [ref]$rc)
  $script:NudgeN++
  $null = [DlWin]::SetCursorPos([int]($rc.L + ($rc.R - $rc.L) * (0.15 + 0.05 * ($script:NudgeN % 3))), [int]($rc.T + ($rc.B - $rc.T) * 0.85))
  $null = [DlWin]::InvalidateRect($hwnd, [IntPtr]::Zero, $false)
}
function Main-El() { try { $A::FromHandle($hwnd) } catch { $null } }
function Named([string]$Name) { $r = Main-El; if (-not $r) { return @() }; try { @($r.FindAll($TS::Descendants, (New-Object $Cond($A::NameProperty, $Name)))) } catch { @() } }
function El-Line($e) { "$($e.Current.ControlType.ProgrammaticName) '$($e.Current.Name)' $($e.Current.BoundingRectangle)" }
# (every named element of the main window, for the record: what the page showed when a verdict was taken)
function Named-Lines() {
  $r = Main-El; if (-not $r) { return @("(no main window element)") }
  try { @($r.FindAll($TS::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name } | Select-Object -First 200 | ForEach-Object { El-Line $_ }) } catch { @("(read failed: $($_.Exception.Message))") }
}
function Hosted-Shown() { @(Named "notes.md" | Where-Object { -not $_.Current.IsOffscreen }).Count -gt 0 }
function File-Shown() { @(Named $DlFile | Where-Object { -not $_.Current.IsOffscreen }).Count -gt 0 }
function Loading-Shown() { foreach ($n in $DlLoading) { if (@(Named $n | Where-Object { -not $_.Current.IsOffscreen }).Count -gt 0) { return $true } }; $false }

$stubProc = $null
try {
  # ---- the scripted API: Task Files 3 pages of 40, each 3 s late; any bearer -------------------------------------
  $stub = Join-Path (Split-Path $PSScriptRoot -Parent) "stub_api.py"
  $stubOut = Join-Path $env:RUNNER_TEMP "drivelist-stub-out.txt"; $stubErr = Join-Path $env:RUNNER_TEMP "drivelist-stub-err.txt"
  $env:STUB_ANY_BEARER = "1"; $env:STUB_TASK_FILES_PAGES = "3"; $env:STUB_TASK_FILES_PER_PAGE = "40"; $env:STUB_TASK_FILES_DELAY_MS = "3000"
  $stubProc = Start-Process -FilePath "python" -ArgumentList @("-u", $stub, "0") -PassThru -RedirectStandardOutput $stubOut -RedirectStandardError $stubErr -WindowStyle Hidden
  foreach ($k in @("STUB_ANY_BEARER", "STUB_TASK_FILES_PAGES", "STUB_TASK_FILES_PER_PAGE", "STUB_TASK_FILES_DELAY_MS")) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
  $port = $null
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while (-not $port -and $sw.ElapsedMilliseconds -lt 15000) { Start-Sleep -Milliseconds 200; $l = Get-Content -LiteralPath $stubOut -ErrorAction SilentlyContinue | Select-Object -First 1; if ($l -match '^PORT (\d+)') { $port = $Matches[1] } }
  Verdict "drivelist" "the scripted API is up" ([bool]$port) "port $port; err: $((Get-Content -LiteralPath $stubErr -ErrorAction SilentlyContinue) -join ' | ')"
  if (-not $port) { throw "no stub" }
  $Api = "http://127.0.0.1:$port"

  # ---- the app started again on it --------------------------------------------------------------------------------
  # (the running one ended with its children (station, Drive node), as the update's restart does; then one launch)
  $null = & taskkill.exe /PID $NewPid /T /F 2>&1
  Start-Sleep -Seconds 3
  $left = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -like "$InstallRoot\*" })
  DNote "left-after-stop" @($left | ForEach-Object { "$($_.Id) $($_.Path)" })
  $left | ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
  # (the node's file in its default space: the seed's node publishes only its own space `drive`, which the app never
  # lists; the app publishes `comma-drive` at its default root, %USERPROFILE%\Comma Drive, as a person's first node)
  $CommaDrive = Join-Path $env:USERPROFILE "Comma Drive"
  New-Item -ItemType Directory -Force -Path $CommaDrive | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $CommaDrive $DlFile), "drill node file`n")
  DNote "node-file" (Join-Path $CommaDrive $DlFile)
  $appOut = Join-Path $env:RUNNER_TEMP "drivelist-app-out.txt"; $appErr = Join-Path $env:RUNNER_TEMP "drivelist-app-err.txt"
  $app = Start-Process -FilePath $Exe -ArgumentList @("--api-base", $Api) -PassThru -RedirectStandardOutput $appOut -RedirectStandardError $appErr
  $NewPid = $app.Id
  $hwnd = [IntPtr]::Zero
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($hwnd -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 60000) {
    Start-Sleep -Milliseconds 500
    $hwnd = [DlWin]::All() | Where-Object { [DlWin]::Pid($_) -eq [uint32]$NewPid -and [DlWin]::IsWindowVisible($_) -and -not (([DlWin]::GetWindowLongW($_, -20)) -band 0x80) -and [DlWin]::Title($_) -like "Comma*" } | Select-Object -First 1
    if (-not $hwnd) { $hwnd = [IntPtr]::Zero }
  }
  Verdict "drivelist" "the app is up again on the scripted API (its main window within 60 s)" ($hwnd -ne [IntPtr]::Zero) "pid $NewPid, $($sw.ElapsedMilliseconds) ms; title '$(if ($hwnd -ne [IntPtr]::Zero) { [DlWin]::Title($hwnd) })'"
  if ($hwnd -eq [IntPtr]::Zero) { throw "no window" }
  $null = [DlWin]::ShowWindow($hwnd, 9); $null = [DlWin]::Front($hwnd)
  # (another API origin: the app starts signed out. Signed in on the stub as a person does: lin@example.com, then the
  # code 424242, each put in its field through UI Automation and sent with Enter)
  function Edits() { $r = Main-El; if (-not $r) { return @() }; try { @($r.FindAll($TS::Descendants, (New-Object $Cond($A::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)))) } catch { @() } }
  function Wait-Edit([int]$Ms) { $sw2 = [System.Diagnostics.Stopwatch]::StartNew(); do { $e = @(Edits); if ($e.Count) { return $e[0] }; Nudge; Start-Sleep -Milliseconds 250 } while ($sw2.ElapsedMilliseconds -lt $Ms); $null }
  function Put-Enter($e, [string]$Text) {
    $p2 = $null
    if (-not ($e -and $e.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p2))) { return $false }
    try { $e.SetFocus() } catch { }
    $p2.SetValue($Text); Start-Sleep -Milliseconds 500
    [DlWin]::keybd_event(0x0D, 0, 0, [UIntPtr]::Zero); Start-Sleep -Milliseconds 40; [DlWin]::keybd_event(0x0D, 0, 2, [UIntPtr]::Zero)
    $true
  }
  Start-Sleep -Seconds 3
  $r0 = Main-El
  DNote "uia-diag" "listening=$([DlWin]::UiaClientsAreListening()) hwnd=0x$($hwnd.ToInt64().ToString('X')) fw='$(if ($r0) { $r0.Current.FrameworkId })' cls='$(if ($r0) { $r0.Current.ClassName })' name='$(if ($r0) { $r0.Current.Name })'"
  $em = Wait-Edit 4000
  if (-not $em) {
    $null = [DlWin]::ShowWindow($hwnd, 6); Start-Sleep -Milliseconds 500
    $null = [DlWin]::ShowWindow($hwnd, 9); $null = [DlWin]::Front($hwnd); Start-Sleep -Seconds 2
    $r1 = Main-El
    DNote "uia-diag-after-bounce" "listening=$([DlWin]::UiaClientsAreListening()) fw='$(if ($r1) { $r1.Current.FrameworkId })' named=$((Named-Lines | Select-Object -First 15) -join ' ; ')"
    $em = Wait-Edit 10000
  }
  DNote "sign-in-email-field" "$(if ($em) { El-Line $em } else { 'none' })"
  if ($em) {
    $ok1 = Put-Enter $em "lin@example.com"
    $cont = @(Named "Continue with email" | Where-Object { -not $_.Current.IsOffscreen }) | Select-Object -First 1
    if ($cont) { $cp = $null; if ($cont.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$cp)) { $cp.Invoke() } }
    Start-Sleep -Seconds 3
    DShot "code"
    $cf = Wait-Edit 10000
    DNote "sign-in-code-field" "$(if ($cf) { El-Line $cf } else { 'none' }) | named: $((Named-Lines | Select-Object -First 30) -join ' ; ')"
    $ok2 = Put-Enter $cf "424242"
    Start-Sleep -Seconds 5
    Verdict "drivelist" "signed in on the scripted API (no Welcome page left)" ($ok1 -and $ok2 -and @(Edits | Where-Object { $_.Current.Name -match "(?i)email|code" }).Count -eq 0) "email sent $ok1, code sent $ok2"
  } else {
    # (UIA tree empty on Welcome: sign in by clicking the centered Email field and Continue button, then typing the code)
    $rc = New-Object DlWin+RECT; $null = [DlWin]::GetWindowRect($hwnd, [ref]$rc)
    $cx = [int](($rc.L + $rc.R) / 2); $h = $rc.B - $rc.T
    $null = [DlWin]::Front($hwnd); Start-Sleep -Milliseconds 300
    [DlWin]::Click($cx, [int]($rc.T + $h * 0.58)); Start-Sleep -Milliseconds 400
    [System.Windows.Forms.SendKeys]::SendWait("lin@example.com"); Start-Sleep -Milliseconds 400
    [DlWin]::Click($cx, [int]($rc.T + $h * 0.65)); Start-Sleep -Seconds 3
    DShot "code"
    [System.Windows.Forms.SendKeys]::SendWait("424242"); Start-Sleep -Milliseconds 400
    [DlWin]::keybd_event(0x0D, 0, 0, [UIntPtr]::Zero); Start-Sleep -Milliseconds 40; [DlWin]::keybd_event(0x0D, 0, 2, [UIntPtr]::Zero)
    Start-Sleep -Seconds 5
    DNote "sign-in-fallback" "clicked email/continue at x=$cx h=$h; stub pages=$(try { (Invoke-RestMethod -Uri "$Api/__stub/hold" -TimeoutSec 3).task_file_pages } catch { 'err' })"
  }
  # (close the first-launch onboarding sheet if shown: a tool window titled 'Comma', Close disc 44px from top-right)
  $sheet = [DlWin]::All() | Where-Object { [DlWin]::Pid($_) -eq [uint32]$NewPid -and [DlWin]::IsWindowVisible($_) -and [DlWin]::Title($_) -ceq "Comma" -and (([DlWin]::GetWindowLongW($_, -20)) -band 0x80) } | Select-Object -First 1
  if ($sheet) {
    $null = [DlWin]::Front($sheet); Start-Sleep -Milliseconds 500
    $sr = New-Object DlWin+RECT; $null = [DlWin]::GetWindowRect($sheet, [ref]$sr)
    [DlWin]::Click($sr.R - 44, $sr.T + 44); Start-Sleep -Seconds 2
    $null = [DlWin]::ShowWindow($hwnd, 9); $null = [DlWin]::Front($hwnd)
    DNote "onboarding-sheet" "closed"
  }
    # (its workspace and Home before Drive is opened; the Drive node given time to start)
  Start-Sleep -Seconds 10
  Nudge; Start-Sleep -Milliseconds 500
  DShot "home"
  DNote "named-home" (Named-Lines)

  # ---- Drive opened as a person does: its sidebar item ------------------------------------------------------------
  $nav = $null; $sw = [System.Diagnostics.Stopwatch]::StartNew()
  do { $nav = @(Named "Drive" | Where-Object { -not $_.Current.IsOffscreen }) | Select-Object -First 1; if (-not $nav) { Nudge; Start-Sleep -Milliseconds 500 } } while (-not $nav -and $sw.ElapsedMilliseconds -lt 5000)
  if (-not $nav) {
    $null = [DlWin]::ShowWindow($hwnd, 6); Start-Sleep -Milliseconds 500
    $pWake = Start-Process -FilePath $Exe -ArgumentList @("comma-staging://home/compose?text=ping") -PassThru
    $null = $pWake.WaitForExit(15000)
    Start-Sleep -Seconds 2
    DNote "named-after-link" (Named-Lines)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    do { $nav = @(Named "Drive" | Where-Object { -not $_.Current.IsOffscreen }) | Select-Object -First 1; if (-not $nav) { Nudge; Start-Sleep -Milliseconds 500 } } while (-not $nav -and $sw.ElapsedMilliseconds -lt 10000)
  }
  DNote "drive-nav" "$(if ($nav) { El-Line $nav } else { 'not found' })"
  if (-not $nav) { throw "no Drive item in the sidebar" }
  $p = $null
  $t0 = Get-Date
  if ($nav.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke(); DNote "drive-open" "invoked" }
  elseif ($nav.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) { $p.Select(); DNote "drive-open" "selected" }
  else { $br = $nav.Current.BoundingRectangle; [DlWin]::Click([int]($br.X + $br.Width / 2), [int]($br.Y + $br.Height / 2)); DNote "drive-open" "clicked" }

  $firstAt = -1; $steps = @(); $at15 = $null; $loadingAfter = @(); $hostedAt = @()
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt 20000) {
    Nudge; Start-Sleep -Milliseconds 250
    $t = [int]((Get-Date) - $t0).TotalMilliseconds
    $f = File-Shown; $l = Loading-Shown; $h = Hosted-Shown
    if ($f -and $firstAt -lt 0) { $firstAt = $t }
    if ($l -and $firstAt -ge 0) { $loadingAfter += $t }
    if ($h) { $hostedAt += $t }
    $steps += "$t ms: $DlFile=$f loading=$l notes.md=$h"
    if ($t -ge $DlStillMs -and $null -eq $at15) {
      $at15 = @{ t = $t; file = $f; loading = $l }
      DShot "at15"
      DNote "named-at15" (Named-Lines)
    }
    if ($t -ge 4000 -and $t -lt 4300) { DShot "at4" }
  }
  DNote "steps" $steps
  $hold = $null; try { $hold = Invoke-RestMethod -Uri "$Api/__stub/hold" -TimeoutSec 5 } catch { }
  DNote "stub-hold" $hold
  $pages = if ($hold) { [int]$hold.task_file_pages } else { -1 }
  Verdict "drivelist" "the scripted API served the 3 slow Task Files pages" ($pages -ge 3) "pages served: $pages"
  Verdict "drivelist" "the node's $DlFile listed within $DlWithinMs ms of opening Drive" ($firstAt -ge 0 -and $firstAt -le $DlWithinMs) "first at $(if ($firstAt -ge 0) { "$firstAt ms" } else { 'never in 20 s' })"
  Verdict "drivelist" "at $DlStillMs ms: $DlFile still listed and no 'Loading Drive…'" ($at15 -and $at15.file -and -not $at15.loading) "$(if ($at15) { "at $($at15.t) ms: file=$($at15.file) loading=$($at15.loading)" } else { 'not read' })"
  Verdict "drivelist" "no 'Loading Drive…' once $DlFile was listed" ($firstAt -ge 0 -and $loadingAfter.Count -eq 0) "$(if ($loadingAfter.Count) { "shown at $($loadingAfter[0]) ms and $($loadingAfter.Count - 1) more reads" } else { 'none' })"
  Verdict "drivelist" "the stub's hosted notes.md never shown (the node's comma-drive in its place)" ($hostedAt.Count -eq 0) "$(if ($hostedAt.Count) { "shown at $($hostedAt[0]) ms, $($hostedAt.Count) reads" } else { 'never' })"
  DNote "listing-log" @(foreach ($logDir in @((Join-Path $PionData "host\logs"), (Join-Path $InstallRoot "logs"))) { if (Test-Path -LiteralPath $logDir) { Get-ChildItem -LiteralPath $logDir -Filter "*.log" -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -ErrorAction SilentlyContinue | Where-Object { $_ -match "synchronicity listed|Drive" } | Select-Object -Last 15 } } })
} catch {
  Verdict "drivelist" "the drivelist drill ran to its end" $false "$($_.Exception.Message) at $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())"
} finally {
  if ($stubProc) { Stop-Process -Id $stubProc.Id -Force -ErrorAction SilentlyContinue }
  foreach ($f in @($stubOut, $stubErr, $appOut, $appErr)) { if ($f -and (Test-Path -LiteralPath $f)) { Copy-Item -LiteralPath $f -Destination (Join-Path $Logs (Split-Path $f -Leaf)) -Force } }
  foreach ($logDir in @((Join-Path $PionData "host\logs"), (Join-Path $InstallRoot "logs"))) {
    if (Test-Path -LiteralPath $logDir) { Get-ChildItem -LiteralPath $logDir -Filter "*.log" -File -ErrorAction SilentlyContinue | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $Logs "drivelist-host-$($_.Name)") -Force } }
  }
}
