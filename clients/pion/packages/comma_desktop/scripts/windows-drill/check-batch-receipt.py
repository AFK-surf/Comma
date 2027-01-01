#!/usr/bin/env python3
"""Strict receipt validator for lsun-batch-verify.ps1 (+ optional Phase 2 lsun-phase2-hand.ps1).
Exits non-zero if candidate steps were blocked/skipped, restarts!=2/2,
SHAs mismatch, Phase 2 human checks failed/missing, P1 pure-Pion proof is
missing/contradictory, or any leftover process/trace/failure occurred —
prevents exit-0 false-green on 'partial' blocked runs.

Supports two modes:
  --mode full (default): full candidate + main + E1 (+ optional/required P1) verification.
  --mode main-only: standalone dynamic-feed/main package verification (M1-M4, E1, P1)
    without requiring candidate upgrade fields or C1/C2/C10/restarts=2/2.
"""
import argparse
import json
import re
import sys

REQUIRED_E1_KEYS = frozenset(("state_diff", "processes", "files_registry"))
ALLOWED_PION_MODES = frozenset(("verify_installed_pion_smoke", "standalone_launcher_strict"))
PHASE2_HUMAN_KEYS = ("chinese_ime", "microphone")
HEX40_RE = re.compile(r"[0-9a-f]{40}")
HEX64_RE = re.compile(r"[0-9a-fA-F]{64}")


def is_strict_int(val):
    """True only for actual ints (rejects bool since isinstance(True, int) is True)."""
    return type(val) is int


def validate_phase2(p2_path, args):
    errs = []
    try:
        with open(p2_path, encoding="utf-8-sig") as f:
            p2 = json.load(f)
    except Exception as exc:
        return [f"phase2_receipt unreadable ({p2_path}): {exc}"]

    if not isinstance(p2, dict):
        return ["phase2_receipt expected a JSON object"]

    if not args.candidate_version.strip() or p2.get("candidate_version") != args.candidate_version:
        errs.append(f"phase2 candidate_version mismatch: got {p2.get('candidate_version')!r}")
    if not HEX40_RE.fullmatch(args.candidate_sha) or p2.get("candidate_sha") != args.candidate_sha:
        errs.append(f"phase2 candidate_sha mismatch: got {p2.get('candidate_sha')!r}")
    actual_sha256 = p2.get("candidate_sha256")
    if (not HEX64_RE.fullmatch(args.candidate_sha256)
            or not isinstance(actual_sha256, str)
            or actual_sha256.lower() != args.candidate_sha256.lower()):
        errs.append(f"phase2 candidate_sha256 mismatch: got {actual_sha256!r}")

    if p2.get("api_mode") != "loopback_stub":
        errs.append(f"phase2 api_mode must be 'loopback_stub', got {p2.get('api_mode')!r}")
    if p2.get("window_shown") is not True:
        errs.append(f"phase2 window_shown is not true: {p2.get('window_shown')!r}")
    if p2.get("clean_exit") is not True:
        errs.append(f"phase2 clean_exit is not true: {p2.get('clean_exit')!r}")
    if p2.get("error") not in ("", None):
        errs.append(f"phase2 error non-empty: {p2.get('error')!r}")
    for key in ("leftover_procs", "leftover_traces"):
        val = p2.get(key)
        if not isinstance(val, list):
            errs.append(f"phase2 expected array for {key}")
        elif val:
            errs.append(f"phase2 {key} non-empty: {val}")

    ho = p2.get("human_only")
    if not isinstance(ho, dict):
        errs.append("phase2 missing human_only object")
    else:
        for hk in PHASE2_HUMAN_KEYS:
            hv = ho.get(hk)
            if args.cloud_rehearsal:
                if hv != "not_run":
                    errs.append(f"phase2 cloud_rehearsal expected human_only.{hk}='not_run', got {hv!r}")
            else:
                allowed = ("pass",)
                if args.allow_human_waived and hk in args.allow_human_waived:
                    allowed = ("pass", "not_run", "waived_by_peng")
                if not isinstance(hv, str) or hv not in allowed:
                    errs.append(f"phase2 real Windows human_only.{hk} must be in {allowed}, got {hv!r}")

    auto_close_trig = p2.get("auto_close_triggered")
    auto_close_sec = p2.get("auto_close_seconds")
    if args.cloud_rehearsal:
        if auto_close_trig is not True:
            errs.append(f"phase2 cloud_rehearsal expected auto_close_triggered=true, got {auto_close_trig!r}")
        if not is_strict_int(auto_close_sec) or auto_close_sec <= 0:
            errs.append(f"phase2 cloud_rehearsal expected positive int auto_close_seconds, got {auto_close_sec!r}")
    else:
        if auto_close_trig is not False and auto_close_trig is not None:
            errs.append(f"phase2 real Windows expected auto_close_triggered=false/null, got {auto_close_trig!r}")
        if auto_close_sec is not None and (not is_strict_int(auto_close_sec) or auto_close_sec != 0):
            errs.append(f"phase2 real Windows expected auto_close_seconds=0/null, got {auto_close_sec!r}")

    return errs


