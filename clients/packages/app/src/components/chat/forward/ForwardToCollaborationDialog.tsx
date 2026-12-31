import {
  useCall,
  useTopic,
  type CollaborationForwardTarget,
  type TaskRequestContact,
} from "@comma/core-client";
import type { ForwardPreview } from "@comma/core/chat";
import { workspaceLabel, type WorkspaceSummary } from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { ChoiceList } from "@comma/ui/components/choice-list";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import { PlusIcon } from "@comma/ui/components/icons";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { toast } from "@comma/ui/components/toast";
import { useNavigate } from "@tanstack/react-router";
import { useEffect, useId, useRef, useState } from "react";
import { useWorkspaces } from "../../activeWorkspace";
import { TeamWorkspaceAvatar } from "../../TeamWorkspaceAvatar";
import { openTaskTarget } from "../../tasks/openTaskTarget";
import { AvatarStack, type Face } from "../../people/AvatarStack";
import { PeoplePicker } from "../../people/PeoplePicker";
import { startFailure } from "../../people/startFailure";
import { usePeopleFaces } from "../../people/usePersonName";
import { forwardFailure } from "./forwardFailure";

/** The Message to send, where the account's own Router chat or Task keeps it. */
export type ForwardSource = {
  workspaceId: string;
  groupId: string;
  conversationId: string;
  messageId: string;
  preview: ForwardPreview;
};

type Targets =
  | { state: "loading" }
  | { state: "failed" }
  | { state: "ready"; targets: CollaborationForwardTarget[] };

/**
 * Sends one Message of the account's own chat into a Team Workspace's Task together: pick the Task, see what goes
 * (its words, the files an Agent attached). The copy goes one way and leads back to nothing.
 */
