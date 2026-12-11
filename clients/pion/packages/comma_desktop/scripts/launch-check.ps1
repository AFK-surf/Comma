# How a launch counts (analytics_launch.pion) on real Windows, through the app itself (`--observe-launch`): the
# Electron app's record read, this app's written, a write that fails counting nothing, and the Electron app's userData
# never changed. Where Node and this app could answer differently on Windows (a link, a path through a file), the
# answer is the one Node gives on the same path here (the Electron app's `fs.access` and `fs.readFile`).
#
#   pwsh -NoProfile -File launch-check.ps1 -Exe <comma_desktop.exe>
param([Parameter(Mandatory = $true)][string]$Exe)
$ErrorActionPreference = "Stop"
$root = Join-Path ([IO.Path]::GetTempPath()) ("comma-launch-" + [Guid]::NewGuid().ToString("N"))
$failed = 0

function Observe([string]$new, [string]$old, [string]$version) {
  $out = & $Exe --observe-launch $new $old $version 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) { return "exit $LASTEXITCODE`: $out" }
  return ($out -split "`n" | Where-Object { $_ -like "launch: *" } | Select-Object -First 1).Trim()
}

# (every entry under a directory, a link not followed: its name, kind, time and bytes' hash)
function Snapshot([string]$dir) {
  if (-not (Test-Path -LiteralPath $dir)) { return "<none>" }
  $item = Get-Item -LiteralPath $dir -Force
  if (-not $item.PSIsContainer) { return "file|" + $item.LastWriteTimeUtc.Ticks + "|" + (Get-FileHash -LiteralPath $dir).Hash }
  (Get-ChildItem -LiteralPath $dir -Force -Recurse | Sort-Object FullName | ForEach-Object {
    $h = if ($_.PSIsContainer -or $_.LinkType) { "" } else { (Get-FileHash -LiteralPath $_.FullName).Hash }
    "$($_.FullName)|$($_.LinkType)|$($_.Target)|$($_.LastWriteTimeUtc.Ticks)|$h"
  }) -join "`n"
}

function Check([string]$name, [string]$got, [string]$want) {
  if ($got -eq $want) { Write-Output "launch-check: $name`: $got" }
  else { Write-Output "launch-check: FAILED: $name`: got '$got', want '$want'"; $script:failed = 1 }
}

# (what Node says of a path: "ok" or its error code)
function NodeSays([string]$op, [string]$path) {
  $js = "try { require('fs').$op(process.argv[1]); console.log('ok') } catch (e) { console.log(e.code) }"
  return (& node -e $js $path | Out-String).Trim()
}

function Case([string]$tag) {
  $c = Join-Path $root $tag
  New-Item -ItemType Directory -Force -Path (Join-Path $c "electron") | Out-Null
  return @{ new = (Join-Path $c "pion"); old = (Join-Path $c "electron"); dir = $c }
}

$record = '{"appVersion":"1.0.0"}'

# 1. The Electron app's record of this version: read, returning; this app's written; the Electron app's the same.
$c = Case "legacy-record"
Set-Content -LiteralPath (Join-Path $c.old "analytics-launch.json") -Value $record -NoNewline
Set-Content -LiteralPath (Join-Path $c.old "app-preferences.json") -Value "{}" -NoNewline
$before = Snapshot $c.old
Check "the Electron app's record" (Observe $c.new $c.old "1.0.0") "launch: returning"
Check "this app's record written" (Get-Content -LiteralPath (Join-Path $c.new "analytics-launch.json") -Raw) $record
Check "the Electron app's userData unchanged" (Snapshot $c.old) $before
Check "then this app's record read" (Observe $c.new $c.old "1.1.0") "launch: version_changed"

# 2. No record, the Electron app's earlier data: existing_profile, written to this app's directory only.
$c = Case "legacy-data"
New-Item -ItemType Directory -Force -Path (Join-Path $c.old "core") | Out-Null
$before = Snapshot $c.old
Check "earlier data" (Observe $c.new $c.old "1.0.0") "launch: existing_profile"
Check "recorded" (Get-Content -LiteralPath (Join-Path $c.new "analytics-launch.json") -Raw) $record
Check "the Electron app's userData unchanged" (Snapshot $c.old) $before

# 3. This app's directory cannot be made (a file stands where it goes): nothing counted, the file left.
$c = Case "write-fails"
Set-Content -LiteralPath $c.new -Value "not a directory" -NoNewline
$before = Snapshot $c.new
Check "a record that cannot be written" (Observe $c.new $c.old "1.0.0") "launch: none"
Check "the file in the way unchanged" (Snapshot $c.new) $before

# 4. Where the Electron app's userData would be a file stands: as Node reads and asks a path through it here.
$c = Case "old-is-file"
$file = Join-Path $c.dir "electron-file"
Set-Content -LiteralPath $file -Value "a file" -NoNewline
$read = NodeSays "readFileSync" (Join-Path $file "analytics-launch.json")
$asked = NodeSays "accessSync" (Join-Path $file "core")
$want = if ($read -ne "ENOENT") { "launch: none" } elseif ($asked -eq "ENOENT") { "launch: new_profile" } elseif ($asked -eq "ok") { "launch: existing_profile" } else { "launch: none" }
$before = Snapshot $file
Check "userData a file (Node: read $read, access $asked)" (Observe $c.new $file "1.0.0") $want
Check "the file unchanged" (Snapshot $file) $before

# 5. Links (made where this session may make them): the record through a link; a dangling `core` as Node asks it.
$c = Case "links"
$elsewhere = Join-Path $c.dir "elsewhere"
New-Item -ItemType Directory -Force -Path $elsewhere | Out-Null
Set-Content -LiteralPath (Join-Path $elsewhere "launch.json") -Value $record -NoNewline
$linked = $true
try { New-Item -ItemType SymbolicLink -Path (Join-Path $c.old "analytics-launch.json") -Target (Join-Path $elsewhere "launch.json") | Out-Null }
catch { $linked = $false; Write-Output "launch-check: links not tried: this session may not make one ($($_.Exception.Message))" }
if ($linked) {
  $before = Snapshot $c.old
  $targetBefore = Snapshot $elsewhere
  Check "the record through a link" (Observe $c.new $c.old "1.0.0") "launch: returning"
  Check "the link unchanged" (Snapshot $c.old) $before
  Check "its target unchanged" (Snapshot $elsewhere) $targetBefore
  $d = Case "dangling"
  New-Item -ItemType SymbolicLink -Path (Join-Path $d.old "core") -Target (Join-Path $d.dir "nowhere") | Out-Null
  $asked = NodeSays "accessSync" (Join-Path $d.old "core")
  $want = if ($asked -eq "ENOENT") { "launch: new_profile" } elseif ($asked -eq "ok") { "launch: existing_profile" } else { "launch: none" }
  Check "a dangling core (Node: access $asked)" (Observe $d.new $d.old "1.0.0") $want
}

Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
if ($failed) { exit 1 }
Write-Output "launch-check: all held"
