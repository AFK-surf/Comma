// Read-only snapshots of Feishu or Lark documents in a Team Workspace's Task together (`CommaWeb.CollaborationDocImports`
// on the server). One is one file in the Task's imports folder, `doc-<provider>-<doc_token>.md`, whose front matter the
// server writes (`doc-snapshots.ts`). The Task's file list shows each as one snapshot, read from that front matter.
//
// - `collaborations.importDocSnapshot`: the person imports the document at a link with their own Feishu or Lark
//   sign-in of their Team Workspace; importing the same document again refreshes it.
// - `collaborations.deleteDocSnapshot`: its importer or the host removes it, a closed Task's too.
//
// Bounds: a Task's file list reads the front matter of at most `MAX_DOC_SNAPSHOTS` files, a few at a time, each its
// first `HEADER_BYTES` only, and again only when a file's size changed or this window wrote or removed it; each call is
// one request, made when the person asks.
import { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import { collaborationTaskPath } from "./collaborations.ts";
import type { TaskDocSnapshot, TaskFile } from "./contract.ts";
import type { Ctx } from "./ctx.ts";
import {
  type DocSnapshotHeader,
  docSnapshotSlug,
  parseDocSnapshotHeader,
} from "./doc-snapshots.ts";
import type { TaskRef } from "./task-ref.ts";

/** The most snapshots a Task's list reads the front matter of; more stay plain files. */
export const MAX_DOC_SNAPSHOTS = 20;
/** What a snapshot's front matter takes at most: its title and link are each one line. */
const HEADER_BYTES = 16 * 1024;
/** Front matter read, by path and size: a list read again reads only what changed. */
const headers = new WeakMap<
  Ctx,
  Map<string, { size: number; header: DocSnapshotHeader | null }>
>();
const HEADERS_KEPT = 200;

/**
 * The Task's folder `files` as a list of files and the document snapshots among them: each snapshot file leaves the
 * list, shown by its front matter (or, when that does not read, by its provider and token).
 */
export function withDocSnapshots(
  ctx: Ctx,
  account: Account,
  task: TaskRef,
  files: readonly TaskFile[],
  host: boolean
): Effect.Effect<{ files: TaskFile[]; snapshots: TaskDocSnapshot[] }> {
  const found = files
    .filter((file) => file.path && docSnapshotSlug(file.path) !== null)
    .slice(0, MAX_DOC_SNAPSHOTS);
  const shown = new Set(found);
  return Effect.forEach(
    found,
    (file) =>
      snapshotHeader(ctx, account, task, file).pipe(
        Effect.map((header) => docSnapshot(file, header, host, account.userId))
      ),
    { concurrency: 4 }
  ).pipe(
    Effect.map((snapshots) => ({
      files: files.filter((file) => !shown.has(file)),
      snapshots,
    }))
  );
}

/** The front matter of a snapshot file, from its first bytes only; null when it does not read. */
function snapshotHeader(
  ctx: Ctx,
  account: Account,
  task: TaskRef,
  file: TaskFile
): Effect.Effect<DocSnapshotHeader | null> {
  let kept = headers.get(ctx);
  if (!kept) headers.set(ctx, (kept = new Map()));
  const known = kept.get(file.path!);
  if (known && known.size === file.size) return Effect.succeed(known.header);
  return ctx.api
    .raw(
      account,
      "GET",
      `${collaborationTaskPath(task)}/files?${new URLSearchParams({ path: file.path! })}`,
      { headers: [["range", `bytes=0-${HEADER_BYTES - 1}`]] }
    )
    .pipe(
      Effect.map((response) =>
        parseDocSnapshotHeader(
          new TextDecoder().decode(response.body.subarray(0, HEADER_BYTES))
        )
      ),
      Effect.tap((header) =>
        Effect.sync(() => {
          if (kept.size >= HEADERS_KEPT) kept.delete(kept.keys().next().value!);
          kept.set(file.path!, { size: file.size, header });
        })
      ),
      Effect.orElseSucceed(() => null)
    );
}

function docSnapshot(
  file: TaskFile,
  header: DocSnapshotHeader | null,
  host: boolean,
  self: string
): TaskDocSnapshot {
  const slug = docSnapshotSlug(file.path!)!;
  const importedBy = header?.importedBy ?? null;
  return {
    slug,
    provider: header?.provider ?? (slug.startsWith("lark-") ? "lark" : "feishu"),
    title: header?.title ?? null,
    sourceUrl: header?.sourceUrl ?? null,
    importedBy,
    importedAt: header?.importedAt ?? null,
    removable: host || (importedBy !== null && importedBy === self),
    file,
  };
}

/** A document snapshot's `<provider>-<doc_token>`, as the server's route takes it. */
const DOC_SLUG = /^(feishu|lark)-[A-Za-z0-9_-]{8,64}$/;

/** A call's Task: `group` and `task`, both required. */
function taskOf(p: unknown): TaskRef {
  const given = (p ?? {}) as Record<string, unknown>;
  const [groupId, conversationId] = (["group", "task"] as const).map((key) => {
    const value = given[key];
    if (typeof value !== "string" || value === "")
      throw CoreError.invalid(`${key} is required`);
    return value;
  }) as [string, string];
  return { groupId, conversationId };
}

export function registerDocSnapshots(ctx: Ctx): void {
  /** The snapshot was written or removed: its front matter is read again, whatever its size. */
  const forget = (path: string) => headers.get(ctx)?.delete(path);
  ctx.kernel.calls({
    // The Task's files are read again by the surface that asked.
    "collaborations.importDocSnapshot": {
      doing: true,
      run: (p) => {
        const task = taskOf(p);
        const url = (p as { url?: unknown } | null)?.url;
        if (typeof url !== "string" || url.trim() === "")
          throw CoreError.invalid("url is required");
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "POST",
              `${collaborationTaskPath(task)}/doc-imports`,
              z
                .object({
                  path: z.string(),
                  title: z.string().nullable().catch(null),
                })
                .strip(),
              { url: url.trim() }
            )
          ),
          Effect.tap(({ path }) => Effect.sync(() => forget(path)))
        );
      },
    },
    "collaborations.deleteDocSnapshot": {
      doing: true,
      run: (p) => {
        const task = taskOf(p);
        const slug = (p as { slug?: unknown } | null)?.slug;
        if (typeof slug !== "string" || !DOC_SLUG.test(slug))
          throw CoreError.invalid("slug is <provider>-<doc_token>");
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "DELETE",
              `${collaborationTaskPath(task)}${route`/doc-imports/${slug}`}`,
              z.object({ removed: z.boolean() }).strip()
            )
          ),
          Effect.tap(() =>
            Effect.sync(() => {
              for (const path of headers.get(ctx)?.keys() ?? [])
                if (docSnapshotSlug(path) === slug) forget(path);
            })
          ),
          Effect.as(null)
        );
      },
    },
  });
}
