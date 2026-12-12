# Quick Chat on a machine without a graphics card (twohop.ps1 -QuickChat, scenario twohopqc): the final version, running,
# has its Quick Chat opened with a double Ctrl, as a person does, and each second every visible top-level window of the
# process is asked whether it takes messages (IsHungAppWindow, and a WM_NULL answered within 1 s).
#   e1: opened and left open 300 s, then Esc, then until every window takes messages 5 s in a row (60 s at most)
#   e2: opened again, Esc after 10 s, the same until steady
# Prints one JSON object: each phase's probes, the windows before and after the double Ctrl, and the host log's
# Quick Chat and thermal lines.
#   pwsh windows-drill/quickchat-probe.ps1 -AppPid <pid> -HostLogs <dir>
param([Parameter(Mandatory = $true)][int]$AppPid, [string]$HostLogs = "", [int]$OpenSeconds = 300)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class QcWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr h);
  [DllImport("user32.dll")] static extern int GetWindowThreadProcessId(IntPtr h, out int pid);
  [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, int msg, IntPtr w, IntPtr l, int flags, int ms, out IntPtr r);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] static extern void keybd_event(byte k, byte s, int f, IntPtr e);
  public struct RECT { public int L, T, R, B; }
  static System.Collections.Generic.List<IntPtr> Of(int pid) {
    var o = new System.Collections.Generic.List<IntPtr>();
    EnumWindows((h, l) => { int p; GetWindowThreadProcessId(h, out p); if (p == pid && IsWindowVisible(h)) o.Add(h); return true; }, IntPtr.Zero);
    return o;
  }
  // each visible top-level window: hung (no message taken for 5 s, the system's word) and its WM_NULL answer
  public static string Probe(int pid) {
    var o = new System.Collections.Generic.List<string>();
    foreach (var h in Of(pid)) { IntPtr r; var sw = System.Diagnostics.Stopwatch.StartNew(); bool ans = SendMessageTimeout(h, 0, IntPtr.Zero, IntPtr.Zero, 2, 1000, out r) != IntPtr.Zero; o.Add(h.ToInt64().ToString("x") + (IsHungAppWindow(h) ? " HUNG" : " ok") + (ans ? " answers " + sw.ElapsedMilliseconds + "ms" : " NO-ANSWER")); }
    return string.Join("; ", o);
  }
  public static int Count(int pid) { return Of(pid).Count; }
  // the largest visible window (the main one) to the front
  public static bool Front(int pid) {
    IntPtr best = IntPtr.Zero; long area = 0;
    foreach (var h in Of(pid)) { RECT r; GetWindowRect(h, out r); long a = (long)(r.R - r.L) * (r.B - r.T); if (a > area) { area = a; best = h; } }
    if (best == IntPtr.Zero) return false;
    ShowWindow(best, 9); return SetForegroundWindow(best);
  }
  public static void CtrlCtrl() { for (int i = 0; i < 2; i++) { keybd_event(0x11, 0, 0, IntPtr.Zero); System.Threading.Thread.Sleep(40); keybd_event(0x11, 0, 2, IntPtr.Zero); System.Threading.Thread.Sleep(120); } }
  public static void Esc() { keybd_event(0x1B, 0, 0, IntPtr.Zero); System.Threading.Thread.Sleep(40); keybd_event(0x1B, 0, 2, IntPtr.Zero); }
}
"@

$R = [ordered]@{ app_pid = $AppPid }
$T0 = Get-Date
function Bad([string]$w) { $w -match "HUNG|NO-ANSWER" -or $w -eq "" }
# (each second for $Secs, or until $Steady probes in a row with every window answering; the probes kept with their time)
function Probe-Until([System.Collections.Generic.List[string]]$Into, [double]$Secs, [int]$Steady) {
  $T1 = Get-Date; $ok = 0
  while (((Get-Date) - $T1).TotalSeconds -lt $Secs) {
    $w = [QcWin]::Probe($AppPid); $Into.Add("+$([int]((Get-Date) - $T0).TotalSeconds) s $w")
    if (Bad $w) { $ok = 0 } else { $ok++ }
    if ($Steady -gt 0 -and $ok -ge $Steady) { return [int]((Get-Date) - $T1).TotalSeconds }
    Start-Sleep -Milliseconds 1000
  }
  -1
}
function Phase([string]$Name, [double]$OpenFor) {
  $P = [ordered]@{}
  $P["front"] = [QcWin]::Front($AppPid); Start-Sleep -Milliseconds 600
  $P["windows_before"] = [QcWin]::Count($AppPid)
  [QcWin]::CtrlCtrl(); Start-Sleep -Seconds 2
  $P["windows_open"] = [QcWin]::Count($AppPid)
  $open = [System.Collections.Generic.List[string]]::new(); [void](Probe-Until $open $OpenFor 0)
  $P["open_probes"] = $open.Count
  $P["open_bad"] = @($open | Where-Object { $_ -match "HUNG|NO-ANSWER" }).Count
  [QcWin]::Esc()
  $after = [System.Collections.Generic.List[string]]::new(); $st = Probe-Until $after 60 5
  $P["steady_after_esc_s"] = $(if ($st -ge 0) { $st } else { "not within 60 s" })
  $P["windows_after_esc"] = [QcWin]::Count($AppPid)
  $P["after_bad"] = @($after | Where-Object { $_ -match "HUNG|NO-ANSWER" }).Count
  # (the first probes and every one that was not answered: enough to read without 300 lines)
  $P["probes"] = @(@($open | Select-Object -First 3) + @($open | Where-Object { $_ -match "HUNG|NO-ANSWER" } | Select-Object -First 20) + @($after | Select-Object -First 8))
  $R[$Name] = $P
}
try {
  if (-not (Get-Process -Id $AppPid -ErrorAction SilentlyContinue)) { throw "process $AppPid is not running" }
  Phase "e1" $OpenSeconds
  Start-Sleep -Seconds 3
  Phase "e2" 10
} catch { $R["error"] = $_.Exception.Message }
$R["app_alive"] = [bool](Get-Process -Id $AppPid -ErrorAction SilentlyContinue)
if ($HostLogs -and (Test-Path -LiteralPath $HostLogs)) {
  $R["log_lines"] = @(Get-ChildItem -LiteralPath $HostLogs -Recurse -File -Filter "*.log" -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
      try { $in = [System.IO.File]::Open($_.FullName, "Open", "Read", [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete); try { (New-Object System.IO.StreamReader($in)).ReadToEnd() -split "`n" } finally { $in.Dispose() } } catch { }
    } | Where-Object { $_ -match "quick chat: |thermal_throttled=|not answering|answers again" } | Select-Object -First 40)
}
$R | ConvertTo-Json -Depth 6 -Compress
