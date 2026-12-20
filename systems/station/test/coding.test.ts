// Coding Sessions (src/tasks/coding.ts): a Session invited to a Salix Task with a repository works in a worktree of
// it on its session branch, starts no turn before the checkout is made, and releases branches on task.leave. "GitHub"
// is a local bare repository. See also test/coding-diff.test.ts for diff, pull_request, uploads, and sandbox handoff.
import assert from "node:assert/strict";
import { cpSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, test } from "node:test";
import { type Repo, repoOf } from "../src/tasks/coding.ts";
import { Tasks } from "../src/tasks/tasks.ts";
import { Rig, settle } from "./hub-fakes.ts";
import { coding, git, origin, start } from "./support/coding-fixture.ts";

type Json = any;

describe("Coding Sessions", { concurrency: 2 }, () => {
  test("the repository of a Task's start is checked", () => {
    assert.deepEqual(repoOf(start()), { owner: "acme", name: "api", base_ref: "main", branch: "comma/t1" });
    assert.equal(repoOf({ repo: { owner: "acme", name: "api", base_ref: "main", branch: "../x" } }), null);
    assert.equal(repoOf({ repo: { owner: "a b", name: "api", base_ref: "main", branch: "x" } }), null);
    assert.equal(repoOf({}), null);
  });

  test("a coding Session prepares its checkout before its first turn and leaves local work for the agent to publish", async (t) => {
    const { root, bare } = origin();
    const b = new Rig();
    const c = coding(b, root);
    const pushes = t.mock.method(c, "push");
    let releaseCheckout!: () => void;
    const checkoutGate = new Promise<void>((resolve) => {
      releaseCheckout = resolve;
    });
    const realCheckout = c.checkout.bind(c);
    t.mock.method(c, "checkout", async (sessionKey: string, workspace: string, repo: Repo) => {
      await checkoutGate;
      return realCheckout(sessionKey, workspace, repo);
    });
    const tasks = new Tasks(b.hub, () => null);
    b.hub.setTasks(tasks);
    tasks.attachHost("salix", async (r: Json) => (r.method === "task.hello" ? {} : { seq: 2 }));
    const { session } = await tasks.handle("salix", { method: "task.invite", task: "cnv_1", start: start() });
    await tasks.handle("salix", { method: "task.put", task: "cnv_1", messages: [{ seq: 1, author: { kind: "person", id: "ann@example.com" }, text: "fix it", declared: null, at: 0 }], through: 1 });
    await settle();
    // Only once the checkout is made does a turn start, in it.
    const workspace = b.store.getSession(session)!.workspace;
    assert.equal(b.claude.sessions.length, 0, "no turn before the checkout");
    releaseCheckout();
    await b.hub.prepared(session);
    await settle();
    assert.equal(git(workspace, "rev-parse", "--abbrev-ref", "HEAD"), "comma/t1");
    assert.equal(readFileSync(join(workspace, "README.md"), "utf8"), "hello\n");
    // Blobless, with the whole history: a merge base with the base branch is found.
    assert.equal(git(workspace, "config", "--get", "remote.origin.partialclonefilter"), "blob:none");
    assert.equal(git(workspace, "merge-base", "HEAD", "origin/main"), git(bare, "rev-parse", "main"));
    assert.equal(b.claude.last().options.cwd, workspace);
    // Where it stands, as task.status says it.
    writeFileSync(join(workspace, "README.md"), "hello world\n");
    const status = await tasks.handle("salix", { method: "task.status", task: "cnv_1" });
    assert.equal(status.dirty, true);

    // The agent commits one change and leaves another uncommitted. Ending the turn preserves both decisions.
    git(workspace, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-am", "fix the greeting");
    const head = git(workspace, "rev-parse", "HEAD");
    const remote = git(bare, "show-ref", "--heads");
    writeFileSync(join(workspace, "draft.txt"), "unfinished\n");
    b.claude.last().complete();
    await settle();
    await Promise.all(pushes.mock.calls.map((call) => call.result));
    assert.equal(git(bare, "show-ref", "--heads"), remote);
    assert.equal(git(workspace, "rev-parse", "HEAD"), head);
    assert.equal(readFileSync(join(workspace, "draft.txt"), "utf8"), "unfinished\n");
    const after = await tasks.handle("salix", { method: "task.status", task: "cnv_1" });
    assert.equal(after.dirty, true);
    assert.equal(after.unpushed, true);
    await b.close();
  });

  test("one station keeps two Tasks' coding worktrees and leaves only the requested Task", async (t) => {
    const { root, bare } = origin();
    cpSync(bare, join(root, "acme", "web.git"), { recursive: true });
    const rig = new Rig();
    t.after(() => rig.close());
    coding(rig, root);
    const tasks = new Tasks(rig.hub, () => null);
    rig.hub.setTasks(tasks);
    tasks.attachHost("salix", async () => ({}));

    const apiStart = start("comma/api-fix");
    const webStart = start("comma/web-fix");
    webStart.repo.name = "web";
    const [{ session: api }, { session: web }] = await Promise.all([
      tasks.handle("salix", { method: "task.invite", task: "cnv_api", start: apiStart }),
      tasks.handle("salix", { method: "task.invite", task: "cnv_web", start: webStart }),
    ]);
    await Promise.all([rig.hub.prepared(api), rig.hub.prepared(web)]);

    const apiWorkspace = rig.store.getSession(api)!.workspace;
    const webWorkspace = rig.store.getSession(web)!.workspace;
    assert.notEqual(apiWorkspace, webWorkspace);
    assert.equal(git(apiWorkspace, "rev-parse", "--abbrev-ref", "HEAD"), "comma/api-fix");
    assert.equal(git(webWorkspace, "rev-parse", "--abbrev-ref", "HEAD"), "comma/web-fix");
    writeFileSync(join(apiWorkspace, "README.md"), "api only\n");
    assert.equal(readFileSync(join(webWorkspace, "README.md"), "utf8"), "hello\n");

    await tasks.handle("salix", { method: "task.leave", task: "cnv_api" });
    assert.equal((await tasks.handle("salix", { method: "task.status", task: "cnv_api" })).state, "gone");
    const kept = await tasks.handle("salix", { method: "task.invite", task: "cnv_web", start: webStart });
    assert.equal(kept.session, web);
    assert.equal(git(webWorkspace, "rev-parse", "--abbrev-ref", "HEAD"), "comma/web-fix");
  });

  test("leaving a coding Task preserves its dirty worktree and releases its branch for the next Task", async (t) => {
    const { root } = origin();
    const rig = new Rig();
    t.after(() => rig.close());
    coding(rig, root);
    const tasks = new Tasks(rig.hub, () => null);
    rig.hub.setTasks(tasks);
    tasks.attachHost("salix", async () => ({}));

    const request = start("feature/shared");
    const { session: previous } = await tasks.handle("salix", { method: "task.invite", task: "cnv_first", start: request });
    await rig.hub.prepared(previous);
    const oldTree = rig.store.getSession(previous)!.workspace;
    writeFileSync(join(oldTree, "README.md"), "local commit\n");
    git(oldTree, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-am", "local");
    const head = git(oldTree, "rev-parse", "HEAD");
    writeFileSync(join(oldTree, "README.md"), "staged edit\n");
    git(oldTree, "add", "README.md");
    writeFileSync(join(oldTree, "README.md"), "unstaged edit\n");
    writeFileSync(join(oldTree, "draft.txt"), "untracked work\n");
    const changes = git(oldTree, "status", "--porcelain");

    await tasks.handle("salix", { method: "task.leave", task: "cnv_first", release_worktree: true });
    assert.equal(git(oldTree, "rev-parse", "--abbrev-ref", "HEAD"), "HEAD");
    assert.equal(git(oldTree, "rev-parse", "HEAD"), head);
    assert.equal(git(oldTree, "status", "--porcelain"), changes);
    assert.equal(git(oldTree, "show", ":README.md"), "staged edit");
    assert.equal(readFileSync(join(oldTree, "README.md"), "utf8"), "unstaged edit\n");
    assert.equal(readFileSync(join(oldTree, "draft.txt"), "utf8"), "untracked work\n");

    const { session: next } = await tasks.handle("salix", { method: "task.invite", task: "cnv_second", start: request });
    await rig.hub.prepared(next);
    const newTree = rig.store.getSession(next)!.workspace;
    assert.notEqual(newTree, oldTree);
    assert.equal(git(newTree, "rev-parse", "--abbrev-ref", "HEAD"), request.repo.branch);
    assert.equal(git(newTree, "status", "--porcelain"), "");
  });

  test("ordinary task.leave frees a branch for a new coding Task", async (t) => {
    const { root } = origin();
    const rig = new Rig();
    t.after(() => rig.close());
    coding(rig, root);
    const tasks = new Tasks(rig.hub, () => null);
    rig.hub.setTasks(tasks);
    tasks.attachHost("salix", async () => ({}));

    const request = start("feature/reconnected");
    const { session: first } = await tasks.handle("salix", { method: "task.invite", task: "cnv_first", start: request });
    await rig.hub.prepared(first);
    const oldTree = rig.store.getSession(first)!.workspace;
    await tasks.handle("salix", { method: "task.leave", task: "cnv_first" });
    assert.equal(git(oldTree, "rev-parse", "--abbrev-ref", "HEAD"), "HEAD");
    assert.deepEqual(
      await tasks.handle("salix", { method: "task.leave", task: "cnv_first", release_worktree: true, repo: request.repo }),
      { worktree_released: true },
    );

    const { session: next } = await tasks.handle("salix", { method: "task.invite", task: "cnv_second", start: request });
    await rig.hub.prepared(next);
    const nextTree = rig.store.getSession(next)!.workspace;
    assert.equal(git(nextTree, "rev-parse", "--abbrev-ref", "HEAD"), request.repo.branch);
    rmSync(nextTree, { recursive: true });
    assert.deepEqual(
      await tasks.handle("salix", { method: "task.leave", task: "cnv_second", release_worktree: true, repo: request.repo }),
      { worktree_released: false },
    );
  });

  test("strict task.leave preserves an unresolved merge and keeps the Task for retry", async (t) => {
    const { root } = origin();
    const rig = new Rig();
    t.after(() => rig.close());
    coding(rig, root);
    const tasks = new Tasks(rig.hub, () => null);
    rig.hub.setTasks(tasks);
    tasks.attachHost("salix", async () => ({}));

    const task = "cnv_conflict";
    const request = start("feature/conflict");
    const { session } = await tasks.handle("salix", { method: "task.invite", task, start: request });
    await rig.hub.prepared(session);
    const tree = rig.store.getSession(session)!.workspace;
    const identity = ["-c", "user.name=Test", "-c", "user.email=test@example.com"];
    git(tree, "checkout", "-b", "conflicting");
    writeFileSync(join(tree, "README.md"), "other branch\n");
    git(tree, ...identity, "commit", "-am", "other");
    git(tree, "checkout", request.repo.branch);
    writeFileSync(join(tree, "README.md"), "current branch\n");
    git(tree, ...identity, "commit", "-am", "current");
    assert.throws(() => git(tree, ...identity, "merge", "conflicting"));
    const index = git(tree, "ls-files", "-u");
    const contents = readFileSync(join(tree, "README.md"), "utf8");
    assert.equal(git(tree, "status", "--porcelain"), "UU README.md");

    await assert.rejects(tasks.handle("salix", { method: "task.leave", task, release_worktree: true }));
    assert.notEqual((await tasks.handle("salix", { method: "task.status", task })).state, "gone");
    assert.equal(git(tree, "ls-files", "-u"), index);
    assert.equal(readFileSync(join(tree, "README.md"), "utf8"), contents);
    assert.equal(git(tree, "rev-parse", "--abbrev-ref", "HEAD"), request.repo.branch);

    await tasks.handle("salix", { method: "task.leave", task });
    assert.equal((await tasks.handle("salix", { method: "task.status", task })).state, "gone");
    assert.equal(git(tree, "ls-files", "-u"), index);
    const release = { method: "task.leave", task, release_worktree: true, repo: request.repo };
    assert.deepEqual(await tasks.handle("salix", release), { worktree_released: false });
    assert.equal(git(tree, "ls-files", "-u"), index);

    git(tree, "merge", "--abort");
    assert.throws(() => git(tree, ...identity, "rebase", "conflicting"));
    assert.equal(git(tree, "rev-parse", "--abbrev-ref", "HEAD"), "HEAD");
    const rebasingIndex = git(tree, "ls-files", "-u");
    assert.notEqual(rebasingIndex, "");
    assert.deepEqual(await tasks.handle("salix", release), { worktree_released: false });
    assert.equal(git(tree, "ls-files", "-u"), rebasingIndex);
    git(tree, "rebase", "--abort");
  });

  test("a Task that continues a pull request checks out its head branch and lets the agent push to it", async () => {
    const { root, bare } = origin();
    // The pull request's head branch, one commit past main.
    const seed = join(root, "seed");
    git(root, "clone", bare, seed);
    git(seed, "checkout", "-b", "feature/x");
    writeFileSync(join(seed, "README.md"), "hello pr\n");
    git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-am", "pr work");
    git(seed, "push", "origin", "HEAD:feature/x");
    const prStart = { ...start("feature/x"), repo: { ...start("feature/x").repo, pull_request: 7 } };
    assert.equal(repoOf(prStart)!.pull_request, 7);

    const b = new Rig();
    coding(b, root);
    const tasks = new Tasks(b.hub, () => null);
    b.hub.setTasks(tasks);
    tasks.attachHost("salix", async (r: Json) => (r.method === "task.hello" ? {} : { seq: 2 }));
    const { session } = await tasks.handle("salix", { method: "task.invite", task: "cnv_pr", start: prStart });
    await tasks.handle("salix", { method: "task.put", task: "cnv_pr", messages: [{ seq: 1, author: { kind: "person", id: "ann@example.com" }, text: "fix the review", declared: null, at: 0 }], through: 1 });
    await settle();
    const workspace = b.store.getSession(session)!.workspace;
    await b.hub.coding!.checkout(session, workspace, repoOf(prStart)!);
    await settle();
    assert.equal(readFileSync(join(workspace, "README.md"), "utf8"), "hello pr\n", "goes on from the pull request's branch");
    writeFileSync(join(workspace, "README.md"), "hello review\n");
    git(workspace, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-am", "address review");
    git(workspace, "push", "origin", "HEAD:feature/x");
    b.claude.last().complete();
    await settle();
    assert.equal(git(bare, "rev-parse", "feature/x"), git(workspace, "rev-parse", "HEAD"));
    await b.close();
  });
});
