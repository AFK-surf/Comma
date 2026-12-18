from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent / 'verify-scroll-usage.py'
_spec = importlib.util.spec_from_file_location('verify_scroll_usage', SCRIPT)
verify = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(verify)

# Stand-in for Gradle: records each call; lint reports every probe file on
# lines 1-3 unless STUB_MODE makes it miss one or pass.
STUB_GRADLEW = f'''#!{sys.executable}
import json, os, sys
from pathlib import Path
root = Path(__file__).resolve().parent
with open(root / 'calls.jsonl', 'a') as log:
    log.write(json.dumps(sys.argv[1:]) + '\\n')
if ':app:lintDevDebug' not in sys.argv:
    sys.exit(0)
mode = os.environ.get('STUB_MODE', '')
if mode == 'pass':
    sys.exit(0)
files = sorted(p for d in (root / 'app/src').glob('scroll_usage_probe_*') for p in d.rglob('*') if p.is_file())
if mode == 'miss':
    files = files[1:]
print('> Task :app:checkScrollUsage FAILED')
for path in files:
    for line in (1, 2, 3):
        print(f"{{path.relative_to(root / 'app').as_posix()}}:{{line}}: use :scroll")
sys.exit(1)
'''


class VerifyScrollUsageTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / 'app/src').mkdir(parents=True)
        gradlew = self.root / 'gradlew'
        gradlew.write_text(STUB_GRADLEW)
        gradlew.chmod(gradlew.stat().st_mode | stat.S_IXUSR)

    def run_main(self, daemon=None, mode=''):
        env = {k: v for k, v in os.environ.items() if k not in ('CI_GRADLE_DAEMON', 'STUB_MODE')}
        if daemon is not None:
            env['CI_GRADLE_DAEMON'] = daemon
        env['STUB_MODE'] = mode
        out = io.StringIO()
        with mock.patch.dict(os.environ, env, clear=True), contextlib.redirect_stdout(out):
            verify.main(['-Dorg.gradle.internal.configuration-cache.encryption=false',
                         '-Pandroid.builder.sdkDownload=false'], root=self.root)
        return out.getvalue()

    def calls(self):
        return [json.loads(line) for line in (self.root / 'calls.jsonl').read_text().splitlines()]

    def assert_no_probes(self):
        self.assertEqual(list((self.root / 'app/src').iterdir()), [])

    def test_passes_all_fixtures_and_forwards_ci_arguments(self):
        out = self.run_main(daemon='1')
        self.assertIn('lint rejected all 49 forbidden fixtures', out)
        self.assertIn('clean source tree', out)
        calls = self.calls()
        self.assertEqual([c[0] for c in calls], [':app:lintDevDebug', ':app:checkScrollUsage', ':app:checkScrollUsage'])
        for call in calls:
            self.assertIn('-Pcomma.clientCore=false', call)
            self.assertIn('-Dorg.gradle.internal.configuration-cache.encryption=false', call)
            self.assertIn('-Pandroid.builder.sdkDownload=false', call)
            self.assertIn('--daemon', call)
            self.assertNotIn('--no-daemon', call)
        self.assert_no_probes()

    def test_daemon_follows_ci_gradle_daemon(self):
        for value, present, absent in (('1', {'--daemon'}, {'--no-daemon'}),
                                       ('0', {'--no-daemon'}, {'--daemon'}),
                                       (None, set(), {'--daemon', '--no-daemon'}),
                                       ('yes', set(), {'--daemon', '--no-daemon'})):
            with self.subTest(CI_GRADLE_DAEMON=value):
                command = set(verify.gradle_command(self.root, [':app:checkScrollUsage'], daemon=value))
                self.assertLessEqual(present, command)
                self.assertFalse(absent & command)

    def test_fails_and_cleans_up_when_lint_misses_or_passes(self):
        for mode in ('miss', 'pass'):
            with self.subTest(mode=mode):
                with self.assertRaises(AssertionError):
                    self.run_main(daemon='0', mode=mode)
                self.assert_no_probes()


if __name__ == '__main__':
    unittest.main()
