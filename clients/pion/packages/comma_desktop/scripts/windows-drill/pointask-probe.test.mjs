import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { dirname, resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { planAndValidateInputs, planOutputLines } from "./preflight.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const PROBE_SCRIPT = resolve(HERE, "pointask-probe.ps1");
const CHECK_SCRIPT = resolve(HERE, "pointask-probe-check.ps1");
const TWOHOP_SCRIPT = resolve(HERE, "twohop.ps1");

function healthyProbeResult() {
  return {
    app_pid: 4242,
    app_alive: true,
    default_trigger_and_focus: {
      windows_before: 1,
      windows_open: 2,
      pre_trigger_foreground_hwnd: "0x100001",
      target_hwnd: "0x1a2b3c",
      target_title: "Point to Ask",
      target_width: 1920,
      target_height: 1078,
      target_mon_width: 1920,
      target_mon_height: 1080,
      target_opened: true,
      target_stayed_open: true,
      target_closed: true,
      foreground_hwnd_open: "0x1a2b3c",
      gui_focus_hwnd_open: "0x1a2b3c",
      target_focused: true,
      main_survived: true,
      overlay_titles_open: ["Comma Staging", "Point to Ask"],
      open_probes: 3,
      open_bad: 0,
      windows_after_esc: 1,
      after_bad: 0,
      front_no_activate_false: false,
      overlay_open_failed: false,
      ok: true,
    },
    occupied_hotkey_rollback: {
      occupied_chord: "Ctrl+Shift+J",
      occupied_registered: true,
      occupied_last_error: 0,
      recorder_entered: true,
      failure_log_found: true,
      settings_closed: true,
      // The desktop shell keeps these two values in memory. A healthy cache can return both empty.
      prefs_status: "",
      prefs_held: "",
      rollback_target_hwnd: "0x1a2b3d",
      rollback_target_title: "Point to Ask",
      rollback_target_width: 1920,
      rollback_target_height: 1078,
      rollback_target_mon_width: 1920,
      rollback_target_mon_height: 1080,
      rollback_target_opened: true,
      rollback_target_stayed_open: true,
      rollback_target_closed: true,
      rollback_foreground_hwnd_open: "0x1a2b3d",
      rollback_gui_focus_hwnd_open: "0x1a2b3d",
      rollback_target_focused: true,
      rollback_main_survived: true,
      rollback_windows_before: 1,
      rollback_windows_open: 2,
      rollback_open_bad: 0,
      rollback_windows_after_esc: 1,
      rollback_after_bad: 0,
      rollback_front_no_activate_false: false,
      rollback_overlay_open_failed: false,
      ok: true,
    },
    single_alt_record_and_trigger: {
      target_chord: "Alt+Q",
      recorder_entered: true,
      recorded_label: "Point to Ask: Alt + Q",
      recorded_label_ok: true,
      settings_closed: true,
      prefs_checked: true,
      persisted_pref: "Alt+Q",
      persisted_pref_ok: true,
      persisted_after_close: "Alt+Q",
      persisted_after_close_ok: true,
      trigger_target_hwnd: "0x1a2b3e",
      trigger_target_title: "Point to Ask",
      trigger_target_width: 1920,
      trigger_target_height: 1078,
      trigger_target_mon_width: 1920,
      trigger_target_mon_height: 1080,
      trigger_target_opened: true,
      trigger_target_stayed_open: true,
      trigger_target_closed: true,
      trigger_foreground_hwnd_open: "0x1a2b3e",
      trigger_gui_focus_hwnd_open: "0x1a2b3e",
      trigger_target_focused: true,
      trigger_main_survived: true,
      trigger_windows_before: 1,
      trigger_windows_open: 2,
      trigger_open_bad: 0,
      trigger_windows_after_esc: 1,
      trigger_after_bad: 0,
      trigger_front_no_activate_false: false,
      trigger_overlay_open_failed: false,
      reverse_release_target_hwnd: "0x1a2b3f",
      reverse_release_target_opened: true,
      reverse_release_target_stayed_open: true,
      reverse_release_target_closed: true,
      reverse_release_foreground_hwnd_open: "0x1a2b3f",
      reverse_release_gui_focus_hwnd_open: "0x1a2b3f",
      reverse_release_target_focused: true,
      reverse_release_main_survived: true,
      reverse_release_windows_before: 1,
      reverse_release_windows_open: 2,
      reverse_release_open_bad: 0,
      reverse_release_windows_after_esc: 1,
      reverse_release_after_bad: 0,
      reverse_release_front_no_activate_false: false,
      reverse_release_overlay_open_failed: false,
      reverse_release_ok: true,
      ok: true,
    },
    external_foreground_trigger: {
      external_pid: 9090,
      external_hwnd: "0x2b3c4d",
      external_foreground_verified: true,
      external_alive: true,
      pre_trigger_foreground_hwnd: "0x2b3c4d",
      windows_before: 1,
      windows_open: 2,
      target_hwnd: "0x1a2b40",
      target_title: "Point to Ask",
      target_width: 1920,
      target_height: 1078,
      target_mon_width: 1920,
      target_mon_height: 1080,
      target_opened: true,
      target_stayed_open: true,
      target_closed: true,
      foreground_hwnd_open: "0x1a2b40",
      gui_focus_hwnd_open: "0x1a2b40",
      target_focused: true,
      main_survived: true,
      overlay_titles_open: ["Comma Staging", "Point to Ask"],
      open_probes: 3,
      open_bad: 0,
      windows_after_esc: 1,
      after_bad: 0,
      front_no_activate_false: false,
      overlay_open_failed: false,
      ok: true,
    },
  };
}

// Mirror of Test-PointAskProbe's verdict logic so behavioral checks run even on hosts without pwsh.
function evaluatePointAskProbe(result) {
  if (!result) {
    return [false, false, false, false];
  }
  const appAlive = result.app_alive === true;
  const appPid = Number(result.app_pid || 0);

  const s1 = result.default_trigger_and_focus;
  const s1Ok = Boolean(
    appAlive &&
      s1 &&
      s1.target_opened &&
      s1.target_stayed_open &&
      s1.target_closed &&
      s1.main_survived &&
      s1.windows_open > s1.windows_before &&
      s1.open_probes > 0 &&
      s1.open_bad === 0 &&
      s1.after_bad === 0 &&
      !s1.front_no_activate_false &&
      !s1.overlay_open_failed &&
      s1.windows_after_esc <= s1.windows_before,
  );

  const s2 = result.occupied_hotkey_rollback;
  const s2Ok = Boolean(
    appAlive &&
      s2 &&
      s2.occupied_registered &&
      s2.recorder_entered &&
      s2.failure_log_found &&
      s2.settings_closed === true &&
      s2.rollback_target_opened &&
      s2.rollback_target_stayed_open &&
      s2.rollback_target_closed &&
      s2.rollback_main_survived &&
      s2.rollback_windows_open > s2.rollback_windows_before &&
      s2.rollback_open_bad === 0 &&
      !s2.rollback_front_no_activate_false &&
      !s2.rollback_overlay_open_failed &&
      s2.rollback_windows_after_esc <= s2.rollback_windows_before &&
      s2.rollback_after_bad === 0,
  );

  const s3 = result.single_alt_record_and_trigger;
  const s3RevOk = Boolean(
    s3 &&
      s3.reverse_release_ok === true &&
      s3.reverse_release_target_opened &&
      s3.reverse_release_target_stayed_open &&
      s3.reverse_release_target_closed &&
      s3.reverse_release_main_survived &&
      s3.reverse_release_windows_open > s3.reverse_release_windows_before &&
      s3.reverse_release_open_bad === 0 &&
      !s3.reverse_release_front_no_activate_false &&
      !s3.reverse_release_overlay_open_failed &&
      s3.reverse_release_windows_after_esc <= s3.reverse_release_windows_before &&
      s3.reverse_release_after_bad === 0,
  );
  const s3Ok = Boolean(
    appAlive &&
      s3 &&
      s3.recorder_entered &&
      s3.recorded_label_ok &&
      s3.settings_closed === true &&
      s3.prefs_checked === true &&
      s3.persisted_pref === "Alt+Q" &&
      s3.persisted_pref_ok === true &&
      s3.persisted_after_close === "Alt+Q" &&
      s3.persisted_after_close_ok === true &&
      s3.trigger_target_opened &&
      s3.trigger_target_stayed_open &&
      s3.trigger_target_closed &&
      s3.trigger_main_survived &&
      s3.trigger_windows_open > s3.trigger_windows_before &&
      s3.trigger_open_bad === 0 &&
      !s3.trigger_front_no_activate_false &&
      !s3.trigger_overlay_open_failed &&
      s3.trigger_windows_after_esc <= s3.trigger_windows_before &&
      s3.trigger_after_bad === 0 &&
      s3RevOk,
  );

  const s4 = result.external_foreground_trigger;
  const s4ExtPid = Number(s4?.external_pid || 0);
  const s4Ok = Boolean(
    appAlive &&
      s4 &&
      !Object.hasOwn(s4, "error") &&
      s4ExtPid > 0 &&
      s4ExtPid !== appPid &&
      s4.external_foreground_verified === true &&
      s4.external_alive === true &&
      s4.target_opened &&
      s4.target_stayed_open &&
      s4.target_closed &&
      s4.main_survived &&
      s4.windows_open > s4.windows_before &&
      s4.open_probes > 0 &&
      s4.open_bad === 0 &&
      s4.after_bad === 0 &&
      !s4.front_no_activate_false &&
      !s4.overlay_open_failed &&
      s4.windows_after_esc <= s4.windows_before,
  );

  return [s1Ok, s2Ok, s3Ok, s4Ok];
}

test("planAndValidateInputs: twohoppa is opt-in, requires transition_run + fix_run + hop1_override=true", () => {
  const pAll = planAndValidateInputs({ scenarios: "all" });
  assert.deepEqual(pAll.twohop, []);

  for (const channel of ["staging", "prod"]) {
    const p = planAndValidateInputs({
      scenarios: " twohoppa ",
      transition_run: "48864534597",
      fix_run: "48864534598",
      hop1_override: "true",
      channel,
    });
    assert.deepEqual(p.twohop, ["twohoppa"]);
    assert.deepEqual(p.scenarios, []);
    assert.equal(p.normalized.channel, channel);
    assert.equal(p.normalized.fix_run, "48864534598");
    const lines = planOutputLines(p);
    assert.ok(lines.includes('twohop=["twohoppa"]'));
  }

  const combined = planAndValidateInputs({
    scenarios: "twohopqc,twohoppa",
    transition_run: "48864534597",
    fix_run: "48864534598",
    hop1_override: "true",
  });
  assert.deepEqual(combined.twohop, ["twohopqc", "twohoppa"]);

  assert.throws(
    () => planAndValidateInputs({ scenarios: "twohoppa", transition_run: "48864534597", hop1_override: "true" }),
    /twohoppa requires a numeric fix_run/,
  );
  assert.throws(
    () => planAndValidateInputs({ scenarios: "twohoppa", transition_run: "48864534597", fix_run: "48864534598", hop1_override: "false" }),
    /require hop1_override=true/,
  );
  assert.throws(
    () =>
      planAndValidateInputs({
        scenarios: "realhop,twohoppa",
        transition_run: "48864534597",
        fix_run: "48864534598",
        hop1_override: "false",
        realhop_expect:
          "2.0.0-pion.9,b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5,2.0.0-pion.10,432fe8960000000000000000000000000000000000000000000000003f6b7741",
      }),
    /cannot combine realhop/,
  );
});

test("pointask-probe verdict evaluation flags app_alive, target HWND lifecycle, hotkey rollback, persistence, reverse release, and external foreground failures", () => {
  assert.deepEqual(evaluatePointAskProbe(null), [false, false, false, false]);
  assert.deepEqual(evaluatePointAskProbe(healthyProbeResult()), [true, true, true, true]);

  const cases = [
    { name: "app_alive=false fails all 4", mutate: (r) => (r.app_alive = false), expect: [false, false, false, false] },
    { name: "s1 target HWND never opened", mutate: (r) => (r.default_trigger_and_focus.target_opened = false), expect: [false, true, true, true] },
    { name: "s1 target HWND vanished mid-probe", mutate: (r) => (r.default_trigger_and_focus.target_stayed_open = false), expect: [false, true, true, true] },
    { name: "s1 target HWND did not close on Esc", mutate: (r) => (r.default_trigger_and_focus.target_closed = false), expect: [false, true, true, true] },
    { name: "s1 main window died", mutate: (r) => (r.default_trigger_and_focus.main_survived = false), expect: [false, true, true, true] },
    { name: "s1 front_no_activate=false", mutate: (r) => (r.default_trigger_and_focus.front_no_activate_false = true), expect: [false, true, true, true] },
    { name: "s1 target_focused=false stays observational", mutate: (r) => (r.default_trigger_and_focus.target_focused = false), expect: [true, true, true, true] },
    { name: "s2 missing failure log", mutate: (r) => (r.occupied_hotkey_rollback.failure_log_found = false), expect: [true, false, true, true] },
    { name: "s2 settings modal not closed", mutate: (r) => (r.occupied_hotkey_rollback.settings_closed = false), expect: [true, false, true, true] },
    { name: "s2 rollback target HWND did not open", mutate: (r) => (r.occupied_hotkey_rollback.rollback_target_opened = false), expect: [true, false, true, true] },
    { name: "s2 rollback target HWND did not close on Esc", mutate: (r) => (r.occupied_hotkey_rollback.rollback_target_closed = false), expect: [true, false, true, true] },
    { name: "s3 settings modal not closed", mutate: (r) => (r.single_alt_record_and_trigger.settings_closed = false), expect: [true, true, false, true] },
    { name: "s3 prefs_checked=false rejected", mutate: (r) => (r.single_alt_record_and_trigger.prefs_checked = false), expect: [true, true, false, true] },
    { name: "s3 missing prefs_checked", mutate: (r) => delete r.single_alt_record_and_trigger.prefs_checked, expect: [true, true, false, true] },
    { name: "s3 non-boolean prefs_checked", mutate: (r) => (r.single_alt_record_and_trigger.prefs_checked = "true"), expect: [true, true, false, true] },
    { name: "s3 persisted value contradicts success flag", mutate: (r) => (r.single_alt_record_and_trigger.persisted_pref = "Alt+W"), expect: [true, true, false, true] },
    { name: "s3 post-close chord must be a string", mutate: (r) => (r.single_alt_record_and_trigger.persisted_after_close = ["Alt+Q"]), expect: [true, true, false, true] },
    { name: "s3 post-close value missing", mutate: (r) => delete r.single_alt_record_and_trigger.persisted_after_close, expect: [true, true, false, true] },
    { name: "s3 Alt+Q not persisted", mutate: (r) => (r.single_alt_record_and_trigger.persisted_pref_ok = false), expect: [true, true, false, true] },
    { name: "s3 Alt+Q lost after closing Settings", mutate: (r) => (r.single_alt_record_and_trigger.persisted_after_close_ok = false), expect: [true, true, false, true] },
    { name: "s3 Alt+Q trigger target did not open", mutate: (r) => (r.single_alt_record_and_trigger.trigger_target_opened = false), expect: [true, true, false, true] },
    { name: "s3 reverse release failed", mutate: (r) => (r.single_alt_record_and_trigger.reverse_release_ok = false), expect: [true, true, false, true] },
    { name: "s3 missing reverse release target", mutate: (r) => delete r.single_alt_record_and_trigger.reverse_release_target_opened, expect: [true, true, false, true] },
    {
      name: "s4 host startup failure leaves the other three verdicts intact",
      mutate: (r) => (r.external_foreground_trigger = { ok: false, error: "host exited early" }),
      expect: [true, true, true, false],
    },
    { name: "s4 external foreground not verified", mutate: (r) => (r.external_foreground_trigger.external_foreground_verified = false), expect: [true, true, true, false] },
    { name: "s4 external window crashed", mutate: (r) => (r.external_foreground_trigger.external_alive = false), expect: [true, true, true, false] },
    { name: "s4 external pid equals app_pid", mutate: (r) => (r.external_foreground_trigger.external_pid = r.app_pid), expect: [true, true, true, false] },
    { name: "s4 target HWND did not open", mutate: (r) => (r.external_foreground_trigger.target_opened = false), expect: [true, true, true, false] },
    { name: "s4 target_focused=false stays observational", mutate: (r) => (r.external_foreground_trigger.target_focused = false), expect: [true, true, true, true] },
  ];

  for (const c of cases) {
    const r = healthyProbeResult();
    c.mutate(r);
    assert.deepEqual(evaluatePointAskProbe(r), c.expect, c.name);
  }
});

test("pointask-probe PowerShell parser, dot-source isolation, byte-offset log delta, and Test-PointAskProbe (when pwsh is installed)", (t) => {
  const probe = spawnSync("pwsh", ["--version"], { encoding: "utf8" });
  if (probe.error || probe.status !== 0) {
    t.skip("pwsh not installed on this host");
    return;
  }
  const ps = `
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
foreach ($f in @($env:PROBE_SCRIPT, $env:CHECK_SCRIPT)) {
  $errors = $null
  $null = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$errors)
  if ($errors -and $errors.Count -gt 0) {
    throw ("Parse error(s) in " + $f + ": " + (($errors | ForEach-Object { $_.Message }) -join "; "))
  }
}
$PionData = "C:/keep/pion-data"
$HostLogs = "C:/keep/host-logs"
. $env:CHECK_SCRIPT
if ($PionData -cne "C:/keep/pion-data" -or $HostLogs -cne "C:/keep/host-logs") {
  throw "dot-sourcing pointask-probe-check.ps1 must not overwrite caller PionData/HostLogs"
}

# Byte-offset incremental host log reader tests: single-line LF/CRLF append, multi-file isolation, new file, truncation.
$tmpLogs = Join-Path ([System.IO.Path]::GetTempPath()) ("pa-log-delta-" + [guid]::NewGuid().ToString("n"))
$null = New-Item -ItemType Directory -Force -Path $tmpLogs
try {
  $aLog = Join-Path $tmpLogs "a.log"
  $bLog = Join-Path $tmpLogs "b.log"
  [System.IO.File]::WriteAllText($aLog, "old-a-1\`n")
  [System.IO.File]::WriteAllText($bLog, "point_ask: enter_selection front_no_activate=false\`r\`n")
  $marks = Get-HostLogMarks $tmpLogs
  if (@(Read-HostLogDelta $tmpLogs $marks).Count -ne 0) { throw "expected 0 delta lines before any append" }

  # Appending 2 lines to a.log must NOT surface historical error in b.log
  [System.IO.File]::AppendAllText($aLog, "new-a-1\`nnew-a-2\`n")
  $d1 = @(Read-HostLogDelta $tmpLogs $marks)
  if ($d1.Count -ne 2 -or $d1[0] -cne "new-a-1" -or $d1[1] -cne "new-a-2") {
    throw ("multi-file delta leaked historical b.log or missed a.log: " + ($d1 -join " | "))
  }

  # Single-line CRLF append after re-marking must be captured immediately
  $marks2 = Get-HostLogMarks $tmpLogs
  [System.IO.File]::AppendAllText($aLog, "point_ask: the global shortcut Ctrl+Shift+J is not this system's to give\`r\`n")
  $d2 = @(Read-HostLogDelta $tmpLogs $marks2)
  if ($d2.Count -ne 1 -or $d2[0] -cnotmatch "Ctrl\\+Shift\\+J") {
    throw ("single-line CRLF append missed: " + ($d2 -join " | "))
  }

  # New log file and truncated log file both read from byte 0
  $marks3 = Get-HostLogMarks $tmpLogs
  [System.IO.File]::WriteAllText((Join-Path $tmpLogs "c.log"), "new-c-1\`n")
  [System.IO.File]::WriteAllText($bLog, "rot\`n")
  $d3 = @(Read-HostLogDelta $tmpLogs $marks3)
  if (($d3 -notcontains "new-c-1") -or ($d3 -notcontains "rot")) {
    throw ("new/truncated file delta missed: " + ($d3 -join " | "))
  }
} finally {
  Remove-Item -Recurse -Force -LiteralPath $tmpLogs
}

$okJson = $env:HEALTHY_JSON | ConvertFrom-Json
$rows = @(Test-PointAskProbe $okJson)
if ($rows.Count -ne 4 -or @($rows | Where-Object { -not $_.ok }).Count -ne 0) {
  throw ("Healthy result failed: " + ($rows | ConvertTo-Json -Compress))
}
if ($rows[0].detail -notlike "*Point to Ask*" -or $rows[0].detail -notlike "*0x1a2b3c*" -or $rows[0].detail -notlike "*focused=True*" -or $rows[0].detail -notlike "*fg=0x1a2b3c*") {
  throw ("s1 detail must include overlay_titles_open, target_hwnd, focused, and fg: " + $rows[0].detail)
}
$unfocusedS1 = $env:HEALTHY_JSON | ConvertFrom-Json
$unfocusedS1.default_trigger_and_focus.target_focused = $false
$rUnfocusedS1 = @(Test-PointAskProbe $unfocusedS1)
if (-not $rUnfocusedS1[0].ok -or $rUnfocusedS1[0].detail -notlike "*focused=False*") {
  throw "s1 target_focused=false must stay observational and not fail s1"
}
$dead = $env:HEALTHY_JSON | ConvertFrom-Json
$dead.app_alive = $false
if (@(Test-PointAskProbe $dead | Where-Object { $_.ok }).Count -ne 0) {
  throw "app_alive=false must fail all 4 scenarios"
}
$noPrefs = $env:HEALTHY_JSON | ConvertFrom-Json
$noPrefs.single_alt_record_and_trigger.prefs_checked = $false
$rNoPrefs = @(Test-PointAskProbe $noPrefs)
if (-not $rNoPrefs[0].ok -or -not $rNoPrefs[1].ok -or $rNoPrefs[2].ok -or -not $rNoPrefs[3].ok) {
  throw "prefs_checked=false must fail s3"
}
foreach ($field in @("prefs_checked", "persisted_pref", "persisted_after_close", "reverse_release_target_opened")) {
  $missing = $env:HEALTHY_JSON | ConvertFrom-Json
  $missing.single_alt_record_and_trigger.PSObject.Properties.Remove($field)
  $rMissing = @(Test-PointAskProbe $missing)
  if (-not $rMissing[0].ok -or -not $rMissing[1].ok -or $rMissing[2].ok -or -not $rMissing[3].ok) {
    throw "Missing $field must fail only s3"
  }
}
foreach ($bad in @(
  @{ field = "prefs_checked"; value = "true" },
  @{ field = "persisted_pref"; value = "Alt+W" },
  @{ field = "persisted_after_close"; value = @("Alt+Q") }
)) {
  $wrong = $env:HEALTHY_JSON | ConvertFrom-Json
  $wrong.single_alt_record_and_trigger.PSObject.Properties[$bad.field].Value = $bad.value
  $rWrong = @(Test-PointAskProbe $wrong)
  if (-not $rWrong[0].ok -or -not $rWrong[1].ok -or $rWrong[2].ok -or -not $rWrong[3].ok) {
    throw "Invalid $($bad.field) must fail only s3 even when the persistence flags are true"
  }
}
$lostAfterClose = $env:HEALTHY_JSON | ConvertFrom-Json
$lostAfterClose.single_alt_record_and_trigger.persisted_after_close_ok = $false
$rLost = @(Test-PointAskProbe $lostAfterClose)
if (-not $rLost[0].ok -or -not $rLost[1].ok -or $rLost[2].ok -or -not $rLost[3].ok) {
  throw "persisted_after_close_ok=false must fail s3"
}
$s3RevFail = $env:HEALTHY_JSON | ConvertFrom-Json
$s3RevFail.single_alt_record_and_trigger.reverse_release_ok = $false
$rS3Rev = @(Test-PointAskProbe $s3RevFail)
if (-not $rS3Rev[0].ok -or -not $rS3Rev[1].ok -or $rS3Rev[2].ok -or -not $rS3Rev[3].ok) {
  throw "s3 reverse_release_ok=false must fail s3"
}
$s2NotClosed = $env:HEALTHY_JSON | ConvertFrom-Json
$s2NotClosed.occupied_hotkey_rollback.settings_closed = $false
$rS2Closed = @(Test-PointAskProbe $s2NotClosed)
if (-not $rS2Closed[0].ok -or $rS2Closed[1].ok -or -not $rS2Closed[2].ok -or -not $rS2Closed[3].ok) {
  throw "s2 settings_closed=false must fail s2"
}
$s2NotDismissed = $env:HEALTHY_JSON | ConvertFrom-Json
$s2NotDismissed.occupied_hotkey_rollback.rollback_target_closed = $false
$rS2Dismiss = @(Test-PointAskProbe $s2NotDismissed)
if (-not $rS2Dismiss[0].ok -or $rS2Dismiss[1].ok -or -not $rS2Dismiss[2].ok -or -not $rS2Dismiss[3].ok) {
  throw "s2 must fail if the rollback trigger's overlay stays open"
}
$s3NotClosed = $env:HEALTHY_JSON | ConvertFrom-Json
$s3NotClosed.single_alt_record_and_trigger.settings_closed = $false
$rS3Closed = @(Test-PointAskProbe $s3NotClosed)
if (-not $rS3Closed[0].ok -or -not $rS3Closed[1].ok -or $rS3Closed[2].ok -or -not $rS3Closed[3].ok) {
  throw "s3 settings_closed=false must fail s3"
}
$s4Startup = $env:HEALTHY_JSON | ConvertFrom-Json
$s4Startup.external_foreground_trigger = [pscustomobject]@{ ok = $false; error = "host exited early" }
$rStartup = @(Test-PointAskProbe $s4Startup)
if (-not $rStartup[0].ok -or -not $rStartup[1].ok -or -not $rStartup[2].ok -or $rStartup[3].ok -or $rStartup[3].detail -notlike "*host exited early*") {
  throw "A WinForms startup error must fail only s4 and preserve its diagnostic"
}
$s4NoFg = $env:HEALTHY_JSON | ConvertFrom-Json
$s4NoFg.external_foreground_trigger.external_foreground_verified = $false
$rS4NoFg = @(Test-PointAskProbe $s4NoFg)
if (-not $rS4NoFg[0].ok -or -not $rS4NoFg[1].ok -or -not $rS4NoFg[2].ok -or $rS4NoFg[3].ok) {
  throw "s4 external_foreground_verified=false must fail s4"
}
$s4SamePid = $env:HEALTHY_JSON | ConvertFrom-Json
$s4SamePid.external_foreground_trigger.external_pid = $s4SamePid.app_pid
$rS4SamePid = @(Test-PointAskProbe $s4SamePid)
if (-not $rS4SamePid[0].ok -or -not $rS4SamePid[1].ok -or -not $rS4SamePid[2].ok -or $rS4SamePid[3].ok) {
  throw "s4 external_pid == app_pid must fail s4"
}
$s4Unfocused = $env:HEALTHY_JSON | ConvertFrom-Json
$s4Unfocused.external_foreground_trigger.target_focused = $false
$rS4Unfocused = @(Test-PointAskProbe $s4Unfocused)
if (-not $rS4Unfocused[3].ok) {
  throw "s4 target_focused=false must stay observational and not fail s4"
}

# Wait-SettingsModalClosed / Test-SettingsSnapshotClosed tests:
# 1. Poll 1 returns only Win32 chrome buttons, poll 2 returns empty, poll 3+ returns mbui settings controls ->
#    must NOT return $true early, must invoke Esc once, and must return $false at timeout.
$closeWords = @("Close settings", "关闭设置")
$kbWords = @("Keyboard shortcuts", "键盘快捷键")
$paTitles = @("Point to Ask", "点选问答")
$win32Chrome = @(
  [pscustomobject]@{ FrameworkId = "Win32"; IsButton = $true; Name = "Minimize" },
  [pscustomobject]@{ FrameworkId = "Win32"; IsButton = $true; Name = "Maximize" },
  [pscustomobject]@{ FrameworkId = "Win32"; IsButton = $true; Name = "Close" }
)
$mbuiSettings = @(
  [pscustomobject]@{ FrameworkId = "mbui"; IsButton = $true; Name = "Close settings" },
  [pscustomobject]@{ FrameworkId = "mbui"; IsButton = $true; Name = "Keyboard shortcuts" },
  [pscustomobject]@{ FrameworkId = "mbui"; IsButton = $true; Name = "Point to Ask: Alt + Q" }
)
$mbuiMain = @(
  [pscustomobject]@{ FrameworkId = "Win32"; IsButton = $true; Name = "Close" },
  [pscustomobject]@{ FrameworkId = "mbui"; IsButton = $true; Name = "New chat" }
)

$st1 = @{ poll = 0; esc = 0 }
$res1 = Wait-SettingsModalClosed {
  $st1.poll++
  if ($st1.poll -eq 1) { return $win32Chrome }
  if ($st1.poll -eq 2) { return @() }
  return $mbuiSettings
} { $st1.esc++ } $closeWords $kbWords $paTitles 1000 20
if ($res1 -ne $false -or $st1.poll -lt 3 -or $st1.esc -ne 1) {
  throw "Wait-SettingsModalClosed case 1 failed: res=$res1 poll=$($st1.poll) esc=$($st1.esc)"
}

# 2. Empty tree or Win32 chrome only until timeout -> must return $false and never send Esc.
$st2 = @{ esc = 0 }
$res2a = Wait-SettingsModalClosed { @() } { $st2.esc++ } $closeWords $kbWords $paTitles 80 20
$res2b = Wait-SettingsModalClosed { $win32Chrome } { $st2.esc++ } $closeWords $kbWords $paTitles 80 20
if ($res2a -ne $false -or $res2b -ne $false -or $st2.esc -ne 0) {
  throw "Wait-SettingsModalClosed case 2 failed: res2a=$res2a res2b=$res2b esc=$($st2.esc)"
}

# 3. Win32 chrome first, then mbui non-settings control without the 3 markers -> returns $true.
$st3 = @{ poll = 0; esc = 0 }
$res3 = Wait-SettingsModalClosed {
  $st3.poll++
  if ($st3.poll -eq 1) { return $win32Chrome }
  return $mbuiMain
} { $st3.esc++ } $closeWords $kbWords $paTitles 1000 20
if ($res3 -ne $true -or $st3.poll -ne 2 -or $st3.esc -ne 0) {
  throw "Wait-SettingsModalClosed case 3 failed: res=$res3 poll=$($st3.poll) esc=$($st3.esc)"
}

# 4. Non-ElementNotAvailableException UIA error -> immediately returns $false.
$st4 = @{ poll = 0 }
$res4 = Wait-SettingsModalClosed {
  $st4.poll++
  throw [System.InvalidOperationException]::new("simulated UIA failure")
} { } $closeWords $kbWords $paTitles 200 20
if ($res4 -ne $false -or $st4.poll -ne 1) {
  throw "Wait-SettingsModalClosed case 4 failed: res=$res4 poll=$($st4.poll)"
}

# 5. Wrapped ElementNotAvailableException (MethodInvocationException / nested InnerException) -> retries and succeeds.
if (-not ("System.Windows.Automation.ElementNotAvailableException" -as [type])) {
  Add-Type -TypeDefinition @"
namespace System.Windows.Automation {
  public class ElementNotAvailableException : System.Exception {
    public ElementNotAvailableException(string message) : base(message) { }
  }
}
"@
}
$innerEna = [System.Windows.Automation.ElementNotAvailableException]::new("stale UIA node")
$wrappedOnce = [System.Management.Automation.MethodInvocationException]::new("FindAll failed", $innerEna)
$wrappedTwice = [System.InvalidOperationException]::new("outer wrapper", $wrappedOnce)
if (-not (Test-IsElementNotAvailableException $innerEna) -or -not (Test-IsElementNotAvailableException $wrappedOnce) -or -not (Test-IsElementNotAvailableException $wrappedTwice)) {
  throw "Test-IsElementNotAvailableException must match direct and InnerException-wrapped ElementNotAvailableException"
}
if ((Test-IsElementNotAvailableException $null) -or (Test-IsElementNotAvailableException ([System.InvalidOperationException]::new("other")))) {
  throw "Test-IsElementNotAvailableException must reject null and unrelated exceptions"
}
$st5 = @{ poll = 0; esc = 0 }
$res5 = Wait-SettingsModalClosed {
  $st5.poll++
  if ($st5.poll -eq 1) { throw $wrappedOnce }
  if ($st5.poll -eq 2) { throw $wrappedTwice }
  return $mbuiMain
} { $st5.esc++ } $closeWords $kbWords $paTitles 1000 20
if ($res5 -ne $true -or $st5.poll -ne 3 -or $st5.esc -ne 0) {
  throw "Wait-SettingsModalClosed case 5 failed: res=$res5 poll=$($st5.poll) esc=$($st5.esc)"
}

$inputs = @{ Work = "unused"; OldSetup = "unused"; OldVersion = "unused"; FeedBase = "unused"; ElectronExe = "electron"; SeedBundle = "seed" }
foreach ($c in @(
  @{ more = @{}; says = "scenario requires -Fix*" },
  @{ more = @{ Fix = "fix"; QuickChat = $true }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; Lent = $true }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; BreakRoute = $true }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; Fault = "t1" }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; RestMinutes = 1 }; says = "-PointAsk runs the Point to Ask*" }
)) {
  $more = $c.more
  $said = ""; try { & $env:TWOHOP_SCRIPT @inputs @more -Hop1Override -PointAsk } catch { $said = $_.Exception.Message }
  if ($said -notlike $c.says) { throw "twohop -PointAsk refusal: expected '$($c.says)', got '$said'" }
}
`;
  const res = spawnSync("pwsh", ["-NoProfile", "-Command", ps], {
    encoding: "utf8",
    env: {
      ...process.env,
      PROBE_SCRIPT,
      CHECK_SCRIPT,
      TWOHOP_SCRIPT,
      HEALTHY_JSON: JSON.stringify(healthyProbeResult()),
    },
  });
  assert.equal(res.status, 0, res.stderr || res.stdout);
});
