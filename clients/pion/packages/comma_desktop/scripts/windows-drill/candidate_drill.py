"""Supervise the two opt-in Windows drills. Only the scanned evidence leaves the runner."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from urllib.parse import unquote
from zipfile import ZipFile

HERE = Path(__file__).resolve().parent
SHA = "3e580a84ad4d9dd39f08f724f80a816a5ad0b776"
VERSION = "2.0.0-pion.8"
PROD_RUN = 52102029320
PROD_HASH = "c7e7d4f27d598fe802e58997ad26b43ad6ce35c87ea8320f21d6e6f4eb5c8ef3"
STAGING_RUN = 52102043073
STAGING_CODE = 1103
STAGING_ZIP = f"Comma-Staging-{STAGING_CODE}-x64-win.zip"
ROWS = ("9032", "9119", "9166", "9053", "9071", "9079", "9002", "9105", "9110", "9126", "9156", "webview2")
KNOWN_MISMATCH = {}
AUTO_CLOSE_SECONDS = 10
REMAINING = ["physical GPU", "native Chinese IME", "physical microphone", "in-place upgrade of a real install"]
SECRET = re.compile(rb"phc_[A-Za-z0-9_-]{20,}|bearer-smoke-[\w-]*|(?i:Bearer [\w.+/-]+)")
ENV = "cloud_windows_vm"


def unique(items, label):
    found = list(items)
    if len(found) != 1:
        raise ValueError(f"expected one {label}, got {len(found)}")
    return found[0]


def digest(file):
    h = hashlib.sha256()
    with file.open("rb") as src:
        for block in iter(lambda: src.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def package(file, expected, secrets, unpack=None):
    """Read the build next to Comma. NuGet URI-escapes names in lib/<target>/."""
    with ZipFile(file) as archive:
        entries = [(info, unquote(info.filename).replace("\\", "/")) for info in archive.infolist()]
        build, name = unique(((i, n) for i, n in entries if re.fullmatch(
            r"(?:[^/]+/)?resources/build\.json" if unpack is None else r"lib/[^/]+/resources/build\.json", n)),
            "resources/build.json")
        data = json.loads(archive.read(build).decode("utf-8-sig"))
        if data.get("posthogKey"):
            secrets.add(data["posthogKey"].encode())
        for field, value in dict(expected, buildSha=SHA).items():
            if data.get(field) != value:
                raise ValueError(f"unexpected {field} in {file.name}")
        prefix = name[:-len("resources/build.json")]
        unique((i for i, n in entries if n.lower() == (prefix + "comma.exe").lower()), "Comma executable")
        if unpack is not None:
            for info, path in entries:
                if info.is_dir() or not path.startswith(prefix):
                    continue
                parts = path[len(prefix):].split("/")
                if any(p in ("", ".", "..") or ":" in p for p in parts):
                    raise ValueError("invalid path in package")
                target = unpack.joinpath(*parts)
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(info) as src, target.open("xb") as dest:
                    shutil.copyfileobj(src, dest)


def write_json(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def run(command, log, seconds, env):
    # Use files. A grandchild keeping a pipe open must not extend the wait on Windows.
    with log.open("wb") as out:
        try:
            return subprocess.run(command, env=env, timeout=seconds, stdout=out, stderr=out,
                                  stdin=subprocess.DEVNULL, check=False).returncode
        except subprocess.TimeoutExpired:
            out.write(b"\nDrill deadline exceeded.\n")
            return 124


def batch(prod, staging, staging_hash, work, raw, env):
    args = ["pwsh", "-NoProfile", "-NonInteractive", "-File", HERE / "lsun-batch-verify.ps1",
            "-CandidatePackage", prod, "-CandidateSha256", PROD_HASH, "-CandidateVersion", VERSION,
            "-CandidateSha", SHA, "-MainZip", staging, "-MainZipSha256", staging_hash, "-MainSha", SHA,
            "-Tester", "actions", "-Machine", ENV, "-Python", sys.executable,
            "-Stub", HERE.parent / "stub_api.py", "-Synch", work / "app/resources/native/win32/x64/synch.exe",
            "-LimitMinutes", "14"]
    rc = run(args, raw / "batch.log", 860, env)
    # Run-Program saves each child's stdout and stderr before the final receipt is written.
    # Keep those diagnostics even on a timeout. The current smoke step writes smoke.log.
    folder = unique(work.glob("comma-lsun-verify-*/receipt"), "batch evidence directory")
    for name in ("receipt.json", "summary.txt", "firewall-traces.txt", "candidate.png", "hand-verify.log", "quit.log",
                 "smoke-test.log", "native-probe.log"):
        path = folder / name
        if name == "smoke-test.log" and not path.is_file():
            path = folder / "smoke.log"
        if path.is_file():
            shutil.copyfile(path, raw / name)
    if not (raw / "receipt.json").is_file():
        raise RuntimeError(f"batch exited {rc} without receipt.json. See scanned logs.")
    check = run([sys.executable, HERE / "check-batch-receipt.py", raw / "receipt.json",
                 "--candidate-sha", SHA, "--candidate-sha256", PROD_HASH, "--candidate-version", VERSION,
                 "--main-sha", SHA, "--main-zip-sha256", staging_hash, "--cloud-rehearsal"],
                raw / "checker.log", 15, env)
    if rc or check:
        raise RuntimeError(f"batch exited {rc}, receipt checker exited {check}. See scanned logs.")


def phase2(prod, work, raw, env):
    """Exercise the operator's default local service and quit path with the same verified package."""
    rc = run(["pwsh", "-NoProfile", "-NonInteractive", "-File", HERE / "lsun-phase2-hand.ps1",
              "-CandidatePackage", prod, "-CandidateSha256", PROD_HASH, "-CandidateVersion", VERSION,
              "-CandidateSha", SHA, "-Python", sys.executable, "-AutoCloseSeconds", str(AUTO_CLOSE_SECONDS),
              "-LimitMinutes", "5"], raw / "phase2.log", 320, env)
    root = unique(work.glob("comma-phase2-hand-*"), "phase 2 run directory")
    folder = root / "receipt"
    for name in ("phase2-receipt.json", "firewall-traces.txt", "quit.log", "summary.txt"):
        path = folder / name
        if path.is_file():
            shutil.copyfile(path, raw / (name if name.startswith("phase2-") else "phase2-" + name))
    if rc or set(root.iterdir()) != {folder}:
        raise RuntimeError(f"phase 2 exited {rc} or left files outside receipt. See scanned logs.")
    receipt = json.loads((folder / "phase2-receipt.json").read_text(encoding="utf-8-sig"))
    expected = dict(candidate_version=VERSION, candidate_sha=SHA, candidate_sha256=PROD_HASH,
                    api_mode="loopback_stub", auto_close_seconds=AUTO_CLOSE_SECONDS,
                    human_only=dict(chinese_ime="not_run", microphone="not_run"),
                    leftover_procs=[], leftover_traces=[], error="")
    if (any(receipt.get(k) != v for k, v in expected.items()) or
            any(receipt.get(k) is not True for k in ("window_shown", "auto_close_triggered", "clean_exit"))):
        raise RuntimeError("invalid phase 2 receipt. See scanned logs.")


