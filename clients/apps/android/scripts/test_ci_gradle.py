from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / 'ci-gradle.sh'
GIB = 1 << 30


def _stub(path: Path, body: str) -> None:
    path.write_text('#!/bin/sh\n' + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class CiGradleTest(unittest.TestCase):
    def run_darwin(self, ncpu: str, memsize: str, workers: str | None = None,
                   daemon: str | None = None) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            _stub(bin_dir / 'uname', 'echo Darwin\n')
            _stub(bin_dir / 'sysctl',
                  f'case "$2" in hw.ncpu) echo {ncpu} ;; hw.memsize) echo {memsize} ;; *) exit 1 ;; esac\n')
            _stub(root / 'gradlew', 'printf "%s\\n" "$@"\n')
            env = {k: v for k, v in os.environ.items()
                   if k not in ('CI_GRADLE_MAX_WORKERS', 'CI_GRADLE_DAEMON')}
            env['PATH'] = f'{bin_dir}{os.pathsep}{env["PATH"]}'
            if daemon is not None:
                env['CI_GRADLE_DAEMON'] = daemon
            if workers is not None:
                env['CI_GRADLE_MAX_WORKERS'] = workers
            out = subprocess.run([str(SCRIPT), ':app:lint'], cwd=root, env=env,
                                 capture_output=True, text=True, check=True).stdout.splitlines()
            self.assertTrue(out[0].startswith('[ci-gradle] darwin:'), out)
            self.assertEqual(out[-1], ':app:lint')
            return out[1:-1]

    def test_daemon_requires_opt_in(self) -> None:
        for value in (None, '0', '1'):
            with self.subTest(value=value):
                args = self.run_darwin('4', str(12 * GIB), daemon=value)
                self.assertEqual([a for a in args if a.endswith('daemon')],
                                 ['--daemon' if value == '1' else '--no-daemon'])

    def test_large_vm_runs_four_workers_in_parallel(self) -> None:
        args = self.run_darwin('8', str(16 * GIB))
        self.assertIn('--max-workers=4', args)
        self.assertIn('--parallel', args)
        self.assertIn('--no-daemon', args)
        self.assertIn('-Pandroid.builder.sdkDownload=false', args)

    def test_small_or_unknown_vm_keeps_two_workers(self) -> None:
        for ncpu, memsize in (('8', str(8 * GIB)), ('2', str(16 * GIB)), ('', 'x'),
                              ('9' * 20, '9' * 20)):
            with self.subTest(ncpu=ncpu, memsize=memsize):
                args = self.run_darwin(ncpu, memsize)
                self.assertIn('--max-workers=2', args)
                self.assertNotIn('--parallel', args)

    def test_override_is_capped_at_core_count_and_invalid_values_are_ignored(self) -> None:
        self.assertIn('--max-workers=6', self.run_darwin('8', str(16 * GIB), '6'))
        self.assertIn('--max-workers=8', self.run_darwin('8', str(16 * GIB), '32'))
        self.assertIn('--max-workers=4', self.run_darwin('8', str(16 * GIB), '0'))
        self.assertIn('--max-workers=4', self.run_darwin('8', str(16 * GIB), '08'))
        for huge in ('9223372036854775808', '18446744073709551617'):
            with self.subTest(workers=huge):
                args = self.run_darwin('8', str(16 * GIB), huge)
                self.assertIn('--max-workers=8', args)
                self.assertIn('--parallel', args)
        args = self.run_darwin('8', str(16 * GIB), '1')
        self.assertIn('--max-workers=1', args)
        self.assertNotIn('--parallel', args)


class VariantsTest(unittest.TestCase):
    def test_failed_packaging_cleans_up_and_preserves_existing_properties(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / 'scripts'
            scripts.mkdir()
            runner = root / 'runner'
            runner.mkdir()
            _stub(scripts / 'keytool', 'while [ "$#" -gt 1 ]; do\n'
                                       '  if [ "$1" = -keystore ]; then exec touch "$2"; fi\n'
                                       '  shift\ndone\nexit 1\n')
            _stub(scripts / 'ci-gradle.sh', """exec python3 - "$@" <<'PYTHON'
import stat
import sys
from pathlib import Path

props = Path('local.properties')
assert stat.S_IMODE(props.stat().st_mode) == 0o600
settings = dict(line.split('=', 1) for line in props.read_text().splitlines())
assert '--no-configuration-cache' in sys.argv
for key in ('COMMA_INTERNAL_STORE_PASSWORD', 'COMMA_INTERNAL_KEY_PASSWORD'):
    assert settings[key] and all(settings[key] not in arg for arg in sys.argv)
sys.exit(7)
PYTHON
""")
            env = dict(os.environ, RUNNER_TEMP=str(runner), PATH=f'{scripts}{os.pathsep}{os.environ["PATH"]}')
            command = [str(SCRIPT.with_name('ci-staging-apk.sh'))]
            props = root / 'local.properties'
            result = subprocess.run(command, cwd=root, env=env, capture_output=True)
            self.assertEqual(result.returncode, 7, result.stderr)
            self.assertFalse(props.exists())
            self.assertEqual(list(runner.iterdir()), [])
            props.write_text('existing=true')
            result = subprocess.run(command, cwd=root, env=env, capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(props.read_text(), 'existing=true')

    def test_both_checks_report_and_isolation_failure_takes_precedence(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / 'scripts'
            scripts.mkdir()
            (scripts / 'verify-release-isolation.py').write_text(
                'import os, sys\nprint("isolation output", file=sys.stderr)\nsys.exit(int(os.environ["ISO"]))\n')
            _stub(scripts / 'ci-gradle.sh', 'echo "compile output"\nexit "$COMPILE"\n')
            for iso, compile_rc, expected in ((0, 0, 0), (0, 4, 4), (3, 0, 3), (3, 4, 3)):
                with self.subTest(iso=iso, compile_rc=compile_rc):
                    env = dict(os.environ, ISO=str(iso), COMPILE=str(compile_rc),
                               ANDROID_HOME=tmp, CC_UNENCRYPTED='-Dtest=true')
                    result = subprocess.run([str(SCRIPT.with_name('ci-variants.sh'))], cwd=root,
                                            env=env, capture_output=True, text=True)
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertIn('isolation output', result.stdout)
                    self.assertIn('compile output', result.stdout)


if __name__ == '__main__':
    unittest.main()
