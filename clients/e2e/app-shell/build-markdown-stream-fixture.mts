import { resolve } from "node:path";
import { buildBuiltFixture } from "../helpers/built-fixture.ts";
import { createMarkdownStreamFixtureConfig } from "./markdown-stream-fixture.ts";

const outDir = process.argv[2]?.trim();
if (!outDir) throw new Error("Specify a directory for the Markdown stream fixture.");
await buildBuiltFixture(
  createMarkdownStreamFixtureConfig(resolve(import.meta.dirname, "../..")),
  outDir
);
