"""Exercise CI file ownership and empty-shard handling through the planner CLI."""

import atexit
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

PLANNER = Path(__file__).with_name("beam_test_shard.exs").resolve()
ENV = os.environ | {"ELIXIR_ERL_OPTIONS": "+S 1:1"}
ENV.pop("BEAM_TEST_SHARD_SYSTEMS_DIR", None)
ENV.pop("BEAM_TEST_SHARD_NO_MAIN", None)

# Compile once. Requests are serial because cwd and stderr are VM-wide.
WORKER = """
ExUnit.start(autorun: false)
for line <- IO.stream(:stdio, :line) do
  %{"cwd" => cwd, "args" => args} = JSON.decode!(line)
  System.put_env("BEAM_TEST_SHARD_SYSTEMS_DIR", cwd)
  {{status, stdout}, stderr} =
    ExUnit.CaptureIO.with_io(:stderr, fn ->
      ExUnit.CaptureIO.with_io(fn ->
        try do
          File.cd!(cwd, fn -> BeamTestShard.main(args) end)
          0
        catch
          kind, reason ->
            IO.puts(:stderr, Exception.format(kind, reason, __STACKTRACE__))
            1
        end
      end)
    end)
  IO.puts(JSON.encode!([status, stdout, stderr]))
end
"""


class BeamTestShardTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = subprocess.Popen(
            ["elixir", "-r", str(PLANNER), "-e", WORKER],
            env=ENV | {"BEAM_TEST_SHARD_NO_MAIN": "1"},
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        )
        atexit.register(cls.close_worker)
        cls.addClassCleanup(cls.close_worker)

    @classmethod
    def close_worker(cls):
        atexit.unregister(cls.close_worker)
        try:
            cls.worker.stdin.close()
        finally:
            cls.worker.stdout.close()
            status = cls.worker.wait()
        if status:
            raise RuntimeError(f"planner worker exited with status {status}")

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name).resolve()
        self.systems = self.root / "systems"
        scripts = self.systems / "scripts/ci"
        scripts.mkdir(parents=True)
        shutil.copyfile(PLANNER, scripts / "beam_test_shard.exs")
        (scripts / "beam_test_timings.json").write_text("{}")
        self.tests = self.systems / "apps/billing_core/test"
        self.tests.mkdir(parents=True)

    def run_planner(self, *args):
        request = {"cwd": str(self.systems), "args": args}
        print(json.dumps(request), file=self.worker.stdin, flush=True)
        status, stdout, stderr = json.loads(self.worker.stdout.readline())
        return subprocess.CompletedProcess(args, status, stdout, stderr)

    def run_cli(self, *args):
        return subprocess.run(
            ["elixir", "scripts/ci/beam_test_shard.exs", *args],
            cwd=self.systems, env=ENV,
            capture_output=True, text=True,
        )

    def write_test(self, name, body):
        path = self.tests / f"{name}_test.exs"
        path.write_text(body)
        return path.relative_to(self.systems).as_posix()

    def test_every_test_file_belongs_to_a_shard(self):
        clock = self.write_test("clock", "defmodule ClockTest do\n use SystemsClock.Case\nend")
        native = self.write_test("native", "defmodule NativeTest do\n use ExUnit.Case\nend")
        custom = self.write_test("custom", "defmodule CustomTest do\n use MyTestSupport\nend")
        result = self.run_planner("1", "1", "apps/billing_core/test")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(set(result.stdout.splitlines()), {clock, native, custom})
        absolute = self.run_planner("1", "1", str(self.tests))
        self.assertEqual(absolute.returncode, 0, absolute.stderr)
        self.assertEqual(
            {Path(p).relative_to(self.systems).as_posix() for p in absolute.stdout.splitlines()},
            set(result.stdout.splitlines()),
        )

    def test_empty_directory_has_no_shard(self):
        result = self.run_planner("--plan", "--full")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"include": []})
        empty = self.run_planner("1", "1", "apps/billing_core/test")
        self.assertNotEqual(empty.returncode, 0)
        self.assertEqual(empty.stdout, "")

    def batch_files(self, shards, *, cold=False):
        with tempfile.TemporaryDirectory() as temp:
            run = self.run_cli if cold else self.run_planner
            batch = run("--batch", temp, shards)
            self.assertEqual(batch.returncode, 0, batch.stderr)
            lists = []
            for p, shard in enumerate(shards.split(";"), 1):
                self.assertEqual(Path(temp, f"shard-{p}").read_bytes(), (shard + "\n").encode())
                lists.append(Path(temp, f"files-{p}").read_bytes())
            return lists

    def check_batch(self, shards):
        shards = shards.split(";")
        singles = [self.run_planner(*shard.split()) for shard in shards]
        for files, single in zip(self.batch_files(";".join(shards)), singles, strict=True):
            self.assertEqual(single.returncode, 0, single.stderr)
            self.assertEqual(files, single.stdout.encode())

    def test_batch_with_missing_weights_and_dependents(self):
        self.write_test("a", "")
        self.write_test("b", "")
        web = self.systems / "apps/comma_web"
        (web / "test").mkdir(parents=True)
        (web / "test/auth_abuse_client_chain_test.exs").touch()
        (web / "mix.exs").write_text("[{:billing_core, in_umbrella: true}]")
        changed = self.root / "changed"
        for path in ["systems/apps/billing_core/test/a_test.exs", "systems/apps/billing_core/lib/a.ex"]:
            changed.write_text(path)
            plan = self.run_planner("--plan", str(changed))
            self.assertEqual(plan.returncode, 0, plan.stderr)
            [job] = json.loads(plan.stdout)["include"]
            self.assertEqual("apps/comma_web/test" in job["shards"], "/lib/" in path)
            self.check_batch(job["shards"])

    def test_bad_batch_publishes_no_lists(self):
        self.write_test("one", "")
        invalid = self.run_cli("--bad")
        self.assertEqual(invalid.returncode, 2)
        self.assertIn("usage:", invalid.stderr)
        first = "1 1 apps/billing_core/test"
        for shards in ["", first + ";2 2 apps/billing_core/test", first + ";bad"]:
            with tempfile.TemporaryDirectory() as temp:
                result = self.run_planner("--batch", temp, shards)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(list(Path(temp).iterdir()), [])

    def test_shards_fill_whole_jobs(self):
        other = self.systems / "apps/bridge_for_teams_core/test"
        other.mkdir(parents=True)
        timings = {}
        for index in range(9):
            name = self.write_test(f"slow{index}", "defmodule SlowTest do\n use ExUnit.Case\nend")
            timings[name] = 50.0
        for index in range(5):
            (other / f"slow{index}_test.exs").write_text("defmodule OtherTest do\n use ExUnit.Case\nend")
            timings[f"apps/bridge_for_teams_core/test/slow{index}_test.exs"] = 50.0
        (self.systems / "scripts/ci/beam_test_timings.json").write_text(json.dumps(timings))
        result = self.run_planner("--plan", "--full")
        self.assertEqual(result.returncode, 0, result.stderr)
        # 700 recorded seconds fit one job: each group gets a shard per 95
        # seconds, five for the longer group and three for the other, on the
        # 8-CPU runner.
        [job] = json.loads(result.stdout)["include"]
        self.assertEqual(job["partitions"], 8)
        self.check_batch(job["shards"])
        self.assertEqual(job["runner"], "blacksmith-8vcpu-ubuntu-2404")
        self.assertEqual(
            [shard.split(" ")[:2] for shard in job["shards"].split(";")],
            [["1", "5"], ["2", "5"], ["3", "5"], ["4", "5"], ["5", "5"], ["1", "3"], ["2", "3"], ["3", "3"]],
        )
        self.assertIn("apps/billing_core/test", job["shards"].split(";")[0])

    def write_app_tests(self, app, prefix, count, seconds, timings):
        tests = self.systems / f"apps/{app}/test"
        tests.mkdir(parents=True, exist_ok=True)
        for index in range(count):
            (tests / f"{prefix}{index}_test.exs").write_text("defmodule SomeTest do\n use ExUnit.Case\nend")
            timings[f"apps/{app}/test/{prefix}{index}_test.exs"] = seconds

    def planned_jobs(self, timings):
        """Plans every app and returns each job's load and shards per group."""
        (self.systems / "scripts/ci/beam_test_timings.json").write_text(json.dumps(timings))
        result = self.run_planner("--plan", "--full")
        self.assertEqual(result.returncode, 0, result.stderr)
        jobs = json.loads(result.stdout)["include"]
        self.assertEqual([job["index"] for job in jobs], list(range(1, len(jobs) + 1)))
        planned = []
        owners = []
        for job in jobs:
            self.assertEqual(job["count"], len(jobs))
            shards = job["shards"].split(";")
            self.assertEqual(job["partitions"], len(shards))
            self.assertLessEqual(len(shards), 10)
            load = 0.0
            groups = {}
            firsts = 0
            for shard, data in zip(shards, self.batch_files(job["shards"]), strict=True):
                args = shard.split(" ")
                groups[" ".join(args[2:])] = groups.get(" ".join(args[2:]), 0) + 1
                firsts += args[0] == "1"
                files = data.decode().splitlines()
                self.assertTrue(files)
                owners.extend(files)
                load += sum(timings[file] for file in files)
            planned.append((load, groups, firsts))
        # Every test file runs exactly once.
        self.assertEqual(sorted(owners), sorted(timings))
        return planned

    def assert_groups_spread(self, planned):
        for group in {group for _, groups, _ in planned for group in groups}:
            counts = [groups.get(group, 0) for _, groups, _ in planned]
            self.assertLessEqual(max(counts) - min(counts), 1, (group, counts))

    def test_zero_duration_files_share_the_load(self):
        timings = {self.write_test("slow", ""): 3.0}
        self.write_app_tests("billing_core", "fast", 110, 0.0, timings)
        (self.systems / "scripts/ci/beam_test_timings.json").write_text(json.dumps(timings))
        shards = ";".join(f"{i} 4 apps/billing_core/test" for i in range(1, 5))
        files = [data.decode().splitlines() for data in self.batch_files(shards)]
        self.assertCountEqual([file for shard in files for file in shard], timings.keys())
        counts = [len(shard) for shard in files]
        self.assertGreater(min(counts), 0)
        self.assertLessEqual(max(counts) - min(counts), 11, counts)

    def test_file_overhead_preserves_shard_counts_and_balances_jobs(self):
        timings = {}
        self.write_app_tests("billing_core", "fast", 400, 0.0, timings)
        changed = self.root / "changed"
        changed.write_text("systems/apps/billing_core/test/fast0_test.exs")
        for count, cpus in [(2, 2), (3, 4)]:
            self.write_app_tests("billing_core", "slow", count, 80.0, timings)
            (self.systems / "scripts/ci/beam_test_timings.json").write_text(json.dumps(timings))
            result = self.run_planner("--plan", str(changed))
            self.assertEqual(result.returncode, 0, result.stderr)
            [job] = json.loads(result.stdout)["include"]
            self.assertEqual(job["partitions"], count)
            self.assertEqual(job["runner"], f"blacksmith-{cpus}vcpu-ubuntu-2404")

        # With file overhead, the 80s shards weigh about 120s each.
        # Pair their extra shard with the 100s shard on the same runner.
        self.write_app_tests("salix_web", "a", 3, 114.0, timings)
        self.write_app_tests("salix_store", "b", 3, 108.0, timings)
        self.write_app_tests("salix_calendar", "c", 3, 100.0, timings)
        planned = self.planned_jobs(timings)
        self.assertEqual([sum(groups.values()) for _, groups, _ in planned], [6, 6])
        self.assert_groups_spread(planned)
        for _, groups, _ in planned:
            self.assertEqual(groups["apps/billing_core/test"], groups["apps/salix_calendar/test"])

    def test_jobs_share_long_and_short_shards(self):
        # Four 200-second files give four 200-second shards; ninety 10-second
        # files give ten 90-second shards. Consecutive chunks of seven
        # would give the first job 1070 seconds and the second 630.
        timings = {}
        self.write_app_tests("billing_core", "long", 4, 200.0, timings)
        self.write_app_tests("bridge_for_teams_core", "short", 90, 10.0, timings)
        planned = self.planned_jobs(timings)
        self.assertEqual(len(planned), 2)
        self.assertLessEqual(abs(planned[0][0] - planned[1][0]), 100, planned)
        self.assert_groups_spread(planned)

    def test_jobs_share_each_groups_shards(self):
        # One 500-second shard, nine 100-second shards and four 100-second
        # shards. Placing by recorded time alone would give the second job most
        # of the nine middle shards to match the first job's long one.
        timings = {}
        self.write_app_tests("billing_core", "long", 1, 500.0, timings)
        self.write_app_tests("bridge_for_teams_core", "middle", 9, 100.0, timings)
        self.write_app_tests("salix_web", "short", 4, 100.0, timings)
        planned = self.planned_jobs(timings)
        self.assertEqual(len(planned), 2)
        self.assert_groups_spread(planned)

    def test_full_jobs_share_each_groups_shards(self):
        # Twenty shards fill two jobs. Placing each shard by its group's
        # count, then recorded time, leaves the 104-second group six to four.
        timings = {}
        self.write_app_tests("billing_core", "long", 1, 500.0, timings)
        self.write_app_tests("bridge_for_teams_core", "a", 3, 110.0, timings)
        self.write_app_tests("salix_web", "b", 3, 109.0, timings)
        self.write_app_tests("salix_store", "c", 3, 108.0, timings)
        self.write_app_tests("salix_calendar", "d", 10, 104.0, timings)
        planned = self.planned_jobs(timings)
        self.assertEqual([sum(groups.values()) for _, groups, _ in planned], [10, 10])
        self.assert_groups_spread(planned)

    def test_groups_first_shards_spread_across_jobs(self):
        # Three groups of four equal shards: a group's first shard holds its
        # longest file, and one job must not run all three.
        timings = {}
        self.write_app_tests("bridge_for_teams_core", "a", 4, 100.0, timings)
        self.write_app_tests("salix_web", "b", 4, 100.0, timings)
        self.write_app_tests("salix_store", "c", 4, 100.0, timings)
        planned = self.planned_jobs(timings)
        self.assertEqual(len(planned), 2)
        self.assert_groups_spread(planned)
        firsts = [firsts for _, _, firsts in planned]
        self.assertEqual(sum(firsts), 3)
        self.assertLessEqual(max(firsts) - min(firsts), 1, firsts)

    def test_suite_sized_load_fills_two_8_cpu_jobs(self):
        # About 1345 recorded seconds in five groups, like the whole suite,
        # fill two 8-CPU runners with eight processes each: not seven each,
        # and not a third job.
        timings = {}
        self.write_app_tests("salix_store", "a", 47, 6.0, timings)
        self.write_app_tests("salix_im", "b", 52, 6.0, timings)
        self.write_app_tests("salix_web", "c", 28, 6.0, timings)
        self.write_app_tests("comma_web", "d", 75, 6.0, timings)
        self.write_app_tests("bridge_for_teams_core", "e", 22, 6.0, timings)
        planned = self.planned_jobs(timings)
        self.assertEqual([sum(groups.values()) for _, groups, _ in planned], [8, 8])
        self.assert_groups_spread(planned)
        result = self.run_planner("--plan", "--full")
        self.assertEqual(result.returncode, 0, result.stderr)
        jobs = json.loads(result.stdout)["include"]
        self.assertEqual([job["runner"] for job in jobs], ["blacksmith-8vcpu-ubuntu-2404"] * 2)

    def test_seventeen_possible_shards_fit_sixteen_cpus(self):
        # 1380 seconds across five groups permit 4 + 4 + 2 + 5 + 2 shards.
        timings = {}
        for app, count in [("salix_store", 49), ("salix_im", 52), ("salix_web", 28),
                           ("comma_web", 75), ("bridge_for_teams_core", 26)]:
            self.write_app_tests(app, "case", count, 6.0, timings)
        self.planned_jobs(timings)  # Checks exact file ownership through --batch.
        result = self.run_cli("--plan", "--full")
        self.assertEqual(result.returncode, 0, result.stderr)
        jobs = json.loads(result.stdout)["include"]
        self.assertEqual([job["runner"] for job in jobs], ["blacksmith-8vcpu-ubuntu-2404"] * 2)
        self.assertEqual([job["partitions"] for job in jobs], [8, 8])

    def test_app_startup_cost_breaks_a_close_tie_for_the_last_shard(self):
        # At four and three shards, files cost 100.375s and 100.8s per shard.
        # Starting two apps makes the first group slower than the second.
        timings = {}
        self.write_app_tests("billing_core", "a", 3, 80.0, timings)
        self.write_app_tests("comma_web", "b", 2, 80.0, timings)
        self.write_app_tests("salix_web", "c", 4, 75.3, timings)
        [(_, groups, _)] = self.planned_jobs(timings)
        self.assertEqual(groups["apps/billing_core/test apps/comma_web/test"], 5)
        self.assertEqual(groups["apps/salix_web/test"], 3)

    def test_consecutive_shards_alternate_between_jobs(self):
        timings = {}
        self.write_app_tests("billing_core", "heavy", 5, 110.0, timings)
        self.write_app_tests("salix_web", "light", 6, 80.0, timings)
        (self.systems / "scripts/ci/beam_test_timings.json").write_text(json.dumps(timings))
        result = self.run_planner("--plan", "--full")
        self.assertEqual(result.returncode, 0, result.stderr)
        first, second = json.loads(result.stdout)["include"]
        for job, indices in [(first, [1, 3, 5]), (second, [2, 4])]:
            self.assertEqual(
                [s for s in job["shards"].split(";") if "apps/billing_core/test" in s],
                [f"{i} 5 apps/billing_core/test" for i in indices],
            )
        self.assertEqual(self.batch_files(first["shards"], cold=True), self.batch_files(first["shards"]))

    def test_auth_chain_client_inputs_select_only_the_existing_web_owner(self):
        web = self.systems / "apps/comma_web/test"
        web.mkdir(parents=True)
        (web / "auth_abuse_client_chain_test.exs").write_text("defmodule AuthChainTest do\n use ExUnit.Case\nend")
        self.write_test("other", "defmodule OtherTest do\n use ExUnit.Case\nend")
        changed = self.root / "changed-files"
        for path in ["clients/packages/core/src/session/lifecycle.ts", "clients/packages/core/src/index.ts",
                     "clients/packages/core-kernel/src/protocol.ts", "scripts/test-network-guard.mjs", "pnpm-lock.yaml"]:
            with self.subTest(path=path):
                changed.write_text(path + "\n")
                result = self.run_planner("--plan", str(changed))
                self.assertEqual(result.returncode, 0, result.stderr)
                [job] = json.loads(result.stdout)["include"]
                self.assertEqual(job["shards"], "1 1 apps/comma_web/test")

    def test_unrelated_change_runs_no_job(self):
        self.write_test("native", "defmodule NativeTest do\n use ExUnit.Case\nend")
        changed = self.root / "changed-files"
        changed.write_text("clients/apps/web/src/main.ts\n")
        result = self.run_planner("--plan", str(changed))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"include": []})


if __name__ == "__main__":
    unittest.main()
