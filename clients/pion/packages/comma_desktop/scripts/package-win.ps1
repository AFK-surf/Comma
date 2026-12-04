# Packs comma_desktop for Windows x86_64 with Comma's fonts and app icon: a portable `.zip` and an NSIS installer
# (`Comma-windows-x86_64-Setup.exe`, per user, no administrator). Prints the DLLs the program imports and the sizes.
#
#   pwsh clients/pion/packages/comma_desktop/scripts/package-win.ps1 -OutDir <dir> [-Exe <comma_desktop.exe>] [-FontDir <dir>]
#
# Without -Exe it builds the program first: `pionc build --release` with PIONC set, pionc driving clang for
# x86_64-pc-windows-msvc (CC = LLVM clang.exe, PION_WIN_ABI=msvc, the Visual Studio environment; Invar's host needs the
# WebView2 SDK in its checkout: .github/workflows/comma-pion-windows.yml shows the whole setup). The icon and the host's
# settings are resources of the program (assets/comma.rc). The fonts are clients/packages/ui/src/fonts' Inter and
# Geist Mono, made TrueType here (python with fontTools and brotli) unless -FontDir holds them (InterVariable.ttf,
# GeistMono-Variable.ttf), with their licence; they go to `resources\fonts` beside the program, where it looks first
# (src/main.pion `use_fonts`). makensis comes from PATH or NSIS's default install folder.
param(
  [Parameter(Mandatory = $true)][string]$OutDir,
  [string]$Exe = "",
  [string]$FontDir = ""
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Here = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Clients = (Resolve-Path (Join-Path $Here "../../..")).Path
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$Version = "0.1.0"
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
  Invoke-Checked $env:PIONC @("build", "--release", "-o", ($Unstripped -replace '\\', '/'), ($Here -replace '\\', '/'))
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
$Icon = Join-Path $Clients "apps/electron/build/icons/prod/icon.ico"

# The portable folder and its zip.
$Name = "Comma-windows-x86_64"
$Pkg = Join-Path $OutDir $Name
if (Test-Path -LiteralPath $Pkg) { Remove-Item -Recurse -Force -LiteralPath $Pkg }
New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources") | Out-Null
Copy-Item -LiteralPath $Program -Destination (Join-Path $Pkg "Comma.exe")
Copy-Item -Recurse -LiteralPath $Fonts -Destination (Join-Path $Pkg "resources/fonts")
$Zip = Join-Path $OutDir "$Name.zip"
if (Test-Path -LiteralPath $Zip) { Remove-Item -Force -LiteralPath $Zip }
Compress-Archive -Path $Pkg -DestinationPath $Zip -CompressionLevel Optimal

# The installer: per user (%LOCALAPPDATA%\Programs\Comma Pion), Start menu shortcut, uninstaller, solid LZMA.
$MakeNsis = Find-Tool "makensis" @("${env:ProgramFiles(x86)}\NSIS\makensis.exe", "$env:ProgramFiles\NSIS\makensis.exe")
if (-not $MakeNsis) { throw "package-win: makensis not found (install NSIS)" }
$Setup = Join-Path $OutDir "$Name-Setup.exe"
$Nsi = Join-Path $OutDir "comma.nsi"
@"
Unicode true
SetCompressor /SOLID lzma
Name "Comma"
OutFile "$Setup"
Icon "$Icon"
UninstallIcon "$Icon"
RequestExecutionLevel user
InstallDir "`$LOCALAPPDATA\Programs\Comma Pion"
ShowInstDetails nevershow
VIProductVersion "$Version.0"
VIAddVersionKey "ProductName" "Comma"
VIAddVersionKey "FileDescription" "Comma Setup"
VIAddVersionKey "FileVersion" "$Version"
VIAddVersionKey "ProductVersion" "$Version"
Page instfiles
UninstPage uninstConfirm
UninstPage instfiles
Section
  SetOutPath "`$INSTDIR"
  File /r "$Pkg\*"
  WriteUninstaller "`$INSTDIR\Uninstall.exe"
  CreateShortCut "`$SMPROGRAMS\Comma.lnk" "`$INSTDIR\Comma.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\CommaPion" "DisplayName" "Comma"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\CommaPion" "DisplayIcon" "`$INSTDIR\Comma.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\CommaPion" "DisplayVersion" "$Version"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\CommaPion" "UninstallString" "`$\"`$INSTDIR\Uninstall.exe`$\""
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\CommaPion" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\CommaPion" "NoRepair" 1
  ; the links it opens: comma:// and the staging channel's comma-staging:// (the running app is handed each: MBUI_SCHEMES)
  WriteRegStr HKCU "Software\Classes\comma" "" "URL:Comma"
  WriteRegStr HKCU "Software\Classes\comma" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\comma\DefaultIcon" "" "`$INSTDIR\Comma.exe,0"
  WriteRegStr HKCU "Software\Classes\comma\shell\open\command" "" "`$\"`$INSTDIR\Comma.exe`$\" `$\"%1`$\""
  WriteRegStr HKCU "Software\Classes\comma-staging" "" "URL:Comma Staging"
  WriteRegStr HKCU "Software\Classes\comma-staging" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\comma-staging\DefaultIcon" "" "`$INSTDIR\Comma.exe,0"
  WriteRegStr HKCU "Software\Classes\comma-staging\shell\open\command" "" "`$\"`$INSTDIR\Comma.exe`$\" `$\"%1`$\""
SectionEnd
Section "Uninstall"
  Delete "`$SMPROGRAMS\Comma.lnk"
  RMDir /r "`$INSTDIR"
  DeleteRegKey HKCU "Software\Classes\comma"
  DeleteRegKey HKCU "Software\Classes\comma-staging"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\CommaPion"
SectionEnd
"@ | Set-Content -LiteralPath $Nsi -Encoding utf8
Invoke-Checked $MakeNsis @("/V2", $Nsi)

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
Write-Host "== sizes"
Row "comma_desktop.exe (as built)" (SizeOf $Unstripped)
Row "comma_desktop.exe (stripped)" (SizeOf $Program)
foreach ($f in Get-ChildItem -LiteralPath $Fonts -File) { Row "font $($f.Name)" $f.Length }
Row "icon.ico (in the program)" (SizeOf $Icon)
Row "portable folder (all files)" ((Get-ChildItem -LiteralPath $Pkg -Recurse -File | Measure-Object -Sum Length).Sum)
Row "$Name.zip" (SizeOf $Zip)
Row "$Name-Setup.exe" (SizeOf $Setup)