export function ForwardToCollaborationDialog({
  onClose,
  source,
}: {
  onClose: () => void;
  source: ForwardSource;
}) {
  const m = useCommaMessages();
  const call = useCall();
  const navigate = useNavigate();
  const labelId = useId();
  const workspaces = useWorkspaces()?.workspaces;
  const [targets, setTargets] = useState<Targets>({ state: "loading" });
  const [attempt, setAttempt] = useState(0);
  const [picked, setPicked] = useState<string | undefined>(undefined);
  const [newWorkspaceId, setNewWorkspaceId] = useState<string | undefined>(undefined);
  const [withFiles, setWithFiles] = useState(true);
  const [sending, setSending] = useState(false);
  // One send per dialog and Task: sent again (an answer lost on the way), it is the same send.
  const [key] = useState(() => `fwd_${crypto.randomUUID()}`);
  const [startKey, setStartKey] = useState(() => `fwd_${crypto.randomUUID()}_new`);

  useEffect(() => {
    let current = true;
    setTargets({ state: "loading" });
    call("collaborations.forwardTargets", { workspace: source.workspaceId }).then(
      ({ targets: found }) => {
        if (!current) return;
        setTargets({ state: "ready", targets: found });
        setPicked((was) =>
          was && (was === NEW || found.some((target) => targetKey(target) === was))
            ? was
            : found[0] && targetKey(found[0])
        );
      },
      () => {
        if (current) setTargets({ state: "failed" });
      }
    );
    return () => {
      current = false;
    };
  }, [attempt, call, source.workspaceId]);

  const list = targets.state === "ready" ? targets.targets : [];
  // Where a new Task together may start: the Team Workspaces the message may go into, as the server's own list.
  const teams = newTaskWorkspaces(workspaces ?? [], source.workspaceId);
  // No Task together yet: a new one is what there is to pick.
  const chosen =
    picked ?? (targets.state === "ready" && teams.length > 0 ? NEW : undefined);
  const target = list.find((item) => targetKey(item) === chosen);
  // From the person's own Workspace, Tasks of more than one organization: each says whose it is.
  const orgs = new Set(list.map((item) => item.workspaceId));
  const orgOf = (item: CollaborationForwardTarget) => {
    const workspace = workspaces?.find((w) => w.id === item.workspaceId);
    return workspace ? workspaceLabel(workspace, "") : "";
  };
  const files = source.preview.files;
  const newIn =
    chosen === NEW
      ? (teams.find((workspace) => workspace.id === newWorkspaceId) ?? teams[0])
      : undefined;
  // Picked again in another Workspace, the people picked are of that one's People: none yet.
  const [people, setPeople] = useState<{ workspace: string; ids: readonly string[] }>({
    workspace: "",
    ids: [],
  });
  const newTaskRequests = useTopic(
    newIn ? { topic: "taskRequests", prefer: newIn.id } : null
  ).value;
  const newTaskKnown =
    newIn && newTaskRequests?.workspace === newIn.id ? newTaskRequests.people : null;
  const newTaskEveryone = (newTaskKnown ?? [])
    .filter((person) => !person.blocked)
    .toSorted((a, b) => nameOf(a).localeCompare(nameOf(b)));
  const newTaskValidIds = new Set(newTaskEveryone.map((person) => person.id));
  const invited =
    newIn && people.workspace === newIn.id
      ? people.ids.filter((id) => newTaskValidIds.has(id))
      : [];
  const startScopeSig = `${newIn?.id ?? ""}\0${invited.join(",")}`;
  const lastStartSigRef = useRef(startScopeSig);
  useEffect(() => {
    if (lastStartSigRef.current !== startScopeSig) {
      lastStartSigRef.current = startScopeSig;
      setStartKey(`fwd_${crypto.randomUUID()}_new`);
    }
  }, [startScopeSig]);
  const words = unmention(source.preview.text).trim();
  // A new Task's first message is the message's words. With files, or words longer than a first message may be, the
  // message itself follows as a send (its files go only that way), and the first message is a line that leads to it.
  const followed =
    (files.length > 0 && withFiles) ||
    new TextEncoder().encode(words).length > FIRST_MESSAGE_MAX_BYTES;
  const firstMessage = followed ? m.collab_forward_new_intro() : words;
  // A new Task already started here (its send after failed): asked again with the same recipients, the message goes
  // into that one; if the valid recipient list changed (e.g., someone was blocked), never forward into the stale Task.
  const [started, setStarted] = useState<
    | {
        workspace: string;
        people: readonly string[];
        title: string;
        groupId: string;
        taskId: string;
      }
    | undefined
  >(undefined);
  const startedMatches =
    started !== undefined &&
    newIn !== undefined &&
    started.workspace === newIn.id &&
    started.people.length === invited.length &&
    started.people.every((id, index) => id === invited[index]);
  useEffect(() => {
    if (started && newIn && started.workspace === newIn.id && !startedMatches) {
      setStarted(undefined);
    }
  }, [started, newIn, startedMatches]);
  const canSend = newIn ? invited.length > 0 && firstMessage !== "" : Boolean(target);

  const sent = (
    title: string,
    task: { groupId: string; taskId: string; workspaceId: string }
  ) => {
    onClose();
    toast.success(
      () =>
        newIn
          ? m.collab_forward_started_toast({ title })
          : m.collab_forward_sent_toast({ title }),
      {
        actions: [
          {
            label: () => m.collab_forward_open(),
            onPress: () =>
              void navigate(
                openTaskTarget({
                  conversationId: task.taskId,
                  groupId: task.groupId,
                  workspaceId: task.workspaceId,
                })
              ),
          },
        ],
        testId: "collab-forward-sent",
      }
    );
  };

  const forwardInto = (groupId: string, taskId: string) =>
    call("collaborations.forward", {
      group: groupId,
      task: taskId,
      sourceGroup: source.groupId,
      sourceConversation: source.conversationId,
      sourceMessage: source.messageId,
      ...(files.length > 0 && !withFiles ? { attachments: [] } : {}),
      key: `${key}:${taskId}`.slice(0, 128),
    });

  const followInto = (
    title: string,
    opened: { groupId: string; taskId: string; workspaceId: string }
  ) =>
    forwardInto(opened.groupId, opened.taskId).then(
      () => sent(title, opened),
      (failure: unknown) => {
        setSending(false);
        toast.error(forwardFailure(failure, m));
      }
    );

  const start = (workspace: WorkspaceSummary) => {
    setSending(true);
    if (startedMatches && started)
      return followInto(started.title, { ...started, workspaceId: workspace.id });
    const title = Array.from(
      (
        source.preview.text.split("\n").find((line) => line.trim() !== "") ??
        files[0]?.name ??
        ""
      ).trim()
    )
      .slice(0, TITLE_MAX)
      .join("");
    const snapshot = [...invited];
    // Asked again (an answer lost on the way), the start is the same Task, and the send into it the same send.
    call("collaborations.start", {
      workspace: workspace.id,
      people: snapshot,
      content: firstMessage,
      ...(title ? { title } : {}),
      key: startKey,
    }).then(
      ({ task }) => {
        const opened = {
          groupId: task.group_id,
          taskId: task.id,
          workspaceId: workspace.id,
        };
        if (!followed) return sent(title || firstMessage, opened);
        setStarted({
          workspace: workspace.id,
          people: snapshot,
          title,
          groupId: task.group_id,
          taskId: task.id,
        });
        followInto(title, opened);
      },
      (failure: unknown) => {
        setSending(false);
        toast.error(startFailure(failure, m));
      }
    );
  };

  const send = () => {
    if (!canSend || sending) return;
    if (newIn) return start(newIn);
    if (!target) return;
    setSending(true);
    forwardInto(target.groupId, target.taskId).then(
      () => sent(target.title, target),
      (failure: unknown) => {
        setSending(false);
        toast.error(forwardFailure(failure, m));
      }
    );
  };

  return (
    <Dialog
      actions={[
        {
          label: m.collab_forward_cancel(),
          hierarchy: "secondary-gray",
          // A send under way is not let go halfway: its answer says whether it went.
          disabled: sending,
          onPress: onClose,
        },
        {
          label: m.collab_forward_send(),
          hierarchy: "primary",
          disabled: !canSend || sending,
          onPress: send,
        },
      ]}
      isDismissable={!sending}
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      // What goes and what stays, before anything is picked: always in view, above the body that scrolls.
      description={m.collab_forward_privacy()}
      title={m.collab_forward_title()}
    >
      {/* The whole body scrolls on a short window, so the footer always shows. */}
      <ScrollArea
        className="-mx-xs max-h-[calc(100dvh-248px)] w-[calc(100%+var(--spacing-xs)*2)]"
        contentClassName="px-xs py-px"
        edgeEffect="mask"
        orientation="vertical"
        scrollbarVisibility="scroll"
      >
        <div
          className="flex w-full flex-col gap-lg"
          data-testid="collab-forward-dialog"
        >
          <section className="flex flex-col gap-sm">
            <h3 className="text-sm font-medium text-secondary" id={labelId}>
              {m.collab_forward_target_label()}
            </h3>
            {targets.state === "loading" ? (
              <div className="flex min-h-16 items-center justify-center">
                <LoadingIndicator label={m.collab_forward_target_label()} />
              </div>
            ) : targets.state === "failed" ? (
              <div className="flex items-center justify-between gap-md rounded-lg bg-secondary px-lg py-md">
                <p className="text-sm text-secondary">
                  {m.collab_forward_load_failed()}
                </p>
                <Button
                  hierarchy="secondary-gray"
                  onPress={() => setAttempt((n) => n + 1)}
                  size="small"
                >
                  {m.collab_forward_retry()}
                </Button>
              </div>
            ) : list.length === 0 && teams.length === 0 ? (
              <div
                className="flex flex-col gap-xxs rounded-lg bg-secondary px-lg py-md"
                data-testid="collab-forward-empty"
              >
                <p className="text-sm font-medium text-primary">
                  {m.collab_forward_empty_title()}
                </p>
                <p className="text-sm text-tertiary">{m.collab_forward_empty_body()}</p>
              </div>
            ) : (
              <ChoiceList
                disabled={sending}
                labelledBy={labelId}
                name={`collab-forward-${labelId}`}
                onChange={(next) => setPicked(next[0])}
                options={[
                  ...list.map((item) => ({
                    id: targetKey(item),
                    label: item.title,
                    description: (
                      <span className="flex items-end justify-between gap-md">
                        <span>
                          {orgs.size > 1
                            ? m.collab_forward_target_people_in_org({
                                count: item.memberCount,
                                org: orgOf(item),
                              })
                            : m.collab_forward_target_people({
                                count: item.memberCount,
                              })}
                        </span>
                        <TargetFaces target={item} />
                      </span>
                    ),
                  })),
                  ...(teams.length > 0
                    ? [
                        {
                          id: NEW,
                          label: (
                            <span className="flex items-center gap-xs">
                              <PlusIcon
                                aria-hidden
                                className="size-4 shrink-0 text-tertiary"
                              />
                              {m.collab_forward_new()}
                            </span>
                          ),
                          description: m.collab_forward_new_hint(),
                        },
                      ]
                    : []),
                ]}
                value={chosen ? [chosen] : []}
              />
            )}
          </section>
          {newIn ? (
            <>
              {teams.length > 1 ? (
                <section
                  className="flex flex-col gap-sm"
                  data-testid="collab-forward-new-workspace"
                >
                  <Dropdown
                    className="w-full"
                    disabled={sending}
                    items={teams.map((workspace) => ({
                      id: workspace.id,
                      label: workspaceLabel(workspace, ""),
                      leading: (
                        <TeamWorkspaceAvatar size="compact" workspace={workspace} />
                      ),
                    }))}
                    label={m.collab_forward_new_workspace_label()}
                    onChange={setNewWorkspaceId}
                    size="sm"
                    value={newIn.id}
                  />
                </section>
              ) : null}
              <NewTaskPeople
                // Started already with the same recipients: who is in it is settled.
                disabled={sending || startedMatches}
                everyone={newTaskEveryone}
                ids={invited}
                known={newTaskKnown}
                onChange={(ids) => setPeople({ workspace: newIn.id, ids })}
              />
            </>
          ) : null}
          {/* Nowhere to send it: what it would carry is not asked about. */}
          {targets.state === "ready" &&
          list.length === 0 &&
          teams.length === 0 ? null : (
            <>
              <section className="flex flex-col gap-sm">
                <h3 className="text-sm font-medium text-secondary">
                  {m.collab_forward_preview_label()}
                </h3>
                {source.preview.text ? (
                  <blockquote className="rounded-lg bg-secondary px-lg py-md text-sm text-secondary">
                    {/* Clamped inside its padding, so no cut line shows under the last. */}
                    <p
                      className="line-clamp-3 whitespace-pre-wrap"
                      data-testid="collab-forward-preview"
                    >
                      {source.preview.text}
                    </p>
                  </blockquote>
                ) : null}
                {files.length > 0 ? (
                  <Checkbox
                    checked={withFiles}
                    disabled={sending}
                    hint={files.map((file) => file.name).join(", ")}
                    label={m.collab_forward_files({ count: files.length })}
                    onChange={(event) => setWithFiles(event.target.checked)}
                    size="sm"
                  />
                ) : null}
              </section>
            </>
          )}
        </div>
      </ScrollArea>
    </Dialog>
  );
}

