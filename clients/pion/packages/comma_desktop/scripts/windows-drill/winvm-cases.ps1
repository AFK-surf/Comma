# The selectors are visible labels from the English client running on windows-latest.
# The same action and evidence functions drive every row, including the negative checks.
function Go-Page([string]$Name) {
  $button = Wait-Node ("^" + $Name + "$") "^Button$" 4000
  Press-Node $button left 500
}

function Get-TaskRow([string]$Name) {
  Go-Page Tasks
  $pattern = "^VM $Name$"
  $task = Wait-Node $pattern "^Button$" 3500 -Optional
  if (!$task) {
    # A previously opened task can remain selected. Re-enter via the rail's Home item.
    Go-Page Home
    Go-Page Tasks
    $task = Wait-Node $pattern "^Button$" 4200
  }
  # A title in the navigation history can duplicate the wider list row.
  $script:Nodes | Where-Object { $_.visible -and $_.role -eq "Button" -and $_.name -match $pattern } |
    Sort-Object w -Descending | Select-Object -First 1
}

function Open-Task([string]$Name) {
  $task = Get-TaskRow $Name
  Press-Node $task left 500
  $got = Wait-Request $Name 6200
  Assert-Row "authenticated stub served the $Name conversation" $got (Describe-Node $task) -Required
  $chat = Wait-Node "^Conversation$" "." 4000
  Assert-Row "conversation viewport available" ($chat.w -gt 0 -and $chat.h -gt 0) (Describe-Node $chat)
}

function Open-Composer {
  Go-Page Home
  $edit = Wait-Node ".*" "^Edit$" 3500
  Press-Node $edit
  Send-Key "Ctrl+N" 550
  $create = Wait-Node "^Create task$" "^Button$"
  Assert-Row "Ctrl+N opens New task from a text input" ($null -ne $create) (Describe-Node $create)
  $null = Wait-Node "^Comma built-in" "^Button$" 6500
}

function Test-NodeInside($Node, $Bounds) {
  $null -ne $Node -and $null -ne $Bounds -and $Node.visible -and
    $Node.x -ge $Bounds.x -and $Node.y -ge $Bounds.y -and
    $Node.x+$Node.w -le $Bounds.x+$Bounds.w -and $Node.y+$Node.h -le $Bounds.y+$Bounds.h
}

function Assert-MenuReturn {
  $dialog = Match-Node "^New task$" "^Window$"
  $back = Match-Node "^Comma built-in$" "^Button$" -Focused
  Assert-Row "first Escape removes only the menu" ($null -ne $dialog -and !(Match-Node "^Maple$") -and
    [bool](Match-Node "^Create task$" "^Button$")) (Describe-Node $dialog)
  Assert-Row "focus returns to the model trigger inside New task" (Test-NodeInside $back $dialog) (Describe-Node $back)
}

function Test-MenuKeys {
  Open-Composer
  $editor = Wait-Node ".*" "Edit" 1900 -Focused
  Assert-Row "New task owns keyboard focus" $editor.focus (Describe-Node $editor)
  Type-Text "draft"
  Send-Key "Ctrl+A" 100
  Type-Text "harbor"
  # A copy proves select-all affected this input. Never save the clipboard contents.
  [Windows.Forms.Clipboard]::SetText("before-selection")
  Send-Key "Ctrl+A" 110
  Send-Key "Ctrl+C"
  Assert-Row "Ctrl+A replaced only the draft" ([Windows.Forms.Clipboard]::GetText() -ceq "harbor") "exact clipboard match expected"
  Save-Frame "input"
  Press-Node (Wait-Node "^Comma built-in$" "^Button$")
  $item = Wait-Node "^Maple$"
  Save-Frame "menu"
  Assert-Row "model menu opened" $item.visible (Describe-Node $item)
  Send-Key Esc 550
  Save-Frame "menu-escape"
  Assert-MenuReturn
  Send-Key Esc 500
  Save-Frame "dialog-escape"
  Assert-Row "second Escape dismisses New task" (!(Match-Node "^New task$" "^Window$") -and
    !(Match-Node "^Create task$" "^Button$")) (Describe-Node (Match-Node ".*" "." -Focused))
}

