"""Self-host deployment configuration; uses Compose without starting services."""
import json
import os
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parent.parent


class ComposeTest(unittest.TestCase):
    def test_station_origin_reaches_the_public_api(self):
        cases = [
            ({}, "http://localhost:8081"),
            ({"COMMA_API_URL": "https://api.example.com"}, "https://api.example.com"),
            ({"COMMA_API_URL": "https://api.example.com",
              "COMMA_STATION_ORIGIN": "https://stations.example.com"},
             "https://stations.example.com"),
        ]
        for settings, expected in cases:
            with self.subTest(settings=settings):
                result = subprocess.run(
                    ["docker", "compose", "--env-file", os.devnull,
                     "-f", str(ROOT / "compose.yaml"), "config", "--format", "json"],
                    cwd=ROOT,
                    env={"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], **settings},
                    check=True, capture_output=True, text=True, timeout=30,
                )
                services = json.loads(result.stdout)["services"]
                for service in ["comma", "migrate"]:
                    self.assertEqual(
                        services[service]["environment"].get("COMMA_STATION_ORIGIN"), expected
                    )