const targetKey = (target: CollaborationForwardTarget) =>
  `${target.groupId}/${target.taskId}`;

/**
 * Who is in a Task, at the corner of its row: their faces, the host first, a count past the first few. Where People
 * or the account know them, by what they know; else by the name and avatar the Task gives.
 */
function TargetFaces({ target }: { target: CollaborationForwardTarget }) {
  const known = usePeopleFaces(
    target.people.map((person) => person.id),
    target.workspaceId
  );
  const faces = known.map(
    (face, index): Face => ({
      ...face,
      name: face.name ?? target.people[index]?.name ?? null,
      avatar: face.avatar ?? target.people[index]?.avatar ?? null,
    })
  );
  if (faces.length === 0) return null;
  return (
    <span
      aria-hidden="true"
      className="-my-xxs flex shrink-0"
      data-testid="collab-forward-faces"
    >
      <AvatarStack
        max={4}
        people={faces}
        size="compact"
        surface="choice"
        total={target.memberCount}
      />
    </span>
  );
}

/** The list pick that starts a new Task together in the chosen Team Workspace. */
const NEW = "new";
/** A new Task's title, from the message's first line: the server keeps at most 200 bytes. */
const TITLE_MAX = 50;
// The most a new Task's first message may be, in UTF-8 bytes, as the server takes it.
const FIRST_MESSAGE_MAX_BYTES = 16_000;

