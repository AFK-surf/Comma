# Packs comma_desktop for Windows x86_64 with Comma's fonts, the channel's app icon and the build's identity: a portable
# `.zip` and an NSIS installer (`Comma-windows-x86_64-Setup.exe`, per user, no administrator) that is also what the
# app's updater runs (`--updated /S [--force-run]`: Invar's win_update.h; a release names it
# `<Comma|Comma-Staging>-<code>-x64-win.exe`). Prints the DLLs the program imports and the sizes.
#
#   pwsh clients/pion/packages/comma_desktop/scripts/package-win.ps1 -OutDir <dir> [-Channel staging|prod] [-Identity own|inherit]
#     [-Version <version>] [-VersionCode <n>] [-Exe <comma_desktop.exe>] [-FontDir <dir>]
#
# -Channel (COMMA_CHANNEL, default staging): the app's name, identity (MBUI_APP_ID), link scheme, icon
# (clients/apps/electron/build/icons/<channel>), install folder and release feed: a staging build and a production
# build are two apps side by side. -Identity (COMMA_IDENTITY, default own): `inherit` takes the Electron app's
# AppUserModelID (`surf.comma.desktop[.staging]`) and program name (`comma.exe`, `comma-staging.exe`:
# clients/apps/electron/src/release-config.ts) for the build that replaces it in place, and makes the program folder and
# no zip and no installer, removing those an earlier run left in -OutDir; it prints the program folder last
# (`program_folder <path>`).
# build.json's identity is what the program says it was built with (`comma_desktop --build-identity`, its MBUI_ENV),
# never -Identity's word: a program that says otherwise (an own build given with -Exe) is not packed. -VersionCode (COMMA_VERSION_CODE, default 1): the build number the host updates by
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
# install folder. -MeshLib (COMMA_MESH_LIB): the clients' iroh the app reaches stations with (comma_mesh.dll, into
# `resources\native\win32\x64`); without it R2's prebuilt one (systems/station/scripts/native.ts fetch client-mesh)
# when there is one, else none, said so: that build reaches no station.
param(
  [Parameter(Mandatory = $true)][string]$OutDir,
  [string]$Exe = "",
  [string]$FontDir = "",
  [string]$Channel = "",
  [string]$Identity = "",
  [string]$Version = "",
  [string]$VersionCode = "",
  [string]$SynchBin = "",
  [string]$MeshLib = "",
  [string]$StationBundle = "",
  [string]$CuaDriverDir = "",
  [switch]$StagingFull,
  [switch]$RawSetup
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$Here = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Clients = (Resolve-Path (Join-Path $Here "../../..")).Path
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
if (-not $Channel) { $Channel = if ($env:COMMA_CHANNEL) { $env:COMMA_CHANNEL } else { "staging" } }
if (-not $Identity) { $Identity = if ($env:COMMA_IDENTITY) { $env:COMMA_IDENTITY } else { "own" } }
if (-not $VersionCode) { $VersionCode = if ($env:COMMA_VERSION_CODE) { $env:COMMA_VERSION_CODE } else { "1" } }
if ($VersionCode -notmatch '^[1-9][0-9]{0,8}$') { throw "package-win: -VersionCode must be a whole number from 1 (got '$VersionCode')" }
if (-not $Version) { $Version = if ($env:COMMA_VERSION) { $env:COMMA_VERSION } else { "0.1.$VersionCode" } }
# (written into the program's settings, the installer and the feed: three numbers and an optional suffix, nothing else)
if ($Version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$') { throw "package-win: -Version must be <major>.<minor>.<patch>[-<suffix>] (got '$Version')" }
# (exact words: PowerShell's switch and -eq ignore case, and build.json's are read as written)
if ($Channel -cnotin @("staging", "prod")) { throw "package-win: -Channel must be staging or prod (got '$Channel')" }
if ($Identity -cnotin @("own", "inherit")) { throw "package-win: -Identity must be own or inherit (got '$Identity')" }
switch -CaseSensitive ($Channel) {
  "staging" { $AppName = "Comma Staging"; $AppId = "surf.comma.desktop.pion.staging"; $Scheme = "comma-staging"; $InstallName = "Comma Pion Staging"; $UninstallKey = "CommaPionStaging" }
  "prod" { $AppName = "Comma"; $AppId = "surf.comma.desktop.pion"; $Scheme = "comma"; $InstallName = "Comma Pion"; $UninstallKey = "CommaPion" }
  default { throw "package-win: -Channel must be staging or prod (got '$Channel')" }
}
$ExeName = "Comma.exe"
$ElectronId = if ($Channel -eq "prod") { "surf.comma.desktop" } else { "surf.comma.desktop.staging" }
switch -CaseSensitive ($Identity) {
  "own" { }
  # (the Electron app's: its name and link scheme are the same as an own build's)
  "inherit" {
    $AppId = $ElectronId
    $ExeName = if ($Channel -eq "prod") { "comma.exe" } else { "comma-staging.exe" }
    # (what it keeps under %LOCALAPPDATA% goes where its data directory is, src/release.pion `data_dir_for`: never in
    # %LOCALAPPDATA%\<app id>, the Electron app's Velopack install folder, which an uninstall removes whole)
    $InstallName = "Comma\$AppId"
  }
  default { throw "package-win: -Identity must be own or inherit (got '$Identity')" }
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

# Velopack's lifecycle hooks (`--veloapp-updated` and the others) answered with exit 0 before anything starts: no data
# directory, no window, no station (src/opts.pion `velopack_hook`).
$HookHome = Join-Path $OutDir "veloapp-hook-home"
if (Test-Path -LiteralPath $HookHome) { Remove-Item -Recurse -Force -LiteralPath $HookHome }
New-Item -ItemType Directory -Force -Path $HookHome | Out-Null
# Runs the program with $Arguments, its home folders $HookHome and its own MBUI_ENV (none from this environment), for at
# most 5 s (Velopack waits 15 s for a hook and kills it after): its exit code and what it wrote, or it is killed and
# the packing stops.
function Invoke-Program([string[]]$Arguments) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $Program
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  foreach ($a in $Arguments) { $null = $psi.ArgumentList.Add($a) }
  foreach ($k in @("LOCALAPPDATA", "APPDATA", "USERPROFILE")) { $psi.Environment[$k] = $HookHome }
  foreach ($k in @("MBUI_APP_ID", "MBUI_APP_NAME", "MBUI_SCHEMES", "MBUI_SHADERS")) { $null = $psi.Environment.Remove($k) }
  $p = [System.Diagnostics.Process]::Start($psi)
  $said = $p.StandardOutput.ReadToEndAsync()
  if (-not $p.WaitForExit(5000)) {
    $p.Kill($true)
    throw "package-win: comma_desktop $($Arguments -join ' ') did not end within 5 s"
  }
  $p.WaitForExit()
  @{ Code = $p.ExitCode; Said = $said.Result }
}
$hook = Invoke-Program @("--veloapp-updated", "0.0.0")
if ($hook.Code -ne 0) { throw "package-win: comma_desktop --veloapp-updated exited with $($hook.Code)" }
if (@(Get-ChildItem -LiteralPath $HookHome -Force).Count -ne 0) { throw "package-win: comma_desktop --veloapp-updated wrote into $HookHome" }
# The identity the program was built with (src/release.pion packed_identity_report): its AppUserModelID, by which a
# second launch finds the running one, and where it keeps its shaders. It must be this channel's, of -Identity.
$said = Invoke-Program @("--build-identity")
if ($said.Code -ne 0) { throw "package-win: comma_desktop --build-identity exited with $($said.Code)" }
$SaidId = ""; $SaidShaders = ""
foreach ($line in ($said.Said -split "`r?`n")) {
  if ($line.StartsWith("app_id=")) { $SaidId = $line.Substring(7) }
  if ($line.StartsWith("shaders=")) { $SaidShaders = $line.Substring(8) }
}
# (an own program given with -Exe keeps the committed assets' identity, the production one, whatever -Channel: as
# before; an inheriting one must be this channel's)
$Packed = if ($SaidId -cin @("surf.comma.desktop.pion", "surf.comma.desktop.pion.staging")) { "own" }
  elseif ($SaidId -cin @("surf.comma.desktop", "surf.comma.desktop.staging")) { "inherit" }
  else { throw "package-win: the program was built as '$SaidId', neither Comma's own identity nor the Electron app's" }
if ($Packed -cne $Identity) { throw "package-win: -Identity $Identity, but the program says it is '$SaidId' ($Packed)" }
if ($Packed -ceq "inherit" -and $SaidId -cne $ElectronId) { throw "package-win: -Channel $Channel, but the program was built as '$SaidId'" }
if ($Packed -ceq "inherit" -and $SaidShaders -cne "%LOCALAPPDATA%\Comma\$ElectronId\shaders") {
  throw "package-win: the program keeps its shaders in '$SaidShaders', not under %LOCALAPPDATA%\Comma\$ElectronId"
}
Remove-Item -Recurse -Force -LiteralPath $HookHome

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
$Build = [ordered]@{ version = $Version; versionCode = [int]$VersionCode; channel = $Channel; feedBase = $(if ($env:COMMA_FEED_BASE) { $env:COMMA_FEED_BASE } else { "" }); identity = $Packed }
[System.IO.File]::WriteAllText($BuildJson, (($Build | ConvertTo-Json) + "`n"), $Utf8)

# The portable folder and its zip.
$Name = "Comma-windows-x86_64"
$Pkg = Join-Path $OutDir $Name
if (Test-Path -LiteralPath $Pkg) { Remove-Item -Recurse -Force -LiteralPath $Pkg }
New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources") | Out-Null
Copy-Item -LiteralPath $Program -Destination (Join-Path $Pkg $ExeName)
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

# Bundle headless background daemons (comma-station, synch.exe, cua-driver.exe) aligned with helpers_host.pion & local_station.pion.
$IsStagingFull = $StagingFull.IsPresent -or ($env:COMMA_STAGING_FULL -eq "1")
$StationReq = $IsStagingFull -or ($env:COMMA_STATION_REQUIRED -eq "1")
$SynchReq = $IsStagingFull -or ($env:COMMA_SYNCH_REQUIRED -eq "1")
$CuaReq = $IsStagingFull -or ($env:COMMA_CUA_DRIVER_REQUIRED -eq "1")

if (-not $StationBundle -and $env:COMMA_STATION_BUNDLE) { $StationBundle = $env:COMMA_STATION_BUNDLE }
$StationBytes = [long]0
if ($StationBundle) {
  $stLauncher = Join-Path $StationBundle "mesh/target/release/comma-station.exe"
  $stNode = Join-Path $StationBundle "node/node.exe"
  $stMain = Join-Path $StationBundle "station/main.js"
  if (-not (Test-Path -LiteralPath $stLauncher) -or -not (Test-Path -LiteralPath $stNode) -or -not (Test-Path -LiteralPath $stMain)) {
    throw "package-win: incomplete comma-station bundle at $StationBundle (required: mesh/target/release/comma-station.exe, node/node.exe, station/main.js)"
  }
  $dstMesh = Join-Path $Pkg "resources/mesh/target/release"
  New-Item -ItemType Directory -Force -Path $dstMesh | Out-Null
  Copy-Item -LiteralPath $stLauncher -Destination (Join-Path $dstMesh "comma-station.exe") -Force
  $stHidden = Join-Path $StationBundle "mesh/target/release/comma-station-w.exe"
  if (Test-Path -LiteralPath $stHidden) {
    Copy-Item -LiteralPath $stHidden -Destination (Join-Path $dstMesh "comma-station-w.exe") -Force
  }
  Copy-Item -Recurse -Force -LiteralPath (Join-Path $StationBundle "node") -Destination (Join-Path $Pkg "resources/node")
  Copy-Item -Recurse -Force -LiteralPath (Join-Path $StationBundle "station") -Destination (Join-Path $Pkg "resources/station")
  $stBin = Join-Path $StationBundle "bin"
  if (Test-Path -LiteralPath $stBin) {
    Copy-Item -Recurse -Force -LiteralPath $stBin -Destination (Join-Path $Pkg "resources/bin")
  }
  $stVer = Join-Path $StationBundle "VERSION"
  if (Test-Path -LiteralPath $stVer) {
    Copy-Item -LiteralPath $stVer -Destination (Join-Path $Pkg "resources/VERSION") -Force
  }
  $stDirs = @("resources/mesh", "resources/node", "resources/station", "resources/bin") | ForEach-Object { Join-Path $Pkg $_ } | Where-Object { Test-Path -LiteralPath $_ }
  $StationBytes = ((Get-ChildItem -LiteralPath $stDirs -Recurse -File | Measure-Object -Sum Length).Sum)
  if (Test-Path -LiteralPath (Join-Path $Pkg "resources/VERSION")) { $StationBytes += (SizeOf (Join-Path $Pkg "resources/VERSION")) }
} elseif ($StationReq) {
  throw "package-win: COMMA_STATION_REQUIRED / -StagingFull set but comma-station bundle not provided (-StationBundle / COMMA_STATION_BUNDLE)"
}

if (-not $SynchBin -and $env:COMMA_SYNCH_BIN) { $SynchBin = $env:COMMA_SYNCH_BIN }
$SynchBytes = [long]0
if ($SynchBin) {
  if (-not (Test-Path -LiteralPath $SynchBin)) { throw "package-win: synch binary not found at $SynchBin" }
  $nativeWin = Join-Path $Pkg "resources/native/win32/x64"
  New-Item -ItemType Directory -Force -Path $nativeWin | Out-Null
  $synchDst = Join-Path $nativeWin "synch.exe"
  Copy-Item -LiteralPath $SynchBin -Destination $synchDst -Force
  $SynchBytes = SizeOf $synchDst
} elseif ($SynchReq) {
  throw "package-win: COMMA_SYNCH_REQUIRED / -StagingFull set but synch.exe not provided (-SynchBin / COMMA_SYNCH_BIN)"
}

if (-not $MeshLib -and $env:COMMA_MESH_LIB) { $MeshLib = $env:COMMA_MESH_LIB }
if (-not $MeshLib -and (Get-Command node -ErrorAction SilentlyContinue)) {
  $meshDir = & node (Join-Path $Clients "../systems/station/scripts/native.ts") fetch client-mesh win32-x64 2>$null
  if ($LASTEXITCODE -eq 0 -and $meshDir -and (Test-Path -LiteralPath (Join-Path $meshDir "comma_mesh.dll"))) { $MeshLib = Join-Path $meshDir "comma_mesh.dll" }
  $global:LASTEXITCODE = 0
}
$MeshBytes = [long]0
if ($MeshLib) {
  if (-not (Test-Path -LiteralPath $MeshLib)) { throw "package-win: mesh library not found at $MeshLib" }
  $nativeWin = Join-Path $Pkg "resources/native/win32/x64"
  New-Item -ItemType Directory -Force -Path $nativeWin | Out-Null
  $meshDst = Join-Path $nativeWin "comma_mesh.dll"
  Copy-Item -LiteralPath $MeshLib -Destination $meshDst -Force
  $MeshBytes = SizeOf $meshDst
} else {
  Write-Host "package-win: note: no mesh library (-MeshLib / COMMA_MESH_LIB): this build reaches no station"
}

if (-not $CuaDriverDir -and $env:COMMA_CUA_DRIVER_DIR) { $CuaDriverDir = $env:COMMA_CUA_DRIVER_DIR }
$CuaBytes = [long]0
if ($CuaDriverDir) {
  $cuaExe = Join-Path $CuaDriverDir "cua-driver.exe"
  if (-not (Test-Path -LiteralPath $cuaExe)) { throw "package-win: cua-driver.exe not found in $CuaDriverDir" }
  $nativeWin = Join-Path $Pkg "resources/native/win32/x64"
  New-Item -ItemType Directory -Force -Path $nativeWin | Out-Null
  foreach ($f in @("cua-driver.exe", "cua-driver-uia.exe", "cua-cursor-theme.exe")) {
    $src = Join-Path $CuaDriverDir $f
    if (Test-Path -LiteralPath $src) {
      $dst = Join-Path $nativeWin $f
      Copy-Item -LiteralPath $src -Destination $dst -Force
      $CuaBytes += SizeOf $dst
    } elseif ($CuaReq) {
      throw "package-win: COMMA_CUA_DRIVER_REQUIRED / -StagingFull set but required Cua helper '$f' missing in $CuaDriverDir"
    }
  }
  $themesSrc = Join-Path $CuaDriverDir "cursor-themes"
  $brandTheme = Join-Path $themesSrc "comma.brand.cua-theme"
  if (Test-Path -LiteralPath $themesSrc) {
    if ($CuaReq -and -not (Test-Path -LiteralPath $brandTheme)) {
      throw "package-win: COMMA_CUA_DRIVER_REQUIRED / -StagingFull set but cursor-themes/comma.brand.cua-theme missing in $CuaDriverDir"
    }
    Copy-Item -Recurse -Force -LiteralPath $themesSrc -Destination (Join-Path $nativeWin "cursor-themes")
    $CuaBytes += ((Get-ChildItem -LiteralPath (Join-Path $nativeWin "cursor-themes") -Recurse -File | Measure-Object -Sum Length).Sum)
  } elseif ($CuaReq) {
    throw "package-win: COMMA_CUA_DRIVER_REQUIRED / -StagingFull set but cursor-themes/comma.brand.cua-theme missing in $CuaDriverDir"
  }
} elseif ($CuaReq) {
  throw "package-win: COMMA_CUA_DRIVER_REQUIRED / -StagingFull set but cua-driver directory not provided (-CuaDriverDir / COMMA_CUA_DRIVER_DIR)"
}

$Zip = Join-Path $OutDir "$Name.zip"
$Installer = $Identity -eq "own"
$Setup = Join-Path $OutDir "$Name-Setup.exe"
$RawSetupPath = Join-Path $OutDir "$Name-Setup.raw.exe"
# (what an earlier packing in this folder left under these names: an inheriting build makes none of them)
foreach ($f in @($Zip, $Setup, $RawSetupPath)) { if (Test-Path -LiteralPath $f) { Remove-Item -Force -LiteralPath $f } }
# Explicitly use Windows System32 bsdtar (supports `-a` zip auto-format); never Git Bash's GNU tar on PATH.
$SysTar = Join-Path $env:SystemRoot "System32\tar.exe"
$TarExe = if (Test-Path -LiteralPath $SysTar) { $SysTar } else { "" }

# The installer: per user (%LOCALAPPDATA%\Programs\<install name>), Start menu shortcut, uninstaller, solid LZMA. It is
# also what the app's updater runs (Invar's win_update.h): `--updated /S` puts the new build in place as the app quits,
# waiting while the old program is still open; `--force-run` then opens it.
$MakeNsis = if ($Installer) { Find-Tool "makensis" @("${env:ProgramFiles(x86)}\NSIS\makensis.exe", "$env:ProgramFiles\NSIS\makensis.exe") } else { "" }
if ($Installer -and -not $MakeNsis) { throw "package-win: makensis not found (install NSIS)" }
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
if ($Installer -and $TarExe) {
  $Procs += @{ Name = "tar.zip"; Proc = (Start-Bg $TarExe @("-a", "-c", "-f", $Zip, "-C", $OutDir, $Name)) }
}
if ($Installer) {
  $Procs += @{ Name = "makensis"; Proc = (Start-Bg $MakeNsis @("/V2", $Nsi)) }
}
if ($Installer -and $RawSetup) {
  $Procs += @{ Name = "makensis-raw"; Proc = (Start-Bg $MakeNsis @("/V2", "/DRAW_SETUP", $Nsi)) }
}
if ($Installer -and -not $TarExe) {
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
Write-Host "== build $Version ($VersionCode, $Channel, $Packed)"
Write-Host "== sizes"
Row "comma_desktop.exe (as built)" (SizeOf $Unstripped)
Row "comma_desktop.exe (stripped)" (SizeOf $Program)
foreach ($f in Get-ChildItem -LiteralPath $Fonts -File) { Row "font $($f.Name)" $f.Length }
Row "icon.ico (in the program)" (SizeOf $Icon)
if ($StationBytes -gt 0) { Row "comma-station bundle" $StationBytes }
if ($SynchBytes -gt 0) { Row "synch.exe" $SynchBytes }
if ($MeshBytes -gt 0) { Row "comma_mesh.dll" $MeshBytes }
if ($CuaBytes -gt 0) { Row "cua-driver" $CuaBytes }
Row "portable folder (all files)" ((Get-ChildItem -LiteralPath $Pkg -Recurse -File | Measure-Object -Sum Length).Sum)
if ($Installer) {
  Row "$Name.zip" (SizeOf $Zip)
  Row "$Name-Setup.exe" (SizeOf $Setup)
  if ($RawSetup) { Row "$Name-Setup.raw.exe" (SizeOf $RawSetupPath) }
  Write-Host "release_file $Setup"
} else {
  Write-Host "program_folder $Pkg"
}
