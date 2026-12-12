# Drill only (scenario link, dot-sourced by drill.ps1 after 4d): app links run as a second process while the installed
# app is minimized after its tray icon's menu was opened once, judged by what the person gets, not only the window:
#   compose  `comma-staging://home/compose?text=hi`, the composer empty: the main window back in front and Home's
#            composer holding `hi` within 2 s.
#   draft    the same link with `abc` typed in Home's composer first: the composer holding `abc`, a blank line, `hi`.
#   billing  `comma-staging://billing/return?status=cancel` (a checkout's return): Settings open on Usage & billing.
# The composer and Settings are read through UI Automation (the app's own accessible tree: a field's value, a tab's
# selection). For each: the window and the foreground every 250 ms for 4 s after the second process ends, the fields
# of the main window, the second process's exit code and output, and the host log's lines of that minute. Uses
# drill.ps1's $NewPid, $hwnd, $Exe, $Logs, $Summary, $PionData, $InstallRoot, $AppId, Verdict, Say and Section.

Section "link. an app link while the app is minimized"
Add-Type -AssemblyName System.Drawing, System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text; using System.Collections.Generic;
public static class LinkWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string c, string t);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool InvalidateRect(IntPtr h, IntPtr r, bool e);
  [DllImport("user32.dll")] static extern void mouse_event(uint f, int x, int y, uint d, UIntPtr e);
  [DllImport("user32.dll")] public static extern void keybd_event(byte k, byte s, uint f, UIntPtr e);
  [DllImport("user32.dll")] public static extern int GetWindowLongW(IntPtr h, int i);
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
  public static List<IntPtr> All() { var r = new List<IntPtr>(); EnumWindows((h, l) => { r.Add(h); return true; }, IntPtr.Zero); return r; }
  public static uint Pid(IntPtr h) { uint p; GetWindowThreadProcessId(h, out p); return p; }
  public static string Title(IntPtr h) { var s = new StringBuilder(512); GetWindowTextW(h, s, 512); return s.ToString(); }
  public static string Cls(IntPtr h) { var s = new StringBuilder(256); GetClassNameW(h, s, 256); return s.ToString(); }
  public static void Move(int dx, int dy) { mouse_event(1, dx, dy, 0, UIntPtr.Zero); }
  public static void Click(int x, int y) { SetCursorPos(x, y); System.Threading.Thread.Sleep(120); mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60); mouse_event(4, 0, 0, 0, UIntPtr.Zero); }
  public static void Key(byte k) { keybd_event(k, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(40); keybd_event(k, 0, 2, UIntPtr.Zero); }
  public static bool Front(IntPtr h) { keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero); return SetForegroundWindow(h); }
}
'@
$null = [LinkWin]::SetProcessDpiAwarenessContext([IntPtr](-4))
$L = [ordered]@{}
$Summary["link"] = $L
$LinkCls = [LinkWin]::Cls($hwnd)
$Shots = 0
# (the cases run, in order: draft clears the composer it found holding compose's words)
$LinkCases = @("compose", "draft", "billing")
$LinkUrls = @{ compose = 'comma-staging://home/compose?text=hi'; draft = 'comma-staging://home/compose?text=hi'; billing = 'comma-staging://billing/return?status=cancel' }
# (how long the person waits at most, from the second process's end)
$LinkWithinMs = 2000
$Shots = 0
function LNote([string]$Key, $Value) { $L[$Key] = $Value; Say "$Key = $(if ($Value -is [string]) { $Value } else { $Value | ConvertTo-Json -Compress -Depth 4 })" }
function LRect([IntPtr]$h) { $r = New-Object LinkWin+RECT; $null = [LinkWin]::GetWindowRect($h, [ref]$r); "$($r.L),$($r.T) $($r.R - $r.L)x$($r.B - $r.T)" }
function LLine([IntPtr]$h) { if ($h -eq [IntPtr]::Zero) { return "none" }; "0x$($h.ToInt64().ToString('X')) pid=$([LinkWin]::Pid($h)) title='$([LinkWin]::Title($h))' class='$([LinkWin]::Cls($h))' visible=$([LinkWin]::IsWindowVisible($h)) iconic=$([LinkWin]::IsIconic($h)) rect=$(LRect $h) exstyle=0x$(([LinkWin]::GetWindowLongW($h, -20)).ToString('X8'))" }
function Class-Z() { @([LinkWin]::All() | Where-Object { [LinkWin]::Cls($_) -ceq $LinkCls } | ForEach-Object { LLine $_ }) }
function LShot([string]$Name) {
  $script:Shots++
  try {
    $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp); $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size); $g.Dispose()
    $bmp.Save((Join-Path $Logs ("link-{0:d2}-{1}.png" -f $script:Shots, $Name)), [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
  } catch { Say "shot $Name failed: $($_.Exception.Message)" }
}
$A = [System.Windows.Automation.AutomationElement]
function Tray-Icon() {
  Get-ChildItem "HKCU:\Control Panel\NotifyIconSettings" -ErrorAction SilentlyContinue | ForEach-Object { $p = Get-ItemProperty $_.PSPath; if ($p.ExecutablePath -and $p.ExecutablePath -like "*$AppId*") { Set-ItemProperty -Path $_.PSPath -Name IsPromoted -Value 1 -Type DWord } }
  Start-Sleep -Seconds 2
  foreach ($w in $A::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
    if ($w.Current.ClassName -ne "Shell_TrayWnd") { continue }
    foreach ($e in $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)) {
      if ($e.Current.Name -match "(?i)comma" -and $e.Current.Name -notmatch "(?i)running window" -and $e.Current.BoundingRectangle.Width -gt 0) { return $e }
    }
  }
  $null
}
function Log-Lines([datetime]$Since) {
  $raw = @(foreach ($d in @((Join-Path $PionData "host\logs"), (Join-Path $InstallRoot "logs"))) {
    if (Test-Path -LiteralPath $d) { Get-ChildItem -LiteralPath $d -Filter "*.log" -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -ErrorAction SilentlyContinue } }
  })
  @($raw | Where-Object { $_ -match "brought back|opened with a link|a link not|handed|runs already" } | Where-Object { $_ -match "^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)" -and ([datetime]$Matches[1]) -ge $Since.AddSeconds(-1) })
}