def window(work, raw, env):
    from winvm_stub import serve
    home = work / "home"
    for key, directory in (("USERPROFILE", home), ("HOME", home), ("LOCALAPPDATA", home / "AppData/Local"),
                           ("APPDATA", home / "AppData/Roaming"), ("INVAR_DOWNLOADS_DIR", home / "Downloads")):
        directory.mkdir(parents=True, exist_ok=True)
        env[key] = str(directory)
    env["INVAR_APP_ID"] = "surf.comma.winvm." + str(os.getpid())
    with serve(home / "Comma Drive", work / "data") as (url, trace):
        rc = run(["pwsh", "-NoProfile", "-NonInteractive", "-STA", "-File", HERE / "winvm-btier.ps1",
                  "-Exe", work / "app/comma.exe", "-DataDir", work / "data", "-ApiBase", url,
                  "-Evidence", raw], raw / "window.log", 790, env)
    write_json(raw / "stub.json", trace)
    if rc:
        raise RuntimeError(f"window driver exited {rc}. See scanned logs.")


def complete(raw, row, number):
    """Don't credit a flat frame, an empty UIA tree, or just the driver's initial Esc presses."""
    win = row.get("window")
    if not (win and win.get("foreground") and re.fullmatch(r"0x[1-9A-F][0-9A-F]*", win.get("hwnd", ""))
            and win.get("width", 0) > 0 and win.get("height", 0) > 0 and win.get("dpi", 0) > 0):
        return False
    if not any(a["kind"] in ("left", "right", "double") for a in row.get("actions", [])):
        return False
    frames = row.get("frames", [])
    checks = row.get("assertions", [])
    if not (frames and len(checks) > len(frames) and all(a["ok"] is True for a in checks)):
        return False
    if row.get("screenshots") != [f["png"] for f in frames]:
        return False
    uia = False
    for frame in frames:
        name = frame["png"]
        if not (re.fullmatch(number + r"-[a-z0-9-]+\.png", name) and frame["rgb_bins"] >= 4
                and frame["window"]["hwnd"] == win["hwnd"] and frame["window"]["foreground"]):
            return False
        with (raw / name).open("rb") as image:
            if image.read(8) != b"\x89PNG\r\n\x1a\n":
                return False
        if "uia" in frame:
            if frame["uia"] != name[:-4] + ".json":
                return False
            nodes = json.loads((raw / frame["uia"]).read_text(encoding="utf-8-sig"))
            uia |= any(n["framework"] == "mbui" and n["visible"] for n in nodes)
    return uia


