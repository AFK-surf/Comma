import { mkdir, mkdtemp, realpath, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { build, preview, type InlineConfig, type PreviewServer } from "vite";

export type BuiltFixtureServer = Pick<
  PreviewServer,
  "httpServer" | "close" | "resolvedUrls"
>;

export async function buildBuiltFixture(
  config: InlineConfig & { root: string },
  outDir: string
): Promise<string> {
  await mkdir(outDir, { recursive: true });
  const resolvedOutDir = await realpath(outDir);
  await build({
    ...config,
    root: await realpath(config.root),
    // Keep the CSS of the original source fixtures. Only bundle JavaScript.
    build: {
      ...config.build,
      cssMinify: false,
      outDir: resolvedOutDir,
      emptyOutDir: true,
    },
  });
  return resolvedOutDir;
}

export async function createBuiltFixtureServer(
  config: InlineConfig & { root: string },
  options?: { prebuiltDir?: string | undefined }
): Promise<BuiltFixtureServer> {
  const root = await realpath(config.root);
  const prebuilt = options?.prebuiltDir;
  const temporary = prebuilt
    ? undefined
    : await mkdtemp(join(tmpdir(), "comma-built-fixture-"));
  let server: PreviewServer | undefined;
  async function close() {
    try {
      await server?.close();
    } finally {
      if (temporary) await rm(temporary, { recursive: true, force: true });
    }
  }
  try {
    const outDir = temporary
      ? await buildBuiltFixture(config, temporary)
      : await realpath(prebuilt!);
    if (prebuilt) {
      const index = join(outDir, "index.html");
      if (!(await stat(index)).isFile())
        throw new Error(`Expected a fixture file at ${index}`);
    }
    server = await preview({
      configFile: false,
      root,
      build: { outDir },
      preview: { host: "127.0.0.1", port: 0 },
    });
    return { httpServer: server.httpServer, resolvedUrls: server.resolvedUrls, close };
  } catch (error) {
    await close();
    throw error;
  }
}
