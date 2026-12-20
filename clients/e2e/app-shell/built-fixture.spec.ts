import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { expect, test } from "@playwright/test";
import { createBuiltFixtureServer } from "../helpers/built-fixture";

async function fixture(root: string) {
  await mkdir(root, { recursive: true });
  return { root, configFile: false, logLevel: "silent" } as const;
}

test("the server removes its own build when it closes", async () => {
  const config = await fixture(test.info().outputPath("source"));
  await writeFile(join(config.root, "index.html"), "<p>Built fixture</p>");
  let output = "";
  const server = await createBuiltFixtureServer({
    ...config,
    plugins: [
      {
        name: "capture-output",
        configResolved(resolved) {
          output = resolved.build.outDir;
        },
      },
    ],
  });
  try {
    expect(await readFile(join(output, "index.html"), "utf8")).toContain(
      "Built fixture"
    );
  } finally {
    await server.close();
  }
  expect(existsSync(output)).toBe(false);
});

test("the server serves and keeps a caller's build", async () => {
  const config = await fixture(test.info().outputPath("source"));
  const prebuiltDir = test.info().outputPath("built");
  await mkdir(prebuiltDir);
  const index = join(prebuiltDir, "index.html");
  const html = "<p>Prebuilt fixture</p>";
  await writeFile(index, html);
  const server = await createBuiltFixtureServer(
    {
      ...config,
      plugins: [
        {
          name: "reject-build",
          buildStart() {
            throw new Error("Unexpected build");
          },
        },
      ],
    },
    { prebuiltDir }
  );
  try {
    const response = await fetch(server.resolvedUrls!.local[0]!);
    expect(response.status).toBe(200);
    expect(await response.text()).toBe(html);
  } finally {
    await server.close();
  }
  expect(await readFile(index, "utf8")).toBe(html);
});

test("a missing index fails without deleting the caller's directory", async () => {
  const config = await fixture(test.info().outputPath("source"));
  const prebuiltDir = test.info().outputPath("empty");
  await mkdir(prebuiltDir);
  await expect(createBuiltFixtureServer(config, { prebuiltDir })).rejects.toThrow(
    "index.html"
  );
  expect(existsSync(prebuiltDir)).toBe(true);
});