def summarize_rows(raw, summary):
    outcomes = {}
    for number in ROWS:
        path = raw / f"row-{number}.json"
        row = dict(window=None, actions=[], assertions=[], screenshots=[], frames=[])
        try:
            data = json.loads(path.read_text(encoding="utf-8-sig"))
            if data.get("number") != number or not isinstance(data.get("screenshots"), list):
                raise ValueError("invalid row")
            row.update(data)
            if row["outcome"] == "observed" and not complete(raw, row, number):
                raise ValueError("incomplete evidence")
        except (AttributeError, KeyError, OSError, TypeError, ValueError) as exc:
            row.update(outcome="blocked", error=f"Missing or incomplete observation ({type(exc).__name__}). See diagnostics.")
        issue = "#9032/#9040/#9045" if number == "9032" else ("#" + number if number.isdigit() else number)
        row.update(number=number, issue=issue, commit_sha=SHA, package_run=PROD_RUN,
                   env=ENV, status="partial", remaining=REMAINING)
        write_json(path, row)
        outcomes[number] = row["outcome"]
        summary.append(f"- {row['issue']} • {row['outcome']} • partial • {len(row['screenshots'])} frames")
    count = sum(outcome == "observed" for outcome in outcomes.values())
    summary.append(f"\n{count}/{len(ROWS)} rows observed. Review the screenshots before crediting any row.")
    summary.append("Still untested • " + ", ".join(REMAINING) + ".")
    return outcomes


