# Host-independent checks. No window or Windows input API is invoked here.
. (Join-Path $PSScriptRoot "winvm-btier.ps1")
Initialize-WinVmNative

# BGRA with row padding, a non-zero origin and three hues. The second red is in the next row.
[byte[]]$bgra = @(
  0,0,255,255, 0,255,0,255, 255,0,0,255, 20,20,20,255, 0,0,0,0,
  0,0,0,255, 0,0,0,255, 0,0,254,255, 220,220,220,255, 0,0,0,0
)
$buffer = [Runtime.InteropServices.Marshal]::AllocHGlobal($bgra.Length)
try {
  [Runtime.InteropServices.Marshal]::Copy($bgra,0,$buffer,$bgra.Length)
  $pixels = [VmPixels]::new($buffer,20,30,40,4,2)
} finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($buffer) }
if (($pixels.Region(29,38,10,9,255,0,0,1) -join ",") -cne "2,30,40,3,2") { throw "wrong red bounds" }
if ($pixels.Palette(30,40,4,2,$true) -ne 3) { throw "wrong hue count" }
if ($pixels.Palette(33,40,1,2,$true) -ne 0) { throw "grey treated as syntax" }
if ($pixels.Region(30,40,4,2,-1,0,0,12)[0] -ne 4) { throw "wrong chromatic count" }

$script:Nodes = @(
  [pscustomobject]@{name="A"; role="Button"; focus=$true; visible=$false; x=10},
  [pscustomobject]@{name="A"; role="Button"; focus=$false; visible=$true; x=20},
  [pscustomobject]@{name="A"; role="Button"; focus=$true; visible=$true; x=30}
)
if ((Match-Node "^A$" "Button").x -ne 20 -or (Match-Node "^A$" "Button" -Focused).x -ne 30) {
  throw "wrong visible focus target"
}
if (Match-Node "^A$" "Edit") { throw "wrong role" }

$script:Nodes += @(
  [pscustomobject]@{name="Dismiss"; role="Button"; visible=$true; x=260; y=40},
  [pscustomobject]@{name="Dismiss"; role="Button"; visible=$true; x=740; y=550},
  [pscustomobject]@{name="Dismiss"; role="Button"; visible=$false; x=260; y=550}
)
if (Get-RecordingDismiss) { throw "unrelated Dismiss without the recording card" }
$script:Nodes += [pscustomobject]@{name="Send to current workspace"; role="Button"; visible=$true; x=70; y=650; w=220; h=28}
if (Get-RecordingDismiss) { throw "unrelated or hidden Dismiss" }
$script:Nodes += [pscustomobject]@{name="Dismiss"; role="Button"; visible=$true; x=264; y=550}
if ((Get-RecordingDismiss).x -ne 264) { throw "missing recording card Dismiss" }

$Clock = [Diagnostics.Stopwatch]::StartNew()
$App = @{HasExited=$false}
$script:Until = -1
$late = $false
try { Check-Time } catch { $late = $_.Exception.Message -like "*deadline*" }
if (!$late) { throw "deadline not enforced" }
function Focus-Window {}
function Window-Info { @{dpi=96} }
function Send-Key($Chord) { Record-Input key $Chord }
function Save-Frame($Label) { $Row.screenshots.Add("test-$Label") }
function Save-Json($File, $Object) { $script:Result = $Object | ConvertTo-Json -Depth 12 | ConvertFrom-Json }
Invoke-Observation "test" 1 "synthetic" {
  Save-Frame sample
  Assert-Row "selected" $false $null
}
if ($Result.outcome -ne "mismatch" -or $Result.assertions[0].ok) { throw "mismatch hidden" }
Invoke-Observation "test" 1 "synthetic" { throw "no target" }
if ($Result.outcome -ne "blocked" -or $Result.error -notlike "no target*") { throw "failure hidden" }
Invoke-Observation "test" 1 "synthetic" {
  Save-Frame sample
  Assert-Row "selected" $true (Describe-Node (Match-Node "^A$" "Button" -Focused))
}
if ($Result.outcome -ne "observed" -or $Result.assertions[0].actual.x -ne 30) { throw "subsequent check lost" }

