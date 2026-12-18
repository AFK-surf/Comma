"""Runs configure-macos-signing.sh against fake security, xcrun and openssl tools."""

import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

SCRIPT = Path(__file__).resolve().parent / "configure-macos-signing.sh"
FINGERPRINT = "0123456789ABCDEF0123456789ABCDEF01234567"
TEAM = "ABCDE12345"
P12 = b"developer id p12"
P12_PASSWORD = "p12-password-value"
ASC_KEY = b"-----BEGIN PRIVATE KEY-----\nexample\n-----END PRIVATE KEY-----\n"
KEYCHAIN_PASSWORD = "ab" * 32

SECURITY = textwrap.dedent('''\
    #!/usr/bin/env python3
    import json, os, sys
    from pathlib import Path
    mock = Path(os.environ["MOCK_DIR"])
    args = sys.argv[1:]
    with open(mock / "calls.jsonl", "a") as log:
        log.write(json.dumps(["security", *args]) + "\\n")
    search = mock / "search.json"
    command = args[0]
    def option(name):
        return args[args.index(name) + 1]
    if command == "list-keychains":
        if "-s" in args:
            search.write_text(json.dumps(args[args.index("-s") + 1:]))
        else:
            for entry in json.loads(search.read_text()):
                print(f'    "{entry}"')
    elif command == "create-keychain":
        Path(args[-1]).write_text(json.dumps({"password": option("-p"), "identities": False}))
    elif command == "unlock-keychain":
        if json.loads(Path(args[-1]).read_text())["password"] != option("-p"):
            sys.exit("wrong keychain password")
    elif command == "import":
        keychain = Path(option("-k"))
        if Path(args[1]).read_bytes() != os.environ["MOCK_P12"].encode() or option("-P") != os.environ["MOCK_P12_PASSWORD"]:
            print("security: SecKeychainItemImport: MAC verification failed during PKCS12 import (wrong password?)")
            sys.exit(1)
        state = json.loads(keychain.read_text())
        state["identities"] = True
        keychain.write_text(json.dumps(state))
    elif command == "set-key-partition-list":
        if json.loads(Path(args[-1]).read_text())["password"] != option("-k"):
            sys.exit("wrong keychain password")
    elif command == "find-identity":
        if json.loads(Path(args[-1]).read_text())["identities"]:
            print(os.environ["MOCK_IDENTITIES"])
        print("     1 valid identities found")
    elif command == "delete-keychain":
        Path(args[1]).unlink()
    elif command != "set-keychain-settings":
        sys.exit(f"unexpected security command: {command}")
''')

XCRUN = textwrap.dedent('''\
    #!/usr/bin/env python3
    import json, os, sys
    from pathlib import Path
    mock = Path(os.environ["MOCK_DIR"])
    args = sys.argv[1:]
    def option(name):
        return args[args.index(name) + 1]
    record = ["xcrun", *args]
    profiles = mock / "profiles.json"
    found = False
    if args[:2] == ["notarytool", "store-credentials"]:
        key = Path(option("--key"))
        record.append({"key": key.read_bytes().decode(), "mode": oct(key.stat().st_mode & 0o777)})
        (mock / "key-path").write_text(str(key))
        profiles.write_text(json.dumps({args[2]: option("--keychain")}))
    elif args[:2] == ["notarytool", "history"]:
        # Without --keychain, notarytool finds the profile through the user keychain search list.
        keychain = json.loads(profiles.read_text()).get(option("--keychain-profile"))
        found = keychain in json.loads((mock / "search.json").read_text()) and Path(keychain).exists()
        record.append({"key_on_disk": Path((mock / "key-path").read_text()).exists(), "profile_found": found})
    with open(mock / "calls.jsonl", "a") as log:
        log.write(json.dumps(record) + "\\n")
    if os.environ.get("MOCK_NOTARY_FAIL_CMD") == args[1] or (args[1] == "history" and not found):
        print("Error: HTTP status code: 401. Unable to authenticate.", file=sys.stderr)
        sys.exit(1)
''')

OPENSSL = f"#!/bin/sh\necho {KEYCHAIN_PASSWORD}\n"


def b64(data):
    return base64.b64encode(data).decode()


class ConfigureMacosSigningTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name).resolve()
        self.bin = root / "bin"
        self.mock = root / "mock"
        self.runner_temp = root / "runner temp"
        for directory in (self.bin, self.mock, self.runner_temp):
            directory.mkdir()
        for name, body in (("security", SECURITY), ("xcrun", XCRUN), ("openssl", OPENSSL)):
            (self.bin / name).write_text(body)
            (self.bin / name).chmod(0o755)
        self.login_keychain = "/Users/runner/Library/Keychains/login keychain-db"
        (self.mock / "search.json").write_text(json.dumps([self.login_keychain]))
        self.github_env = root / "github_env"
        self.github_env.touch()

    def tearDown(self):
        self.temp.cleanup()

    def env(self, **overrides):
        env = {
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "HOME": os.environ.get("HOME", "/tmp"),
            "MOCK_DIR": str(self.mock),
            "MOCK_P12": P12.decode(),
            "MOCK_P12_PASSWORD": P12_PASSWORD,
            "MOCK_IDENTITIES": f'  1) {FINGERPRINT} "Developer ID Application: Example Corp ({TEAM})"',
            "RUNNER_TEMP": str(self.runner_temp),
            "GITHUB_ENV": str(self.github_env),
            "GITHUB_RUN_ID": "42",
            "GITHUB_RUN_ATTEMPT": "2",
            "MAC_DEVELOPER_P12_B64": b64(P12),
            "MAC_DEVELOPER_P12_PASSWORD": P12_PASSWORD,
            "MAC_SIGNING_SHA1": FINGERPRINT.lower(),
            "ASC_KEY_ID": "KEY123",
            "ASC_ISSUER_ID": "issuer-uuid",
            "ASC_PRIVATE_KEY_B64": b64(ASC_KEY),
        }
        env.update(overrides)
        return {key: value for key, value in env.items() if value is not None}

    def run_script(self, env, *args):
        result = subprocess.run(["bash", str(SCRIPT), *args], env=env, capture_output=True, text=True)
        for secret in (P12_PASSWORD, KEYCHAIN_PASSWORD, b64(P12), b64(ASC_KEY)):
            self.assertNotIn(secret, result.stdout + result.stderr)
        return result

    def exported(self):
        return dict(line.split("=", 1) for line in self.github_env.read_text().splitlines())

    def calls(self, *prefix):
        path = self.mock / "calls.jsonl"
        lines = path.read_text().splitlines() if path.exists() else []
        calls = [json.loads(line) for line in lines]
        return [call for call in calls if call[:len(prefix)] == list(prefix)]

    def search_list(self):
        return json.loads((self.mock / "search.json").read_text())

    def assert_no_signing_material(self):
        self.assertEqual(list(self.runner_temp.iterdir()), [])
        self.assertEqual(self.search_list(), [self.login_keychain])

    def cleanup(self, state):
        return self.run_script(self.env(COMMA_MACOS_SIGNING_STATE=state), "--cleanup")

    def test_sign_only_configures_and_cleans_temporary_keychain(self):
        result = self.run_script(self.env(COMMA_MACOS_SIGN_ONLY="1", ASC_KEY_ID=None, ASC_ISSUER_ID=None,
                                          ASC_PRIVATE_KEY_B64=None))
        self.assertEqual(result.returncode, 0, result.stderr)

        exported = self.exported()
        keychain = Path(exported["COMMA_MACOS_KEYCHAIN"])
        self.assertEqual(set(exported), {"COMMA_MACOS_SIGN", "COMMA_MACOS_KEYCHAIN", "COMMA_MACOS_SIGN_IDENTITY",
                                         "COMMA_MACOS_TEAM_ID", "COMMA_MACOS_SIGNING_STATE"})
        self.assertEqual(exported["COMMA_MACOS_SIGN"], "1")
        self.assertEqual(exported["COMMA_MACOS_SIGN_IDENTITY"], FINGERPRINT)
        self.assertEqual(exported["COMMA_MACOS_TEAM_ID"], TEAM)
        self.assertTrue(keychain.is_file())
        self.assertEqual(keychain.parent.parent, self.runner_temp)
        self.assertEqual(self.search_list(), [str(keychain), self.login_keychain])
        self.assertEqual([path.name for path in keychain.parent.iterdir() if path.suffix in (".p12", ".p8")], [])
        self.assertEqual(self.calls("xcrun"), [])

        self.assertEqual(self.cleanup(exported["COMMA_MACOS_SIGNING_STATE"]).returncode, 0)
        self.assert_no_signing_material()
        self.assertEqual(self.calls("security", "delete-keychain"), [["security", "delete-keychain", str(keychain)]])
        repeated = self.cleanup(exported["COMMA_MACOS_SIGNING_STATE"])
        self.assertEqual(repeated.returncode, 0, repeated.stderr)
        self.assertEqual(self.cleanup(None).returncode, 0)

    def test_notarization_stores_profile_without_key_file(self):
        result = self.run_script(self.env())
        self.assertEqual(result.returncode, 0, result.stderr)

        exported = self.exported()
        keychain = exported["COMMA_MACOS_KEYCHAIN"]
        self.assertEqual(exported["COMMA_MACOS_NOTARIZE"], "1")
        self.assertEqual(exported["COMMA_MACOS_NOTARY_PROFILE"], "comma-notary-42-2")
        self.assertEqual(exported["COMMA_MACOS_SIGN_IDENTITY"], FINGERPRINT)
        [store] = self.calls("xcrun", "notarytool", "store-credentials")
        *store_args, key = store[1:]
        key_path = store_args[store_args.index("--key") + 1]
        self.assertEqual(store_args, [
            "notarytool", "store-credentials", "comma-notary-42-2", "--key", key_path, "--key-id", "KEY123",
            "--issuer", "issuer-uuid", "--keychain", keychain, "--validate"])
        self.assertEqual(key, {"key": ASC_KEY.decode(), "mode": "0o600"})
        [history] = self.calls("xcrun", "notarytool", "history")
        self.assertEqual(history[1:], [
            "notarytool", "history", "--keychain-profile", "comma-notary-42-2",
            "--output-format", "json", {"key_on_disk": False, "profile_found": True}])

        self.assertEqual(self.cleanup(exported["COMMA_MACOS_SIGNING_STATE"]).returncode, 0)
        self.assert_no_signing_material()

    def test_failures_remove_temporary_material(self):
        cases = {
            "missing P12": {"MAC_DEVELOPER_P12_B64": None},
            "missing P12 password": {"MAC_DEVELOPER_P12_PASSWORD": None},
            "missing ASC key": {"ASC_PRIVATE_KEY_B64": None},
            "invalid P12 base64": {"MAC_DEVELOPER_P12_B64": "not base64!"},
            "invalid ASC key base64": {"ASC_PRIVATE_KEY_B64": "not base64!"},
            "invalid SHA-1": {"MAC_SIGNING_SHA1": "1234"},
            "wrong P12 password": {"MOCK_P12_PASSWORD": "another-password"},
            "SHA-1 mismatch": {"MAC_SIGNING_SHA1": "F" * 40},
            "two identities without SHA-1": {
                "MAC_SIGNING_SHA1": "",
                "MOCK_IDENTITIES": "\n".join([
                    f'  1) {FINGERPRINT} "Developer ID Application: Example Corp ({TEAM})"',
                    f'  2) {"E" * 40} "Developer ID Application: Example Corp ({TEAM})"'])},
            "notarytool store-credentials failure": {"MOCK_NOTARY_FAIL_CMD": "store-credentials"},
            "notarytool history failure": {"MOCK_NOTARY_FAIL_CMD": "history"},
        }
        messages = {
            "missing P12": "MAC_DEVELOPER_P12_B64",
            "missing P12 password": "MAC_DEVELOPER_P12_PASSWORD",
            "missing ASC key": "ASC_PRIVATE_KEY_B64",
            "invalid P12 base64": "MAC_DEVELOPER_P12_B64 is not valid base64",
            "invalid ASC key base64": "ASC_PRIVATE_KEY_B64 is not valid base64",
            "invalid SHA-1": "MAC_SIGNING_SHA1 must be",
            "wrong P12 password": "security import exited 1",
            "SHA-1 mismatch": "MAC_SIGNING_SHA1 does not match",
            "two identities without SHA-1": "one valid Developer ID Application identity",
            "notarytool store-credentials failure": "notarytool cannot validate",
            "notarytool history failure": "cannot use the stored keychain profile",
        }
        for name, overrides in cases.items():
            with self.subTest(name):
                (self.mock / "calls.jsonl").unlink(missing_ok=True)
                result = self.run_script(self.env(**overrides))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(messages[name], result.stderr)
                # Only the script's own diagnostics: raw tool output may describe key material.
                self.assertNotIn("MAC verification failed", result.stderr)
                self.assertEqual(self.github_env.read_text(), "")
                self.assert_no_signing_material()
                for created in self.calls("security", "create-keychain"):
                    self.assertFalse(Path(created[-1]).exists())

    def test_rejects_unknown_arguments(self):
        result = self.run_script(self.env(), "--configure")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Usage:", result.stderr)
        self.assertEqual(list(self.runner_temp.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
