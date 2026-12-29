# Point to Ask real-hotkey probe on Windows (twohop.ps1 -PointAsk, scenario twohoppa): runs against a real installed
# Comma desktop process and sends real Win32 keyboard input + real RegisterHotKey contention across 4 scenarios:
#   1. default_trigger_and_focus: Ctrl+Alt+Space opens the Point to Ask selection overlay, tracks the new non-main
#      overlay HWND across WM_NULL probes (no HUNG/NO-ANSWER), records foreground/GUI focus separately from visibility,
#      checks host logs for no overlay-open failure or front_no_activate=false, and verifies Esc closes that exact HWND
#      cleanly while the main window survives.
#   2. occupied_hotkey_rollback: the probe holds Ctrl+Shift+J with Win32 RegisterHotKey, drives Settings -> Keyboard
#      shortcuts -> Point to Ask recorder via UI Automation + Ctrl+Shift+J, verifies the zero-PII host failure
#      diagnostic ("point_ask: the global shortcut Ctrl+Shift+J is not this system's to give"), closes Settings, and
#      verifies the prior valid shortcut (Ctrl+Alt+Space) still triggers Point to Ask and exits cleanly on Esc.
#   3. single_alt_record_and_trigger: opens Settings -> Keyboard shortcuts -> Point to Ask recorder, sends real single
#      Alt+Q (no Ctrl/Shift/Win), verifies recording commits and persists as Alt+Q in the same poll iteration (UIA
#      label + cache.sqlite) and remains persisted after closing Settings, verifies real Alt+Q triggers Point to Ask and
#      exits cleanly on Esc, and verifies reverse key release order (Alt up before Q up) also triggers and closes cleanly.
#   4. external_foreground_trigger: spawns an external child process owning a visible WinForms window, focuses that
#      external window as foreground (PID != AppPid), sends Ctrl+Alt+Space, and verifies Point to Ask still opens,
#      responds to WM_NULL, and closes cleanly on Esc while both the external window and Comma main window survive.
#
# Prints one compact JSON object on stdout.
#   pwsh -NoProfile -File windows-drill/pointask-probe.ps1 -AppPid <pid> -HostLogs <dir> -PionData <dir>
# Pure verdict evaluation and byte-offset log helpers live in pointask-probe-check.ps1 (no param block).
param(
  [Parameter(Mandatory = $true)][int]$AppPid,
  [string]$HostLogs = "",
  [string]$PionData = "",
  [int]$UiTimeoutSeconds = 30
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

if ($AppPid -le 0) { throw "-AppPid must be a positive process id (got $AppPid)" }
. (Join-Path $PSScriptRoot "pointask-probe-check.ps1")

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
if (-not ("PaWin" -as [type])) {
  Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public sealed class PaWinInfo {
  public long Hwnd;
  public int Width;
  public int Height;
  public int MonWidth;
  public int MonHeight;
  public bool IsTool;
  public string Title;
}

public static class PaWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)]
  public struct MONITORINFO {
    public int cbSize;
    public RECT rcMonitor;
    public RECT rcWork;
    public uint dwFlags;
  }
  [StructLayout(LayoutKind.Sequential)]
  public struct GUITHREADINFO {
    public int cbSize, flags;
    public IntPtr hwndActive, hwndFocus, hwndCapture, hwndMenuOwner, hwndMoveSize, hwndCaret;
    public RECT rcCaret;
  }

  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr h);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out int pid);
  [DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint idThread, ref GUITHREADINFO lpgui);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, int msg, IntPtr w, IntPtr l, int flags, int ms, out IntPtr r);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern int GetWindowLongW(IntPtr h, int i);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint dwFlags);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfoW(IntPtr hMonitor, ref MONITORINFO lpmi);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint gaFlags);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] static extern bool InvalidateRect(IntPtr h, IntPtr r, bool e);
  [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] static extern void mouse_event(uint f, int x, int y, uint d, UIntPtr e);
  [DllImport("user32.dll")] static extern uint MapVirtualKeyW(uint uCode, uint uMapType);
  [DllImport("user32.dll")] static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
  [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
  [DllImport("user32.dll", SetLastError = true)] static extern bool UnregisterHotKey(IntPtr hWnd, int id);
  [DllImport("uiautomationcore.dll")] public static extern bool UiaClientsAreListening();

  const uint KEYEVENTF_KEYUP = 0x0002;
  const uint MOUSEEVENTF_WHEEL = 0x0800;
  const uint MONITOR_DEFAULTTONEAREST = 2;
  const uint GA_ROOT = 2;
  const uint WM_KEYDOWN = 0x0100;
  const uint WM_KEYUP = 0x0101;

  static List<IntPtr> Of(int pid) {
    var o = new List<IntPtr>();
    EnumWindows((h, l) => {
      int p; GetWindowThreadProcessId(h, out p);
      if (p == pid && IsWindowVisible(h)) o.Add(h);
      return true;
    }, IntPtr.Zero);
    return o;
  }

  public static int Count(int pid) { return Of(pid).Count; }

  public static PaWinInfo[] VisibleWindows(int pid) {
    var o = new List<PaWinInfo>();
    foreach (var h in Of(pid)) {
      RECT r; GetWindowRect(h, out r);
      int monW = 0, monH = 0;
      IntPtr hMon = MonitorFromWindow(h, MONITOR_DEFAULTTONEAREST);
      if (hMon != IntPtr.Zero) {
        var mi = new MONITORINFO();
        mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        if (GetMonitorInfoW(hMon, ref mi)) {
          monW = mi.rcMonitor.R - mi.rcMonitor.L;
          monH = mi.rcMonitor.B - mi.rcMonitor.T;
        }
      }
      var sb = new StringBuilder(256);
      GetWindowTextW(h, sb, 256);
      o.Add(new PaWinInfo {
        Hwnd = h.ToInt64(),
        Width = r.R - r.L,
        Height = r.B - r.T,
        MonWidth = monW,
        MonHeight = monH,
        IsTool = (GetWindowLongW(h, -20) & 0x80) != 0,
        Title = sb.ToString()
      });
    }
    return o.ToArray();
  }

  public static string[] VisibleTitles(int pid) {
    var o = new List<string>();
    foreach (var h in Of(pid)) {
      var sb = new StringBuilder(256);
      GetWindowTextW(h, sb, 256);
      o.Add(sb.ToString());
    }
    return o.ToArray();
  }

  public static bool IsVisibleOfPid(int pid, long hwndVal) {
    if (hwndVal == 0) return false;
    IntPtr h = (IntPtr)hwndVal;
    int p; GetWindowThreadProcessId(h, out p);
    return p == pid && IsWindowVisible(h);
  }

  public static long GetForegroundHwnd() {
    return GetForegroundWindow().ToInt64();
  }

  public static long GetFocusedHwnd(int pid) {
    IntPtr fg = GetForegroundWindow();
    if (fg != IntPtr.Zero) {
      int fgPid;
      uint fgTid = GetWindowThreadProcessId(fg, out fgPid);
      if (fgPid == pid && fgTid != 0) {
        var gti = new GUITHREADINFO();
        gti.cbSize = Marshal.SizeOf(typeof(GUITHREADINFO));
        if (GetGUIThreadInfo(fgTid, ref gti) && gti.hwndFocus != IntPtr.Zero) {
          return gti.hwndFocus.ToInt64();
        }
      }
    }
    foreach (var h in Of(pid)) {
      int p;
      uint tid = GetWindowThreadProcessId(h, out p);
      if (tid == 0) continue;
      var gti = new GUITHREADINFO();
      gti.cbSize = Marshal.SizeOf(typeof(GUITHREADINFO));
      if (GetGUIThreadInfo(tid, ref gti) && gti.hwndFocus != IntPtr.Zero) {
        return gti.hwndFocus.ToInt64();
      }
    }
    return 0L;
  }

  public static bool IsTargetFocused(int pid, long targetHwnd) {
    if (targetHwnd == 0L) return false;
    IntPtr target = (IntPtr)targetHwnd;
    int tPid;
    uint targetTid = GetWindowThreadProcessId(target, out tPid);
    if (tPid != pid || targetTid == 0) return false;

    IntPtr fg = GetForegroundWindow();
    if (fg == target || (fg != IntPtr.Zero && GetAncestor(fg, GA_ROOT) == target)) {
      return true;
    }

    var gti = new GUITHREADINFO();
    gti.cbSize = Marshal.SizeOf(typeof(GUITHREADINFO));
    if (GetGUIThreadInfo(targetTid, ref gti)) {
      if (gti.hwndFocus == target || (gti.hwndFocus != IntPtr.Zero && GetAncestor(gti.hwndFocus, GA_ROOT) == target)) {
        return true;
      }
      if (gti.hwndActive == target || (gti.hwndActive != IntPtr.Zero && GetAncestor(gti.hwndActive, GA_ROOT) == target)) {
        return true;
      }
    }
    return false;
  }

  public static string ProbeOne(long hwndVal) {
    if (hwndVal == 0) return "0 NO-ANSWER";
    IntPtr h = (IntPtr)hwndVal;
    IntPtr r;
    var sw = System.Diagnostics.Stopwatch.StartNew();
    bool ans = SendMessageTimeout(h, 0, IntPtr.Zero, IntPtr.Zero, 2, 1000, out r) != IntPtr.Zero;
    return hwndVal.ToString("x") + (IsHungAppWindow(h) ? " HUNG" : " ok") + (ans ? " answers " + sw.ElapsedMilliseconds + "ms" : " NO-ANSWER");
  }

  public static string Probe(int pid) {
    var o = new List<string>();
    foreach (var h in Of(pid)) {
      o.Add(ProbeOne(h.ToInt64()));
    }
    return string.Join("; ", o);
  }

  public static IntPtr FindCommaWindow(int pid, bool tool) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      int p; GetWindowThreadProcessId(h, out p);
      if (p != pid || !IsWindowVisible(h)) return true;
      bool isTool = (GetWindowLongW(h, -20) & 0x80) != 0;
      if (isTool != tool) return true;
      var s = new StringBuilder(256);
      GetWindowTextW(h, s, 256);
      if (!s.ToString().StartsWith("Comma", StringComparison.Ordinal)) return true;
      found = h;
      return false;
    }, IntPtr.Zero);
    return found;
  }

  public static bool FrontWindow(IntPtr h) {
    if (h == IntPtr.Zero) return false;
    if (GetForegroundWindow() == h) return true;
    ShowWindow(h, 9);
    if (SetForegroundWindow(h) && GetForegroundWindow() == h) return true;
    // Only tap Alt if Windows refused to bring the Comma window forward.
    byte altScan = (byte)MapVirtualKeyW(0x12, 0);
    keybd_event(0x12, altScan, 0, UIntPtr.Zero);
    keybd_event(0x12, altScan, KEYEVENTF_KEYUP, UIntPtr.Zero);
    return SetForegroundWindow(h);
  }

  // A bare Alt can put WinForms in menu mode. The external host has an empty client area.
  public static void ActivateWindowNoAlt(IntPtr h) {
    if (h == IntPtr.Zero || GetForegroundWindow() == h) return;
    ShowWindow(h, 9);
    SetForegroundWindow(h);
    if (GetForegroundWindow() != h) Click(h, 0.5, 0.5, 0, 0);
  }

  public static void Nudge(IntPtr h, int n) {
    RECT r; if (!GetWindowRect(h, out r)) return;
    SetCursorPos(r.L + (int)((r.R - r.L) * (0.35 + 0.05 * (n % 3))), r.T + (int)((r.B - r.T) * 0.6));
    InvalidateRect(h, IntPtr.Zero, false);
  }

  public static void Bounce(IntPtr h) {
    ShowWindow(h, 6);
    Thread.Sleep(500);
    ShowWindow(h, 9);
  }

  public static void Click(IntPtr h, double fx, double fy, int dx, int dy) {
    RECT r; if (!GetWindowRect(h, out r)) return;
    SetCursorPos(r.L + (int)((r.R - r.L) * fx) + dx, r.T + (int)((r.B - r.T) * fy) + dy);
    Thread.Sleep(120);
    mouse_event(2, 0, 0, 0, UIntPtr.Zero);
    Thread.Sleep(60);
    mouse_event(4, 0, 0, 0, UIntPtr.Zero);
  }

  public static void ScrollDown(IntPtr h, int clicks) {
    RECT r; if (!GetWindowRect(h, out r)) return;
    SetCursorPos(r.L + (int)((r.R - r.L) * 0.60), r.T + (int)((r.B - r.T) * 0.55));
    Thread.Sleep(80);
    uint delta = unchecked((uint)(-120));
    for (int i = 0; i < clicks; i++) {
      mouse_event(MOUSEEVENTF_WHEEL, 0, 0, delta, UIntPtr.Zero);
      Thread.Sleep(80);
    }
  }

  static void KeyDown(byte vk) { keybd_event(vk, (byte)MapVirtualKeyW(vk, 0), 0, UIntPtr.Zero); }
  static void KeyUp(byte vk) { keybd_event(vk, (byte)MapVirtualKeyW(vk, 0), KEYEVENTF_KEYUP, UIntPtr.Zero); }

  public static void SendChord(byte[] mods, byte key) {
    var pressed = new List<byte>();
    try {
      foreach (var m in mods) {
        KeyDown(m);
        pressed.Add(m);
        Thread.Sleep(45);
      }
      KeyDown(key);
      Thread.Sleep(75);
      KeyUp(key);
      Thread.Sleep(55);
    } finally {
      for (int i = pressed.Count - 1; i >= 0; i--) {
        KeyUp(pressed[i]);
        Thread.Sleep(40);
      }
    }
  }

  public static void SendChordReverseRelease(byte[] mods, byte key) {
    var pressedMods = new List<byte>();
    bool keyPressed = false;
    try {
      foreach (var m in mods) {
        KeyDown(m);
        pressedMods.Add(m);
        Thread.Sleep(45);
      }
      KeyDown(key);
      keyPressed = true;
      Thread.Sleep(75);
      for (int i = pressedMods.Count - 1; i >= 0; i--) {
        KeyUp(pressedMods[i]);
        pressedMods.RemoveAt(i);
        Thread.Sleep(40);
      }
      Thread.Sleep(35);
      KeyUp(key);
      keyPressed = false;
      Thread.Sleep(55);
    } finally {
      for (int i = pressedMods.Count - 1; i >= 0; i--) {
        KeyUp(pressedMods[i]);
        Thread.Sleep(40);
      }
      if (keyPressed) {
        KeyUp(key);
        Thread.Sleep(40);
      }
    }
  }

  public static void Esc() { SendChord(new byte[0], 0x1B); }
  public static void CtrlAltSpace() { SendChord(new byte[] { 0x11, 0x12 }, 0x20); }
  public static void CtrlComma() { SendChord(new byte[] { 0x11 }, 0xBC); }
  public static void AltQ() { SendChord(new byte[] { 0x12 }, 0x51); }
  public static void AltQReverseRelease() { SendChordReverseRelease(new byte[] { 0x12 }, 0x51); }

  // Hold real modifier keys via keybd_event so GetKeyState reflects them in the foreground app, then deliver the
  // final key directly to the focused HWND via PostMessageW. Required for Scenario 2 because Windows intercepts
  // keybd_event for a RegisterHotKey-occupied chord into WM_HOTKEY before WM_KEYDOWN can reach the recorder.
  public static void SendFocusedChord(IntPtr win, byte[] mods, byte key) {
    var pressed = new List<byte>();
    try {
      foreach (var m in mods) {
        KeyDown(m);
        pressed.Add(m);
        Thread.Sleep(50);
      }
      int ignoredPid;
      uint tid = GetWindowThreadProcessId(win, out ignoredPid);
      var gti = new GUITHREADINFO();
      gti.cbSize = Marshal.SizeOf(typeof(GUITHREADINFO));
      IntPtr target = (tid != 0 && GetGUIThreadInfo(tid, ref gti) && gti.hwndFocus != IntPtr.Zero) ? gti.hwndFocus : win;
      uint scan = MapVirtualKeyW(key, 0);
      long downL = 1L | ((long)scan << 16);
      long upL = downL | (1L << 30) | (1L << 31);
      if (!PostMessageW(target, WM_KEYDOWN, (IntPtr)key, (IntPtr)downL)) {
        throw new Win32Exception(Marshal.GetLastWin32Error(), "PostMessageW(WM_KEYDOWN) failed");
      }
      Thread.Sleep(75);
      if (!PostMessageW(target, WM_KEYUP, (IntPtr)key, (IntPtr)upL)) {
        throw new Win32Exception(Marshal.GetLastWin32Error(), "PostMessageW(WM_KEYUP) failed");
      }
      Thread.Sleep(55);
    } finally {
      for (int i = pressed.Count - 1; i >= 0; i--) {
        KeyUp(pressed[i]);
        Thread.Sleep(40);
      }
    }
  }
  public static void CtrlShiftJFocused(IntPtr win) { SendFocusedChord(win, new byte[] { 0x11, 0x10 }, 0x4A); }

  public static int LastHotkeyError = 0;
  public static bool HoldHotkey(int id, uint mods, uint vk) {
    bool ok = RegisterHotKey(IntPtr.Zero, id, mods, vk);
    LastHotkeyError = ok ? 0 : Marshal.GetLastWin32Error();
    return ok;
  }
  public static bool ReleaseHotkey(int id) {
    bool ok = UnregisterHotKey(IntPtr.Zero, id);
    LastHotkeyError = ok ? 0 : Marshal.GetLastWin32Error();
    return ok;
  }
}
"@
}
if (-not ("PaUia" -as [type])) {
  Add-Type -ReferencedAssemblies ([System.Windows.Automation.AutomationElement].Assembly.Location), ([System.Windows.Automation.ControlType].Assembly.Location) -TypeDefinition @"
using System.Windows.Automation;
public static class PaUia {
  static AutomationFocusChangedEventHandler h;
  public static void Listen() {
    if (h != null) return;
    h = (s, e) => { };
    Automation.AddAutomationFocusChangedEventHandler(h);
  }
}
"@
}
[PaUia]::Listen()

