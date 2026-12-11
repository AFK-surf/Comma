// An e2e's local run: the real local run domain over a scripted scope and an in-memory station, answered as the
// app answers it; a run records its confirmation and starts nothing.
import type { ProactiveLocalRunState } from "@comma/native-bridge";
import { expect, it } from "vitest";

import { ManualMainClock } from "../../test-clock";
import { createE2eLocalRun, e2eLocalRunProvider } from "../e2e-local-run";
import { draft } from "./proactive-fakes";

const ORIGIN = {
  workspaceId: "ws-1",
  deviceId: "dev-1",
  userId: "user-1",
  scopeEpoch: 1,
};

it("a dialog's Run remembers its choice, records its confirmation and starts nothing; the folder goes to the window that asked", async () => {
  const clock = new ManualMainClock();
  const published: ProactiveLocalRunState[] = [];
  const written: { path: string; line: string }[] = [];
  const preview = {
    status: "open" as const,
    workspaceId: "ws-1",
    draftId: "draft-1",
    draftRev: 1,
    preview: draft(clock.now()),
  };
  const run = createE2eLocalRun({
    script: {
      scope: {
        workspaceId: "ws-1",
        deviceId: "dev-1",
        userId: "user-1",
        userDisplay: "Lin",
        workspaceName: "Acme",
        deviceName: "Lin's Mac",
      },
      preferences: [
        { runtime: "claude", enabled: true, available: true, updatedAtMs: 1 },
        { runtime: "agy", enabled: true, available: true, updatedAtMs: 1 },
      ],
      choice: null,
      directory: "/sample/A",
      launchesFile: "/e2e/launches.jsonl",
    },
    clock,
    preview,
    publish: (state) => published.push(state),
    appendLine: async (path, line) => void written.push({ path, line }),
  });
  const provider = e2eLocalRunProvider(run.domain, preview);
  await clock.advanceTo(clock.now());
  expect(await provider.localRun()).toMatchObject({ status: "ready", choice: null });
  expect(await provider.activePreview()).toBe(preview);
  expect(await provider.pickTargetDirectory(ORIGIN)).toEqual({
    ok: true,
    targetDir: "/sample/A",
  });
  // Without a choice remembered, a run without a dialog asks.
  const asked = {
    ...ORIGIN,
    draftId: "draft-1",
    draftRev: 1,
    runtime: "agy",
    targetDir: "/sample/A",
  };
  expect(await provider.runOnThisMac({ ...asked, mode: "remembered" })).toEqual({
    ok: false,
    errorCode: "confirmation_required",
  });
  expect(
    await provider.runOnThisMac({
      ...asked,
      mode: "confirmed",
      revision: (await provider.localRun()).revision!,
    })
  ).toEqual({ ok: true });
  expect(run.confirmations).toHaveLength(1);
  expect(run.launches).toMatchObject([
    { runtime: "agy", targetDir: "/sample/A", draft: { draftId: "draft-1" } },
  ]);
  // The test's file gets one line for it.
  expect(written).toEqual([
    {
      path: "/e2e/launches.jsonl",
      line: `${JSON.stringify({
        draftId: "draft-1",
        draftRev: 1,
        deviceId: "dev-1",
        runtime: "agy",
        targetDir: "/sample/A",
      })}\n`,
    },
  ]);
  expect(published.at(-1)).toMatchObject({
    choice: { runtime: "agy", targetDir: "/sample/A" },
  });
  // Remembered now, the next run needs no dialog.
  expect(await provider.runOnThisMac({ ...asked, mode: "remembered" })).toEqual({
    ok: true,
  });
});