def validate_pion_station_proof(r, steps, pass_ids, partial_ids, args):
    errs = []
    p1_matches = [step for step in steps if step.get("id") == "P1"]
    p1_claimed = ("P1" in pass_ids) or ("P1" in partial_ids)
    p1_is_legacy_skipped = (
        not args.require_pion_smoke
        and not p1_claimed
        and r.get("pion_station") is None
        and r.get("main_source") != "staging_feed"
        and len(p1_matches) == 1
        and p1_matches[0].get("group") == "pion_station"
        and p1_matches[0].get("status") == "skipped"
        and p1_matches[0].get("skipped_reason") == "legacy_zip_without_pion"
    )
    need_p1_pass = (
        args.require_pion_smoke
        or p1_claimed
        or r.get("pion_station") is not None
        or r.get("main_source") == "staging_feed"
        or (bool(p1_matches) and not p1_is_legacy_skipped)
    )
    if not need_p1_pass:
        return errs

    if "P1" not in pass_ids or "P1" in partial_ids:
        errs.append("expected step P1 in pass and not in partial")
    if len(p1_matches) != 1 or p1_matches[0].get("group") != "pion_station" or p1_matches[0].get("status") != "pass":
        errs.append("expected one passed pion_station step for P1")
    else:
        p1_checks = p1_matches[0].get("auto")
        if (not isinstance(p1_checks, list) or not p1_checks
                or not all(isinstance(test, dict) and test.get("ok") is True for test in p1_checks)):
            errs.append("P1 requires non-empty auto checks all ok=true")

    ps = r.get("pion_station")
    if not isinstance(ps, dict):
        errs.append("missing pion_station proof object")
        return errs

    ps_mode = ps.get("mode")
    if not isinstance(ps_mode, str) or ps_mode not in ALLOWED_PION_MODES:
        errs.append(f"pion_station.mode must be one of {sorted(ALLOWED_PION_MODES)}, got {ps_mode!r}")

    if ps.get("ok") is not True:
        errs.append(f"pion_station.ok is not true: {ps.get('ok')!r}")
    if ps.get("engine") != "pion":
        errs.append(f"pion_station.engine must be 'pion', got {ps.get('engine')!r}")
    if ps.get("engine_verified") is not True:
        errs.append(f"pion_station.engine_verified is not true: {ps.get('engine_verified')!r}")
    if ps.get("strict") is not True:
        errs.append(f"pion_station.strict is not true: {ps.get('strict')!r}")

    node_children = ps.get("node_child_count")
    if not is_strict_int(node_children) or node_children != 0:
        errs.append(f"pion_station.node_child_count must be strict int 0, got {node_children!r}")
    pkg_node_execs = ps.get("packaged_node_exec_count")
    if not is_strict_int(pkg_node_execs) or pkg_node_execs != 0:
        errs.append(f"pion_station.packaged_node_exec_count must be strict int 0, got {pkg_node_execs!r}")
    pion_children = ps.get("pion_child_count")
    if not is_strict_int(pion_children) or pion_children <= 0:
        errs.append(f"pion_station.pion_child_count must be strict int > 0, got {pion_children!r}")
    failed_count = ps.get("failed")
    if not is_strict_int(failed_count) or failed_count != 0:
        errs.append(f"pion_station.failed must be strict int 0, got {failed_count!r}")
    if ps.get("circuit_breaker_tripped") is not False:
        errs.append(f"pion_station.circuit_breaker_tripped must be false, got {ps.get('circuit_breaker_tripped')!r}")
    degraded_snaps = ps.get("degraded_snapshot_count")
    if not is_strict_int(degraded_snaps) or degraded_snaps != 0:
        errs.append(f"pion_station.degraded_snapshot_count must be strict int 0, got {degraded_snaps!r}")
    if ps.get("same_pion_instance_after_recheck") is not True:
        errs.append(
            f"pion_station.same_pion_instance_after_recheck must be true, "
            f"got {ps.get('same_pion_instance_after_recheck')!r}"
        )

    ps_commit = ps.get("commit")
    if (not isinstance(ps_commit, str)
            or not HEX40_RE.fullmatch(ps_commit)
            or not HEX40_RE.fullmatch(args.main_sha)
            or ps_commit != args.main_sha):
        errs.append(f"pion_station.commit mismatch: got {ps_commit!r}, want {args.main_sha!r}")

    if ps_mode == "verify_installed_pion_smoke":
        if ps.get("phase_a_ok") is not True:
            errs.append(f"pion_station.phase_a_ok must be true, got {ps.get('phase_a_ok')!r}")
    elif ps_mode == "standalone_launcher_strict":
        if ps.get("station_json_ready") is not True:
            errs.append(f"pion_station.station_json_ready must be true, got {ps.get('station_json_ready')!r}")
        if ps.get("station_json_pid_match") is not True:
            errs.append(f"pion_station.station_json_pid_match must be true, got {ps.get('station_json_pid_match')!r}")
        if ps.get("live_after_recheck") is not True:
            errs.append(f"pion_station.live_after_recheck must be true, got {ps.get('live_after_recheck')!r}")

    return errs


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("receipt_json")
    ap.add_argument("--mode", choices=("full", "main-only"), default="full")
    ap.add_argument("--phase2-receipt", action="append", default=None)
    ap.add_argument("--allow-human-waived", action="append", choices=PHASE2_HUMAN_KEYS, default=[])
    ap.add_argument("--candidate-sha", default=None)
    ap.add_argument("--candidate-sha256", default=None)
    ap.add_argument("--candidate-version", default=None)
    ap.add_argument("--main-sha", required=True)
    ap.add_argument("--main-zip-sha256", required=True)
    ap.add_argument("--cloud-rehearsal", action="store_true")
    ap.add_argument("--require-pion-smoke", action="store_true")
    args = ap.parse_args(argv)

    if args.mode == "full":
        missing = [
            flag for flag, val in (
                ("--candidate-sha", args.candidate_sha),
                ("--candidate-sha256", args.candidate_sha256),
                ("--candidate-version", args.candidate_version),
            )
            if val is None
        ]
        if missing:
            ap.error(f"the following arguments are required in --mode full: {', '.join(missing)}")
    else:
        if args.phase2_receipt is not None or args.allow_human_waived:
            ap.error("--phase2-receipt and --allow-human-waived are not valid with --mode main-only")

    with open(args.receipt_json, encoding="utf-8-sig") as f:
        r = json.load(f)

    if not isinstance(r, dict):
        sys.exit("BATCH_RECEIPT_BLOCKED: expected a receipt object")
    errs = []
    if r.get("schema") != 1:
        errs.append(f"unexpected schema={r.get('schema')}")
    for key in ("pass", "partial", "fail", "blocked", "leftover_procs", "leftover_traces", "ended_by_force"):
        if not isinstance(r.get(key), list):
            errs.append(f"expected an array for {key}")
    if r.get("result") not in ("pass", "partial"):
        errs.append("no successful or partial result")

    if args.mode == "full":
        if not args.candidate_version.strip() or r.get("candidate_version") != args.candidate_version:
            errs.append("candidate_version mismatch")
        sha_keys = ("candidate_sha", "main_sha")
        digest_keys = ("candidate_sha256", "main_zip_sha256")
    else:
        sha_keys = ("main_sha",)
        digest_keys = ("main_zip_sha256",)

    for key in sha_keys:
        expected = getattr(args, key)
        if not HEX40_RE.fullmatch(expected) or r.get(key) != expected:
            errs.append(f"{key} mismatch: got {r.get(key)} want a full commit {expected}")
    for key in digest_keys:
        expected = getattr(args, key)
        actual = r.get(key)
        if not HEX64_RE.fullmatch(expected) or not isinstance(actual, str) or actual.lower() != expected.lower():
            errs.append(f"{key} mismatch: got {actual} want a full SHA-256 {expected}")

    if r.get("fail"):
        errs.append(f"fail steps non-empty: {r.get('fail')}")
    if r.get("blocked"):
        errs.append(f"blocked steps non-empty: {r.get('blocked')}")
    hr = str(r.get("hand_verify_receipt", ""))
    if args.mode == "full" and not re.search(r"\brestarts=2/2\b", hr):
        errs.append(f"hand_verify_receipt missing restarts=2/2: {hr!r}")
    if r.get("leftover_procs"):
        errs.append(f"leftover_procs non-empty: {r.get('leftover_procs')}")
    if r.get("leftover_traces"):
        errs.append(f"leftover_traces non-empty: {r.get('leftover_traces')}")
    if r.get("ended_by_force"):
        errs.append(f"ended_by_force non-empty: {r.get('ended_by_force')}")

    steps = r.get("steps")
    if not isinstance(steps, list) or not all(isinstance(step, dict) for step in steps):
        errs.append("expected an array of objects for steps")
        steps = []
    pass_ids = set()
    partial_ids = set()
    for key, target in (("pass", pass_ids), ("partial", partial_ids)):
        ids = r.get(key)
        if isinstance(ids, list) and all(isinstance(item, str) for item in ids):
            target.update(ids)
        else:
            errs.append(f"expected step ids for {key}")
    ok_ids = pass_ids | partial_ids
    required_steps = ("C1", "C2", "C10", "M1", "M2", "M3", "M4", "E1") if args.mode == "full" else ("M1", "M2", "M3", "M4", "E1")
    for step_id in required_steps:
        matches = [step for step in steps if step.get("id") == step_id]
        if step_id == "E1":
            if step_id not in pass_ids or step_id in partial_ids:
                errs.append("expected step E1 in pass and not in partial")
            if len(matches) != 1 or matches[0].get("status") != "pass":
                errs.append("expected one passed step for E1")
                continue
            checks = matches[0].get("auto")
            if (not isinstance(checks, list) or not checks
                    or not all(isinstance(test, dict) and test.get("ok") is True and isinstance(test.get("key"), str) for test in checks)):
                errs.append("E1 requires non-empty auto checks with string keys all ok=true")
            else:
                keys = [test.get("key") for test in checks]
                missing = sorted(REQUIRED_E1_KEYS - set(keys))
                duplicates = sorted(k for k in REQUIRED_E1_KEYS if keys.count(k) > 1)
                if missing or duplicates:
                    errs.append(
                        f"E1 requires exact checks {sorted(REQUIRED_E1_KEYS)} "
                        f"(missing={missing}, duplicates={duplicates})"
                    )
            continue
        if step_id not in ok_ids:
            errs.append(f"expected step {step_id} in pass/partial")
        if len(matches) != 1 or matches[0].get("status") not in ("pass", "partial"):
            errs.append(f"expected one passed or partial step for {step_id}")
            continue
        checks = matches[0].get("auto")
        if (not isinstance(checks, list) or not all(isinstance(test, dict) for test in checks)
                or not any(test.get("ok") is True for test in checks)
                or any(test.get("ok") is False for test in checks)):
            errs.append(f"missing or failed evidence for {step_id}")

    errs.extend(validate_pion_station_proof(r, steps, pass_ids, partial_ids, args))

    if args.cloud_rehearsal:
        if r.get("machine") != "cloud_windows_vm" or r.get("env") != "cloud_windows_vm":
            errs.append("missing cloud_windows_vm provenance")
        if args.mode == "full" and (not hr.startswith("CLOUD_WINDOWS_VM_RECEIPT=") or "machine=cloud_windows_vm/" not in hr):
            errs.append("wrong hand-verify environment")
    else:
        if r.get("env") not in (None, "") or r.get("machine") == "cloud_windows_vm":
            errs.append("expected a real Windows receipt without a cloud environment")
        elif args.mode == "full" and not hr.startswith("REAL_WINDOWS_RECEIPT="):
            errs.append("expected a real Windows receipt without a cloud environment")

    if args.allow_human_waived and args.phase2_receipt is None:
        errs.append("--allow-human-waived requires --phase2-receipt")
    if args.allow_human_waived and args.cloud_rehearsal:
        errs.append("--allow-human-waived is not valid with --cloud-rehearsal")

    phase2_checked = False
    if args.phase2_receipt is not None:
        if len(args.phase2_receipt) > 1:
            errs.append("duplicate --phase2-receipt argument")
        elif not args.phase2_receipt[0].strip():
            errs.append("empty --phase2-receipt path")
        else:
            phase2_checked = True
            errs.extend(validate_phase2(args.phase2_receipt[0], args))

    if errs:
        print("BATCH_RECEIPT_BLOCKED:")
        for e in errs:
            print(f"  - {e}")
        sys.exit(1)

    p2_tag = " phase2=ok" if phase2_checked else ""
    if args.mode == "main-only":
        print(
            f"BATCH_RECEIPT_OK: mode=main-only result={r.get('result')} "
            f"main_sha={str(r.get('main_sha',''))[:10]} main_source={r.get('main_source', '')} "
            f"blocked=0 fail=0 leftovers=0"
        )
    else:
        print(
            f"BATCH_RECEIPT_OK: result={r.get('result')} candidate={r.get('candidate_version')} "
            f"sha={str(r.get('candidate_sha',''))[:10]} steps_auto={r.get('steps_auto')} "
            f"steps_partial={r.get('steps_partial')} blocked=0 fail=0 leftovers=0{p2_tag}"
        )


if __name__ == "__main__":
    main()
