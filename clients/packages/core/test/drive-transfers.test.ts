import { COALESCE_MS } from "@comma/core-kernel";
import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type {
  DriveBatchDownloaded,
  DriveDownloaded,
  DriveValue,
} from "../src/contract.ts";
import { HOSTED_SPACE } from "../src/drive/index.ts";
import {
  FakeDesktop,
  FakeHost,
  FakeLocalDrive,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const file = FakeLocalDrive.file;
const SYSTEM = "/v1/comma/groups/grp_w1/system-files";

/** Follows `drive` on a window: its latest value. */
function watch(on: CoreClient) {
  let value: DriveValue | undefined;
  on.subscribe(
    { topic: "drive" },
    (v) => (value = v as DriveValue),
    () => undefined
  );
  return () => value!;
}

/** A desktop with a node (`web`: neither, the hosted Drive instead). */
function setup({ web = false } = {}) {
  const host = new FakeHost();
  const drive = new FakeLocalDrive();
  const desktop = new FakeDesktop();
  if (!web) {
    host.localDrive = drive;
    host.desktop = desktop;
    drive.domain = "w1.sync.test";
  }
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: "w1", group_id: "grp_w1", name: "One" }],
  });
  host.api.on("GET", "/v1/comma/workspaces/w1/skills", { data: [] });
  host.api.on("GET", SYSTEM, (request) =>
    json(
      200,
      request.path.includes("memory")
        ? {
            files: [{ path: "/memory/index.md", size: 4, hash: "h1", modified_at: 10 }],
            next_cursor: null,
          }
        : { files: [], next_cursor: null }
    )
  );
  host.api.on("GET", `${SYSTEM}/content`, {
    path: "/memory/index.md",
    content: "note",
    size: 4,
    hash: "h1",
  });
  host.api.on("GET", `${SYSTEM}/instructions`, { content: "" });
  const core = startTestCore(host);
  const open = () =>
    new CoreClient(inProcessOpener(core, host), { schedule: () => undefined });
  const client = open();
  core.observeSession(signedIn());
  const value = watch(client);
  const settle = (ms = 0) => host.time!.pass(ms + COALESCE_MS + 10, 10);
  const id = (name: string) => value().files.find((f) => f.name === name)!.id;
  const rows = () => value().transfers.map((t) => [t.direction, t.fileName, t.status]);
  return { host, core, drive, desktop, client, open, watch, value, settle, id, rows };
}

const pending = <A>(call: Promise<A>) => {
  let done: { ok: A } | { error: unknown } | undefined;
  call.then(
    (ok) => (done = { ok }),
    (error) => (done = { error })
  );
  return () => done;
};

