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
            ({"COMMA_API_URL": "https://api.example.com:9443"},
             "https://api.example.com:9443"),
            ({"COMMA_API_URL": "", "COMMA_STATION_ORIGIN": ""},
             "http://localhost:8081"),
            ({"COMMA_API_URL": "https://api.example.com:9443",
              "COMMA_STATION_ORIGIN": ""}, "https://api.example.com:9443"),
            ({"COMMA_API_URL": "https://api.example.com",
              "COMMA_STATION_ORIGIN": "https://stations.example.com:7443"},
             "https://stations.example.com:7443"),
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
