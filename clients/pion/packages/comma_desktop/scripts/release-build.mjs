#!/usr/bin/env node
// Writes a release's build.json beside its archive, as pion-release and publish-release.mjs read it.
//   node release-build.mjs --file <archive> --version <version> --version-code <n>
import { statSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";

const args = Object.fromEntries(Array.from({ length: Math.ceil((process.argv.length - 2) / 2) }, (_, i) => process.argv.slice(2 + i * 2, 4 + i * 2)));
const { "--file": file, "--version": version, "--version-code": code } = args;
if (!file || !version || !/^[1-9][0-9]{0,9}$/.test(code ?? "") || Number(code) > 2147483647) {
  console.error("release-build: --file, --version and --version-code (1 to 2147483647) are needed");
  process.exit(2);
}
if (!statSync(file).size) throw new Error(`${file} is empty`);
const text = `${JSON.stringify({ version, build: Number(code), file: basename(file) }, null, 2)}\n`;
writeFileSync(join(dirname(file), "build.json"), text);
process.stdout.write(text);
