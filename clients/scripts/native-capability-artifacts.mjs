// Makes the native capability artifacts from capability-leaves.ts. They are
// build output, not tracked: typecheck, check:foundation, `prepare`, every
// Vite build and every Vitest run make them first (nativeCapabilityArtifacts).
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { format, resolveConfig } from "prettier";
import {
  collectNativeCapabilityEntries,
  createRelativeImportSpecifierResolver,
  renderNativeCapabilityArtifacts,
  renderNativeCapabilityMainArtifacts,
} from "./generate-native-capability-artifacts-lib.mjs";

const clientsRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const sourceFile = path.join(
  clientsRoot,
  "packages/native-bridge/src/capability-leaves.ts"
);
export const nativeCapabilityArtifactFiles = {
  bridge: path.join(
    clientsRoot,
    "packages/native-bridge/src/generated/native-capability-artifacts.ts"
  ),
  main: path.join(
    clientsRoot,
    "apps/electron/src/main/generated/native-capability-main-artifacts.ts"
  ),
};

const formatted = async (file, source) =>
  format(source, { ...(await resolveConfig(file)), parser: "typescript" });

const read = (file) => {
  try {
    return readFileSync(file, "utf8");
  } catch {
    return undefined;
  }
};

let ensured;

/**
 * Writes the artifacts where they differ from what the leaves make, each in one
 * rename, so builds that start together never read a half-written file. Once per
 * process: every Vitest project resolves its own config. Returns the files it wrote.
 */
export function ensureNativeCapabilityArtifacts() {
  ensured ??= writeArtifacts();
  return ensured;
}

async function writeArtifacts() {
  const entries = collectNativeCapabilityEntries(
    readFileSync(sourceFile, "utf8"),
    sourceFile
  );
  const { bridge, main } = nativeCapabilityArtifactFiles;
  const made = [
    [bridge, await formatted(bridge, renderNativeCapabilityArtifacts(entries))],
    [
      main,
      await formatted(
        main,
        renderNativeCapabilityMainArtifacts(entries, {
          handlerModuleSpecifier: createRelativeImportSpecifierResolver({
            outputFile: main,
            sourceFile,
          }),
        })
      ),
    ],
  ];
  const wrote = [];
  for (const [file, source] of made) {
    if (read(file) === source) continue;
    mkdirSync(path.dirname(file), { recursive: true });
    const staging = `${file}.${process.pid}.tmp`;
    writeFileSync(staging, source);
    renameSync(staging, file);
    wrote.push(path.relative(clientsRoot, file));
  }
  return wrote;
}