describe("Drive downloads", () => {
  it("streams a node's file into Downloads, and every window lists the transfer", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1, { size: 3 })]);
    t.drive.contents.set("drive/a.txt", new Uint8Array([1, 2, 3]));
    await t.settle();
    const other = t.watch(t.open());
    await t.settle();

    const downloaded = await t.client.call("drive.download", { file: t.id("a.txt") });
    expect(downloaded).toEqual({
      transfer: expect.any(String),
      saved: { downloadRef: "download:a.txt", fileName: "a.txt" },
    });
    // The node streamed it; nothing was read through the core.
    expect(t.drive.ran.map(([op]) => op)).not.toContain("read");
    expect(t.drive.downloaded).toEqual([
      { fileName: "a.txt", content: new Uint8Array([1, 2, 3]) },
    ]);
    await t.settle();
    expect(t.rows()).toEqual([["download", "a.txt", "success"]]);
    expect(t.value().transfers[0]).toMatchObject({
      fileId: t.id("a.txt"),
      downloadRef: "download:a.txt",
    });
    expect(other().transfers).toEqual(t.value().transfers);
  });

  it("reads a System File and has Main save its bytes", async () => {
    const t = setup();
    await t.settle();
    const downloaded = await t.client.call("drive.download", {
      file: t.id("index.md"),
    });
    expect(downloaded).toMatchObject({ saved: { fileName: "index.md" } });
    expect(t.desktop.saved).toEqual([
      { fileName: "index.md", content: new TextEncoder().encode("note") },
    ]);
  });

  it("hands the page a hosted file's bytes on the web", async () => {
    const t = setup({ web: true });
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", {
      entries: [{ path: "a.md", name: "a.md", kind: "file", size: 2, modified_at: 5 }],
    });
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/file", {
      status: 200,
      headers: [],
      body: new Uint8Array([104, 105]),
    });
    await t.settle();
    const downloaded = await t.client.call("drive.download", { file: t.id("a.md") });
    expect(downloaded).toEqual({
      transfer: expect.any(String),
      bytes: new Uint8Array([104, 105]),
      mediaType: "text/markdown",
    });
    await t.settle();
    expect(t.value().transfers[0]).toMatchObject({ status: "success" });
    expect(t.value().files[0]!.spaceId).toBe(HOSTED_SPACE);
  });

  it("moves two at a time, and the rest wait their turn", async () => {
    const t = setup();
    t.drive.put("drive", [file("a", 1), file("b", 1), file("c", 1)]);
    await t.settle();
    t.drive.hold();
    const calls = ["a", "b", "c"].map((name) =>
      pending(t.client.call("drive.download", { file: t.id(name) }))
    );
    await t.settle();
    // Two asked the node; the third waits for one of them.
    expect(t.drive.waiting).toBe(2);
    expect(t.rows().map(([, , status]) => status)).toEqual([
      "in_progress",
      "in_progress",
      "in_progress",
    ]);
    t.drive.release();
    await t.settle();
    expect(t.drive.ran.filter(([op]) => op === "saveDownload")).toHaveLength(3);
    expect(calls.every((call) => call() && "ok" in call()!)).toBe(true);
    expect(t.rows().map(([, , status]) => status)).toEqual([
      "success",
      "success",
      "success",
    ]);
  });

  it("marks a failed download, and a retry saves it under the same row", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1)]);
    await t.settle();
    t.drive.refuse.add("saveDownload");
    await expect(
      t.client.call("drive.download", { file: t.id("a.txt") })
    ).rejects.toMatchObject({ code: "refused" });
    await t.settle();
    expect(t.rows()).toEqual([["download", "a.txt", "error"]]);

    t.drive.refuse.delete("saveDownload");
    const row = t.value().transfers[0]!.id;
    const retried = (await t.client.call("drive.retryTransfer", {
      transfer: row,
    })) as DriveDownloaded;
    expect(retried).toMatchObject({ transfer: row, saved: { fileName: "a.txt" } });
    await t.settle();
    expect(t.rows()).toEqual([["download", "a.txt", "success"]]);
    // A finished row is not retried.
    await expect(
      t.client.call("drive.retryTransfer", { transfer: row })
    ).rejects.toMatchObject({ code: "not_found" });
  });
});

