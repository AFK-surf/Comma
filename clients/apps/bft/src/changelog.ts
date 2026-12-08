import type { BftOrgContext } from "./api";

/**
 * What changed in one version of the dashboard, in the reader's language. The
 * server writes it from the version's code changes and sends the newest ones
 * with the organization context, newest first.
 */
export type ChangelogEntry = BftOrgContext["whats_new"][number];

const seenKey = (userId: string) => `bft.changelog.seen:${userId}`;

/**
 * The newest entry this user has already been told about, kept in this
 * browser. Storage that is blocked or full reads as nothing seen.
 */
export function readSeenEntry(storage: Storage | undefined, userId: string) {
  try {
    return storage?.getItem(seenKey(userId)) ?? null;
  } catch {
    return null;
  }
}

export function writeSeenEntry(
  storage: Storage | undefined,
  userId: string,
  entryId: string
) {
  try {
    storage?.setItem(seenKey(userId), entryId);
  } catch {
    // Without storage the notice shows again next time; nothing else breaks.
  }
}

/** The newest entry to tell the user about, or nothing when they have seen it. */
export function unseenEntry(
  entries: readonly ChangelogEntry[],
  seenId: string | null
): ChangelogEntry | undefined {
  const [newest] = entries;
  return newest && newest.id !== seenId ? newest : undefined;
}
