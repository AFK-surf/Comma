import { CoreClient } from "@comma/core-kernel/client";
import { HostError } from "@comma/core-kernel";
import { Effect } from "effect";
import { describe, expect, it, vi } from "vitest";
import type { FileSource } from "../src/contract.ts";
import { FILE_READ_TIMEOUT_MS } from "../src/files.ts";
import {
  MEDIA_TOO_LARGE_ERROR,
  type ApiResponse,
  type MediaReadRequest,
} from "../src/host.ts";
import { mediaFetch } from "../src/hosts/node.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";
import { FakeDesktop } from "../src/testing/fake-desktop.ts";

const attachmentPath =
  "/v1/comma/groups/g%201/conversations/c/messages/m/attachments/2";
const blobPath = "/v1/comma/groups/g%201/agents/a/resources";
const filesPath = "/v1/comma/groups/g%201/files";
const uploaded: FileSource = {
  source: "group-file",
  group: "g 1",
  path: "/uploads/AAAAAAAAAAAAAAAAAAAAAA-clip.mp4",
};
const uploadPath = "/v1/comma/groups/g%201/uploads/AAAAAAAAAAAAAAAAAAAAAA-clip.mp4";
const blobRef = {
  hash: "a".repeat(64),
  kind: "blob" as const,
  size: 3,
  uuid: "b".repeat(32),
};

const bytes = (body: Uint8Array, type?: string): ApiResponse => ({
  status: 200,
  headers: type ? [["content-type", type]] : [],
  body,
});

function setup() {
  const host = new FakeHost();
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  const read = async (source: FileSource, ms = 100, signal?: AbortSignal) => {
    const asked = client.call("files.read", source, undefined, signal).then(
      (value) => ({ value }),
      (error: { code: string; status?: number }) => ({ error })
    );
    await host.time!.pass(ms);
    return asked;
  };
  return { core, client, time: host.time!, api: host.api, read };
}

