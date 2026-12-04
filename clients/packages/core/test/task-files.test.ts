import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { TaskFile, TaskFilesValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
  type SeenRequest,
} from "../src/testing/index.ts";

const FILES = "/v1/comma/groups/grp-1/task-files";

const taskFile = (name: string, index = 0): TaskFile => ({
  conversation_id: "cnv-1",
  task_title: "Report",
  message_id: "msg-1",
  seq: 3,
  index,
  type: "file",
  file_name: name,
  mime_type: null,
  size: 1_200,
  created_at: 1_000,
});

function setup() {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: "wsp-1", group_id: "grp-1", name: "Main" }],
  });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  const query = () => new URL(`http://x${host.api.requests.at(-1)!.path}`).searchParams;
  return { client, time: host.time!, api: host.api, query };
}

describe("a Task's files", () => {
  it("lists one Task's files, and says when Comma still indexes them or cannot read them", async () => {
    const t = setup();
    t.api.on("GET", FILES, {
      data: [taskFile("report.pdf", 1), taskFile("chart.png")],
      next_cursor: null,
    });
    expect(
      await t.client.call("taskFiles.list", { group: "grp-1", conversation: "cnv-1" })
    ).toEqual({
      status: "ready",
      files: [taskFile("report.pdf", 1), taskFile("chart.png")],
      nextCursor: null,
    });
    expect(Object.fromEntries(t.query())).toEqual({
      conversation_id: "cnv-1",
      limit: "200",
    });

    t.api.on("GET", FILES, json(503, { error: "task_files_indexing" }));
    expect(
      await t.client.call("taskFiles.list", { group: "grp-1", conversation: "cnv-1" })
    ).toMatchObject({ status: "indexing", files: [] });

    t.api.on("GET", FILES, json(503, { error: "conversation_unavailable" }));
    expect(
      await t.client.call("taskFiles.list", { group: "grp-1", conversation: "cnv-1" })
    ).toMatchObject({ status: "error", files: [] });
  });

  it("finds files by name in the preferred workspace's Group once the query stays typed", async () => {
    const t = setup();
    t.api.on("GET", FILES, { data: [taskFile("report.pdf")], next_cursor: null });
    const found = t.client.call("search.taskFiles", {
      query: " report ",
      prefer: "wsp-1",
    });
    await t.time.pass(200);
    expect(await found).toEqual({
      status: "ready",
      scope: { groupId: "grp-1", workspaceId: "wsp-1" },
      files: [taskFile("report.pdf")],
    });
    expect(Object.fromEntries(t.query())).toEqual({ q: "report", limit: "20" });

    t.api.on("GET", FILES, json(503, { error: "task_files_indexing" }));
    const indexing = t.client.call("search.taskFiles", { query: "report" });
    await t.time.pass(200);
    expect(await indexing).toMatchObject({ status: "indexing", files: [] });

    t.api.on("GET", FILES, json(400, { error: "invalid_task_files_query" }));
    const refused = t.client.call("search.taskFiles", { query: "%%" });
    await t.time.pass(200);
    expect(await refused).toMatchObject({ status: "invalid", files: [] });
  });
});

const FOLDER = "/v1/comma/collaborations/grp-host/cnv-1/files";
const imports = "/task/cnv-1/imports/";
/** A snapshot's metadata file, as the server writes it. */
const meta = (importedBy: string) => ({
  provider: "github",
  owner: "acme",
  repo: "web-app",
  ref: "main",
  base_sha: "3f9c2a1b7d4e6f8091a2b3c4d5e6f708192a3b4c",
  size_bytes: 4_404_019,
  sha256: "f".repeat(64),
  imported_by: importedBy,
  imported_at: "2026-12-04T05:00:00Z",
});

/** A Task folder that holds one snapshot `importedBy` imported, and a file. */
const folder = (importedBy: string) => (request: SeenRequest) => {
  const path = new URL(`http://x${request.path}`).searchParams.get("path");
  if (path === `${imports}repo-acme__web-app.json`) return json(200, meta(importedBy));
  return json(200, {
    files: [
      {
        path: `${imports}repo-acme__web-app.tar.gz`,
        name: "repo-acme__web-app.tar.gz",
        size: 4_404_019,
        uploaded: false,
      },
      {
        path: `${imports}repo-acme__web-app.json`,
        name: "repo-acme__web-app.json",
        size: 310,
        uploaded: false,
      },
      { path: "/task/cnv-1/notes.md", name: "notes.md", size: 120, uploaded: false },
    ],
  });
};

/** The account joined Task cnv-1 of another's Group in its own `kind` Workspace; the folder holds one snapshot. */
async function joined(kind: "team" | "standard", importedBy = "user-1") {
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
  host.api.on("GET", FOLDER, folder(importedBy));
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  client.subscribe(
    { topic: "collaborations" },
    () => undefined,
    () => undefined
  );
  core.observeSession(signedIn());
  await host.time!.pass(100);
  return { client, api: host.api };
}