function Test-Element($Name, $Role, $X, $Y, $Width, $Height) {
  [pscustomobject]@{name=$Name; role=$Role; x=$X; y=$Y; w=$Width; h=$Height; visible=$true; focus=$false; framework="mbui"}
}

# A focused Win32 menu bar can coexist with the actual mbui focus.
$dialog = Test-Element "New task" Window 212 203 600 186
$trigger = Test-Element "Comma built-in" Button 269 346 124 24
$bar = Test-Element "System Menu Bar" MenuBar 0 0 22 22
$bar.focus = $true
$script:Nodes = @($bar, $dialog, $trigger, (Test-Element "Create task" Button 654 346 136 24))
foreach ($case in @("inside","outside","unfocused","closed")) {
  $Row = New-Observation "test" "menu" ""
  $trigger.focus = $case -ne "unfocused"
  $trigger.x = if ($case -eq "outside") { 10 } else { 269 }
  $dialog.visible = $case -ne "closed"
  Assert-MenuReturn
  $ok = $Row.assertions[0].ok -and $Row.assertions[1].ok
  if ($ok -ne ($case -eq "inside")) { throw "wrong focus result for $case" }
}

& {
  $Scale = 1
  $Row = New-Observation "test" "docs" ""
  $Row.window = @{x=-8; y=-8; width=1040; height=736}
  $pane = Test-Element Conversation Pane 44 86 976 576
  function Read-Tree {}
  function Point-At($X, $Y, $Kind) {
    if ($X -le 44 -or $X -ge 1020 -or $Y -le 86 -or $Y -ge 662) { throw "wheel outside conversation" }
    $wheel.Add($Kind)
    $card.y += if ($Kind -eq "up") { 200 } else { -200 }
    $card.visible = $card.y -ge $pane.y -and $card.y -lt $pane.y+$pane.h
  }
  foreach ($sample in @(
    @("Open", "report.md", -441, "up,up,up"), @("Open", "berths.md", -103, "up"),
    @("Open", "sample.md", 235, ""), @("Preview", "sample.md", 659, "down")
  )) {
    $wheel = [Collections.Generic.List[string]]::new()
    $card = Test-Element "$($sample[0]) $($sample[1])" Button 601 $sample[2] 58 30
    $card.visible = $card.y -ge 0
    $script:Nodes = @($pane, (Test-Element "Open reportXmd" Button 601 230 58 30), $card)
    $got = Find-DocumentButton $sample[1]
    if ($got -ne $card -or ($wheel -join ",") -cne $sample[3]) { throw "wrong document or scroll for $sample" }
  }
  $wheel.Clear()
  $failed = $false
  try { $null = Find-DocumentButton "missing.md" } catch { $failed = $_.Exception.Message -like "No visible*" }
  if (!$failed -or $wheel.Count -ne 12) { throw "missing attachment did not stop at the scroll limit" }
}