describe("a chat file's bytes", () => {
  it("reads a Task together's file from the Task's own folder, by its member route", async () => {
    const t = setup();
    const path = "/task/cnv1_1/uploads/msg1_2-brief.pdf";
    t.api.on("GET", "/v1/comma/collaborations/g%201/cnv1_1/files", () =>
      bytes(new Uint8Array([9]), "application/octet-stream")
    );
    const read = await t.read({ source: "group-file", group: "g 1", path });
    expect(read).toMatchObject({ value: { bytes: new Uint8Array([9]) } });
    const [asked] = t.api.seen("GET", "/v1/comma/collaborations/g%201/cnv1_1/files");
    expect(new URLSearchParams(asked!.path.split("?")[1]).get("path")).toBe(path);
  });

  it("reads a message's attachment, an agent's blob, an uploaded image or the person's avatar, with the type the server gave", async () => {
    const t = setup();
    t.api.on("GET", attachmentPath, () =>
      bytes(new Uint8Array([1, 2, 3]), "video/mp4")
    );
    t.api.on("POST", blobPath, () => bytes(new Uint8Array([4, 5, 6]), "image/png"));
    t.api.on("GET", filesPath, () => bytes(new Uint8Array([7])));

    expect(
      await t.read({
        source: "attachment",
        group: "g 1",
        conversation: "c",
        message: "m",
        index: 2,
      })
    ).toEqual({ value: { bytes: new Uint8Array([1, 2, 3]), type: "video/mp4" } });
    expect(
      await t.read({ source: "agent-blob", group: "g 1", agent: "a", blobRef })
    ).toEqual({ value: { bytes: new Uint8Array([4, 5, 6]), type: "image/png" } });
    const path = "/uploads/AAAAAAAAAAAAAAAAAAAAAA-chart.png";
    expect(await t.read({ source: "group-file", group: "g 1", path })).toEqual({
      value: { bytes: new Uint8Array([7]), type: "" },
    });

    const [blobRequest] = t.api.seen("POST", blobPath);
    expect(blobRequest!.body).toEqual({ ref: blobRef });
    expect(blobRequest!.headers).toContainEqual(["content-type", "application/json"]);
    expect(t.api.requests.at(-1)!.path).toBe(
      `${filesPath}?${new URLSearchParams({ path })}`
    );

    t.api.on("GET", "/v1/comma/me/avatar/rev%201", () =>
      bytes(new Uint8Array([8]), "image/webp")
    );
    expect(await t.read({ source: "avatar", revision: "rev 1" })).toEqual({
      value: { bytes: new Uint8Array([8]), type: "image/webp" },
    });
  });

  it("reads a Team Workspace's org and admin icons at URLs of their revision", async () => {
    // The org-icon answer is cached for a day (`cache-control: private, max-age=86400`): an icon changed back is read
    // anew only when its URL changes with its revision, not from the HTTP cache of the one before.
    const t = setup();
    const icon = "/v1/comma/workspaces/ws%20team/org-icon";
    const teamIcon = "/v1/comma/workspaces/ws%20team/team-admin/icon";
    t.api.on("GET", icon, (req) => {
      const v = new URLSearchParams(req.path.split("?")[1]).get("v");
      return bytes(new Uint8Array([v === "def" ? 9 : 5]), "image/png");
    });
    t.api.on("GET", teamIcon, () => bytes(new Uint8Array([7]), "image/png"));
    expect(
      await t.read({ source: "org-icon", workspace: "ws team", revision: "abc" })
    ).toEqual({ value: { bytes: new Uint8Array([5]), type: "image/png" } });
    expect(
      await t.read({ source: "org-icon", workspace: "ws team", revision: "def" })
    ).toEqual({ value: { bytes: new Uint8Array([9]), type: "image/png" } });
    expect(t.api.seen("GET", icon).map((r) => r.path)).toEqual([
      `${icon}?v=abc`,
      `${icon}?v=def`,
    ]);
    expect(
      await t.read({ source: "team-icon", workspace: "ws team", revision: "rev 1" })
    ).toEqual({ value: { bytes: new Uint8Array([7]), type: "image/png" } });
    expect(t.api.requests.at(-1)!.path).toBe(`${teamIcon}?v=rev%201`);
  });

  it("asks for nothing it has no source for: a workspace path that is no uploaded image", async () => {
    const t = setup();
    expect(
      await t.read({ source: "group-file", group: "g 1", path: "/etc/passwd" })
    ).toMatchObject({ error: { code: "invalid_params" } });
    expect(t.api.requests).toHaveLength(0);
  });

  it("fails as the server refused it, with no answer from the network, or over 10 MB", async () => {
    const t = setup();
    const source: FileSource = {
      source: "attachment",
      group: "g 1",
      conversation: "c",
      message: "m",
      index: 2,
    };
    t.api.on("GET", attachmentPath, json(404, { error: "attachment_not_found" }));
    expect(await t.read(source)).toMatchObject({
      error: { code: "attachment_not_found", status: 404 },
    });
    t.api.on("GET", attachmentPath, offline());
    expect(await t.read(source)).toMatchObject({ error: { code: "network" } });
    t.api.on("GET", attachmentPath, () => bytes(new Uint8Array(10_000_001)));
    expect(await t.read(source)).toMatchObject({ error: { code: "too_large" } });
    // Each failure was one request: nothing is read again until the person asks.
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(3);
  });

  it("asks an attachment for no more than its bound, and fails a larger one from the size it names", async () => {
    const t = setup();
    t.api.on("GET", attachmentPath, () => ({
      status: 206,
      headers: [
        ["content-type", "application/pdf"],
        ["content-range", "bytes 0-0/40000000"],
      ],
      body: new Uint8Array(1),
    }));
    expect(await t.read(savedAttachment)).toMatchObject({
      error: { code: "too_large" },
    });
    expect(t.api.seen("GET", attachmentPath)[0]?.headers).toContainEqual([
      "range",
      "bytes=0-10000000",
    ]);
  });

  it("gives a read up after 10 minutes", async () => {
    const t = setup();
    t.api.on("GET", attachmentPath, () => bytes(new Uint8Array([1])));
    const release = t.api.hold("GET", attachmentPath);
    let settled: unknown;
    void t
      .read(
        {
          source: "attachment",
          group: "g 1",
          conversation: "c",
          message: "m",
          index: 2,
        },
        0
      )
      .then((answer) => (settled = answer));
    await t.time.pass(FILE_READ_TIMEOUT_MS - 1_000, 10_000);
    expect(settled).toBeUndefined();
    await t.time.pass(2_000, 1_000);
    expect(settled).toMatchObject({ error: { code: "timeout" } });
    release();
  });

  it("stops its request when the UI lets the read go", async () => {
    const t = setup();
    let request: AbortSignal | undefined;
    t.api.on("GET", attachmentPath, (_request, signal) => {
      request = signal;
      return new Promise<never>(() => undefined);
    });
    const controller = new AbortController();
    const asked = t.read(
      { source: "attachment", group: "g 1", conversation: "c", message: "m", index: 2 },
      100,
      controller.signal
    );
    await t.time.pass(100);
    expect(request?.aborted).toBe(false);
    controller.abort();
    await t.time.pass(100);
    expect(await asked).toMatchObject({ error: { code: "cancelled" } });
    expect(request?.aborted).toBe(true);
  });

  it("reads valid ui-cas-media paths and rejects unsafe or non-CAS paths", async () => {
    const t = setup();
    const validPath =
      "/v1/comma/cas/ui/v1.0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.png.1799000000.sig_abc";
    t.api.on("GET", validPath, () =>
      bytes(new Uint8Array([0x89, 0x50, 0x4e, 0x47]), "image/png")
    );
    const ok = await t.read({ source: "ui-cas-media", path: validPath });
    expect(ok).toMatchObject({ value: { type: "image/png" } });

    for (const badPath of [
      "/v1/comma/cas/ui/",
      "/v1/comma/cas/ui/../secret",
      "/v1/comma/cas/ui/a.png?token=1",
      "/v1/comma/cas/ui/a.png#frag",
      "/v1/comma/cas/ui/a\\b.png",
      "/v1/comma/cas/ui/a b.png",
      "/v1/other/path.png",
    ]) {
      const res = await t.read({ source: "ui-cas-media", path: badPath });
      expect(res).toMatchObject({ error: { code: "invalid_params" } });
    }
  });
});

