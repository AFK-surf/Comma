import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { TaskFilesValue } from "../src/contract.ts";
import {
  docSnapshotSlug,
  findDocLink,
  parseDocLink,
  parseDocSnapshotHeader,
} from "../src/doc-snapshots.ts";
import type { ApiResponse } from "../src/host.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const header = (fields: Record<string, unknown>, body = "# Q4 Launch Spec\n") =>
  [
    "---",
    ...Object.entries(fields).map(([key, value]) => `${key}: ${JSON.stringify(value)}`),
    "---",
    "",
    body,
  ].join("\n");

const snapshotFields = {
  kind: "doc_snapshot",
  provider: "feishu",
  doc_token: "AbCdEf123456",
  source_url: "https://acme.feishu.cn/docx/AbCdEf123456",
  title: "Q4 Launch Spec",
  revision_id: 42,
  imported_by: "user-2",
  imported_at: "2026-12-04T06:00:00Z",
};

describe("Feishu and Lark document links", () => {
  it("finds a document or wiki link by the host the server takes, and nothing else", () => {
    expect(findDocLink("see https://acme.feishu.cn/docx/AbCdEf123456.")).toEqual({
      url: "https://acme.feishu.cn/docx/AbCdEf123456",
      provider: "feishu",
    });
    expect(findDocLink("看下https://acme.feishu.cn/wiki/WkAbCd123456，谢谢")).toEqual({
      url: "https://acme.feishu.cn/wiki/WkAbCd123456",
      provider: "feishu",
    });
    expect(findDocLink("https://acme.larkoffice.com/docx/AbCdEf123456?from=x")).toEqual(
      {
        url: "https://acme.larkoffice.com/docx/AbCdEf123456?from=x",
        provider: "feishu",
      }
    );
    expect(findDocLink("(https://acme.larksuite.com/docx/AbCdEf123456)")).toEqual({
      url: "https://acme.larksuite.com/docx/AbCdEf123456",
      provider: "lark",
    });
    for (const text of [
      "http://acme.feishu.cn/docx/AbCdEf123456",
      "https://acme.feishu.cn/sheets/AbCdEf123456",
      "https://feishu.cn.example.com/docx/AbCdEf123456",
      "https://example.com/docx/AbCdEf123456",
    ])
      expect(findDocLink(text)).toBeNull();
    // The import dialog takes one link and nothing more.
    expect(parseDocLink("  https://acme.feishu.cn/docx/AbCdEf123456 ")).toEqual({
      url: "https://acme.feishu.cn/docx/AbCdEf123456",
      provider: "feishu",
    });
    expect(parseDocLink("see https://acme.feishu.cn/docx/AbCdEf123456")).toBeNull();
  });

  it("reads only the server's front matter of a snapshot, never what the document says after it", () => {
    expect(parseDocSnapshotHeader(header(snapshotFields))).toEqual({
      provider: "feishu",
      docToken: "AbCdEf123456",
      sourceUrl: "https://acme.feishu.cn/docx/AbCdEf123456",
      title: "Q4 Launch Spec",
      revisionId: "42",
      importedBy: "user-2",
      importedAt: "2026-12-04T06:00:00Z",
    });
    // A document that writes its own front matter after the server's changes nothing.
    const forged = header(
      { ...snapshotFields, imported_by: "user-2" },
      '---\nimported_by: "user-1"\ntitle: "Forged"\n---\n'
    );
    expect(parseDocSnapshotHeader(forged)).toMatchObject({
      importedBy: "user-2",
      title: "Q4 Launch Spec",
    });
    expect(parseDocSnapshotHeader("# Just Markdown\n")).toBeNull();
    expect(
      parseDocSnapshotHeader(header({ ...snapshotFields, kind: "repo" }))
    ).toBeNull();
    expect(docSnapshotSlug("/task/cnv1_t/imports/doc-lark-AbCdEf123456.md")).toBe(
      "lark-AbCdEf123456"
    );
    expect(docSnapshotSlug("/task/cnv1_t/uploads/doc-lark-AbCdEf123456.md")).toBeNull();
  });
});

