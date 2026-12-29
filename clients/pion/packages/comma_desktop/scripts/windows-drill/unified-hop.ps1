# The hop from the bridge build to Invar's updater (twohop.ps1 -Unified, scenario unified): dot-sourced by twohop.ps1.
# Hop 1 brings the transition package and hop 2 the fix, the bridge build, both through Velopack as in any twohop. The
# bridge then takes the third package's archive (its artifact's unified\) from the signed feed, on the same loopback route:
#   U1 no manifest there (404): the check goes on through Velopack's feed, and the install is marked as Invar's fixed layout
#   U2 a manifest another key signed: refused, and Velopack's feed is not asked in its stead
#   U3 the real one: downloaded, put in current\ by the app's own "Restart now" button, tried and kept; what Velopack has
#      in the root stays, and the data folder, the vault, the device, Drive and the shortcuts are as before
#   U4 a newer build whose program ends at once: tried, taken back, the build of U3 running again
# The real signing key is no drill's: unified_drill.py puts a key made for this run in the two packages' build.json, and
# nothing else in them is changed. Its private half is in this process's environment only and is never printed.
# Uses twohop.ps1's names, hop2-faults.ps1's (Hop2-Json, Hop2-Shot) and restart-now.ps1's (Restart-FindButton).
$UnifiedMark = ".updater-fixed-layout"
$UnifiedManifest = "latest-windows-x64.json"
$script:UnifiedDone = $false

