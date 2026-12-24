import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";
import { openWaitTargetAlreadyExited } from "../src/main/open-wait.ts";

const run = promisify(execFile);
const helper = resolve(
  import.meta.dirname,
  "../dist/native/darwin/arm64/native/macos/Comma Computer Use.app"
);

function assertPermissionStatus(value: unknown): {
  accessibility: boolean;
  screenRecording: boolean;
} {
  assert(
    typeof value === "object" && value !== null && !Array.isArray(value),
    "Expected permission probe output to be a JSON object."
  );
  const record = value as Record<string, unknown>;
  assert.deepEqual(Object.keys(record).toSorted(), ["ok", "permissions"]);
  assert.equal(record.ok, true);
  const rawPermissions = record.permissions;
  assert(
    typeof rawPermissions === "object" &&
      rawPermissions !== null &&
      !Array.isArray(rawPermissions),
    "Expected permissions field to be a JSON object."
  );
  const { accessibility, screenRecording } = rawPermissions as Record<string, unknown>;
  assert.deepEqual(Object.keys(rawPermissions).toSorted(), [
    "accessibility",
    "screenRecording",
  ]);
  assert(typeof accessibility === "boolean");
  assert(typeof screenRecording === "boolean");
  return { accessibility, screenRecording };
}

test("permission probes exit without credentials and preserve the control socket", async (t) => {
  if (process.platform !== "darwin" || process.arch !== "arm64") {
    t.skip("Requires macOS arm64.");
    return;
  }
  const directory = await mkdtemp(join(tmpdir(), "comma-permission-probe-"));
  const socketPath = join(directory, "computeruse.sock");
  await writeFile(socketPath, "active connector owns this path");
  try {
    for (let attempt = 0; attempt < 2; attempt += 1) {
      const outputPath = join(directory, `status-${attempt}.json`);
      await run("open", [
        "-n",
        "-g",
        "-W",
        "--stdout",
        outputPath,
        "--stderr",
        join(directory, "stderr"),
        "--env",
        "COMMA_COMPUTER_USE_AUTH_TOKEN=",
        "--env",
        `COMMA_COMPUTER_USE_SOCKET_PATH=${socketPath}`,
        helper,
        "--args",
        "--permissions-status",
      ]).catch((error: unknown) => {
        if (!openWaitTargetAlreadyExited(error)) throw error;
      });
      assertPermissionStatus(JSON.parse(await readFile(outputPath, "utf8")));
      assert.equal(
        await readFile(socketPath, "utf8"),
        "active connector owns this path"
      );
    }
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
});

test("authorization window exits after existing permissions are confirmed", async (t) => {
  if (process.platform !== "darwin" || process.arch !== "arm64") {
    t.skip("Requires macOS arm64.");
    return;
  }
  const directory = await mkdtemp(join(tmpdir(), "comma-authorization-window-"));
  try {
    const output = join(directory, "permissions.json");
    await run("open", [
      "-n",
      "-g",
      "-W",
      "--stdout",
      output,
      helper,
      "--args",
      "--permissions-status",
    ]).catch((error: unknown) => {
      if (!openWaitTargetAlreadyExited(error)) throw error;
    });
    const permissions = assertPermissionStatus(
      JSON.parse(await readFile(output, "utf8"))
    );
    if (!permissions.accessibility || !permissions.screenRecording) {
      t.skip("This smoke test requires manually granted macOS permissions.");
      return;
    }
    await run("open", ["-n", "-W", helper, "--args", "--permissions-ui"]);
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
});
