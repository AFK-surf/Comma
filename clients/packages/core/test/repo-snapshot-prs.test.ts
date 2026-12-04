import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { TaskFile, TaskFilesValue } from "../src/contract.ts";
import { repoSnapshotBranchProblem } from "../src/repo-snapshot-branch.ts";
import { repoSnapshotChanges } from "../src/repo-snapshots.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
  type SeenRequest,
} from "../src/testing/index.ts";

const imports = "/task/cnv-1/imports/";
const BASE_SHA = "3f9c2a1b7d4e6f8091a2b3c4d5e6f708192a3b4c";
const PROPOSAL = "a1b2c3d4".repeat(8);
const PREVIEW =
  "/v1/comma/collaborations/grp-host/cnv-1/repo-snapshots/acme__web-app/pr-preview";
const PULLS =
  "/v1/comma/collaborations/grp-host/cnv-1/repo-snapshots/acme__web-app/pull-requests";

/** A file of Task cnv-1's folder, as its listing names it. */
const folderFile = (name: string, at = "/task/cnv-1/") => ({
  path: `${at}${name}`,
  name,
  size: 310,
  uploaded: false,
});

/** A Task folder that holds one snapshot and the change a sandbox returned for it. */
const folder = (request: SeenRequest) => {
  const path = new URL(`http://x${request.path}`).searchParams.get("path");
  if (path === `${imports}repo-acme__web-app.json`)
    return json(200, {
      provider: "github",
      owner: "acme",
      repo: "web-app",
      ref: "main",
      base_sha: BASE_SHA,
      size_bytes: 4_404_019,
      sha256: "f".repeat(64),
      imported_by: "user-7",
      imported_at: "2026-12-04T05:00:00Z",
    });
  return json(200, {
    files: [
      folderFile("repo-acme__web-app.tar.gz", imports),
      folderFile("repo-acme__web-app.json", imports),
      folderFile("changes.tar.gz"),
      folderFile("deleted.txt"),
      folderFile("notes.md"),
    ],
  });
};

/** The account joined Task cnv-1 of another's Group from its own `kind` Workspace. */
async function joined(kind: "team" | "standard") {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: "wsp-own", group_id: "grp-own", name: "Acme", kind }],
  });
  host.api.on("GET", "/v1/comma/collaborations", {
    data: [
      {
        id: "col-1",
        status: "active",
        title: "Ship",
        task: { id: "cnv-1", group_id: "grp-host", workspace_id: "wsp-host" },
        host: { id: "user-9", name: "Lin", email: null },
        members: [],
        invited_at: 1,
      },
    ],
  });
  host.api.on("GET", "/v1/comma/collaborations/grp-host/cnv-1/files", folder);
  return started(host, { topic: "collaborations" });
}

/**
 * The account hosts Task cnv-1 from its `kind` Workspace: the Task lives in a hidden collaboration Group of its own
 * (`grp-host`), never the Workspace's Group (`grp-home`).
 */
async function hosting(kind: "team" | "standard") {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: "wsp-host", group_id: "grp-home", name: "Acme", kind }],
  });
  host.api.on("GET", "/v1/comma/collaborations", { data: [] });
  host.api.on("GET", "/v1/comma/groups/grp-home/conversations", {
    data: [
      {
        id: "cnv-1",
        group_id: "grp-host",
        kind: "agent_task",
        status: "running",
        title: "Ship",
        updated_at: 1_700_000_000,
        together: ["user-7"],
      },
    ],
    has_more: false,
  });
  host.api.on("GET", "/v1/comma/collaborations/grp-host/cnv-1/files", folder);
  return started(host, { topic: "tasks", workspace: "wsp-host" });
}

async function started(host: FakeHost, topic: { topic: string; workspace?: string }) {
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  client.subscribe(
    topic,
    () => undefined,
    () => undefined
  );
  core.observeSession(signedIn());
  await host.time!.pass(100);
  const files = async () =>
    (await client.call("taskFiles.list", {
      group: "grp-host",
      conversation: "cnv-1",
    })) as TaskFilesValue;
  return { client, api: host.api, files };
}