describe("a span of a chat file", () => {
  const span = async (
    source: FileSource,
    offset: number,
    length: number,
    answer: (t: ReturnType<typeof setup>) => void
  ) => {
    const t = setup();
    answer(t);
    const asked = t.client.call("files.readRange", { source, offset, length }).then(
      (value) => ({ value }),
      (error: { code: string }) => ({ error })
    );
    await t.time.pass(100);
    return { seen: t.api, result: await asked };
  };

  it("asks an attachment for just the span, and learns the file's size from the answer", async () => {
    const { seen, result } = await span(savedAttachment, 4, 3, (t) =>
      t.api.on("GET", attachmentPath, () => ({
        status: 206,
        headers: [
          ["content-type", "text/plain"],
          ["content-range", "bytes 4-6/12000000"],
        ],
        body: new Uint8Array([5, 6, 7]),
      }))
    );
    expect(result).toEqual({
      value: { bytes: new Uint8Array([5, 6, 7]), type: "text/plain", size: 12_000_000 },
    });
    expect(seen.seen("GET", attachmentPath)[0]?.headers).toContainEqual([
      "range",
      "bytes=4-6",
    ]);
  });

  it("asks an uploaded file other than an image for just the span, at its own path", async () => {
    const { seen, result } = await span(uploaded, 4, 3, (t) =>
      t.api.on("GET", uploadPath, () => ({
        status: 206,
        headers: [
          ["content-type", "video/mp4"],
          ["content-range", "bytes 4-6/40000000"],
        ],
        body: new Uint8Array([5, 6, 7]),
      }))
    );
    expect(result).toEqual({
      value: { bytes: new Uint8Array([5, 6, 7]), type: "video/mp4", size: 40_000_000 },
    });
    expect(seen.seen("GET", uploadPath)[0]?.headers).toContainEqual([
      "range",
      "bytes=4-6",
    ]);
  });

  it("cuts the span from a whole answer, and is empty past the end", async () => {
    const blob: FileSource = {
      source: "agent-blob",
      group: "g 1",
      agent: "a",
      blobRef,
    };
    const whole = await span(blob, 1, 5, (t) =>
      t.api.on("POST", blobPath, () => bytes(new Uint8Array([1, 2, 3]), "text/csv"))
    );
    expect(whole.result).toEqual({
      value: { bytes: new Uint8Array([2, 3]), type: "text/csv", size: 3 },
    });

    const past = await span(savedAttachment, 9, 4, (t) =>
      t.api.on("GET", attachmentPath, json(416, { error: "range_not_satisfiable" }))
    );
    expect(past.result).toEqual({
      value: { bytes: new Uint8Array(), type: "", size: 9 },
    });
  });
});

function saving({ desktop = true } = {}) {
  const host = new FakeHost();
  const fake = new FakeDesktop();
  if (desktop) host.desktop = fake;
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  host.api.on(
    "POST",
    `${attachmentPath}/media`,
    json(200, {
      url: "https://blobs.example.test/b/clip?X-Amz-Signature=s",
      expires_at: 4_102_444_800,
    })
  );
  const save = async (source: FileSource, name = "clip.mp4") => {
    const asked = client.call("files.save", { source, name }).then(
      (value) => ({ value }),
      (error: { code: string; status?: number }) => ({ error })
    );
    await host.time!.pass(100);
    return asked;
  };
  return { desktop: fake, api: host.api, save };
}

const savedAttachment: FileSource = {
  source: "attachment",
  group: "g 1",
  conversation: "c",
  message: "m",
  index: 2,
};

