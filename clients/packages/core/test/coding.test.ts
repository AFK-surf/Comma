import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { CodingChanges, CodingHistory } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const WS = "wsp_1";
const BASE = `/v1/comma/workspaces/${WS}/coding`;

const repoReads = (t: ReturnType<typeof setup>) =>
  t.host.api.requests.filter((r) => r.path === `${BASE}/repos?page=1`);

function setup() {
  const host = new FakeHost();
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  return { host, client };
}

/** A tool call as the station sends it: its arguments as pretty JSON. */
const toolCall = (id: string, tool: string, args: unknown, at: string) => ({
  at,
  kind: "tool_call",
  text: JSON.stringify(args, null, 2),
  tool,
  callId: id,
});

describe("coding sessions", () => {
  it("lists the account's repositories and a repository's branches, a page at a time", async () => {
    const t = setup();
    t.host.api
      .on("GET", `${BASE}/repos`, {
        repos: [
          {
            owner: "acme",
            name: "api",
            default_branch: "main",
            private: true,
            pushed_at: "2026-10-01",
          },
        ],
      })
      .on("GET", `${BASE}/repos/acme/api/branches`, {
        branches: ["main", "release/2.1"],
      });

    expect(await t.client.call("coding.repos", { workspaceId: WS })).toEqual([
      { owner: "acme", name: "api", defaultBranch: "main", private: true },
    ]);
    expect(
      await t.client.call("coding.branches", {
        workspaceId: WS,
        owner: "acme",
        name: "api",
        page: 2,
      })
    ).toEqual(["main", "release/2.1"]);
    expect(t.host.api.requests.map((r) => r.path)).toContain(
      `${BASE}/repos/acme/api/branches?page=2`
    );
  });

  it("keeps the first page of repositories and branches for the next window, shares reads, and prefetches at a measured pace", async () => {
    const t = setup();
    const pass = (ms: number) => t.host.time!.pass(ms);
    t.host.api
      .on("GET", `${BASE}/repos`, {
        repos: [{ owner: "acme", name: "api", default_branch: "main", private: true }],
      })
      .on("GET", `${BASE}/repos/acme/api/branches`, { branches: ["main", "dev"] });
    const place = { workspaceId: WS, owner: "acme", name: "api" };
    expect(await t.client.call("coding.cachedRepos", { workspaceId: WS })).toBeNull();
    expect(await t.client.call("coding.cachedBranches", place)).toBeNull();

    // Two asks meanwhile make one request.
    const release = t.host.api.hold("GET", `${BASE}/repos`);
    const first = t.client.call("coding.repos", { workspaceId: WS });
    const second = t.client.call("coding.repos", { workspaceId: WS });
    await pass(10);
    release();
    await pass(10);
    expect(await first).toEqual(await second);
    expect(repoReads(t)).toHaveLength(1);
    await t.client.call("coding.branches", place);
    expect(await t.client.call("coding.cachedRepos", { workspaceId: WS })).toEqual([
      { owner: "acme", name: "api", defaultBranch: "main", private: true },
    ]);
    expect(await t.client.call("coding.cachedBranches", place)).toEqual([
      "main",
      "dev",
    ]);

    // Read a moment ago: a prefetch asks nothing; a minute on, it does.
    await t.client.call("coding.prefetchRepos", { workspaceId: WS });
    expect(repoReads(t)).toHaveLength(1);
    await pass(61_000);
    await t.client.call("coding.prefetchRepos", { workspaceId: WS });
    expect(repoReads(t)).toHaveLength(2);
  });

  it("does not show a failed prefetch's silence as a list, and waits 30 seconds before it asks again", async () => {
    const t = setup();
    const pass = (ms: number) => t.host.time!.pass(ms);
    t.host.api.on("GET", `${BASE}/repos`, json(502, { error: "github" }));
    expect(await t.client.call("coding.prefetchRepos", { workspaceId: WS })).toBeNull();
    expect(await t.client.call("coding.cachedRepos", { workspaceId: WS })).toBeNull();
    await t.client.call("coding.prefetchRepos", { workspaceId: WS });
    expect(repoReads(t)).toHaveLength(1);
    await pass(31_000);
    await t.client.call("coding.prefetchRepos", { workspaceId: WS });
    expect(repoReads(t)).toHaveLength(2);
  });

  it("tells why a coding Task was refused in the server's words", async () => {
    const t = setup();
    t.host.api.on(
      "POST",
      `${BASE}/sessions`,
      json(409, { error: "refused", message: "The workspace has no free sandbox." })
    );
    await expect(
      t.client.call("coding.start", {
        workspaceId: WS,
        key: "k1",
        text: "fix it",
        repo: { owner: "acme", name: "api" },
      })
    ).rejects.toMatchObject({
      code: "refused",
      message: "The workspace has no free sandbox.",
    });
  });

  it("browses owners and sends a scoped repository search to the server", async () => {
    const t = setup();
    t.host.api
      .on("GET", `${BASE}/repo-owners`, {
        owners: [
          {
            login: "acme",
            kind: "organization",
            avatar_url: "https://avatars.githubusercontent.com/u/2?v=4",
            avatar_ref: "v1.YQ.Yg",
          },
        ],
        has_more: true,
      })
      .on("GET", `${BASE}/repo-search`, {
        repos: [
          { owner: "acme", name: "ios-app", private: true, default_branch: "main" },
        ],
        has_more: false,
        limited: false,
      });
    expect(
      await t.client.call("coding.repoOwners", { workspaceId: WS, page: 2 })
    ).toEqual({
      owners: [
        {
          login: "acme",
          kind: "organization",
          avatarUrl: "https://avatars.githubusercontent.com/u/2?v=4",
          avatarRef: "v1.YQ.Yg",
        },
      ],
      hasMore: true,
    });
    expect(
      await t.client.call("coding.repoSearch", {
        workspaceId: WS,
        owner: "acme",
        kind: "organization",
        query: "ios app",
        page: 3,
      })
    ).toEqual({
      repos: [{ owner: "acme", name: "ios-app", private: true, defaultBranch: "main" }],
      hasMore: false,
      limited: false,
    });
    const request = new URL(t.host.api.requests.at(-1)!.path, "http://localhost");
    expect(Object.fromEntries(request.searchParams)).toEqual({
      owner: "acme",
      kind: "organization",
      q: "ios app",
      page: "3",
    });
  });

  it("starts a session once per key, with its repository and runtime, as the person's", async () => {
    const t = setup();
    t.host.api.on(
      "POST",
      `${BASE}/sessions`,
      json(201, { task_id: "cnv_1", group_id: "grp_1" })
    );
    const made = await t.client.call("coding.start", {
      workspaceId: WS,
      key: "k1",
      text: "Fix the flaky retry test",
      repo: { owner: "acme", name: "api", baseRef: "main" },
      model: { provider: "claude" },
    });
    expect(made).toEqual({ taskId: "cnv_1", groupId: "grp_1" });
    expect(t.host.api.requests.at(-1)?.body).toEqual({
      client_request_id: "k1",
      text: "Fix the flaky retry test",
      repo: { owner: "acme", name: "api", base_ref: "main" },
      model: { provider: "claude" },
    });
  });

  it("lists the files a session starts with in its first message, which may be them alone", async () => {
    const t = setup();
    t.host.api.on(
      "POST",
      `${BASE}/sessions`,
      json(201, { task_id: "cnv_1", group_id: "grp_1" })
    );
    const shot = { name: "shot.png", path: `/uploads/${"a".repeat(22)}-shot.png` };
    await t.client.call("coding.start", {
      workspaceId: WS,
      key: "k3",
      text: "Match this",
      repo: { owner: "acme", name: "api" },
      uploads: [shot],
    });
    await t.client.call("coding.start", {
      workspaceId: WS,
      key: "k4",
      text: "",
      repo: { owner: "acme", name: "api" },
      uploads: [shot],
    });
    const sent = t.host.api.requests
      .slice(-2)
      .map((r) => (r.body as { text: string }).text);
    expect(sent).toEqual([
      `Match this\n\nAttached files in your workspace:\n- shot.png (workspace file: ${shot.path})`,
      `I've attached some files:\n\nAttached files in your workspace:\n- shot.png (workspace file: ${shot.path})`,
    ]);
  });

  it("says why a session did not start: no GitHub account connected", async () => {
    const t = setup();
    t.host.api.on(
      "POST",
      `${BASE}/sessions`,
      json(409, { error: "github_not_connected" })
    );
    await expect(
      t.client.call("coding.start", {
        workspaceId: WS,
        key: "k2",
        text: "go",
        repo: { owner: "acme", name: "api" },
      })
    ).rejects.toMatchObject({ code: "github_not_connected" });
  });

  it("reads where a session stands, its changes, and makes a pull request and a terminal link", async () => {
    const t = setup();
    t.host.api
      .on("GET", `${BASE}/sessions/cnv_1`, {
        repo: { owner: "acme", name: "api", base_ref: "main", branch: "comma/x" },
        state: "stopped",
        reason: null,
      })
      .on("GET", `${BASE}/sessions/cnv_1/changes`, {
        source: "github",
        truncated: false,
        files: [
          {
            path: "a.ts",
            status: "modified",
            additions: 2,
            deletions: 1,
            patch: "@@ -1 +1,2 @@",
          },
        ],
        commits: [
          {
            sha: "a".repeat(40),
            title: "Back off",
            author: "Ann",
            at: "2026-10-23T10:00:00Z",
          },
        ],
        uncommitted: false,
        // An older sandbox counts no failed or skipped checks.
        pull_request: {
          url: "https://github.com/acme/api/pull/7",
          number: 7,
          title: "Retry with backoff",
          state: "open",
          mergeable: "conflicting",
          checks: { passed: 1, total: 2 },
        },
      })
      .on("POST", `${BASE}/sessions/cnv_1/pull-request`, {
        url: "https://github.com/acme/api/pull/7",
        number: 7,
        title: "Retry with backoff",
      })
      .on("POST", `${BASE}/sessions/cnv_1/terminal`, {
        url: "https://l4es.test/c#a=x&sandbox=t-1-g1",
      })
      .on("POST", `${BASE}/sessions/cnv_1/screen`, { device_id: "dev-sbx-cnv_1" })
      .on("POST", `${BASE}/sessions/cnv_2/screen`, () =>
        json(403, { error: "forbidden" })
      );

    expect(
      await t.client.call("coding.session", { workspaceId: WS, taskId: "cnv_1" })
    ).toEqual({
      repo: { owner: "acme", name: "api", baseRef: "main", branch: "comma/x" },
      state: "stopped",
      reason: null,
    });
    const changes = (await t.client.call("coding.changes", {
      workspaceId: WS,
      taskId: "cnv_1",
    })) as CodingChanges;
    expect(changes.source).toBe("github");
    expect(changes.files[0]).toEqual({
      path: "a.ts",
      status: "modified",
      additions: 2,
      deletions: 1,
      patch: "@@ -1 +1,2 @@",
    });
    expect(changes.pullRequest).toEqual({
      url: "https://github.com/acme/api/pull/7",
      number: 7,
      title: "Retry with backoff",
      body: null,
      headSha: null,
      state: "open",
      mergeable: "conflicting",
      checks: { passed: 1, failed: 0, skipped: 0, total: 2 },
      newCommits: false,
    });
    expect(changes.commits).toEqual([
      {
        sha: "a".repeat(40),
        title: "Back off",
        author: "Ann",
        at: "2026-10-23T10:00:00Z",
      },
    ]);
    // One commit, or what is not committed, is asked for by name; a short sha is not sent.
    await t.client.call("coding.changes", {
      workspaceId: WS,
      taskId: "cnv_1",
      commit: "a".repeat(40),
    });
    expect(t.host.api.requests.at(-1)?.path).toBe(
      `${BASE}/sessions/cnv_1/changes?commit=${"a".repeat(40)}`
    );
    await t.client.call("coding.changes", {
      workspaceId: WS,
      taskId: "cnv_1",
      uncommitted: true,
    });
    expect(t.host.api.requests.at(-1)?.path).toBe(
      `${BASE}/sessions/cnv_1/changes?uncommitted=1`
    );
    await t.client.call("coding.changes", {
      workspaceId: WS,
      taskId: "cnv_1",
      commit: "aaaaaaa",
    });
    expect(t.host.api.requests.at(-1)?.path).toBe(`${BASE}/sessions/cnv_1/changes`);
    expect(
      await t.client.call("coding.pullRequest", {
        workspaceId: WS,
        taskId: "cnv_1",
        draft: true,
      })
    ).toEqual({
      url: "https://github.com/acme/api/pull/7",
      number: 7,
      title: "Retry with backoff",
    });
    expect(
      t.host.api.seen("POST", `${BASE}/sessions/cnv_1/pull-request`).at(-1)?.body
    ).toEqual({
      draft: true,
    });
    expect(
      await t.client.call("coding.terminal", { workspaceId: WS, taskId: "cnv_1" })
    ).toEqual({
      url: "https://l4es.test/c#a=x&sandbox=t-1-g1",
    });
    // The Device its sandbox's screen is viewed on, for the Task's owner; another member is told why not.
    expect(
      await t.client.call("coding.screen", { workspaceId: WS, taskId: "cnv_1" })
    ).toEqual({ deviceId: "dev-sbx-cnv_1" });
    await expect(
      t.client.call("coding.screen", { workspaceId: WS, taskId: "cnv_2" })
    ).rejects.toMatchObject({ code: "forbidden" });
  });

  it("edits, makes ready and merges the branch's pull request on GitHub, sandbox or not", async () => {
    const t = setup();
    const merged = {
      url: "https://github.com/acme/api/pull/7",
      number: 7,
      title: "Back off between retries",
      body: "",
      head_sha: "b".repeat(40),
      state: "merged",
      mergeable: "unknown",
      checks: null,
      new_commits: true,
    };
    t.host.api
      .on("PATCH", `${BASE}/sessions/cnv_1/pull-request`, {
        pull_request: { ...merged, state: "open", new_commits: false },
      })
      .on("POST", `${BASE}/sessions/cnv_1/pull-request/merge`, {
        method: "squash",
        pull_request: merged,
      });

    const edited = await t.client.call("coding.updatePullRequest", {
      workspaceId: WS,
      taskId: "cnv_1",
      title: "Back off between retries",
      body: "",
      ready: true,
    });
    // A cleared description is sent as it is.
    expect(t.host.api.requests.at(-1)?.body).toEqual({
      title: "Back off between retries",
      body: "",
      ready: true,
    });
    expect(edited).toMatchObject({ state: "open", body: "", newCommits: false });
    // A merge names the pull request confirmed and the head it was at; without them nothing is sent.
    await expect(
      t.client.call("coding.mergePullRequest", {
        workspaceId: WS,
        taskId: "cnv_1",
        number: 7,
        headSha: "bbbbbbb",
      })
    ).rejects.toThrow();
    expect(t.host.api.requests.at(-1)?.method).toBe("PATCH");
    expect(
      await t.client.call("coding.mergePullRequest", {
        workspaceId: WS,
        taskId: "cnv_1",
        number: 7,
        headSha: "b".repeat(40),
      })
    ).toEqual({
      method: "squash",
      pullRequest: {
        url: "https://github.com/acme/api/pull/7",
        number: 7,
        title: "Back off between retries",
        body: "",
        headSha: "b".repeat(40),
        state: "merged",
        mergeable: "unknown",
        checks: null,
        newCommits: true,
      },
    });
    expect(t.host.api.requests.at(-1)?.body).toEqual({
      number: 7,
      head_sha: "b".repeat(40),
    });
  });

  it("reads a page of a session's execution history as items: what was said, steps grouped, the agent's words", async () => {
    const t = setup();
    t.host.api.on("GET", `${BASE}/sessions/cnv_1/history`, {
      available: true,
      start: 10,
      total: 18,
      entries: [
        { at: "2026-10-22T00:00:00Z", kind: "user", text: "fix the flaky test" },
        {
          at: "2026-10-22T00:00:01Z",
          kind: "thinking",
          text: "Look at the test first.",
        },
        toolCall(
          "c1",
          "Bash",
          { command: "bash -lc 'npm test'" },
          "2026-10-22T00:00:02Z"
        ),
        {
          at: "2026-10-22T00:00:05Z",
          kind: "tool_result",
          text: "1 failing",
          ok: false,
          callId: "c1",
        },
        toolCall(
          "c2",
          "Edit",
          { file_path: "src/a.ts", old_string: "a\nb\nc", new_string: "a\nB\nc" },
          "2026-10-22T00:00:06Z"
        ),
        {
          at: "2026-10-22T00:00:06Z",
          kind: "tool_result",
          text: "ok",
          ok: true,
          callId: "c2",
        },
        toolCall(
          "c3",
          "Read",
          { file_path: "src/b.ts", offset: 10, limit: 20 },
          "2026-10-22T00:00:07Z"
        ),
        {
          at: "2026-10-22T00:00:08Z",
          kind: "assistant",
          text: "Fixed the flaky test.",
        },
      ],
      usage: {
        modelCalls: 3,
        inputTokens: 900,
        cachedTokens: 600,
        outputTokens: 50,
        model: "gpt-5.6-sol",
      },
    });

    const page = (await t.client.call("coding.history", {
      workspaceId: WS,
      taskId: "cnv_1",
    })) as CodingHistory;
    expect(page.start).toBe(10);
    expect(page.usage?.cachedTokens).toBe(600);
    expect(page.items.map((i) => i.kind)).toEqual(["received", "group", "text"]);
    const group = page.items[1]!;
    if (group.kind !== "group") throw new Error("not a group");
    expect(group.failures).toBe(1);
    // The Read was cut off by the agent's answer: no result, still pending.
    expect(group.pending).toBe(1);
    expect(group.steps.map((s) => s.kind)).toEqual([
      "thinking",
      "tool",
      "tool",
      "tool",
    ]);
    expect(group.steps[1]).toMatchObject({
      tool: "Bash",
      hint: "'npm test'",
      body: { kind: "command", command: "'npm test'" },
      result: "1 failing",
      failed: true,
      durationMs: 3000,
    });
    expect(group.steps[2]).toMatchObject({
      hint: "src/a.ts",
      body: { kind: "edit", path: "src/a.ts", diff: " a\n-b\n+B\n c" },
    });
    expect(group.steps[3]).toMatchObject({
      body: { kind: "read", path: "src/b.ts", lines: "10–30" },
      pending: true,
    });
    // Ids are the entries' indexes, so a page read before this one joins it without clashes.
    expect(page.items[0]!.id).toBe("h10");

    // Earlier entries are read before the page's start.
    await t.client.call("coding.history", {
      workspaceId: WS,
      taskId: "cnv_1",
      before: 10,
    });
    expect(t.host.api.requests.at(-1)?.path).toBe(
      `${BASE}/sessions/cnv_1/history?before=10`
    );
  });
});