def publish(raw, out, secrets):
    """The package, profiles, API traffic and application logs stay outside this directory."""
    out.mkdir()
    for path in raw.iterdir():
        if path.is_symlink() or not path.is_file() or path.suffix not in (".json", ".png", ".txt", ".log"):
            raise ValueError("unexpected evidence file")
        data = path.read_bytes()
        if path.suffix != ".png":
            if path.name == "hand-verify.log":
                # Use the same cloud label as receipt.json for a successful child run.
                data = re.sub(rb"(?m)^REAL_WINDOWS_RECEIPT=", b"CLOUD_WINDOWS_VM_RECEIPT=", data)
            for key in secrets:
                data = data.replace(key, b"<redacted>")
            data = SECRET.sub(b"<redacted>", data)
        (out / path.name).write_bytes(data)
    for path in out.iterdir():
        data = path.read_bytes()
        if SECRET.search(data) or any(k in data for k in secrets):
            raise ValueError("refusing to publish unredacted evidence")
    (out / "scan-ok").write_text("ok\n", encoding="ascii")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["winvm_btier", "batch_rehearsal"])
    mode = parser.parse_args().mode
    temp = Path(os.environ["RUNNER_TEMP"])
    work, raw = temp / "candidate-work", temp / "candidate-raw"
    work.mkdir()
    raw.mkdir()
    env = dict(os.environ, TEMP=str(work), TMP=str(work), PYTHONUTF8="1")
    secrets = set()
    summary = [f"### {mode} • {ENV}", f"- Candidate {VERSION} • commit {SHA}",
               f"- Prod inherit run {PROD_RUN} • expected nupkg SHA-256 {PROD_HASH}"]
    meta = dict(candidate_version=VERSION, commit_sha=SHA, env=ENV, package_run=PROD_RUN)
    ok = False
    try:
        prod = unique((temp / "candidate-prod").rglob("*-prod-full.nupkg"), "Prod full nupkg")
        meta["candidate_sha256"] = digest(prod)
        if meta["candidate_sha256"] != PROD_HASH:
            raise ValueError("Prod nupkg SHA-256 mismatch")
        package(prod, dict(identity="inherit", channel="prod", version=VERSION), secrets, work / "app")
        summary.append("- Candidate package identity and SHA-256 verified.")
        if mode == "batch_rehearsal":
            staging = unique((temp / "candidate-staging").rglob(STAGING_ZIP), STAGING_ZIP)
            staging_hash = digest(staging)
            meta.update(main_zip=STAGING_ZIP, main_zip_sha256=staging_hash, staging_run=STAGING_RUN)
            summary.append(f"- Staging own run {STAGING_RUN} • {STAGING_ZIP} SHA-256 {staging_hash}")
            package(staging, dict(identity="own", channel="staging", versionCode=STAGING_CODE), secrets)
            batch(prod, staging, staging_hash, work, raw, env)
            summary.append("- check-batch-receipt.py accepted receipt.json • isolated rehearsal only.")
            phase2(prod, work, raw, env)
            summary.append("- Phase 2 • local stub, visible window, scheduled quit and cleanup verified.")
            summary.append("- Human only • Chinese IME composition and microphone recording not run.")
        else:
            window(work, raw, env)
        ok = True
    except Exception as exc:
        (raw / "error.txt").write_text(str(exc), encoding="utf-8")
    write_json(raw / "packages.json", meta)
    if mode == "winvm_btier":
        outcomes = summarize_rows(raw, summary)
        summary.append("- #9002 checks Esc outside IME composition. A human must check Chinese composition separately.")
        expected = dict.fromkeys(ROWS, "observed")
        for number, reason in KNOWN_MISMATCH.items():
            expected[number] = "mismatch"
            summary.append(f"- Expected mismatch #{number} • {reason}")
            if outcomes.get(number) != "mismatch":
                summary.append(f"- #{number} was {outcomes.get(number)}. Review the evidence and update KNOWN_MISMATCH.")
        ok = ok and outcomes == expected
    if not ok:
        summary.append("- Incomplete or failed checks. Inspect the scanned artifact.")
    publish(raw, temp / "candidate-out", secrets)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as fh:
        print("\n".join(summary), file=fh)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
