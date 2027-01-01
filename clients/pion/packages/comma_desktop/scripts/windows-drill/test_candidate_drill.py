"""Local checks for candidate_drill.py. No installed application or live service is used."""
import contextlib
import http.client
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit
from zipfile import ZipFile

import candidate_drill as drill
import winvm_stub as fixtures


def _load_check_batch_receipt():
    path = drill.HERE / "check-batch-receipt.py"
    spec = importlib.util.spec_from_file_location("check_batch_receipt", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


CHECK_BATCH_RECEIPT = _load_check_batch_receipt()


class CandidateTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.raw = self.work / "evidence"
        self.raw.mkdir()
        self.prod = self.work / "candidate-prod-full.nupkg"
        self.staging = self.work / drill.STAGING_ZIP
        self.key = "phc_" + "example" * 5
        with ZipFile(self.prod, "w") as pkg:
            spec = ('<?xml version="1.0" encoding="utf-8"?>'
                    '<package xmlns="http://schemas.microsoft.com/packaging/2010/07/nuspec.xsd">'
                    f"<metadata><id>surf.comma.desktop</id><version>{drill.VERSION}</version></metadata></package>")
            pkg.writestr("surf.comma.desktop.nuspec", spec.encode("utf-8-sig"))
            pkg.writestr("lib/app/comma.exe", b"fixture")
            pkg.writestr("lib/app/Squirrel.exe", b"updater")
            pkg.writestr("lib/app/resources/build.json", json.dumps(dict(
                identity="inherit", channel="prod", version=drill.VERSION, buildSha=drill.SHA, posthogKey=self.key,
                posthogHost="https://analytics.invalid", feedBase="https://updates.invalid")))
            pkg.writestr("lib/app/resources/one%20file", b"decoded")
            pkg.writestr("lib/app/resources/native/win32/x64/synch.exe", b"fixture")
        with ZipFile(self.staging, "w") as pkg:
            pkg.writestr("Comma/Comma.exe", b"fixture")
            pkg.writestr("Comma/resources/build.json", json.dumps(dict(
                identity="own", channel="staging", versionCode=1103, buildSha=drill.SHA)))

    def test_candidate_pins(self):
        self.assertEqual(drill.SHA, "3e580a84ad4d9dd39f08f724f80a816a5ad0b776")
        self.assertEqual(drill.VERSION, "2.0.0-pion.8")
        self.assertEqual(drill.PROD_HASH, "c7e7d4f27d598fe802e58997ad26b43ad6ce35c87ea8320f21d6e6f4eb5c8ef3")
        self.assertEqual((drill.PROD_RUN, drill.STAGING_RUN), (52102029320, 52102043073))
        self.assertEqual(drill.STAGING_ZIP, "Comma-Staging-1103-x64-win.zip")
        self.assertEqual(drill.KNOWN_MISMATCH, {})
        self.assertEqual(len(set(drill.ROWS)), 12)
        self.assertIn("9002", drill.ROWS)
        self.assertIn("webview2", drill.ROWS)

    def test_identify_and_unpack(self):
        keys = set()
        dest = self.work / "app"
        drill.package(self.prod, dict(identity="inherit", channel="prod", version=drill.VERSION), keys, dest)
        self.assertEqual((dest / "resources/one file").read_bytes(), b"decoded")
        self.assertTrue((dest / "comma.exe").is_file())
        self.assertFalse((dest / "surf.comma.desktop.nuspec").exists())
        self.assertEqual(keys, {self.key.encode()})
        drill.package(self.staging, dict(identity="own", channel="staging", versionCode=1103), keys)
        for wrong in (dict(identity="inherit"), dict(channel="prod"), dict(versionCode=1090)):
            with self.assertRaises(ValueError):
                drill.package(self.staging, wrong, keys)
        with patch.object(drill, "SHA", "1"*40), self.assertRaises(ValueError):
            drill.package(self.staging, dict(identity="own"), keys)
        with self.assertRaises(ValueError):
            drill.unique([self.prod, self.prod], "duplicate nupkg")

    def test_unsafe_path_rejected(self):
        with ZipFile(self.prod, "a") as pkg:
            pkg.writestr("lib/app/%2e%2e/bad", b"x")
        with self.assertRaises(ValueError):
            drill.package(self.prod, {}, set(), self.work / "app")
        self.assertFalse((self.work / "bad").exists())

    def test_publication(self):
        src = self.raw / "window.log"
        src.write_text(self.key + " bEaReR example_1.+/- " + "phc_" + "v"*24 + " bearer", encoding="utf-8")
        out = self.work / "clean"
        drill.publish(self.raw, out, {self.key.encode()})
        self.assertEqual((out / src.name).read_text(), "<redacted> <redacted> <redacted> bearer")
        self.assertTrue((out / "scan-ok").is_file())
        # Images are not edited. A match in a binary must block the entire upload.
        (self.raw / "image.png").write_bytes(b"\0" + self.key.encode())
        with self.assertRaises(ValueError):
            drill.publish(self.raw, self.work / "refuse", set())
        self.assertFalse((self.work / "refuse/scan-ok").exists())

    def write_row(self, raw, n, outcome):
        frame = n + "-input"
        shot = raw / (frame + ".png")
        uia = raw / (frame + ".json")
        shot.write_bytes(fixtures.PICTURES["landscape"])
        drill.write_json(uia, [dict(framework="mbui", visible=True)])
        win = dict(foreground=True, hwnd="0x5F0", width=960, height=750, dpi=96)
        data = dict(number=n, window=win, outcome=outcome, actions=[{"kind": "left"}],
                    assertions=[{"ok": True}, {"ok": outcome == "observed"}], screenshots=[shot.name],
                    frames=[dict(window=win, png=shot.name, uia=uia.name, rgb_bins=12)])
        drill.write_json(raw / f"row-{n}.json", data)
        return data

    def test_rows_need_actions_assertions_and_a_real_frame(self):
        n = drill.ROWS[0]
        path = self.raw / f"row-{n}.json"
        data = self.write_row(self.raw, n, "observed")
        outcomes = drill.summarize_rows(self.raw, [])
        for number in drill.ROWS:
            row = json.loads((self.raw / f"row-{number}.json").read_text(encoding="utf-8"))
            self.assertEqual((row["commit_sha"], row["package_run"], row["env"], row["status"]),
                             (drill.SHA, 52102029320, "cloud_windows_vm", "partial"))
            self.assertEqual(row["outcome"], "observed" if number == n else "blocked")
            self.assertEqual(outcomes[number], row["outcome"])
            self.assertEqual(len(row["remaining"]), 4)
        for missing in (dict(actions=[]), dict(actions=[{"kind": "key", "detail": "Esc"}]),
                        dict(assertions=[dict(ok=True)]), dict(assertions=[dict(ok=True), dict(ok=False)]),
                        dict(window=None), dict(screenshots=[]), dict(frames=[])):
            drill.write_json(path, dict(data, **missing))
            self.assertEqual(drill.summarize_rows(self.raw, [])[n], "blocked")
        drill.write_json(path, data)
        (self.raw / data["frames"][0]["uia"]).unlink()
        self.assertEqual(drill.summarize_rows(self.raw, [])[n], "blocked")
        path.write_text("{", encoding="utf-8")
        self.assertEqual(drill.summarize_rows(self.raw, [])[n], "blocked")

    def test_webview2_row_requires_real_frames_and_keeps_non_numeric_issue(self):
        data = self.write_row(self.raw, "webview2", "observed")
        outcomes = drill.summarize_rows(self.raw, [])
        self.assertEqual(outcomes["webview2"], "observed")
        row = json.loads((self.raw / "row-webview2.json").read_text(encoding="utf-8"))
        self.assertEqual((row["number"], row["issue"], row["outcome"]), ("webview2", "webview2", "observed"))
        bad_shot = self.raw / "9002-mounted.png"
        bad_shot.write_bytes(fixtures.PICTURES["landscape"])
        drill.write_json(self.raw / "row-webview2.json", dict(
            data, screenshots=[bad_shot.name],
            frames=[dict(data["frames"][0], png=bad_shot.name)]))
        self.assertEqual(drill.summarize_rows(self.raw, [])["webview2"], "blocked")

    def test_window_job_requires_all_twelve_observed_including_9002_and_webview2(self):
        def window(work, raw, env):
            for n in drill.ROWS:
                self.write_row(raw, n, outcomes.get(n, "observed"))

        cases = [({}, 0)]
        cases.extend(({n: bad}, 1) for n in drill.ROWS for bad in ("mismatch", "blocked"))
        for outcomes, expected in cases:
            with self.subTest(outcomes=outcomes), tempfile.TemporaryDirectory(dir=self.work) as temp:
                src = Path(temp) / "candidate-prod"
                src.mkdir()
                shutil.copyfile(self.prod, src / self.prod.name)
                summary = Path(temp) / "summary.md"
                with patch.dict(os.environ, RUNNER_TEMP=temp, GITHUB_STEP_SUMMARY=str(summary)), \
                     patch.object(sys, "argv", ["candidate_drill.py", "winvm_btier"]), \
                     patch.object(drill, "PROD_HASH", drill.digest(self.prod)), patch.object(drill, "window", window):
                    self.assertEqual(drill.main(), expected)
                self.assertIn(f"{12 - len(outcomes)}/12 rows observed", summary.read_text(encoding="utf-8"))
                row = json.loads((Path(temp) / "candidate-out/row-9002.json").read_text(encoding="utf-8"))
                self.assertEqual((row["outcome"], row["issue"]), (outcomes.get("9002", "observed"), "#9002"))
                wv = json.loads((Path(temp) / "candidate-out/row-webview2.json").read_text(encoding="utf-8"))
                self.assertEqual((wv["outcome"], wv["issue"]), (outcomes.get("webview2", "observed"), "webview2"))

    def test_mismatched_prod_blocks_launch_but_publishes_diagnostics(self):
        src = self.work / "candidate-prod"
        src.mkdir()
        shutil.copyfile(self.prod, src / self.prod.name)
        summary = self.work / "summary.md"
        with patch.dict(os.environ, RUNNER_TEMP=str(self.work), GITHUB_STEP_SUMMARY=str(summary)), \
             patch.object(sys, "argv", ["candidate_drill.py", "winvm_btier"]), patch.object(drill, "window") as launch:
            self.assertEqual(drill.main(), 1)
            launch.assert_not_called()
        out = self.work / "candidate-out"
        self.assertTrue((out / "scan-ok").is_file())
        self.assertIn("0/12 rows observed", summary.read_text(encoding="utf-8"))
        self.assertIn("SHA-256 mismatch", (out / "error.txt").read_text(encoding="utf-8"))

    def test_batch_summary_uses_the_inner_zip(self):
        for name, file in (("prod", self.prod), ("staging", self.staging)):
            src = self.work / ("candidate-" + name) / "nested"
            src.mkdir(parents=True)
            shutil.copyfile(file, src / file.name)
        summary = self.work / "summary.md"
        with patch.dict(os.environ, RUNNER_TEMP=str(self.work), GITHUB_STEP_SUMMARY=str(summary)), \
             patch.object(sys, "argv", ["candidate_drill.py", "batch_rehearsal"]), \
             patch.object(drill, "PROD_HASH", drill.digest(self.prod)), patch.object(drill, "batch") as batch, \
             patch.object(drill, "phase2") as phase2:
            self.assertEqual(drill.main(), 0)
        sha = drill.digest(self.staging)
        self.assertEqual(batch.call_args.args[2], sha)
        prod, _, _, work, raw, env = batch.call_args.args
        phase2.assert_called_once_with(prod, work, raw, env)
        self.assertIn("microphone recording not run", summary.read_text(encoding="utf-8"))
        self.assertIn(f"{drill.STAGING_ZIP} SHA-256 {sha}", summary.read_text(encoding="utf-8"))
        meta = json.loads((self.work / "candidate-out/packages.json").read_text(encoding="utf-8"))
        self.assertEqual((meta["package_run"], meta["staging_run"], meta["main_zip_sha256"]),
                         (52102029320, 52102043073, sha))
        self.assertIn("Prod inherit run 52102029320", summary.read_text(encoding="utf-8"))
        self.assertIn("Staging own run 52102043073", summary.read_text(encoding="utf-8"))

    def test_local_sign_in_and_authenticated_fixtures(self):
        data, drive = self.work / "data", self.work / "drive"
        with fixtures.serve(drive, data) as (url, trace):
            def request_meta(path, token="", payload=None, expected=200):
                conn = http.client.HTTPConnection("127.0.0.1", urlsplit(url).port)
                headers = {"x-comma-session-transport": "bearer"}
                if token:
                    headers["authorization"] = "Bearer " + token
                try:
                    conn.request("POST" if payload is not None else "GET", path, body=payload, headers=headers)
                    reply = conn.getresponse()
                    self.assertEqual(reply.status, expected, path)
                    return reply.read(), reply.getheader("Content-Type")
                finally:
                    conn.close()

            def request(path, token="", payload=None, expected=200):
                return request_meta(path, token=token, payload=payload, expected=expected)[0]

            login = "/v1/comma/auth/email/"
            request(login + "login", payload=b'{"email":"lin@example.com"}')
            token = json.loads(request(login + "verify", payload=b'{"code":"424242"}'))["token"]
            bootstrap = "/v1/comma/me/bootstrap"
            request(bootstrap, payload=b"{}", expected=401)
            request(bootstrap, token)  # The base smoke stub also answers GET. It cannot mark login ready.
            self.assertNotIn("bootstrap", trace)
            ready = json.loads(request(bootstrap, token, payload=b"{}"))
            self.assertEqual((ready["status"], ready["workspace"]["id"]), ("ready", "ws_1"))
            self.assertEqual(trace["bootstrap"], 1)
            request(fixtures.TASKS, expected=401)
            tasks = json.loads(request(fixtures.TASKS + "?archive=include", token))["data"]
            self.assertEqual([t["id"] for t in tasks], ["vm_" + n for n in fixtures.NAMES])
            self.assertEqual(sum(t["archive_availability"]["allowed"] for t in tasks), 1)
            for name in fixtures.NAMES:
                conv = fixtures.TASKS + "/vm_" + name
                message = json.loads(request(conv, token))["messages"][0]
                base = f"{conv}/messages/{message['message_id']}/attachments/"
                self.assertEqual(json.loads(request(conv + "?after_seq=1", token))["messages"], [])
                if name == "docs":
                    self.assertEqual([p["file_name"] for p in message["content"]],
                                     ["report.md", "berths.md", "sample.md", "preview.html"])
                    for i, part in enumerate(message["content"]):
                        expected_mime = "text/html; charset=utf-8" if part["file_name"] == "preview.html" else "text/markdown"
                        self.assertEqual(part["mime_type"], expected_mime)
                        content, content_type = request_meta(base + str(i), token)
                        self.assertEqual(content_type, expected_mime)
                        self.assertEqual(content, fixtures.DOCUMENTS[part["file_name"]])
                        if part["file_name"] == "report.md":
                            self.assertIn(b"$$\nx^2\n$$", content)
                        if part["file_name"] == "preview.html":
                            text = content.decode("utf-8")
                            self.assertIn("#1e88e5", text)
                            self.assertIn("Harbor Preview", text)
                            for forbidden in ("http://", "https://", "//", "<script", "@import", "<link"):
                                self.assertNotIn(forbidden, text.lower())
                elif name in fixtures.IMAGES:
                    request(base + "0", expected=401)
                    self.assertEqual(request(base + "0", token), fixtures.PICTURES[name])
                else:
                    self.assertEqual(message["content"][0]["text"], fixtures.TEXT[name])
            for suffix in ("task-requests?status=all", "devices?limit=20", "agent-models", "subscription-accounts"):
                request(fixtures.WORKSPACE + "/" + suffix, token)
            request("/v1/comma/model-catalog", token)
            self.assertEqual(json.loads(request("/__winvm")), trace)
            for name in ("login", "bootstrap", "inbox", "catalog", "devices", *fixtures.DOCUMENTS):
                self.assertEqual(trace[name], 1)
            db = sqlite3.connect(data / "cache.sqlite")
            try:
                journal = json.loads(db.execute("SELECT v FROM kv WHERE k='meeting-tasks'").fetchone()[0])
                self.assertEqual(journal[0]["account"], url + ":u_smoke")
                self.assertTrue((drive / journal[0]["final"]["recording"]["driveFile"]["path"]).is_file())
            finally:
                db.close()

    def cli(self, cmd, status):
        log = self.work / "cli.log"
        env = dict(os.environ, TMPDIR=str(self.work), TEMP=str(self.work), TMP=str(self.work))
        rc = drill.run(cmd, log, 60, env)
        output = log.read_text(encoding="utf-8-sig", errors="replace")
        self.assertEqual(rc, status, output)
        return output

    @unittest.skipUnless(shutil.which("pwsh"), "requires PowerShell")
    def test_real_kit_check_with_synthetic_packages(self):
        for script in ("lsun-batch-verify.ps1", "lsun-phase2-hand.ps1"):
            cmd = ["pwsh", "-NoProfile", "-NonInteractive", "-File", drill.HERE / script,
                   "-CheckKit", "-CandidatePackage", self.prod, "-CandidateSha256", drill.digest(self.prod),
                   "-Python", sys.executable]
            if script == "lsun-batch-verify.ps1":
                cmd += ["-MainZip", self.staging, "-MainZipSha256", drill.digest(self.staging), "-MainSha", drill.SHA]
            else:
                cmd += ["-NoPrompt", "-PromptTimeoutSeconds", "30"]
            self.assertIn("kit ok: candidate 2.0.0-pion.8", self.cli(cmd, 0))
        bad_timeout = ["pwsh", "-NoProfile", "-NonInteractive", "-File", drill.HERE / "lsun-phase2-hand.ps1",
                       "-CheckKit", "-CandidatePackage", self.prod, "-CandidateSha256", drill.digest(self.prod),
                       "-Python", sys.executable, "-PromptTimeoutSeconds", "0"]
        self.assertIn("PromptTimeoutSeconds", self.cli(bad_timeout, 1))
        self.assertFalse(list(self.work.glob("comma-*")))

    @unittest.skipUnless(shutil.which("pwsh"), "requires PowerShell")
    def test_phase2_checks_the_digest_and_every_build_identity_field_before_launch(self):
        cmd = ["pwsh", "-NoProfile", "-NonInteractive", "-File", drill.HERE / "lsun-phase2-hand.ps1",
               "-CheckKit", "-Python", sys.executable, "-CandidatePackage"]
        self.assertIn("SHA-256 mismatch", self.cli(cmd + [self.prod], 1))
        wrong = self.work / "wrong.nupkg"
        for change in (dict(channel="staging"), dict(identity="own"), dict(version="2.0.0-pion.7"), dict(buildSha="0"*40)):
            with self.subTest(change=change):
                build = dict(channel="prod", identity="inherit", version=drill.VERSION, buildSha=drill.SHA)
                with ZipFile(wrong, "w") as pkg:
                    pkg.writestr("lib/app/comma.exe", b"fixture")
                    pkg.writestr("lib/app/resources/build.json", json.dumps({**build, **change}))
                self.assertIn("unexpected candidate build.json",
                              self.cli(cmd + [wrong, "-CandidateSha256", drill.digest(wrong)], 1))
        self.assertFalse(list(self.work.glob("comma-*")))

    @unittest.skipUnless(shutil.which("pwsh"), "requires PowerShell")
    def test_phase2_portable_identity_loopback_and_read_only_firewall(self):
        output = self.cli(["pwsh", "-NoProfile", "-NonInteractive", "-File", drill.HERE / "lsun-phase2-hand-check.ps1",
                           "-Package", self.prod, "-Digest", drill.digest(self.prod), "-Interpreter", sys.executable], 0)
        self.assertIn("lsun-phase2-hand-ok", output)

    def test_phase2_rehearsal_requires_a_visible_window_scheduled_exit_and_clean_directory(self):
        root = self.work / "comma-phase2-hand-test"
        folder = root / "receipt"
        folder.mkdir(parents=True)
        path = folder / "phase2-receipt.json"
        good = dict(candidate_version=drill.VERSION, candidate_sha=drill.SHA, candidate_sha256=drill.PROD_HASH,
                    api_mode="loopback_stub", clean_exit=True, error="", leftover_procs=[], leftover_traces=[],
                    auto_close_seconds=10, window_shown=True, auto_close_triggered=True,
                    human_only=dict(chinese_ime="not_run", microphone="not_run"))

        def exercise(**changes):
            drill.write_json(path, dict(good, **changes))
            drill.phase2(self.prod, self.work, self.raw, dict(os.environ))

        with patch.object(drill, "run", return_value=0) as run:
            exercise()
            command = run.call_args.args[0]
            self.assertEqual(command[4].name, "lsun-phase2-hand.ps1")
            args = dict(zip(command[5::2], command[6::2]))
            self.assertEqual((args["-CandidatePackage"], args["-CandidateSha"], args["-CandidateSha256"],
                              args["-CandidateVersion"]), (self.prod, drill.SHA, drill.PROD_HASH, drill.VERSION))
            self.assertEqual(args["-AutoCloseSeconds"], "10")
            self.assertNotIn("-ApiBase", command)
            self.assertNotIn("-Stub", command)
            self.assertNotIn("-CheckKit", command)
            self.assertEqual((self.raw / path.name).read_bytes(), path.read_bytes())
            for change in (dict(candidate_sha="a"*40), dict(candidate_sha256="a"*64), dict(candidate_version="other"),
                           dict(api_mode="explicit"), dict(clean_exit=1), dict(error="aborted"), dict(window_shown=False),
                           dict(auto_close_seconds=0), dict(auto_close_triggered=False), dict(leftover_procs=["comma"]),
                           dict(leftover_traces=["firewall"]), dict(human_only={}),
                           dict(human_only=dict(chinese_ime="pass", microphone="not_run"))):
                with self.subTest(change=change), self.assertRaises(RuntimeError):
                    exercise(**change)
            (folder / "firewall-traces.txt").write_text("rule detail", encoding="utf-8")
            run.return_value = 1
            with self.assertRaises(RuntimeError):
                exercise()
            self.assertEqual((self.raw / "phase2-firewall-traces.txt").read_text(encoding="utf-8"), "rule detail")
            run.return_value = 0
            (root / "forgotten").mkdir()
            with self.assertRaises(RuntimeError):
                exercise()

    def test_child_diagnostics_are_scanned_even_without_a_receipt(self):
        folder = self.work / "comma-lsun-verify-timeout/receipt"
        folder.mkdir(parents=True)
        for name in ("hand-verify.log", "quit.log", "smoke.log", "native-probe.log", "unrelated.log"):
            (folder / name).write_text(f"exit 1\n--- stdout\n{name}\n--- stderr\n{self.key}", encoding="utf-8")
        with patch.object(drill, "run", return_value=124):
            with self.assertRaisesRegex(RuntimeError, "without receipt.json"):
                drill.batch(self.prod, self.staging, drill.digest(self.staging), self.work, self.raw, dict(os.environ))
        out = self.work / "published"
        drill.publish(self.raw, out, {self.key.encode()})
        self.assertEqual({p.name for p in out.iterdir()},
                         {"scan-ok", "hand-verify.log", "quit.log", "smoke-test.log", "native-probe.log"})
        for name in ("hand-verify.log", "quit.log", "smoke-test.log", "native-probe.log"):
            log = (out / name).read_text(encoding="utf-8")
            self.assertIn(name.replace("smoke-test", "smoke"), log)
            self.assertIn("--- stderr\n<redacted>", log)
            self.assertNotIn(self.key, log)

    def cloud_receipt(self):
        prod_hash = drill.digest(self.prod)
        staging_hash = drill.digest(self.staging)
        hand = 'CLOUD_WINDOWS_VM_RECEIPT="passed(tester=actions,machine=cloud_windows_vm/Windows,restarts=2/2)"'
        partial_ids = ["C1", "C2", "C10", "M1", "M2", "M3", "M4"]
        ids = [*partial_ids, "E1"]
        e1_auto = [{"key": "state_diff", "ok": True}, {"key": "processes", "ok": True},
                   {"key": "files_registry", "ok": True}]
        return {"schema": 1, "result": "partial", "partial": partial_ids, "pass": ["E1"], "fail": [], "blocked": [],
                "env": drill.ENV, "machine": drill.ENV, "candidate_version": drill.VERSION,
                "candidate_sha": drill.SHA, "main_sha": drill.SHA, "main_zip_sha256": staging_hash,
                "candidate_sha256": prod_hash, "hand_verify_receipt": hand,
                "leftover_procs": [], "leftover_traces": [], "ended_by_force": [],
                "steps": [dict(id=n, status="pass" if n == "E1" else "partial",
                               auto=e1_auto if n == "E1" else [{"ok": True}]) for n in ids]}

    def check_receipt(self, receipt, expected, cloud=False, status=1, phase2=None, waived=(), phase2_path=None,
                      phase2_paths=None, require_pion_smoke=False, mode=None):
        path = self.work / "receipt.json"
        drill.write_json(path, receipt)
        args = [str(path)]
        if mode is not None:
            args.extend(["--mode", mode])
        for key, value in expected.items():
            args.extend(["--" + key.replace("_", "-"), value])
        if cloud:
            args.append("--cloud-rehearsal")
        if require_pion_smoke:
            args.append("--require-pion-smoke")
        if phase2_paths is not None:
            for item in phase2_paths:
                args.extend(["--phase2-receipt", str(item)])
        elif phase2_path is not None:
            args.extend(["--phase2-receipt", str(phase2_path)])
        elif phase2 is not None:
            p2 = self.work / "phase2-receipt.json"
            if isinstance(phase2, str):
                p2.write_text(phase2, encoding="utf-8")
            else:
                drill.write_json(p2, phase2)
            args.extend(["--phase2-receipt", str(p2)])
        for key in waived:
            args.extend(["--allow-human-waived", key])
        stdout = io.StringIO()
        stderr = io.StringIO()
        rc = 0
        try:
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                CHECK_BATCH_RECEIPT.main(args)
        except SystemExit as exc:
            if exc.code is None:
                rc = 0
            elif isinstance(exc.code, int):
                rc = int(exc.code)
            else:
                stderr.write(f"{exc.code}\n")
                rc = 1
        output = stdout.getvalue() + stderr.getvalue()
        self.assertEqual(rc, status, output)
        if status == 1:
            self.assertIn("BATCH_RECEIPT_BLOCKED", output)
        return output

    def test_check_batch_receipt_cli_subprocess(self):
        cloud = self.cloud_receipt()
        real = dict(cloud, machine="desktop", hand_verify_receipt='REAL_WINDOWS_RECEIPT="passed(restarts=2/2)"')
        del real["env"]
        keys = ("candidate_version", "candidate_sha", "candidate_sha256", "main_sha", "main_zip_sha256")
        expected = {key: cloud[key] for key in keys}
        path = self.work / "receipt.json"
        base_cmd = [sys.executable, drill.HERE / "check-batch-receipt.py", path]
        for key, value in expected.items():
            base_cmd.extend(["--" + key.replace("_", "-"), value])

        drill.write_json(path, real)
        ok_out = self.cli(base_cmd, 0)
        self.assertIn("BATCH_RECEIPT_OK:", ok_out)

        drill.write_json(path, dict(real, blocked=["M2"]))
        blocked_out = self.cli(base_cmd, 1)
        self.assertIn("BATCH_RECEIPT_BLOCKED", blocked_out)

        bad_arg_out = self.cli([*base_cmd, "--allow-human-waived", "unknown_check"], 2)
        self.assertIn("invalid choice", bad_arg_out)

    def test_both_receipt_modes_require_unique_steps_with_real_automatic_evidence(self):
        cloud = self.cloud_receipt()
        real = dict(cloud, machine="desktop", hand_verify_receipt='REAL_WINDOWS_RECEIPT="passed(restarts=2/2)"')
        del real["env"]
        keys = ("candidate_version", "candidate_sha", "candidate_sha256", "main_sha", "main_zip_sha256")
        expected = {key: cloud[key] for key in keys}
        for rehearsal, receipt in ((False, real), (True, cloud)):
            steps = receipt["steps"]
            for bad in (None, "M1", {}, [*steps, None], [*steps, "E1"], [*steps, []]):
                with self.subTest(cloud=rehearsal, bad=bad):
                    self.check_receipt(dict(receipt, steps=bad), expected, rehearsal)
            for item in steps:
                with self.subTest(cloud=rehearsal, step=item["id"]):
                    rest = [s for s in steps if s != item]
                    self.check_receipt(dict(receipt, steps=rest), expected, rehearsal)
                    self.check_receipt(dict(receipt, steps=[*steps, item]), expected, rehearsal)
            for change in (dict(status="blocked"), dict(status="fail"), dict(auto=None), dict(auto={}),
                           dict(auto=[None]), dict(auto=[]), dict(auto=[{"ok": 1}]),
                           dict(auto=[{"ok": True}, {"ok": False}])):
                with self.subTest(cloud=rehearsal, change=change):
                    self.check_receipt(dict(receipt, steps=[*steps[:-1], dict(steps[-1], **change)]),
                                       expected, rehearsal)

    def test_e1_must_pass_with_all_true_checks_while_other_steps_allow_partial(self):
        cloud = self.cloud_receipt()
        real = dict(cloud, machine="desktop", hand_verify_receipt='REAL_WINDOWS_RECEIPT="passed(restarts=2/2)"')
        del real["env"]
        keys = ("candidate_version", "candidate_sha", "candidate_sha256", "main_sha", "main_zip_sha256")
        expected = {key: cloud[key] for key in keys}
        e1_all = [{"key": "state_diff", "ok": True}, {"key": "processes", "ok": True},
                  {"key": "files_registry", "ok": True}]
        for rehearsal, receipt in ((False, real), (True, cloud)):
            steps = receipt["steps"]
            e1_ok = dict(steps[-1], status="pass", auto=e1_all)
            c1_partial_null = dict(steps[0], status="partial", auto=[{"ok": True}, {"ok": None}])
            self.check_receipt(dict(receipt, steps=[c1_partial_null, *steps[1:-1], e1_ok]), expected, rehearsal, status=0)
            c1_fail = dict(steps[0], status="partial", auto=[{"ok": True}, {"ok": False}])
            self.check_receipt(dict(receipt, steps=[c1_fail, *steps[1:-1], e1_ok]), expected, rehearsal, status=1)
            bad_cases = [
                dict(receipt, **{"pass": [], "partial": [*receipt["partial"], "E1"]},
                     steps=[*steps[:-1], dict(steps[-1], status="partial")]),
                dict(receipt, **{"pass": ["E1"], "partial": [*receipt["partial"], "E1"]}),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="partial")]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass", auto=[{"ok": True}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass", auto=e1_all[:2])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass", auto=[*e1_all, e1_all[0]])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[{"key": "state_diff", "ok": None}, *e1_all[1:]])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass", auto=[{"key": "state_diff", "ok": None}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass", auto=[])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[*e1_all[:2], {"key": "files_registry", "ok": False}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[*e1_all[:2], {"key": "files_registry", "ok": 1}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[*e1_all, {"key": 123, "ok": True}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[*e1_all, {"key": None, "ok": True}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[*e1_all, {"key": ["state_diff"], "ok": True}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[*e1_all, {"key": True, "ok": True}])]),
                dict(receipt, steps=[*steps[:-1], dict(steps[-1], status="pass",
                                                       auto=[{"key": ["state_diff"], "ok": True}, *e1_all[1:]])]),
            ]
            for idx, bad in enumerate(bad_cases):
                with self.subTest(cloud=rehearsal, case=idx):
                    self.check_receipt(bad, expected, rehearsal, status=1)

    def test_receipt_modes_require_all_five_inputs_and_full_commit_matches(self):
        cloud = self.cloud_receipt()
        real = dict(cloud, machine="desktop", hand_verify_receipt='REAL_WINDOWS_RECEIPT="passed(restarts=2/2)"')
        del real["env"]
        keys = ("candidate_version", "candidate_sha", "candidate_sha256", "main_sha", "main_zip_sha256")
        expected = {key: cloud[key] for key in keys}
        for rehearsal, receipt in ((False, real), (True, cloud)):
            self.check_receipt(receipt, expected, rehearsal, status=0)
            for key in keys:
                with self.subTest(cloud=rehearsal, key=key):
                    self.check_receipt(receipt, {k: v for k, v in expected.items() if k != key}, rehearsal, status=2)
                    self.check_receipt(receipt, {**expected, key: ""}, rehearsal)
                    self.check_receipt({**receipt, key: ""}, {**expected, key: ""}, rehearsal)
                    self.check_receipt({**receipt, key: "0" * len(expected[key])}, expected, rehearsal)
            for key in ("candidate_sha", "main_sha"):
                with self.subTest(cloud=rehearsal, commit=key):
                    self.check_receipt(receipt, {**expected, key: drill.SHA[:10]}, rehearsal)
                    self.check_receipt({**receipt, key: drill.SHA + "0"}, expected, rehearsal)
                    for invalid in (drill.SHA[:10], drill.SHA.upper(), "z"*40):
                        self.check_receipt({**receipt, key: invalid}, {**expected, key: invalid}, rehearsal)

        self.check_receipt(cloud, expected)
        for change in (dict(env="other"), dict(machine=drill.ENV), dict(hand_verify_receipt=cloud["hand_verify_receipt"]),
                       dict(hand_verify_receipt="prefix " + real["hand_verify_receipt"]),
                       dict(leftover_traces=["registry key"]), dict(result="fail")):
            with self.subTest(change=change):
                self.check_receipt(dict(real, **change), expected)

    def test_batch_rehearsal_checks_the_output_with_the_cli(self):
        good = self.cloud_receipt()
        prod_hash, staging_hash = good["candidate_sha256"], good["main_zip_sha256"]
        hand = good["hand_verify_receipt"]
        folder = self.work / "comma-lsun-verify-test/receipt"
        folder.mkdir(parents=True)
        (folder / "smoke-test.log").write_text("native smoke output", encoding="utf-8")
        (folder / "firewall-traces.txt").write_text("sample diagnostic", encoding="utf-8")
        (folder / "hand-verify.log").write_text("exit 0\n--- stdout\n" + hand.replace(
            "CLOUD_WINDOWS_VM_RECEIPT=", "REAL_WINDOWS_RECEIPT=") + "\n--- stderr\n", encoding="utf-8")
        run = drill.run

        def fake_windows(command, log, seconds, env):
            if command[0] != "pwsh":
                return run(command, log, seconds, env)
            args = dict(zip(command[5::2], command[6::2]))
            self.assertEqual((args["-CandidateSha"], args["-MainSha"]), (drill.SHA, drill.SHA))
            self.assertEqual(args["-CandidateSha256"], prod_hash)
            self.assertEqual(args["-MainZipSha256"], staging_hash)
            self.assertEqual(args["-MainZip"], self.staging)
            self.assertEqual(args["-Machine"], drill.ENV)
            return 0

        with patch.object(drill, "PROD_HASH", prod_hash), patch.object(drill, "run", fake_windows):
            def exercise(**delta):
                drill.write_json(folder / "receipt.json", dict(good, **delta))
                drill.batch(self.prod, self.staging, staging_hash, self.work, self.raw, dict(os.environ))

            exercise()
            self.assertEqual((self.raw / "smoke-test.log").read_text(encoding="utf-8"), "native smoke output")
            self.assertEqual((self.raw / "firewall-traces.txt").read_text(encoding="utf-8"), "sample diagnostic")
            out = self.work / "published"
            drill.publish(self.raw, out, set())
            self.assertIn(hand, (out / "hand-verify.log").read_text(encoding="utf-8"))
            self.assertIn("BATCH_RECEIPT_OK", (self.raw / "checker.log").read_text(encoding="utf-8"))
            for change in (dict(hand_verify_receipt=hand.replace("2/2", "2/20")), dict(blocked=["M2"]),
                           dict(candidate_sha="a"*40), dict(main_zip_sha256="b"*64), dict(fail=["C1"]),
                           dict(leftover_procs=["any"]), dict(ended_by_force=["any"]), dict(steps=[]),
                           dict(machine="unknown"), dict(partial=["C1", "C2", "C10"])):
                with self.subTest(change=change), self.assertRaises(RuntimeError):
                    exercise(**change)

    def phase2_receipt(self, expected, cloud=False):
        return {
            "candidate_version": expected["candidate_version"],
            "candidate_sha": expected["candidate_sha"],
            "candidate_sha256": expected["candidate_sha256"],
            "api_mode": "loopback_stub",
            "window_shown": True,
            "clean_exit": True,
            "error": "",
            "leftover_procs": [],
            "leftover_traces": [],
            "human_only": {
                "chinese_ime": "not_run" if cloud else "pass",
                "microphone": "not_run" if cloud else "pass",
            },
            "auto_close_triggered": True if cloud else False,
            "auto_close_seconds": 10 if cloud else 0,
        }

    def test_check_batch_receipt_phase2_cloud_and_real_validation(self):
        cloud = self.cloud_receipt()
        real = dict(cloud, machine="desktop", hand_verify_receipt='REAL_WINDOWS_RECEIPT="passed(restarts=2/2)"')
        del real["env"]
        keys = ("candidate_version", "candidate_sha", "candidate_sha256", "main_sha", "main_zip_sha256")
        expected = {key: cloud[key] for key in keys}

        for rehearsal, receipt in ((False, real), (True, cloud)):
            # Backward compatibility: without --phase2-receipt, output does not include phase2=ok.
            out_no_p2 = self.check_receipt(receipt, expected, rehearsal, status=0)
            self.assertIn("BATCH_RECEIPT_OK:", out_no_p2)
            self.assertNotIn("phase2=ok", out_no_p2)

            # Passing --allow-human-waived without --phase2-receipt must be rejected in both modes.
            for orphan_waived in (("microphone",), ("chinese_ime", "microphone")):
                with self.subTest(cloud=rehearsal, orphan_waived=orphan_waived):
                    self.check_receipt(receipt, expected, rehearsal, status=1, waived=orphan_waived)

            p2 = self.phase2_receipt(expected, cloud=rehearsal)
            out_ok = self.check_receipt(receipt, expected, rehearsal, status=0, phase2=p2)
            self.assertIn("BATCH_RECEIPT_OK:", out_ok)
            self.assertTrue(out_ok.strip().endswith("phase2=ok"), out_ok)

            # Case-insensitive candidate_sha256 and error=None are accepted.
            out_upper = self.check_receipt(
                receipt,
                expected,
                rehearsal,
                status=0,
                phase2=dict(p2, candidate_sha256=expected["candidate_sha256"].upper(), error=None),
            )
            self.assertTrue(out_upper.strip().endswith("phase2=ok"), out_upper)

            # Identity mismatches, lifecycle flags, errors, leftovers, and malformed human_only.
            bad_common = [
                dict(candidate_version="other"),
                dict(candidate_version=""),
                dict(candidate_version=None),
                dict(candidate_sha="0" * 40),
                dict(candidate_sha=expected["candidate_sha"].upper()),
                dict(candidate_sha=expected["candidate_sha"][:10]),
                dict(candidate_sha=None),
                dict(candidate_sha256="0" * 64),
                dict(candidate_sha256="g" * 64),
                dict(candidate_sha256=None),
                dict(candidate_sha256=123),
                dict(api_mode="explicit"),
                dict(api_mode=""),
                dict(api_mode=None),
                dict(api_mode=123),
                dict(window_shown=False),
                dict(window_shown=1),
                dict(window_shown="true"),
                dict(window_shown=None),
                dict(clean_exit=False),
                dict(clean_exit=1),
                dict(clean_exit="true"),
                dict(clean_exit=None),
                dict(error="aborted"),
                dict(error=False),
                dict(error=0),
                dict(leftover_procs=["comma.exe"]),
                dict(leftover_procs=None),
                dict(leftover_procs=""),
                dict(leftover_traces=["firewall"]),
                dict(leftover_traces=None),
                dict(leftover_traces={}),
                dict(human_only=None),
                dict(human_only=[]),
                dict(human_only={}),
                dict(human_only={"chinese_ime": "not_run" if rehearsal else "pass"}),
                dict(human_only={"microphone": "not_run" if rehearsal else "pass"}),
            ]
            for change in bad_common:
                with self.subTest(cloud=rehearsal, change=change):
                    self.check_receipt(receipt, expected, rehearsal, status=1, phase2=dict(p2, **change))

            # Missing api_mode key must be rejected.
            no_api_mode = dict(p2)
            del no_api_mode["api_mode"]
            with self.subTest(cloud=rehearsal, missing_api_mode=True):
                self.check_receipt(receipt, expected, rehearsal, status=1, phase2=no_api_mode)

            # Empty/whitespace --phase2-receipt and duplicate --phase2-receipt must be rejected.
            good_p2 = self.work / f"good-phase2-{int(rehearsal)}.json"
            bad_p2 = self.work / f"bad-phase2-{int(rehearsal)}.json"
            drill.write_json(good_p2, p2)
            drill.write_json(bad_p2, dict(p2, window_shown=False))
            for bad_args in (
                ("",),
                ("   ",),
                (bad_p2, good_p2),
                (good_p2, good_p2),
                ("", good_p2),
            ):
                with self.subTest(cloud=rehearsal, phase2_paths=bad_args):
                    self.check_receipt(receipt, expected, rehearsal, status=1, phase2_paths=bad_args)

            # Malformed JSON, non-object JSON, and missing file.
            for raw in ("{", "[]", "null", "42", '"ok"'):
                with self.subTest(cloud=rehearsal, raw=raw):
                    self.check_receipt(receipt, expected, rehearsal, status=1, phase2=raw)
            with self.subTest(cloud=rehearsal, missing_file=True):
                self.check_receipt(receipt, expected, rehearsal, status=1, phase2_path=self.work / "does-not-exist.json")

        # Cloud rehearsal specific rules (auto_close + human_only='not_run' even if waived passed).
        p2_cloud = self.phase2_receipt(expected, cloud=True)
        for bad_cloud in (
            dict(human_only={"chinese_ime": "pass", "microphone": "not_run"}),
            dict(human_only={"chinese_ime": "not_run", "microphone": "waived_by_peng"}),
            dict(human_only={"chinese_ime": "not_run", "microphone": "fail"}),
            dict(human_only={"chinese_ime": None, "microphone": "not_run"}),
            dict(auto_close_triggered=False),
            dict(auto_close_triggered=None),
            dict(auto_close_triggered=1),
            dict(auto_close_triggered="true"),
            dict(auto_close_seconds=0),
            dict(auto_close_seconds=-5),
            dict(auto_close_seconds=None),
            dict(auto_close_seconds=False),
            dict(auto_close_seconds=True),
            dict(auto_close_seconds=10.0),
            dict(auto_close_seconds="10"),
        ):
            with self.subTest(bad_cloud=bad_cloud):
                self.check_receipt(cloud, expected, cloud=True, status=1, phase2=dict(p2_cloud, **bad_cloud))
        # Waiver flags must be rejected with --cloud-rehearsal even when p2_cloud is otherwise valid not_run.
        for cloud_waived in (("microphone",), ("chinese_ime", "microphone")):
            with self.subTest(cloud_waived_valid_p2=cloud_waived):
                self.check_receipt(
                    cloud,
                    expected,
                    cloud=True,
                    status=1,
                    phase2=p2_cloud,
                    waived=cloud_waived,
                )
        self.check_receipt(
            cloud,
            expected,
            cloud=True,
            status=1,
            phase2=dict(p2_cloud, human_only={"chinese_ime": "not_run", "microphone": "waived_by_peng"}),
            waived=("microphone",),
        )

        # Real Windows specific rules: auto_close_triggered in (False, None), auto_close_seconds in (0, None) non-bool int.
        p2_real = self.phase2_receipt(expected, cloud=False)
        for trig in (False, None):
            for sec in (0, None):
                with self.subTest(real_ok=(trig, sec)):
                    variant = dict(p2_real, auto_close_triggered=trig, auto_close_seconds=sec)
                    out = self.check_receipt(real, expected, cloud=False, status=0, phase2=variant)
                    self.assertTrue(out.strip().endswith("phase2=ok"), out)
        # Omitted auto_close keys on real Windows are also valid.
        omitted = dict(p2_real)
        del omitted["auto_close_triggered"]
        del omitted["auto_close_seconds"]
        self.check_receipt(real, expected, cloud=False, status=0, phase2=omitted)

        for bad_real in (
            dict(auto_close_triggered=True),
            dict(auto_close_triggered=0),
            dict(auto_close_triggered=1),
            dict(auto_close_triggered="false"),
            dict(auto_close_triggered=""),
            dict(auto_close_seconds=False),
            dict(auto_close_seconds=True),
            dict(auto_close_seconds=30),
            dict(auto_close_seconds=1),
            dict(auto_close_seconds=-1),
            dict(auto_close_seconds=0.0),
            dict(auto_close_seconds="0"),
            dict(human_only={"chinese_ime": "not_run", "microphone": "pass"}),
            dict(human_only={"chinese_ime": "pass", "microphone": "not_run"}),
            dict(human_only={"chinese_ime": "pass", "microphone": "waived_by_peng"}),
            dict(human_only={"chinese_ime": "pass", "microphone": "fail"}),
            dict(human_only={"chinese_ime": "fail", "microphone": "pass"}),
            dict(human_only={"chinese_ime": "pass", "microphone": True}),
            dict(human_only={"chinese_ime": "pass", "microphone": None}),
        ):
            with self.subTest(bad_real=bad_real):
                self.check_receipt(real, expected, cloud=False, status=1, phase2=dict(p2_real, **bad_real))

        # --allow-human-waived allows pass / not_run / waived_by_peng ONLY for the waived key, never fail or other values.
        for allowed_val in ("pass", "not_run", "waived_by_peng"):
            with self.subTest(waived_mic=allowed_val):
                out = self.check_receipt(
                    real,
                    expected,
                    cloud=False,
                    status=0,
                    phase2=dict(p2_real, human_only={"chinese_ime": "pass", "microphone": allowed_val}),
                    waived=("microphone",),
                )
                self.assertTrue(out.strip().endswith("phase2=ok"), out)
        for bad_waived_val in ("fail", "", None, "other", True):
            with self.subTest(bad_waived_mic=bad_waived_val):
                self.check_receipt(
                    real,
                    expected,
                    cloud=False,
                    status=1,
                    phase2=dict(p2_real, human_only={"chinese_ime": "pass", "microphone": bad_waived_val}),
                    waived=("microphone",),
                )
        # Waiving microphone does not waive chinese_ime.
        self.check_receipt(
            real,
            expected,
            cloud=False,
            status=1,
            phase2=dict(p2_real, human_only={"chinese_ime": "waived_by_peng", "microphone": "waived_by_peng"}),
            waived=("microphone",),
        )
        # Waiving both keys allows waived_by_peng / not_run on both, still rejects fail.
        self.check_receipt(
            real,
            expected,
            cloud=False,
            status=0,
            phase2=dict(p2_real, human_only={"chinese_ime": "waived_by_peng", "microphone": "not_run"}),
            waived=("chinese_ime", "microphone"),
        )
        self.check_receipt(
            real,
            expected,
            cloud=False,
            status=1,
            phase2=dict(p2_real, human_only={"chinese_ime": "fail", "microphone": "waived_by_peng"}),
            waived=("chinese_ime", "microphone"),
        )
        # Invalid --allow-human-waived choice rejected by argparse (exit 2).
        self.check_receipt(real, expected, cloud=False, status=2, phase2=p2_real, waived=("unknown_check",))

    def test_check_batch_receipt_require_pion_smoke(self):
        cloud = self.cloud_receipt()
        real = dict(cloud, machine="desktop", hand_verify_receipt='REAL_WINDOWS_RECEIPT="passed(restarts=2/2)"')
        del real["env"]
        keys = ("candidate_version", "candidate_sha", "candidate_sha256", "main_sha", "main_zip_sha256")
        expected = {key: cloud[key] for key in keys}

        # Legacy receipt without P1 passes without --require-pion-smoke, fails with it.
        # Dynamic staging_feed WITHOUT P1 MUST fail closed in default --mode full even without --require-pion-smoke!
        self.check_receipt(real, expected, cloud=False, status=0)
        self.check_receipt(real, expected, cloud=False, status=1, require_pion_smoke=True)
        self.check_receipt(dict(real, main_source="staging_feed"), expected, cloud=False, status=1)

        p1_step = {
            "id": "P1",
            "group": "pion_station",
            "status": "pass",
            "auto": [{"check": "strict pure-Pion smoke", "ok": True}],
        }
        pion_proof = {
            "mode": "verify_installed_pion_smoke",
            "engine": "pion",
            "engine_verified": True,
            "strict": True,
            "commit": expected["main_sha"],
            "failed": 0,
            "phase_a_ok": True,
            "same_pion_instance_after_recheck": True,
            "degraded_snapshot_count": 0,
            "circuit_breaker_tripped": False,
            "node_child_count": 0,
            "packaged_node_exec_count": 0,
            "pion_child_count": 1,
            "ok": True,
        }
        good = dict(
            real,
            **{"pass": [*real["pass"], "P1"]},
            steps=[*real["steps"], p1_step],
            pion_station=pion_proof,
        )
        self.check_receipt(good, expected, cloud=False, status=0)
        self.check_receipt(good, expected, cloud=False, status=0, require_pion_smoke=True)

        # Legacy local ZIP with P1 cleanly skipped (legacy_zip_without_pion) passes without --require-pion-smoke,
        # fails with --require-pion-smoke, and fails if main_source == staging_feed or bogus skipped_reason.
        p1_skipped = {
            "id": "P1",
            "group": "pion_station",
            "status": "skipped",
            "skipped_reason": "legacy_zip_without_pion",
            "auto": [],
        }
        legacy_skipped = dict(
            real,
            main_source="local",
            skipped=["P1"],
            steps=[*real["steps"], p1_skipped],
            pion_station=None,
        )
        self.check_receipt(legacy_skipped, expected, cloud=False, status=0)
        self.check_receipt(legacy_skipped, expected, cloud=False, status=1, require_pion_smoke=True)
        self.check_receipt(dict(legacy_skipped, main_source="staging_feed"), expected, cloud=False, status=1)
        self.check_receipt(
            dict(legacy_skipped, steps=[*real["steps"], dict(p1_skipped, skipped_reason="other_reason")]),
            expected,
            cloud=False,
            status=1,
        )

        # Claiming P1 in pass or partial WITHOUT --require-pion-smoke must still validate pion_station proof.
        self.check_receipt(dict(real, **{"pass": [*real["pass"], "P1"]}), expected, cloud=False, status=1)
        self.check_receipt(
            dict(real, **{"pass": [*real["pass"], "P1"]}, steps=[*real["steps"], p1_step], pion_station=None),
            expected,
            cloud=False,
            status=1,
        )

        # Any regression in P1 or pion_station fails closed (both with and without --require-pion-smoke),
        # including bool-as-int traps, failed != 0, circuit_breaker_tripped != False, and commit mismatch.
        bad_proofs = [
            dict(pion_proof, ok=False),
            dict(pion_proof, mode="unknown_mode"),
            dict(pion_proof, mode=""),
            dict(pion_proof, mode=None),
            {k: v for k, v in pion_proof.items() if k != "mode"},
            dict(pion_proof, engine="node"),
            dict(pion_proof, engine_verified=False),
            dict(pion_proof, strict=False),
            dict(pion_proof, node_child_count=1),
            dict(pion_proof, node_child_count=False),
            dict(pion_proof, packaged_node_exec_count=1),
            dict(pion_proof, packaged_node_exec_count=False),
            dict(pion_proof, degraded_snapshot_count=1),
            dict(pion_proof, degraded_snapshot_count=False),
            {k: v for k, v in pion_proof.items() if k != "degraded_snapshot_count"},
            dict(pion_proof, phase_a_ok=False),
            {k: v for k, v in pion_proof.items() if k != "phase_a_ok"},
            dict(pion_proof, same_pion_instance_after_recheck=False),
            {k: v for k, v in pion_proof.items() if k != "same_pion_instance_after_recheck"},
            dict(pion_proof, pion_child_count=0),
            dict(pion_proof, pion_child_count=True),
            dict(pion_proof, failed=1),
            dict(pion_proof, failed=False),
            dict(pion_proof, failed=None),
            dict(pion_proof, circuit_breaker_tripped=True),
            dict(pion_proof, circuit_breaker_tripped=None),
            dict(pion_proof, commit="0" * 40),
            dict(pion_proof, commit=expected["main_sha"][:10]),
            dict(pion_proof, commit=""),
        ]
        for bad_proof in bad_proofs:
            with self.subTest(bad_proof=bad_proof):
                self.check_receipt(dict(good, pion_station=bad_proof), expected, cloud=False, status=1)
                self.check_receipt(dict(good, pion_station=bad_proof), expected, cloud=False, status=1,
                                   require_pion_smoke=True)

        # Standalone mode additionally requires station_json_ready, station_json_pid_match,
        # live_after_recheck, same_pion_instance_after_recheck, and degraded_snapshot_count == 0.
        standalone_ok = dict(
            pion_proof,
            mode="standalone_launcher_strict",
            station_json_ready=True,
            station_json_pid_match=True,
            live_after_recheck=True,
            same_pion_instance_after_recheck=True,
            degraded_snapshot_count=0,
        )
        self.check_receipt(dict(good, pion_station=standalone_ok), expected, cloud=False, status=0,
                           require_pion_smoke=True)
        for bad_standalone in (
            dict(standalone_ok, station_json_ready=False),
            dict(standalone_ok, station_json_pid_match=False),
            dict(standalone_ok, live_after_recheck=False),
            dict(standalone_ok, same_pion_instance_after_recheck=False),
            {k: v for k, v in standalone_ok.items() if k != "same_pion_instance_after_recheck"},
            dict(standalone_ok, degraded_snapshot_count=1),
            dict(standalone_ok, degraded_snapshot_count=False),
            {k: v for k, v in standalone_ok.items() if k != "degraded_snapshot_count"},
        ):
            with self.subTest(bad_standalone=bad_standalone):
                self.check_receipt(dict(good, pion_station=bad_standalone), expected, cloud=False, status=1,
                                   require_pion_smoke=True)

        for bad_step in (
            dict(p1_step, group="main"),
            dict(p1_step, status="partial"),
            dict(p1_step, auto=[]),
            dict(p1_step, auto=[{"check": "node", "ok": False}]),
        ):
            with self.subTest(bad_step=bad_step):
                self.check_receipt(
                    dict(good, steps=[*real["steps"], bad_step]),
                    expected,
                    cloud=False,
                    status=1,
                    require_pion_smoke=True,
                )

    def test_check_batch_receipt_main_only_mode(self):
        cloud = self.cloud_receipt()
        main_expected = {
            "main_sha": cloud["main_sha"],
            "main_zip_sha256": cloud["main_zip_sha256"],
        }
        e1_auto = [
            {"key": "state_diff", "ok": True},
            {"key": "processes", "ok": True},
            {"key": "files_registry", "ok": True},
        ]
        p1_step = {
            "id": "P1",
            "group": "pion_station",
            "status": "pass",
            "auto": [{"check": "strict pure-Pion smoke", "ok": True}],
        }
        pion_proof = {
            "mode": "verify_installed_pion_smoke",
            "engine": "pion",
            "engine_verified": True,
            "strict": True,
            "commit": main_expected["main_sha"],
            "failed": 0,
            "phase_a_ok": True,
            "same_pion_instance_after_recheck": True,
            "degraded_snapshot_count": 0,
            "circuit_breaker_tripped": False,
            "node_child_count": 0,
            "packaged_node_exec_count": 0,
            "pion_child_count": 1,
            "ok": True,
        }
        main_only_receipt = {
            "schema": 1,
            "result": "partial",
            "pass": ["M1", "M4", "P1", "E1"],
            "partial": ["M2", "M3"],
            "fail": [],
            "blocked": [],
            "skipped": [],
            "machine": "rtx5080",
            "candidate_version": "",
            "candidate_sha": "",
            "candidate_sha256": "",
            "main_sha": main_expected["main_sha"],
            "main_zip_sha256": main_expected["main_zip_sha256"],
            "main_source": "staging_feed",
            "hand_verify_receipt": "",
            "leftover_procs": [],
            "leftover_traces": [],
            "ended_by_force": [],
            "pion_station": pion_proof,
            "steps": [
                {"id": "M1", "group": "main", "status": "pass", "auto": [{"ok": True}]},
                {"id": "M2", "group": "main", "status": "partial", "auto": [{"ok": True}]},
                {"id": "M3", "group": "main", "status": "partial", "auto": [{"ok": True}]},
                {"id": "M4", "group": "main", "status": "pass", "auto": [{"ok": True}]},
                p1_step,
                {"id": "E1", "group": "environment", "status": "pass", "auto": e1_auto},
            ],
        }

        out = self.check_receipt(main_only_receipt, main_expected, cloud=False, status=0, mode="main-only")
        self.assertIn("BATCH_RECEIPT_OK: mode=main-only", out)
        out_req = self.check_receipt(
            main_only_receipt, main_expected, cloud=False, status=0, mode="main-only", require_pion_smoke=True
        )
        self.assertIn("BATCH_RECEIPT_OK: mode=main-only", out_req)

        # main-only staging_feed receipt missing P1 / pion_station fails closed even without --require-pion-smoke.
        no_p1 = dict(
            main_only_receipt,
            **{"pass": ["M1", "M4", "E1"]},
            steps=[s for s in main_only_receipt["steps"] if s["id"] != "P1"],
            pion_station=None,
        )
        self.check_receipt(no_p1, main_expected, cloud=False, status=1, mode="main-only")

        # main-only still fails on missing M1, bad main_sha, leftover_procs, or E1 failure.
        self.check_receipt(
            dict(main_only_receipt, main_sha="0" * 40), main_expected, cloud=False, status=1, mode="main-only"
        )
        self.check_receipt(
            dict(main_only_receipt, leftover_procs=["comma.exe"]),
            main_expected,
            cloud=False,
            status=1,
            mode="main-only",
        )
        self.check_receipt(
            dict(main_only_receipt, steps=[s for s in main_only_receipt["steps"] if s["id"] != "M1"]),
            main_expected,
            cloud=False,
            status=1,
            mode="main-only",
        )

        # --phase2-receipt and --allow-human-waived are rejected in --mode main-only (exit 2).
        self.check_receipt(
            main_only_receipt, main_expected, cloud=False, status=2, mode="main-only", waived=("microphone",)
        )
        self.check_receipt(
            main_only_receipt,
            main_expected,
            cloud=False,
            status=2,
            mode="main-only",
            phase2_path=self.work / "phase2.json",
        )


if __name__ == "__main__":
    unittest.main()