function Test-ContextMenu {
  $task = Get-TaskRow Models
  $rail = Match-Node "^Tasks$" "Button"
  Press-Node $rail move
  # Prime traversal next to the target if UIA supports SetFocus. Only a real Tab counts.
  try {
    $task.element.SetFocus()
    Record-Input "uia-focus" $task.name
    Start-Sleep -Milliseconds 180
    Send-Key "Shift+Tab" 140
  } catch { Write-Host "UIA focus unavailable, traversing with Tab" }
  $on = $null
  for ($i=0; $i -lt 48 -and !$on; $i++) {
    Send-Key Tab 125
    Read-Tree
    $on = Match-Node "^VM Models$" "^Button$" -Focused
  }
  Save-Frame "tab"
  Assert-Row "Tab reached the task with pointer parked on rail" ([bool]$on) (Describe-Node $on) -Required
  $more = Match-Node "^Archive task$" "Button"
  Assert-Row "keyboard focus shows More" ([bool]$more) (Describe-Node $more)
  Send-Key "Shift+F10" 500
  $menu = Wait-Node "^Archive task$" "MenuItem" 1800 -Optional
  Save-Frame "keyboard-menu"
  Assert-Row "Shift+F10 opens the archive menu" ([bool]$menu) (Describe-Node $menu)
  Send-Key Esc 500
  Save-Frame "escape"
  $back = Match-Node "^VM Models$" "Button" -Focused
  Assert-Row "Escape closes menu and restores the same focused row" ($null -ne $back -and
    [Math]::Abs($back.y-$on.y) -le 2 -and !(Match-Node "^Archive task$" "MenuItem")) (Describe-Node $back)
  Press-Node (Wait-Node "^VM Models$" "Button") right 400
  $pointer = Wait-Node "^Archive task$" "MenuItem" 2000 -Optional
  Save-Frame "right-menu"
  Assert-Row "pointer also opens menu" ([bool]$pointer) (Describe-Node $pointer)
  Press-Node $rail left 620
  Save-Frame "pointer-away"
  $stuck = Match-Node "^Archive task$" "Button|MenuItem"
  Assert-Row "outside press removes both menu and More while the row stays visible" (!$stuck -and
    [bool](Match-Node "^VM Models$" "Button")) (Describe-Node $stuck)
}

function Test-SwitchModel {
  Open-Task models
  $switcher = Wait-Node " · Switch model$" "Button" 1200 -Optional
  if (!$switcher) {
    Press-Node (Wait-Node "^Show task details$" "Button")
    $switcher = Wait-Node " · Switch model$" "Button" 5500
  }
  Press-Node $switcher
  $trigger = Wait-Node "^Switch to: Pick a model" "Button"
  $null = Wait-Request "catalog" 4000
  Save-Frame "trigger"
  $label = Match-Node "^Switch to$" "Text"
  Press-Node $trigger left 550
  $option = Wait-Node "^Maple$" "." 5000
  $deviceOption = Wait-Node "^Juniper$" "." 2600 -Optional
  Save-Frame "grouped"
  $list = Match-Node "^Switch to$" "List|Group|Pane|Custom"
  Assert-Row "grouped model list and its options are present" ($null -ne $list -and
    [bool](Match-Node "^Default model$")) (Describe-Node $option) -Required
  Assert-Row "second group offers the computer's model" ([bool]$deviceOption) (Describe-Node $deviceOption)
  $offset = ($trigger.y - $list.y) / $Scale
  $foot = if ($label) { $label.y + $label.h } else { $null }
  Assert-Row "list starts 4 DIP above trigger, below the label when exposed" (
    [Math]::Abs($offset-4) -le 2 -and [Math]::Abs($trigger.x-$list.x) -le 8*$Scale -and
    ($null -eq $foot -or $list.y -ge $foot-1)) @{
      offset_dip=$offset; label_bottom=$foot; trigger=Describe-Node $trigger; list=Describe-Node $list }
  Press-Node $option
  $picked = Wait-Node "^Switch to: Maple" "Button"
  Press-Node $picked left 500
  Save-Frame "selection"
  $selected = Match-Node "^Maple$"
  Assert-Row "selected model is still visible on reopening" ($null -ne $selected -and
    $selected.y -ge $Row.window.y -and $selected.y+$selected.h -le $Row.window.y+$Row.window.height) (Describe-Node $selected)
  Send-Key Esc
  Send-Key Esc
}

function Measure-Chips([string]$Place) {
  $chips = @($script:Nodes | Where-Object {
    $_.visible -and $_.role -eq "Button" -and $_.name -match "^(Comma built-in|Machine|Cloud computer|Default model|Model|Maya)( |$)"
  })
  $measured = @(foreach ($n in $chips) {
    [ordered]@{ label=$n.name; height_dip=($n.h/$Scale); center_y=($n.y+$n.h/2); width=$n.w }
  })
  Assert-Row "$Place has 24 DIP chips" ($measured.Count -gt 0 -and
    @($measured | Where-Object { [Math]::Abs($_.height_dip-24) -gt 1 }).Count -eq 0) $measured
}

