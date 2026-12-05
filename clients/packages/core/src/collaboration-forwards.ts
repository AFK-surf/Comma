// Sending one Message of the account's own Router chat or Task into a Team Workspace's Task together
// (`Comma.CollaborationForwards` on the server): the Tasks it can go to, and the send. The copy goes one way: its
// words and the files an Agent attached, nothing that leads back to the source.
//
// Each call is one answer for the send dialog: nothing is kept or polled here.
//
// Bounds: `collaborations.forwardTargets` reads, for each Team Workspace the source may send into (the source's own
// when it is one, else each Team Workspace of the account: a handful), one list of its memberships (at most 100 rows)
// and one page of its Tasks (at most 50) for the ones it hosts. A send is one request.
import { CoreError, Priority } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import { collaborationSchema } from "./collaborations.ts";
import type { Workspace } from "./comma/schemas.ts";
import { type CollaborationForwardTarget, FORWARD_NOTE_MAX_CHARS } from "./contract.ts";
import type { Ctx } from "./ctx.ts";
import type { Workspaces } from "./workspaces.ts";

/** The page of a Workspace's Tasks read for the Tasks together it hosts. */
const HOSTED_PAGE = 50;
/** The first people of a Task named with it, as a Task list's `together`. */
const PEOPLE_MAX = 8;
/** As the server: a Task in one of these takes nothing more. */
const CLOSED = new Set(["cancelled", "archived", "deleted"]);
/** The server's own bounds (`Comma.CollaborationForwards`). */
const ATTACHMENTS_MAX = 20;
const REQUEST_ID_MAX_BYTES = 128;

const hostedPageSchema = z
  .object({
    data: z.array(
      z
        .object({
          id: z.string(),
          group_id: z.string(),
          title: z.string(),
          status: z.string(),
          together: z.array(z.string()).optional(),
          together_count: z.number().int().nonnegative().optional(),
          created_at: z.number().optional(),
          updated_at: z.number().optional(),
        })
        .strip()
    ),
  })
  .strip();

const membershipsSchema = z.object({ data: z.array(collaborationSchema) }).strip();

/** Seconds or milliseconds since the epoch, as milliseconds. */
const epochMs = (at: number | null | undefined): number =>
  at == null ? 0 : at > 0 && at < 10_000_000_000 ? at * 1_000 : at;

const required = (given: Record<string, unknown>, key: string): string => {
  const value = given[key];
  if (typeof value !== "string" || value === "" || value.length > 256)
    throw CoreError.invalid(`${key} is required`);
  return value;
};

/**
 * The Team Workspaces a Message of `source` may go into: the source itself when it is one; from the person's own
 * Workspace, each of their Team Workspaces. A guest's Workspace is not theirs to send from.
 */
function teamDestinations(list: readonly Workspace[], source: string): Workspace[] {
  const from = list.find((workspace) => workspace.id === source);
  if (!from || from.kind === "guest") return [];
  if (from.kind === "team") return [from];
  return list.filter((workspace) => workspace.kind === "team");
}