function Get-LocalizedWords([string]$Key, [string[]]$Fallback) {
  $dir = Join-Path $PSScriptRoot "../../../../../shared/i18n/messages"
  $out = [System.Collections.Generic.List[string]]::new()
  foreach ($lang in @("en", "zh-CN")) {
    $f = Join-Path $dir "$lang.json"
    if (Test-Path -LiteralPath $f) {
      try {
        $obj = Get-Content -Raw -Encoding utf8 -LiteralPath $f | ConvertFrom-Json
        if ($obj -and $obj.PSObject.Properties[$Key]) {
          $v = [string]$obj.PSObject.Properties[$Key].Value
          if ($v -and -not $out.Contains($v)) { $out.Add($v) }
        }
      } catch { }
    }
  }
  foreach ($fb in $Fallback) {
    if ($fb -and -not $out.Contains($fb)) { $out.Add($fb) }
  }
  @($out)
}

$OnboardingCloseWords = Get-LocalizedWords "onboarding_close" @("Close onboarding", "关闭新手引导")
$KeyboardTabWords = Get-LocalizedWords "settings_keyboard_shortcuts" @("Keyboard shortcuts", "键盘快捷键")
$PointAskTitles = Get-LocalizedWords "settings_debug_point_to_ask_title" @("Point to Ask", "点选问答")
$PressShortcutWords = Get-LocalizedWords "settings_press_shortcut" @("Press shortcut", "按下快捷键")
$SettingsCloseWords = Get-LocalizedWords "settings_close" @("Close settings", "关闭设置")