function Test-Chips {
  Open-Composer
  Save-Frame "new-task"
  Measure-Chips "New task"
  Send-Key Esc 500
  Go-Page Inbox
  $card = Wait-Node "Harbor agenda" "Button" 8000
  Press-Node $card left 650
  $null = Wait-Node "^(Machine|Cloud computer|Comma built-in)" "Button" 5000
  Save-Frame "request"
  Assert-Row "opened the seeded incoming request" ((Read-Count "inbox") -gt 0) (Describe-Node $card)
  Measure-Chips "Inbox request"
}

function Measure-Picture([string]$Where, [int]$Width, [int]$Height, [int[]]$Rgb, $Area) {
  $bounds = $script:Pixels.Region($Area.x,$Area.y,$Area.w,$Area.h,$Rgb[0],$Rgb[1],$Rgb[2],5)
  $ok = $bounds[0] -gt 100 -and $bounds[0] -gt 0.45*$bounds[3]*$bounds[4] -and
    [Math]::Abs($bounds[3] - $bounds[4]*$Width/$Height) -le [Math]::Max(2, 0.04*$bounds[3])
  Assert-Row "$Where preserves the source aspect ratio" $ok @{
    source=@($Width,$Height); matched_pixels=$bounds[0]; box=$bounds[1..4]; rgb=$Rgb }
}

function Test-Pictures {
  foreach ($pic in @(
    @{ name="landscape"; w=480; h=180; rgb=@(231,51,155) },
    @{ name="portrait"; w=120; h=240; rgb=@(22,185,151) },
    @{ name="small"; w=36; h=24; rgb=@(244,160,29) }
  )) {
    $name = $pic.name
    Open-Task $name
    $image = Wait-Node "^$name\.png$" "Button"
    Assert-Row "$name attachment downloaded" (Wait-Request ($name+"_png") 6000) (Describe-Node $image) -Required
    Press-Node (Wait-Node "^Home$" "Button") move 900
    Save-Frame "$name-message"
    $image = Match-Node "^$name\.png$" "Button"
    Measure-Picture "$name in conversation" $pic.w $pic.h $pic.rgb $image
    if ($name -eq "small") {
      Press-Node $image move
      $copy = Wait-Node "^Copy image$" "Button" 1800
      # Use the part of the toolbar that protrudes from the image. The pointer must cross its edge.
      $cx = $copy.x+$copy.w/2
      $cy = $copy.y+$copy.h/2
      if ($copy.x -lt $image.x) { $cx = $copy.x+3 }
      elseif ($copy.x+$copy.w -gt $image.x+$image.w) { $cx = $copy.x+$copy.w-3 }
      if ($copy.y -lt $image.y) { $cy = $copy.y+3 }
      elseif ($copy.y+$copy.h -gt $image.y+$image.h) { $cy = $copy.y+$copy.h-3 }
      Point-At $cx $cy move "projecting Copy image toolbar" 500
      Save-Frame "hover"
      $outside = $cx -lt $image.x -or $cx -ge $image.x+$image.w -or $cy -lt $image.y -or $cy -ge $image.y+$image.h
      $present = Match-Node "^Copy image$" "Button"
      Assert-Row "hover survives outside small image" ($outside -and [bool]$present) @{
        button=Describe-Node $present; image=Describe-Node $image; outside=$outside }
      Point-At $cx $cy left "Copy image" 160
      $copied = Wait-Node "^Image copied$" "Button" 800 -Optional
      Save-Frame "copied"
      Assert-Row "image copy acknowledged by Comma" ([bool]$copied) (Describe-Node $copied)
      Press-Node (Wait-Node "^Home$" "Button") move 1350
    }
    Press-Node $image left 700
    $close = Wait-Node "^Close preview$" "Button" 3000
    Save-Frame "$name-preview"
    $w = $Row.window
    $area = @{x=$w.x; y=$w.y; w=$w.width; h=$w.height}
    Measure-Picture "$name in preview" $pic.w $pic.h $pic.rgb $area
    $preview = Match-Node "^Copy image$" "Button"
    Assert-Row "opened image preview with Copy image" ($close.visible -and [bool]$preview) (Describe-Node $preview)
    Send-Key Esc 450
  }
}

