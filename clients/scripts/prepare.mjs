import { spawn } from "node:child_process";
import { once } from "node:events";

// The catalogs and the native bridge have separate inputs and outputs.
// Wait for both writers even when one fails.
async function generate(script, cwd) {
  const child = spawn(process.execPath, [script], { cwd, stdio: "inherit" });
  const [code] = await once(child, "exit");
  if (code !== 0) process.exitCode = code ?? 1;
}

await Promise.all([
  generate("scripts/compile.mjs", "packages/i18n"),
  generate("scripts/generate-native-capability-artifacts.mjs", "."),
]);