/** Gives the core its calls for sending a Message into a Task together. */
export function collaborationForwards(ctx: Ctx, workspaces: Workspaces): void {
  const read = <S extends z.ZodType>(account: Account, path: string, schema: S) =>
    ctx.api.request(account, "GET", path, schema);

  /** The Tasks together of Team Workspace `team` the account hosts or is an active member of, still open. */
  const targetsOf = (account: Account, team: Workspace) =>
    Effect.all(
      [
        read(
          account,
          route`/v1/comma/collaborations?workspace_id=${team.id}`,
          membershipsSchema
        ),
        read(
          account,
          `${route`/v1/comma/groups/${team.group_id}/conversations`}?limit=${HOSTED_PAGE}`,
          hostedPageSchema
        ),
      ],
      { concurrency: 2 }
    ).pipe(
      Effect.map(([memberships, hosted]): CollaborationForwardTarget[] => [
        ...memberships.data
          .filter((item) => item.status === "active")
          .map((item) => ({
            groupId: item.task.group_id,
            taskId: item.task.id,
            // Opened in the account's own Workspace: only the Task itself is the host's.
            workspaceId: team.id,
            title: item.title,
            // Its people besides its host, and the host.
            memberCount: (item.member_count ?? item.members.length) + 1,
            people: [
              item.host,
              ...item.members
                .filter((member) => member.status === "active")
                .map((member) => member.person),
            ]
              .flatMap((person) =>
                person
                  ? [
                      {
                        id: person.id,
                        name: person.name,
                        avatar: person.avatar_id
                          ? {
                              source: "collaboration-avatar" as const,
                              group: item.task.group_id,
                              task: item.task.id,
                              user: person.id,
                              revision: person.avatar_id,
                            }
                          : null,
                      },
                    ]
                  : []
              )
              .slice(0, PEOPLE_MAX),
            hosted: false,
            activeAt: epochMs(item.invited_at),
          })),
        ...hosted.data
          .filter(
            (task) => (task.together?.length ?? 0) > 0 && !CLOSED.has(task.status)
          )
          .map((task) => ({
            groupId: task.group_id,
            taskId: task.id,
            workspaceId: team.id,
            title: task.title,
            memberCount: task.together_count ?? (task.together?.length ?? 0) + 1,
            people: (task.together ?? [])
              .slice(0, PEOPLE_MAX)
              .map((id) => ({ id, name: null, avatar: null })),
            hosted: true,
            activeAt: epochMs(task.updated_at ?? task.created_at),
          })),
      ])
    );

  ctx.kernel.calls({
    "collaborations.forwardTargets": {
      run: (p) => {
        const source = required((p ?? {}) as Record<string, unknown>, "workspace");
        return ctx.session.account().pipe(
          Effect.flatMap((account) => {
            const list = workspaces.list(account);
            return (
              list === null
                ? workspaces.refresh(Priority.shown).pipe(
                    Effect.ignore,
                    Effect.map(() => workspaces.list(account))
                  )
                : Effect.succeed(list)
            ).pipe(
              Effect.flatMap((known) =>
                Effect.forEach(
                  teamDestinations(known ?? [], source),
                  (team) => targetsOf(account, team),
                  { concurrency: 2 }
                )
              )
            );
          }),
          Effect.map((lists) => {
            // One Task once, whichever Workspace's list named it; the latest first.
            const seen = new Set<string>();
            const targets = lists
              .flat()
              .toSorted((a, b) => b.activeAt - a.activeAt)
              .filter((target) => {
                const key = `${target.groupId}/${target.taskId}`;
                if (seen.has(key)) return false;
                seen.add(key);
                return true;
              });
            return { targets };
          })
        );
      },
    },
    "collaborations.forward": {
      doing: true,
      run: (p) => {
        const given = (p ?? {}) as Record<string, unknown>;
        const [group, task, sourceGroup, sourceConversation, sourceMessage, key] = (
          [
            "group",
            "task",
            "sourceGroup",
            "sourceConversation",
            "sourceMessage",
            "key",
          ] as const
        ).map((name) => required(given, name)) as [
          string,
          string,
          string,
          string,
          string,
          string,
        ];
        if (new TextEncoder().encode(key).length > REQUEST_ID_MAX_BYTES)
          throw CoreError.invalid(`key is at most ${REQUEST_ID_MAX_BYTES} bytes`);
        const note = given.note;
        if (
          note !== undefined &&
          (typeof note !== "string" || [...note.trim()].length > FORWARD_NOTE_MAX_CHARS)
        )
          throw CoreError.invalid(
            `note is text of at most ${FORWARD_NOTE_MAX_CHARS} characters`
          );
        const attachments = given.attachments;
        if (
          attachments !== undefined &&
          (!Array.isArray(attachments) ||
            attachments.length > ATTACHMENTS_MAX ||
            attachments.some(
              (index) => !Number.isInteger(index) || (index as number) < 0
            ))
        )
          throw CoreError.invalid(`attachments is at most ${ATTACHMENTS_MAX} indexes`);
        const body = {
          source_group_id: sourceGroup,
          source_conversation_id: sourceConversation,
          source_message_id: sourceMessage,
          client_request_id: key,
          ...(typeof note === "string" && note.trim() ? { note: note.trim() } : {}),
          // None named: every file it carries goes; an empty list: none does.
          ...(attachments === undefined
            ? {}
            : attachments.length === 0
              ? { include_attachments: false }
              : { attachment_ids: attachments }),
        };
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "POST",
              `${route`/v1/comma/collaborations/${group}/${task}`}/forwards`,
              z.object({}).strip(),
              body
            )
          ),
          // A body too large for a proxy before the server says it in its own words.
          Effect.mapError((error) =>
            error.status === 413 && error.code !== "file_too_large"
              ? new CoreError("file_too_large", error.message, 413, error.detail)
              : error
          ),
          Effect.as(null)
        );
      },
    },
  });
}
