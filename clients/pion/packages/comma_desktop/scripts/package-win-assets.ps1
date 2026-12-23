# Both the build helper and the packager use these conversions.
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

function Test-Asset([string]$Path, [long]$Minimum) {
  return (Test-Path -LiteralPath $Path -PathType Leaf) -and (SizeOf $Path) -gt $Minimum
}

function Write-PackageFonts([string]$Clients, [string]$Fonts, [string]$FontDir) {
  foreach ($n in @("InterVariable", "GeistMono-Variable")) {
    $ttf = Join-Path $Fonts "$n.ttf"
    if ($FontDir -and (Test-Asset (Join-Path $FontDir "$n.ttf") 0)) {
      Copy-Item -LiteralPath (Join-Path $FontDir "$n.ttf") -Destination $ttf -Force
    } elseif (-not (Test-Path -LiteralPath $ttf)) {
      $py = Find-Tool "python" @()
      if (-not $py) { $py = Find-Tool "python3" @() }
      Invoke-Checked $py @("-c", "import sys; from fontTools.ttLib import TTFont; f=TTFont(sys.argv[1], recalcTimestamp=False); f.flavor=None; f.save(sys.argv[2])",
        (Join-Path $Clients "packages/ui/src/fonts/$n.woff2"), $ttf)
    }
  }
}

function Write-PackageAudio([string]$Clients, [string]$Sounds, [string]$AudioDir) {
  if ($AudioDir) {
    $files = @("onboarding-intro.wav", "onboarding-click.wav")
    $complete = $true
    foreach ($file in $files) {
      if (-not (Test-Asset (Join-Path $AudioDir $file) 44)) { $complete = $false }
    }
    if ($complete) {
      foreach ($file in $files) { Copy-Item -LiteralPath (Join-Path $AudioDir $file) -Destination $Sounds -Force }
      return
    }
  }
  $Ffmpeg = Find-Tool "ffmpeg" @()
  if (-not $Ffmpeg) {
    $py = Find-Tool "python" @()
    if (-not $py) { $py = Find-Tool "python3" @() }
    if ($py) {
      $cand = (& $py -c "import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())" 2>$null)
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
    $dst = Join-Path $Sounds "onboarding-$n.wav"
    if (-not (Test-Path -LiteralPath $src)) {
      throw "package-win: missing onboarding sound source $src"
    }
    Invoke-Checked $Ffmpeg @("-v", "error", "-y", "-i", $src, "-ar", "48000", "-ac", "2", "-c:a", "pcm_s16le", "-map_metadata", "-1", "-fflags", "+bitexact", "-flags:a", "+bitexact", $dst)
    if (-not (Test-Asset $dst 44)) {
      throw "package-win: packaged onboarding sound is missing or empty: $dst"
    }
  }
}

# The helper can exit at any time. Publish each pair with one rename after both tools exit.
if ($MyInvocation.InvocationName -ne ".") {
  $ErrorActionPreference = "Stop"
  Set-StrictMode -Version Latest
  if ($args.Count -ne 2) { throw "Expected scratch and ready directories" }
  $scratch, $ready = $args
  $clients = (Resolve-Path (Join-Path $PSScriptRoot "../../../..")).Path
  $audio = Join-Path $scratch "audio"
  $fonts = Join-Path $scratch "fonts"
  New-Item -ItemType Directory -Path $audio, $fonts | Out-Null
  Write-PackageAudio $clients $audio ""
  [IO.Directory]::Move($audio, (Join-Path $ready "audio"))
  Write-PackageFonts $clients $fonts ""
  foreach ($name in @("InterVariable.ttf", "GeistMono-Variable.ttf")) {
    if ((SizeOf (Join-Path $fonts $name)) -le 0) { throw "Empty font: $name" }
  }
  [IO.Directory]::Move($fonts, (Join-Path $ready "fonts"))
}