& {
  $Clock = @{ElapsedMilliseconds=0}
  $rail = Test-Element Home Button 4 50 36 28
  $field = Test-Element "Type / for commands, @ for context" Edit 235 671 582 20
  function Start-Sleep($Milliseconds) { $Clock.ElapsedMilliseconds += $Milliseconds }
  function Go-Page($Name) { $events.Add($Name); $script:Nodes = @($rail, $field) }
  function Open-Reveal {
    $events.Add("Settings")
    $script:Nodes = @((Test-Element "Show in Drive" MenuItem 800 550 100 32))
    $script:Nodes[0]
  }
  function Press-Node($Node, $Kind, $Pause) {
    if ($Kind -ne "left" -or $Pause -ne 0) { throw "extra delay on reveal clicks" }
    $events.Add($Node.name)
    if ($Node.name -eq "Home") {
      if ($Node -ne $rail) { throw "wrong Home button" }
      $Clock.ElapsedMilliseconds += $click
    }
  }
  function Read-Tree {
    # A single tree read in the Windows run cost more than the entire departure budget.
    $Clock.ElapsedMilliseconds += 1073
  }
  function Save-Frame($Label) {
    Read-Tree
    $events.Add($Label)
    $script:Nodes = @($rail, $field)
    if ($Label -ne $frame) { return }
    if ($fault -eq "no edit") { $script:Nodes = @($rail) }
    elseif ($fault -and $fault -ne "slow") { $script:Nodes += Test-Element $fault Text 8 9 200 40 }
  }
  foreach ($frame in @("left","still-home")) {
    foreach ($fault in @("", "slow", "no edit", "Recording could not be found in Drive.",
                         "Close settings", "Search settings", "Show in Drive", "tide.wav")) {
      $click = if ($fault -eq "slow") { 460 } else { 191 }
      $Row = New-Observation "test" "drive" ""
      $events = [Collections.Generic.List[string]]::new()
      Test-LeaveReveal
      if (($events -join ",") -cne "Home,Settings,Show in Drive,Home,left,still-home" -or
          $Row.assertions[-1].ok -ne (!$fault) -or $Row.assertions[-1].actual.departure_ms -ne (90+$click)) {
        throw "wrong departure result for $frame / $fault"
      }
    }
  }
}

& {
  $Clock = @{ElapsedMilliseconds=0L}
  $doc = Test-Element "Document text" Group 596 190 408 373
  $image = Test-Element "x^2" Image 791 269 17 24
  $sourceField = Test-Element "Markdown of this block" Edit 608 250 384 60
  $sourceField.focus = $true
  function Start-Sleep($Milliseconds) { $Clock.ElapsedMilliseconds += $Milliseconds }
  function Read-Tree {}
  function Open-Document { $script:Nodes = @($doc, $image) }
  function Press-Node($Node, $Kind) {
    Record-Input $Kind $Node.name
    if ($Kind -eq "double" -and $Node -eq $image) { $script:Nodes = @($doc, $sourceField) }
    elseif ($Kind -ne "down" -or $Node -ne $doc) { throw "unexpected pointer input" }
  }
  function Send-Key($Chord) {
    Record-Input key $Chord
    if ($Chord -ne "Esc" -or $script:Nodes -notcontains $sourceField) { return }
    if ($case -eq "restored") { $script:Nodes = @($doc, $image) }
    if ($case -eq "closed") { $script:Nodes = @((Test-Element "All tasks" Text 55 85 100 28)) }
    if ($case -eq "both") { $script:Nodes += $image }
  }
  foreach ($case in @("closed", "source", "both", "restored")) {
    $script:Nodes = @()
    Invoke-Observation "9002" 51 "test" { Test-KeptBlocks }
    $ok = $case -eq "restored"
    $expected = if ($ok) { "observed" } else { "mismatch" }
    if ($Result.outcome -ne $expected -or !$Result.assertions[0].ok -or !$Result.assertions[1].ok -or
        $Result.assertions[2].ok -ne $ok -or $Result.screenshots -notcontains "test-restored" -or
        ($Result.screenshots -contains "test-footnote-container") -ne $ok -or
        ($case -eq "closed" -and !$Result.assertions[2].actual.all_tasks)) {
      throw "lost Escape evidence for $case"
    }
  }
}