function Filter-SafeDiagLines([string[]]$Lines) {
  @($Lines | Where-Object {
      $_ -match "point_ask:|point-to-ask|hotkey" -and
      $_ -notmatch "@|Bearer\s|tok-|ctok-|LEAKCANARY"
    })
}

function Read-PointAskPrefs() {
  if (-not $PionData -or -not (Test-Path -LiteralPath $PionData)) { return $null }
  $db = @(Get-ChildItem -LiteralPath $PionData -Recurse -File -Filter "cache.sqlite" -ErrorAction SilentlyContinue | Select-Object -First 1)
  if (-not $db.Count) { return $null }
  $py = @'
import json, sqlite3, sys
c = sqlite3.connect("file:" + sys.argv[1].replace("\\", "/") + "?mode=ro", uri=True, timeout=10)
r = c.execute("SELECT v FROM kv WHERE k = ?", ("comma.client-prefs",)).fetchone()
prefs = {}
if r and r[0]:
    for row in json.loads(r[0]):
        if isinstance(row, list) and len(row) == 2:
            prefs[str(row[0])] = str(row[1])
print(json.dumps({
    "pointToAskShortcut": prefs.get("pointToAskShortcut", ""),
    "pointToAskShortcutStatus": prefs.get("pointToAskShortcutStatus", ""),
    "pointToAskShortcutHeld": prefs.get("pointToAskShortcutHeld", ""),
}))
'@
  $out = & python -I -c $py $db[0].FullName 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
  try { return ($out | ConvertFrom-Json) } catch { return $null }
}