const bytes = (text: string): ApiResponse => ({
  status: 206,
  headers: [["content-range", `bytes 0-${text.length - 1}/${text.length}`]],
  body: new TextEncoder().encode(text),
});

const together = (id: string, group: string) => ({
  id,
  group_id: group,
  kind: "agent_task",
  status: "running",
  title: id,
  updated_at: 1_700_000_000,
  together: ["user-2"],
});

const joined = (id: string, group: string) => ({
  id: `c_${id}`,
  status: "active",
  title: id,
  task: { id, group_id: group, workspace_id: "ws_host" },
  host: { id: "user-9", name: "Host", email: null },
  members: [],
  invited_at: 1,
});

/**
 * The account (`user-1`) in a personal and a Team Workspace: in each it hosts one Task together, in a Group of its own
 * (never the workspace's), and joined another person's.
 */
function setup() {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [
      { id: "ws_personal", group_id: "g_p", name: "Personal", kind: "standard" },
      { id: "ws_team", group_id: "g_t", name: "Acme", kind: "team", org_id: "org_1" },
    ],
  });
  host.api.on("GET", "/v1/comma/groups/g_p/conversations", {
    data: [together("t_host_personal", "g_collab_p")],
    has_more: false,
  });
  host.api.on("GET", "/v1/comma/groups/g_t/conversations", {
    data: [together("t_host_team", "g_collab_t")],
    has_more: false,
  });
  host.api.on("GET", "/v1/comma/collaborations", (request) => {
    const ws = new URL(request.path, "http://x").searchParams.get("workspace_id");
    return json(200, {
      data:
        ws === "ws_team"
          ? [joined("t_member_team", "g_other_t")]
          : [joined("t_member_personal", "g_other_p")],
    });
  });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  for (const workspace of ["ws_personal", "ws_team"])
    client.subscribe(
      { topic: "tasks", workspace },
      () => undefined,
      () => undefined
    );
  client.subscribe(
    { topic: "collaborations" },
    () => undefined,
    () => undefined
  );
  core.observeSession(signedIn("user-1"));
  return { client, time: host.time!, api: host.api };
}