function Copy-Reply([string[]]$Fragments) {
  $chat = Wait-Node "^Conversation$"
  $copy = Match-Node "^Copy reply$" "Button"
  if (!$copy) {
    foreach ($fraction in @(0.28,0.58,0.81,0.12)) {
      Point-At ($chat.x+$chat.w*0.4) ($chat.y+$chat.h*$fraction) move "hover reply"
      Read-Tree
      $copy = Match-Node "^Copy reply$" "Button"
      if ($copy) { break }
    }
  }
  Press-Node $copy move
  [Windows.Forms.Clipboard]::SetText("no reply")
  Press-Node $copy
  $copied = [Windows.Forms.Clipboard]::GetText().Replace([string][char]13, "")
  foreach ($fragment in $Fragments) {
    Assert-Row "Copy reply contains fixture fragment" ($copied.Contains($fragment)) $fragment
  }
}

function Test-Markdown {
  Open-Task markup
  $chat = Wait-Node "^Conversation$"
  Press-Node $chat up 500
  Save-Frame "containers"
  $bins = $script:Pixels.Palette($chat.x,$chat.y,$chat.w,$chat.h,$false)
  Assert-Row "conversation viewport contains rendered content" ($bins -ge 8) $bins
  Press-Node $chat down 500
  Save-Frame "table-link"
  Copy-Reply @(":::note","Harbor note",":::warning","Beacon warning",("| City | Count |"+[char]10+"| Oslo | 17 |"),
    ("https://example.com/harbor"+[char]10+"---"+[char]10+"Second bubble"))
  Save-Frame "reply"
}

function Find-DocumentButton([string]$Name) {
  $pattern = "^(Open|Preview) " + [regex]::Escape($Name) + "$"
  $w = $Row.window
  $safe = @{x=$w.x+12*$Scale; y=$w.y+40*$Scale; w=$w.width-24*$Scale; h=$w.height-65*$Scale}
  # Conversation opens at the bottom. It may also retain a previous attachment's scroll position.
  for ($i=0; $i -le 12; $i++) {
    $chat = Wait-Node "^Conversation$" "^Pane$" 1200
    $item = Match-Node $pattern "^Button$"
    if ((Test-NodeInside $item $chat) -and (Test-NodeInside $item $safe)) { return $item }
    if ($i -eq 12) { break }
    $target = Match-Node $pattern "^Button$" -IncludeHidden
    $direction = if ($target -and $target.y -gt $chat.y+$chat.h/2) { "down" } else { "up" }
    # Wheel over the gutter so a card's embedded preview cannot consume the event.
    Point-At ($chat.x+$chat.w*0.06) ($chat.y+$chat.h/2) $direction "Conversation / $Name" 370
  }
  throw "No visible Open or Preview button for $Name inside the conversation after 12 scrolls"
}

function Open-Document([string]$Name) {
  Open-Task docs
  $item = Find-DocumentButton $Name
  Save-Frame "attachment" -PixelsOnly
  Press-Node $item left 550
  Assert-Row "retrieved $Name from the chat attachment" (Wait-Request $Name 5000) (Describe-Node $item) -Required
  $text = Wait-Node "^Document text$" "." 8000
  Assert-Row "editable document viewport exposed" $text.visible (Describe-Node $text)
}

function Test-KeptBlocks {
  Open-Document "report.md"
  $equation = Wait-Node "^x\^2$" "Image"
  Save-Frame "rendered"
  Assert-Row "equation rendered by default" (!(Match-Node "^Markdown of this block$") -and
    $equation.h -gt 4) (Describe-Node $equation)
  Press-Node $equation double
  $source = Wait-Node "^Markdown of this block$" "Edit" 3800 -Focused
  Save-Frame "source"
  Assert-Row "double click replaces equation with focused Markdown source" ($source.focus -and
    !(Match-Node "^x\^2$" "Image")) (Describe-Node $source)
  Send-Key Esc 450
  $null = Wait-Node "^x\^2$" "Image" 1500 -Optional
  Save-Frame "restored"
  $back = Match-Node "^x\^2$" "Image"
  $source = Match-Node "^Markdown of this block$"
  $document = Match-Node "^Document text$"
  $restored = $null -ne $back -and $back.visible -and !$source -and $null -ne $document
  Assert-Row "Escape restores rendering" $restored @{
    equation=Describe-Node $back; source=Describe-Node $source; document=Describe-Node $document
    all_tasks=Describe-Node (Match-Node "^All tasks$") }
  # Escape can close the task. Preserve the mismatch instead of timing out on the next scroll.
  if (!$restored) { return }
  Press-Node $document down 500
  Save-Frame "footnote-container"
}

function Open-Reveal {
  Send-Key "Ctrl+Comma" 550
  $settings = Wait-Node "^Meeting$" "Button|ListItem|TabItem" 4500
  Press-Node $settings left 550
  $w = $Row.window
  for ($i=0; $i -lt 8; $i++) {
    Read-Tree
    $action = Match-Node "^Meeting actions$" "Button"
    if ($action -and $action.y -gt $w.y+40 -and $action.y+$action.h -lt $w.y+$w.height-25) { break }
    Point-At ($w.x+$w.width*0.65) ($w.y+$w.height*0.63) down "Meeting recovery" 380
  }
  Press-Node $action
  $show = Wait-Node "^Show in Drive$" "MenuItem|Button"
  return $show
}