/** As a send keeps a message's words: an `@` names no one in the Task (`Comma.CollaborationForwards`). */
const unmention = (text: string) => text.replaceAll("@", "＠");

const isActiveTeamWorkspace = (workspace: WorkspaceSummary) =>
  workspace.kind === "team" &&
  workspace.status === undefined &&
  (workspace.orgStatus === undefined || workspace.orgStatus === "active");

/**
 * The Team Workspaces a message of `source` may start a Task together in, as those it may be sent into
 * (`collaborations.forwardTargets`): the source itself when it is one; from the person's own Workspace, each of their
 * Team Workspaces. A guest's Workspace is not theirs to send from.
 */
function newTaskWorkspaces(
  list: readonly WorkspaceSummary[],
  source: string
): WorkspaceSummary[] {
  const from = list.find((workspace) => workspace.id === source);
  if (!from || from.kind === "guest") return [];
  if (from.kind === "team") return isActiveTeamWorkspace(from) ? [from] : [];
  return list.filter(isActiveTeamWorkspace);
}

const nameOf = (person: { name: string | null; email: string | null }) =>
  person.name || person.email || "";

/** Who a new Task together starts with: the Team Workspace's People to pick from. */
function NewTaskPeople({
  disabled,
  everyone,
  ids,
  known,
  onChange,
}: {
  disabled: boolean;
  everyone: readonly TaskRequestContact[];
  ids: readonly string[];
  known: readonly TaskRequestContact[] | null;
  onChange: (ids: readonly string[]) => void;
}) {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const picked = everyone.filter((person) => ids.includes(person.id));
  const faces = picked.map((person: TaskRequestContact) => ({
    id: person.id,
    name: person.name,
    email: person.email,
    avatar: person.avatar ?? null,
  }));
  return (
    <section className="flex flex-col gap-sm" data-testid="collab-forward-new-people">
      <h3 className="text-sm font-medium text-secondary">
        {m.collab_forward_new_people_label()}
      </h3>
      {known && everyone.length === 0 ? (
        <p className="text-sm text-tertiary">{m.collab_forward_new_nobody()}</p>
      ) : (
        // Its faces line up with the heading: the button's own inset hangs outside.
        <div className="-ms-xxs flex">
          <PeoplePicker
            emails={[]}
            everyone={everyone}
            faces={faces}
            isDisabled={disabled}
            label={
              <span className={picked.length > 0 ? "text-primary" : "text-tertiary"}>
                {picked.length > 0
                  ? m.people_together_with({
                      names: new Intl.ListFormat(locale, {
                        type: "conjunction",
                      }).format(picked.map(nameOf)),
                    })
                  : m.collab_forward_new_pick()}
              </span>
            }
            onChange={onChange}
            people={picked}
          />
        </div>
      )}
    </section>
  );
}
