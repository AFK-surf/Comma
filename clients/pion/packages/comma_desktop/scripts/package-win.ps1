# Packs comma_desktop for Windows x86_64 with Comma's fonts, the channel's app icon and the build's identity: a portable
# `.zip` and an NSIS installer (`Comma-windows-x86_64-Setup.exe`, per user, no administrator) that is also what the
# app's updater runs (`--updated /S [--force-run]`: Invar's win_update.h; a release names it
# `<Comma|Comma-Staging>-<code>-x64-win.exe`). Prints the DLLs the program imports and the sizes.
#
#   pwsh clients/pion/packages/comma_desktop/scripts/package-win.ps1 -OutDir <dir> [-Channel staging|prod]
#     [-Version <version>] [-VersionCode <n>] [-Exe <comma_desktop.exe>] [-FontDir <dir>]
#
# -Channel (COMMA_CHANNEL, default staging): the app's name, identity (MBUI_APP_ID), link scheme, icon
# (clients/apps/electron/build/icons/<channel>), install folder and release feed: a staging build and a production
# build are two apps side by side. -VersionCode (COMMA_VERSION_CODE, default 1): the build number the host updates by
# (MBUI_BUILD in the program's settings). -Version (COMMA_VERSION, default 0.1.<code>): the version people see.
# COMMA_FEED_BASE: the release feeds' public base URL (src/release.pion), written to `resources\build.json`.
#
# Without -Exe it builds the program first: `pionc build --release` with PIONC set, pionc driving clang for
# x86_64-pc-windows-msvc (CC = LLVM clang.exe, PION_WIN_ABI=msvc, the Visual Studio environment; Invar's host needs the
# WebView2 SDK in its checkout: .github/workflows/comma-pion-windows.yml shows the whole setup). The icon and the host's
# settings are resources of the program (assets/comma.rc, assets/mbui.env): for the build they are written for the
# channel and the build number, and put back as they were after. A program given with -Exe keeps the identity it was
# built with (the committed assets'): only a build made here is a release. The fonts are
# clients/packages/ui/src/fonts' Inter and Geist Mono, made TrueType here (python with fontTools and brotli) unless
# -FontDir holds them (InterVariable.ttf, GeistMono-Variable.ttf), with their licence; they go to `resources\fonts`
# beside the program, where it looks first (src/main.pion `use_fonts`). makensis comes from PATH or NSIS's default
# install folder.
param(
  [Parameter(Mandatory = $true)][string]$OutDir,
  [string]$Exe = "",
  [string]$FontDir = "",
  [string]$Channel = "",
  [string]$Version = "",
  [string]$VersionCode = "",
  [switch]$RawSetup
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Here = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Clients = (Resolve-Path (Join-Path $Here "../../..")).Path
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
if (-not $Channel) { $Channel = if ($env:COMMA_CHANNEL) { $env:COMMA_CHANNEL } else { "staging" } }
if (-not $VersionCode) { $VersionCode = if ($env:COMMA_VERSION_CODE) { $env:COMMA_VERSION_CODE } else { "1" } }
if ($VersionCode -notmatch '^[1-9][0-9]{0,8}$') { throw "package-win: -VersionCode must be a whole number from 1 (got '$VersionCode')" }
if (-not $Version) { $Version = if ($env:COMMA_VERSION) { $env:COMMA_VERSION } else { "0.1.$VersionCode" } }
# (written into the program's settings, the installer and the feed: three numbers and an optional suffix, nothing else)
if ($Version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$') { throw "package-win: -Version must be <major>.<minor>.<patch>[-<suffix>] (got '$Version')" }
switch ($Channel) {
  "staging" { $AppName = "Comma Staging"; $AppId = "surf.comma.desktop.pion.staging"; $Scheme = "comma-staging"; $InstallName = "Comma Pion Staging"; $UninstallKey = "CommaPionStaging" }
  "prod" { $AppName = "Comma"; $AppId = "surf.comma.desktop.pion"; $Scheme = "comma"; $InstallName = "Comma Pion"; $UninstallKey = "CommaPion" }
  default { throw "package-win: -Channel must be staging or prod (got '$Channel')" }
}
# NSIS's VIProductVersion takes four numbers: the version's leading numbers, the build number last.
$NumericVersion = (($Version -split '[^0-9]+' | Where-Object { $_ -ne "" } | Select-Object -First 3) + @("0", "0", "0") | Select-Object -First 3) -join "."
$Utf8 = New-Object System.Text.UTF8Encoding($false)
# The Electron installer this replaces (Comma-1.0.23-staging.5517-Setup.exe), in MiB.
$ElectronSetupMiB = 271.0

function Invoke-Checked([string]$File, [string[]]$Arguments) {
  & $File @Arguments
  if ($LASTEXITCODE -ne 0) { throw "$File $($Arguments -join ' ') exited with $LASTEXITCODE" }
}
function SizeOf([string]$Path) { (Get-Item -LiteralPath $Path).Length }
function Find-Tool([string]$Name, [string[]]$Candidates) {
  $c = Get-Command $Name -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  foreach ($p in $Candidates) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  return ""
}

# The program: built here, or the one given.
$Unstripped = Join-Path $OutDir "comma_desktop.unstripped.exe"
if ($Exe) {
  Copy-Item -LiteralPath $Exe -Destination $Unstripped -Force
} else {
  if (-not $env:PIONC) { throw "package-win: set PIONC to pionc2.exe, or pass -Exe" }
  # The program's resources for this channel and build (assets/comma.rc, assets/mbui.env), put back after the build.
  $RcFile = Join-Path $Here "assets/comma.rc"
  $EnvFile = Join-Path $Here "assets/mbui.env"
  $RcWas = [System.IO.File]::ReadAllText($RcFile)
  $EnvWas = [System.IO.File]::ReadAllText($EnvFile)
  try {
    [System.IO.File]::WriteAllText($RcFile, ($RcWas -replace 'icons/prod/icon\.ico', "icons/$Channel/icon.ico"), $Utf8)
    $Settings = @($EnvWas -split "`r?`n" | Where-Object { $_ -ne "" -and $_ -notmatch '^(MBUI_APP_ID|MBUI_APP_NAME|MBUI_SCHEMES|MBUI_BUILD|MBUI_SHADERS)=' }) +
      @("MBUI_APP_ID=$AppId", "MBUI_APP_NAME=$AppName", "MBUI_SCHEMES=$Scheme", "MBUI_BUILD=$VersionCode",
        "MBUI_SHADERS=%LOCALAPPDATA%\$InstallName\shaders")
    [System.IO.File]::WriteAllText($EnvFile, (($Settings -join "`n") + "`n"), $Utf8)
    Invoke-Checked $env:PIONC @("build", "--release", "-o", ($Unstripped -replace '\\', '/'), ($Here -replace '\\', '/'))
  } finally {
    [System.IO.File]::WriteAllText($RcFile, $RcWas, $Utf8)
    [System.IO.File]::WriteAllText($EnvFile, $EnvWas, $Utf8)
  }
}
$Program = Join-Path $OutDir "comma_desktop.exe"
Copy-Item -LiteralPath $Unstripped -Destination $Program -Force
$Strip = Find-Tool "llvm-strip" @("C:\Program Files\LLVM\bin\llvm-strip.exe")
if ($Strip) { Invoke-Checked $Strip @("--strip-all", $Program) } else { Write-Host "package-win: no llvm-strip, the program is kept as built" }

# Comma's fonts as TrueType, and their licence.
$Fonts = Join-Path $OutDir "fonts"
New-Item -ItemType Directory -Force -Path $Fonts | Out-Null
foreach ($n in @("InterVariable", "GeistMono-Variable")) {
  $ttf = Join-Path $Fonts "$n.ttf"
  if ($FontDir -and (Test-Path -LiteralPath (Join-Path $FontDir "$n.ttf"))) {
    Copy-Item -LiteralPath (Join-Path $FontDir "$n.ttf") -Destination $ttf -Force
  } elseif (-not (Test-Path -LiteralPath $ttf)) {
    $py = Find-Tool "python" @()
    if (-not $py) { $py = Find-Tool "python3" @() }
    Invoke-Checked $py @("-c", "import sys; from fontTools.ttLib import TTFont; f=TTFont(sys.argv[1]); f.flavor=None; f.save(sys.argv[2])",
      (Join-Path $Clients "packages/ui/src/fonts/$n.woff2"), $ttf)
  }
}
Copy-Item -LiteralPath (Join-Path $Clients "packages/ui/src/fonts/LICENSE.txt") -Destination (Join-Path $Fonts "LICENSE.txt") -Force
# (the installer's icon is the program's: a program given with -Exe carries the committed assets' prod icon)
$Icon = Join-Path $Clients "apps/electron/build/icons/$(if ($Exe) { "prod" } else { $Channel })/icon.ico"

# The build's identity (src/release.pion), beside the fonts.
$BuildJson = Join-Path $OutDir "build.json"
$Build = [ordered]@{ version = $Version; versionCode = [int]$VersionCode; channel = $Channel; feedBase = $(if ($env:COMMA_FEED_BASE) { $env:COMMA_FEED_BASE } else { "" }) }
[System.IO.File]::WriteAllText($BuildJson, (($Build | ConvertTo-Json) + "`n"), $Utf8)

# The portable folder and its zip.
$Name = "Comma-windows-x86_64"
$Pkg = Join-Path $OutDir $Name
if (Test-Path -LiteralPath $Pkg) { Remove-Item -Recurse -Force -LiteralPath $Pkg }
New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources") | Out-Null
Copy-Item -LiteralPath $Program -Destination (Join-Path $Pkg "Comma.exe")
Copy-Item -Recurse -LiteralPath $Fonts -Destination (Join-Path $Pkg "resources/fonts")
# (the notification and request sounds: notificationSound.ts, played by src/desk.pion)
New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources/sounds") | Out-Null
foreach ($n in @("notification", "request")) {
  Copy-Item -LiteralPath (Join-Path $Clients "packages/app/src/components/notifications/assets/$n.wav") -Destination (Join-Path $Pkg "resources/sounds/$n.wav")
}
# The onboarding's intro and click (OnboardingSound.tsx), the Electron app's Opus files made 48 kHz stereo 16-bit WAV,
# played by src/onboarding_window.pion through the host's stream audio. Fail fast if ffmpeg or the source assets are
# missing so a Windows package is never shipped silently without onboarding audio.
$Ffmpeg = Find-Tool "ffmpeg" @()
if (-not $Ffmpeg) {
  $py = Find-Tool "python" @()
  if (-not $py) { $py = Find-Tool "python3" @() }
  if ($py) {
    $cand = (& $py -c "import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())" 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -eq 0 -and $cand -and (Test-Path -LiteralPath $cand.Trim())) {
      $Ffmpeg = $cand.Trim()
    }
  }
}
if (-not $Ffmpeg) {
  throw "package-win: ffmpeg not found (install ffmpeg or imageio-ffmpeg to package onboarding sounds)"
}
foreach ($n in @("intro", "click")) {
  $src = Join-Path $Clients "packages/app/src/components/onboarding/assets/onboarding-$n.webm"
  $dst = Join-Path $Pkg "resources/sounds/onboarding-$n.wav"
  if (-not (Test-Path -LiteralPath $src)) {
    throw "package-win: missing onboarding sound source $src"
  }
  Invoke-Checked $Ffmpeg @("-v", "error", "-y", "-i", $src, "-ar", "48000", "-ac", "2", "-c:a", "pcm_s16le", "-map_metadata", "-1", "-fflags", "+bitexact", "-flags:a", "+bitexact", $dst)
  if (-not (Test-Path -LiteralPath $dst) -or (SizeOf $dst) -le 44) {
    throw "package-win: packaged onboarding sound is missing or empty: $dst"
  }
}
Copy-Item -LiteralPath $BuildJson -Destination (Join-Path $Pkg "resources/build.json")
$Zip = Join-Path $OutDir "$Name.zip"
if (Test-Path -LiteralPath $Zip) { Remove-Item -Force -LiteralPath $Zip }
# Explicitly use Windows System32 bsdtar (supports `-a` zip auto-format); never Git Bash's GNU tar on PATH.
$SysTar = Join-Path $env:SystemRoot "System32\tar.exe"
$TarExe = if (Test-Path -LiteralPath $SysTar) { $SysTar } else { "" }

# The installer: per user (%LOCALAPPDATA%\Programs\<install name>), Start menu shortcut, uninstaller, solid LZMA. It is
# also what the app's updater runs (Invar's win_update.h): `--updated /S` puts the new build in place as the app quits,
# waiting while the old program is still open; `--force-run` then opens it.
$MakeNsis = Find-Tool "makensis" @("${env:ProgramFiles(x86)}\NSIS\makensis.exe", "$env:ProgramFiles\NSIS\makensis.exe")
if (-not $MakeNsis) { throw "package-win: makensis not found (install NSIS)" }
$Setup = Join-Path $OutDir "$Name-Setup.exe"
$RawSetupPath = Join-Path $OutDir "$Name-Setup.raw.exe"
$Nsi = Join-Path $OutDir "comma.nsi"
@"
Unicode true
!ifdef RAW_SETUP
SetCompress off
OutFile "$RawSetupPath"
!else
SetCompressor /SOLID lzma
OutFile "$Setup"
!endif
!include "FileFunc.nsh"
!include "LogicLib.nsh"
Name "$AppName"
Icon "$Icon"
UninstallIcon "$Icon"
RequestExecutionLevel user
InstallDir "`$LOCALAPPDATA\Programs\$InstallName"
ShowInstDetails nevershow
VIProductVersion "$NumericVersion.$VersionCode"
VIAddVersionKey "ProductName" "$AppName"
VIAddVersionKey "FileDescription" "$AppName Setup"
VIAddVersionKey "FileVersion" "$Version"
VIAddVersionKey "ProductVersion" "$Version"
Page instfiles
UninstPage uninstConfirm
UninstPage instfiles
Function .onInstSuccess
  `${GetParameters} `$R0
  ClearErrors
  `${GetOptions} `$R0 "--force-run" `$R1
  `${IfNot} `${Errors}
    Exec '"`$INSTDIR\Comma.exe"'
  `${EndIf}
FunctionEnd
Section
  ; (the program still open, as an update runs while the app quits: wait for it, 30 seconds at most, then stop
  ; before any file is replaced)
  StrCpy `$R2 0
  `${DoWhile} `${FileExists} "`$INSTDIR\Comma.exe"
    ClearErrors
    FileOpen `$R3 "`$INSTDIR\Comma.exe" a
    `${IfNot} `${Errors}
      FileClose `$R3
      `${Break}
    `${EndIf}
    IntOp `$R2 `$R2 + 1
    `${If} `$R2 > 150
      Abort "$AppName is still open: close it and run the installer again"
    `${EndIf}
    Sleep 200
  `${Loop}
  SetOutPath "`$INSTDIR"
  File /r "$Pkg\*"
  WriteUninstaller "`$INSTDIR\Uninstall.exe"
  CreateShortCut "`$SMPROGRAMS\$AppName.lnk" "`$INSTDIR\Comma.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "DisplayName" "$AppName"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "DisplayIcon" "`$INSTDIR\Comma.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "DisplayVersion" "$Version"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "UninstallString" "`$\"`$INSTDIR\Uninstall.exe`$\""
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "NoRepair" 1
  ; the channel's links (${Scheme}://): the running app is handed each (MBUI_SCHEMES)
  WriteRegStr HKCU "Software\Classes\$Scheme" "" "URL:$AppName"
  WriteRegStr HKCU "Software\Classes\$Scheme" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\$Scheme\DefaultIcon" "" "`$INSTDIR\Comma.exe,0"
  WriteRegStr HKCU "Software\Classes\$Scheme\shell\open\command" "" "`$\"`$INSTDIR\Comma.exe`$\" `$\"%1`$\""
SectionEnd
Section "Uninstall"
  Delete "`$SMPROGRAMS\$AppName.lnk"
  RMDir /r "`$INSTDIR"
  DeleteRegKey HKCU "Software\Classes\$Scheme"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey"
SectionEnd
"@ | Set-Content -LiteralPath $Nsi -Encoding utf8
# Run portable .zip, compressed LZMA NSIS setup, and optional uncompressed raw NSIS setup concurrently.
function Start-Bg([string]$File, [string[]]$ArgList) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $File
  $psi.UseShellExecute = $false
  foreach ($a in $ArgList) { $null = $psi.ArgumentList.Add($a) }
  [System.Diagnostics.Process]::Start($psi)
}
$Procs = @()
if ($TarExe) {
  $Procs += @{ Name = "tar.zip"; Proc = (Start-Bg $TarExe @("-a", "-c", "-f", $Zip, "-C", $OutDir, $Name)) }
}
$Procs += @{ Name = "makensis"; Proc = (Start-Bg $MakeNsis @("/V2", $Nsi)) }
if ($RawSetup) {
  $Procs += @{ Name = "makensis-raw"; Proc = (Start-Bg $MakeNsis @("/V2", "/DRAW_SETUP", $Nsi)) }
}
if (-not $TarExe) {
  Compress-Archive -Path $Pkg -DestinationPath $Zip -CompressionLevel Optimal
}
foreach ($item in $Procs) {
  $item.Proc.WaitForExit()
  if ($item.Proc.ExitCode -ne 0) {
    throw "$($item.Name) exited with $($item.Proc.ExitCode)"
  }
}

# What the program imports: only Windows' own DLLs (no Node, no Electron, no Chromium, no sqlite3.dll).
$Dumpbin = Find-Tool "dumpbin" @()
if ($Dumpbin) {
  Write-Host "== dumpbin /dependents Comma.exe"
  Invoke-Checked $Dumpbin @("/nologo", "/dependents", $Program)
} else {
  $Objdump = Find-Tool "llvm-objdump" @("C:\Program Files\LLVM\bin\llvm-objdump.exe")
  if ($Objdump) {
    Write-Host "== llvm-objdump -p (DLL Name) Comma.exe"
    & $Objdump -p $Program | Select-String "DLL Name"
  }
}

function Row([string]$What, [long]$Bytes) {
  $mib = $Bytes / 1MB
  $pct = 100.0 * $mib / $ElectronSetupMiB
  "{0,-34} {1,12:N0} B {2,9:N2} MiB {3,8:N2} % of {4} MiB" -f $What, $Bytes, $mib, $pct, $ElectronSetupMiB
}
Write-Host "== build $Version ($VersionCode, $Channel)"
Write-Host "== sizes"
Row "comma_desktop.exe (as built)" (SizeOf $Unstripped)
Row "comma_desktop.exe (stripped)" (SizeOf $Program)
foreach ($f in Get-ChildItem -LiteralPath $Fonts -File) { Row "font $($f.Name)" $f.Length }
Row "icon.ico (in the program)" (SizeOf $Icon)
Row "portable folder (all files)" ((Get-ChildItem -LiteralPath $Pkg -Recurse -File | Measure-Object -Sum Length).Sum)
Row "$Name.zip" (SizeOf $Zip)
Row "$Name-Setup.exe" (SizeOf $Setup)
if ($RawSetup) { Row "$Name-Setup.raw.exe" (SizeOf $RawSetupPath) }
Write-Host "release_file $Setup"