function Test-DriveReveal {
  Go-Page Home
  $show = Open-Reveal
  Save-Frame "recording"
  Press-Node $show left 0
  $start = $Clock.ElapsedMilliseconds
  # Keep UIA out of the flash sequence. Sample the same on-screen row after it has settled.
  $samples = [Collections.Generic.List[object]]::new()
  for ($i=0; $i -lt 14 -and $Clock.ElapsedMilliseconds-$start -lt 1650; $i++) {
    Save-Frame "flash-$i" -PixelsOnly
    $samples.Add(@{ms=($Row.frames[-1].ms-$start); pixels=$script:Pixels})
    Start-Sleep -Milliseconds 55
  }
  $file = Wait-Node "^tide\.wav$" "Button" 5500
  Start-Sleep -Milliseconds 1250
  Save-Frame "settled"
  $ref = $script:Pixels.Region($file.x,$file.y,$file.w,$file.h,-1,0,0,10)[0]
  $values = @(foreach ($sample in $samples) {
    $n = $sample.pixels.Region($file.x,$file.y,$file.w,$file.h,-1,0,0,10)[0]
    @{ at_ms=$sample.ms; extra_color_pixels=($n-$ref) }
  })
  $samples.Clear()
  $peaks = @($values | Where-Object { $_.extra_color_pixels -gt $file.w*$file.h*0.18 })
  Assert-Row "target file visible with transient coloured highlight" ($file.visible -and $peaks.Count -gt 0) @{
    target=Describe-Node $file; settled_pixels=$ref; series=$values }
  Test-LeaveReveal
}

function Test-LeaveReveal {
  # Start a new navigation. Revealing from Drive itself can leave Settings above the same page.
  Go-Page Home
  $prompt = "^Type / for commands, @ for context$"
  $homeEdit = Wait-Node $prompt "^Edit$" 3000
  Assert-Row "second reveal starts on Home" (!(Match-Node "^tide\.wav$")) (Describe-Node $homeEdit) -Required
  $homeButton = Wait-Node "^Home$" "^Button$" 3000
  $show = Open-Reveal
  Press-Node $show left 0
  $start = $Clock.ElapsedMilliseconds
  # A UIA tree read can take over a second. Use the fixed rail coordinates until both clicks finish.
  Start-Sleep -Milliseconds 90
  Press-Node $homeButton left 0
  $elapsed = $Clock.ElapsedMilliseconds-$start
  Start-Sleep -Milliseconds 220
  Save-Frame "left"
  $missing = "not found|could not be found|couldn.t find|can.t find|file is missing"
  $unexpected = "^(tide\.wav|Close settings|Search settings|Show in Drive)$"
  $early = Match-Node $missing
  $earlyEdit = Match-Node $prompt "^Edit$"
  $earlyUnexpected = Match-Node $unexpected
  Start-Sleep -Milliseconds 2300
  Save-Frame "still-home"
  $late = Match-Node $missing
  $edit = Match-Node $prompt "^Edit$"
  $lateUnexpected = Match-Node $unexpected
  Assert-Row "quick return to Home without a visible missing-file notice or Drive focus" (
    $elapsed -lt 550 -and $null -ne $earlyEdit -and $null -ne $edit -and !$early -and !$late -and
    !$earlyUnexpected -and !$lateUnexpected) @{
      departure_ms=$elapsed; home=Describe-Node $homeButton; early_edit=Describe-Node $earlyEdit
      early_notice=Describe-Node $early; late_notice=Describe-Node $late
      early_unexpected=Describe-Node $earlyUnexpected; late_unexpected=Describe-Node $lateUnexpected
      edit=Describe-Node $edit; focused=Describe-Node (Match-Node ".*" "." -Focused) }
}

function Table-Cells {
  foreach ($node in $script:Nodes) {
    if ($node.name -match '^Row options 2 · Column options ([1-8])$') {
      [pscustomobject]@{ column=[int]$Matches[1]; x=$node.x; y=$node.y; width=$node.w; height=$node.h }
    }
  }
}

