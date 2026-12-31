import { createHash } from "node:crypto";
import { join } from "node:path";

export function carrierSocketPath(
  vmmDir: string,
  uid = process.getuid?.() ?? 0
): string {
  const direct = join(vmmDir, "carrier.sock");
  if (Buffer.byteLength(direct, "utf8") <= 100) return direct;
  const hash = createHash("sha256").update(vmmDir).digest("hex").slice(0, 12);
  return `/tmp/comma-vmm-${uid}-${hash}/carrier.sock`;
}