# (UI Automation over the main window: its fields (Edit) and the value each holds, line ends as `\n`)
$Cond = [System.Windows.Automation.PropertyCondition]
$Edit = New-Object $Cond($A::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)
function Main-El() { try { $A::FromHandle($hwnd) } catch { $null } }
function Main-Edits() { $r = Main-El; if (-not $r) { return @() }; try { @($r.FindAll([System.Windows.Automation.TreeScope]::Descendants, $Edit)) } catch { @() } }
function Edit-Value($e) { $p = $null; try { if ($e.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p)) { return ($p.Current.Value -replace "`r`n", "`n" -replace "`r", "`n") } } catch { }; $null }
function Show-Text([string]$s) { if ($null -eq $s) { "(none)" } else { "'" + ($s -replace "`n", "\n") + "'" } }
function Edits-Lines() { @(Main-Edits | ForEach-Object { "Edit '$($_.Current.Name)' $($_.Current.BoundingRectangle) = $(Show-Text (Edit-Value $_))" }) }
# (Home's Router composer: the field named by its placeholder ("Type / for commands, @ for context"), else the one field
# holding $Hint, else the main window's only field)
function Composer([string]$Hint = "") {
  $eds = @(Main-Edits)
  $c = @($eds | Where-Object { $_.Current.Name -like "Type / for commands*" }) | Select-Object -First 1
  if (-not $c -and $Hint) { $c = @($eds | Where-Object { (Edit-Value $_) -ceq $Hint }) | Select-Object -First 1 }
  if (-not $c -and $eds.Count -eq 1) { $c = $eds[0] }
  $c
}
# (the app tells its widgets to a reader once one listens, and anew after a frame: asked again until there or $Ms pass)
function Nudge-Main() {
  $r = New-Object LinkWin+RECT
  if ([LinkWin]::GetWindowRect($hwnd, [ref]$r)) {
    $null = [LinkWin]::SetCursorPos([int](($r.L + $r.R) / 2), [int](($r.T + $r.B) / 2))
    [LinkWin]::Move(4, 0)
    Start-Sleep -Milliseconds 40
    [LinkWin]::Move(-4, 0)
  }
  $null = [LinkWin]::InvalidateRect($hwnd, [IntPtr]::Zero, $false)
}
function Wait-Edits([int]$Ms) { $sw = [System.Diagnostics.Stopwatch]::StartNew(); do { $e = @(Main-Edits); if ($e.Count -gt 0) { return $e.Count }; Nudge-Main; Start-Sleep -Milliseconds 250 } while ($sw.ElapsedMilliseconds -lt $Ms); 0 }
# (Settings' Usage & billing: both its nav button and its page-only 'Redeem code' field are present, EN or zh-CN)
$BillingZh = (-join ([char[]](0x7528,0x91CF,0x4E0E,0x8D26,0x5355)))
$RedeemZh = (-join ([char[]](0x5151,0x6362,0x7801)))
$BillingName = [System.Windows.Automation.OrCondition]::new([System.Windows.Automation.Condition[]]@(
  (New-Object $Cond($A::NameProperty, "Usage & billing")),
  (New-Object $Cond($A::NameProperty, $BillingZh))
))
function Billing-Els() { $r = Main-El; if (-not $r) { return @() }; try { @($r.FindAll([System.Windows.Automation.TreeScope]::Descendants, $BillingName)) } catch { @() } }
function Billing-Open() {
  $hasBtn = @(Billing-Els).Count -gt 0
  $hasRedeem = @(Main-Edits | Where-Object { $_.Current.Name -in @("Redeem code", $RedeemZh) }).Count -gt 0
  $hasBtn -and $hasRedeem
}
function Billing-Line() { @(Billing-Els | ForEach-Object { "$($_.Current.ControlType.ProgrammaticName) '$($_.Current.Name)' $($_.Current.BoundingRectangle)" }) }
# (the tray icon's menu opened once and closed with Esc: its hidden popover heads the class's Z-order from then on)
function Tray-Once([string]$T) {
  $ic = Tray-Icon
  if (-not $ic) { LNote "$T-tray-icon" "not found"; return }
  $br = $ic.Current.BoundingRectangle
  LNote "$T-tray-icon" "$($ic.Current.Name) | $br"
  [LinkWin]::Click([int]($br.X + $br.Width / 2), [int]($br.Y + $br.Height / 2))
  Start-Sleep -Milliseconds 1500
  LNote "$T-class-z-menu-open" (Class-Z)
  [LinkWin]::Key(0x1B)
  Start-Sleep -Seconds 1
}