function Test-Table {
  Open-Document "berths.md"
  $table = Wait-Node "^Table$" "Table|DataGrid|Group|Custom"
  $first = Wait-Node "^Row options 2 · Column options 1$"
  Save-Frame "first"
  $startCells = @(Table-Cells)
  Press-Node $first
  $cells = @($startCells)
  for ($i=1; $i -le 7; $i++) {
    Send-Key Tab 195
    Read-Tree
    $cells += @(Table-Cells)
  }
  Start-Sleep -Milliseconds 460
  Save-Frame "last"
  $endCells = @(Table-Cells)
  $cells += $endCells
  $last = Match-Node "^Row options 2 · Column options 8$"
  $after = Match-Node "^Table$" "Table|DataGrid|Group|Custom"
  $columns = @($cells | Select-Object -ExpandProperty column -Unique)
  $stats = $cells | Measure-Object -Property width -Minimum -Maximum
  Assert-Row "at least five equally wide columns at least 144 DIP" ($columns.Count -ge 5 -and
    $stats.Maximum-$stats.Minimum -le 1 -and $stats.Minimum -ge [Math]::Floor(144*$Scale)) @{
    columns=$columns; min_width=$stats.Minimum; max_width=$stats.Maximum; dpi=$Row.window.dpi }
  # UIA reports the full cell, including the trailing inset beyond the table's clipping edge.
  $visible = if ($last -and $after) {
    [Math]::Max(0, [Math]::Min($last.x+$last.w, $after.x+$after.w) - [Math]::Max($last.x, $after.x))
  } else { 0 }
  $minimum = [Math]::Floor(120*$Scale)
  Assert-Row "Tab scrolls the last column into a stationary viewport" ($null -ne $last -and
    $null -ne $after -and $table.x -eq $after.x -and $table.w -eq $after.w -and
    $last.x -ge $table.x-1 -and $visible -ge $minimum -and $last.x+$last.w -le $Row.window.x+$Row.window.width -and
    $last.x -lt $first.x+7*$first.w-1) @{
    visible_width_px=$visible; required_width_px=$minimum; viewport=Describe-Node $after
    table=Describe-Node $table; before=$startCells; after=$endCells } -Required
  Type-Text "Harbor"
  Save-Frame "typed"
  $typed = Match-Node "^Row options 2 · Column options 8$"
  Send-Key "Ctrl+Z"
  Assert-Row "last column retains its geometry while typing" ($null -ne $typed -and
    $typed.x -eq $last.x -and $typed.w -eq $last.w) (Describe-Node $typed)
}

function Test-Code {
  Open-Task code
  $null = Wait-Node "^Copy code$" "Button"
  Save-Frame "chat"
  $chat = Match-Node "^Conversation$"
  $copy = @($script:Nodes | Where-Object { $_.visible -and $_.role -eq "Button" -and $_.name -eq "Copy code" } |
    Sort-Object y)
  Assert-Row "two separate fenced code blocks" ($copy.Count -eq 2) $copy.Count -Required
  for ($i=0; $i -lt 2; $i++) {
    $button = $copy[$i]
    $top = $button.y+$button.h
    $height = [Math]::Min(84*$Scale, $chat.y+$chat.h-$top)
    if (!$i) { $height = [Math]::Min($height, $copy[1].y-$top) }
    $sectors = $script:Pixels.Palette($chat.x, $top, ($button.x-$chat.x), $height, $true)
    Assert-Row "multiple ink hues below Copy code" ($sectors -ge 2) @{
      copy=Describe-Node $button; hue_sectors=$sectors; region=@($chat.x,$top,($button.x-$chat.x),$height) }
    [Windows.Forms.Clipboard]::SetText("no code")
    Press-Node $button
    $expected = @("def harbor_count(berths)", "fn beacon()")[$i]
    Assert-Row "copied the corresponding code" ([Windows.Forms.Clipboard]::GetText().Contains($expected)) $expected
  }
  Open-Document "sample.md"
  Save-Frame "document"
}

function Test-Math {
  Open-Task math
  $formula = '\frac{1}{2}+\frac{1}{3}=\frac{5}{6}'
  $block = Wait-Node ("^"+[regex]::Escape($formula)+"$") "Image"
  Save-Frame "equation"
  $bins = $script:Pixels.Palette($block.x,$block.y,$block.w,$block.h,$false)
  Assert-Row "display TeX has an image with painted pixels" ($bins -ge 3) @{
    formula=Describe-Node $block; colors=$bins }
  $wrong = Match-Node '19\.50|HOME|Ticket' "Image"
  Assert-Row "no equation image for price or shell code" (!$wrong) (Describe-Node $wrong)
  Copy-Reply @('$a^2+b^2=c^2$', $formula, 'Ticket $19.50', 'echo $HOME')
  Save-Frame "literal-dollars"
}

