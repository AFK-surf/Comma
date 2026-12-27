#!/usr/bin/env python3
"""Strict receipt.json validator for lsun-batch-verify.ps1.
Exits non-zero if candidate steps were blocked/skipped, restarts!=2/2,
SHAs mismatch, or any leftover process/trace/failure occurred — prevents
lsun-batch-verify.ps1 exit-0 false-green on 'partial' blocked runs.
"""
import argparse
import json
import re
import sys

REQUIRED_E1_KEYS = frozenset(("state_diff", "processes", "files_registry"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("receipt_json")
    ap.add_argument("--candidate-sha", required=True)
    ap.add_argument("--candidate-sha256", required=True)
    ap.add_argument("--candidate-version", required=True)
    ap.add_argument("--main-sha", required=True)
    ap.add_argument("--main-zip-sha256", required=True)
    ap.add_argument("--cloud-rehearsal", action="store_true")
    args = ap.parse_args()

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
    if not args.candidate_version.strip() or r.get("candidate_version") != args.candidate_version:
        errs.append("candidate_version mismatch")
    for key in ("candidate_sha", "main_sha"):
        expected = getattr(args, key)
        if not re.fullmatch("[0-9a-f]{40}", expected) or r.get(key) != expected:
            errs.append(f"{key} mismatch: got {r.get(key)} want a full commit {expected}")
    for key in ("candidate_sha256", "main_zip_sha256"):
        expected = getattr(args, key)
        actual = r.get(key)
        if not re.fullmatch("[0-9a-fA-F]{64}", expected) or not isinstance(actual, str) or actual.lower() != expected.lower():
            errs.append(f"{key} mismatch: got {actual} want a full SHA-256 {expected}")

    if r.get("fail"):
        errs.append(f"fail steps non-empty: {r.get('fail')}")
    if r.get("blocked"):
        errs.append(f"blocked steps non-empty: {r.get('blocked')}")
    hr = str(r.get("hand_verify_receipt", ""))
    if not re.search(r"\brestarts=2/2\b", hr):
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
    for step_id in ("C1", "C2", "C10", "M1", "M2", "M3", "M4", "E1"):
        matches = [step for step in steps if step.get("id") == step_id]
        if step_id == "E1":
            if step_id not in pass_ids or step_id in partial_ids:
                errs.append("expected step E1 in pass and not in partial")
            if len(matches) != 1 or matches[0].get("status") != "pass":
                errs.append("expected one passed step for E1")
                continue
            checks = matches[0].get("auto")
            if (not isinstance(checks, list) or not checks
                    or not all(isinstance(test, dict) and test.get("ok") is True for test in checks)):
                errs.append("E1 requires non-empty auto checks all ok=true")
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

    if args.cloud_rehearsal:
        if r.get("machine") != "cloud_windows_vm" or r.get("env") != "cloud_windows_vm":
            errs.append("missing cloud_windows_vm provenance")
        if not hr.startswith("CLOUD_WINDOWS_VM_RECEIPT=") or "machine=cloud_windows_vm/" not in hr:
            errs.append("wrong hand-verify environment")
    elif (r.get("env") not in (None, "") or r.get("machine") == "cloud_windows_vm"
          or not hr.startswith("REAL_WINDOWS_RECEIPT=")):
        errs.append("expected a real Windows receipt without a cloud environment")

    if errs:
        print("BATCH_RECEIPT_BLOCKED:")
        for e in errs:
            print(f"  - {e}")
        sys.exit(1)

    print(
        f"BATCH_RECEIPT_OK: result={r.get('result')} candidate={r.get('candidate_version')} "
        f"sha={str(r.get('candidate_sha',''))[:10]} steps_auto={r.get('steps_auto')} "
        f"steps_partial={r.get('steps_partial')} blocked=0 fail=0 leftovers=0"
    )


if __name__ == "__main__":
    main()