/** The account hosts Task cnv-1, in a collaboration Group of its own, from its `kind` Workspace's list. */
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
        group_id: "grp-collab",
        kind: "agent_task",
        status: "running",
        title: "Ship",
        updated_at: 1_700_000_000,
        together: ["user-7"],
      },
    ],
    has_more: false,
  });
  host.api.on(
    "GET",
    "/v1/comma/collaborations/grp-collab/cnv-1/files",
    folder("user-7")
  );
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  client.subscribe(
    { topic: "tasks", workspace: "wsp-host" },
    () => undefined,
    () => undefined
  );
  core.observeSession(signedIn());
  await host.time!.pass(100);
  return { client, api: host.api };
}

describe("a Team Task together's repository snapshots", () => {
  it("lets the host of a Team Task together import, and remove a snapshot a member imported", async () => {
    const t = await hosting("team");
    const value = (await t.client.call("taskFiles.list", {
      group: "grp-collab",
      conversation: "cnv-1",
    })) as TaskFilesValue;
    expect(value.files.map((file) => file.file_name)).toEqual(["notes.md"]);
    expect(value.repoSnapshots).toMatchObject({
      workspaceId: "wsp-host",
      snapshots: [{ slug: "acme__web-app", importedBy: "user-7", removable: true }],
    });
  });

  it("offers the host of a personal Workspace's Task together no snapshots", async () => {
    const t = await hosting("standard");
    const value = (await t.client.call("taskFiles.list", {
      group: "grp-collab",
      conversation: "cnv-1",
    })) as TaskFilesValue;
    expect(value.repoSnapshots).toBeUndefined();
    expect(value.files).toHaveLength(3);
  });

  it("shows each snapshot once, from its metadata, and leaves its two files out of the list", async () => {
    const t = await joined("team");
    const value = (await t.client.call("taskFiles.list", {
      group: "grp-host",
      conversation: "cnv-1",
    })) as TaskFilesValue;
    expect(value.files.map((file) => file.file_name)).toEqual(["notes.md"]);
    expect(value.repoSnapshots).toEqual({
      workspaceId: "wsp-own",
      snapshots: [
        expect.objectContaining({
          slug: "acme__web-app",
          owner: "acme",
          repo: "web-app",
          ref: "main",
          baseSha: "3f9c2a1b7d4e6f8091a2b3c4d5e6f708192a3b4c",
          sizeBytes: 4_404_019,
          importedBy: "user-1",
          removable: true,
          file: expect.objectContaining({
            path: `${imports}repo-acme__web-app.tar.gz`,
          }),
        }),
      ],
    });
  });

  it("lets a member remove only the snapshots they imported", async () => {
    const t = await joined("team", "user-7");
    const value = (await t.client.call("taskFiles.list", {
      group: "grp-host",
      conversation: "cnv-1",
    })) as TaskFilesValue;
    expect(value.repoSnapshots?.snapshots[0]?.removable).toBe(false);
  });

  it("offers no snapshots in a personal Workspace's Task together, and lists its files as they are", async () => {
    const t = await joined("standard");
    const value = (await t.client.call("taskFiles.list", {
      group: "grp-host",
      conversation: "cnv-1",
    })) as TaskFilesValue;
    expect(value.repoSnapshots).toBeUndefined();
    expect(value.files).toHaveLength(3);
    expect(t.api.seen("GET", FOLDER)).toHaveLength(1);
  });

  it("imports a repository at a branch and removes a snapshot by the Task's own routes", async () => {
    const t = await joined("team");
    t.api.on(
      "POST",
      "/v1/comma/collaborations/grp-host/cnv-1/repo-snapshots",
      json(201, meta("user-1"))
    );
    t.api.on(
      "DELETE",
      "/v1/comma/collaborations/grp-host/cnv-1/repo-snapshots/acme__web-app",
      { removed: true }
    );
    await t.client.call("collaborations.importRepoSnapshot", {
      group: "grp-host",
      task: "cnv-1",
      owner: "acme",
      repo: "web-app",
      ref: "main",
    });
    expect(
      t.api.seen("POST", "/v1/comma/collaborations/grp-host/cnv-1/repo-snapshots")[0]
        ?.body
    ).toEqual({ owner: "acme", repo: "web-app", ref: "main" });
    await t.client.call("collaborations.deleteRepoSnapshot", {
      group: "grp-host",
      task: "cnv-1",
      slug: "acme__web-app",
    });
    expect(
      t.api.seen(
        "DELETE",
        "/v1/comma/collaborations/grp-host/cnv-1/repo-snapshots/acme__web-app"
      )
    ).toHaveLength(1);

    t.api.on(
      "POST",
      "/v1/comma/collaborations/grp-host/cnv-1/repo-snapshots",
      json(409, { error: "github_not_connected" })
    );
    await expect(
      t.client.call("collaborations.importRepoSnapshot", {
        group: "grp-host",
        task: "cnv-1",
        owner: "acme",
        repo: "web-app",
        ref: "main",
      })
    ).rejects.toMatchObject({ code: "github_not_connected", status: 409 });
  });
});
