import { afterEach, expect, it, vi } from "vitest";
import { runTsgo } from "../tsgo";

const spawn = vi.hoisted(() => vi.fn(() => ({ status: 2 })));
vi.mock("node:child_process", () => ({ spawnSync: spawn }));
vi.mock("@effect/tsgo/lib/getExePath", () => ({ default: () => "tsgo" }));

afterEach(() => {
  spawn.mockClear();
  vi.unstubAllEnvs();
});

it.each([
  [undefined, undefined],
  ["unit-node-linux", "1"],
  ["typecheck-lint-format", undefined],
  ["typecheck-lint-format", "0"],
])("limits typecheck in job %s with opt-in %s", (job, optIn) => {
  vi.stubEnv("GITHUB_JOB", job);
  vi.stubEnv("COMMA_TSGO_PARALLEL", optIn);
  runTsgo(["--typecheck"]);
  expect(spawn).toHaveBeenCalledTimes(1);
  expect(spawn).toHaveBeenCalledWith(
    "tsgo",
    ["-b", "--builders", "1", "--checkers", "1"],
    { stdio: "inherit" }
  );
});

it("lets the static job use compiler defaults and returns its exit code", () => {
  vi.stubEnv("GITHUB_JOB", "typecheck-lint-format");
  vi.stubEnv("COMMA_TSGO_PARALLEL", "1");
  expect(runTsgo(["--typecheck", "--pretty", "false"])).toBe(2);
  expect(spawn).toHaveBeenCalledTimes(1);
  expect(spawn).toHaveBeenCalledWith("tsgo", ["-b", "--pretty", "false"], {
    stdio: "inherit",
  });
});

it("passes direct compiler invocations through unchanged", () => {
  const args = ["-b", "--builders", "2"];
  runTsgo(args);
  expect(spawn).toHaveBeenCalledTimes(1);
  expect(spawn).toHaveBeenCalledWith("tsgo", args, { stdio: "inherit" });
});
