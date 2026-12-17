// Session file routes must serve only regular files inside the session's own uploads directory, never symlinks.
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import type { Tools } from "../src/api/admin.ts";
import { error, json, type Request } from "../src/api/request.ts";
import { routes } from "../src/api/routes/sessions.ts";
import { sessionFile } from "../src/read/sessions.ts";
import { openStore } from "../src/read/store.ts";
import { HttpError } from "../src/read/views.ts";
import { Store } from "../src/store/store.ts";

const viewer = { sub: "u", email: "a@x", name: "A", role: "viewer", workspace: "w", device: "d" };

function setup() {
  const data = mkdtempSync(join(tmpdir(), "session-files-"));
  const store = Store.open(join(data, "station.db"), join(data, "archive"));
  const reader = openStore(data);
  const routeList = routes({
    read: async (_r, op, args) => {
      if (op !== "sessionFile") return error(500, `unexpected op ${op}`);
      const a = args as { key: string; name: string; thumb: boolean; lang: "en" };
      try {
        return json(200, JSON.stringify(sessionFile(reader, a.key, a.name, a.thumb, a.lang)));
      } catch (e) {
        if (e instanceof HttpError) return error(e.status, e.message);
        throw e;
      }
    },
    host: undefined as unknown as Tools["host"],
    sessionExists: (key) => store.getSession(key) !== null,
    store,
  });
  const ask = async (path: string, query: [string, string][] = []) => {
    const r: Request = { method: "GET", path, query, headers: {}, body: Buffer.alloc(0), viewer, lang: "en" };
    for (const route of routeList) {
      const m = route.method === r.method ? route.pattern.exec(r.path) : null;
      if (m) return route.handle(r, m.slice(1));
    }
    return error(404, `no route ${r.method} ${r.path}`);
  };
  const addSession = (key: string, workspace: string) => {
    const now = Date.now();
    store.insertSession({
      key,
      connect: "ember",
      runtime: "claude",
      profile: "cc",
      workspace,
      token: `tok-${key}`,
      createdAt: now,
      lastActiveAt: now,
    });
  };
  const cleanup = () => {
    reader.db.close();
    store.close();
    rmSync(data, { recursive: true, force: true });
  };
  return { data, ask, addSession, cleanup };
}

test("GET /sessions/:key/files and /parts reject symlinks in uploads and symlinked uploads dirs", async () => {
  const { data, ask, addSession, cleanup } = setup();
  try {
    const secret = join(data, "config.json");
    writeFileSync(secret, '{"secret":"do-not-leak"}');

    // Case 1: symlinked file inside a normal uploads/ directory (even if workspace.tar.zst exists).
    const room1 = join(data, "sessions", "ember", "s1");
    const ws1 = join(room1, "workspace");
    mkdirSync(join(ws1, "uploads"), { recursive: true });
    writeFileSync(join(ws1, "uploads", "note.txt"), "ok");
    writeFileSync(join(room1, "workspace.tar.zst"), "placeholder");
    symlinkSync(secret, join(ws1, "uploads", "leak.txt"));
    symlinkSync(join(ws1, "uploads", "note.txt"), join(ws1, "uploads", "alias.txt"));
    addSession("ember:s1", ws1);

    const okFile = await ask("/sessions/ember:s1/files", [["name", "note.txt"]]);
    assert.equal(okFile.status, 200);
    assert.equal(String(okFile.body), "ok");

    const okPart = await ask("/sessions/ember:s1/parts", [["name", "note.txt"], ["offset", "0"], ["length", "2"]]);
    assert.equal(okPart.status, 200);
    assert.equal(String(okPart.body), "ok");

    const leakFile = await ask("/sessions/ember:s1/files", [["name", "leak.txt"]]);
    assert.equal(leakFile.status, 404, `symlink file leaked: ${String(leakFile.body)}`);

    const leakPart = await ask("/sessions/ember:s1/parts", [["name", "leak.txt"], ["offset", "0"], ["length", "64"]]);
    assert.equal(leakPart.status, 404, `symlink part leaked: ${String(leakPart.body)}`);

    const aliasFile = await ask("/sessions/ember:s1/files", [["name", "alias.txt"]]);
    assert.equal(aliasFile.status, 404);

    // Case 2: uploads/ itself is a symlink to a directory outside the workspace.
    const ws2 = join(data, "sessions", "ember", "s2", "workspace");
    mkdirSync(ws2, { recursive: true });
    symlinkSync(data, join(ws2, "uploads"));
    addSession("ember:s2", ws2);

    const dirEscape = await ask("/sessions/ember:s2/files", [["name", "config.json"]]);
    assert.equal(dirEscape.status, 404, `symlinked uploads dir leaked: ${String(dirEscape.body)}`);
  } finally {
    cleanup();
  }
});
