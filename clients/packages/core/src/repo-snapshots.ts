// Read-only GitHub repository snapshots in a Team Workspace's Task together (`CommaWeb.CollaborationRepoSnapshots` on
// the server). One is two files in the Task's imports folder: `repo-<owner>__<repo>.tar.gz` and its metadata,
// `repo-<owner>__<repo>.json`. The Task's file list shows each pair as one snapshot, read from its metadata file.
//
// - `collaborations.importRepoSnapshot`: the person imports `owner/repo` at `ref` with their own Team Workspace's
//   GitHub connection; importing the same repository again replaces it.
// - `collaborations.deleteRepoSnapshot`: its importer or the host removes it.
// - `collaborations.previewRepoSnapshotPr`: the server's diff of a sandbox's change (`changes.tar.gz` and the
//   `deleted.txt` beside it, which the Worker copies into the Task's folder) against a snapshot.
// - `collaborations.createRepoSnapshotPr`: the person opens a pull request of the change they reviewed, with their
//   own GitHub account; the server refuses it (`proposal_changed`) when the change is no longer what was reviewed.
//
// Bounds: a Task's file list reads at most `MAX_SNAPSHOTS` metadata files, a few at a time, each at most 64 KB; each
// call is one request, made when the person asks.
import { lazySchema } from "@comma/chat-contract";
import { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import { collaborationTaskPath } from "./collaborations.ts";
import type {
  RepoSnapshot,
  RepoSnapshotChanges,
  RepoSnapshotPrFile,
  RepoSnapshotPrPreview,
  TaskFile,
} from "./contract.ts";
import type { Ctx } from "./ctx.ts";
import type { TaskRef } from "./task-ref.ts";

/** The most snapshots a Task's list reads the metadata of. */
export const MAX_SNAPSHOTS = 20;
const METADATA_BYTES = 64 * 1024;

const metadataSchema = lazySchema(() =>
  z
    .object({
      owner: z.string().min(1).max(100),
      repo: z.string().min(1).max(100),
      ref: z.string().min(1).max(255),
      base_sha: z.string().min(1).max(64),
      size_bytes: z.number().int().nonnegative(),
      imported_by: z.string(),
      imported_at: z.string(),
    })
    .strip()
);

/** A snapshot file's `<owner>__<repo>` and kind, when it is in Task `task`'s imports folder. */
function snapshotFile(
  task: string,
  path: string
): { slug: string; kind: "tarball" | "metadata" } | null {
  const prefix = `/task/${task}/imports/repo-`;
  if (!path.startsWith(prefix)) return null;
  const name = path.slice(prefix.length);
  if (name.includes("/")) return null;
  if (name.endsWith(".tar.gz"))
    return { slug: name.slice(0, -".tar.gz".length), kind: "tarball" };
  if (name.endsWith(".json"))
    return { slug: name.slice(0, -".json".length), kind: "metadata" };
  return null;
}

/**
 * The Task's folder `files` as a list of files and the repository snapshots among them: each tarball whose metadata
 * reads is one snapshot, and both of its files leave the list. A pair whose metadata does not read stays two files.
 */
export function withRepoSnapshots(
  ctx: Ctx,
  account: Account,
  task: TaskRef,
  files: readonly TaskFile[],
  host: boolean
): Effect.Effect<{ files: TaskFile[]; snapshots: RepoSnapshot[] }> {
  const tarballs = new Map<string, TaskFile>();
  const metadata = new Map<string, TaskFile>();
  for (const file of files) {
    const found = file.path ? snapshotFile(task.conversationId, file.path) : null;
    if (found) (found.kind === "tarball" ? tarballs : metadata).set(found.slug, file);
  }
  const pairs = [...tarballs.keys()]
    .filter((slug) => metadata.has(slug))
    .slice(0, MAX_SNAPSHOTS);
  return Effect.forEach(
    pairs,
    (slug) =>
      readMetadata(ctx, account, task, metadata.get(slug)!.path!).pipe(
        Effect.map((meta): RepoSnapshot | null =>
          meta
            ? {
                slug,
                owner: meta.owner,
                repo: meta.repo,
                ref: meta.ref,
                baseSha: meta.base_sha,
                sizeBytes: meta.size_bytes,
                importedBy: meta.imported_by,
                importedAt: meta.imported_at,
                file: tarballs.get(slug)!,
                removable: host || meta.imported_by === account.userId,
              }
            : null
        )
      ),
    { concurrency: 4 }
  ).pipe(
    Effect.map((read) => {
      const snapshots = read.filter((s): s is RepoSnapshot => s !== null);
      const shown = new Set(snapshots.map((s) => s.slug));
      return {
        files: files.filter((file) => {
          const found = file.path ? snapshotFile(task.conversationId, file.path) : null;
          return !found || !shown.has(found.slug);
        }),
        snapshots,
      };
    })
  );
}

/**
 * The sandbox changes in Task `task`'s folder `files`: each `changes.tar.gz` outside `imports/`, with the
 * `deleted.txt` of its folder if there is one. The Task's own top folder first, then by path.
 */
export function repoSnapshotChanges(
  task: string,
  files: readonly TaskFile[]
): RepoSnapshotChanges[] {
  const root = `/task/${task}/`;
  const paths = new Set(files.flatMap((file) => (file.path ? [file.path] : [])));
  return [...paths]
    .filter(
      (path) =>
        path.startsWith(root) &&
        !path.startsWith(`${root}imports/`) &&
        (path === `${root}changes.tar.gz` || path.endsWith("/changes.tar.gz"))
    )
    .map((changesPath) => {
      const deleted = `${changesPath.slice(0, -"changes.tar.gz".length)}deleted.txt`;
      return { changesPath, deletedPath: paths.has(deleted) ? deleted : null };
    })
    .toSorted(
      (a, b) =>
        depth(a.changesPath) - depth(b.changesPath) ||
        (a.changesPath < b.changesPath ? -1 : 1)
    );
}

const depth = (path: string) => path.split("/").length;

const previewSchema = lazySchema(() =>
  z
    .object({
      proposal_sha256: z.string().regex(/^[0-9a-f]{64}$/),
      owner: z.string(),
      repo: z.string(),
      base_ref: z.string(),
      base_sha: z.string(),
      files: z.array(
        z
          .object({
            path: z.string(),
            status: z.enum(["added", "modified", "deleted"]),
            additions: z.number().int().nonnegative().nullable().default(null),
            deletions: z.number().int().nonnegative().nullable().default(null),
            binary: z.boolean().default(false),
            truncated: z.boolean().default(false),
            patch: z.string().nullable().default(null),
          })
          .strip()
      ),
    })
    .strip()
);

const pullRequestSchema = lazySchema(() =>
  z
    .object({ pr_url: z.string(), pr_number: z.number().int(), branch: z.string() })
    .strip()
);

/** A preview as the person reviews it: the totals, and the files not shown whole, which they confirm. */
function reviewed(answer: z.output<typeof previewSchema>): RepoSnapshotPrPreview {
  const files: RepoSnapshotPrFile[] = answer.files;
  return {
    proposalSha256: answer.proposal_sha256,
    owner: answer.owner,
    repo: answer.repo,
    baseRef: answer.base_ref,
    baseSha: answer.base_sha,
    files,
    additions: files.reduce((sum, file) => sum + (file.additions ?? 0), 0),
    deletions: files.reduce((sum, file) => sum + (file.deletions ?? 0), 0),
    unshown: files
      .filter((file) => file.binary || file.truncated)
      .map((file) => file.path),
  };
}

/** The change a call names, as the server takes it. */
function changesParams(p: unknown) {
  const given = (p as { changes?: unknown } | null)?.changes as
    | { changesPath?: unknown; deletedPath?: unknown }
    | undefined;
  const changes = text(given, "changesPath", 4096);
  const deleted = given?.deletedPath;
  if (
    deleted !== null &&
    deleted !== undefined &&
    (typeof deleted !== "string" || deleted.length > 4096)
  )
    throw CoreError.invalid("changes.deletedPath is a Task file path");
  const baseSha = text(p, "baseSha", 64);
  return {
    changes_path: changes,
    ...(typeof deleted === "string" && deleted !== "" ? { deleted_path: deleted } : {}),
    base_sha: baseSha,
  };
}

/** The route of snapshot `slug` of the Task a call names, under `then`. */
function snapshotRoute(p: unknown, then: "pr-preview" | "pull-requests") {
  const task = { groupId: text(p, "group", 256), conversationId: text(p, "task", 256) };
  const slug = text(p, "slug", 202);
  return `${collaborationTaskPath(task)}${route`/repo-snapshots/${slug}/${then}`}`;
}

/** One snapshot's metadata; none when it cannot be read or is not a snapshot's. */
function readMetadata(
  ctx: Ctx,
  account: Account,
  task: TaskRef,
  path: string
): Effect.Effect<z.output<typeof metadataSchema> | null> {
  return ctx.api
    .raw(
      account,
      "GET",
      `${collaborationTaskPath(task)}/files?${new URLSearchParams({ path })}`
    )
    .pipe(
      Effect.map((response) => {
        if (response.body.byteLength > METADATA_BYTES) return null;
        try {
          const parsed = metadataSchema.safeParse(
            JSON.parse(new TextDecoder().decode(response.body))
          );
          return parsed.success ? parsed.data : null;
        } catch {
          return null;
        }
      }),
      Effect.orElseSucceed(() => null)
    );
}

const text = (raw: unknown, name: string, max: number): string => {
  const v = (raw as Record<string, unknown> | null)?.[name];
  if (typeof v !== "string" || v.trim() === "" || v.length > max)
    throw CoreError.invalid(`${name} is required`);
  return v;
};

export function registerRepoSnapshots(ctx: Ctx): void {
  ctx.kernel.calls({
    "collaborations.importRepoSnapshot": {
      doing: true,
      run: (p) => {
        const task = {
          groupId: text(p, "group", 256),
          conversationId: text(p, "task", 256),
        };
        const body = {
          owner: text(p, "owner", 100),
          repo: text(p, "repo", 100),
          ref: text(p, "ref", 255).trim(),
        };
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "POST",
              `${collaborationTaskPath(task)}/repo-snapshots`,
              z.object({ base_sha: z.string() }).loose(),
              body,
              // The server reads the whole tarball from GitHub before it answers.
              120_000
            )
          ),
          Effect.as(null)
        );
      },
    },
    "collaborations.previewRepoSnapshotPr": {
      run: (p) => {
        const path = snapshotRoute(p, "pr-preview");
        const body = changesParams(p);
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            // The server unpacks the snapshot and the change and diffs them before it answers.
            ctx.api.request(account, "POST", path, previewSchema, body, 120_000)
          ),
          Effect.map(reviewed)
        );
      },
    },
    "collaborations.createRepoSnapshotPr": {
      doing: true,
      run: (p) => {
        const path = snapshotRoute(p, "pull-requests");
        const given = (p ?? {}) as Record<string, unknown>;
        const proposal = text(p, "proposalSha256", 64);
        const branch = text(p, "branch", 200);
        const title = text(p, "title", 256).trim();
        const description = given.body;
        if (description !== undefined && typeof description !== "string")
          throw CoreError.invalid("body is text");
        const body = {
          ...changesParams(p),
          proposal_sha256: proposal,
          branch,
          title,
          ...(typeof description === "string" && description.trim() !== ""
            ? { body: description }
            : {}),
        };
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            // The server builds the change again, then makes the blobs, the commit, the branch and the pull request.
            ctx.api.request(account, "POST", path, pullRequestSchema, body, 120_000)
          ),
          Effect.map((made) => ({
            url: made.pr_url,
            number: made.pr_number,
            branch: made.branch,
          }))
        );
      },
    },
    "collaborations.deleteRepoSnapshot": {
      doing: true,
      run: (p) => {
        const task = {
          groupId: text(p, "group", 256),
          conversationId: text(p, "task", 256),
        };
        const slug = text(p, "slug", 202);
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "DELETE",
              `${collaborationTaskPath(task)}${route`/repo-snapshots/${slug}`}`,
              z.object({ removed: z.boolean() }).loose()
            )
          ),
          Effect.as(null)
        );
      },
    },
  });
}
