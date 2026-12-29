# Packs comma_desktop for Windows x86_64 with Comma's fonts, the channel's app icon and the build's identity: a portable
# `.zip` and an NSIS installer (`Comma-windows-x86_64-Setup.exe`, per user, no administrator) that is also what the
# app's updater runs (`--updated /S [--force-run]`: Invar's win_update.h; a release names it
# `<Comma|Comma-Staging>-<code>-x64-win.exe`). Prints the DLLs the program imports and the sizes.
#
#   pwsh clients/pion/packages/comma_desktop/scripts/package-win.ps1 -OutDir <dir> [-Channel staging|prod] [-Identity own|inherit]
#     [-Version <version>] [-VersionCode <n>] [-Exe <comma_desktop.exe>] [-FontDir <dir>] [-AudioDir <dir>]
#
# -Channel (COMMA_CHANNEL, default staging): the app's name, identity (INVAR_APP_ID), link scheme, icon
# (clients/apps/electron/build/icons/<channel>), install folder and release feed: a staging build and a production
# build are two apps side by side. -Identity (COMMA_IDENTITY, default own): `inherit` takes the Electron app's
# AppUserModelID (`surf.comma.desktop[.staging]`) and program name (`comma.exe`, `comma-staging.exe`:
# clients/apps/electron/src/release-config.ts) for the build that replaces it in place, and makes the program folder and
# no zip and no installer, removing those an earlier run left in -OutDir; it prints the program folder last
# (`program_folder <path>`).
# build.json's identity is what the program says it was built with (`comma_desktop --build-identity`, its INVAR_ENV),
# never -Identity's word: a program that says otherwise (an own build given with -Exe) is not packed. -VersionCode (COMMA_VERSION_CODE, default 1): the build number the host updates by
# (INVAR_BUILD in the program's settings). -Version (COMMA_VERSION, default 0.1.<code>): the version people see.
# COMMA_FEED_BASE: the release feeds' public base URL (src/release.pion), written to `resources\build.json`.
#
# Without -Exe it builds the program first: `pionc build --release` with PIONC set, pionc driving clang for
# x86_64-pc-windows-msvc (CC = LLVM clang.exe, PION_WIN_ABI=msvc, the Visual Studio environment; Invar's host needs the
# WebView2 SDK in its checkout: .github/workflows/comma-pion-windows.yml shows the whole setup). The icon and the host's
# settings are resources of the program (assets/comma.rc, assets/invar.env): for the build they are written for the
# channel and the build number, and put back as they were after. A program given with -Exe keeps the identity it was
# built with (the committed assets'): only a build made here is a release. The fonts are
# clients/packages/ui/src/fonts' Inter and Geist Mono, made TrueType here (python with fontTools and brotli) unless
# -FontDir holds them (InterVariable.ttf, GeistMono-Variable.ttf), with their licence; they go to `resources\fonts`
# beside the program, where it looks first (src/main.pion `use_fonts`). makensis comes from PATH or NSIS's default
# install folder. -VelopackLibc (COMMA_VELOPACK_LIBC, inherit only):
# Velopack 1.2.0's velopack_libc_1.2.0.zip, else downloaded from that release; checked against the pinned digests.
# -UpdateHelper (COMMA_UPDATE_HELPER, inherit only): `invar-updater.exe`, which puts the signed feed's builds in place,
# made from packages/comma_update_helper; built here when PIONC is set and none is given.
# -DrillOnly (inherit only): a build for a local drill, packed with no feed base; otherwise an inheriting build needs
# COMMA_FEED_BASE as an https:// base.
param(
  [Parameter(Mandatory = $true)][string]$OutDir,
  [string]$Exe = "",
  [string]$FontDir = "",
  [string]$Channel = "",
  [string]$Identity = "",
  [string]$Version = "",
  [string]$VersionCode = "",
  [string]$SynchBin = "",
  [string]$StationBundle = "",
  [string]$QccDriverBin = "",
  [string]$StationPionBin = "",
  [string]$CuaDriverDir = "",
  [string]$SkydiveHost = "",
  [string]$VelopackLibc = "",
  [string]$UpdateHelper = "",
  [switch]$DrillOnly,
  [switch]$StagingFull,
  [switch]$SkipStrip,
  [ValidateSet("lzma", "zlib", "off")][string]$Compressor = "lzma",
  [string]$AudioDir = ""
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot "package-win-assets.ps1")
if ($env:GITHUB_ACTIONS) { $packageStart = [DateTime]::UtcNow }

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
# An inheriting build's host keeps its data (logs, shaders, updater state and downloads, notification icon, browser
# partitions, the pages' WebView2 data) in INVAR_DATA_DIR: a `host` folder in the app's own data folder (src/release.pion
# `data_dir_for`). Its host's default, %LOCALAPPDATA%\<app id>, is the Electron app's Velopack install folder, which
# its uninstaller removes whole. Whether the host can use the folder is the host's to say, as the app starts
# (src/host_data.pion); here only that it is the agreed one and under no install folder. An own build names none: its
# host keeps its data where it always has, %LOCALAPPDATA%\<app id>, its shaders where INVAR_SHADERS says.
$DataDir = if ($Identity -ceq "inherit") { "%LOCALAPPDATA%\Comma\$AppId\$Channel\host" } else { "" }
function Test-DataDir([string]$Raw, [string]$What) {
  # (either separator: the host takes / as \)
  $low = ($Raw -replace '/', '\').ToLowerInvariant().TrimEnd('\') + "\"
  foreach ($installed in @("%LOCALAPPDATA%\$ElectronId\", "%LOCALAPPDATA%\Programs\$InstallName\")) {
    if ($low.StartsWith($installed.ToLowerInvariant())) { throw "package-win: $What INVAR_DATA_DIR '$Raw' is under the install folder $installed" }
  }
}
if ($DataDir) { Test-DataDir $DataDir "this build's" }

# NSIS's VIProductVersion takes four numbers: the version's leading numbers, the build number last.
$NumericVersion = (($Version -split '[^0-9]+' | Where-Object { $_ -ne "" } | Select-Object -First 3) + @("0", "0", "0") | Select-Object -First 3) -join "."
# The program's version resource (assets/comma.rc VERSIONINFO) takes four numbers as the Electron program's does
# (@electron/packager's resedit, parseVersionString): the version's first four dot-separated parts, each its leading
# digits (2.0.0-pion.7 is 2,0,0,7), 0 where there are none.
$RcNumbers = @(($Version -split '\.' | Select-Object -First 4 | ForEach-Object { if ($_ -match '^[0-9]+') { [long]$Matches[0] } else { 0 } }) + @(0, 0, 0, 0) | Select-Object -First 4)
if (@($RcNumbers | Where-Object { $_ -gt 65535 }).Count -ne 0) { throw "package-win: -Version '$Version' has a part over 65535, which a version resource cannot hold" }
$Utf8 = New-Object System.Text.UTF8Encoding($false)
# The Electron installer this replaces (Comma-1.0.23-staging.5517-Setup.exe), in MiB.
$ElectronSetupMiB = 271.0

# The program: built here, or the one given.
$Name = "Comma-windows-x86_64"
$Pkg = Join-Path $OutDir $Name
if ($Exe) {
  # Resolve and validate -Exe before any deletion under $OutDir: reject inputs inside $OutDir (including $Pkg),
  # then clean $Pkg and copy once directly into $Pkg\$ExeName (the caller's $Exe is never modified or deleted).
  $Unstripped = (Resolve-Path -LiteralPath $Exe).Path
  $OutPrefix = $OutDir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
  if ($Unstripped.StartsWith($OutPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "package-win: -Exe '$Unstripped' must not be inside -OutDir '$OutDir'"
  }
  if (Test-Path -LiteralPath $Pkg) { Remove-Item -Recurse -Force -LiteralPath $Pkg }
  New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources") | Out-Null
  $Program = Join-Path $Pkg $ExeName
  Copy-Item -LiteralPath $Unstripped -Destination $Program -Force
} else {
  $Unstripped = Join-Path $OutDir "comma_desktop.unstripped.exe"
  if (-not $env:PIONC) { throw "package-win: set PIONC to pionc2.exe, or pass -Exe" }
  # The program's resources for this channel and build (assets/comma.rc, assets/invar.env), put back after the build.
  $RcFile = Join-Path $Here "assets/comma.rc"
  $EnvFile = Join-Path $Here "assets/invar.env"
  $RcWas = [System.IO.File]::ReadAllText($RcFile)
  $EnvWas = [System.IO.File]::ReadAllText($EnvFile)
  try {
    # (the icon, and the version resource's names and version: each line there once, or the build stops)
    $Rc = $RcWas
    $RcValues = [ordered]@{ 'icons/prod/icon\.ico' = "icons/$Channel/icon.ico"
      '(?m)^FILEVERSION .*$' = "FILEVERSION $($RcNumbers -join ',')"; '(?m)^PRODUCTVERSION .*$' = "PRODUCTVERSION $($RcNumbers -join ',')" }
    foreach ($k in @("FileDescription", "ProductName", "InternalName")) { $RcValues["VALUE `"$k`", `"[^`"]*`""] = "VALUE `"$k`", `"$AppName`"" }
    foreach ($k in @("FileVersion", "ProductVersion")) { $RcValues["VALUE `"$k`", `"[^`"]*`""] = "VALUE `"$k`", `"$Version`"" }
    $RcValues['VALUE "OriginalFilename", "[^"]*"'] = "VALUE `"OriginalFilename`", `"$ExeName`""
    foreach ($pattern in $RcValues.Keys) {
      $n = ([regex]::Matches($Rc, $pattern)).Count
      if ($n -ne 1) { throw "package-win: assets/comma.rc has $n lines matching '$pattern', not one" }
      $Rc = [regex]::Replace($Rc, $pattern, $RcValues[$pattern].Replace('$', '$$'))
    }
    [System.IO.File]::WriteAllText($RcFile, $Rc, $Utf8)
    # (an inheriting build: INVAR_DATA_DIR and no INVAR_SHADERS, which would win over it and keep the shaders apart, in
    # Invar's strict mode (INVAR_DATA_DIR_ONLY=1; MBUI_DATA_DIR_ONLY is its old name: where the folder cannot be used,
    # nothing written to the default one, the install folder: src/host_data.pion); an own build: its shaders' folder, as
    # before)
    $Where = if ($DataDir) { @("INVAR_DATA_DIR=$DataDir", "INVAR_DATA_DIR_ONLY=1") } else { @("INVAR_SHADERS=%LOCALAPPDATA%\$InstallName\shaders") }
    $Settings = @($EnvWas -split "`r?`n" | Where-Object { $_ -ne "" -and $_ -notmatch '^(MBUI|INVAR)_(APP_ID|APP_NAME|SCHEMES|BUILD|SHADERS|DATA_DIR|DATA_DIR_ONLY)=' }) +
      @("INVAR_APP_ID=$AppId", "INVAR_APP_NAME=$AppName", "INVAR_SCHEMES=$Scheme", "INVAR_BUILD=$VersionCode") + $Where
    [System.IO.File]::WriteAllText($EnvFile, (($Settings -join "`n") + "`n"), $Utf8)
    Invoke-Checked $env:PIONC @("build", "--release", "-o", ($Unstripped -replace '\\', '/'), ($Here -replace '\\', '/'))
  } finally {
    [System.IO.File]::WriteAllText($RcFile, $RcWas, $Utf8)
    [System.IO.File]::WriteAllText($EnvFile, $EnvWas, $Utf8)
  }
  $Program = Join-Path $OutDir "comma_desktop.exe"
  Copy-Item -LiteralPath $Unstripped -Destination $Program -Force
}
$Stripped = $false
$Strip = ""
if (-not $SkipStrip) {
  $Strip = Find-Tool "llvm-strip" @("C:\Program Files\LLVM\bin\llvm-strip.exe")
  if ($Strip) {
    Invoke-Checked $Strip @("--strip-all", $Program)
    $Stripped = $true
  } else {
    Write-Host "package-win: no llvm-strip, the program is kept as built"
  }
}

# Velopack's lifecycle hooks (`--veloapp-updated` and the others) answered with exit 0 before anything starts: no data
# directory, no window, no station (src/opts.pion `velopack_hook`).
$HookHome = Join-Path $OutDir "veloapp-hook-home"
if (Test-Path -LiteralPath $HookHome) { Remove-Item -Recurse -Force -LiteralPath $HookHome }
New-Item -ItemType Directory -Force -Path $HookHome | Out-Null
# Runs the program with $Arguments, its home folders $HookHome and its own INVAR_ENV (none from this environment), for at
# most 5 s (Velopack waits 15 s for a hook and kills it after): its exit code and what it wrote, or it is killed and
# the packing stops.
function Invoke-Program([string[]]$Arguments) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $Program
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  foreach ($a in $Arguments) { $null = $psi.ArgumentList.Add($a) }
  foreach ($k in @("LOCALAPPDATA", "APPDATA", "USERPROFILE")) { $psi.Environment[$k] = $HookHome }
  foreach ($k in @("APP_ID", "APP_NAME", "SCHEMES", "SHADERS", "DATA_DIR", "DATA_DIR_ONLY")) {
    foreach ($pre in @("INVAR_", "MBUI_")) { $null = $psi.Environment.Remove("$pre$k") }
  }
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
$SaidId = ""; $SaidShaders = ""; $SaidDataDir = ""; $SaidDataDirOnly = ""
foreach ($line in ($said.Said -split "`r?`n")) {
  if ($line.StartsWith("app_id=")) { $SaidId = $line.Substring(7) }
  if ($line.StartsWith("shaders=")) { $SaidShaders = $line.Substring(8) }
  if ($line.StartsWith("data_dir=")) { $SaidDataDir = $line.Substring(9) }
  if ($line.StartsWith("data_dir_only=")) { $SaidDataDirOnly = $line.Substring(14) }
}
# (an own program given with -Exe keeps the committed assets' identity, the production one, whatever -Channel: as
# before; an inheriting one must be this channel's)
$Packed = if ($SaidId -cin @("surf.comma.desktop.pion", "surf.comma.desktop.pion.staging")) { "own" }
  elseif ($SaidId -cin @("surf.comma.desktop", "surf.comma.desktop.staging")) { "inherit" }
  else { throw "package-win: the program was built as '$SaidId', neither Comma's own identity nor the Electron app's" }
if ($Packed -cne $Identity) { throw "package-win: -Identity $Identity, but the program says it is '$SaidId' ($Packed)" }
if ($Packed -ceq "inherit" -and $SaidId -cne $ElectronId) { throw "package-win: -Channel $Channel, but the program was built as '$SaidId'" }
# (where the program itself says its host keeps its data, as packed: an inheriting program, made here or given with -Exe,
# in the agreed folder for its channel, in Invar's strict mode and no INVAR_SHADERS keeping the shaders apart; an own
# program in its host's default folder, no INVAR_DATA_DIR and no strict mode)
if ($Packed -ceq "inherit") {
  if ($SaidShaders -ne "") { throw "package-win: the program keeps its shaders apart ('$SaidShaders'): no INVAR_SHADERS beside INVAR_DATA_DIR" }
  if ($SaidDataDir -cne $DataDir) { throw "package-win: the program keeps its data in '$SaidDataDir', not '$DataDir'" }
  if ($SaidDataDirOnly -cne "1") { throw "package-win: the program is not packed with INVAR_DATA_DIR_ONLY=1 ('$SaidDataDirOnly'): its host could write to the install folder" }
  Test-DataDir $SaidDataDir "the program's"
} elseif ($SaidDataDir -ne "") {
  throw "package-win: an own program names INVAR_DATA_DIR ('$SaidDataDir'): its host keeps its data in %LOCALAPPDATA%\$SaidId"
} elseif ($SaidDataDirOnly -ne "") {
  throw "package-win: an own program is packed in Invar's strict mode ('$SaidDataDirOnly'): its host keeps its data in %LOCALAPPDATA%\$SaidId"
}
Remove-Item -Recurse -Force -LiteralPath $HookHome
# The name Windows shows for the program (the taskbar, Task Manager, the firewall prompt, "Open with"): its version
# resource's FileDescription, else its file's name. It must be the channel's name of the identity the program says it
# has, and a program built here must carry this build's version. A program given with -Exe keeps the version it was
# built with: the committed assets' (0.1.1, production's names) unless package-win.ps1 built it.
$Info = (Get-Item -LiteralPath $Program).VersionInfo
$SaidName = if ($SaidId -cin @("surf.comma.desktop.pion.staging", "surf.comma.desktop.staging")) { "Comma Staging" } else { "Comma" }
Write-Host "version_info FileDescription='$($Info.FileDescription)' ProductName='$($Info.ProductName)' ProductVersion='$($Info.ProductVersion)' FileVersion='$($Info.FileVersion)' OriginalFilename='$($Info.OriginalFilename)' CompanyName='$($Info.CompanyName)'"
if ($Info.FileDescription -cne $SaidName -or $Info.ProductName -cne $SaidName) {
  throw "package-win: the program is named '$($Info.FileDescription)' / '$($Info.ProductName)' (FileDescription / ProductName), not '$SaidName'"
}
if (-not $Exe -and $Info.ProductVersion -cne $Version) { throw "package-win: the program's ProductVersion is '$($Info.ProductVersion)', not '$Version'" }

$phase = [Diagnostics.Stopwatch]::StartNew()
# Comma's fonts as TrueType, and their licence.
$Fonts = Join-Path $OutDir "fonts"
New-Item -ItemType Directory -Force -Path $Fonts | Out-Null
Write-PackageFonts $Clients $Fonts $FontDir
Copy-Item -LiteralPath (Join-Path $Clients "packages/ui/src/fonts/LICENSE.txt") -Destination (Join-Path $Fonts "LICENSE.txt") -Force
# (KaTeX's faces are in the program itself, comma_ui/src/equation.pion)
Copy-Item -LiteralPath (Join-Path $Clients "pion/packages/comma_ui/assets/KaTeX-LICENSE.txt") -Destination (Join-Path $Fonts "KaTeX-LICENSE.txt") -Force
# (the installer's icon is the program's: a program given with -Exe carries the committed assets' prod icon)
$Icon = Join-Path $Clients "apps/electron/build/icons/$(if ($Exe) { "prod" } else { $Channel })/icon.ico"

if ($env:GITHUB_ACTIONS) { Write-Host "package fonts $($phase.ElapsedMilliseconds)ms" }
# The build's identity (src/release.pion), beside the fonts.
$BuildJson = Join-Path $OutDir "build.json"
# (an inheriting build updates only from its official HTTPS feed base: one without it never updates, so it is not packed,
# unless -DrillOnly says it is for a local drill, whose feed comes from the drill's own file and never from build.json)
$FeedBase = $(if ($env:COMMA_FEED_BASE) { $env:COMMA_FEED_BASE } else { "" })
if ($Identity -ceq "inherit") {
  if ($DrillOnly) {
    if ($FeedBase) { throw "package-win: -DrillOnly packs no feed base (COMMA_FEED_BASE is '$FeedBase')" }
  } elseif ($FeedBase -notmatch '^https://[^/]+') {
    throw "package-win: an inheriting build needs COMMA_FEED_BASE as an https:// base (got '$FeedBase'); -DrillOnly for a local drill"
  }
} elseif ($DrillOnly) {
  throw "package-win: -DrillOnly is for -Identity inherit"
}
# (the release's PostHog project key and host, COMMA_POSTHOG_KEY and COMMA_POSTHOG_HOST: "" when not given, and the app
# then sends no analytics; never printed. The commit: COMMA_BUILD_SHA, else GITHUB_SHA, else this checkout's HEAD;
# "unknown" unless 40 hex.)
$BuildSha = $(if ($env:COMMA_BUILD_SHA) { $env:COMMA_BUILD_SHA } elseif ($env:GITHUB_SHA) { $env:GITHUB_SHA } else { "$(git -C $Clients rev-parse HEAD 2> $null)" })
if ($BuildSha -cnotmatch '^[0-9a-f]{40}$') { $BuildSha = "unknown" }
$Build = [ordered]@{ version = $Version; versionCode = [int]$VersionCode; channel = $Channel; feedBase = $FeedBase; identity = $Packed
  posthogKey = "$env:COMMA_POSTHOG_KEY"; posthogHost = "$env:COMMA_POSTHOG_HOST"; buildSha = $BuildSha }
# (the public keys the update feed is signed with, base64: the one in use and the one a rotation goes to. None: the
# build takes no signed feed, so it has no updates, and an inheriting one stays with Velopack)
if ($env:COMMA_UPDATE_NEXT_PUBLIC_KEY -and -not $env:COMMA_UPDATE_PUBLIC_KEY) { throw "package-win: COMMA_UPDATE_NEXT_PUBLIC_KEY without COMMA_UPDATE_PUBLIC_KEY" }
# (32 bytes in canonical base64, as publish-release.mjs checks: the app takes no feed at all over one malformed key)
foreach ($updateKeyVar in "COMMA_UPDATE_PUBLIC_KEY", "COMMA_UPDATE_NEXT_PUBLIC_KEY") {
  $updateKeyText = [Environment]::GetEnvironmentVariable($updateKeyVar)
  if ($updateKeyText -and $updateKeyText -cnotmatch '^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=\z') { throw "package-win: $updateKeyVar is no Ed25519 public key (32 bytes in base64)" }
}
if ($env:COMMA_UPDATE_PUBLIC_KEY) {
  $Build.updateKeys = [ordered]@{ active = $env:COMMA_UPDATE_PUBLIC_KEY }
  if ($env:COMMA_UPDATE_NEXT_PUBLIC_KEY) { $Build.updateKeys.next = $env:COMMA_UPDATE_NEXT_PUBLIC_KEY }
}
[System.IO.File]::WriteAllText($BuildJson, (($Build | ConvertTo-Json) + "`n"), $Utf8)

# The portable folder and its zip.
if (-not $Exe) {
  if (Test-Path -LiteralPath $Pkg) { Remove-Item -Recurse -Force -LiteralPath $Pkg }
  New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources") | Out-Null
  Copy-Item -LiteralPath $Program -Destination (Join-Path $Pkg $ExeName)
}
Copy-Item -Recurse -LiteralPath $Fonts -Destination (Join-Path $Pkg "resources/fonts")
# (Blender's bridge script and render job, the Electron app's own: installed into Blender by src/blender_serve.pion)
New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources/blender") | Out-Null
foreach ($n in @("comma_bridge.py", "render_job.py")) {
  Copy-Item -LiteralPath (Join-Path $Clients "apps/electron/src/main/modules/blender/$n") -Destination (Join-Path $Pkg "resources/blender/$n")
}
# (the notification and request sounds: notificationSound.ts, played by src/desk.pion)
New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "resources/sounds") | Out-Null
foreach ($n in @("notification", "request")) {
  Copy-Item -LiteralPath (Join-Path $Clients "packages/app/src/components/notifications/assets/$n.wav") -Destination (Join-Path $Pkg "resources/sounds/$n.wav")
}
# The onboarding's intro and click (OnboardingSound.tsx), the Electron app's Opus files made 48 kHz stereo 16-bit WAV,
# played by src/onboarding_window.pion through the host's stream audio. Fail fast if ffmpeg or the source assets are
# missing so a Windows package is never shipped silently without onboarding audio.
$phase = [Diagnostics.Stopwatch]::StartNew()
Write-PackageAudio $Clients (Join-Path $Pkg "resources/sounds") $AudioDir
if ($env:GITHUB_ACTIONS) { Write-Host "package audio $($phase.ElapsedMilliseconds)ms" }
Copy-Item -LiteralPath $BuildJson -Destination (Join-Path $Pkg "resources/build.json")

# Bundle headless background daemons (comma-station, synch.exe, cua-driver.exe) aligned with helpers_host.pion & local_station.pion.
$IsStagingFull = $StagingFull.IsPresent -or ($env:COMMA_STAGING_FULL -eq "1")
$StationReq = $IsStagingFull -or ($env:COMMA_STATION_REQUIRED -eq "1")
$SynchReq = $IsStagingFull -or ($env:COMMA_SYNCH_REQUIRED -eq "1")
$CuaReq = $IsStagingFull -or ($env:COMMA_CUA_DRIVER_REQUIRED -eq "1")
$SkydiveReq = $IsStagingFull -or ($env:COMMA_SKYDIVE_REQUIRED -eq "1")

# Where the station release and Cua Driver go. An inheriting build takes the Electron app's place (its `current\`), so it
# lays them out as the Electron app did: Windows Firewall keeps a program's allow rule by its path, and a program moved
# elsewhere asks again. The Electron app: forge.config.ts:199-200 (`dist/native` -> `resources\native`),
# connector.ts:591 (`resources\native\station`), connector.ts:599-606 and build-native.ts:707
# (`native\win32\x64\native\windows\cua-driver.exe`). An own build keeps its layout.
$StationRoot = if ($Identity -ceq "inherit") { "resources/native/station" } else { "resources" }
$CuaRoot = if ($Identity -ceq "inherit") { "resources/native/win32/x64/native/windows" } else { "resources/native/win32/x64" }
if (-not $StationBundle -and $env:COMMA_STATION_BUNDLE) { $StationBundle = $env:COMMA_STATION_BUNDLE }
if (-not $QccDriverBin -and $env:COMMA_QCC_DRIVER_BIN) { $QccDriverBin = $env:COMMA_QCC_DRIVER_BIN }
if (-not $StationPionBin -and $env:COMMA_STATION_PION_BIN) { $StationPionBin = $env:COMMA_STATION_PION_BIN }
if ($Channel -cne "staging" -and ($QccDriverBin -or $StationPionBin)) {
  throw "package-win: -QccDriverBin and -StationPionBin are staging-only (got -Channel '$Channel')"
}
if (($QccDriverBin -or $StationPionBin) -and -not $StationBundle) {
  throw "package-win: -QccDriverBin and -StationPionBin require -StationBundle"
}
$StationBytes = [long]0
if ($StationBundle) {
  $stLauncher = Join-Path $StationBundle "mesh/target/release/comma-station.exe"
  $stNode = Join-Path $StationBundle "node/node.exe"
  $stMain = Join-Path $StationBundle "station/main.js"
  if (-not (Test-Path -LiteralPath $stLauncher) -or -not (Test-Path -LiteralPath $stNode) -or -not (Test-Path -LiteralPath $stMain)) {
    throw "package-win: incomplete comma-station bundle at $StationBundle (required: mesh/target/release/comma-station.exe, node/node.exe, station/main.js)"
  }
  $stRoot = Join-Path $Pkg $StationRoot
  $dstMesh = Join-Path $stRoot "mesh/target/release"
  New-Item -ItemType Directory -Force -Path $dstMesh | Out-Null
  Copy-Item -LiteralPath $stLauncher -Destination (Join-Path $dstMesh "comma-station.exe") -Force
  $stHidden = Join-Path $StationBundle "mesh/target/release/comma-station-w.exe"
  if (Test-Path -LiteralPath $stHidden) {
    Copy-Item -LiteralPath $stHidden -Destination (Join-Path $dstMesh "comma-station-w.exe") -Force
  }
  Copy-Item -Recurse -Force -LiteralPath (Join-Path $StationBundle "node") -Destination (Join-Path $stRoot "node")
  Copy-Item -Recurse -Force -LiteralPath (Join-Path $StationBundle "station") -Destination (Join-Path $stRoot "station")
  $stStationDir = Join-Path $stRoot "station"
  if ($Channel -ceq "staging") {
    $QccReq = $IsStagingFull -or ($env:COMMA_QCC_DRIVER_REQUIRED -eq "1")
    $PionStationReq = $IsStagingFull -or ($env:COMMA_STATION_PION_REQUIRED -eq "1")
    if ($QccDriverBin) {
      if (-not (Test-Path -LiteralPath $QccDriverBin) -or (SizeOf $QccDriverBin) -le 0) {
        throw "package-win: comma-qcc-driver.exe missing or empty at $QccDriverBin"
      }
      Copy-Item -LiteralPath $QccDriverBin -Destination (Join-Path $stStationDir "comma-qcc-driver.exe") -Force
    } elseif ($QccReq -and (-not (Test-Path -LiteralPath (Join-Path $stStationDir "comma-qcc-driver.exe")) -or (SizeOf (Join-Path $stStationDir "comma-qcc-driver.exe")) -le 0)) {
      throw "package-win: staging full build requires comma-qcc-driver.exe (-QccDriverBin / COMMA_QCC_DRIVER_BIN)"
    }
    if ($StationPionBin) {
      if (-not (Test-Path -LiteralPath $StationPionBin) -or (SizeOf $StationPionBin) -le 0) {
        throw "package-win: comma-station-pion.exe missing or empty at $StationPionBin"
      }
      Copy-Item -LiteralPath $StationPionBin -Destination (Join-Path $stStationDir "comma-station-pion.exe") -Force
    } elseif ($PionStationReq -and (-not (Test-Path -LiteralPath (Join-Path $stStationDir "comma-station-pion.exe")) -or (SizeOf (Join-Path $stStationDir "comma-station-pion.exe")) -le 0)) {
      throw "package-win: staging full build requires comma-station-pion.exe (-StationPionBin / COMMA_STATION_PION_BIN)"
    }
  }
  $stBin = Join-Path $StationBundle "bin"
  if (Test-Path -LiteralPath $stBin) {
    Copy-Item -Recurse -Force -LiteralPath $stBin -Destination (Join-Path $stRoot "bin")
  }
  $stVer = Join-Path $StationBundle "VERSION"
  if (Test-Path -LiteralPath $stVer) {
    Copy-Item -LiteralPath $stVer -Destination (Join-Path $stRoot "VERSION") -Force
  }
  $stDirs = @("mesh", "node", "station", "bin") | ForEach-Object { Join-Path $stRoot $_ } | Where-Object { Test-Path -LiteralPath $_ }
  $StationBytes = ((Get-ChildItem -LiteralPath $stDirs -Recurse -File | Measure-Object -Sum Length).Sum)
  if (Test-Path -LiteralPath (Join-Path $stRoot "VERSION")) { $StationBytes += (SizeOf (Join-Path $stRoot "VERSION")) }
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

$phase = [Diagnostics.Stopwatch]::StartNew()
if (-not $SkydiveHost -and $env:COMMA_SKYDIVE_HOST) { $SkydiveHost = $env:COMMA_SKYDIVE_HOST }
$prebuiltSkydiveHost = Join-Path $Clients "apps/electron/dist/native/win32/x64/SkydiveHost.exe"
if (-not $SkydiveHost -and (Test-Path -LiteralPath $prebuiltSkydiveHost)) { $SkydiveHost = $prebuiltSkydiveHost }
if (-not $SkydiveHost -and $env:COMMA_SKYDIVE_FETCH -ne "0" -and (Get-Command node -ErrorAction SilentlyContinue)) {
  $skydiveStage = Join-Path $OutDir "skydive-release"
  $fetchArgs = @(
    (Join-Path $Clients "scripts/fetch-skydive-release.mjs"),
    "--platform", "win32",
    "--arch", "x64",
    "--out-dir", $skydiveStage
  )
  & node @fetchArgs
  if ($LASTEXITCODE -eq 0) {
    $SkydiveHost = Join-Path $skydiveStage "SkydiveHost.exe"
  } elseif ($SkydiveReq) {
    throw "package-win: failed to fetch pinned Skydive release for win32/x64 (exit $LASTEXITCODE)"
  }
  $global:LASTEXITCODE = 0
}
if ($SkydiveHost) {
  if (-not (Test-Path -LiteralPath $SkydiveHost)) { throw "package-win: SkydiveHost.exe not found at $SkydiveHost" }
  $nativeWin = Join-Path $Pkg "resources/native/win32/x64"
  New-Item -ItemType Directory -Force -Path $nativeWin | Out-Null
  Copy-Item -LiteralPath $SkydiveHost -Destination (Join-Path $nativeWin "SkydiveHost.exe") -Force
  $skydiveNotices = Join-Path (Split-Path -Parent $SkydiveHost) "THIRD_PARTY_NOTICES"
  if (Test-Path -LiteralPath $skydiveNotices) {
    Copy-Item -LiteralPath $skydiveNotices -Destination (Join-Path $nativeWin "THIRD_PARTY_NOTICES") -Force
  }
} elseif ($SkydiveReq) {
  throw "package-win: COMMA_SKYDIVE_REQUIRED / -StagingFull set but SkydiveHost.exe missing (pass -SkydiveHost or allow fetch-skydive-release.mjs)"
} else {
  Write-Host "package-win: note: SkydiveHost not bundled (pass -SkydiveHost or run with fetch-skydive-release.mjs)"
}

if ($env:GITHUB_ACTIONS) { Write-Host "package skydive $($phase.ElapsedMilliseconds)ms" }
if (-not $CuaDriverDir -and $env:COMMA_CUA_DRIVER_DIR) { $CuaDriverDir = $env:COMMA_CUA_DRIVER_DIR }
$CuaBytes = [long]0
if ($CuaDriverDir) {
  $cuaExe = Join-Path $CuaDriverDir "cua-driver.exe"
  if (-not (Test-Path -LiteralPath $cuaExe)) { throw "package-win: cua-driver.exe not found in $CuaDriverDir" }
  $cuaDst = Join-Path $Pkg $CuaRoot
  New-Item -ItemType Directory -Force -Path $cuaDst | Out-Null
  foreach ($f in @("cua-driver.exe", "cua-driver-uia.exe", "cua-cursor-theme.exe")) {
    $src = Join-Path $CuaDriverDir $f
    if (Test-Path -LiteralPath $src) {
      $dst = Join-Path $cuaDst $f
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
    Copy-Item -Recurse -Force -LiteralPath $themesSrc -Destination (Join-Path $cuaDst "cursor-themes")
    $CuaBytes += ((Get-ChildItem -LiteralPath (Join-Path $cuaDst "cursor-themes") -Recurse -File | Measure-Object -Sum Length).Sum)
  } elseif ($CuaReq) {
    throw "package-win: COMMA_CUA_DRIVER_REQUIRED / -StagingFull set but cursor-themes/comma.brand.cua-theme missing in $CuaDriverDir"
  }
} elseif ($CuaReq) {
  throw "package-win: COMMA_CUA_DRIVER_REQUIRED / -StagingFull set but cua-driver directory not provided (-CuaDriverDir / COMMA_CUA_DRIVER_DIR)"
}

# An inheriting build updates through the Velopack install it lives in (src/velopack.pion), with Velopack's own C
# library loaded at run time from the program's folder: velopack_libc 1.2.0 (the release the bridge's vpk is), taken
# from -VelopackLibc (COMMA_VELOPACK_LIBC: the release's velopack_libc_1.2.0.zip) or downloaded from that release, and
# packed only when the zip and the DLL in it are the ones pinned here; with Velopack's licence beside it. An inheriting
# build without it would never update, so it is not packed. An own build has no use for it.
$VelopackZipSha = "547262ed7a1ab1ff62f580aa53851ede2f1a451ac61b8974eb7bc01117488835"
$VelopackDllSha = "c36d8b984639a8af9d3397088d3ffb8213fe1bd0917f555cf0c6e33f014403ec"
$VelopackDllName = "velopack_libc_win_x64_msvc.dll"
$VelopackBytes = [long]0
$HelperBytes = [long]0
if ($Identity -ceq "inherit") {
  if (-not $VelopackLibc -and $env:COMMA_VELOPACK_LIBC) { $VelopackLibc = $env:COMMA_VELOPACK_LIBC }
  $vpZip = $VelopackLibc
  if (-not $vpZip) {
    $vpZip = Join-Path $OutDir "velopack_libc_1.2.0.zip"
    Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/velopack/velopack/releases/download/1.2.0/velopack_libc_1.2.0.zip" -OutFile $vpZip
  }
  if (-not (Test-Path -LiteralPath $vpZip)) { throw "package-win: velopack_libc zip not found at $vpZip" }
  $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $vpZip).Hash.ToLowerInvariant()
  if ($got -cne $VelopackZipSha) { throw "package-win: $vpZip is not velopack_libc 1.2.0 (sha256 $got)" }
  $vpDir = Join-Path $OutDir "velopack_libc_1.2.0"
  if (Test-Path -LiteralPath $vpDir) { Remove-Item -Recurse -Force -LiteralPath $vpDir }
  Expand-Archive -LiteralPath $vpZip -DestinationPath $vpDir
  $vpDll = Join-Path $vpDir "lib/$VelopackDllName"
  $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $vpDll).Hash.ToLowerInvariant()
  if ($got -cne $VelopackDllSha) { throw "package-win: $vpDll is not the pinned build (sha256 $got)" }
  Copy-Item -LiteralPath $vpDll -Destination (Join-Path $Pkg $VelopackDllName) -Force
  New-Item -ItemType Directory -Force -Path (Join-Path $Pkg "licenses") | Out-Null
  Copy-Item -LiteralPath (Join-Path $Here "assets/third_party/velopack/LICENSE") -Destination (Join-Path $Pkg "licenses/velopack.txt") -Force
  $VelopackBytes = SizeOf (Join-Path $Pkg $VelopackDllName)
  Remove-Item -Recurse -Force -LiteralPath $vpDir
  # Invar's update helper beside the program, under the name src/fixed_layout.pion looks for.
  if (-not $UpdateHelper -and $env:COMMA_UPDATE_HELPER) { $UpdateHelper = $env:COMMA_UPDATE_HELPER }
  if (-not $UpdateHelper) {
    if (-not $env:PIONC) { throw "package-win: an inheriting build needs its update helper: set PIONC, or pass -UpdateHelper" }
    $UpdateHelper = Join-Path $OutDir "invar-updater.exe"
    Invoke-Checked $env:PIONC @("build", "--release", "-o", ($UpdateHelper -replace '\\', '/'), ((Join-Path $Clients "pion/packages/comma_update_helper") -replace '\\', '/'))
  }
  if (-not (Test-Path -LiteralPath $UpdateHelper -PathType Leaf)) { throw "package-win: no update helper at $UpdateHelper" }
  $HelperPath = Join-Path $Pkg "invar-updater.exe"
  Copy-Item -LiteralPath $UpdateHelper -Destination $HelperPath -Force
  if ($Strip) { Invoke-Checked $Strip @("--strip-all", $HelperPath) }
  $HelperSaid = "$(& $HelperPath --version)"
  if ($LASTEXITCODE -ne 0 -or $HelperSaid -notmatch 'fixed-layout') { throw "package-win: the update helper cannot update the fixed layout ('$HelperSaid')" }
  $HelperBytes = SizeOf $HelperPath
}

if ($Channel -cne "staging") {
  $leaks = Get-ChildItem -Path $Pkg -Recurse -File -Force -ErrorAction Stop |
    Where-Object { $_.Name -ieq "comma-qcc-driver.exe" -or $_.Name -ieq "comma-station-pion.exe" }
  if ($leaks) {
    $leakPaths = ($leaks | ForEach-Object { $_.FullName }) -join ", "
    throw "package-win: prod channel must not ship staging-only binaries (found: $leakPaths)"
  }
}

$Zip = Join-Path $OutDir "$Name.zip"
$Installer = $Identity -eq "own"
$Setup = Join-Path $OutDir "$Name-Setup.exe"
# (what an earlier packing in this folder left under these names: an inheriting build makes none of them)
foreach ($f in @($Zip, $Setup)) { if (Test-Path -LiteralPath $f) { Remove-Item -Force -LiteralPath $f } }

# The installer: per user (%LOCALAPPDATA%\Programs\<install name>), Start menu shortcut, uninstaller, solid LZMA. It is
# also what the app's updater runs (Invar's win_update.h): `--updated /S` puts the new build in place as the app quits;
# `--force-run` then opens it (update-wait-check.ps1 runs it so on Windows). It writes over the folder in use, so it
# writes nothing until every program and library of the package already there can be written. `--wait-pid <n>` (the
# quitting app, as Restart now runs it) is waited for first, 30 s, through one handle and only when its image is this
# folder's Comma.exe; still there, it is ended. By hand, the folder is then waited for 30 s and nothing else is ended.
# As an update (`--updated`), the folder is waited for 5 s; then, only when one look at the processes running says for
# certain that no Comma.exe of the folder runs (one that runs is an app opened again, not the one that asked: it and its
# helpers are left; one that cannot be told counts as running; an app opened after that look is not seen), each other
# program of the package still held is ended where a process runs that very file (its image path read, and the process
# ended, through one handle; none ended once 5 s have gone): a helper the quit left running (the Drive node, the
# station's Node). The folder is then waited for until
# 40 s have gone since the 5 s began. One still not free by then: nothing is written, and with `--force-run` the app
# there is opened again (its next start offers the update again). A file that cannot be written after that (taken
# again, or one that is not a program or library) stops the install with a non-zero exit: no version, no uninstall
# entry, nothing opened (the folder may hold part of each build; putting it back would need the new build in a folder
# of its own first).
$MakeNsis = if ($Installer) { Find-Tool "makensis" @("${env:ProgramFiles(x86)}\NSIS\makensis.exe", "$env:ProgramFiles\NSIS\makensis.exe") } else { "" }
if ($Installer -and -not $MakeNsis) { throw "package-win: makensis not found (install NSIS)" }
$Nsi = Join-Path $OutDir "comma.nsi"
# (each program and library of the package, as the installer looks for it in the folder)
$Probes = (Get-ChildItem -LiteralPath $Pkg -Recurse -File | Where-Object { $_.Extension -in @(".exe", ".dll") } | Sort-Object FullName | ForEach-Object {
  "    StrCpy `$0 `"`$INSTDIR\$($_.FullName.Substring($Pkg.Length + 1))`"`n    Call Probe"
}) -join "`n"
# (each program of the package but Comma.exe: held as an update begins, the processes running it are ended)
$Ends = (Get-ChildItem -LiteralPath $Pkg -Recurse -File -Filter *.exe | Where-Object { $_.FullName -ne (Join-Path $Pkg "Comma.exe") } | Sort-Object FullName | ForEach-Object {
  "          StrCpy `$0 `"`$INSTDIR\$($_.FullName.Substring($Pkg.Length + 1))`"`n          StrCpy `$Leaf `"$($_.Name)`"`n          Call EndHeld"
}) -join "`n"
$NsisCompressor = if ($Compressor -ceq "off") { "SetCompress off" } elseif ($Compressor -ceq "zlib") { "SetCompressor zlib" } else { "SetCompressor /SOLID lzma" }
@"
Unicode true
$NsisCompressor
OutFile "$Setup"
!include "FileFunc.nsh"
!include "LogicLib.nsh"
Name "$AppName"
Icon "$Icon"
UninstallIcon "$Icon"
RequestExecutionLevel user
InstallDir "`$LOCALAPPDATA\Programs\$InstallName"
ShowInstDetails nevershow
; (a file that cannot be written stops the install, never skipped: silent, a skip says nothing)
AllowSkipFiles off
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
Var Held
; (`$0, a file of the package: held when it is in the folder and cannot be opened for writing; one missing is not
; opened, as opening it to append would make it)
Function Probe
  `${If} `$Held == 0
  `${AndIf} `${FileExists} "`$0"
    ClearErrors
    FileOpen `$1 "`$0" a
    `${If} `${Errors}
      StrCpy `$Held 1
    `${Else}
      FileClose `$1
    `${EndIf}
  `${EndIf}
FunctionEnd
; (until every one is free or `$R5 ms have gone: `$Held 1 if one is still held)
Function AllFree
  System::Call 'kernel32::GetTickCount() i .R6'
  `${Do}
    StrCpy `$Held 0
$Probes
    `${If} `$Held == 0
      `${Break}
    `${EndIf}
    System::Call 'kernel32::GetTickCount() i .R7'
    IntOp `$R7 `$R7 - `$R6
    `${If} `$R7 >= `$R5
      `${Break}
    `${EndIf}
    Sleep 200
  `${Loop}
FunctionEnd
; (`$Snap, a snapshot of the processes, looked through for those named `$Leaf whose image is `$0. `$End 0 asks only
; whether one runs, opening each with the right to read its image alone: `$Ran 1 yes, 0 a certain no, 2 cannot tell (one
; that cannot be opened or read, or a list that broke off). `$End 1 ends each, through the handle its image was read on,
; and waits for it until `$EndBy; at `$EndBy no further one is ended. One whose image cannot be read, or is another, is
; left.)
Var Snap
Var Leaf
Var EndBy
Var End
Var Ran
Function Runs
  StrCpy `$Ran 2
  System::Call '*(&l4, i, i, p, i, i, i, i, i, &w260) p .r1'
  `${If} `$1 = 0
    Return
  `${EndIf}
  System::Call 'kernel32::Process32FirstW(p `$Snap, p r1) i .r2'
  `${If} `$2 <> 0
    StrCpy `$Ran 0
  `${EndIf}
  `${DoWhile} `$2 <> 0
    System::Call '*`$1(i, i, i .r4, p, i, i, i, i, i, &w260 .r3)'
    `${If} `$3 == `$Leaf
      `${If} `$End == 1
        ; (the time left, as a difference: it holds where the tick count wraps)
        System::Call 'kernel32::GetTickCount() i .r7'
        IntOp `$7 `$EndBy - `$7
        `${If} `$7 <= 0
          `${Break}
        `${EndIf}
        ; (SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE)
        System::Call 'kernel32::OpenProcess(i 0x101001, i 0, i r4) p .r5'
      `${Else}
        ; (PROCESS_QUERY_LIMITED_INFORMATION)
        System::Call 'kernel32::OpenProcess(i 0x1000, i 0, i r4) p .r5'
      `${EndIf}
      `${If} `$5 = 0
        `${If} `$End == 0
          StrCpy `$Ran 2
          `${Break}
        `${EndIf}
      `${Else}
        System::Call 'kernel32::QueryFullProcessImageNameW(p r5, i 0, w .r6, *i `${NSIS_MAX_STRLEN}) i .r7'
        `${If} `$7 = 0
          `${If} `$End == 0
            StrCpy `$Ran 2
          `${EndIf}
        `${ElseIf} `$6 == `$0
          `${If} `$End == 0
            StrCpy `$Ran 1
          `${Else}
            ; (its image read, the time left again: none, it is not ended, nor is any after it)
            System::Call 'kernel32::GetTickCount() i .r7'
            IntOp `$7 `$EndBy - `$7
            `${If} `$7 <= 0
              System::Call 'kernel32::CloseHandle(p r5)'
              `${Break}
            `${EndIf}
            System::Call 'kernel32::TerminateProcess(p r5, i 1) i .r7'
            `${If} `$7 <> 0
              System::Call 'kernel32::GetTickCount() i .r7'
              IntOp `$7 `$EndBy - `$7
              `${If} `$7 < 0
                StrCpy `$7 0
              `${EndIf}
              System::Call 'kernel32::WaitForSingleObject(p r5, i r7) i .r7'
            `${EndIf}
          `${EndIf}
        `${EndIf}
        System::Call 'kernel32::CloseHandle(p r5)'
        `${If} `$End == 0
        `${AndIf} `$Ran <> 0
          `${Break}
        `${EndIf}
      `${EndIf}
    `${EndIf}
    ; (the list's end is ERROR_NO_MORE_FILES; another error leaves it broken off)
    System::Call 'kernel32::Process32NextW(p `$Snap, p r1) i .r2 ?e'
    Pop `$8
    `${If} `$2 = 0
    `${AndIf} `$8 <> 18
    `${AndIf} `$End == 0
      StrCpy `$Ran 2
    `${EndIf}
  `${Loop}
  System::Free `$1
FunctionEnd
; (`$0, a program of the package, `$Leaf its name: held (looked at itself, not stopping at another's), the processes
; running it ended)
Function EndHeld
  `${IfNot} `${FileExists} "`$0"
    Return
  `${EndIf}
  ClearErrors
  FileOpen `$1 "`$0" a
  `${IfNot} `${Errors}
    FileClose `$1
    Return
  `${EndIf}
  StrCpy `$End 1
  Call Runs
  StrCpy `$End 0
FunctionEnd
Section
  `${GetParameters} `$R0
  StrCpy `$R5 30000
  StrCpy `$End 0
  StrCpy `$R8 0
  ClearErrors
  `${GetOptions} `$R0 "--updated" `$R1
  `${IfNot} `${Errors}
    StrCpy `$R8 1
  `${EndIf}
  StrCpy `$R1 0
  ClearErrors
  `${GetOptions} `$R0 "--wait-pid" `$R1
  IntOp `$R1 `$R1 + 0
  `${If} `$R1 > 0
    StrCpy `$R5 40000
    ; (SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE; gone, refused or another program: not
    ; waited for, not ended, and the files say whether it is gone)
    System::Call 'kernel32::OpenProcess(i 0x101001, i 0, i R1) p .R3'
    `${If} `$R3 <> 0
      System::Call 'kernel32::QueryFullProcessImageNameW(p R3, i 0, w .R4, *i `${NSIS_MAX_STRLEN}) i .R2'
      `${If} `$R2 <> 0
      `${AndIf} `$R4 == "`$INSTDIR\Comma.exe"
        System::Call 'kernel32::WaitForSingleObject(p R3, i 30000) i .R2'
        ; (WAIT_TIMEOUT)
        `${If} `$R2 = 258
          System::Call 'kernel32::TerminateProcess(p R3, i 1) i .R2'
          `${If} `$R2 <> 0
            System::Call 'kernel32::WaitForSingleObject(p R3, i 5000) i .R2'
          `${EndIf}
        `${EndIf}
      `${EndIf}
      System::Call 'kernel32::CloseHandle(p R3)'
    `${EndIf}
  `${EndIf}
  `${If} `$R8 == 1
    ; (an update: 5 s for the folder's programs to end by themselves, the held helpers ended, then the rest of 40 s)
    System::Call 'kernel32::GetTickCount() i .R9'
    StrCpy `$R5 5000
    Call AllFree
    `${If} `$Held == 1
      System::Call 'kernel32::GetTickCount() i .r0'
      IntOp `$EndBy `$0 + 5000
      ; (the processes running now, one snapshot: an app opened after it is not seen)
      System::Call 'kernel32::CreateToolhelp32Snapshot(i 2, i 0) p .r0'
      StrCpy `$Snap `$0
      `${If} `$Snap <> 0
      `${AndIf} `$Snap <> -1
        ; (a Comma.exe of the folder running, or one that cannot be told: an app opened again, not the one that asked;
        ; nothing is ended)
        StrCpy `$0 "`$INSTDIR\Comma.exe"
        StrCpy `$Leaf "Comma.exe"
        Call Runs
        `${If} `$Ran == 0
$Ends
        `${EndIf}
        System::Call 'kernel32::CloseHandle(p `$Snap)'
      `${EndIf}
    `${EndIf}
    System::Call 'kernel32::GetTickCount() i .R7'
    IntOp `$R7 `$R7 - `$R9
    IntOp `$R5 40000 - `$R7
    `${If} `$R5 < 0
      StrCpy `$R5 0
    `${EndIf}
  `${EndIf}
  Call AllFree
  `${If} `$Held == 1
    ClearErrors
    `${GetOptions} `$R0 "--force-run" `$R1
    `${IfNot} `${Errors}
      Exec '"`$INSTDIR\Comma.exe"'
    `${EndIf}
    SetErrorLevel 2
    Quit
  `${EndIf}
  SetOutPath "`$INSTDIR"
  SetDateSave off
  File /r "$Pkg\*"
  WriteUninstaller "`$INSTDIR\Uninstall.exe"
  CreateShortCut "`$SMPROGRAMS\$AppName.lnk" "`$INSTDIR\Comma.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "DisplayName" "$AppName"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "DisplayIcon" "`$INSTDIR\Comma.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "DisplayVersion" "$Version"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "UninstallString" "`$\"`$INSTDIR\Uninstall.exe`$\""
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\$UninstallKey" "NoRepair" 1
  ; the channel's links (${Scheme}://): the running app is handed each (INVAR_SCHEMES)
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
# Run portable .zip and compressed LZMA NSIS setup concurrently.
function Start-Bg([string]$File, [string[]]$ArgList) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $File
  $psi.UseShellExecute = $false
  foreach ($a in $ArgList) { $null = $psi.ArgumentList.Add($a) }
  [System.Diagnostics.Process]::Start($psi)
}
$Procs = @()
if ($Installer) {
  $py = Find-Tool "python" @()
  if (-not $py) { $py = Find-Tool "python3" @() }
  $archive = Join-Path $Clients "../systems/station/scripts/package-archive.py"
  $Procs += @{ Name = "zip"; Proc = (Start-Bg $py @($archive, $Pkg, $Zip)) }
  $Procs += @{ Name = "makensis"; Proc = (Start-Bg $MakeNsis @("/V2", $Nsi)) }
}
foreach ($item in $Procs) {
  $item.Proc.WaitForExit()
  if ($env:GITHUB_ACTIONS) {
    # Both processes run at once. The wait order does not give their durations.
    $ms = [long]($item.Proc.ExitTime - $item.Proc.StartTime).TotalMilliseconds
    Write-Host "package $($item.Name) ${ms}ms"
    if ($item.Name -in @("makensis", "zip")) {
      try {
        $start = [long]($item.Proc.StartTime.ToUniversalTime() - $packageStart).TotalMilliseconds
        $cpu = [long]$item.Proc.TotalProcessorTime.TotalMilliseconds
        Write-Host "package $($item.Name) cpu=${cpu}ms (+${start}..+$($start + $ms)ms)"
      } catch { Write-Host "package $($item.Name) CPU timing unavailable: $_" }
    }
  }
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
Row $(if ($Stripped) { "comma_desktop.exe (stripped)" } elseif ($SkipStrip) { "comma_desktop.exe (strip skipped)" } else { "comma_desktop.exe (unstripped)" }) (SizeOf $Program)
foreach ($f in Get-ChildItem -LiteralPath $Fonts -File) { Row "font $($f.Name)" $f.Length }
Row "icon.ico (in the program)" (SizeOf $Icon)
if ($StationBytes -gt 0) { Row "comma-station bundle" $StationBytes }
if ($SynchBytes -gt 0) { Row "synch.exe" $SynchBytes }
if ($VelopackBytes -gt 0) { Row $VelopackDllName $VelopackBytes }
if ($HelperBytes -gt 0) { Row "invar-updater.exe" $HelperBytes }
if ($CuaBytes -gt 0) { Row "cua-driver" $CuaBytes }
Row "portable folder (all files)" ((Get-ChildItem -LiteralPath $Pkg -Recurse -File | Measure-Object -Sum Length).Sum)
if ($Installer) {
  Row "$Name.zip" (SizeOf $Zip)
  Row "$Name-Setup.exe" (SizeOf $Setup)
  Write-Host "release_file $Setup"
} else {
  Write-Host "program_folder $Pkg"
}
