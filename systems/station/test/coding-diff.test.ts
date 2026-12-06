// Coding Sessions (src/tasks/coding.ts): task.diff, task.pull_request, upload exclusion, sandbox handoff, and proxy
// token handling. Split from test/coding.test.ts so git-heavy tests run across two workers under node --test.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Coding, parseChanges, repoOf } from "../src/tasks/coding.ts";
import { Tasks } from "../src/tasks/tasks.ts";
import { Rig, settle } from "./hub-fakes.ts";
import { coding, git, origin, start } from "./support/coding-fixture.ts";

type Json = any;

test("task.diff reads local changes and task.pull_request publishes the agent's commits", async (t) => {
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
  t.after(() => rmSync(bin, { recursive: true, force: true }));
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
  t.after(() => rmSync(seen, { recursive: true, force: true }));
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
  t.after(() => rmSync(other, { recursive: true, force: true }));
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

test("git and gh present the sandbox's proxy token, which replaces a token an older sandbox left", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "coding-token-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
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
