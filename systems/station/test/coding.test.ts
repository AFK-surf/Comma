// Coding Sessions (src/tasks/coding.ts): a Session invited to a Salix Task with a repository works in a worktree of
// it on its session branch, starts no turn before the checkout is made, and answers Salix's task.diff and
// task.pull_request. "GitHub" is a local bare repository; gh is a script on PATH.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Coding, parseChanges, repoOf } from "../src/tasks/coding.ts";
import { Tasks } from "../src/tasks/tasks.ts";
import { Rig, settle } from "./hub-fakes.ts";

type Json = any;

const git = (cwd: string, ...args: string[]) => execFileSync("git", args, { cwd, encoding: "utf8", env: { ...process.env, GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@t", GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@t" } }).trim();

/// A bare "GitHub" repository acme/api with a main branch holding README.md.
function origin(): { root: string; bare: string } {
  const root = mkdtempSync(join(tmpdir(), "coding-origin-"));
  const bare = join(root, "acme", "api.git");
  mkdirSync(bare, { recursive: true });
  git(bare, "init", "--bare", "-b", "main");
  // As GitHub does: a clone may leave out file contents and fetch them later.
  git(bare, "config", "uploadpack.allowFilter", "true");
  git(bare, "config", "uploadpack.allowAnySHA1InWant", "true");
  const seed = join(root, "seed");
  git(root, "clone", bare, seed);
  writeFileSync(join(seed, "README.md"), "hello\n");
  git(seed, "add", ".");
  git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "first");
  git(seed, "push", "origin", "HEAD:main");
  return { root, bare };
}

function coding(rig: Rig, root: string): Coding {
  const c = new Coding({
    reposDir: join(rig.dir, "repos"),
    // A file:// URL: git copies a plain path whole, ignoring a filter.
    remote: (owner, name) => "file://" + join(root, owner, `${name}.git`),
    givenToken: join(rig.dir, "token"),
    ghConfigDir: join(rig.dir, "gh"),
  });
  rig.hub.coding = c;
  return c;
}

const start = (branch = "comma/t1") => ({ requester: "ann@example.com", runtime: "claude", repo: { owner: "acme", name: "api", base_ref: "main", branch } });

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
  const tasks = new Tasks(b.hub, () => null);
  b.hub.setTasks(tasks);
  tasks.attachHost("salix", async (r: Json) => (r.method === "task.hello" ? {} : { seq: 2 }));
  const { session } = await tasks.handle("salix", { method: "task.invite", task: "cnv_1", start: start() });
  await tasks.handle("salix", { method: "task.put", task: "cnv_1", messages: [{ seq: 1, author: { kind: "person", id: "ann@example.com" }, text: "fix it", declared: null, at: 0 }], through: 1 });
  await settle();
  // Only once the checkout is made does a turn start, in it.
  const workspace = b.store.getSession(session)!.workspace;
  assert.equal(b.claude.sessions.length, 0, "no turn before the checkout");
  await b.hub.coding!.checkout(session, workspace, repoOf(start())!);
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
  git(root, "clone", "--bare", bare, join(root, "acme", "web.git"));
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