describe("Drive uploads", () => {
  it("imports staged files into a folder, then lets Main forget them", async () => {
    const t = setup();
    t.drive.put("drive", []);
    t.drive.staged.set("r1", new Uint8Array([1]));
    t.drive.staged.set("r2", new Uint8Array([2, 2]));
    await t.settle();
    expect(
      await t.client.call("drive.upload", {
        space: "drive",
        folderPath: "docs",
        files: [
          { ref: "r1", name: "a.txt" },
          { ref: "r2", name: "b.txt", relativeDir: "pics" },
        ],
      })
    ).toEqual({ uploaded: 2, failed: 0 });
    await t.settle();
    expect(t.drive.contents.get("drive/docs/a.txt")).toEqual(new Uint8Array([1]));
    expect(t.drive.contents.get("drive/docs/pics/b.txt")).toEqual(
      new Uint8Array([2, 2])
    );
    expect(t.drive.staged.size).toBe(0);
    expect(
      t.value().transfers.map((row) => [row.fileName, row.status, row.fileId])
    ).toEqual([
      ["b.txt", "success", "synch:drive:docs/pics/b.txt"],
      ["a.txt", "success", "synch:drive:docs/a.txt"],
    ]);
  });

  it("keeps a failed upload's file for its retry, and releases it when the row is dismissed", async () => {
    const t = setup();
    t.drive.put("drive", []);
    t.drive.staged.set("r1", new Uint8Array([1]));
    t.drive.staged.set("r2", new Uint8Array([2]));
    await t.settle();
    t.drive.refuse.add("importStaged");
    expect(
      await t.client.call("drive.upload", {
        space: "drive",
        files: [
          { ref: "r1", name: "a.txt" },
          { ref: "r2", name: "b.txt" },
        ],
      })
    ).toEqual({ uploaded: 0, failed: 2 });
    await t.settle();
    expect(t.rows()).toEqual([
      ["upload", "b.txt", "error"],
      ["upload", "a.txt", "error"],
    ]);

    t.drive.refuse.delete("importStaged");
    const [b] = t.value().transfers;
    expect(await t.client.call("drive.retryTransfer", { transfer: b!.id })).toBeNull();
    await t.settle();
    expect(t.drive.contents.get("drive/b.txt")).toEqual(new Uint8Array([2]));
    expect([...t.drive.staged.keys()]).toEqual(["r1"]);

    await t.client.call("drive.dismissTransfers", {});
    await t.settle();
    expect(t.value().transfers).toEqual([]);
    expect(t.drive.staged.size).toBe(0);
  });

  it("refuses a path that leaves the space, before any row", async () => {
    const t = setup();
    t.drive.put("drive", []);
    await t.settle();
    await expect(
      t.client.call("drive.upload", {
        space: "drive",
        files: [{ ref: "r1", name: "a.txt", relativeDir: "../out" }],
      })
    ).rejects.toMatchObject({ code: "invalid_params" });
    await t.settle();
    expect(t.value().transfers).toEqual([]);
  });

  it("uploads raw bytes to a writable Team Workspace Organization Drive, supports retry, write, and delete", async () => {
    const t = setup();
    t.host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        {
          id: "ws_team",
          group_id: "grp_team",
          name: "Acme Workspace",
          kind: "team",
          org_id: "org_acme",
          org_name: "Acme",
        },
      ],
    });
    t.host.api.on("GET", "/v1/comma/workspaces/ws_team/skills", { data: [] });
    t.host.api.on("GET", "/v1/comma/groups/grp_team/system-files", {
      files: [],
      next_cursor: null,
    });
    t.host.api.on("GET", "/v1/comma/groups/grp_team/system-files/instructions", {
      content: "",
    });
    const stored = new Map<string, Uint8Array>();
    let failNextPut = false;
    t.host.api.on("GET", "/v1/comma/groups/grp_team/drive/tree", () =>
      json(200, {
        writable: true,
        truncated: false,
        entries: [...stored.entries()].map(([path, bytes], idx) => ({
          path,
          name: path.split("/").at(-1)!,
          kind: "file",
          size: bytes.length,
          modified_at: 100 + idx,
          etag: `etag-${path}-${bytes.length}`,
        })),
      })
    );
    t.host.api.on("PUT", "/v1/comma/groups/grp_team/drive/file", (req) => {
      if (failNextPut) {
        failNextPut = false;
        return json(503, { error: "unavailable" });
      }
      const query = new URLSearchParams(req.path.split("?")[1] ?? "");
      const path = query.get("path")!;
      const body = req.body instanceof Uint8Array ? req.body : new Uint8Array();
      stored.set(path, body);
      return json(200, {
        path,
        size: body.length,
        etag: `etag-${path}-${body.length}`,
        modified_at: 200,
      });
    });
    t.host.api.on("DELETE", "/v1/comma/groups/grp_team/drive/file", (req) => {
      const query = new URLSearchParams(req.path.split("?")[1] ?? "");
      const path = query.get("path")!;
      stored.delete(path);
      return json(200, { deleted: true, path });
    });

    await t.settle();
    const orgSpace = t.value().spaces.find((s) => s.id === HOSTED_SPACE);
    expect(orgSpace).toMatchObject({
      id: HOSTED_SPACE,
      name: "Acme",
      remote: true,
      writable: true,
    });

    // Upload two files (one fails first, then succeeds on retry).
    failNextPut = true;
    expect(
      await t.client.call("drive.upload", {
        space: HOSTED_SPACE,
        folderPath: "docs",
        files: [
          { bytes: new Uint8Array([1, 2]), name: "a.bin" },
          { bytes: new Uint8Array([3, 4, 5]), name: "b.bin", relativeDir: "sub" },
        ],
      })
    ).toEqual({ uploaded: 1, failed: 1 });
    await t.settle();
    expect(stored.get("docs/sub/b.bin")).toEqual(new Uint8Array([3, 4, 5]));
    expect(stored.has("docs/a.bin")).toBe(false);

    const failedRow = t.value().transfers.find((r) => r.fileName === "a.bin")!;
    expect(failedRow.status).toBe("error");
    expect(
      await t.client.call("drive.retryTransfer", { transfer: failedRow.id })
    ).toBeNull();
    await t.settle();
    expect(stored.get("docs/a.bin")).toEqual(new Uint8Array([1, 2]));
    expect(t.value().files.some((f) => f.name === "a.bin" && f.writable)).toBe(true);

    // Local node was never touched for Team Workspace.
    expect(t.drive.ran).toEqual([]);

    // drive.write and drive.delete work on writable hosted space.
    await t.client.call("drive.write", {
      space: HOSTED_SPACE,
      name: "note.md",
      bytes: new TextEncoder().encode("hi"),
    });
    await t.settle();
    expect(new TextDecoder().decode(stored.get("note.md"))).toBe("hi");

    const deleteReqsBefore = t.host.api.requests.filter(
      (r) => r.method === "DELETE"
    ).length;
    await t.client.call("drive.delete", {
      files: [t.id("note.md")],
      expectedHashes: { [t.id("note.md")]: "etag-note.md-2" },
    });
    await t.settle();
    expect(stored.has("note.md")).toBe(false);
    const deleteReq = t.host.api.requests
      .filter((r) => r.method === "DELETE")
      .slice(deleteReqsBefore)[0]!;
    expect(deleteReq.path).toContain("expected_etag=etag-note.md-2");
  });

  it("rejects drive.upload when workspaceId no longer matches the active workspace", async () => {
    const t = setup();
    t.host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        {
          id: "ws_a",
          group_id: "grp_a",
          name: "Acme",
          kind: "team",
          org_id: "org_a",
          org_name: "Acme",
        },
        {
          id: "ws_b",
          group_id: "grp_b",
          name: "Beta",
          kind: "team",
          org_id: "org_b",
          org_name: "Beta",
        },
      ],
    });
    for (const id of ["ws_a", "ws_b"]) {
      t.host.api.on("GET", `/v1/comma/workspaces/${id}/skills`, { data: [] });
    }
    for (const grp of ["grp_a", "grp_b"]) {
      t.host.api.on("GET", `/v1/comma/groups/${grp}/system-files`, {
        files: [],
        next_cursor: null,
      });
      t.host.api.on("GET", `/v1/comma/groups/${grp}/system-files/instructions`, {
        content: "",
      });
      t.host.api.on("GET", `/v1/comma/groups/${grp}/drive/tree`, {
        writable: true,
        entries: [],
      });
      t.host.api.on("PUT", `/v1/comma/groups/${grp}/drive/file`, {
        path: "secret.txt",
        size: 1,
        etag: "e1",
        modified_at: 1,
      });
    }
    await t.settle();
    await t.client.call("workspace.select", { workspace: "ws_b" });
    await t.settle();

    await expect(
      t.client.call("drive.upload", {
        space: HOSTED_SPACE,
        workspaceId: "ws_a",
        files: [{ bytes: new Uint8Array([9]), name: "secret.txt" }],
      })
    ).rejects.toMatchObject({ code: "cancelled" });
    await t.settle();
    expect(t.value().transfers).toEqual([]);
    expect(
      t.host.api.requests.some(
        (r) => r.method === "PUT" && r.path.includes("/drive/file")
      )
    ).toBe(false);
  });

  it("paginates hosted Drive tree listings across next_cursor pages", async () => {
    const t = setup();
    t.host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        {
          id: "ws_team",
          group_id: "grp_team",
          name: "Acme",
          kind: "team",
          org_id: "org_acme",
          org_name: "Acme",
        },
      ],
    });
    t.host.api.on("GET", "/v1/comma/workspaces/ws_team/skills", { data: [] });
    t.host.api.on("GET", "/v1/comma/groups/grp_team/system-files", {
      files: [],
      next_cursor: null,
    });
    t.host.api.on("GET", "/v1/comma/groups/grp_team/system-files/instructions", {
      content: "",
    });
    t.host.api.on("GET", "/v1/comma/groups/grp_team/drive/tree", (req) => {
      const query = new URLSearchParams(req.path.split("?")[1] ?? "");
      const cursor = query.get("cursor");
      if (!cursor) {
        return json(200, {
          writable: true,
          truncated: true,
          next_cursor: "a.txt",
          entries: [
            {
              path: "a.txt",
              name: "a.txt",
              kind: "file",
              size: 1,
              modified_at: 1,
              etag: "e1",
            },
          ],
        });
      }
      return json(200, {
        writable: true,
        truncated: false,
        next_cursor: null,
        entries: [
          {
            path: "z.txt",
            name: "z.txt",
            kind: "file",
            size: 2,
            modified_at: 2,
            etag: "e2",
          },
        ],
      });
    });

    await t.settle();
    const orgFiles = t.value().files.filter((f) => f.spaceId === HOSTED_SPACE);
    expect(orgFiles.map((f) => f.name)).toEqual(["a.txt", "z.txt"]);
    const orgSpace = t.value().spaces.find((s) => s.id === HOSTED_SPACE);
    expect(orgSpace?.workspaceId).toBe("ws_team");
    expect(orgSpace?.truncated).toBeUndefined();
  });

  it("refuses hosted byte uploads on read-only hosted Drive spaces", async () => {
    const t = setup({ web: true });
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", {
      entries: [],
    });
    await t.settle();
    expect(
      await t.client.call("drive.upload", {
        space: HOSTED_SPACE,
        files: [{ bytes: new Uint8Array([1]), name: "blocked.txt" }],
      })
    ).toEqual({ uploaded: 0, failed: 1 });
    await t.settle();
    expect(t.rows()).toEqual([["upload", "blocked.txt", "error"]]);
    expect(
      t.host.api.requests.some(
        (r) => r.method === "PUT" && r.path.includes("/drive/file")
      )
    ).toBe(false);
  });

  it("cancels queued hosted uploads on Team A -> Team B switch so bytes never upload to Team B", async () => {
    const t = setup();
    t.host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        {
          id: "ws_a",
          group_id: "grp_a",
          name: "Acme",
          kind: "team",
          org_id: "org_a",
          org_name: "Acme",
        },
        {
          id: "ws_b",
          group_id: "grp_b",
          name: "Beta",
          kind: "team",
          org_id: "org_b",
          org_name: "Beta",
        },
      ],
    });
    for (const id of ["ws_a", "ws_b"]) {
      t.host.api.on("GET", `/v1/comma/workspaces/${id}/skills`, { data: [] });
    }
    for (const grp of ["grp_a", "grp_b"]) {
      t.host.api.on("GET", `/v1/comma/groups/${grp}/system-files`, {
        files: [],
        next_cursor: null,
      });
      t.host.api.on("GET", `/v1/comma/groups/${grp}/system-files/instructions`, {
        content: "",
      });
      t.host.api.on("GET", `/v1/comma/groups/${grp}/drive/tree`, {
        writable: true,
        entries: [],
      });
      t.host.api.on("PUT", `/v1/comma/groups/${grp}/drive/file`, {
        path: "x",
        size: 1,
        etag: "e",
        modified_at: 1,
      });
    }
    const releaseA1 = t.host.api.hold("PUT", "/v1/comma/groups/grp_a/drive/file");
    const releaseA2 = t.host.api.hold("PUT", "/v1/comma/groups/grp_a/drive/file");

    await t.settle();
    const uploadPromise = t.client.call("drive.upload", {
      space: HOSTED_SPACE,
      files: [
        { bytes: new Uint8Array([1]), name: "u1.bin" },
        { bytes: new Uint8Array([2]), name: "u2.bin" },
        { bytes: new Uint8Array([3]), name: "u3.bin" },
      ],
    });
    await t.settle();

    // Switch to Team B while u3.bin is still queued behind the 2 permits.
    await t.client.call("workspace.select", { workspace: "ws_b" });
    await t.settle();
    releaseA1();
    releaseA2();
    const result = (await uploadPromise) as { uploaded: number; failed: number };
    expect(result.failed).toBeGreaterThanOrEqual(1);
    expect(
      t.host.api.requests.some(
        (r) =>
          r.method === "PUT" && r.path.startsWith("/v1/comma/groups/grp_b/drive/file")
      )
    ).toBe(false);
  });

  it("drops another account's transfers", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1)]);
    t.drive.staged.set("r1", new Uint8Array([1]));
    t.drive.refuse.add("importStaged");
    await t.settle();
    await t.client.call("drive.upload", {
      space: "drive",
      files: [{ ref: "r1", name: "a.txt" }],
    });
    await t.settle();
    expect(t.value().transfers).toHaveLength(1);
    t.core.observeSession(signedIn("u2"));
    await t.settle();
    expect(t.value().transfers).toEqual([]);
    expect(t.drive.staged.size).toBe(0);
  });
});

