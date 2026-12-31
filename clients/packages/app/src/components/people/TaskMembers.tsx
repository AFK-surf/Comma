import { COLLABORATION_MAX_ADDED_PEOPLE } from "@comma/core/contract";
import {
  useCall,
  useTopic,
  type Collaboration,
  type CollaborationMember,
  type CollaborationMembership,
  type TaskRequestContact,
} from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { MoreHorizontalIcon, PlusIcon } from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuTrigger,
  menuSurfaceClasses,
} from "@comma/ui/components/menu";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { toast } from "@comma/ui/components/toast";
import { cx } from "@comma/ui/components/utils";
import { useNavigate } from "@tanstack/react-router";
import { useContext, useEffect, useState } from "react";
import { CommaAuthContext } from "../auth-context";
import {
  useActiveWorkspace,
  useIsTeamWorkspace,
  useWorkspacePreference,
} from "../activeWorkspace";
import { UserAvatar } from "../UserAvatar";
import { useAvatarUrl } from "../useProfileAvatarUrl";
import {
  Button as AriaButton,
  Dialog as AriaDialog,
  DialogTrigger,
} from "react-aria-components";
import { AvatarStack, type Face } from "./AvatarStack";
import { addMembersFailure } from "./startFailure";
import { usePeopleAvatars } from "./usePersonName";

export interface MembershipResolution {
  membership: Collaboration | undefined;
  isResolving: boolean;
  isForeignGroup: boolean;
}

/**
 * Resolves whether `conversationId` in `groupId` belongs to another Group and whether the
 * account's active collaboration membership has finished loading.
 */
export function useMembershipResolution(
  conversationId: string | undefined,
  groupId: string | undefined
): MembershipResolution {
  // The account's own Group, from the workspace the app already follows: no subscription of its own.
  const own = useActiveWorkspace()?.workspace;
  const hasIds = Boolean(conversationId && groupId);
  const isForeignGroup = Boolean(hasIds && own && own.groupId !== groupId);
  const { value } = useTopic(isForeignGroup ? { topic: "collaborations" } : null);
  const collaborationsPending =
    value === undefined || (value.items === null && !value.error);
  const isResolving = Boolean(
    hasIds && (!own || (isForeignGroup && collaborationsPending))
  );
  const membership = value?.items?.find(
    (item) => item.status === "active" && item.task.id === conversationId
  );
  return { membership, isResolving, isForeignGroup };
}

/**
 * The Task together the account joined as a member, if `conversationId` is one. Only a Task of another Group
 * (`groupId` not the account's own) can be: a Task of its own Group reads no memberships.
 */
export function useMembership(
  conversationId: string | undefined,
  groupId: string | undefined
): Collaboration | undefined {
  return useMembershipResolution(conversationId, groupId).membership;
}

/**
 * Whether a Task is a Task together, and the account's part in it: `host` (it started it), `member` (it joined), or
 * undefined for any other Task.
 */
export function useTogetherRole(
  conversationId: string | undefined,
  workspaceId: string | undefined,
  groupId: string | undefined,
  /** The Task's summary says it was started with people (`together`): only then are its people read. */
  together: boolean
): "host" | "member" | undefined {
  const membership = useMembership(conversationId, groupId);
  const hosted = useTopic(
    !membership && together && conversationId && workspaceId
      ? { topic: "taskMembers", workspace: workspaceId, task: conversationId }
      : null
  ).value?.members;
  if (membership) return "member";
  return hosted && hosted.length > 0 ? "host" : undefined;
}

type Row = {
  id: string;
  name: string;
  /** What its face shows when not its name's initials: a seat given by email shows "@". */
  face?: string;
  /** The host's view of a seat given by email: its id, which a fresh link is sent for. */
  seat?: string;
  /** The host's view of a seat given by email that a guest took by name: the address under the name. */
  email?: string;
  /** Someone in it by the emailed link, without an account. */
  guest?: boolean;
  role: "host" | CollaborationMember["status"];
};