function Find-UiaButtons([IntPtr]$Window) {
  if ($Window -eq [IntPtr]::Zero) { return @() }
  try {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($Window)
    $isBtn = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
    @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $isBtn))
  } catch { @() }
}

function Get-UiaButtonNames([IntPtr]$Window, [int]$Limit = 25) {
  $names = [System.Collections.Generic.List[string]]::new()
  foreach ($e in @(Find-UiaButtons $Window)) {
    if ($names.Count -ge $Limit) { break }
    try {
      $nm = [string]$e.Current.Name
      if ($nm -and $nm -notmatch "@") {
        $tag = if ($e.Current.IsOffscreen) { " [offscreen]" } else { "" }
        $names.Add("$nm$tag")
      }
    } catch { }
  }
  ($names -join " | ")
}

function Find-UiaButtonExact([IntPtr]$Window, [string[]]$Names, [bool]$AllowOffscreen = $false) {
  foreach ($e in @(Find-UiaButtons $Window)) {
    try {
      if ($e.Current.Name -cin $Names -and $e.Current.IsEnabled -and ($AllowOffscreen -or -not $e.Current.IsOffscreen)) { return $e }
    } catch { }
  }
  $null
}

# Settings -> Keyboard shortcuts places settings_commands (Open Comma / Point to Ask / Quick Chat) below 15+ general
# shortcut rows, so the Point to Ask button starts below the scroll viewport (IsOffscreen == true). Match by enabled
# name prefix without filtering IsOffscreen.
function Find-PointAskRecorderButton([IntPtr]$Window) {
  foreach ($e in @(Find-UiaButtons $Window)) {
    try {
      $name = [string]$e.Current.Name
      foreach ($t in $PointAskTitles) {
        if ($name.StartsWith("$t`: ", [System.StringComparison]::Ordinal) -and $e.Current.IsEnabled) {
          return $e
        }
      }
    } catch { }
  }
  $null
}

function Count-MbuiWidgets([IntPtr]$Window) {
  if ($Window -eq [IntPtr]::Zero) { return 0 }
  try {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($Window)
    @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { "$($_.Current.FrameworkId)" -ceq "mbui" }).Count
  } catch { 0 }
}

function Try-ScrollIntoView($Element) {
  if (-not $Element) { return }
  try {
    $pattern = $null
    if ($Element.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$pattern)) {
      $pattern.ScrollIntoView()
    }
  } catch { }
}

function Invoke-UiaButton($Element) {
  $Element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Test-PointAskRecordingActive([IntPtr]$MainWindow, [int]$WaitSeconds) {
  $recUntil = (Get-Date).AddSeconds($WaitSeconds)
  while ((Get-Date) -lt $recUntil) {
    $cur = Find-PointAskRecorderButton $MainWindow
    if ($cur) {
      $nm = [string]$cur.Current.Name
      foreach ($pw in $PressShortcutWords) {
        if ($nm.EndsWith(": $pw", [System.StringComparison]::Ordinal)) {
          return $true
        }
      }
    }
    Start-Sleep -Milliseconds 200
  }
  $false
}

function Ensure-MainWindowReady([int]$TimeoutS) {
  $until = (Get-Date).AddSeconds($TimeoutS)
  $n = 0
  while ((Get-Date) -lt $until) {
    $sheet = [PaWin]::FindCommaWindow($AppPid, $true)
    $main = [PaWin]::FindCommaWindow($AppPid, $false)
    if ($sheet -ne [IntPtr]::Zero) {
      $x = Find-UiaButtonExact $sheet $OnboardingCloseWords
      if ($x) {
        try { Invoke-UiaButton $x } catch { }
      } elseif ($main -eq [IntPtr]::Zero -and ($n % 4 -eq 0)) {
        $null = [PaWin]::FrontWindow($sheet)
        [PaWin]::Click($sheet, 1, 0, -44, 44)
      }
      $n++
      Start-Sleep -Milliseconds 500
      continue
    }
    if ($main -ne [IntPtr]::Zero) {
      $null = [PaWin]::FrontWindow($main)
      if ((Count-MbuiWidgets $main) -gt 0) { return $main }
      $n++
      if ($n % 6 -eq 0) { [PaWin]::Bounce($main) } else { [PaWin]::Nudge($main, $n) }
    }
    Start-Sleep -Milliseconds 400
  }
  [PaWin]::FindCommaWindow($AppPid, $false)
}

function Open-PointAskRecorder([IntPtr]$MainWindow, [int]$TimeoutS) {
  $null = [PaWin]::FrontWindow($MainWindow)
  Start-Sleep -Milliseconds 300
  [PaWin]::CtrlComma()
  Start-Sleep -Milliseconds 500

  $until = (Get-Date).AddSeconds($TimeoutS)
  $kbBtn = $null
  $n = 0
  while (-not $kbBtn -and (Get-Date) -lt $until) {
    $kbBtn = Find-UiaButtonExact $MainWindow $KeyboardTabWords $true
    if (-not $kbBtn) {
      $n++
      if ($n % 5 -eq 0) {
        $null = [PaWin]::FrontWindow($MainWindow)
        [PaWin]::CtrlComma()
      } else {
        [PaWin]::Nudge($MainWindow, $n)
      }
      Start-Sleep -Milliseconds 400
    }
  }
  if (-not $kbBtn) {
    throw "Settings -> Keyboard shortcuts button not found via UIA within $TimeoutS s; seen buttons: [$(Get-UiaButtonNames $MainWindow 25)]"
  }
  Try-ScrollIntoView $kbBtn
  Invoke-UiaButton $kbBtn
  Start-Sleep -Milliseconds 500

  $paBtn = $null
  $n = 0
  while (-not $paBtn -and (Get-Date) -lt $until) {
    $paBtn = Find-PointAskRecorderButton $MainWindow
    if (-not $paBtn) {
      $n++
      if ($n % 3 -eq 0) {
        $null = [PaWin]::FrontWindow($MainWindow)
        [PaWin]::ScrollDown($MainWindow, 5)
      } else {
        [PaWin]::Nudge($MainWindow, $n)
      }
      Start-Sleep -Milliseconds 400
    }
  }
  if (-not $paBtn) {
    throw "Point to Ask shortcut button not found via UIA within $TimeoutS s; seen buttons: [$(Get-UiaButtonNames $MainWindow 25)]"
  }

  for ($attempt = 0; $attempt -lt 3; $attempt++) {
    if ($attempt -gt 0) {
      $null = [PaWin]::FrontWindow($MainWindow)
      [PaWin]::ScrollDown($MainWindow, 6)
      Start-Sleep -Milliseconds 300
      $refreshed = Find-PointAskRecorderButton $MainWindow
      if ($refreshed) { $paBtn = $refreshed }
    }
    Try-ScrollIntoView $paBtn
    $null = [PaWin]::FrontWindow($MainWindow)
    Start-Sleep -Milliseconds 200
    try {
      Invoke-UiaButton $paBtn
    } catch {
      continue
    }
    if (Test-PointAskRecordingActive $MainWindow $(if ($attempt -eq 0) { 2 } else { 3 })) {
      return $true
    }
  }
  $false
}

function Close-SettingsModal([IntPtr]$MainWindow) {
  if ($MainWindow -eq [IntPtr]::Zero) { return $false }
  $closeBtn = Find-UiaButtonExact $MainWindow $SettingsCloseWords $true
  if ($closeBtn) {
    try { Invoke-UiaButton $closeBtn } catch { }
    Start-Sleep -Milliseconds 300
  } else {
    $null = [PaWin]::FrontWindow($MainWindow)
    Start-Sleep -Milliseconds 150
    [PaWin]::Esc()
    Start-Sleep -Milliseconds 300
  }

  $snapshotProvider = {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($MainWindow)
    $elems = @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition))
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($e in $elems) {
      $cur = $e.Current
      $out.Add([pscustomobject]@{
        FrameworkId = "$($cur.FrameworkId)"
        IsButton = ($cur.ControlType -eq [System.Windows.Automation.ControlType]::Button)
        Name = [string]$cur.Name
      })
    }
    @($out)
  }
  $sendEsc = {
    $null = [PaWin]::FrontWindow($MainWindow)
    Start-Sleep -Milliseconds 150
    [PaWin]::Esc()
  }
  Wait-SettingsModalClosed $snapshotProvider $sendEsc $SettingsCloseWords $KeyboardTabWords $PointAskTitles 5000 250
}

