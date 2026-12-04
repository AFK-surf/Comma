// Task files (`taskFiles.list`): the files and images Agents attached to a Group's Tasks, as Comma's index answers
// them, newest first. The page asks; nothing is kept here. A file's bytes are its Message's attachment (`files.read`
// with source `attachment`). A Task a station hosts (`hosted`) has none here. A Team Workspace's Task together lists its
// repository snapshots (repo-snapshots.ts) and document snapshots (doc-imports.ts) apart.
//
// Bounds: each call is one request of at most 200 files, and for a Team Workspace's Task together the reads of its
// snapshots' metadata (`MAX_SNAPSHOTS`, `MAX_DOC_SNAPSHOTS`).
import { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import { taskFilesPageSchema } from "./comma/schemas.ts";
import type { TaskFile, TaskFilesValue } from "./contract.ts";
import type { Ctx } from "./ctx.ts";
import type { TaskRef } from "./task-ref.ts";
import { collaborationTaskPath, isTaskTogether } from "./collaborations.ts";
import { withDocSnapshots } from "./doc-imports.ts";
import { repoSnapshotChanges, withRepoSnapshots } from "./repo-snapshots.ts";
import { z } from "zod";

const PAGE = 200;

/** One page of the Group's Task files; `conversation`: only that Task's, `query`: names that contain it. */
export function listTaskFiles(
  ctx: Ctx,
  account: Account,
  group: string,
  options: { conversation?: string; cursor?: string; query?: string; limit?: number }
): Effect.Effect<TaskFilesValue, CoreError> {
  const params = new URLSearchParams({ limit: String(options.limit ?? PAGE) });
  if (options.conversation) params.set("conversation_id", options.conversation);
  if (options.cursor) params.set("cursor", options.cursor);
  if (options.query) params.set("q", options.query);
  return ctx.api
    .request(
      account,
      "GET",
      `${route`/v1/comma/groups/${group}/task-files`}?${params}`,
      taskFilesPageSchema
    )
    .pipe(
      Effect.map(
        (page): TaskFilesValue => ({
          status: "ready",
          files: page.data,
          nextCursor: page.next_cursor,
        })
      )
    );
}

const taskFolderSchema = z
  .object({
    files: z.array(
      z
        .object({
          path: z.string(),
          name: z.string(),
          size: z.number(),
          uploaded: z.boolean(),
        })
        .strip()
    ),
  })
  .strip();

const IMAGE = /\.(png|jpe?g|gif|webp)$/i;

/**
 * A Task together's files: what its people and its Worker put in its own folder, newest upload first, read by its host
 * or a member through the Task's own route. At most 400.
 */
function listTaskFolder(
  ctx: Ctx,
  account: Account,
  task: TaskRef,
  snapshots: TeamImportScope | null
): Effect.Effect<TaskFilesValue, CoreError> {
  const listed = ctx.api
    .request(account, "GET", `${collaborationTaskPath(task)}/files`, taskFolderSchema)
    .pipe(
      Effect.map(({ files }): TaskFile[] =>
        files.map((file) => ({
          conversation_id: task.conversationId,
          task_title: "",
          message_id: "",
          seq: 0,
          index: 0,
          type: IMAGE.test(file.name) ? "image" : "file",
          file_name: file.name,
          mime_type: null,
          size: file.size,
          created_at: 0,
          path: file.path,
        }))
      )
    );
  if (!snapshots)
    return listed.pipe(
      Effect.map(
        (files): TaskFilesValue => ({ status: "ready", files, nextCursor: null })
      )
    );
  return listed.pipe(
    Effect.flatMap((files) =>
      withRepoSnapshots(ctx, account, task, files, snapshots.host)
    ),
    Effect.flatMap((repos) =>
      withDocSnapshots(ctx, account, task, repos.files, snapshots.host).pipe(
        Effect.map((docs): TaskFilesValue => {
          const changes = repoSnapshotChanges(task.conversationId, docs.files);
          return {
            status: "ready",
            files: docs.files,
            nextCursor: null,
            repoSnapshots: {
              workspaceId: snapshots.workspace,
              snapshots: repos.snapshots,
              ...(changes.length > 0 ? { changes } : {}),
            },
            docImports: { host: snapshots.host, snapshots: docs.snapshots },
          };
        })
      )
    )
  );
}

/** Where the person imports a Task's read-only snapshots from (`Collaborations.teamImportScope`). */
type TeamImportScope = { workspace: string; host: boolean };

/** Whether the server is still indexing the files of older Messages (503 `task_files_indexing`). */
export const indexing = (error: CoreError) =>
  error.status === 503 && error.code === "task_files_indexing";

export function registerTaskFiles(
  ctx: Ctx,
  hosted: () => { owns(conversation: string): boolean } | undefined,
  teamImportScope: (task: TaskRef) => TeamImportScope | null = () => null
): void {
  ctx.kernel.calls({
    "taskFiles.list": {
      cancellable: true,
      run: (p) => {
        const raw = p as {
          group?: unknown;
          conversation?: unknown;
          cursor?: unknown;
        } | null;
        if (typeof raw?.group !== "string" || raw.group === "")
          throw CoreError.invalid("group is required");
        const conversation =
          typeof raw.conversation === "string" ? raw.conversation : "";
        const cursor = typeof raw.cursor === "string" ? raw.cursor : "";
        const group = raw.group;
        if (conversation && hosted()?.owns(conversation))
          return Effect.succeed<TaskFilesValue>({
            status: "ready",
            files: [],
            nextCursor: null,
          });
        const task = conversation
          ? { groupId: group, conversationId: conversation }
          : undefined;
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            task && isTaskTogether(ctx, task)
              ? listTaskFolder(ctx, account, task, teamImportScope(task))
              : listTaskFiles(ctx, account, group, {
                  ...(conversation ? { conversation } : {}),
                  ...(cursor ? { cursor } : {}),
                })
          ),
          Effect.catch((error: CoreError) =>
            Effect.succeed<TaskFilesValue>({
              status: indexing(error) ? "indexing" : "error",
              files: [],
              nextCursor: null,
            })
          )
        );
      },
    },
  });
}
