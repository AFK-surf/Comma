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
    def run_darwin(self, ncpu: str, memsize: str, workers: str | None = None) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            _stub(bin_dir / 'uname', 'echo Darwin\n')
            _stub(bin_dir / 'sysctl',
                  f'case "$2" in hw.ncpu) echo {ncpu} ;; hw.memsize) echo {memsize} ;; *) exit 1 ;; esac\n')
            _stub(root / 'gradlew', 'printf "%s\\n" "$@"\n')
            env = {k: v for k, v in os.environ.items() if k != 'CI_GRADLE_MAX_WORKERS'}
            env['PATH'] = f'{bin_dir}{os.pathsep}{env["PATH"]}'
            if workers is not None:
                env['CI_GRADLE_MAX_WORKERS'] = workers
            out = subprocess.run([str(SCRIPT), ':app:lint'], cwd=root, env=env,
                                 capture_output=True, text=True, check=True).stdout.splitlines()
            self.assertTrue(out[0].startswith('[ci-gradle] darwin:'), out)
            self.assertEqual(out[-1], ':app:lint')
            return out[1:-1]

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


if __name__ == '__main__':
    unittest.main()