function Probe-TrackedWindows([long]$MainHwnd, [long]$TargetHwnd, [bool]$ExpectTarget, [int]$Count, [int]$DelayMs) {
  $probes = [System.Collections.Generic.List[string]]::new()
  $stayed = $ExpectTarget
  for ($i = 0; $i -lt $Count; $i++) {
    $alive = [bool](Get-Process -Id $AppPid -ErrorAction SilentlyContinue)
    $allLine = if ($alive) { [PaWin]::Probe($AppPid) } else { "" }
    $mainVis = $alive -and [PaWin]::IsVisibleOfPid($AppPid, $MainHwnd)
    $mainProbe = if ($mainVis) { [PaWin]::ProbeOne($MainHwnd) } else { "main-missing NO-ANSWER" }
    $targetProbe = ""
    if ($ExpectTarget) {
      $tVis = $alive -and ($TargetHwnd -ne 0) -and [PaWin]::IsVisibleOfPid($AppPid, $TargetHwnd)
      if (-not $tVis) { $stayed = $false }
      $targetProbe = if ($tVis) { [PaWin]::ProbeOne($TargetHwnd) } else { "target-missing NO-ANSWER" }
    }
    $combined = if ($ExpectTarget) { "main=($mainProbe) target=($targetProbe) all=($allLine)" } else { "main=($mainProbe) all=($allLine)" }
    $probes.Add($combined)
    if ($i + 1 -lt $Count) { Start-Sleep -Milliseconds $DelayMs }
  }
  $bad = @($probes | Where-Object { $_ -match "HUNG|NO-ANSWER" -or $_ -eq "" }).Count
  [pscustomobject]@{ probes = @($probes); bad = $bad; target_stayed_open = [bool]($ExpectTarget -and $stayed) }
}

function Start-ExternalForegroundWindow([int]$TimeoutSeconds = 10) {
  $hwndFile = Join-Path ([System.IO.Path]::GetTempPath()) ("pa-ext-win-" + [guid]::NewGuid().ToString("n") + ".txt")
  $hostExe = $null
  $ps5 = Get-Command "powershell.exe" -ErrorAction SilentlyContinue
  if ($ps5 -and $ps5.Source) {
    $hostExe = $ps5.Source
  } else {
    $hostExe = (Get-Process -Id $PID).Path
  }
  $childScript = @'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$f = New-Object System.Windows.Forms.Form
$f.Text = 'PointAsk External Foreground Host'
$f.Width = 360
$f.Height = 200
$f.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$f.Location = New-Object System.Drawing.Point(80, 80)
$f.ShowInTaskbar = $true
$f.add_Shown({
  $this.Activate()
  [System.IO.File]::WriteAllText($env:PA_EXT_HWND_FILE, [string]$this.Handle.ToInt64())
})
[System.Windows.Forms.Application]::Run($f)
'@
  $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($childScript))
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $hostExe
  $psi.Arguments = "-NoProfile -NonInteractive -STA -WindowStyle Hidden -EncodedCommand $encoded"
  $psi.UseShellExecute = $false
  if ([System.IO.Path]::GetFileName($hostExe) -ieq "powershell.exe") {
    $null = $psi.EnvironmentVariables.Remove("PSModulePath")
  }
  $psi.CreateNoWindow = $true
  $psi.EnvironmentVariables["PA_EXT_HWND_FILE"] = $hwndFile

  $proc = $null
  try {
    $proc = [System.Diagnostics.Process]::Start($psi)
    if (-not $proc) { throw "failed to start external foreground window host process" }
    $until = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $until) {
      if ($proc.HasExited) {
        throw "external foreground window host exited early with code $($proc.ExitCode)"
      }
      if (Test-Path -LiteralPath $hwndFile) {
        # The Shown handler may still be writing the handle.
        $raw = Get-Content -Raw -LiteralPath $hwndFile -ErrorAction SilentlyContinue
        $parsed = 0L
        if ($raw -and [long]::TryParse($raw, [ref]$parsed) -and $parsed -ne 0L -and [PaWin]::IsVisibleOfPid($proc.Id, $parsed)) {
          return [pscustomobject]@{
            Process = $proc
            Pid = [int]$proc.Id
            Hwnd = [IntPtr]$parsed
            HwndVal = $parsed
            HwndFile = $hwndFile
          }
        }
      }
      Start-Sleep -Milliseconds 150
    }
    throw "external foreground window did not become visible within $TimeoutSeconds s"
  } catch {
    Stop-ExternalForegroundWindow ([pscustomobject]@{ Process = $proc; HwndFile = $hwndFile })
    throw
  }
}

