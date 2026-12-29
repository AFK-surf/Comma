# A packaged Comma, a disposable desktop and a loopback API. candidate_drill.py owns the
# outer deadline and publication. Keep the HWND, inputs, visible UIA nodes and captured pixels together.
param([string]$Exe, [string]$DataDir, [string]$ApiBase, [string]$Evidence)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "restart-now.ps1")
. (Join-Path $PSScriptRoot "winvm-cases.ps1")

function Initialize-WinVmNative {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
public static class VmInput {
  [StructLayout(LayoutKind.Sequential)] struct Rect { public int L,T,R,B; }
  [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out Rect r);
  [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h, int command);
  [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern short VkKeyScanW(char c);
  [DllImport("user32.dll")] static extern void keybd_event(byte k, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] static extern void mouse_event(uint flags, int x, int y, int delta, UIntPtr extra);
  [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(long xy);
  [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
  public static int[] Bounds(IntPtr h) {
    Rect r;
    if (!GetWindowRect(h, out r)) throw new InvalidOperationException("GetWindowRect failed");
    return new int[] { r.L, r.T, r.R, r.B };
  }
  static void Own(IntPtr h) {
    if (h == IntPtr.Zero || GetForegroundWindow() != h) throw new InvalidOperationException("lost foreground");
  }
  public static void Point(IntPtr h, int x, int y, string action) {
    Own(h);
    if (!SetCursorPos(x,y)) throw new InvalidOperationException("cursor unavailable");
    Thread.Sleep(85);
    Own(h);
    if (GetAncestor(WindowFromPoint(((long)y << 32) | (uint)x), 2) != h)
      throw new InvalidOperationException("target outside Comma");
    if (action == "move") return;
    if (action == "down" || action == "up") {
      mouse_event(0x800, 0, 0, action == "down" ? -360 : 360, UIntPtr.Zero);
      return;
    }
    bool right = action == "right";
    for (int i=0; i < (action == "double" ? 2 : 1); i++) {
      Own(h);
      mouse_event(right ? 8u : 2u, 0, 0, 0, UIntPtr.Zero);
      Thread.Sleep(36);
      mouse_event(right ? 16u : 4u, 0, 0, 0, UIntPtr.Zero);
      Thread.Sleep(40);
    }
  }
  public static void Keys(IntPtr h, byte[] keys) {
    Own(h);
    foreach (byte key in keys) keybd_event(key, 0, 0, UIntPtr.Zero);
    Thread.Sleep(38);
    for (int i=keys.Length-1; i>=0; i--) keybd_event(keys[i], 0, 2, UIntPtr.Zero);
  }
  public static void Type(IntPtr h, string text) {
    foreach (char c in text) {
      short vk=VkKeyScanW(c);
      if (vk<0 || (vk>>8)>1) throw new ArgumentException("cannot type with this keyboard layout");
      Keys(h, (vk>>8)==1 ? new byte[]{16,(byte)vk} : new byte[]{(byte)vk});
    }
  }
}
// An immutable copy of CopyFromScreen's BGRA pixels in desktop coordinates.
public class VmPixels {
  readonly byte[] data;
  readonly int x0, y0, stride, width, height;
  public VmPixels(IntPtr ptr, int pitch, int x, int y, int w, int h) {
    if (pitch < w*4) throw new ArgumentException("invalid bitmap stride");
    data = new byte[pitch*h];
    Marshal.Copy(ptr, data, 0, data.Length);
    x0=x; y0=y; width=w; height=h; stride=pitch;
  }
  // Count a colour's pixels, and give their bounding box. Negative red selects all pixels
  // with a visible colour cast. Used for locating images and comparing local highlights.
  public int[] Region(int x, int y, int w, int h, int red, int green, int blue, int tolerance) {
    int l=x+w, t=y+h, r=x-1, b=y-1, count=0;
    for (int j=Math.Max(y,y0);j<Math.Min(y+h,y0+height);j++) {
      for (int i=Math.Max(x,x0);i<Math.Min(x+w,x0+width);i++) {
        int at=(j-y0)*stride+(i-x0)*4;
        int a=data[at+2], c=data[at+1], d=data[at];
        if (red < 0 ? Math.Max(a,Math.Max(c,d))-Math.Min(a,Math.Min(c,d)) <= tolerance :
            Math.Abs(a-red)>tolerance || Math.Abs(c-green)>tolerance || Math.Abs(d-blue)>tolerance) continue;
        count++; l=Math.Min(l,i); t=Math.Min(t,j); r=Math.Max(r,i); b=Math.Max(b,j);
      }
    }
    return new int[] {count,l,t,Math.Max(0,r-l+1),Math.Max(0,b-t+1)};
  }
  // Quantized RGB colours. In chromatic mode count distinct hue sectors, ignoring
  // antialiased shades of one ink and the grey editor background.
  public int Palette(int x, int y, int w, int h, bool chromatic) {
    bool[] used = new bool[4096]; int count=0;
    for (int j=Math.Max(y,y0);j<Math.Min(y+h,y0+height);j++) {
      for (int i=Math.Max(x,x0);i<Math.Min(x+w,x0+width);i++) {
        int at=(j-y0)*stride+(i-x0)*4;
        int r=data[at+2], g=data[at+1], b=data[at];
        int k=(r>>4)*256 + (g>>4)*16 + (b>>4);
        if (chromatic) {
          int max=Math.Max(r,Math.Max(g,b)), d=max-Math.Min(r,Math.Min(g,b));
          if (d < 36) continue;
          double hue=max==r ? (g-b)/(double)d : max==g ? 2+(b-r)/(double)d : 4+(r-g)/(double)d;
          k=((int)Math.Round(2*hue)+12)%12;
        }
        if (!used[k]) { used[k]=true; count++; }
      }
    }
    return count;
  }
}
'@
}

function Check-Time {
  if ($Clock.ElapsedMilliseconds -ge $script:Until) { throw "row or driver deadline reached" }
  if ($App.HasExited) { throw "Comma exited with $($App.ExitCode)" }
}

function Window-Info {
  $r = [VmInput]::Bounds($Hwnd)
  $dpi = [VmInput]::GetDpiForWindow($Hwnd)
  if (-not $dpi) { throw "no window DPI" }
  [ordered]@{ hwnd = "0x$($Hwnd.ToInt64().ToString('X'))"; pid = $App.Id; x = $r[0]; y = $r[1]
    width = $r[2] - $r[0]; height = $r[3] - $r[1]; dpi = [int]$dpi
    foreground = [VmInput]::GetForegroundWindow() -eq $Hwnd }
}

function Focus-Window {
  Check-Time
  if ([VmInput]::GetForegroundWindow() -ne $Hwnd) {
    $null = [RestartWin]::Front($Hwnd)
    Start-Sleep -Milliseconds 300
  }
  if ([VmInput]::GetForegroundWindow() -ne $Hwnd -or -not [RestartWin]::Answers($Hwnd)) {
    throw "Comma window is not responsive in the foreground"
  }
}

function Read-Tree {
  Check-Time
  $root = [System.Windows.Automation.AutomationElement]::FromHandle($Hwnd)
  $request = [System.Windows.Automation.CacheRequest]::new()
  $request.TreeFilter = [System.Windows.Automation.Condition]::TrueCondition
  $request.TreeScope = [System.Windows.Automation.TreeScope]::Element
  $ae = [System.Windows.Automation.AutomationElement]
  foreach ($p in @($ae::NameProperty, $ae::ControlTypeProperty, $ae::BoundingRectangleProperty,
      $ae::HasKeyboardFocusProperty, $ae::IsOffscreenProperty, $ae::FrameworkIdProperty)) { $request.Add($p) }
  $request.Push()
  try {
    $all = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
  } finally { $request.Pop() }
  $script:Nodes = @(foreach ($el in $all) {
    $c = $el.Cached
    $b = $c.BoundingRectangle
    if ($b.IsEmpty -or $b.Width -le 0 -or $b.Height -le 0) { continue }
    [pscustomobject]@{ name = "$($c.Name)"; role = $c.ControlType.ProgrammaticName.Replace("ControlType.", "")
      x = [int]$b.X; y = [int]$b.Y; w = [int]$b.Width; h = [int]$b.Height
      focus = $c.HasKeyboardFocus; visible = -not $c.IsOffscreen; framework = $c.FrameworkId; element = $el }
  })
}

function Describe-Node($Node) {
  if ($null -ne $Node) { $Node | Select-Object name,role,x,y,w,h,focus,visible,framework }
}

function Match-Node([string]$Name, [string]$Role = ".", [switch]$Focused, [switch]$IncludeHidden) {
  foreach ($node in $script:Nodes) {
    if (($IncludeHidden -or $node.visible) -and (!$Focused -or $node.focus) -and
        $node.role -match $Role -and $node.name -match $Name) { return $node }
  }
}

function Wait-Node([string]$Name, [string]$Role = ".", [int]$Ms = 4500, [switch]$Optional, [switch]$Focused) {
  $end = $Clock.ElapsedMilliseconds + $Ms
  do {
    try { Read-Tree }
    catch [System.Windows.Automation.ElementNotAvailableException], [System.Runtime.InteropServices.COMException] {
      # The provider can replace the subtree between obtaining the root and reading its children.
      Start-Sleep -Milliseconds 170
      continue
    }
    $node = Match-Node $Name $Role -Focused:$Focused
    if ($node) { return $node }
    if (-not $script:Nodes.Count) { [RestartWin]::Nudge($Hwnd, 0) }
    Start-Sleep -Milliseconds 170
  } while ($Clock.ElapsedMilliseconds -lt $end)
  if (!$Optional) { throw "UIA timeout after $Ms ms looking for $Role / $Name (focused=$Focused)" }
}

function Record-Input([string]$Kind, $Detail) {
  $Row.actions.Add([ordered]@{ ms = $Clock.ElapsedMilliseconds; kind = $Kind; detail = $Detail })
}

function Point-At([int]$X, [int]$Y, [ValidateSet("left","right","move","double","up","down")][string]$Kind = "left", [string]$Target = "", [int]$Pause = 270) {
  Check-Time
  [VmInput]::Point($Hwnd, $X, $Y, $Kind)
  Record-Input $Kind @{ x = $X; y = $Y; target = $Target }
  if ($Pause) { Start-Sleep -Milliseconds $Pause }
}

function Press-Node($Node, [string]$Kind = "left", [int]$Pause = 320) {
  if (-not $Node) { throw "missing pointer target" }
  Point-At ($Node.x + $Node.w/2) ($Node.y + $Node.h/2) $Kind "$($Node.role) $($Node.name)" $Pause
}

function Send-Key([string]$Chord, [int]$Pause = 290) {
  Check-Time
  $vk = @{ Ctrl=17; Shift=16; F10=121; Esc=27; Tab=9; Enter=13; Comma=188; Backspace=8; Right=39; End=35 }
  $keys = foreach ($part in $Chord.Split("+")) {
    if ($vk.ContainsKey($part)) { $vk[$part] }
    elseif ($part -cmatch "^[A-Z0-9]$") { [int][char]$part }
    else { throw "unknown key $part" }
  }
  [VmInput]::Keys($Hwnd, [byte[]]@($keys))
  Record-Input "key" $Chord
  if ($Pause) { Start-Sleep -Milliseconds $Pause }
}

function Type-Text([string]$Text) {
  Check-Time
  if ([VmInput]::GetForegroundWindow() -ne $Hwnd) { throw "cannot type outside Comma" }
  [VmInput]::Type($Hwnd, $Text)
  Record-Input "text" $Text
  Start-Sleep -Milliseconds 280
}

function Assert-Row([string]$What, [bool]$Ok, $Detail, [switch]$Required) {
  $Row.assertions.Add([ordered]@{ ms=$Clock.ElapsedMilliseconds; check=$What; ok=$Ok; actual=$Detail })
  if ($Required -and -not $Ok) { throw $What }
}

function Read-Count([string]$Key) {
  Check-Time
  $trace = Invoke-RestMethod -Uri "$ApiBase/__winvm" -NoProxy -TimeoutSec 2
  if ($trace.PSObject.Properties[$Key]) { return [int]$trace.$Key }
  return 0
}

function Save-Json([string]$File, $Object) {
  $text = ConvertTo-Json -InputObject $Object -Depth 12 -Compress
  [IO.File]::WriteAllText((Join-Path $Evidence $File), $text)
}

function Read-Pixels([string]$SavePng = "") {
  Check-Time
  $win = Window-Info
  if (!$win.foreground) { throw "refusing to capture a background window" }
  $area = [System.Windows.Forms.Screen]::FromHandle($Hwnd).WorkingArea
  $clip = [Drawing.Rectangle]::Intersect($area, [Drawing.Rectangle]::new($win.x, $win.y, $win.width, $win.height))
  if ($clip.Width -lt 320 -or $clip.Height -lt 200) { throw "empty or clipped window" }
  $image = [Drawing.Bitmap]::new($clip.Width, $clip.Height)
  try {
    $g = [Drawing.Graphics]::FromImage($image)
    try { $g.CopyFromScreen($clip.X, $clip.Y, 0, 0, $clip.Size) } finally { $g.Dispose() }
    if ([VmInput]::GetForegroundWindow() -ne $Hwnd) { throw "foreground changed during capture" }
    $ms = $Clock.ElapsedMilliseconds
    $bits = $image.LockBits([Drawing.Rectangle]::new(0,0,$clip.Width,$clip.Height),
      [Drawing.Imaging.ImageLockMode]::ReadOnly, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
      $script:Pixels = [VmPixels]::new($bits.Scan0,$bits.Stride,$clip.X,$clip.Y,$clip.Width,$clip.Height)
    } finally { $image.UnlockBits($bits) }
    if ($SavePng) { $image.Save($SavePng, [Drawing.Imaging.ImageFormat]::Png) }
  } finally { $image.Dispose() }
  [ordered]@{ ms = $ms; window = $win; clip = $clip }
}

function Save-Frame([string]$Label, [switch]$PixelsOnly) {
  Check-Time
  if (!$PixelsOnly) { Read-Tree }
  $file = "$($Row.number)-$Label"
  $cap = Read-Pixels (Join-Path $Evidence "$file.png")
  $clip = $cap.clip
  $colors = $script:Pixels.Palette($clip.X,$clip.Y,$clip.Width,$clip.Height,$false)
  $Row.screenshots.Add("$file.png")
  $snapshot = [ordered]@{ ms = $cap.ms; png = "$file.png"; window = $cap.window
    screen = @($clip.X,$clip.Y,$clip.Width,$clip.Height); rgb_bins = $colors }
  if (!$PixelsOnly) {
    $snapshot.uia = "$file.json"
    Save-Json "$file.json" @($script:Nodes | Select-Object name,role,x,y,w,h,focus,visible,framework)
  }
  $Row.frames.Add($snapshot)
  Assert-Row "$Label foreground, non-flat CopyFromScreen" ($colors -ge 4) $colors -Required
}

function New-Observation([string]$Number, [string]$Issue, [string]$Review) {
  [ordered]@{ number = $Number; issue = $Issue; review = $Review; outcome = "blocked"
    window = $null; started_ms = $Clock.ElapsedMilliseconds
    actions = [Collections.Generic.List[object]]::new(); assertions = [Collections.Generic.List[object]]::new()
    screenshots = [Collections.Generic.List[string]]::new(); frames = [Collections.Generic.List[object]]::new() }
}

function Invoke-Observation([string]$Number, [int]$Seconds, [string]$Review, [scriptblock]$Body) {
  $issue = if ($Number -eq "9032") { "#9032/#9040/#9045" } elseif ($Number -match '^\d+$') { "#$Number" } else { $Number }
  $Row = New-Observation $Number $issue $Review
  $script:Until = [Math]::Min(745000L, $Clock.ElapsedMilliseconds + 1000L * $Seconds)
  try {
    Focus-Window
    $Row.window = Window-Info
    $Scale = $Row.window.dpi / 96.0
    Send-Key Esc 210
    Send-Key Esc 210
    & $Body
    if (!$Row.screenshots.Count -or !$Row.actions.Count -or !$Row.assertions.Count) { throw "empty observation" }
    $Row.outcome = if (@($Row.assertions | Where-Object { !$_.ok }).Count) { "mismatch" } else { "observed" }
  } catch {
    $Row.error = "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    $script:Until = [Math]::Min(748000L, $Clock.ElapsedMilliseconds + 2500L)
    try { Save-Frame "blocked" } catch { $Row.capture_error = $_.Exception.Message }
  }
  $Row.elapsed_ms = $Clock.ElapsedMilliseconds - $Row.started_ms
  Save-Json "row-$Number.json" $Row
  Write-Host "$issue $($Row.outcome), $($Row.screenshots.Count) frames, $($Row.elapsed_ms) ms"
}

function Wait-Request([string]$Key, [int]$Ms, [int]$After = 0) {
  $end = $Clock.ElapsedMilliseconds + $Ms
  do {
    if ((Read-Count $Key) -gt $After) { return $true }
    Start-Sleep -Milliseconds 250
  } while ($Clock.ElapsedMilliseconds -lt $end)
  return $false
}

function Get-RecordingDismiss {
  # The pending recording for the Drive check can cover the lower task rows.
  # Its full-width action sits just below the header. Ignore unrelated Dismiss buttons.
  $send = Match-Node "^Send to current workspace$" "^Button$"
  if (!$send) { return }
  foreach ($node in $script:Nodes) {
    if ($node.visible -and $node.role -eq "Button" -and $node.name -eq "Dismiss" -and
        $node.x -ge $send.x -and $node.x -lt ($send.x + $send.w) -and
        $node.y -lt $send.y -and ($send.y - $node.y) -le (6 * $send.h)) { return $node }
  }
}

function Open-TestWindow {
  $script:Until = 115000L
  $script:Hwnd = [IntPtr]::Zero
  $script:Nodes = @()
  $script:App = Start-Process -FilePath $Exe -ArgumentList @("--data-dir", ('"' + $DataDir + '"'), "--api-base", $ApiBase) -PassThru
  $Row = New-Observation "start" "sign-in" "Disposable smoke account"
  try {
    do {
      Check-Time
      $script:Hwnd = [RestartWin]::Find($App.Id, $false)
      if ($Hwnd -ne [IntPtr]::Zero) { break }
      Start-Sleep -Milliseconds 240
    } while ($Clock.ElapsedMilliseconds -lt 55000)
    if ($Hwnd -eq [IntPtr]::Zero) { throw "no visible Comma HWND" }
    $null = [VmInput]::ShowWindowAsync($Hwnd, 9)
    Start-Sleep -Milliseconds 550
    Focus-Window
    $Row.window = Window-Info
    $email = Wait-Node ".*" "^Edit$" 6000 -Optional
    if (!$email) {
      [RestartWin]::Bounce($Hwnd)
      Focus-Window
      $email = Wait-Node ".*" "^Edit$" 4500 -Optional
    }
    if ($email) { Press-Node $email }
    else {
      $w = Window-Info
      Point-At ($w.x+$w.width/2) ($w.y+$w.height*0.58) left "email fallback"
    }
    Type-Text "lin@example.com"
    Send-Key Enter 600
    if (!(Wait-Request "login" 1800)) {
      $next = Wait-Node "^Continue" "Button" 1500 -Optional
      if ($next) { Press-Node $next }
      else {
        $w = Window-Info
        Point-At ($w.x+$w.width/2) ($w.y+$w.height*0.65) left "continue fallback"
      }
    }
    Assert-Row "email challenge requested" (Wait-Request "login" 6000) "stub" -Required
    Start-Sleep -Milliseconds 1300
    $code = Wait-Node ".*" "^Edit$" 2400 -Optional
    if ($code) { Press-Node $code }
    Type-Text "424242"
    Send-Key Enter 700
    Assert-Row "authenticated bootstrap on the loopback stub" (Wait-Request "bootstrap" 20000) "stub" -Required
    Start-Sleep -Milliseconds 1500
    $sheet = [RestartWin]::Find($App.Id, $true)
    if ($sheet -ne [IntPtr]::Zero) {
      $null = [RestartWin]::Front($sheet)
      Start-Sleep -Milliseconds 300
      $r = [VmInput]::Bounds($sheet)
      [VmInput]::Point($sheet, ($r[2]-44), ($r[1]+44), "left")
      Record-Input "left" "close onboarding sheet"
      Start-Sleep -Milliseconds 900
    }
    $null = [VmInput]::ShowWindowAsync($Hwnd, 3)
    Start-Sleep -Milliseconds 700
    Focus-Window
    $nav = Wait-Node "^(Tasks|Drive|Inbox)$" "." 8000 -Optional
    if (!$nav) {
      [RestartWin]::Bounce($Hwnd)
      Focus-Window
      $nav = Wait-Node "^(Tasks|Drive|Inbox)$" "." 6000
    }
    Save-Frame "home"
    Assert-Row "app-provided UIA tree" ($nav.framework -eq "mbui") (Describe-Node $nav) -Required
    $dismiss = Get-RecordingDismiss
    if ($dismiss) {
      Press-Node $dismiss left 500
      Save-Frame "home-after-dismiss"
      $Row.recording_notice_still_visible = [bool](Get-RecordingDismiss)
    }
    $Row.outcome = "observed"
  } catch {
    $Row.error = $_.Exception.Message
    if ($Hwnd -ne [IntPtr]::Zero) { try { Save-Frame "startup" } catch { $Row.capture_error = $_.Exception.Message } }
    throw
  } finally { Save-Json "startup.json" $Row }
}

if ($MyInvocation.InvocationName -ceq ".") { return }
if (!$IsWindows -or $ApiBase -notmatch '^http://127\.0\.0\.1:\d+$') { throw "Windows and loopback are required" }
$Clock = [Diagnostics.Stopwatch]::StartNew()
$script:App = $null
Initialize-WinVmNative
$null = [VmInput]::SetThreadDpiAwarenessContext([IntPtr](-4))
Add-Type -AssemblyName System.Drawing, System.Windows.Forms
Restart-Types
try {
  Open-TestWindow
  Invoke-WinVmCases
} finally {
  if ($App -and !$App.HasExited) {
    $null = $App.CloseMainWindow()
    if (!$App.WaitForExit(4000)) {
      # Closing the window can leave the tray running. Only end this launch's process tree.
      $App.Kill($true)
      $null = $App.WaitForExit(4000)
    }
  }
}