describe("DriveTransfers retained retry byte budget", () => {
  it("evicts oldest failed hosted upload buffers when retained bytes exceed the cap", async () => {
    const { Effect } = await import("effect");
    const { CoreError } = await import("@comma/core-kernel");
    const { DriveTransfers } = await import("../src/drive/transfers");
    let fail = true;
    const uploaded: string[] = [];
    const transfers = new DriveTransfers({
      nodeFile: () => undefined,
      file: () => undefined,
      hostedGroup: () => "group_team",
      read: () => Effect.fail(new CoreError("not_found", "unused")),
      writable: () => Effect.void,
      run: () => Effect.fail(new CoreError("unavailable", "unused")),
      node: undefined,
      useNode: () => false,
      desktop: undefined,
      changed: () => {},
      uploadHosted: (_groupId, _space, path) => {
        if (fail) return Effect.fail(new CoreError("failed", "offline"));
        uploaded.push(path);
        return Effect.void;
      },
      imported: () => {},
      importedHosted: () => {},
      fork: () => {},
      maxRetainedUploadBytes: 100,
    });

    // Three 40-byte failures exceed the 100-byte budget; oldest (a.bin) must be evicted.
    for (const name of ["a.bin", "b.bin", "c.bin"]) {
      await Effect.runPromise(
        transfers.upload("comma-drive", undefined, [
          { bytes: new Uint8Array(40), name },
        ])
      );
    }

    const rowFor = (name: string) =>
      transfers.rows.find((row) => row.fileName === name)!;
    expect(rowFor("a.bin").status).toBe("error");
    expect(rowFor("b.bin").status).toBe("error");
    expect(rowFor("c.bin").status).toBe("error");

    fail = false;
    await expect(
      Effect.runPromise(transfers.retry(rowFor("a.bin").id))
    ).rejects.toThrow("no longer kept");

    await Effect.runPromise(transfers.retry(rowFor("b.bin").id));
    await Effect.runPromise(transfers.retry(rowFor("c.bin").id));
    expect(uploaded).toEqual(["b.bin", "c.bin"]);
  });
});