function Stop-ExternalForegroundWindow($Ext) {
  if (-not $Ext) { return }
  if ($Ext.Process) {
    try {
      if (-not $Ext.Process.HasExited -and $Ext.Process.CloseMainWindow()) {
        $null = $Ext.Process.WaitForExit(2000)
      }
    } catch { }
    try {
      if (-not $Ext.Process.HasExited) {
        $Ext.Process.Kill()
        $null = $Ext.Process.WaitForExit(2000)
      }
    } catch { }
    try { $Ext.Process.Dispose() } catch { }
  }
  if ($Ext.HwndFile) {
    Remove-Item -Force -LiteralPath $Ext.HwndFile -ErrorAction SilentlyContinue
  }
}

function Trigger-And-Dismiss([scriptblock]$TriggerAction, [IntPtr]$MainWindow, [IntPtr]$ForegroundWindow = [IntPtr]::Zero) {
  $marks = Get-HostLogMarks $HostLogs
  $mainHwnd = $MainWindow.ToInt64()
  $frontTarget = if ($ForegroundWindow -ne [IntPtr]::Zero) { $ForegroundWindow } else { $MainWindow }
  $frontTargetVal = $frontTarget.ToInt64()
  for ($fi = 0; $fi -lt 5; $fi++) {
    if ([PaWin]::GetForegroundHwnd() -eq $frontTargetVal) { break }
    if ($ForegroundWindow -ne [IntPtr]::Zero) {
      [PaWin]::ActivateWindowNoAlt($frontTarget)
    } else {
      $null = [PaWin]::FrontWindow($frontTarget)
    }
    Start-Sleep -Milliseconds 150
  }
  Start-Sleep -Milliseconds 200
  $beforeWins = @([PaWin]::VisibleWindows($AppPid))
  $beforeHwnds = [System.Collections.Generic.HashSet[long]]::new()
  foreach ($w in $beforeWins) { $null = $beforeHwnds.Add([long]$w.Hwnd) }
  $before = $beforeWins.Count

  $preTriggerFgHwnd = [PaWin]::GetForegroundHwnd()
  & $TriggerAction

  $targetHwnd = 0L
  $targetTitle = ""
  $targetWidth = 0
  $targetHeight = 0
  $targetMonWidth = 0
  $targetMonHeight = 0
  $openWins = $beforeWins
  $until = (Get-Date).AddSeconds(5)
  while ((Get-Date) -lt $until) {
    $openWins = @([PaWin]::VisibleWindows($AppPid))
    $cand = @($openWins | Where-Object {
        $_.Hwnd -ne $mainHwnd -and
        (-not $beforeHwnds.Contains([long]$_.Hwnd)) -and
        ($_.Title -cin @("Point to Ask", "点选问答")) -and
        $_.MonWidth -gt 0 -and $_.MonHeight -gt 0 -and
        $_.Width -ge [int]($_.MonWidth * 0.85) -and
        $_.Height -ge [int]($_.MonHeight * 0.85)
      } | Sort-Object { [long]$_.Width * [long]$_.Height } -Descending | Select-Object -First 1)
    if ($cand.Count -gt 0) {
      $targetHwnd = [long]$cand[0].Hwnd
      $targetTitle = [string]$cand[0].Title
      $targetWidth = [int]$cand[0].Width
      $targetHeight = [int]$cand[0].Height
      $targetMonWidth = [int]$cand[0].MonWidth
      $targetMonHeight = [int]$cand[0].MonHeight
      break
    }
    Start-Sleep -Milliseconds 200
  }
  $open = $openWins.Count
  $targetOpened = ($targetHwnd -ne 0L)
  $fgHwndOpen = [PaWin]::GetForegroundHwnd()
  $guiFocusHwndOpen = [PaWin]::GetFocusedHwnd($AppPid)
  $targetFocused = [bool]($targetOpened -and [PaWin]::IsTargetFocused($AppPid, $targetHwnd))
  $titlesOpen = @($openWins | ForEach-Object { [string]$_.Title })
  $openHealth = Probe-TrackedWindows $mainHwnd $targetHwnd $targetOpened 3 300

  [PaWin]::Esc()
  $after = $open
  $targetClosed = $false
  $escUntil = (Get-Date).AddSeconds(5)
  while ((Get-Date) -lt $escUntil) {
    $afterWins = @([PaWin]::VisibleWindows($AppPid))
    $after = $afterWins.Count
    $targetStill = $targetOpened -and [PaWin]::IsVisibleOfPid($AppPid, $targetHwnd)
    if ((-not $targetStill) -and $after -le $before) {
      $targetClosed = $targetOpened
      break
    }
    Start-Sleep -Milliseconds 200
  }
  $mainSurvived = [PaWin]::IsVisibleOfPid($AppPid, $mainHwnd)
  $afterHealth = Probe-TrackedWindows $mainHwnd 0L $false 3 300
  $deltaLines = @(Read-HostLogDelta $HostLogs $marks)
  $newLogs = @(Filter-SafeDiagLines $deltaLines)

  [ordered]@{
    windows_before = $before
    windows_open = $open
    pre_trigger_foreground_hwnd = $(if ($preTriggerFgHwnd -ne 0L) { "0x$($preTriggerFgHwnd.ToString('x'))" } else { "" })
    target_hwnd = $(if ($targetOpened) { "0x$($targetHwnd.ToString('x'))" } else { "" })
    target_title = $targetTitle
    target_width = $targetWidth
    target_height = $targetHeight
    target_mon_width = $targetMonWidth
    target_mon_height = $targetMonHeight
    target_opened = $targetOpened
    target_stayed_open = $openHealth.target_stayed_open
    target_closed = $targetClosed
    foreground_hwnd_open = $(if ($fgHwndOpen -ne 0L) { "0x$($fgHwndOpen.ToString('x'))" } else { "" })
    gui_focus_hwnd_open = $(if ($guiFocusHwndOpen -ne 0L) { "0x$($guiFocusHwndOpen.ToString('x'))" } else { "" })
    target_focused = $targetFocused
    main_survived = $mainSurvived
    overlay_titles_open = $titlesOpen
    open_probes = $openHealth.probes.Count
    open_bad = $openHealth.bad
    open_probe_lines = $openHealth.probes
    windows_after_esc = $after
    after_bad = $afterHealth.bad
    after_probe_lines = $afterHealth.probes
    front_no_activate_false = (@($deltaLines | Where-Object { $_ -match "point_ask:.*front_no_activate=false" }).Count -gt 0)
    overlay_open_failed = (@($deltaLines | Where-Object { $_ -match "point_ask:.*overlay open failed" }).Count -gt 0)
    log_lines = @($newLogs | Select-Object -First 20)
  }
}