function Test-HtmlPreview {
  Open-Task docs
  $item = Find-DocumentButton "preview.html"
  $beforeReq = Read-Count "preview.html"
  Press-Node $item left 550
  $fetched = Wait-Request "preview.html" 5000 $beforeReq
  $afterReq = Read-Count "preview.html"
  Assert-Row "retrieved preview.html from the chat attachment" ($fetched -and $afterReq -gt $beforeReq) @{
    before=$beforeReq; after=$afterReq; button=(Describe-Node $item) } -Required
  $slot = Wait-Node "^file-preview-html:" "^Group$" 8000 -Optional
  $sourceFallback = Match-Node "^file-preview-html-source:"
  $offlineNotice = Match-Node "^file-preview-html-offline-notice$"
  Assert-Row "HTML preview mounted natively without source fallback or offline notice" (
    $null -ne $slot -and $slot.visible -and $slot.w -ge 80 -and $slot.h -ge 80 -and !$sourceFallback -and !$offlineNotice) @{
      slot=Describe-Node $slot; source_fallback=Describe-Node $sourceFallback; offline_notice=Describe-Node $offlineNotice } -Required

  # WebView2 CompositionController initialization and first paint happen asynchronously after the slot mounts.
  $paintEnd = $Clock.ElapsedMilliseconds + 12000
  do {
    $null = Read-Pixels
    $minPx = [Math]::Max(400, [int][Math]::Ceiling($slot.w * $slot.h * 0.15))
    $probe = $script:Pixels.Region($slot.x, $slot.y, $slot.w, $slot.h, 30, 136, 229, 12)
    if ($probe[0] -ge $minPx) { break }
    Start-Sleep -Milliseconds 300
    try {
      Read-Tree
      $latest = Match-Node "^file-preview-html:" "^Group$"
      if ($latest -and $latest.name -ceq $slot.name -and $latest.w -ge 80 -and $latest.h -ge 80) { $slot = $latest }
    } catch { }
  } while ($Clock.ElapsedMilliseconds -lt $paintEnd)

  Save-Frame "mounted"
  $mountedSlot = Match-Node "^file-preview-html:" "^Group$"
  $mountedSource = Match-Node "^file-preview-html-source:"
  $mountedOffline = Match-Node "^file-preview-html-offline-notice$"
  $bounds = if ($mountedSlot) { $script:Pixels.Region($mountedSlot.x, $mountedSlot.y, $mountedSlot.w, $mountedSlot.h, 30, 136, 229, 12) } else { @(0,0,0,0,0) }
  $minPx = if ($mountedSlot) { [Math]::Max(400, [int][Math]::Ceiling($mountedSlot.w * $mountedSlot.h * 0.15)) } else { 400 }
  Assert-Row "mounted frame keeps native HTML slot without source fallback or offline notice" (
    $null -ne $mountedSlot -and $mountedSlot.visible -and $mountedSlot.name -ceq $slot.name -and
    $mountedSlot.w -ge 80 -and $mountedSlot.h -ge 80 -and !$mountedSource -and !$mountedOffline) @{
      expected_slot=$slot.name; slot=Describe-Node $mountedSlot
      source_fallback=Describe-Node $mountedSource; offline_notice=Describe-Node $mountedOffline }
  Assert-Row "WebView2 painted offline HTML #1e88e5 pixels inside preview slot" ($null -ne $mountedSlot -and $bounds[0] -ge $minPx) @{
    matched_pixels=$bounds[0]; min_pixels=$minPx; box=$bounds[1..4]; rgb=@(30,136,229); slot=Describe-Node $mountedSlot }
  $boxNode = if ($mountedSlot) { $mountedSlot } else { $slot }
  $mountedBox = @{ x = $boxNode.x; y = $boxNode.y; w = $boxNode.w; h = $boxNode.h; px = $bounds[0] }

  # Hover the preview.html tab to reveal its close button; never credit collapsing the right sidebar as closing the tab.
  $tab = Match-Node "^preview\.html$" "Tab|RadioItem|RadioButton|Button"
  if ($tab) { Press-Node $tab move 200 }
  $closeBtn = Wait-Node "^Close preview\.html$" "^Button$" 3000 -Optional
  if (!$closeBtn) {
    $toggle = Match-Node "^Toggle right sidebar$" "^Button$"
    if ($toggle) { try { Press-Node $toggle left 300 } catch { } }
    Assert-Row "close button available for preview.html tab" $false @{
      tab=Describe-Node $tab; fallback_cleanup_toggled=([bool]$toggle) } -Required
  }
  Assert-Row "close button available for preview.html tab" $true (Describe-Node $closeBtn)
  Press-Node $closeBtn left 600
  $maxResidual = [Math]::Max(20, [int][Math]::Floor($mountedBox.w * $mountedBox.h * 0.01))
  $closeEnd = $Clock.ElapsedMilliseconds + 4000
  do {
    try { Read-Tree } catch { }
    $null = Read-Pixels
    $rem = $script:Pixels.Region($mountedBox.x, $mountedBox.y, $mountedBox.w, $mountedBox.h, 30, 136, 229, 12)
    $pixelsCleared = $rem[0] -le $maxResidual -and ($mountedBox.px -le 0 -or $rem[0] -lt ($mountedBox.px * 0.1))
    $leftSlot = Match-Node "^file-preview-html:"
    $leftSource = Match-Node "^file-preview-html-source:"
    $leftTab = Match-Node "^preview\.html$" "Tab|TabItem|RadioItem|RadioButton|Button"
    $leftClose = Match-Node "^Close preview\.html$" "^Button$"
    $leftOffline = Match-Node "^file-preview-html-offline-notice$"
    $chat = Match-Node "^Conversation$"
    if (!$leftSlot -and !$leftSource -and !$leftTab -and !$leftClose -and !$leftOffline -and
        $pixelsCleared -and $null -ne $chat -and $chat.visible -and $chat.w -gt 0 -and $chat.h -gt 0) { break }
    Start-Sleep -Milliseconds 170
  } while ($Clock.ElapsedMilliseconds -lt $closeEnd)

  Focus-Window
  Save-Frame "closed"
  $leftSlot = Match-Node "^file-preview-html:"
  $leftSource = Match-Node "^file-preview-html-source:"
  $leftTab = Match-Node "^preview\.html$" "Tab|TabItem|RadioItem|RadioButton|Button"
  $leftClose = Match-Node "^Close preview\.html$" "^Button$"
  $leftOffline = Match-Node "^file-preview-html-offline-notice$"
  $afterClose = $script:Pixels.Region($mountedBox.x, $mountedBox.y, $mountedBox.w, $mountedBox.h, 30, 136, 229, 12)
  $cleared = $afterClose[0] -le $maxResidual -and ($mountedBox.px -le 0 -or $afterClose[0] -lt ($mountedBox.px * 0.1))
  $chat = Match-Node "^Conversation$"
  Assert-Row "HTML preview dismissed cleanly with old slot pixels cleared and responsive conversation" (
    !$leftSlot -and !$leftSource -and !$leftTab -and !$leftClose -and !$leftOffline -and
    $cleared -and $null -ne $chat -and $chat.visible -and $chat.w -gt 0 -and $chat.h -gt 0) @{
      slot=Describe-Node $leftSlot; source=Describe-Node $leftSource
      tab=Describe-Node $leftTab; close_button=Describe-Node $leftClose
      offline_notice=Describe-Node $leftOffline
      residual_pixels=$afterClose[0]; max_residual=$maxResidual; mounted_pixels=$mountedBox.px
      mounted_box=$mountedBox; chat=Describe-Node $chat }
}