/** Parses central directory entry paths from a Store-mode ZIP buffer. */
function readZipEntryPaths(zip: Uint8Array): string[] {
  const view = new DataView(zip.buffer, zip.byteOffset, zip.byteLength);
  const decoder = new TextDecoder();
  const paths: string[] = [];
  let offset = 0;
  while (offset + 30 <= zip.byteLength && view.getUint32(offset, true) === 0x04034b50) {
    const nameLen = view.getUint16(offset + 26, true);
    const extraLen = view.getUint16(offset + 28, true);
    const dataLen = view.getUint32(offset + 18, true);
    const nameStart = offset + 30;
    paths.push(decoder.decode(zip.subarray(nameStart, nameStart + nameLen)));
    offset = nameStart + nameLen + extraLen + dataLen;
  }
  return paths;
}

describe("Drive batch folder downloads", () => {
  it("downloads a single selected folder into a matching folder tree in Downloads", async () => {
    const t = setup();
    t.drive.put("drive", [
      file("Family iOS Oct 2026 (2)/home.png", 1, { size: 2 }),
      file("Family iOS Oct 2026 (2)/settings/profile.png", 2, { size: 3 }),
      file("other.txt", 3, { size: 1 }),
    ]);
    t.drive.contents.set(
      "drive/Family iOS Oct 2026 (2)/home.png",
      new Uint8Array([1, 2])
    );
    t.drive.contents.set(
      "drive/Family iOS Oct 2026 (2)/settings/profile.png",
      new Uint8Array([3, 4, 5])
    );
    await t.settle();

    const result = await t.client.call("drive.downloadBatch", {
      files: [t.id("home.png"), t.id("profile.png")],
      rootFolderName: "Drive",
    });

    expect(result).toEqual({
      saved: 2,
      failed: 0,
      folder: {
        downloadRef: "download-dir:Family iOS Oct 2026 (2)",
        folderName: "Family iOS Oct 2026 (2)",
      },
    });
    expect(t.desktop.allocatedDirs).toEqual(["Family iOS Oct 2026 (2)"]);
    expect(t.drive.downloaded).toEqual([
      {
        fileName: "home.png",
        content: new Uint8Array([1, 2]),
        relativeDir: "Family iOS Oct 2026 (2)",
      },
      {
        fileName: "profile.png",
        content: new Uint8Array([3, 4, 5]),
        relativeDir: "Family iOS Oct 2026 (2)/settings",
      },
    ]);
  });

  it("groups multi-folder and loose selections under one root folder and retries into it", async () => {
    const t = setup();
    t.drive.put("drive", [
      file("Family/a.png", 1, { size: 1 }),
      file("Luma/sub/b.png", 2, { size: 1 }),
      file("新录音.m4a", 3, { size: 1 }),
    ]);
    await t.settle();

    const first = await t.client.call("drive.downloadBatch", {
      files: [t.id("a.png"), t.id("b.png"), t.id("新录音.m4a")],
      rootFolderName: "My Drive",
    });
    expect(first).toEqual({
      saved: 3,
      failed: 0,
      folder: {
        downloadRef: "download-dir:My Drive",
        folderName: "My Drive",
      },
    });
    expect(
      t.drive.downloaded.map(({ fileName, relativeDir }) => ({ fileName, relativeDir }))
    ).toEqual([
      { fileName: "a.png", relativeDir: "My Drive/Family" },
      { fileName: "b.png", relativeDir: "My Drive/Luma/sub" },
      { fileName: "新录音.m4a", relativeDir: "My Drive" },
    ]);

    // A second download of the same selection allocates a unique collision-suffixed folder,
    // and a failed file retried later lands inside that same folder.
    t.drive.refuse.add("saveDownload");
    const failedBatch = await t.client.call("drive.downloadBatch", {
      files: [t.id("a.png")],
      rootFolderName: "My Drive",
    });
    expect(failedBatch).toEqual({ saved: 0, failed: 1 });
    await t.settle();

    t.drive.refuse.delete("saveDownload");
    const failedRow = t.value().transfers.find((row) => row.status === "error")!;
    await t.client.call("drive.retryTransfer", { transfer: failedRow.id });
    expect(t.drive.downloaded.at(-1)).toMatchObject({
      fileName: "a.png",
      relativeDir: "Family",
    });
  });

  it("packs web batch downloads into a single UTF-8 .zip archive preserving folders", async () => {
    const t = setup({ web: true });
    t.host.api.on("GET", `/v1/comma/groups/grp_w1/system-files`, (request) =>
      json(
        200,
        request.path.includes("memory")
          ? {
              files: [
                { path: "/memory/index.md", size: 4, hash: "h1", modified_at: 10 },
                {
                  path: "/memory/notes/会议记录.md",
                  size: 6,
                  hash: "h2",
                  modified_at: 11,
                },
              ],
              next_cursor: null,
            }
          : { files: [], next_cursor: null }
      )
    );
    t.host.api.on("GET", `/v1/comma/groups/grp_w1/system-files/content`, (request) => {
      const path = new URL(request.path, "http://test").searchParams.get("path");
      return json(200, {
        path,
        content: path?.includes("会议记录") ? "你好" : "note",
        size: 4,
        hash: "h1",
      });
    });
    await t.client.call("drive.refresh", {});
    await t.settle();

    const result = (await t.client.call("drive.downloadBatch", {
      files: [t.id("index.md"), t.id("会议记录.md")],
      rootFolderName: "System Files",
    })) as DriveBatchDownloaded;
    expect(result.saved).toBe(2);
    expect(result.failed).toBe(0);
    expect(result.archive?.fileName).toBe("memory.zip");
    expect(readZipEntryPaths(result.archive!.bytes)).toEqual([
      "memory/index.md",
      "memory/notes/会议记录.md",
    ]);
  });
});