describe("a pull request of a sandbox's change to a repository snapshot", () => {
  it.each([
    ["the host", hosting],
    ["a member", joined],
  ] as const)(
    "is offered to %s of a Team Workspace's Task together",
    async (_who, open) => {
      const t = await open("team");
      expect((await t.files()).repoSnapshots?.changes).toEqual([
        {
          changesPath: "/task/cnv-1/changes.tar.gz",
          deletedPath: "/task/cnv-1/deleted.txt",
        },
      ]);
    }
  );

  it.each([
    ["the host", hosting],
    ["a member", joined],
  ] as const)(
    "is never offered to %s of a personal Workspace's Task together",
    async (_who, open) => {
      const t = await open("standard");
      expect((await t.files()).repoSnapshots).toBeUndefined();
    }
  );

  it("is previewed from the server's diff, with the files not shown whole named", async () => {
    const t = await joined("team");
    t.api.on("POST", PREVIEW, {
      proposal_sha256: PROPOSAL,
      slug: "acme__web-app",
      owner: "acme",
      repo: "web-app",
      base_ref: "main",
      base_sha: BASE_SHA,
      ci_secrets_notice: true,
      files: [
        {
          path: "src/billing/retry.ts",
          status: "modified",
          mode: "100644",
          base_mode: "100644",
          additions: 12,
          deletions: 3,
          binary: false,
          truncated: false,
          patch: "@@ -1 +1 @@\n-a\n+b\n",
        },
        {
          path: "assets/logo.png",
          status: "added",
          mode: "100644",
          base_mode: null,
          additions: null,
          deletions: null,
          binary: true,
        },
        {
          path: "fixtures/large.json",
          status: "modified",
          mode: "100644",
          base_mode: "100644",
          additions: null,
          deletions: null,
          binary: false,
          patch: null,
          truncated: true,
        },
      ],
    });
    const preview = await t.client.call("collaborations.previewRepoSnapshotPr", {
      group: "grp-host",
      task: "cnv-1",
      slug: "acme__web-app",
      baseSha: BASE_SHA,
      changes: {
        changesPath: "/task/cnv-1/changes.tar.gz",
        deletedPath: "/task/cnv-1/deleted.txt",
      },
    });
    expect(t.api.seen("POST", PREVIEW)[0]?.body).toEqual({
      changes_path: "/task/cnv-1/changes.tar.gz",
      deleted_path: "/task/cnv-1/deleted.txt",
      base_sha: BASE_SHA,
    });
    expect(preview).toMatchObject({
      proposalSha256: PROPOSAL,
      baseRef: "main",
      additions: 12,
      deletions: 3,
      unshown: ["assets/logo.png", "fixtures/large.json"],
    });
  });

  it("opens with the reviewed proposal, and says when the change moved since", async () => {
    const t = await joined("team");
    const params = {
      group: "grp-host",
      task: "cnv-1",
      slug: "acme__web-app",
      baseSha: BASE_SHA,
      changes: { changesPath: "/task/cnv-1/changes.tar.gz", deletedPath: null },
      proposalSha256: PROPOSAL,
      branch: "fix/billing-retry",
      title: "  Retry failed billing webhooks  ",
      body: "",
    };
    t.api.on("POST", PULLS, json(409, { error: "proposal_changed" }));
    await expect(
      t.client.call("collaborations.createRepoSnapshotPr", params)
    ).rejects.toMatchObject({ code: "proposal_changed", status: 409 });

    t.api.on("POST", PULLS, (request: SeenRequest) =>
      json(201, {
        pr_url: "https://github.com/acme/web-app/pull/42",
        pr_number: 42,
        branch: (request.body as { branch: string }).branch,
        commit_sha: "c".repeat(40),
      })
    );
    expect(await t.client.call("collaborations.createRepoSnapshotPr", params)).toEqual({
      url: "https://github.com/acme/web-app/pull/42",
      number: 42,
      branch: "fix/billing-retry",
    });
    expect(t.api.seen("POST", PULLS).at(-1)?.body).toEqual({
      changes_path: "/task/cnv-1/changes.tar.gz",
      base_sha: BASE_SHA,
      proposal_sha256: PROPOSAL,
      branch: "fix/billing-retry",
      title: "Retry failed billing webhooks",
    });
  });
});

/** A Task file at `path`. */
const taskFile = (path: string): TaskFile => ({
  conversation_id: "cnv-1",
  task_title: "",
  message_id: "",
  seq: 0,
  index: 0,
  type: "file",
  file_name: path.slice(path.lastIndexOf("/") + 1),
  mime_type: null,
  size: 1,
  created_at: 0,
  path,
});

describe("a snapshot change's files and branch", () => {
  it("takes each change outside imports/, with the deletions of its own folder", () => {
    expect(
      repoSnapshotChanges("cnv-1", [
        taskFile("/task/cnv-1/out/changes.tar.gz"),
        taskFile("/task/cnv-1/imports/changes.tar.gz"),
        taskFile("/task/cnv-1/changes.tar.gz"),
        taskFile("/task/cnv-1/out/deleted.txt"),
        taskFile("/task/cnv-2/changes.tar.gz"),
      ])
    ).toEqual([
      { changesPath: "/task/cnv-1/changes.tar.gz", deletedPath: null },
      {
        changesPath: "/task/cnv-1/out/changes.tar.gz",
        deletedPath: "/task/cnv-1/out/deleted.txt",
      },
    ]);
  });

  it("refuses the names the server refuses, and the base branch", () => {
    expect(repoSnapshotBranchProblem("fix/billing-retry", "main")).toBeNull();
    for (const bad of ["", "fix..retry", "fix/", "-x", "a b", "x.lock", "HEAD"])
      expect(repoSnapshotBranchProblem(bad, "main")).toBe("invalid");
    expect(repoSnapshotBranchProblem("Main", "refs/heads/main")).toBe("base");
  });
});
