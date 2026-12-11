import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class ModelLocationTest(unittest.TestCase):
    def test_model_belongs_under_tla(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            model_dir = root / "tla"
            model_dir.mkdir()
            checker = model_dir / "check-budget.py"
            shutil.copyfile(Path(__file__).with_name(checker.name), checker)
            model = root / "Location.tla"
            model.write_text("---- MODULE Location ----\n====\n", encoding="utf8")

            result = subprocess.run(
                [sys.executable, str(checker)], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn("Location.tla: TLA+ models must live under tla/", result.stderr)

            model.rename(model_dir / model.name)
            subprocess.run(
                [sys.executable, str(checker)],
                check=True,
                capture_output=True,
                text=True,
            )


if __name__ == "__main__":
    unittest.main()