/**
 * The people of a Task together, in its details: the host, then everyone it was started with and where they stand.
 * The host can take a member (or an invite not yet answered) out; a member can leave. Nothing shows for any other Task.
 */
export function TaskMembers({
  changes = 0,
  conversationId,
  done = false,
  groupId,
  onCloseCollaboration,
  together,
  workspaceId,
}: {
  /** How many times someone left or was taken out, as the Task says: each reads a hosted Task's people again. */
  changes?: number;
  conversationId: string;
  groupId: string | undefined;
  /** Host action to close (cancel) an open hosted collaborative Task. */
  onCloseCollaboration?: (() => Promise<void> | void) | undefined;
  /** The Task's summary says it was started with people: only then has it people to show. */
  together: boolean;
  /** The Task is done or in review: its host can start the next one with the same people from here. */
  done?: boolean;
  workspaceId: string | undefined;
}) {
  const m = useCommaMessages();
  const call = useCall();
  const navigate = useNavigate();
  const auth = useContext(CommaAuthContext);
  const self = auth?.userId;
  const membership = useMembership(conversationId, groupId);
  // A Task together in a Team Workspace bills its host's workspace and counts toward the host's monthly cap.
  const teamWorkspace = useIsTeamWorkspace();
  const [leaving, setLeaving] = useState(false);
  const [closing, setClosing] = useState(false);
  const [listOpen, setListOpen] = useState(false);
  // The list shows the picker of people to add instead (the host of a Task that takes people after it starts).
  const [adding, setAdding] = useState(false);
  const [addPending, setAddPending] = useState(false);
  // The host reads its Task's people; a member already has them in its membership.
  const hostedValue = useTopic(
    !membership && together && workspaceId
      ? { topic: "taskMembers", workspace: workspaceId, task: conversationId }
      : null
  ).value;
  const hosted = hostedValue?.members;
  // A Team Workspace's Task started with open membership: its host adds people after it starts.
  const openRoom: CollaborationMembership | null =
    !membership && hostedValue?.membership?.open === true
      ? hostedValue.membership
      : null;

  const hosting = !membership && together && Boolean(workspaceId);
  // A member who joins, declines or leaves writes nothing in the Task: read again when the window comes back too.
  useEffect(() => {
    if (!hosting) return;
    const again = () => {
      if (document.visibilityState !== "hidden")
        void call("taskMembers.refresh", { task: conversationId }).catch(
          () => undefined
        );
    };
    window.addEventListener("focus", again);
    document.addEventListener("visibilitychange", again);
    return () => {
      window.removeEventListener("focus", again);
      document.removeEventListener("visibilitychange", again);
    };
  }, [call, conversationId, hosting]);
  useEffect(() => {
    if (hosting && changes > 0)
      void call("taskMembers.refresh", { task: conversationId }).catch(() => undefined);
  }, [call, changes, conversationId, hosting]);

  // Only a Task together reads People (names and faces): any other Task reads nothing more.
  const withPeople = Boolean(membership) || together;
  const avatarOf = usePeopleAvatars(withPeople);
  // A person with no name set: named from People where the account has them, else plainly unnamed.
  const prefer = useWorkspacePreference();
  const contacts = useTopic(
    withPeople && prefer !== undefined ? { topic: "taskRequests", prefer } : null
  ).value?.people;
  const named = (id: string, name: string | null | undefined) => {
    if (name) return name;
    if (id === self && (auth?.userDisplayName || auth?.userEmail))
      return auth.userDisplayName || auth.userEmail;
    const contact = contacts?.find((person) => person.id === id);
    return contact?.name || contact?.email || m.people_member_unnamed();
  };

  const rows: Row[] = membership
    ? [
        ...(membership.host
          ? [
              {
                id: membership.host.id,
                name: named(membership.host.id, membership.host.name),
                role: "host" as const,
              },
            ]
          : []),
        ...membership.members.map((member, index) =>
          member.person
            ? {
                id: member.person.id,
                name: named(member.person.id, member.person.name),
                role: member.status,
              }
            : // A seat the host gave someone by email: everyone sees it is there, only the host whose. A guest who
              // joined by the emailed link is named by the name they gave, never their address.
              {
                id: `seat-${index}`,
                ...(member.guest_name
                  ? { name: member.guest_name, guest: true }
                  : {
                      // Not yet joined: Pending. Joined without giving a name: Guest.
                      name:
                        member.status === "invited"
                          ? m.collab_guest_member_placeholder_invited()
                          : m.collab_guest_member_placeholder_guest(),
                      face: "@",
                    }),
                role: member.status,
              }
        ),
      ]
    : [
        // The host's own view names itself first, as a member's names the host.
        ...(self && hosted && hosted.length > 0
          ? [{ id: self, name: named(self, null), role: "host" as const }]
          : []),
        ...(hosted ?? []).flatMap((member) =>
          member.person
            ? [
                {
                  id: member.person.id,
                  name: named(member.person.id, member.person.name),
                  role: member.status,
                },
              ]
            : member.invited_email
              ? // Someone not yet on Comma: their address until they sign in with it, or the name they gave on joining
                // by the emailed link, with the address under it.
                [
                  {
                    id: member.invited_email,
                    ...(member.guest_name
                      ? {
                          name: member.guest_name,
                          email: member.invited_email,
                          guest: true,
                        }
                      : { name: member.invited_email, face: "@" }),
                    ...(member.id ? { seat: member.id } : {}),
                    role: member.status,
                  },
                ]
              : []
        ),
      ];
  if (rows.length === 0) return null;
  const faces: Face[] = rows
    .filter(
      (row) => row.role === "host" || row.role === "active" || row.role === "invited"
    )
    .map((row) => ({
      id: row.id,
      name: row.face ?? row.name,
      email: null,
      avatar: row.face ? null : avatarOf(row.id),
    }));
  // Who joined or was invited (not who declined, left or was removed).
  const sameTeam = rows
    .filter((row) => row.role === "active" || row.role === "invited")
    .map((row) => row.id);

  // The list says who is in it: the host, who joined, and who has not joined yet. Who declined, left or was taken
  // out is not in it, and the conversation already says so.
  const listed = rows.filter(
    (row) => row.role === "host" || row.role === "active" || row.role === "invited"
  );
  const pending = m.collab_guest_member_placeholder_invited();
  // Room left in a Task that takes people: the server counts its invited and active people besides the host.
  const spotsLeft = openRoom ? Math.max(0, openRoom.limit - openRoom.count) : 0;
  // People of the host's People not invited to or in it yet (excluding blocked colleagues).
  const seated = new Set(sameTeam);
  const candidates = (contacts ?? []).filter(
    (person) => person.id !== self && !person.blocked && !seated.has(person.id)
  );

  const remove = (row: Row) => {
    if (!workspaceId) return;
    call("collaborations.remove", {
      workspace: workspaceId,
      task: conversationId,
      person: row.id,
    }).then(
      () => toast.success(m.people_member_removed_toast({ name: row.name })),
      () => toast.error(m.task_requests_failed())
    );
  };
  // A seat given by email gets a fresh link (the last one opens for 7 days); it counts toward the day's invite emails.
  const resend = (row: Row) => {
    if (!workspaceId || !row.seat) return;
    call("collaborations.resend", {
      workspace: workspaceId,
      task: conversationId,
      member: row.seat,
    }).then(
      () =>
        toast.success(m.people_member_resent_toast({ email: row.email ?? row.name })),
      (failure: unknown) =>
        toast.error(
          (failure as { code?: string } | null)?.code === "invite_daily_limit_reached"
            ? m.people_start_failed_invite_daily_limit()
            : m.task_requests_failed()
        )
    );
  };
  const add = (people: readonly string[]) => {
    const allowed = new Set(candidates.map((person) => person.id));
    const cap = Math.min(spotsLeft, COLLABORATION_MAX_ADDED_PEOPLE);
    const valid = people.filter((id) => allowed.has(id)).slice(0, cap);
    if (!workspaceId || !openRoom || valid.length === 0) return;
    setAddPending(true);
    call("collaborations.add", {
      workspace: workspaceId,
      task: conversationId,
      people: valid,
    }).then(
      () => {
        setAddPending(false);
        setAdding(false);
        toast.success(m.people_member_added_toast({ count: valid.length }));
      },
      (failure: unknown) => {
        setAddPending(false);
        toast.error(addMembersFailure(failure, m, openRoom.limit));
      }
    );
  };
  // Leaving cannot be undone (who is in a Task is fixed when it starts), so it asks first; left, the Task is gone
  // from the account's lists, and it goes back to them without leaving the Task behind in its history.
  const leave = () => {
    if (!membership) return;
    setLeaving(false);
    call("collaborations.answer", { id: membership.id, answer: "leave" }).then(
      () => {
        toast.success(m.people_member_left_toast());
        void navigate({ replace: true, to: "/tasks" });
      },
      () => toast.error(m.task_requests_failed())
    );
  };

  const canCloseCollaboration = !membership && Boolean(onCloseCollaboration);
  const closeCollaboration = () => {
    if (!onCloseCollaboration) return;
    setClosing(false);
    void onCloseCollaboration();
  };

  return (
    <section className="comma-task-panel-section" data-testid="task-panel-members">
      <h2 className="comma-task-panel-heading">{m.people_members()}</h2>
      {/* Everyone in it as overlapping faces, the host first; who declined, left or was taken out is not among them.
          Pressed, a list of each person, where they stand, and taking someone out or leaving. */}
      <DialogTrigger
        isOpen={listOpen}
        onOpenChange={(isOpen) => {
          setListOpen(isOpen);
          // Opened again, it shows who is in it, not a picker left half done.
          if (!isOpen) setAdding(false);
        }}
      >
        <AriaButton
          aria-label={m.people_members()}
          className="-mx-xs flex items-center gap-xs self-start rounded-full p-xs pe-sm outline-none hover:bg-quaternary-hover focus-visible:shadow-focus-gray pressed:bg-quaternary-hover"
          data-testid="task-members-trigger"
        >
          <AvatarStack max={5} people={faces} />
          {/* How many are in it: the faces show five at most. */}
          <span
            className="text-xs whitespace-nowrap text-tertiary tabular-nums"
            data-testid="task-members-count"
          >
            {m.people_member_count({ count: listed.length })}
          </span>
        </AriaButton>
        <MenuPopover className={menuSurfaceClasses} placement="bottom start">
          <AriaDialog
            aria-label={adding && openRoom ? m.people_member_add() : m.people_members()}
            className={cx(
              "flex max-w-80 flex-col outline-none",
              // Room for the add row and the picker; a Task with fixed members keeps its list's own width.
              openRoom ? "w-72" : "min-w-64"
            )}
            data-testid="task-members-list"
          >
            {adding && openRoom ? (
              <AddMembers
                candidates={candidates}
                left={spotsLeft}
                limit={openRoom.limit}
                loading={contacts === undefined}
                onAdd={add}
                onCancel={() => setAdding(false)}
                pending={addPending}
              />
            ) : (
              <>
                {/* Up to 50 people: the list scrolls inside the popover, which keeps its footer in view. */}
                <ScrollArea
                  className="max-h-80"
                  contentClassName={cx(
                    "px-md pt-md",
                    membership || openRoom || canCloseCollaboration ? "pb-sm" : "pb-md"
                  )}
                  edgeEffect="mask"
                  orientation="vertical"
                  scrollbarVisibility="scroll"
                >
                  <ul className="m-0 flex list-none flex-col gap-sm p-0">
                    {listed.map((row) => {
                      const isSelf = row.id === self;
                      const removable =
                        !membership &&
                        (row.role === "active" || row.role === "invited");
                      const resendable = removable && Boolean(row.seat);
                      const waiting = row.role === "invited";
                      // One word at most, for what the name does not say: who runs it, who has not joined yet, the
                      // account's own row, and a guest the host sees no address for.
                      const word =
                        row.role === "host"
                          ? m.people_member_host()
                          : waiting
                            ? row.name === pending
                              ? null
                              : pending
                            : isSelf
                              ? m.people_member_you_tag()
                              : row.guest && !row.email
                                ? m.people_member_guest_tag()
                                : null;
                      return (
                        <li
                          className="comma-member-row flex min-w-0 items-center gap-sm"
                          data-status={row.role}
                          data-testid="task-member"
                          key={row.id}
                        >
                          {/* Who has not joined yet sits back. */}
                          <span
                            className={cx("flex shrink-0", waiting && "opacity-50")}
                          >
                            <MemberAvatar
                              avatar={row.face ? null : avatarOf(row.id)}
                              name={row.face ?? row.name}
                            />
                          </span>
                          <span className="flex min-w-0 flex-1 flex-col">
                            <span
                              className={cx(
                                "truncate text-sm",
                                waiting ? "text-tertiary" : "text-primary"
                              )}
                            >
                              {row.name}
                            </span>
                            {row.email ? (
                              <span className="truncate text-xs text-tertiary">
                                {row.email}
                              </span>
                            ) : null}
                          </span>
                          {word ? (
                            <span className="comma-member-row-word shrink-0 text-xs text-tertiary">
                              {word}
                            </span>
                          ) : null}
                          {/* Shown on the row under the pointer (always, where there is no pointer to hover). */}
                          {removable ? (
                            <span className="comma-member-row-actions flex">
                              <MenuTrigger>
                                <Button
                                  aria-label={m.people_actions({ name: row.name })}
                                  hierarchy="tertiary-gray"
                                  iconLeading={<MoreHorizontalIcon />}
                                  iconOnly
                                  size="small"
                                />
                                <MenuPopover placement="bottom end">
                                  <Menu
                                    aria-label={m.people_actions({ name: row.name })}
                                  >
                                    {resendable ? (
                                      <MenuItem
                                        id="resend"
                                        onAction={() => {
                                          setListOpen(false);
                                          resend(row);
                                        }}
                                      >
                                        {m.people_member_resend()}
                                      </MenuItem>
                                    ) : null}
                                    <MenuItem
                                      id="remove"
                                      onAction={() => {
                                        setListOpen(false);
                                        remove(row);
                                      }}
                                      tone="destructive"
                                    >
                                      {m.people_member_remove()}
                                    </MenuItem>
                                  </Menu>
                                </MenuPopover>
                              </MenuTrigger>
                            </span>
                          ) : null}
                        </li>
                      );
                    })}
                  </ul>
                </ScrollArea>
                {membership ? (
                  <div className="mx-md mb-md border-t border-secondary pt-sm">
                    <Button
                      className="w-full justify-start text-error-primary [--comma-button-hover-bg:var(--color-bg-error-primary)] [--comma-button-hover-fg:var(--color-text-error-primary)]"
                      data-testid="task-members-leave"
                      hierarchy="tertiary-gray"
                      onPress={() => {
                        setListOpen(false);
                        setLeaving(true);
                      }}
                      size="small"
                    >
                      {m.people_member_leave()}
                    </Button>
                  </div>
                ) : null}
                {openRoom ? (
                  // The host of a Task that takes people after it starts: more from People, while there is room.
                  <div
                    className={cx(
                      "mx-md flex items-center gap-sm border-t border-secondary pt-sm",
                      canCloseCollaboration ? "mb-sm" : "mb-md"
                    )}
                  >
                    <Button
                      data-testid="task-members-add"
                      hierarchy="tertiary-gray"
                      iconLeading={<PlusIcon />}
                      isDisabled={spotsLeft === 0}
                      onPress={() => setAdding(true)}
                      size="small"
                    >
                      {m.people_member_add()}
                    </Button>
                    <span
                      className="ms-auto text-xs text-tertiary tabular-nums"
                      data-testid="task-members-spots"
                    >
                      {spotsLeft === 0
                        ? m.people_member_add_full()
                        : m.people_member_add_spots({
                            count: spotsLeft,
                            limit: openRoom.limit,
                          })}
                    </span>
                  </div>
                ) : null}
                {canCloseCollaboration ? (
                  <div className="mx-md mb-md border-t border-secondary pt-sm">
                    <Button
                      className="w-full justify-start text-error-primary [--comma-button-hover-bg:var(--color-bg-error-primary)] [--comma-button-hover-fg:var(--color-text-error-primary)]"
                      data-testid="task-members-close"
                      hierarchy="tertiary-gray"
                      onPress={() => {
                        setListOpen(false);
                        setClosing(true);
                      }}
                      size="small"
                    >
                      {m.people_collab_close()}
                    </Button>
                  </div>
                ) : null}
              </>
            )}
          </AriaDialog>
        </MenuPopover>
      </DialogTrigger>
      {teamWorkspace ? (
        <p className="m-0 text-xs text-tertiary" data-testid="task-members-billing">
          {membership
            ? m.people_together_billing_member()
            : m.people_together_billing_host()}
        </p>
      ) : null}
      {leaving ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: m.people_member_leave_stay(),
              onPress: () => setLeaving(false),
            },
            {
              hierarchy: "destructive",
              label: m.people_member_leave_confirm(),
              onPress: leave,
            },
          ]}
          description={m.people_member_leave_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setLeaving(false);
          }}
          title={
            membership?.title?.trim()
              ? m.people_member_leave_title_named({
                  title: membership.title.trim(),
                })
              : m.people_member_leave_title()
          }
        />
      ) : null}
      {closing ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: m.people_cancel(),
              onPress: () => setClosing(false),
            },
            {
              hierarchy: "destructive",
              label: m.people_collab_close_confirm(),
              onPress: closeCollaboration,
            },
          ]}
          description={m.people_collab_close_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setClosing(false);
          }}
          title={m.people_collab_close_title()}
        />
      ) : null}
      {!membership && done && sameTeam.length > 0 ? (
        // Something new is a new Task: as easy to start as replying, with the people already in it.
        <Button
          className="self-start"
          hierarchy="tertiary-gray"
          iconLeading={<PlusIcon />}
          onPress={() =>
            void navigate({ to: "/people", search: { with: sameTeam.join(",") } })
          }
          size="small"
        >
          {m.people_same_team()}
        </Button>
      ) : null}
    </section>
  );
}

