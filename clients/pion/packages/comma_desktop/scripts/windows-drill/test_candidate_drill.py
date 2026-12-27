"""Local checks for candidate_drill.py. No installed application or live service is used."""
import http.client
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
        self.assertEqual(len(set(drill.ROWS)), 11)
        self.assertIn("9002", drill.ROWS)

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

    def test_window_job_requires_all_eleven_observed_including_9002(self):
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
                self.assertIn(f"{11 - len(outcomes)}/11 rows observed", summary.read_text(encoding="utf-8"))
                row = json.loads((Path(temp) / "candidate-out/row-9002.json").read_text(encoding="utf-8"))
                self.assertEqual(row["outcome"], outcomes.get("9002", "observed"))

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
        self.assertIn("0/11 rows observed", summary.read_text(encoding="utf-8"))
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
            def request(path, token="", payload=None, expected=200):
                conn = http.client.HTTPConnection("127.0.0.1", urlsplit(url).port)
                headers = {"x-comma-session-transport": "bearer"}
                if token:
                    headers["authorization"] = "Bearer " + token
                try:
                    conn.request("POST" if payload is not None else "GET", path, body=payload, headers=headers)
                    reply = conn.getresponse()
                    self.assertEqual(reply.status, expected, path)
                    return reply.read()
                finally:
                    conn.close()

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
                    self.assertEqual(message["content"][0]["file_name"], "report.md")
                    for i, part in enumerate(message["content"]):
                        content = request(base + str(i), token)
                        self.assertEqual(content, fixtures.DOCUMENTS[part["file_name"]])
                        if part["file_name"] == "report.md":
                            self.assertIn(b"$$\nx^2\n$$", content)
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

    def check_receipt(self, receipt, expected, cloud=False, status=1):
        path = self.work / "receipt.json"
        drill.write_json(path, receipt)
        cmd = [sys.executable, drill.HERE / "check-batch-receipt.py", path]
        for key, value in expected.items():
            cmd.extend(["--" + key.replace("_", "-"), value])
        if cloud:
            cmd.append("--cloud-rehearsal")
        output = self.cli(cmd, status)
        if status == 1:
            self.assertIn("BATCH_RECEIPT_BLOCKED", output)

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


if __name__ == "__main__":
    unittest.main()