& {
  function Read-Tree {}
  function Start-Sleep($Milliseconds) {}
  function Open-Document {}
  function Press-Node($Node) { $events.Add("click") }
  function Send-Key($Chord) { $events.Add($Chord) }
  function Type-Text($Text) { $events.Add($Text) }
  function Save-Frame($Label) {
    if ($Label -eq "last") {
      $script:Nodes = @((Test-Element Table Table $afterX 238 408 150))
      $script:Nodes += Test-Element "Row options 2 · Column options 8" Edit $endX 282 144 44
    }
  }
  $Scale = 1
  foreach ($sample in @(
    # Last cell x, viewport x, window width, expected overlap and whether typing is safe.
    @(876,596,1040,128,$true), @(884,596,1040,120,$true), @(885,596,1040,119,$false),
    @(876,596,1027,128,$false), @(876,597,1040,129,$false), @(594,596,1040,142,$false)
  )) {
    $endX, $afterX, $width, $overlap, $ok = $sample
    $Row = New-Observation "test" "table" ""
    $Row.window = @{x=-8; width=$width; dpi=96}
    $events = [Collections.Generic.List[string]]::new()
    $script:Nodes = @((Test-Element Table Table 596 238 408 150))
    foreach ($n in 1..8) {
      $script:Nodes += Test-Element "Row options 2 · Column options $n" Edit (596+144*($n-1)) 282 144 44
    }
    try { Test-Table } catch { if ($ok -or $_.Exception.Message -notlike "Tab scrolls*") { throw } }
    $expected = "click," + "Tab,"*7
    if ($ok) { $expected += "Harbor,Ctrl+Z" }
    if (!$Row.assertions[0].ok -or $Row.assertions[1].ok -ne $ok -or
        $Row.assertions[1].actual.visible_width_px -ne $overlap -or $Row.assertions[-1].ok -ne $ok -or
        ($events -join ",") -cne $expected.TrimEnd(",")) { throw "wrong last column result for $sample" }
  }
}
& {
  # Behavioral check for Invoke-WinVmCases: verifies actual emitted observation IDs, order, and total budget.
  $scheduled = [Collections.Generic.List[object]]::new()
  function Invoke-Observation([string]$Number, [int]$Seconds, [string]$Review, [scriptblock]$Body) {
    $scheduled.Add([pscustomobject]@{ number = $Number; seconds = $Seconds })
  }
  Invoke-WinVmCases
  $expectedIds = @("9032","9119","9166","9053","9071","9079","9002","9105","9110","9126","9156","webview2")
  $gotIds = @($scheduled | ForEach-Object { $_.number })
  if (($gotIds -join ",") -cne ($expectedIds -join ",")) {
    throw "Invoke-WinVmCases row order mismatch: got $($gotIds -join ',')"
  }
  $totalSeconds = ($scheduled | Measure-Object -Property seconds -Sum).Sum
  if ($totalSeconds -gt 745 -or (115 + $totalSeconds) -gt 745) {
    throw "Invoke-WinVmCases budget $totalSeconds (+115s startup) exceeds 745s"
  }
}