# The seed of a throwaway key in the environment as $Name; its public half.
function Unified-Key([string]$Name) {
  $seed = [byte[]]::new(32)
  [System.Security.Cryptography.RandomNumberGenerator]::Fill($seed)
  [Environment]::SetEnvironmentVariable($Name, [Convert]::ToBase64String($seed), "Process")
  $r = Run-Bounded "U0-key-$Name" $UnifiedHelper @("sign-manifest", "--print-pubkey", "--seed-env", $Name) 30
  $k = if ($r.Code -eq 0) { "$(($r.Out | ConvertFrom-Json).public_key)" } else { "" }
  if ($k -cnotmatch '^[A-Za-z0-9+/]{43}=$') { throw "no public key from the helper (exit $($r.Code)): $($r.Err)" }
  $k
}
function Unified-Python([string]$Name, [string[]]$Arguments) {
  $r = Run-Bounded $Name "python" (@((Join-Path $PSScriptRoot "unified_drill.py")) + $Arguments) 300
  if ($r.Code -ne 0) { throw "$($Name): $($r.Err)" }
  $r.Out
}
# An archive of the third package under this run's key, and its manifest signed by the seed in $Seed.
function Unified-Release([string]$Name, [string]$Seed, [string[]]$More = @()) {
  $dir = Join-Path $UnifiedWork $Name
  $p = Unified-Python "U0-archive-$Name" (@("archive", $UnifiedArchive, $dir, $UnifiedKey, "comma-desktop-windows-x64", "$Channel-inherit") + $More) | ConvertFrom-Json
  $m = Join-Path $dir $UnifiedManifest
  $r = Run-Bounded "U0-sign-$Name" $UnifiedHelper @("sign-manifest", "--seed-env", $Seed, "--in", (Join-Path $dir "payload.json"), "--out", $m) 60
  if ($r.Code -ne 0) { throw "the manifest of $Name is not signed (exit $($r.Code)): $($r.Err)" }
  [pscustomobject]@{ archive = (Join-Path $dir $p.file); manifest = $m; file = "$($p.file)"; version = "$($p.version)"; build = [long]$p.build }
}
# Before anything is installed: the key, the bridge under it (its folder, in $Fix's place) and the archives.
function Unified-Prepare([string]$FixDir, [string]$ThirdDir) {
  $script:UnifiedWork = Join-Path $Work "unified"
  New-Item -ItemType Directory -Force -Path $UnifiedWork | Out-Null
  $dir = Join-Path $ThirdDir "unified"
  $script:UnifiedArchive = Join-Path $dir (Get-Content -Raw -LiteralPath (Join-Path $dir "build.json") | ConvertFrom-Json).file
  $script:UnifiedHelper = Join-Path $UnifiedWork "invar-updater.exe"
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $z = [System.IO.Compression.ZipFile]::OpenRead($UnifiedArchive)
  try { [System.IO.Compression.ZipFileExtensions]::ExtractToFile($z.GetEntry("invar-updater.exe"), $UnifiedHelper, $true) } finally { $z.Dispose() }
  $script:UnifiedKey = Unified-Key "COMMA_DRILL_SEED"
  $null = Unified-Key "COMMA_DRILL_OTHER_SEED"
  $out = Join-Path $UnifiedWork "bridge"
  $null = Unified-Python "U0-rekey" @("rekey", $FixDir, $out, $UnifiedKey)
  $script:UnifiedNext = Unified-Release "next" "COMMA_DRILL_SEED"
  $script:UnifiedForged = Unified-Release "forged" "COMMA_DRILL_OTHER_SEED"
  $script:UnifiedBroken = Unified-Release "broken" "COMMA_DRILL_SEED" @("--build", "$($UnifiedNext.build + 1)", "--program", "$ExeName=$(Join-Path $env:SystemRoot 'System32\whoami.exe')")
  # (the app and the helper it starts never see them)
  foreach ($n in @("COMMA_DRILL_SEED", "COMMA_DRILL_OTHER_SEED")) { [Environment]::SetEnvironmentVariable($n, $null, "Process") }
  $out
}
function Unified-Serve($Release) {
  Copy-Item -LiteralPath $Release.archive -Destination $Hop2 -Force
  Copy-Item -LiteralPath $Release.manifest -Destination (Join-Path $Hop2 $UnifiedManifest) -Force
}
function Unified-Log([string]$Name) { $f = Join-Path $PionData "host\updater\$Name"; if (Test-Path -LiteralPath $f) { @((Read-Shared $f) -split "`r?`n" | Where-Object { $_ }) } else { @() } }
# The app ended and started again by a person's shortcut; its main process, once running.json names it.
function Unified-Start([string]$Version) {
  foreach ($p in @(Hop2-AppProcs)) { Stop-Process -Id $p.pid -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 2
  $script:LogMark = @(Log-Lines).Count
  $null = Start-Process -FilePath (Join-Path $InstallRoot $ExeName) -PassThru
  $run = Running-Of $Version 120
  if (-not $run -or "$($run.sqVersion)" -cne $Version) { throw "$Version does not run: $($run | ConvertTo-Json -Compress)" }
  $run
}
function Unified-Asked([string]$Name) { "https GET $Prefix$InheritPath/$Name " }
function Unified-Count([string]$Name) { @(Log-Lines | Select-Object -Skip $script:LogMark | Where-Object { $_ -cmatch [regex]::Escape((Unified-Asked $Name)) }).Count }
function Unified-Press([string]$Step, [int]$AppPid) {
  $found = Restart-FindButton $AppPid
  $null = Hop2-Shot "unified-$Step"
  Verdict $Step "the running app offers the update, its button '$($found.words -join "' or '")' on screen" ([bool]$found.button) "$($found.said); host-update.log: $(@(Unified-Log 'host-update.log' | Select-Object -Last 3) -join ' | ')"
  if (-not $found.button) { throw "$($Step): no button to press" }
  Restart-Invoke $found.button
}
function Unified-Root() {
  # (packages\ is not among them: the bridge's own Velopack checks write there)
  @(foreach ($n in @("Update.exe", $ExeName)) { $f = Join-Path $InstallRoot $n; "$n $(if (Test-Path -LiteralPath $f) { (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash } else { 'none' })" }) -join "; "
}

function Invoke-UnifiedHop() {
  $Hops["hop3"] = [ordered]@{ run = "third"; version = $UnifiedNext.version; address = "its own https address, unchanged (Invar's signed feed)"; before = (Sq-Version); after = ""; applied = $false }
  Restart-Types
  $bridge = $FixPkg.version

  Section "U1. no manifest in the signed feed"
  $null = Unified-Start $bridge
  Verdict "U1" "the bridge asks the signed feed and gets 404" (Wait-Log ([regex]::Escape("$(Unified-Asked $UnifiedManifest)404")) 90)
  Verdict "U1" "the check then goes on through Velopack's feed" (Wait-Log ([regex]::Escape("$(Unified-Asked $FeedFile)200")) 60)
  $mark = Get-Item -LiteralPath (Join-Path $InstallRoot $UnifiedMark) -Force -ErrorAction SilentlyContinue
  Verdict "U1" "the install is marked as Invar's fixed layout: $UnifiedMark in its root, a plain empty file" ($mark -and -not $mark.PSIsContainer -and $mark.Length -eq 0 -and -not ($mark.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) "$(if ($mark) { "$($mark.Length) bytes, $($mark.Attributes)" } else { 'none' })"

  Section "U2. a manifest another key signed"
  Unified-Serve $UnifiedForged
  $null = Unified-Start $bridge
  Verdict "U2" "the bridge reads the manifest" (Wait-Log ([regex]::Escape("$(Unified-Asked $UnifiedManifest)200")) 90)
  Start-Sleep -Seconds 30
  Verdict "U2" "it takes nothing from it, and does not ask Velopack's feed in its stead" ((Unified-Count $UnifiedForged.file) -eq 0 -and (Unified-Count $FeedFile) -eq 0 -and (Sq-Version) -ceq $bridge) "archive asked $(Unified-Count $UnifiedForged.file) time(s), Velopack's feed $(Unified-Count $FeedFile), sq.version '$(Sq-Version)'"

  Section "U3. the next build from the signed feed"
  $root = Unified-Root
  Unified-Serve $UnifiedNext
  $run = Unified-Start $bridge
  Verdict "U3" "the bridge downloads the archive the manifest names" (Wait-Log ([regex]::Escape("$(Unified-Asked $UnifiedNext.file)200")) 300)
  Unified-Press "U3" $run.pid
  $at = Get-Date
  $Hops.hop3.applied = Wait-Sq $UnifiedNext.version 180
  $Hops.hop3.after = Sq-Version
  $new = Running-Of $UnifiedNext.version 120
  Verdict "U3" "current\ holds $($UnifiedNext.version) and runs, with the same data folder (running.json)" ($Hops.hop3.applied -and $new -and "$($new.sqVersion)" -ceq $UnifiedNext.version -and "$($new.exe)" -ieq (Join-Path $InstallRoot "current\$ExeName")) $(if ($new) { $new | ConvertTo-Json -Compress } else { "sq.version '$(Sq-Version)'" })
  $kept = "committed healthy build=$($UnifiedNext.build)"
  $until = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $until -and -not @(Unified-Log "updater.log" | Where-Object { $_.Contains($kept) }).Count) { Start-Sleep -Seconds 1 }
  Verdict "U3" "Invar's updater tried it and keeps it" (@(Unified-Log "updater.log" | Where-Object { $_.Contains($kept) }).Count -gt 0) (@(Unified-Log "updater.log" | Select-Object -Last 4) -join " | ")
  $lkg = Join-Path $InstallRoot "lkg\sq.version"
  $lkgV = if (Test-Path -LiteralPath $lkg) { ([xml](Get-Content -Raw -LiteralPath $lkg)).package.metadata.version } else { "" }
  Verdict "U3" "the bridge is kept in lkg\" ($lkgV -ceq $bridge) "'$lkgV'"
  Verdict "U3" "Velopack's programs in the install's root are as before" ((Unified-Root) -ceq $root) (Unified-Root)
  Verdict "U3" "the vault still opens and holds the account" (Vault-Holds)
  Check-Device "U3"
  Check-Drive "U3"
  Check-Shortcuts "U3"
  Check-Station "U3" $at

  Section "U4. a newer build that does not run"
  Unified-Serve $UnifiedBroken
  $run = Unified-Start $UnifiedNext.version
  Verdict "U4" "the build of U3 downloads it" (Wait-Log ([regex]::Escape("$(Unified-Asked $UnifiedBroken.file)200")) 300)
  Unified-Press "U4" $run.pid
  $back = "back to build=$($UnifiedNext.build)"
  $until = (Get-Date).AddSeconds(180)
  while ((Get-Date) -lt $until -and -not @(Unified-Log "updater.log" | Where-Object { $_.Contains($back) }).Count) { Start-Sleep -Seconds 1 }
  Verdict "U4" "Invar's updater tried it and took it back" (@(Unified-Log "updater.log" | Where-Object { $_.Contains($back) -and $_.Contains("trial failed") }).Count -gt 0) (@(Unified-Log "updater.log" | Select-Object -Last 4) -join " | ")
  $again = $null; $until = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $until) {
    $again = Running-Of $UnifiedNext.version 5
    if ($again -and $again.pid -ne $run.pid -and "$($again.sqVersion)" -ceq $UnifiedNext.version) { break }
    $again = $null
  }
  Verdict "U4" "$($UnifiedNext.version) runs again by itself, in a new process" ([bool]$again -and (Sq-Version) -ceq $UnifiedNext.version) $(if ($again) { $again | ConvertTo-Json -Compress } else { "sq.version '$(Sq-Version)'" })
  Verdict "U4" "the vault still opens and holds the account" (Vault-Holds)
  $script:UnifiedDone = $Hops.hop3.applied -and [bool]$again
}
