import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after } from "node:test";
import { Coding } from "../../src/tasks/coding.ts";
import type { Rig } from "../hub-fakes.ts";

export const git = (cwd: string, ...args: string[]) =>
  execFileSync("git", args, {
    cwd,
    encoding: "utf8",
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "t",
      GIT_AUTHOR_EMAIL: "t@t",
      GIT_COMMITTER_NAME: "t",
      GIT_COMMITTER_EMAIL: "t@t",
    },
  }).trim();

const origins = mkdtempSync(join(tmpdir(), "coding-origins-"));
after(() => rmSync(origins, { recursive: true, force: true }));
let originTemplate: string | undefined;

function seedOrigin(): string {
  const root = join(origins, "template");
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
  return bare;
}

/// A private copy of the bare "GitHub" repository with README.md on main.
export function origin(): { root: string; bare: string } {
  originTemplate ??= seedOrigin();
  const root = mkdtempSync(join(origins, "origin-"));
  const bare = join(root, "acme", "api.git");
  mkdirSync(join(root, "acme"));
  cpSync(originTemplate, bare, { recursive: true });
  return { root, bare };
}

export function coding(rig: Rig, root: string): Coding {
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

export const start = (branch = "comma/t1") => ({
  requester: "ann@example.com",
  runtime: "claude",
  repo: { owner: "acme", name: "api", base_ref: "main", branch },
});
