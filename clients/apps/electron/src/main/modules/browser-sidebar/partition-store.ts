import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";

interface PartitionStoreSnapshot {
  byAccount: Record<string, string[]>;
}

function normalizeIds(ids: readonly unknown[]): string[] {
  const seen = new Set<string>();
  const result: string[] = [];
  for (const id of ids) {
    if (typeof id !== "string") continue;
    const trimmed = id.trim();
    if (!trimmed || seen.has(trimmed)) continue;
    seen.add(trimmed);
    result.push(trimmed);
  }
  return result;
}

/**
 * Tracks which Team workspace browser partitions have existed on this device
 * per account so that when a member is removed or unbound from a Team
 * workspace (even while the app was closed), its Electron browser partition
 * is purged on the next ready workspace list.
 */
export class TeamBrowserPartitionStore {
  readonly #filePath: string;
  #loaded = false;
  #snapshot: PartitionStoreSnapshot = { byAccount: {} };
  #writeTail: Promise<void> = Promise.resolve();

  constructor(filePath: string) {
    this.#filePath = filePath;
  }

  async #ensureLoaded(): Promise<void> {
    if (this.#loaded) return;
    this.#loaded = true;
    try {
      const raw = await readFile(this.#filePath, "utf8");
      const parsed = JSON.parse(raw) as { byAccount?: unknown } | null;
      if (parsed && typeof parsed.byAccount === "object" && parsed.byAccount !== null) {
        const next: Record<string, string[]> = {};
        for (const [account, ids] of Object.entries(
          parsed.byAccount as Record<string, unknown>
        )) {
          if (Array.isArray(ids)) {
            next[account] = normalizeIds(ids);
          }
        }
        this.#snapshot = { byAccount: next };
      }
    } catch {
      this.#snapshot = { byAccount: {} };
    }
  }

  #persist(): Promise<void> {
    const payload = `${JSON.stringify(this.#snapshot)}\n`;
    const tempPath = `${this.#filePath}.tmp`;
    this.#writeTail = this.#writeTail
      .then(async () => {
        await mkdir(dirname(this.#filePath), { recursive: true, mode: 0o700 });
        await writeFile(tempPath, payload, { mode: 0o600 });
        await rename(tempPath, this.#filePath);
      })
      .catch(() => undefined);
    return this.#writeTail;
  }

  async record(accountKey: string, workspaceId: string): Promise<void> {
    const trimmed = workspaceId.trim();
    if (!accountKey || !trimmed) return;
    await this.#ensureLoaded();
    const existing = this.#snapshot.byAccount[accountKey] ?? [];
    if (existing.includes(trimmed)) return;
    this.#snapshot.byAccount[accountKey] = [...existing, trimmed];
    await this.#persist();
  }

  /**
   * Reconciles the account's active Team workspace IDs against previously
   * recorded ones and returns the IDs that are no longer present (unbound,
   * suspended, or removed).
   */
  async reconcile(
    accountKey: string,
    activeTeamWorkspaceIds: readonly string[]
  ): Promise<string[]> {
    if (!accountKey) return [];
    await this.#ensureLoaded();
    const previous = this.#snapshot.byAccount[accountKey] ?? [];
    const next = normalizeIds(activeTeamWorkspaceIds);
    const nextSet = new Set(next);
    const removed = previous.filter((id) => !nextSet.has(id));
    const changed =
      removed.length > 0 ||
      next.length !== previous.length ||
      next.some((id, index) => previous[index] !== id);
    if (changed) {
      this.#snapshot.byAccount[accountKey] = next;
      await this.#persist();
    }
    return removed;
  }

  async listAllWorkspaceIds(): Promise<string[]> {
    await this.#ensureLoaded();
    const all = new Set<string>();
    for (const ids of Object.values(this.#snapshot.byAccount)) {
      for (const id of ids) all.add(id);
    }
    return Array.from(all);
  }

  async flush(): Promise<void> {
    await this.#writeTail;
  }
}