$StartMarks = Get-HostLogMarks $HostLogs
$R = [ordered]@{ app_pid = $AppPid }
try {
  if (-not (Get-Process -Id $AppPid -ErrorAction SilentlyContinue)) { throw "process $AppPid is not running" }
  $mainWin = Ensure-MainWindowReady $UiTimeoutSeconds
  if ($mainWin -eq [IntPtr]::Zero) { throw "main Comma window not found for pid $AppPid" }

  # Scenario 1: Default Ctrl+Alt+Space trigger, tracked overlay HWND, WM_NULL responsiveness, no silent cancel, Esc clean close.
  $s1 = Trigger-And-Dismiss { [PaWin]::CtrlAltSpace() } $mainWin
  $s1["ok"] = $s1.target_opened -and $s1.target_stayed_open -and $s1.target_closed -and $s1.main_survived -and ($s1.windows_open -gt $s1.windows_before) -and ($s1.open_bad -eq 0) -and (-not $s1.front_no_activate_false) -and (-not $s1.overlay_open_failed) -and ($s1.windows_after_esc -le $s1.windows_before) -and ($s1.after_bad -eq 0)
  $R["default_trigger_and_focus"] = $s1

  Start-Sleep -Milliseconds 600

  # Scenario 4: External process window in foreground -> Ctrl+Alt+Space still opens Point to Ask overlay and Esc closes cleanly.
  $ext = $null
  try {
    $ext = Start-ExternalForegroundWindow 10
    $s4 = Trigger-And-Dismiss { [PaWin]::CtrlAltSpace() } $mainWin $ext.Hwnd
    $extHwndHex = "0x$($ext.HwndVal.ToString('x'))"
    $extFgVerified = ($s4.pre_trigger_foreground_hwnd -ceq $extHwndHex)
    $extAlive = [bool]((-not $ext.Process.HasExited) -and [PaWin]::IsVisibleOfPid($ext.Pid, $ext.HwndVal))
    $s4["external_pid"] = $ext.Pid
    $s4["external_hwnd"] = $extHwndHex
    $s4["external_foreground_verified"] = $extFgVerified
    $s4["external_alive"] = $extAlive
    $s4["ok"] = (($ext.Pid -gt 0) -and ($ext.Pid -ne $AppPid) -and $extFgVerified -and $extAlive -and $s4.target_opened -and $s4.target_stayed_open -and $s4.target_closed -and $s4.main_survived -and ($s4.windows_open -gt $s4.windows_before) -and ($s4.open_bad -eq 0) -and (-not $s4.front_no_activate_false) -and (-not $s4.overlay_open_failed) -and ($s4.windows_after_esc -le $s4.windows_before) -and ($s4.after_bad -eq 0))
    $R["external_foreground_trigger"] = $s4
  } catch {
    $R["external_foreground_trigger"] = [ordered]@{ ok = $false; error = $_.Exception.Message }
  } finally {
    Stop-ExternalForegroundWindow $ext
  }

  Start-Sleep -Milliseconds 600

  # Scenario 2: Occupied hotkey (Ctrl+Shift+J held by probe via Win32 RegisterHotKey) -> failure log + rollback to Ctrl+Alt+Space.
  $occupiedId = 0x5041
  # MOD_CONTROL (0x2) | MOD_SHIFT (0x4) | MOD_NOREPEAT (0x4000), VK_J (0x4A)
  $held = [PaWin]::HoldHotkey($occupiedId, 0x4006, 0x4A)
  $heldErr = [PaWin]::LastHotkeyError
  $releaseOk = $true
  try {
    $rec2 = Open-PointAskRecorder $mainWin $UiTimeoutSeconds
    # Mark log offsets right before sending Ctrl+Shift+J so only lines emitted by this rebind attempt are matched.
    $marks2 = Get-HostLogMarks $HostLogs
    if ($rec2) {
      [PaWin]::CtrlShiftJFocused($mainWin)
    }
    $failLines = @()
    $failUntil = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $failUntil) {
      $failLines = @(Read-HostLogDelta $HostLogs $marks2 | Where-Object {
          $_ -cmatch "point_ask: the global shortcut Ctrl\+Shift\+J is not this system's to give$" -and
          $_ -notmatch "@|Bearer\s|tok-|ctok-|LEAKCANARY"
        })
      if ($failLines.Count -gt 0) { break }
      Start-Sleep -Milliseconds 250
    }
    # Status and held shortcut live in the shell's memory. Only the old chord's behavior proves rollback.
    $prefsStatus2 = ""
    $prefsHeld2 = ""
    try {
      $prefs2 = Read-PointAskPrefs
      if ($prefs2) {
        $prefsStatus2 = [string]$prefs2.pointToAskShortcutStatus
        $prefsHeld2 = [string]$prefs2.pointToAskShortcutHeld
      }
    } catch { }
    $closed2 = Close-SettingsModal $mainWin
    Start-Sleep -Milliseconds 500
    $rb = Trigger-And-Dismiss { [PaWin]::CtrlAltSpace() } $mainWin
    $R["occupied_hotkey_rollback"] = [ordered]@{
      occupied_chord = "Ctrl+Shift+J"
      occupied_registered = [bool]$held
      occupied_last_error = $heldErr
      recorder_entered = [bool]$rec2
      failure_log_found = ($failLines.Count -gt 0)
      failure_log_lines = @($failLines | Select-Object -First 10)
      settings_closed = [bool]$closed2
      prefs_status = $prefsStatus2
      prefs_held = $prefsHeld2
      rollback_target_hwnd = $rb.target_hwnd
      rollback_target_title = $rb.target_title
      rollback_target_width = $rb.target_width
      rollback_target_height = $rb.target_height
      rollback_target_mon_width = $rb.target_mon_width
      rollback_target_mon_height = $rb.target_mon_height
      rollback_target_opened = $rb.target_opened
      rollback_target_stayed_open = $rb.target_stayed_open
      rollback_target_closed = $rb.target_closed
      rollback_foreground_hwnd_open = $rb.foreground_hwnd_open
      rollback_gui_focus_hwnd_open = $rb.gui_focus_hwnd_open
      rollback_target_focused = $rb.target_focused
      rollback_main_survived = $rb.main_survived
      rollback_windows_before = $rb.windows_before
      rollback_windows_open = $rb.windows_open
      rollback_open_bad = $rb.open_bad
      rollback_windows_after_esc = $rb.windows_after_esc
      rollback_after_bad = $rb.after_bad
      rollback_front_no_activate_false = $rb.front_no_activate_false
      rollback_overlay_open_failed = $rb.overlay_open_failed
      log_lines = $rb.log_lines
      ok = ([bool]$held -and [bool]$rec2 -and ($failLines.Count -gt 0) -and [bool]$closed2 -and $rb.target_opened -and $rb.target_stayed_open -and $rb.target_closed -and $rb.main_survived -and ($rb.windows_open -gt $rb.windows_before) -and ($rb.open_bad -eq 0) -and (-not $rb.front_no_activate_false) -and (-not $rb.overlay_open_failed) -and ($rb.windows_after_esc -le $rb.windows_before) -and ($rb.after_bad -eq 0))
    }
  } finally {
    if ($held) {
      $releaseOk = [PaWin]::ReleaseHotkey($occupiedId)
      if (-not $releaseOk) {
        throw "UnregisterHotKey(0x5041) failed with Win32 error $([PaWin]::LastHotkeyError)"
      }
    }
  }

  Start-Sleep -Milliseconds 600

  # Scenario 3: Single Alt+Q recording (#9543 + #9538), same-iteration UI + SQLite verification, post-close re-read, and real Alt+Q trigger + Esc exit.
  $rec3 = Open-PointAskRecorder $mainWin $UiTimeoutSeconds
  if ($rec3) {
    [PaWin]::AltQ()
  }
  $recLabel = ""
  $recLabelOk = $false
  $prefsChecked = [bool]($PionData -and (Test-Path -LiteralPath $PionData))
  $persistedPref = ""
  $persistedPrefOk = $false
  $rec3Until = (Get-Date).AddSeconds(8)
  while ((Get-Date) -lt $rec3Until) {
    $iterLabel = ""
    $iterLabelOk = $false
    $btn3 = Find-PointAskRecorderButton $mainWin
    if ($btn3) {
      $iterLabel = [string]$btn3.Current.Name
      if ($iterLabel -cmatch ':\s*Alt\s*\+\s*Q$') { $iterLabelOk = $true }
    }
    $iterPref = ""
    $iterPrefOk = $false
    if ($prefsChecked) {
      $p3 = Read-PointAskPrefs
      if ($p3) {
        $iterPref = [string]$p3.pointToAskShortcut
        if ($iterPref -ceq "Alt+Q") { $iterPrefOk = $true }
      }
    }
    $recLabel = $iterLabel
    $recLabelOk = $iterLabelOk
    $persistedPref = $iterPref
    $persistedPrefOk = $iterPrefOk
    if ($iterLabelOk -and $prefsChecked -and $iterPrefOk) { break }
    Start-Sleep -Milliseconds 250
  }
  $closed3 = Close-SettingsModal $mainWin
  Start-Sleep -Milliseconds 500
  $persistedAfterClose = ""
  $persistedAfterCloseOk = $false
  if ($prefsChecked) {
    $p3After = Read-PointAskPrefs
    if ($p3After) {
      $persistedAfterClose = [string]$p3After.pointToAskShortcut
      $persistedAfterCloseOk = ($persistedAfterClose -ceq "Alt+Q")
    }
  }
  $tr3 = Trigger-And-Dismiss { [PaWin]::AltQ() } $mainWin
  Start-Sleep -Milliseconds 400
  $tr3Rev = Trigger-And-Dismiss { [PaWin]::AltQReverseRelease() } $mainWin
  $revOk = [bool]($tr3Rev.target_opened -and $tr3Rev.target_stayed_open -and $tr3Rev.target_closed -and $tr3Rev.main_survived -and ($tr3Rev.windows_open -gt $tr3Rev.windows_before) -and ($tr3Rev.open_bad -eq 0) -and (-not $tr3Rev.front_no_activate_false) -and (-not $tr3Rev.overlay_open_failed) -and ($tr3Rev.windows_after_esc -le $tr3Rev.windows_before) -and ($tr3Rev.after_bad -eq 0))
  $R["single_alt_record_and_trigger"] = [ordered]@{
    target_chord = "Alt+Q"
    recorder_entered = [bool]$rec3
    recorded_label = $recLabel
    recorded_label_ok = $recLabelOk
    settings_closed = [bool]$closed3
    prefs_checked = $prefsChecked
    persisted_pref = $persistedPref
    persisted_pref_ok = $persistedPrefOk
    persisted_after_close = $persistedAfterClose
    persisted_after_close_ok = $persistedAfterCloseOk
    trigger_target_hwnd = $tr3.target_hwnd
    trigger_target_title = $tr3.target_title
    trigger_target_width = $tr3.target_width
    trigger_target_height = $tr3.target_height
    trigger_target_mon_width = $tr3.target_mon_width
    trigger_target_mon_height = $tr3.target_mon_height
    trigger_target_opened = $tr3.target_opened
    trigger_target_stayed_open = $tr3.target_stayed_open
    trigger_target_closed = $tr3.target_closed
    trigger_foreground_hwnd_open = $tr3.foreground_hwnd_open
    trigger_gui_focus_hwnd_open = $tr3.gui_focus_hwnd_open
    trigger_target_focused = $tr3.target_focused
    trigger_main_survived = $tr3.main_survived
    trigger_windows_before = $tr3.windows_before
    trigger_windows_open = $tr3.windows_open
    trigger_open_bad = $tr3.open_bad
    trigger_windows_after_esc = $tr3.windows_after_esc
    trigger_after_bad = $tr3.after_bad
    trigger_front_no_activate_false = $tr3.front_no_activate_false
    trigger_overlay_open_failed = $tr3.overlay_open_failed
    reverse_release_target_hwnd = $tr3Rev.target_hwnd
    reverse_release_target_opened = $tr3Rev.target_opened
    reverse_release_target_stayed_open = $tr3Rev.target_stayed_open
    reverse_release_target_closed = $tr3Rev.target_closed
    reverse_release_foreground_hwnd_open = $tr3Rev.foreground_hwnd_open
    reverse_release_gui_focus_hwnd_open = $tr3Rev.gui_focus_hwnd_open
    reverse_release_target_focused = $tr3Rev.target_focused
    reverse_release_main_survived = $tr3Rev.main_survived
    reverse_release_windows_before = $tr3Rev.windows_before
    reverse_release_windows_open = $tr3Rev.windows_open
    reverse_release_open_bad = $tr3Rev.open_bad
    reverse_release_windows_after_esc = $tr3Rev.windows_after_esc
    reverse_release_after_bad = $tr3Rev.after_bad
    reverse_release_front_no_activate_false = $tr3Rev.front_no_activate_false
    reverse_release_overlay_open_failed = $tr3Rev.overlay_open_failed
    reverse_release_ok = $revOk
    log_lines = @($tr3.log_lines + $tr3Rev.log_lines | Select-Object -First 20)
    ok = ([bool]$rec3 -and $recLabelOk -and [bool]$closed3 -and $prefsChecked -and $persistedPrefOk -and $persistedAfterCloseOk -and $tr3.target_opened -and $tr3.target_stayed_open -and $tr3.target_closed -and $tr3.main_survived -and ($tr3.windows_open -gt $tr3.windows_before) -and ($tr3.open_bad -eq 0) -and (-not $tr3.front_no_activate_false) -and (-not $tr3.overlay_open_failed) -and ($tr3.windows_after_esc -le $tr3.windows_before) -and ($tr3.after_bad -eq 0) -and $revOk)
  }
} catch {
  $R["error"] = $_.Exception.Message
}
$R["app_alive"] = [bool](Get-Process -Id $AppPid -ErrorAction SilentlyContinue)
if (-not $R.app_alive -and $R.Contains("occupied_hotkey_rollback")) {
  $R.occupied_hotkey_rollback.ok = $false
}
$R["log_lines"] = @(Filter-SafeDiagLines (Read-HostLogDelta $HostLogs $StartMarks) | Select-Object -Last 40)
$R | ConvertTo-Json -Depth 6 -Compress
