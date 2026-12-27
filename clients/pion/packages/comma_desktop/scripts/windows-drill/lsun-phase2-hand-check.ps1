# Run the actual hand-check script on the synthetic nupkg from test_candidate_drill.py. Only Windows, its
# programs and the clock are stand-ins. Its temporary files, arguments, process ownership and receipts are real.
param([string]$Package, [string]$Digest, [string]$Interpreter, [string]$BlockingMode = "")
$extraArgs = if ($BlockingMode) { @{ PromptTimeoutSeconds = 1 } } else { @{} }
. (Join-Path $PSScriptRoot "lsun-phase2-hand.ps1") -CandidatePackage $Package -CandidateSha256 $Digest -Python $Interpreter @extraArgs
$startLocal = ${function:Start-Stub}
$startChild = ${function:Start-Program}

function Hold([bool]$Ok, [string]$Why) { if (-not $Ok) { throw "$($case): $Why" } }
function On-Windows() { $true }
if (-not $BlockingMode) {
  function Now() { $state.clock }
  function Start-Sleep([int]$Milliseconds) { $state.clock = $state.clock.AddMilliseconds($Milliseconds) }
  function Read-HumanLine([string]$Prompt, [int]$TimeoutMs) {
    $receiptPath = Join-Path $script:Work "receipt\phase2-receipt.json"
    Hold (Test-Path -LiteralPath $receiptPath -PathType Leaf) "receipt must already be persisted before prompt $($state.prompts + 1)"
    $snap = Read-Shared $receiptPath | ConvertFrom-Json
    Hold ($snap.clean_exit -eq $true -and $snap.leftover_procs.Count -eq 0 -and $snap.leftover_traces.Count -eq 0) "pre-prompt receipt missing cleanup state"
    if ($state.prompts -eq 0) {
      Hold ($snap.human_only.chinese_ime -ceq "not_run" -and $snap.human_only.microphone -ceq "not_run") "initial receipt should start not_run"
    } elseif ($state.prompts -eq 1 -and $case -in @("prompt yn", "prompt eof2", "prompt timeout2")) {
      Hold ($snap.human_only.chinese_ime -ceq "pass" -and $snap.human_only.microphone -ceq "not_run") "first answer must be persisted before second prompt"
    }
    Hold ($TimeoutMs -gt 0) "prompt timeout must be positive: $TimeoutMs"
    $state.prompts++
    if ($state.answerIdx -lt $state.answers.Count) {
      $ans = $state.answers[$state.answerIdx]
      $state.answerIdx++
      return $ans
    }
    @{ status = "eof"; value = $null }
  }
}
function Start-Limit([int]$Seconds) { $state.limit = $Seconds }
function Stop-Limit() { $state.stopped = $true }
function Is-InputRedirected() { $state.redirected }
function Real-State() { @{} }
function Real-Folders() { Join-Path $top "installed" }
function Get-Process([string[]]$Name) {
  if ($case -eq "busy" -and $Name -contains "comma") { $neighbour }
  if (($case -eq "staging busy" -or ($case -in @("staging late", "crash staging late") -and $state.quit)) -and $Name -contains "comma-staging") {
    [pscustomobject]@{ Id=56; Path=(Join-Path $top "portable\comma-staging.exe") }
  }
}
function All-Procs() { @($neighbour) + @($script:Started | Where-Object { -not $_.HasExited }) }
function End-Proc([int]$Id) {
  $state.ended += $Id
  foreach ($p in $script:Started) {
    if ($Id -ne $p.Id) { continue }
    if ($p -is [Diagnostics.Process]) { $p.StandardInput.Close(); $null = $p.WaitForExit(5000) }
    elseif ($case -ne "stuck") { $p.HasExited = $true }
  }
}
function Start-Stub([hashtable]$Env, [string[]]$StubArgs) {
  $state.stub = $Stub
  if ($case -eq "no stub") { return 0 }
  if ($case -eq "auto") {
    # Use the real Python process and the app's private cache. No sign-in data is pre-seeded.
    $state.port = & $startLocal $Env -StubArgs $StubArgs
    Hold ($state.port -gt 0 -and (Test-Path -LiteralPath (Join-Path $PionData "cache.sqlite"))) "fixture startup"
    $base = "http://127.0.0.1:$($state.port)/v1/comma"
    $auth = Invoke-RestMethod "$base/auth/email/verify" -NoProxy -TimeoutSec 5 -Method Post -ContentType "application/json" `
      -Headers @{"x-comma-session-transport"="bearer"} -Body '{"code":"424242"}'
    $headers = @{ Authorization = "Bearer $($auth.token)" }
    $docs = "$base/groups/g_1/conversations/vm_docs"
    $task = Invoke-RestMethod $docs -NoProxy -TimeoutSec 5 -Headers $headers
    Hold ($task.title -ceq "VM Docs" -and $task.messages[0].content[0].file_name -ceq "report.md") "task attachment"
    $doc = Invoke-RestMethod "$docs/messages/m_docs/attachments/0" -NoProxy -TimeoutSec 5 -Headers $headers
    Hold ($doc.Contains('$$' + "`nx^2`n" + '$$')) "missing #9002 formula"
  } else {
    $server = [pscustomobject]@{ Id=7; Path=$Interpreter; HasExited=$false; ExitCode=0; StandardInput=[IO.TextWriter]::Null }
    $server | Add-Member ScriptMethod WaitForExit { $this.HasExited = $case -ne "stuck"; $this.HasExited }
    $script:Started.Add($server)
    $state.port = 41234
  }
  $state.port
}
function Start-Program($Info) {
  if ($Info.FileName -eq $Python) { return & $startChild $Info }
  $state.info = $Info
  $state.portable = Test-Path -LiteralPath (Join-Path $InstallRoot ".portable") -PathType Leaf
  $state.updater = Test-Path -LiteralPath (Join-Path $InstallRoot "Update.exe")
  $state.build = Read-Shared (Join-Path $InstallRoot "current\resources\build.json") | ConvertFrom-Json -AsHashtable
  $null = New-Item -ItemType Directory -Force -Path "HKCU:\Software\$($Info.Environment['INVAR_APP_ID'])"
  if ($case -eq "firewall") {
    $null = New-Item -ItemType Directory -Force -Path $FirewallRules
    $global:HandRule = "v2.32|Action=Block|Dir=In|App=$($Info.FileName)|Name=Comma|"
  }
  $stream = [pscustomobject]@{ BaseStream = [IO.Stream]::Null }
  $p = [pscustomobject]@{ Id=9; Path=$Info.FileName; MainWindowHandle=[IntPtr]1; HasExited=$false; ExitCode=0
                          StandardOutput=$stream; StandardError=$stream }
  $p | Add-Member ScriptMethod WaitForExit {
    param($Ms)
    $state.clock = $state.clock.AddMilliseconds($Ms)
    $state.waits++
    if ($case -eq "no window") { $this.HasExited = $true }
    if ($case -in @("close", "early", "prompt yn", "prompt se", "prompt eof", "prompt eof2", "prompt timeout", "prompt timeout2", "prompt low budget", "prompt noprompt", "prompt crash", "blocking") -and $state.waits -eq 2) {
      $this.MainWindowHandle = [IntPtr]::Zero
    }
    $this.HasExited
  }
  $p | Add-Member ScriptMethod Refresh {}
  $script:Started.Add($p)
  $p
}
function Quit-Last() {
  $state.quit = $true
  if ($case -eq "prompt low budget") { $state.clock = $state.clock.AddMinutes(14).AddSeconds(40) }
  $p = $script:Started[-1]
  $p.HasExited = $true
  if ($case -in @("crash", "crash staging late", "prompt crash")) { $p.ExitCode = 1 }
  "$($p.ExitCode)"
}

# HKCU and HKLM live in this test's own temporary directory, even on Windows.
$top = Resolve-LongPath (Split-Path -Parent $Package)
foreach ($drive in @("HKCU", "HKLM")) {
  $root = New-Item -ItemType Directory -Force -Path (Join-Path $top $drive)
  $null = New-PSDrive -Name $drive -PSProvider FileSystem -Root $root.FullName -Scope Script
}
$global:HandRule = ""
Update-TypeData -Force -TypeName System.IO.DirectoryInfo -MemberType ScriptMethod -MemberName GetValueNames -Value { "test-rule" }
Update-TypeData -Force -TypeName System.IO.DirectoryInfo -MemberType ScriptMethod -MemberName GetValue -Value { $global:HandRule }
$neighbour = [pscustomobject]@{ Id=55; Path=(Join-Path $top "other.exe") }

if ($BlockingMode) {
  $case = "blocking"
  $state = @{ clock=[datetime]::UtcNow; ended=@(); stub=""; info=$null; quit=$false; waits=0; stopped=$false; limit=0; redirected=$false }
  $script:Work = ""
  $script:Started.Clear()
  $script:AutoCloseSeconds = 0
  $script:NoPrompt = $false
  $script:ApiBase = ""
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  Invoke-Phase2
  $sw.Stop()
  $payload = [ordered]@{ work = $script:Work; stopped = $state.stopped; elapsed_ms = $sw.ElapsedMilliseconds } | ConvertTo-Json -Compress
  Write-Output "BLOCKING_CHECK=$payload"
  return
}

Hold ((Resolve-LongPath "") -ceq "") "empty path normalization"
Hold ((Resolve-LongPath $top) -ceq $top) "temp path normalization"
$missing = Join-Path $top "no-such-long-path"
Hold ((Resolve-LongPath $missing) -ceq [IO.Path]::GetFullPath($missing)) "missing path fallback"
$ids = @()
$cases = @("busy", "staging busy", "no stub", "auto", "close", "override", "crash", "no window", "early",
           "stuck", "staging late", "crash staging late", "firewall",
           "prompt yn", "prompt se", "prompt eof", "prompt eof2", "prompt timeout", "prompt timeout2", "prompt low budget", "prompt noprompt", "prompt crash")
foreach ($case in $cases) {
  $answers = @(switch ($case) {
    "prompt yn" { @{ status = "ok"; value = "y" }; @{ status = "ok"; value = "n" } }
    "prompt se" { @{ status = "ok"; value = "s" }; @{ status = "ok"; value = "" } }
    "prompt eof" { @{ status = "eof"; value = $null } }
    "prompt eof2" { @{ status = "ok"; value = "y" }; @{ status = "eof"; value = $null } }
    "prompt timeout" { @{ status = "timeout"; value = $null } }
    "prompt timeout2" { @{ status = "ok"; value = "y" }; @{ status = "timeout"; value = $null } }
    default { @{ status = "ok"; value = "y" }; @{ status = "ok"; value = "y" } }
  })
  $state = @{ clock=([datetime]"2026-12-27T10:00:00Z").AddMinutes($ids.Count); ended=@(); stub=""; info=$null
              quit=$false; waits=0; stopped=$false; limit=0
              redirected=($case -eq "close"); prompts=0; answers=$answers; answerIdx=0 }
  $script:Work = ""
  $script:Started.Clear()
  $script:AutoCloseSeconds = if ($case -in @("close", "prompt yn", "prompt se", "prompt eof", "prompt eof2", "prompt timeout", "prompt timeout2", "prompt low budget", "prompt noprompt", "prompt crash")) { 0 } else { 1 }
  $script:NoPrompt = ($case -eq "prompt noprompt")
  $script:PromptTimeoutSeconds = 120
  $script:ApiBase = if ($case -eq "override") { "https://api.invalid" } else { "" }
  $failure = ""
  try { Invoke-Phase2 } catch { $failure = $_.Exception.Message }
  if ($case -in @("busy", "staging busy")) {
    Hold ($failure -and -not $Work -and -not $state.stub -and -not $state.info -and -not $state.ended.Count) "existing Comma must prevent startup"
    continue
  }
  Hold ($Work -and (Test-Inside $Work $top) -and $state.stopped -and $state.limit -gt 0) "no isolated run or deadline: $failure"
  $ids += $RunId2
  $r = Read-Shared (Join-Path $Work "receipt\phase2-receipt.json") | ConvertFrom-Json
  $success = $case -in @("auto", "close", "override", "prompt yn", "prompt se", "prompt eof", "prompt eof2", "prompt timeout", "prompt timeout2", "prompt low budget", "prompt noprompt")
  Hold ((-not $failure) -eq $success) "unexpected result: $failure $($r.error)"
  Hold (($r.clean_exit -eq ($success -or $case -in @("firewall", "staging late"))) -and $r.candidate_sha256 -ceq $Digest -and
    $r.candidate_version -ceq $CandidateVersion -and $r.candidate_sha -ceq $CandidateSha) "incorrect receipt"
  $wantIme = if ($case -in @("prompt yn", "prompt eof2", "prompt timeout2")) { "pass" } else { "not_run" }
  $wantMic = if ($case -eq "prompt yn") { "fail" } else { "not_run" }
  $wantPrompts = switch ($case) {
    "prompt yn" { 2 }
    "prompt se" { 2 }
    "prompt eof" { 1 }
    "prompt eof2" { 2 }
    "prompt timeout" { 1 }
    "prompt timeout2" { 2 }
    default { 0 }
  }
  Hold ($state.prompts -eq $wantPrompts) "unexpected prompt count: $($state.prompts) != $wantPrompts"
  Hold ($r.human_only.chinese_ime -ceq $wantIme -and $r.human_only.microphone -ceq $wantMic) "unexpected human_only: $($r.human_only | ConvertTo-Json -Compress)"
  if ($case -eq "staging late") {
    Hold ($r.error -and -not $r.error.StartsWith(" ") -and -not $r.error.Contains("; ")) "leading space or stray delimiter in staging late error: '$($r.error)'"
  }
  if ($case -eq "crash staging late") {
    Hold ($r.error -like "Comma did not quit normally: 1; *请先退出 Comma*") "expected '; ' joined error: '$($r.error)'"
  }
  Hold ($r.window_shown -eq ($case -notin @("no stub", "no window")) -and $r.auto_close_seconds -eq $AutoCloseSeconds -and
    $r.auto_close_triggered -eq ($case -notin @("no stub", "no window", "early", "close", "prompt yn", "prompt se", "prompt eof", "prompt eof2", "prompt timeout", "prompt timeout2", "prompt low budget", "prompt noprompt", "prompt crash"))) "incorrect window or quit evidence"
  Hold ((@(Get-ChildItem -LiteralPath $Work -Force).Name -join ",") -ceq "receipt") "left files outside receipt"
  Hold ($state.ended -notcontains 55 -and $state.ended -notcontains 56 -and -not (Test-Path -LiteralPath "HKCU:\Software\$RunId2")) "ownership violation"
  if ($case -eq "no stub") { Hold (-not $state.info) "fell back to the real API"; continue }
  $info = $state.info
  Hold ($state.portable -and -not $state.updater -and (Test-Inside $info.FileName $Work)) "not portable"
  Hold (-not $state.build.Contains("posthogKey") -and -not $state.build.Contains("posthogHost") -and -not $state.build.Contains("feedBase")) "external reporting or updates enabled"
  foreach ($key in @("LOCALAPPDATA", "APPDATA", "USERPROFILE", "TEMP", "TMP", "HOME")) {
    Hold (Test-Inside $info.Environment[$key] $Work) "$key outside work"
  }
  Hold ($info.Environment["INVAR_APP_ID"] -ceq $RunId2 -and $RunId2 -like "surf.comma.lsunverify.*") "wrong application identity"
  $base = if ($ApiBase) { $ApiBase } else { "http://127.0.0.1:$($state.port)" }
  Hold (($info.ArgumentList -join " ") -ceq "--api-base $base --data-dir $PionData" -and (Test-Inside $PionData $Work)) "wrong endpoint or data"
  if ($ApiBase) { Hold (-not $state.stub -and $r.api_mode -ceq "explicit") "overridden API started a stub" }
  else {
    Hold ((Split-Path -Leaf $state.stub) -eq "winvm_stub.py" -and $r.api_mode -ceq "loopback_stub") "wrong service"
    Hold ($script:Started[0].HasExited -eq ($case -ne "stuck")) "stub lifetime"
  }
  if ($success) { Hold ($state.quit -and $state.waits -eq $(if ($AutoCloseSeconds) { 6 } else { 3 })) "wrong close time" }
  Hold ($r.leftover_procs.Count -eq $(if ($case -eq "stuck") { 1 } else { 0 })) "process leftovers"
  if ($case -eq "firewall") {
    Hold ($r.leftover_traces -contains "firewall rule: comma.exe" -and (Test-Path -LiteralPath $FirewallRules) -and
      (Read-Shared (Join-Path $Work "receipt\firewall-traces.txt")).Contains("Rule=test-rule")) "firewall rule hidden or removed"
  } else { Hold (-not $r.leftover_traces.Count) "unexpected traces" }
}
Hold (@($ids | Select-Object -Unique).Count -eq $ids.Count) "reused identity"

# Real blocking-stdin subprocess checks: keep StandardInput open without sending a newline (or after only
# the first answer) and verify the real [Console]::In.ReadLineAsync() timeout exits cleanly with code 0,
# calls Stop-Limit, and preserves the persisted receipt on disk without hanging.
$self = [System.Environment]::ProcessPath
foreach ($spec in @(
  @{ mode = "none"; send = ""; wantIme = "not_run"; wantMic = "not_run" },
  @{ mode = "first"; send = "y`n"; wantIme = "pass"; wantMic = "not_run" }
)) {
  $case = "blocking-$($spec.mode)"
  $psi = [System.Diagnostics.ProcessStartInfo]::new($self)
  foreach ($a in @("-NoProfile", "-File", $PSCommandPath, "-Package", $Package, "-Digest", $Digest,
                   "-Interpreter", $Interpreter, "-BlockingMode", $spec.mode)) {
    $null = $psi.ArgumentList.Add($a)
  }
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $child = [System.Diagnostics.Process]::Start($psi)
  $outTask = $child.StandardOutput.ReadToEndAsync()
  $errTask = $child.StandardError.ReadToEndAsync()
  try {
    if ($spec.send) {
      $child.StandardInput.Write($spec.send)
      $child.StandardInput.Flush()
    }
    $exited = $child.WaitForExit(15000)
    if (-not $exited) { try { $child.Kill($true) } catch { } }
    Hold $exited "blocking stdin child hung past 15s"
  } finally {
    try { $child.StandardInput.Close() } catch { }
  }
  $null = [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($outTask, $errTask), 5000)
  $stdout = if ($outTask.IsCompletedSuccessfully) { $outTask.Result } else { "" }
  $stderr = if ($errTask.IsCompletedSuccessfully) { $errTask.Result } else { "" }
  Hold ($child.ExitCode -eq 0) "blocking stdin child exited $($child.ExitCode): $stdout $stderr"
  $match = [regex]::Match($stdout, '(?m)^BLOCKING_CHECK=(\{.*\})\r?$')
  Hold $match.Success "missing BLOCKING_CHECK line: $stdout"
  $meta = $match.Groups[1].Value | ConvertFrom-Json
  Hold ($meta.stopped -eq $true -and $meta.elapsed_ms -ge 700 -and $meta.elapsed_ms -lt 12000) "unexpected stop/timing: $($match.Groups[1].Value)"
  $rb = Read-Shared (Join-Path $meta.work "receipt\phase2-receipt.json") | ConvertFrom-Json
  Hold ($rb.clean_exit -eq $true -and $rb.window_shown -eq $true -and $rb.error -ceq "" -and
        $rb.leftover_procs.Count -eq 0 -and $rb.leftover_traces.Count -eq 0) "incomplete receipt after blocking timeout"
  Hold ($rb.human_only.chinese_ime -ceq $spec.wantIme -and $rb.human_only.microphone -ceq $spec.wantMic) "unexpected blocking human_only: $($rb.human_only | ConvertTo-Json -Compress)"
  Hold ((@(Get-ChildItem -LiteralPath $meta.work -Force).Name -join ",") -ceq "receipt") "left files outside receipt after blocking timeout"
}

Write-Output "lsun-phase2-hand-ok"