test("task.diff reads local changes and task.pull_request publishes the agent's commits", async () => {
  const { root, bare } = origin();
  const b = new Rig();
  const c = coding(b, root);
  const tasks = new Tasks(b.hub, () => null);
  b.hub.setTasks(tasks);
  tasks.attachHost("salix", async (r: Json) => (r.method === "task.hello" ? {} : { seq: 2 }));
  const { session } = await tasks.handle("salix", { method: "task.invite", task: "cnv_2", start: start("comma/t2") });
  const workspace = b.store.getSession(session)!.workspace;
  await c.checkout(session, workspace, repoOf(start("comma/t2"))!);

  writeFileSync(join(workspace, "README.md"), "hello\nmore\n");
  writeFileSync(join(workspace, "new.txt"), "a\nb\n");
  const diff = await tasks.handle("salix", { method: "task.diff", task: "cnv_2" });
  assert.equal(diff.base, "main");
  assert.equal(diff.branch, "comma/t2");
  const files = Object.fromEntries(diff.files.map((f: Json) => [f.path, f]));
  assert.equal(files["README.md"].status, "modified");
  assert.equal(files["README.md"].additions, 1);
  assert.match(files["README.md"].patch, /\+more/);
  assert.equal(files["new.txt"].status, "added");
  assert.equal(files["new.txt"].additions, 2);

  // The agent commits the changes before it asks for a pull request.
  git(workspace, "add", "--all");
  git(workspace, "commit", "-m", "Fix the greeting");

  // A pull request, through gh.
  const bin = mkdtempSync(join(tmpdir(), "gh-"));
  writeFileSync(join(bin, "gh"), `#!/bin/sh\nif [ "$2" = view ]; then exit 1; fi\nif [ "$1" = api ]; then echo '[]'; exit 0; fi\necho "$@" > ${join(bin, "args")}\necho https://github.com/acme/api/pull/7\n`);
  chmodSync(join(bin, "gh"), 0o755);
  const path = process.env.PATH;
  process.env.PATH = `${bin}:${path}`;
  try {
    const pr = await tasks.handle("salix", { method: "task.pull_request", task: "cnv_2", title: "Fix it", draft: true });
    assert.deepEqual(pr, { url: "https://github.com/acme/api/pull/7", number: 7, title: "Fix it" });
    assert.equal(git(bare, "rev-parse", "comma/t2"), git(workspace, "rev-parse", "HEAD"));
    const args = readFileSync(join(bin, "args"), "utf8");
    assert.match(args, /pr create --repo acme\/api --head comma\/t2 --base main --title Fix it/);
    assert.match(args, /--draft/);
  } finally {
    process.env.PATH = path;
  }
  // With a pull request open on the branch, asking for one answers it: gh opens no second.
  const seen = mkdtempSync(join(tmpdir(), "gh-"));
  writeFileSync(
    join(seen, "gh"),
    `#!/bin/sh\nif [ "$2" = view ]; then echo '{"url":"https://github.com/acme/api/pull/7","number":7,"title":"Fix it","state":"OPEN","isDraft":true,"mergeable":"CONFLICTING","statusCheckRollup":[]}'; exit 0; fi\necho created > ${join(seen, "created")}\nexit 1\n`,
  );
  chmodSync(join(seen, "gh"), 0o755);
  process.env.PATH = `${seen}:${path}`;
  try {
    const again = await tasks.handle("salix", { method: "task.pull_request", task: "cnv_2", title: "Fix it again" });
    assert.deepEqual(again, { url: "https://github.com/acme/api/pull/7", number: 7, title: "Fix it" });
    assert.equal(existsSync(join(seen, "created")), false);
  } finally {
    process.env.PATH = path;
  }
  // The branch's last commit is another pull request's head (the Task continues #51): that one is answered, open, and a
  // merged one is not proposed again.
  const head = git(bare, "rev-parse", "comma/t2");
  const carried = (state: string) =>
    JSON.stringify([
      { html_url: "https://github.com/acme/api/pull/50", number: 50, title: "Moved past", state: "open", head: { sha: "0".repeat(40), ref: "claude/old" } },
      {
        html_url: "https://github.com/acme/api/pull/51",
        number: 51,
        title: "Cards",
        state,
        merged_at: state === "closed" ? "2026-10-23T10:00:00Z" : null,
        head: { sha: head, ref: "claude/cards" },
      },
    ]);
  const other = mkdtempSync(join(tmpdir(), "gh-"));
  process.env.PATH = `${other}:${path}`;
  try {
    for (const state of ["open", "closed"]) {
      writeFileSync(
        join(other, "gh"),
        `#!/bin/sh\nif [ "$2" = view ]; then exit 1; fi\nif [ "$1" = api ] && [ "$2" = repos/acme/api/commits/${head}/pulls ]; then echo '${carried(state)}'; exit 0; fi\necho created > ${join(other, "created")}\nexit 1\n`,
      );
      chmodSync(join(other, "gh"), 0o755);
      const asked = tasks.handle("salix", { method: "task.pull_request", task: "cnv_2", title: "Cards again" });
      if (state === "open") assert.deepEqual(await asked, { url: "https://github.com/acme/api/pull/51", number: 51, title: "Cards" });
      else await assert.rejects(asked, /merged already, in #51/);
    }
    // Where GitHub cannot say, none is opened: it could be a second beside #51.
    writeFileSync(join(other, "gh"), `#!/bin/sh\nif [ "$2" = view ]; then exit 1; fi\nif [ "$1" = api ]; then exit 1; fi\necho created > ${join(other, "created")}\nexit 1\n`);
    await assert.rejects(tasks.handle("salix", { method: "task.pull_request", task: "cnv_2" }), /could not say/);
    assert.equal(existsSync(join(other, "created")), false);
  } finally {
    process.env.PATH = path;
  }
  await assert.rejects(tasks.handle("salix", { method: "task.diff", task: "cnv_9" }), /no coding session/);
  await b.close();
});

test("task.diff lists the branch's commits and reads one commit, or what is not committed, alone", async () => {
  const { root } = origin();
  const b = new Rig();
  const c = coding(b, root);
  const tasks = new Tasks(b.hub, () => null);
  b.hub.setTasks(tasks);
  tasks.attachHost("salix", async (r: Json) => (r.method === "task.hello" ? {} : { seq: 2 }));
  const { session } = await tasks.handle("salix", { method: "task.invite", task: "cnv_3", start: start("comma/t3") });
  const workspace = b.store.getSession(session)!.workspace;
  await c.checkout(session, workspace, repoOf(start("comma/t3"))!);

  writeFileSync(join(workspace, "README.md"), "hello\ncommitted\n");
  git(workspace, "commit", "-am", "Say more in the README");
  writeFileSync(join(workspace, "draft.txt"), "x\n");

  const all = await tasks.handle("salix", { method: "task.diff", task: "cnv_3" });
  assert.deepEqual(all.commits.map((k: Json) => [k.title, k.author]), [["Say more in the README", "t"]]);
  assert.equal(all.uncommitted, true);
  assert.deepEqual(all.files.map((f: Json) => f.path).sort(), ["README.md", "draft.txt"]);

  const sha = all.commits[0].sha;
  const one = await tasks.handle("salix", { method: "task.diff", task: "cnv_3", commit: sha });
  assert.deepEqual(one.files.map((f: Json) => f.path), ["README.md"]);
  assert.match(one.files[0].patch, /\+committed/);

  const open = await tasks.handle("salix", { method: "task.diff", task: "cnv_3", uncommitted: true });
  assert.deepEqual(open.files.map((f: Json) => f.path), ["draft.txt"]);

  // Only the branch's own commits are read, named in full.
  const first = git(workspace, "rev-list", "--max-parents=0", "HEAD");
  await assert.rejects(tasks.handle("salix", { method: "task.diff", task: "cnv_3", commit: first }), /not one of the session branch's/);
  await assert.rejects(tasks.handle("salix", { method: "task.diff", task: "cnv_3", commit: sha.slice(0, 7) }), /full sha/);
  await b.close();
});

test("a file given with a coding Task's first Message is put in its workspace after the checkout is made", async (t) => {
  const { root } = origin();
  const b = new Rig();
  const c = coding(b, root);
  // The checkout waits for the test's word, so the file comes while it is being made.
  let go!: () => void;
  const gate = new Promise<void>((resolve) => (go = resolve));
  const checkout = c.checkout.bind(c);
  t.mock.method(c, "checkout", (...args: Parameters<Coding["checkout"]>) => gate.then(() => checkout(...args)));
  const tasks = new Tasks(b.hub, () => null);
  b.hub.setTasks(tasks);
  const bytes = Buffer.from("png bytes");
  tasks.attachHost("salix", async (r: Json) =>
    r.method === "task.file" ? { size: bytes.length, offset: r.offset, data: bytes.subarray(r.offset).toString("base64") } : r.method === "task.hello" ? {} : { seq: 2 },
  );
  const { session } = await tasks.handle("salix", { method: "task.invite", task: "cnv_f", start: start("comma/tf") });
  await tasks.handle("salix", {
    method: "task.put", task: "cnv_f", through: 1,
    messages: [{ seq: 1, author: { kind: "person", id: "ann@example.com" }, text: "find this image", files: [{ index: 0, name: "image.png", size: bytes.length }], declared: null, at: 0 }],
  });
  await settle();
  const workspace = b.store.getSession(session)!.workspace;
  assert.equal(existsSync(join(workspace, "uploads")), false, "nothing in the workspace before the checkout");
  go();
  await b.hub.prepared(session);
  await settle();
  assert.equal(readFileSync(join(workspace, "README.md"), "utf8"), "hello\n", "the checkout is made");
  const [said] = b.said(b.store.sessionThreads(session)[0]!.thread.id);
  assert.deepEqual(readFileSync(said!.attachments[0]!.path), bytes);
  assert.equal(b.claude.last().options.cwd, workspace);
  // Station's `<workspace>/uploads/` copy must not mark the worktree dirty or leak into `task.diff`.
  assert.deepEqual(await c.standing(workspace), { dirty: false, unpushed: false });
  const diff = await tasks.handle("salix", { method: "task.diff", task: "cnv_f" });
  assert.equal(diff.uncommitted, false);
  assert.deepEqual(diff.files, []);
  await b.close();
});

test("standing and diff exclude Station uploads on existing worktrees while keeping tracked uploads and real edits", async () => {
  const { root, bare } = origin();
  // Add a tracked file under `uploads/` to verify `/uploads/` in info/exclude still tracks repo-owned files.
  const seed = join(root, "seed-uploads");
  git(root, "clone", bare, seed);
  mkdirSync(join(seed, "uploads"), { recursive: true });
  writeFileSync(join(seed, "uploads", "tracked.txt"), "repo-owned\n");
  git(seed, "add", "uploads/tracked.txt");
  git(seed, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "track uploads file");
  git(seed, "push", "origin", "HEAD:main");

  const rig = new Rig();
  const c1 = coding(rig, root);
  const workspace = join(rig.dir, "sessions", "kept", "workspace");
  mkdirSync(workspace, { recursive: true });
  const checkout = await c1.checkout("s-kept", workspace, repoOf(start("comma/kept"))!);

  // Simulate a kept-disk worktree created by an older Station that only had `/uploads/` or legacy exclude.
  const exclude = join(checkout.clone, ".git", "info", "exclude");
  writeFileSync(exclude, "# legacy exclude without trailing newline");
  writeFileSync(join(workspace, "uploads", "task-1-0-screenshot.png"), "png");
  writeFileSync(join(workspace, ".comma-station-instructions.md"), "# instructions\n");

  const c2 = new Coding({
    reposDir: join(rig.dir, "repos"),
    remote: (owner, name) => "file://" + join(root, owner, `${name}.git`),
    givenToken: join(rig.dir, "token"),
    ghConfigDir: join(rig.dir, "gh"),
  });
  assert.deepEqual(await c2.standing(workspace), { dirty: false, unpushed: false });
  const cleanDiff = await c2.diff(workspace);
  assert.equal(cleanDiff.uncommitted, false);
  assert.deepEqual(cleanDiff.files, []);

  // Idempotent on repeat calls (no duplicate `/uploads/` or `/.comma-station-instructions.md` entries).
  const excludeLines = readFileSync(exclude, "utf8").split(/\r?\n/).map((l) => l.trim());
  assert.equal(excludeLines.filter((l) => l === "/uploads/").length, 1);
  assert.equal(excludeLines.filter((l) => l === "/.comma-station-instructions.md").length, 1);

  // Modifying a tracked file inside `uploads/` is still detected as dirty and shown in diff.
  writeFileSync(join(workspace, "uploads", "tracked.txt"), "edited\n");
  assert.deepEqual(await c2.standing(workspace), { dirty: true, unpushed: false });
  const editedDiff = await c2.diff(workspace);
  assert.equal(editedDiff.uncommitted, true);
  assert.deepEqual(editedDiff.files.map((f) => f.path), ["uploads/tracked.txt"]);
  await rig.close();
});

test("a new sandbox of the Task goes on from the branch the last one pushed", async () => {
  const { root, bare } = origin();
  const first = new Rig();
  const c1 = coding(first, root);
  const w1 = join(first.dir, "sessions", "a", "workspace");
  mkdirSync(w1, { recursive: true });
  await c1.checkout("s1", w1, repoOf(start("comma/t3"))!);
  writeFileSync(join(w1, "x.txt"), "x\n");
  git(w1, "add", "--all");
  git(w1, "commit", "-m", "Add x");
  git(w1, "push", "origin", "HEAD:comma/t3");

  const second = new Rig();
  const c2 = coding(second, root);
  const w2 = join(second.dir, "sessions", "b", "workspace");
  mkdirSync(w2, { recursive: true });
  await c2.checkout("s2", w2, repoOf(start("comma/t3"))!);
  assert.equal(readFileSync(join(w2, "x.txt"), "utf8"), "x\n");
  assert.equal(git(w2, "rev-parse", "HEAD"), git(bare, "rev-parse", "comma/t3"));
  assert.deepEqual(await c2.standing(w2), { dirty: false, unpushed: false });
  await first.close();
  await second.close();
});

test("git and gh present the sandbox's proxy token, which replaces a token an older sandbox left", async () => {
  const dir = mkdtempSync(join(tmpdir(), "coding-token-"));
  writeFileSync(join(dir, "given"), "sbxgh_given\n");
  mkdirSync(join(dir, "gh"));
  writeFileSync(join(dir, "gh", "hosts.yml"), "github.com:\n    oauth_token: ghu_old\n");
  const c = new Coding({ reposDir: dir, givenToken: join(dir, "given"), ghConfigDir: join(dir, "gh") });
  assert.equal(c.begin(), true);
  const hosts = readFileSync(join(dir, "gh", "hosts.yml"), "utf8");
  assert.match(hosts, /oauth_token: sbxgh_given/);
  assert.doesNotMatch(hosts, /ghu_old/);
  assert.equal(statSync(join(dir, "gh", "hosts.yml")).mode & 0o777, 0o600);
  // git's credential helper reads the file on each use.
  const out = execFileSync("sh", ["-c", `git -c credential.helper= -c 'credential.https://github.com.helper=${c.helper()}' credential fill`], {
    input: "protocol=https\nhost=github.com\n\n",
    env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
    encoding: "utf8",
  });
  assert.match(out, /password=sbxgh_given/);
  // No token given: not a coding sandbox.
  assert.equal(new Coding({ reposDir: dir, givenToken: join(dir, "none") }).begin(), false);
});

test("name-status and numstat become file changes, renames included", () => {
  const names = ["M", "a.txt", "R100", "old.txt", "new.txt", "D", "gone.txt", ""].join("\0");
  const counts = ["3\t1\ta.txt", "0\t0\t", "old.txt", "new.txt", "0\t5\tgone.txt", ""].join("\0");
  assert.deepEqual(parseChanges(names, counts), [
    { path: "a.txt", status: "modified", additions: 3, deletions: 1, patch: null },
    { path: "new.txt", status: "renamed", additions: 0, deletions: 0, patch: null },
    { path: "gone.txt", status: "deleted", additions: 0, deletions: 5, patch: null },
  ]);
});