function Invoke-WinVmCases {
  Invoke-Observation "9032" 46 "Check focus rings, other menu shortcuts and tab switching." { Test-MenuKeys }
  Invoke-Observation "9119" 55 "Check keyboard focus ring and pointer dismissal visually." { Test-ContextMenu }
  Invoke-Observation "9166" 54 "Check heading occlusion, low triggers and hover on scroll arrows." { Test-SwitchModel }
  Invoke-Observation "9053" 50 "Check text baselines, borders, remaining chip variants and other DPIs." { Test-Chips }
  Invoke-Observation "9071" 92 "Compare message and preview edges. Composer and Feed still need review." { Test-Pictures }
  Invoke-Observation "9079" 39 "Inspect both callouts, table and bubble break below URL. Static reply only. Nested, screen cards and streaming remain." { Test-Markdown }
  Invoke-Observation "9002" 51 "Inspect HTML, container and footnote. Source toggle exercised on the equation." { Test-KeptBlocks }
  Invoke-Observation "9105" 56 "Inspect both pulses and timing, grid and off-screen scroll. Local recording fixture only." { Test-DriveReveal }
  Invoke-Observation "9110" 53 "Check glyph stability, persistence, read-only and diff views." { Test-Table }
  Invoke-Observation "9126" 55 "Inspect Python and Rust syntax and document preview. Other languages and performance remain." { Test-Code }
  Invoke-Observation "9156" 34 "Inspect inline layout, equation clarity and literal dollars. Links, devices and streaming remain." { Test-Math }
  Invoke-Observation "webview2" 45 "Inspect offline WebView2 HTML preview mount, #1e88e5 render and clean tab dismissal." { Test-HtmlPreview }
}