/**
 * The host picks people of their People to add: those not invited to or in it yet, as many as there is room for and
 * one add takes (20). Added, the list shows them invited.
 */
function AddMembers({
  candidates,
  left,
  limit,
  loading,
  onAdd,
  onCancel,
  pending,
}: {
  candidates: readonly TaskRequestContact[];
  /** Room left in the Task. */
  left: number;
  limit: number;
  loading: boolean;
  onAdd: (people: readonly string[]) => void;
  onCancel: () => void;
  pending: boolean;
}) {
  const m = useCommaMessages();
  const [picked, setPicked] = useState<readonly string[]>([]);
  const cap = Math.min(left, COLLABORATION_MAX_ADDED_PEOPLE);
  const candidateIds = new Set(candidates.map((person) => person.id));
  const validPicked = picked.filter((id) => candidateIds.has(id)).slice(0, cap);
  const full = validPicked.length >= cap;
  return (
    <>
      <div className="flex flex-col gap-xxs px-md pt-md pb-sm">
        <span className="text-sm font-medium text-primary">
          {m.people_member_add()}
        </span>
        <span
          className="text-xs text-tertiary tabular-nums"
          data-testid="task-members-add-room"
        >
          {m.people_member_add_spots({ count: left, limit })}
        </span>
        {/* One add takes 20 at most: said where that, not the room left, is what stops the picking. */}
        {left > COLLABORATION_MAX_ADDED_PEOPLE ? (
          <span className="text-xs text-tertiary">
            {m.people_member_add_batch({ max: COLLABORATION_MAX_ADDED_PEOPLE })}
          </span>
        ) : null}
        {/* Who is added works on the host's bill: said before they are picked. */}
        <span className="text-xs text-tertiary" data-testid="task-members-add-billing">
          {m.people_together_billing_host()}
        </span>
      </div>
      {loading ? (
        <p
          className="m-0 px-md pb-sm text-xs text-balance text-tertiary"
          data-testid="task-members-add-loading"
        >
          {m.people_loading()}
        </p>
      ) : candidates.length === 0 ? (
        <p
          className="m-0 px-md pb-sm text-xs text-balance text-tertiary"
          data-testid="task-members-add-nobody"
        >
          {m.people_member_add_nobody()}
        </p>
      ) : (
        <ScrollArea
          className="max-h-72"
          contentClassName="px-xs"
          edgeEffect="mask"
          orientation="vertical"
          scrollbarVisibility="scroll"
        >
          <Menu
            aria-label={m.people_member_add()}
            disabledKeys={
              full || pending
                ? candidates.filter((p) => !validPicked.includes(p.id)).map((p) => p.id)
                : []
            }
            onSelectionChange={(keys) => {
              if (keys === "all") return;
              setPicked(
                [...keys]
                  .map(String)
                  .filter((id) => candidateIds.has(id))
                  .slice(0, cap)
              );
            }}
            selectedKeys={validPicked}
            selectionMode="multiple"
            variant="embedded"
          >
            {candidates.map((person) => (
              <MenuItem
                icon={<PickAvatar person={person} />}
                id={person.id}
                key={person.id}
                selectionIndicator="check"
                textValue={person.name || person.email || person.id}
              >
                {person.name || person.email || m.people_member_unnamed()}
              </MenuItem>
            ))}
          </Menu>
        </ScrollArea>
      )}
      <div className="mx-md mb-md flex items-center justify-end gap-sm border-t border-secondary pt-sm">
        <Button
          hierarchy="tertiary-gray"
          isDisabled={pending}
          onPress={onCancel}
          size="small"
        >
          {m.people_cancel()}
        </Button>
        <Button
          data-testid="task-members-add-confirm"
          hierarchy="primary"
          isDisabled={validPicked.length === 0 || pending}
          onPress={() => onAdd(validPicked)}
          size="small"
        >
          {validPicked.length > 0
            ? m.people_member_add_confirm({ count: validPicked.length })
            : m.people_member_add()}
        </Button>
      </div>
    </>
  );
}

function PickAvatar({ person }: { person: TaskRequestContact }) {
  const url = useAvatarUrl(person.avatar ?? undefined);
  return (
    <UserAvatar
      {...(url ? { avatarUrl: url } : {})}
      displayName={person.name || person.email || ""}
      email={person.email ?? ""}
      size="compact"
    />
  );
}

/** A member's face in the list: People's avatar where the account has them, else their initials (or "@"). */
function MemberAvatar({ avatar, name }: { avatar: Face["avatar"]; name: string }) {
  const url = useAvatarUrl(avatar ?? undefined);
  return (
    <UserAvatar
      {...(url ? { avatarUrl: url } : {})}
      displayName={name}
      email=""
      size="sm"
    />
  );
}