& {
  # Host-independent behavioral checks for Test-HtmlPreview (R-WinWebView2).
  $fixtureChat = Test-Element Conversation Pane 44 86 520 576
  $fixtureOpenBtn = Test-Element "Open preview.html" Button 120 260 120 32
  $fixtureTabNode = Test-Element "preview.html" Tab 600 40 120 28
  $fixtureCloseBtn = Test-Element "Close preview.html" Button 700 44 20 20
  $fixtureToggleBtn = Test-Element "Toggle right sidebar" Button 960 44 24 24
  $fixtureSlot = Test-Element "file-preview-html:att_3" Group 600 86 300 400
  $fixtureSourceSlot = Test-Element "file-preview-html-source:att_3" Group 600 86 300 400
  $fixtureOfflineNotice = Test-Element "file-preview-html-offline-notice" Status 600 490 300 24
  function Start-Sleep($Milliseconds) { $Clock.ElapsedMilliseconds += $Milliseconds }
  function Read-Tree {}
  function Focus-Window {}
  function Window-Info { @{dpi=96} }
  function Send-Key($Chord) { Record-Input key $Chord }
  function Open-Task($Name) { if ($Name -ne "docs") { throw "wrong task $Name" }; $script:Nodes = @($fixtureChat, $fixtureOpenBtn) }
  function Find-DocumentButton($Name) { if ($Name -ne "preview.html") { throw "wrong doc $Name" }; $fixtureOpenBtn }
  function Read-Count([string]$Key) {
    if ($Key -eq "preview.html") { return $script:wvReqCount }
    return 0
  }
  function Read-Pixels([string]$SavePng = "") {
    $count = if ($script:wvState -eq "mounted" -and $case -ne "blank_pixels") { 90000 }
      elseif ($script:wvState -eq "closed" -and $case -eq "stale_pixels_after_close") { 90000 }
      else { 0 }
    $script:Pixels = [pscustomobject]@{ _c = $count } | Add-Member -MemberType ScriptMethod -Name Region -Value {
      param($x,$y,$w,$h,$r,$g,$b,$t)
      @($this._c, $x, $y, $w, $h)
    } -PassThru
    $null
  }
  function Save-Frame($Label) {
    if ($Label -eq "mounted" -and $case -eq "late_notice_on_mounted") {
      $script:Nodes += $fixtureOfflineNotice
    }
    $null = Read-Pixels
    $Row.screenshots.Add("webview2-$Label")
  }
  function Press-Node($Node, $Kind = "left", $Pause = 0) {
    Record-Input $Kind $Node.name
    if ($Node -eq $fixtureOpenBtn) {
      if ($case -ne "no_request_delta") { $script:wvReqCount += 1 }
      $script:wvState = "mounted"
      if ($case -eq "source_fallback") { $script:Nodes = @($fixtureChat, $fixtureSourceSlot) }
      elseif ($case -eq "offline_notice") { $script:Nodes = @($fixtureChat, $fixtureTabNode, $fixtureCloseBtn, $fixtureSlot, $fixtureOfflineNotice) }
      elseif ($case -eq "missing_close_button") { $script:Nodes = @($fixtureChat, $fixtureTabNode, $fixtureToggleBtn, $fixtureSlot) }
      else { $script:Nodes = @($fixtureChat, $fixtureTabNode, $fixtureCloseBtn, $fixtureToggleBtn, $fixtureSlot) }
    } elseif ($Node -eq $fixtureCloseBtn) {
      $script:wvState = "closed"
      if ($case -eq "stuck_slot") { $script:Nodes = @($fixtureChat, $fixtureSlot) }
      elseif ($case -eq "tab_still_open") { $script:Nodes = @($fixtureChat, $fixtureTabNode, $fixtureCloseBtn) }
      elseif ($case -eq "post_notice") { $script:Nodes = @($fixtureChat, $fixtureOfflineNotice) }
      else { $script:Nodes = @($fixtureChat) }
    } elseif ($Node -eq $fixtureToggleBtn) {
      # Collapsing the sidebar hides nodes visually, but missing_close_button must still end blocked.
      $script:wvState = "closed"
      $script:Nodes = @($fixtureChat)
    }
  }
  foreach ($case in @(
    "ok", "no_request_delta", "source_fallback", "offline_notice",
    "late_notice_on_mounted", "blank_pixels", "missing_close_button",
    "stuck_slot", "stale_pixels_after_close", "tab_still_open", "post_notice"
  )) {
    $Clock = @{ElapsedMilliseconds=0L}
    $script:wvState = "idle"
    $script:wvReqCount = 1
    $script:Nodes = @()
    Invoke-Observation "webview2" 45 "test" { Test-HtmlPreview }
    if ($Result.issue -cne "webview2") { throw "expected issue='webview2', got $($Result.issue)" }
    $want = if ($case -eq "ok") { "observed" }
      elseif ($case -in @("no_request_delta", "source_fallback", "offline_notice", "missing_close_button")) { "blocked" }
      else { "mismatch" }
    if ($Result.outcome -cne $want) { throw "wrong webview2 outcome for $case : got $($Result.outcome), want $want" }
  }
}
Write-Output "winvm-btier-check-ok"
