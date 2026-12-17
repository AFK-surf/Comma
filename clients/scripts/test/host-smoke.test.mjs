import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { createVitest } from "vitest/node";

test("only host smoke checks can collect without the Electron installer", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "host-smoke-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const installer = join(root, "install.cjs");
  const calls = join(root, "calls");
  writeFileSync(
    installer,
    'require("node:fs").appendFileSync(__dirname + "/calls", "install"); process.exit(1);'
  );
  // A direct or transitive runtime import must fail even on a warm runner.
  const guard = join(root, "no-electron.mjs");
  writeFileSync(guard, 'throw new Error("Host smoke loaded Electron");');
  const hooks = registerHooks({
    resolve(id, context, next) {
      if (id === "electron/install.js")
        return { shortCircuit: true, url: pathToFileURL(installer).href };
      return next(id, context);
    },
  });
  t.after(() => hooks.deregister());

  const options = { watch: false, project: ["node"] };
  const smoke = await createVitest("test", {
    ...options,
    config: "vitest.host-smoke.config.ts",
    alias: { electron: guard },
  });
  t.after(() => smoke.close());
  const unit = await createVitest("test", { ...options, config: "vitest.config.ts" });
  t.after(() => unit.close());
  const host = smoke.getProjectByName("node");
  const regular = unit.getProjectByName("node");
  assert.deepEqual(host.config.setupFiles, regular.config.setupFiles);
  assert.equal(host.config.pool, regular.config.pool);
  assert.deepEqual(host.vite.config.oxc, regular.vite.config.oxc);

  // Collect through Vite so indirect imports also have to work without Electron.
  const control = "apps/electron/src/main/test/synchronicity-control.test.ts";
  const { testModules, unhandledErrors } = await smoke.collect();
  assert.deepEqual(unhandledErrors, []);
  assert.deepEqual(
    testModules.map((m) => relative(process.cwd(), m.moduleId)).toSorted(),
    [
      "apps/electron/src/main/test/airdrop.test.ts",
      control,
      "apps/electron/test/native-build.test.ts",
      "apps/electron/test/opendropkit-release.test.ts",
    ]
  );
  for (const mod of testModules) assert.deepEqual(mod.errors(), []);
  assert.equal(existsSync(calls), false);
  await assert.rejects(unit.collect([control]), /install\.cjs/);
  assert.equal(readFileSync(calls, "utf8"), "install");
});
