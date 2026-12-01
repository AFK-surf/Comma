import { readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";

const copied = vi.hoisted(() => [] as { from: string; to: string }[]);
vi.mock("node:fs", async (original) => ({
  ...(await original<typeof import("node:fs")>()),
  cpSync: (from: string, to: string) => void copied.push({ from, to }),
}));

const trimmed = vi.hoisted(
  () => [] as { dir: string; platform: string; arch: string }[]
);
vi.mock("../scripts/package-trim", async (original) => ({
  ...(await original<typeof import("../scripts/package-trim")>()),
  trimVelopackNatives: (dir: string, platform: string, arch: string) =>
    void trimmed.push({ dir, platform, arch }),
}));

const { default: config } = await import("../forge.config");

type AfterCopy = (
  buildPath: string,
  electronVersion: string,
  platform: string,
  arch: string,
  done: (error?: Error) => void
) => void;

// The per-triple packages resolve only where they are installed: the macOS arm64 build machines.
describe.runIf(process.platform === "darwin" && process.arch === "arm64")(
  "the packaged app",
  () => {
    it("carries in node_modules the installed packages loaded outside the bundle, and the station's natives as resources", async () => {
      const buildPath = join(tmpdir(), "comma-forge-config", "app");
      const afterCopy = config.packagerConfig?.afterCopy?.[0] as AfterCopy;
      await new Promise<void>((resolve, reject) =>
        afterCopy(buildPath, "0.0.0", "darwin", "arm64", (error) =>
          error ? reject(error) : resolve()
        )
      );
      const names = [
        "velopack",
        "@neon-rs/load",
        "@recappi/sdk",
        "@recappi/sdk-darwin-arm64",
      ];
      expect(copied.map(({ to }) => to)).toEqual(
        names.map((name) => join(buildPath, "node_modules", ...name.split("/")))
      );
      expect(
        copied.map(
          ({ from }) =>
            (
              JSON.parse(readFileSync(join(from, "package.json"), "utf8")) as {
                name: string;
              }
            ).name
        )
      ).toEqual(names);
      // Only the target's velopack binary goes along (package-trim.ts).
      expect(trimmed).toEqual([
        {
          dir: join(buildPath, "node_modules", "velopack"),
          platform: "darwin",
          arch: "arm64",
        },
      ]);
      // The station the app carries, with the mesh addon the core's endpoint is on (build-native.ts).
      expect(config.packagerConfig?.extraResource).toContain("dist/native");
    });
  }
);

describe("the packaged Info.plist", () => {
  it("says why the Agent asks for Documents, Desktop and Downloads, so macOS asks for Comma when the station first opens them", () => {
    const info = config.packagerConfig?.extendInfo as Record<string, unknown>;
    for (const key of [
      "NSDocumentsFolderUsageDescription",
      "NSDesktopFolderUsageDescription",
      "NSDownloadsFolderUsageDescription",
    ])
      expect(info[key], key).toEqual(expect.stringMatching(/\S/));
  });

  it("sets packagerConfig.appVersion from COMMA_PACK_VERSION for production releases", async () => {
    const previousFlavor = process.env.COMMA_BUILD_FLAVOR;
    const previousVersion = process.env.COMMA_PACK_VERSION;
    try {
      process.env.COMMA_BUILD_FLAVOR = "prod";
      process.env.COMMA_PACK_VERSION = "1.0.23";
      vi.resetModules();
      const { default: prodConfig } = await import("../forge.config");
      expect(prodConfig.packagerConfig?.appVersion).toBe("1.0.23");
      expect(prodConfig.packagerConfig?.win32metadata?.CompanyName).toEqual(
        expect.stringMatching(/\S/)
      );
    } finally {
      if (previousFlavor === undefined) delete process.env.COMMA_BUILD_FLAVOR;
      else process.env.COMMA_BUILD_FLAVOR = previousFlavor;
      if (previousVersion === undefined) delete process.env.COMMA_PACK_VERSION;
      else process.env.COMMA_PACK_VERSION = previousVersion;
      vi.resetModules();
    }
  });

  it("sets win32metadata.CompanyName and author for staging releases", async () => {
    const previousFlavor = process.env.COMMA_BUILD_FLAVOR;
    const previousVersion = process.env.COMMA_PACK_VERSION;
    try {
      process.env.COMMA_BUILD_FLAVOR = "staging";
      process.env.COMMA_PACK_VERSION = "1.0.22-staging.280";
      vi.resetModules();
      const { default: stagingConfig } = await import("../forge.config");
      expect(stagingConfig.packagerConfig?.appVersion).toBe("1.0.22-staging.280");
      expect(stagingConfig.packagerConfig?.win32metadata?.CompanyName).toEqual(
        expect.stringMatching(/\S/)
      );
      const pkg = JSON.parse(
        readFileSync(join(import.meta.dirname, "..", "package.json"), "utf8")
      ) as { author?: string };
      expect(pkg.author).toEqual(expect.stringMatching(/\S/));
    } finally {
      if (previousFlavor === undefined) delete process.env.COMMA_BUILD_FLAVOR;
      else process.env.COMMA_BUILD_FLAVOR = previousFlavor;
      if (previousVersion === undefined) delete process.env.COMMA_PACK_VERSION;
      else process.env.COMMA_PACK_VERSION = previousVersion;
      vi.resetModules();
    }
  });
});