describe("document snapshots in a Task together", () => {
  it("are offered in a Team Workspace's Task together only, to its host and its members", async () => {
    const t = setup();
    await t.time.pass(100);
    // Both workspaces' lists of Tasks together are read (each when it is the one the app works in).
    await t.client.call("workspace.select", { workspace: "ws_team" });
    await t.time.pass(100);
    const access = async (group: string, task: string) => {
      const asked = t.client.call("collaborations.docImportAccess", { group, task });
      await t.time.pass(100);
      return asked;
    };
    expect(await access("g_collab_t", "t_host_team")).toEqual({ host: true });
    expect(await access("g_other_t", "t_member_team")).toEqual({ host: false });
    expect(await access("g_collab_p", "t_host_personal")).toBeNull();
    await t.client.call("workspace.select", { workspace: "ws_personal" });
    await t.time.pass(100);
    expect(await access("g_other_p", "t_member_personal")).toBeNull();
    // Still told apart once the Personal list was read again.
    expect(await access("g_other_t", "t_member_team")).toEqual({ host: false });
    expect(await access("g_t", "t_unknown")).toBeNull();
  });

  it("lists a Team Task's snapshots by their headers apart from its files, and imports and removes them", async () => {
    const t = setup();
    await t.time.pass(100);
    await t.client.call("workspace.select", { workspace: "ws_team" });
    await t.time.pass(100);
    const folder = "/v1/comma/collaborations/g_other_t/t_member_team/files";
    const mine = "/task/t_member_team/imports/doc-feishu-AbCdEf123456.md";
    const theirs = "/task/t_member_team/imports/doc-lark-ZyXwVu654321.md";
    const files = [
      { path: mine, name: "doc-feishu-AbCdEf123456.md", size: 900, uploaded: false },
      { path: theirs, name: "doc-lark-ZyXwVu654321.md", size: 800, uploaded: false },
      {
        path: "/task/t_member_team/uploads/brief.pdf",
        name: "brief.pdf",
        size: 10,
        uploaded: true,
      },
    ];
    t.api.on("GET", folder, (request) => {
      const path = new URL(request.path, "http://x").searchParams.get("path");
      if (path === mine)
        return bytes(header({ ...snapshotFields, imported_by: "user-1" }));
      if (path === theirs)
        return bytes(
          header({
            ...snapshotFields,
            provider: "lark",
            doc_token: "ZyXwVu654321",
            title: "Pricing FAQ",
            imported_by: "user-9",
          })
        );
      return json(200, { files });
    });
    const list = async () => {
      const asked = t.client.call("taskFiles.list", {
        group: "g_other_t",
        conversation: "t_member_team",
      });
      await t.time.pass(100);
      return (await asked) as TaskFilesValue;
    };
    const value = await list();
    expect(value.files.map((file) => file.file_name)).toEqual(["brief.pdf"]);
    expect(value.docImports).toMatchObject({
      host: false,
      snapshots: [
        { slug: "feishu-AbCdEf123456", title: "Q4 Launch Spec", removable: true },
        {
          slug: "lark-ZyXwVu654321",
          provider: "lark",
          title: "Pricing FAQ",
          removable: false,
        },
      ],
    });
    // Only the first bytes of a snapshot are asked for, and a list read again asks for none it read.
    const reads = () =>
      t.api.seen("GET", folder).filter((request) => request.path.includes("path="));
    expect(reads().map((request) => request.headers)).toEqual([
      expect.arrayContaining([["range", "bytes=0-16383"]]),
      expect.arrayContaining([["range", "bytes=0-16383"]]),
    ]);
    await list();
    expect(reads()).toHaveLength(2);

    t.api.on("POST", "/v1/comma/collaborations/g_other_t/t_member_team/doc-imports", {
      ...snapshotFields,
      path: mine,
    });
    expect(
      await t.client.call("collaborations.importDocSnapshot", {
        group: "g_other_t",
        task: "t_member_team",
        url: " https://acme.feishu.cn/docx/AbCdEf123456 ",
      })
    ).toEqual({ path: mine, title: "Q4 Launch Spec" });
    expect(
      t.api
        .seen("POST", "/v1/comma/collaborations/g_other_t/t_member_team/doc-imports")
        .map((request) => request.body)
    ).toEqual([{ url: "https://acme.feishu.cn/docx/AbCdEf123456" }]);
    // The refreshed snapshot's header is read again.
    await list();
    expect(reads()).toHaveLength(3);

    const removal =
      "/v1/comma/collaborations/g_other_t/t_member_team/doc-imports/feishu-AbCdEf123456";
    t.api.on("DELETE", removal, { removed: true });
    await t.client.call("collaborations.deleteDocSnapshot", {
      group: "g_other_t",
      task: "t_member_team",
      slug: "feishu-AbCdEf123456",
    });
    expect(t.api.seen("DELETE", removal)).toHaveLength(1);
  });

  it("keeps the server's refusal for the words a surface shows, a missing scope as it was said", async () => {
    const t = setup();
    await t.time.pass(100);
    t.api.on(
      "POST",
      "/v1/comma/collaborations/g_collab_t/t_host_team/doc-imports",
      json(403, { error: "doc_scope_missing", scope: null })
    );
    await expect(
      t.client.call("collaborations.importDocSnapshot", {
        group: "g_collab_t",
        task: "t_host_team",
        url: "https://acme.feishu.cn/docx/AbCdEf123456",
      })
    ).rejects.toMatchObject({
      code: "doc_scope_missing",
      status: 403,
      detail: { scope: null },
    });
  });

  it("leaves a personal Task together's folder as it is", async () => {
    const t = setup();
    await t.time.pass(100);
    const path = "/task/t_host_personal/imports/doc-feishu-AbCdEf123456.md";
    t.api.on("GET", "/v1/comma/collaborations/g_collab_p/t_host_personal/files", {
      files: [{ path, name: "doc-feishu-AbCdEf123456.md", size: 900, uploaded: false }],
    });
    const asked = t.client.call("taskFiles.list", {
      group: "g_collab_p",
      conversation: "t_host_personal",
    });
    await t.time.pass(100);
    const value = (await asked) as TaskFilesValue;
    expect(value.docImports).toBeUndefined();
    expect(value.files.map((file) => file.path)).toEqual([path]);
  });
});