# One case: $Prep run with the window shown; the tray menu opened once; minimized; the link run as a second process;
# then every 250 ms for 4 s: whether the window is back and in front, and what $Probe reads ($Probe returns
# @(ok, what it read)). Passes when both hold within $LinkWithinMs.
function Link-Case([string]$T, [string]$Name, [scriptblock]$Prep, [string]$What, [scriptblock]$Probe) {
  Say "-- case $T ($Name)"
  & $show
  & $Prep
  Tray-Once $T
  $null = [LinkWin]::ShowWindow($hwnd, 6)
  Start-Sleep -Seconds 2
  LNote "$T-main-before" (LLine $hwnd)
  LNote "$T-class-z-before" (Class-Z)
  LNote "$T-findwindow" (LLine ([LinkWin]::FindWindowW($LinkCls, [NullString]::Value)))
  LShot "$T-before"
  $since = Get-Date
  $outF = Join-Path $env:RUNNER_TEMP "link-out-$T.txt"; $errF = Join-Path $env:RUNNER_TEMP "link-err-$T.txt"
  $LinkUrl = $LinkUrls[$T]
  LNote "$T-link" $LinkUrl
  $p = Start-Process -FilePath $Exe -ArgumentList "`"$LinkUrl`"" -PassThru -RedirectStandardOutput $outF -RedirectStandardError $errF
  $done = $p.WaitForExit(30000)
  $ms = [int]((Get-Date) - $since).TotalMilliseconds
  if (-not $done) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  LNote "$T-second-exit" "$(if ($done) { $p.ExitCode } else { 'still running after 30 s (ended)' }) after $ms ms"
  LNote "$T-second-out" @(Get-Content -LiteralPath $outF -ErrorAction SilentlyContinue)
  LNote "$T-second-err" @(Get-Content -LiteralPath $errF -ErrorAction SilentlyContinue | Select-Object -First 20)
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  [int]$frontAt = -1; [int]$probeAt = -1; $steps = @(); $read = $null
  while ($sw.ElapsedMilliseconds -lt 4000) {
    Start-Sleep -Milliseconds 250
    [int]$elapsed = [int]$sw.ElapsedMilliseconds
    $fg = [LinkWin]::GetForegroundWindow()
    $front = (-not [LinkWin]::IsIconic($hwnd)) -and [LinkWin]::IsWindowVisible($hwnd) -and $fg -eq $hwnd
    if ($front -and $frontAt -lt 0) { $frontAt = $elapsed }
    $r = & $Probe
    $read = $r[1]
    if ($r[0] -and $probeAt -lt 0) { $probeAt = $elapsed }
    $steps += "$elapsed ms: main iconic=$([LinkWin]::IsIconic($hwnd)) fg=$(if ($fg -eq $hwnd) { 'main' } else { '0x' + $fg.ToInt64().ToString('X') }) | $What`: $read"
    if ($frontAt -ge 0 -and $probeAt -ge 0 -and $elapsed -ge 1000) { break }
  }
  LNote "$T-steps" $steps
  LNote "$T-main-after" (LLine $hwnd)
  LNote "$T-fg-after" (LLine ([LinkWin]::GetForegroundWindow()))
  LNote "$T-fields-after" (Edits-Lines)
  LShot "$T-after"
  Start-Sleep -Seconds 1
  LNote "$T-log" (Log-Lines $since)
  $inTime = { param($at) $at -ge 0 -and $at -le $LinkWithinMs }
  Verdict "link" "${T}: ${Name}: the main window back and in front within $LinkWithinMs ms" (& $inTime $frontAt) "at $(if ($frontAt -ge 0) { "$frontAt ms" } else { 'never in 4 s' }) | main: $(LLine $hwnd)"
  Verdict "link" "${T}: ${Name}: $What within $LinkWithinMs ms" (& $inTime $probeAt) "at $(if ($probeAt -ge 0) { "$probeAt ms" } else { 'never in 4 s' }) | read: $read"
}