describe("a chat file a browser downloads itself", () => {
  const link = async (source: FileSource, { desktop = false } = {}) => {
    const host = new FakeHost();
    if (desktop) host.desktop = new FakeDesktop();
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn());
    host.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/clip?X-Amz-Signature=t1",
        expires_at: 4_102_444_800,
      })
    );
    host.api.on(
      "POST",
      `${uploadPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/upload?X-Amz-Signature=t2",
        expires_at: 4_102_444_800,
      })
    );
    const asked = client.call("files.link", source).then(
      (value) => ({ value }),
      (error: { code: string }) => ({ error })
    );
    await host.time!.pass(100);
    return { api: host.api, result: await asked };
  };

  it("is a message attachment's media URL, which the blob store signed", async () => {
    const { api, result } = await link(savedAttachment);
    expect(result).toEqual({
      value: { url: "https://blobs.example.test/b/clip?X-Amz-Signature=t1" },
    });
    expect(api.seen("POST", `${attachmentPath}/media`)).toHaveLength(1);
  });

  it("is an uploaded file's media URL too", async () => {
    const { api, result } = await link(uploaded);
    expect(result).toEqual({
      value: { url: "https://blobs.example.test/b/upload?X-Amz-Signature=t2" },
    });
    expect(api.seen("POST", `${uploadPath}/media`)).toHaveLength(1);
  });

  it("is unsupported on the desktop, which saves through Main, and for other sources", async () => {
    expect((await link(savedAttachment, { desktop: true })).result).toEqual({
      error: expect.objectContaining({ code: "unsupported" }),
    });
    expect(
      (await link({ source: "agent-blob", group: "g 1", agent: "a", blobRef })).result
    ).toEqual({ error: expect.objectContaining({ code: "unsupported" }) });
  });
});

describe("a chat file saved into Downloads", () => {
  it("is written by Main as it arrives from the attachment's media URL, never read by the core or the API", async () => {
    const t = saving();
    expect(await t.save(savedAttachment)).toEqual({
      value: { downloadRef: "download:clip.mp4", fileName: "clip.mp4" },
    });
    expect(t.desktop.streamedSaves).toEqual([
      {
        url: "https://blobs.example.test/b/clip?X-Amz-Signature=s",
        fileName: "clip.mp4",
      },
    ]);
    expect(t.api.requests.filter((request) => request.path === attachmentPath)).toEqual(
      []
    );
  });

  it("reads any other file through the API under the session", async () => {
    const t = saving();
    await t.save({ source: "avatar", revision: "rev 1" }, "me.png");
    expect(t.desktop.streamedSaves).toEqual([
      {
        path: "/v1/comma/me/avatar/rev%201",
        fileName: "me.png",
        lease: expect.objectContaining({ sessionId: "session-user-1" }),
      },
    ]);
  });

  it("fails as the server refused it", async () => {
    const t = saving();
    t.desktop.saveStreamed = () => ({ status: 404, code: "not_found" });
    expect(await t.save(savedAttachment)).toEqual({
      error: expect.objectContaining({ code: "not_found", status: 404 }),
    });
  });

  it("is unsupported without Downloads, and only for a file read with a GET", async () => {
    expect(await saving({ desktop: false }).save(savedAttachment)).toEqual({
      error: expect.objectContaining({ code: "unsupported" }),
    });
    const t = saving();
    expect(
      await t.save({ source: "agent-blob", group: "g 1", agent: "a", blobRef })
    ).toEqual({ error: expect.objectContaining({ code: "invalid_params" }) });
    expect(t.desktop.streamedSaves).toEqual([]);
  });
});

function setupDirect(
  onMedia: (request: MediaReadRequest) => Effect.Effect<ApiResponse, HostError>
) {
  const host = new FakeHost();
  const seenMedia: MediaReadRequest[] = [];
  host.readMediaUrl = (request) => {
    seenMedia.push(request);
    return onMedia(request);
  };
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  const read = async (source: FileSource, ms = 100, signal?: AbortSignal) => {
    const asked = client.call("files.read", source, undefined, signal).then(
      (value) => ({ value }),
      (error: { code: string; status?: number }) => ({ error })
    );
    await host.time!.pass(ms);
    return asked;
  };
  const readRange = async (
    source: FileSource,
    offset: number,
    length: number,
    ms = 100,
    signal?: AbortSignal
  ) => {
    const asked = client
      .call("files.readRange", { source, offset, length }, undefined, signal)
      .then(
        (value) => ({ value }),
        (error: { code: string; status?: number }) => ({ error })
      );
    await host.time!.pass(ms);
    return asked;
  };
  return { api: host.api, client, time: host.time!, seenMedia, read, readRange };
}

describe("reading attachments directly from signed media URLs", () => {
  it("streams attachment bytes from the signed media URL and reuses the cached URL across range reads", async () => {
    const full = new TextEncoder().encode("<html>hello world</html>");
    const t = setupDirect((req) => {
      const range = req.headers.find(([k]) => k.toLowerCase() === "range")?.[1];
      const match = range?.match(/^bytes=(\d+)-(\d+)$/);
      const start = Number(match![1]);
      const end = Math.min(Number(match![2]), full.byteLength - 1);
      return Effect.succeed({
        status: 206,
        headers: [
          ["content-type", "text/html"],
          ["content-range", `bytes ${start}-${end}/${full.byteLength}`],
        ],
        body: full.subarray(start, end + 1),
      });
    });
    const expiresAt = Math.floor(t.time.now() / 1000) + 600;
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/page.html?sig=1",
        expires_at: expiresAt,
      })
    );

    const first = await t.readRange(savedAttachment, 0, 6);
    const second = await t.readRange(savedAttachment, 6, 100);
    expect(first).toEqual({
      value: {
        bytes: full.subarray(0, 6),
        type: "text/html",
        size: full.byteLength,
      },
    });
    expect(second).toEqual({
      value: {
        bytes: full.subarray(6),
        type: "text/html",
        size: full.byteLength,
      },
    });
    // Only one /media mint, zero GET requests to the Comma API proxy.
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(1);
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(0);
    expect(t.seenMedia).toHaveLength(2);
    expect(t.seenMedia[0]!.url).toBe("https://blobs.example.test/b/page.html?sig=1");
  });

  it("re-mints a cached signed media URL once it enters the refresh window", async () => {
    let mints = 0;
    const t = setupDirect(() =>
      Effect.succeed({
        status: 200,
        headers: [["content-type", "image/png"]],
        body: new Uint8Array([1, 2, 3]),
      })
    );
    t.api.on("POST", `${attachmentPath}/media`, () => {
      mints += 1;
      return json(200, {
        url: `https://blobs.example.test/b/img.png?sig=${mints}`,
        expires_at: Math.floor(t.time.now() / 1000) + 120,
      });
    });

    await t.read(savedAttachment);
    await t.time.pass(65_000);
    await t.read(savedAttachment);
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(2);
    expect(t.seenMedia.map((r) => r.url)).toEqual([
      "https://blobs.example.test/b/img.png?sig=1",
      "https://blobs.example.test/b/img.png?sig=2",
    ]);
  });

  it("evicts and falls back to the Comma API when the signed media URL refuses or fails", async () => {
    const t = setupDirect(() =>
      Effect.succeed({
        status: 403,
        headers: [],
        body: new Uint8Array(),
      })
    );
    const expiresAt = Math.floor(t.time.now() / 1000) + 600;
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/expired?sig=old",
        expires_at: expiresAt,
      })
    );
    t.api.on("GET", attachmentPath, () =>
      bytes(new Uint8Array([7, 8, 9]), "image/png")
    );

    expect(await t.read(savedAttachment)).toEqual({
      value: { bytes: new Uint8Array([7, 8, 9]), type: "image/png" },
    });
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(1);

    // During the 60s cooldown, subsequent reads skip /media and go straight to the API proxy.
    expect(await t.read(savedAttachment)).toEqual({
      value: { bytes: new Uint8Array([7, 8, 9]), type: "image/png" },
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(1);
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(2);

    // After the cooldown expires, the evicted URL is minted again rather than reused.
    await t.time.pass(60_000);
    await t.read(savedAttachment);
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(2);
  });

  it("fails too_large directly without falling back to the API when signed media exceeds the limit", async () => {
    const t = setupDirect(() => Effect.fail(new HostError(MEDIA_TOO_LARGE_ERROR)));
    const expiresAt = Math.floor(t.time.now() / 1000) + 600;
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/huge?sig=1",
        expires_at: expiresAt,
      })
    );

    expect(await t.read(savedAttachment)).toEqual({
      error: expect.objectContaining({ code: "too_large" }),
    });
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(0);
  });

  it("handles 416 range past end directly on the signed media URL", async () => {
    const t = setupDirect(() =>
      Effect.succeed({ status: 416, headers: [], body: new Uint8Array() })
    );
    const expiresAt = Math.floor(t.time.now() / 1000) + 600;
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/eof?sig=1",
        expires_at: expiresAt,
      })
    );

    expect(await t.readRange(savedAttachment, 42, 10)).toEqual({
      value: { bytes: new Uint8Array(), type: "", size: 42 },
    });
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(0);
  });

  it("fails timeout directly after 10 minutes without falling back to the API", async () => {
    const t = setupDirect(() => Effect.never);
    const expiresAt = Math.floor(t.time.now() / 1000) + 600;
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/slow?sig=1",
        expires_at: expiresAt,
      })
    );

    expect(await t.read(savedAttachment, FILE_READ_TIMEOUT_MS + 100)).toEqual({
      error: expect.objectContaining({ code: "timeout" }),
    });
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(0);
  });

  it("propagates 401 from /media without falling back to the API proxy", async () => {
    const t = setupDirect(() =>
      Effect.succeed({ status: 200, headers: [], body: new Uint8Array([1]) })
    );
    t.api.on("POST", `${attachmentPath}/media`, json(401, { error: "unauthorized" }));

    expect(await t.read(savedAttachment)).toEqual({
      error: expect.objectContaining({ status: 401 }),
    });
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(0);
    expect(t.seenMedia).toHaveLength(0);
  });

  it("bounds total timeout to 10 minutes including /media mint latency", async () => {
    const t = setupDirect(() => Effect.never);
    const expiresAt = Math.floor(t.time.now() / 1000) + 1200;
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/delayed-mint?sig=1",
        expires_at: expiresAt,
      })
    );
    const releaseMint = t.api.hold("POST", `${attachmentPath}/media`);

    let settled: unknown;
    void t.read(savedAttachment, 0).then((answer) => (settled = answer));

    await t.time.pass(25_000, 5_000);
    releaseMint();
    await t.time.pass(FILE_READ_TIMEOUT_MS - 26_000, 10_000);
    expect(settled).toBeUndefined();

    // Total elapsed reaches FILE_READ_TIMEOUT_MS (600s), not 625s.
    await t.time.pass(2_000, 1_000);
    expect(settled).toMatchObject({ error: { code: "timeout" } });
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(0);
  });

  it.each([
    {
      name: "mismatched range start",
      headers: [
        ["content-type", "text/plain"],
        ["content-range", "bytes 0-2/10"],
      ] as [string, string][],
      body: new Uint8Array([1, 2, 3]),
    },
    {
      name: "wildcard total length",
      headers: [
        ["content-type", "text/plain"],
        ["content-range", "bytes 4-6/*"],
      ] as [string, string][],
      body: new Uint8Array([5, 6, 7]),
    },
    {
      name: "missing Content-Range header",
      headers: [["content-type", "text/plain"]] as [string, string][],
      body: new Uint8Array([5, 6, 7]),
    },
    {
      name: "body length mismatch",
      headers: [
        ["content-type", "text/plain"],
        ["content-range", "bytes 4-6/10"],
      ] as [string, string][],
      body: new Uint8Array([5, 6]),
    },
  ])(
    "falls back to Comma API when direct 206 has invalid Content-Range ($name)",
    async ({ headers, body }) => {
      const t = setupDirect(() => Effect.succeed({ status: 206, headers, body }));
      t.api.on(
        "POST",
        `${attachmentPath}/media`,
        json(200, {
          url: "https://blobs.example.test/b/bad-range?sig=1",
          expires_at: Math.floor(t.time.now() / 1000) + 600,
        })
      );
      t.api.on("GET", attachmentPath, () => ({
        status: 206,
        headers: [
          ["content-type", "text/plain"],
          ["content-range", "bytes 4-6/10"],
        ],
        body: new Uint8Array([14, 15, 16]),
      }));

      expect(await t.readRange(savedAttachment, 4, 3)).toEqual({
        value: {
          bytes: new Uint8Array([14, 15, 16]),
          type: "text/plain",
          size: 10,
        },
      });
      expect(t.api.seen("GET", attachmentPath)).toHaveLength(1);
    }
  );

  it("fails explicitly when the Comma API proxy itself returns an invalid 206", async () => {
    const t = setup();
    t.api.on("GET", attachmentPath, () => ({
      status: 206,
      headers: [
        ["content-type", "text/plain"],
        ["content-range", "bytes 0-2/10"],
      ],
      body: new Uint8Array([1, 2, 3]),
    }));

    const asked = t.client
      .call("files.readRange", { source: savedAttachment, offset: 4, length: 3 })
      .then(
        (value) => ({ value }),
        (error: { code: string }) => ({ error })
      );
    await t.time.pass(100);
    expect(await asked).toMatchObject({ error: { code: "invalid_response" } });
  });

  it("deduplicates concurrent /media mints for the same path", async () => {
    const t = setupDirect(() =>
      Effect.succeed({
        status: 206,
        headers: [
          ["content-type", "text/plain"],
          ["content-range", "bytes 0-2/3"],
        ],
        body: new Uint8Array([1, 2, 3]),
      })
    );
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/shared?sig=1",
        expires_at: Math.floor(t.time.now() / 1000) + 600,
      })
    );
    const releaseMint = t.api.hold("POST", `${attachmentPath}/media`);

    const first = t.readRange(savedAttachment, 0, 3, 0);
    const second = t.readRange(savedAttachment, 0, 3, 0);
    await t.time.pass(50);
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(1);

    releaseMint();
    await t.time.pass(100);
    expect(await first).toEqual({
      value: { bytes: new Uint8Array([1, 2, 3]), type: "text/plain", size: 3 },
    });
    expect(await second).toEqual({
      value: { bytes: new Uint8Array([1, 2, 3]), type: "text/plain", size: 3 },
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(1);
    expect(t.seenMedia).toHaveLength(2);
  });

  it("does not let a late failure on an old URL evict a newly refreshed URL", async () => {
    let failFirstMedia!: () => void;
    let mints = 0;
    const t = setupDirect((req) => {
      if (req.url.endsWith("sig=1")) {
        return Effect.callback<ApiResponse, HostError>((resume) => {
          failFirstMedia = () =>
            resume(Effect.fail(new HostError("late old url failure")));
        });
      }
      return Effect.succeed({
        status: 200,
        headers: [["content-type", "image/png"]],
        body: new Uint8Array([9, 9]),
      });
    });
    t.api.on("POST", `${attachmentPath}/media`, () => {
      mints += 1;
      return json(200, {
        url: `https://blobs.example.test/b/versioned?sig=${mints}`,
        expires_at: Math.floor(t.time.now() / 1000) + (mints === 1 ? 120 : 600),
      });
    });
    t.api.on("GET", attachmentPath, () => bytes(new Uint8Array([1]), "image/png"));

    // Start read 1 using sig=1 (held open in readMediaUrl).
    const first = t.read(savedAttachment, 0);
    await t.time.pass(100);
    expect(t.seenMedia.map((r) => r.url)).toEqual([
      "https://blobs.example.test/b/versioned?sig=1",
    ]);

    // Advance into refresh window so read 2 mints sig=2 and updates the cache.
    await t.time.pass(65_000);
    expect(await t.read(savedAttachment)).toEqual({
      value: { bytes: new Uint8Array([9, 9]), type: "image/png" },
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(2);

    // Now read 1 fails late on sig=1 (falls back to proxy); sig=2 must remain cached.
    failFirstMedia();
    await t.time.pass(100);
    expect(await first).toEqual({
      value: { bytes: new Uint8Array([1]), type: "image/png" },
    });

    // Next read must still reuse cached sig=2 without re-minting.
    expect(await t.read(savedAttachment)).toEqual({
      value: { bytes: new Uint8Array([9, 9]), type: "image/png" },
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(2);
    expect(t.seenMedia.map((r) => r.url)).toEqual([
      "https://blobs.example.test/b/versioned?sig=1",
      "https://blobs.example.test/b/versioned?sig=2",
      "https://blobs.example.test/b/versioned?sig=2",
    ]);
  });

  it("checks HTTP status before maxBytes in mediaFetch so large error bodies return their status", async () => {
    for (const status of [403, 503]) {
      const cancel = vi.fn(async () => undefined);
      const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue({
        status,
        headers: new Headers({ "content-length": "999999999" }),
        body: { cancel } as unknown as ReadableStream<Uint8Array>,
      } as unknown as Response);
      try {
        const result = await Effect.runPromise(
          mediaFetch({
            url: "https://blobs.example.test/b/denied?sig=1",
            headers: [],
            maxBytes: 1024,
          })
        );
        expect(result.status).toBe(status);
        expect(result.body.byteLength).toBe(0);
        expect(cancel).toHaveBeenCalledTimes(1);
      } finally {
        fetchSpy.mockRestore();
      }
    }
  });

  it("falls back to the Comma API proxy and cools down when /media mint times out before the 600s deadline", async () => {
    const t = setupDirect(() =>
      Effect.succeed({ status: 200, headers: [], body: new Uint8Array([9]) })
    );
    // Hang /media indefinitely so the API request hits its own 30s timeout while 570s remain.
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      () => new Promise<never>(() => undefined)
    );
    t.api.on("GET", attachmentPath, () =>
      bytes(new Uint8Array([4, 5, 6]), "image/png")
    );

    const first = t.read(savedAttachment, 0);
    await t.time.pass(35_000, 5_000);
    expect(await first).toEqual({
      value: { bytes: new Uint8Array([4, 5, 6]), type: "image/png" },
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(1);
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(1);

    // Within 60s cooldown, next read goes straight to API proxy without re-minting.
    expect(await t.read(savedAttachment)).toEqual({
      value: { bytes: new Uint8Array([4, 5, 6]), type: "image/png" },
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(1);
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(2);
  });

  it("reassembles segmented 206 responses in readFile and fails on premature EOF", async () => {
    const full = new Uint8Array([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
    let calls = 0;
    const t = setupDirect((req) => {
      calls += 1;
      const range = req.headers.find(([k]) => k.toLowerCase() === "range")?.[1];
      if (range === "bytes=0-10000000") {
        return Effect.succeed({
          status: 206,
          headers: [
            ["content-type", "application/octet-stream"],
            ["content-range", "bytes 0-2/10"],
          ],
          body: full.subarray(0, 3),
        });
      }
      if (range === "bytes=3-9") {
        return Effect.succeed({
          status: 206,
          headers: [
            ["content-type", "application/octet-stream"],
            ["content-range", "bytes 3-9/10"],
          ],
          body: full.subarray(3, 10),
        });
      }
      return Effect.succeed({ status: 416, headers: [], body: new Uint8Array() });
    });
    t.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/segmented?sig=1",
        expires_at: Math.floor(t.time.now() / 1000) + 600,
      })
    );

    expect(await t.read(savedAttachment)).toEqual({
      value: { bytes: full, type: "application/octet-stream" },
    });
    expect(calls).toBe(2);

    // Premature EOF (416 on continuation) must fail instead of returning a truncated file.
    const t2 = setupDirect((req) => {
      const range = req.headers.find(([k]) => k.toLowerCase() === "range")?.[1];
      if (range === "bytes=0-10000000") {
        return Effect.succeed({
          status: 206,
          headers: [
            ["content-type", "application/octet-stream"],
            ["content-range", "bytes 0-2/10"],
          ],
          body: full.subarray(0, 3),
        });
      }
      return Effect.succeed({ status: 416, headers: [], body: new Uint8Array() });
    });
    t2.api.on(
      "POST",
      `${attachmentPath}/media`,
      json(200, {
        url: "https://blobs.example.test/b/truncated?sig=1",
        expires_at: Math.floor(t2.time.now() / 1000) + 600,
      })
    );

    expect(await t2.read(savedAttachment)).toMatchObject({
      error: { code: "invalid_response" },
    });
  });

  it("keeps shared mint alive when one caller cancels, and interrupts it when all waiters cancel", async () => {
    const signals: AbortSignal[] = [];
    const resolvers: (() => void)[] = [];
    const t = setupDirect(() =>
      Effect.succeed({
        status: 206,
        headers: [
          ["content-type", "text/plain"],
          ["content-range", "bytes 0-2/3"],
        ],
        body: new Uint8Array([1, 2, 3]),
      })
    );
    t.api.on("POST", `${attachmentPath}/media`, (_req, signal) => {
      signals.push(signal);
      return new Promise<ApiResponse>((resolve) => {
        resolvers.push(() =>
          resolve(
            json(200, {
              url: `https://blobs.example.test/b/cancel-test?sig=${signals.length}`,
              expires_at: Math.floor(t.time.now() / 1000) + 600,
            })
          )
        );
      });
    });

    // Case 1: Two concurrent callers; cancel first -> second still completes on the shared mint.
    const c1 = new AbortController();
    const r1 = t.readRange(savedAttachment, 0, 3, 0, c1.signal);
    const r2 = t.readRange(savedAttachment, 0, 3, 0);
    await t.time.pass(50);
    expect(signals).toHaveLength(1);
    c1.abort();
    await t.time.pass(50);
    expect(await r1).toMatchObject({ error: { code: "cancelled" } });
    expect(signals[0]!.aborted).toBe(false);
    resolvers[0]!();
    await t.time.pass(100);
    expect(await r2).toEqual({
      value: { bytes: new Uint8Array([1, 2, 3]), type: "text/plain", size: 3 },
    });

    // Case 2: Cancel all waiters on a fresh path -> underlying /media request is aborted and cleaned up.
    const otherSource: FileSource = {
      ...savedAttachment,
      index: 9,
    };
    const otherPath = "/v1/comma/groups/g%201/conversations/c/messages/m/attachments/9";
    const otherSignals: AbortSignal[] = [];
    let otherMints = 0;
    t.api.on("POST", `${otherPath}/media`, (_req, signal) => {
      otherMints += 1;
      otherSignals.push(signal);
      if (otherMints === 1) return new Promise<never>(() => undefined);
      return json(200, {
        url: "https://blobs.example.test/b/after-cancel?sig=2",
        expires_at: Math.floor(t.time.now() / 1000) + 600,
      });
    });

    const a1 = new AbortController();
    const a2 = new AbortController();
    const p1 = t.readRange(otherSource, 0, 3, 0, a1.signal);
    const p2 = t.readRange(otherSource, 0, 3, 0, a2.signal);
    await t.time.pass(50);
    expect(otherSignals).toHaveLength(1);
    a1.abort();
    await t.time.pass(50);
    expect(otherSignals[0]!.aborted).toBe(false);
    a2.abort();
    await t.time.pass(50);
    expect(await p1).toMatchObject({ error: { code: "cancelled" } });
    expect(await p2).toMatchObject({ error: { code: "cancelled" } });
    expect(otherSignals[0]!.aborted).toBe(true);

    // Subsequent read starts a fresh mint cleanly (no stale in-flight entry).
    expect(await t.readRange(otherSource, 0, 3)).toEqual({
      value: { bytes: new Uint8Array([1, 2, 3]), type: "text/plain", size: 3 },
    });
    expect(otherMints).toBe(2);
  });
});

describe("collaborator whiteboard upload routing (P1-3)", () => {
  it("routes cross-workspace /uploads/<name> group-file reads through /v1/comma/collaborations/:group/:task/whiteboard/uploads/:name while keeping own-workspace uploads on /groups/:group/uploads/:name", async () => {
    const host = new FakeHost();
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn());
    host.api.on(
      "GET",
      "/v1/comma/workspaces",
      json(200, {
        data: [
          {
            id: "ws_mine",
            group_id: "g_mine",
            name: "Personal",
            kind: "standard",
            status: "ready",
          },
        ],
      })
    );
    host.api.on(
      "GET",
      "/v1/comma/collaborations/g_host/t_shared/whiteboard/uploads/aaaaaaaaaaaaaaaaaaaaaa-shot.png",
      {
        status: 200,
        headers: [["content-type", "image/png"]],
        body: new Uint8Array([137, 80, 78, 71]),
      }
    );
    host.api.on("GET", "/v1/comma/groups/g_mine/files", {
      status: 200,
      headers: [["content-type", "image/png"]],
      body: new Uint8Array([1, 2, 3, 4]),
    });

    // Load the active workspace so core knows g_mine is the account's own group.
    const unsub = client.subscribe(
      { topic: "workspace", prefer: "" },
      () => undefined,
      () => undefined
    );
    await host.time!.pass(50);

    const collabRead = client.call("files.read", {
      source: "group-file",
      group: "g_host",
      task: "t_shared",
      path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-shot.png",
    });
    await host.time!.pass(50);
    expect(await collabRead).toEqual({
      bytes: new Uint8Array([137, 80, 78, 71]),
      type: "image/png",
    });
    expect(
      host.api.seen(
        "GET",
        "/v1/comma/collaborations/g_host/t_shared/whiteboard/uploads/aaaaaaaaaaaaaaaaaaaaaa-shot.png"
      )
    ).toHaveLength(1);
    expect(
      host.api.seen(
        "GET",
        "/v1/comma/groups/g_host/uploads/aaaaaaaaaaaaaaaaaaaaaa-shot.png"
      )
    ).toEqual([]);

    const ownRead = client.call("files.read", {
      source: "group-file",
      group: "g_mine",
      task: "t_own",
      path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-own.png",
    });
    await host.time!.pass(50);
    expect(await ownRead).toEqual({
      bytes: new Uint8Array([1, 2, 3, 4]),
      type: "image/png",
    });
    expect(host.api.seen("GET", "/v1/comma/groups/g_mine/files")).toHaveLength(1);
    unsub();
  });

  it("mints a fresh signed media URL for each files.link call while files.readRange reuses the cache", async () => {
    const t = setupDirect(() =>
      Effect.succeed({
        status: 206,
        headers: [
          ["content-type", "video/mp4"],
          ["content-range", "bytes 0-3/8"],
        ],
        body: new Uint8Array([1, 2, 3, 4]),
      })
    );
    const expiresAt = Math.floor(t.time.now() / 1000) + 3600;
    let minted = 0;
    t.api.on("POST", `${attachmentPath}/media`, () =>
      json(200, {
        url: `https://blobs.example.test/b/video?sig=mint-${++minted}`,
        expires_at: expiresAt,
      })
    );

    // Explicit files.link calls must always mint a fresh URL (browser download retries cannot evict Core's cache).
    const firstLink = t.client.call("files.link", savedAttachment);
    const secondLink = t.client.call("files.link", savedAttachment);
    await t.time.pass(100);
    expect(await firstLink).toEqual({
      url: "https://blobs.example.test/b/video?sig=mint-1",
    });
    expect(await secondLink).toEqual({
      url: "https://blobs.example.test/b/video?sig=mint-2",
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(2);

    // Core-owned direct range reads still deduplicate and reuse cachedMediaUrl (1 mint across repeated calls).
    expect(await t.readRange(savedAttachment, 0, 4)).toEqual({
      value: {
        bytes: new Uint8Array([1, 2, 3, 4]),
        type: "video/mp4",
        size: 8,
      },
    });
    expect(await t.readRange(savedAttachment, 0, 4)).toEqual({
      value: {
        bytes: new Uint8Array([1, 2, 3, 4]),
        type: "video/mp4",
        size: 8,
      },
    });
    expect(t.api.seen("POST", `${attachmentPath}/media`)).toHaveLength(3);
    expect(t.api.seen("GET", attachmentPath)).toHaveLength(0);
  });

  it("never mints /media for collaborator whiteboard uploads (no server /media route)", async () => {
    const host = new FakeHost();
    host.readMediaUrl = () => {
      throw new Error("collaborator whiteboard uploads must not use signed media URLs");
    };
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn());
    host.api.on(
      "GET",
      "/v1/comma/workspaces",
      json(200, {
        data: [
          {
            id: "ws_mine",
            group_id: "g_mine",
            name: "Personal",
            kind: "standard",
            status: "ready",
          },
        ],
      })
    );
    const collabPath =
      "/v1/comma/collaborations/g_host/t_shared/whiteboard/uploads/aaaaaaaaaaaaaaaaaaaaaa-clip.mp4";
    host.api.on("GET", collabPath, {
      status: 200,
      headers: [["content-type", "video/mp4"]],
      body: new Uint8Array([0, 0, 0, 24]),
    });

    const unsub = client.subscribe(
      { topic: "workspace", prefer: "" },
      () => undefined,
      () => undefined
    );
    await host.time!.pass(50);

    const source: FileSource = {
      source: "group-file",
      group: "g_host",
      task: "t_shared",
      path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-clip.mp4",
    };
    const read = client.call("files.read", source);
    await host.time!.pass(50);
    expect(await read).toEqual({
      bytes: new Uint8Array([0, 0, 0, 24]),
      type: "video/mp4",
    });
    expect(host.api.seen("POST", `${collabPath}/media`)).toEqual([]);
    expect(host.api.seen("GET", collabPath)).toHaveLength(1);

    const linkCall = client.call("files.link", source).catch((err) => err);
    await host.time!.pass(50);
    expect(await linkCall).toMatchObject({ code: "unsupported" });
    expect(host.api.seen("POST", `${collabPath}/media`)).toEqual([]);
    unsub();
  });
});