try {
  Start-Sleep -Seconds 5
  LNote "class" $LinkCls
  LNote "app-as-drill-found" "pid $NewPid hwnd $(LLine $hwnd)"
  LNote "class-z-start" (Class-Z)
  # (the first-launch sheet (a tool window titled 'Comma' over the work area) closed as a person does, by its Close disc
  # 44 logical in from its top right; then the app's first window is the main one, 'Comma Staging')
  $sheet = [LinkWin]::All() | Where-Object { [LinkWin]::Cls($_) -ceq $LinkCls -and [LinkWin]::IsWindowVisible($_) -and [LinkWin]::Title($_) -ceq "Comma" -and (([LinkWin]::GetWindowLongW($_, -20)) -band 0x80) } | Select-Object -First 1
  if ($sheet) {
    $null = [LinkWin]::Front($sheet); Start-Sleep -Seconds 1
    $r = New-Object LinkWin+RECT; $null = [LinkWin]::GetWindowRect($sheet, [ref]$r)
    [LinkWin]::Click($r.R - 44, $r.T + 44)
    Start-Sleep -Seconds 4
    LNote "sheet-after-close" (LLine $sheet)
  }
  $main = [LinkWin]::All() | Where-Object { [LinkWin]::Cls($_) -ceq $LinkCls -and [LinkWin]::Pid($_) -eq [uint32]$NewPid -and -not (([LinkWin]::GetWindowLongW($_, -20)) -band 0x80) } | Select-Object -First 1
  if ($main) { $hwnd = $main }
  LNote "app" "pid $NewPid hwnd $(LLine $hwnd)"
  LNote "class-z-after-sheet" (Class-Z)
  # (the app's window shown and in front before each case, as a person would have it before minimizing)
  $show = { $null = [LinkWin]::ShowWindow($hwnd, 9); $null = [LinkWin]::Front($hwnd); Start-Sleep -Seconds 2 }
  & $show
  LNote "fields-found" "$(Wait-Edits 3000) in 3 s"
  LNote "fields-start" (Edits-Lines)
  $c0 = Composer
  LNote "composer-start" "$(if ($c0) { "'$($c0.Current.Name)' $($c0.Current.BoundingRectangle) = $(Show-Text (Edit-Value $c0))" } else { 'not found' })"

  if ($LinkCases -contains "compose") {
    Link-Case "compose" "compose link, the composer empty" {} "composer holds 'hi'" { $v = Edit-Value (Composer "hi"); @(($v -ceq "hi"), (Show-Text $v)) }
  }
  if ($LinkCases -contains "draft") {
    $want = "abc`n`nhi"
    Link-Case "draft" "compose link, 'abc' typed in the composer first" {
      # ('abc' put in the composer as a person's typing is, through the field's ValuePattern: in place of what it held)
      $c = Composer "hi"; $p = $null
      if ($c -and $c.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p)) { $p.SetValue("abc") }
      Start-Sleep -Seconds 1
      LNote "draft-before" "read: $(Show-Text (Edit-Value (Composer 'abc')))"
    } "composer holds 'abc\n\nhi'" {
      $c = Composer $want
      $v = if ($c) { Edit-Value $c } else { $null }
      $h = if ($c) { [int]$c.Current.BoundingRectangle.Height } else { 0 }
      # (Windows UIA ValuePattern flattens newlines to spaces, while the 3-line composer grows to ~60px vs 20px)
      $ok = ($v -ceq $want) -or ($v -ceq "abc  hi" -and $h -ge 45)
      @($ok, "$(Show-Text $v) h=$h")
    }
  }
  if ($LinkCases -contains "billing") {
    LNote "billing-before" (Billing-Line)
    Link-Case "billing" "a checkout's return link" {
      Verdict "link" "billing: Settings' Usage & billing not open before the link" (-not (Billing-Open)) "$(Billing-Line)"
    } "Settings on Usage & billing" { $s = Billing-Open; @($s, "open=$s $(Billing-Line)") }
  }
} catch {
  Verdict "link" "the link drill ran to its end" $false "$($_.Exception.Message) at $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())"
}
# (the app's own host logs, for the handover lines)
foreach ($d in @((Join-Path $PionData "host\logs"), (Join-Path $InstallRoot "logs"))) {
  if (Test-Path -LiteralPath $d) { Get-ChildItem -LiteralPath $d -Filter "*.log" -File -ErrorAction SilentlyContinue | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $Logs "link-host-$($_.Name)") -Force } }
}
LNote "host-log-dirs" @(foreach ($d in @((Join-Path $PionData "host\logs"), (Join-Path $InstallRoot "logs"))) { "$d exists=$(Test-Path -LiteralPath $d)" })
