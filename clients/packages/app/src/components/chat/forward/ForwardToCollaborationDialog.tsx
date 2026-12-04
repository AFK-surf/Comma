import { useCall, type CollaborationForwardTarget } from "@comma/core-client";
import type { ForwardPreview } from "@comma/core/chat";
import { FORWARD_NOTE_MAX_CHARS, workspaceLabel } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { ChoiceList } from "@comma/ui/components/choice-list";
import { Dialog } from "@comma/ui/components/dialog";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { toast } from "@comma/ui/components/toast";
import { useNavigate } from "@tanstack/react-router";
import { useEffect, useId, useState } from "react";
import { useWorkspaces } from "../../activeWorkspace";
import { openTaskTarget } from "../../tasks/openTaskTarget";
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
 * (its words, the files an Agent attached), add a note. The copy goes one way and leads back to nothing.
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
  const [withFiles, setWithFiles] = useState(true);
  const [note, setNote] = useState("");
  const [sending, setSending] = useState(false);
  // One send per dialog and Task: sent again (an answer lost on the way), it is the same send.
  const [key] = useState(() => `fwd_${crypto.randomUUID()}`);

  useEffect(() => {
    let current = true;
    setTargets({ state: "loading" });
    call("collaborations.forwardTargets", { workspace: source.workspaceId }).then(
      ({ targets: found }) => {
        if (!current) return;
        setTargets({ state: "ready", targets: found });
        setPicked((was) =>
          was && found.some((target) => targetKey(target) === was)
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
  const target = list.find((item) => targetKey(item) === picked);
  // From the person's own Workspace, Tasks of more than one organization: each says whose it is.
  const orgs = new Set(list.map((item) => item.workspaceId));
  const orgOf = (item: CollaborationForwardTarget) => {
    const workspace = workspaces?.find((w) => w.id === item.workspaceId);
    return workspace ? workspaceLabel(workspace, "") : "";
  };
  const files = source.preview.files;

  const send = () => {
    if (!target || sending) return;
    setSending(true);
    call("collaborations.forward", {
      group: target.groupId,
      task: target.taskId,
      sourceGroup: source.groupId,
      sourceConversation: source.conversationId,
      sourceMessage: source.messageId,
      ...(note.trim() ? { note: note.trim() } : {}),
      ...(files.length > 0 && !withFiles ? { attachments: [] } : {}),
      key: `${key}:${target.taskId}`.slice(0, 128),
    }).then(
      () => {
        onClose();
        toast.success(m.collab_forward_sent_toast({ title: target.title }), {
          actions: [
            {
              label: m.collab_forward_open(),
              onPress: () =>
                void navigate(
                  openTaskTarget({
                    conversationId: target.taskId,
                    groupId: target.groupId,
                    workspaceId: target.workspaceId,
                  })
                ),
            },
          ],
          testId: "collab-forward-sent",
        });
      },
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
          disabled: !target || sending,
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
                  size="xs"
                >
                  {m.collab_forward_retry()}
                </Button>
              </div>
            ) : list.length === 0 ? (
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
                options={list.map((item) => ({
                  id: targetKey(item),
                  label: item.title,
                  description:
                    orgs.size > 1
                      ? m.collab_forward_target_people_in_org({
                          count: item.memberCount,
                          org: orgOf(item),
                        })
                      : m.collab_forward_target_people({ count: item.memberCount }),
                }))}
                value={picked ? [picked] : []}
              />
            )}
          </section>
          {/* Nowhere to send it: what it would carry is not asked about. */}
          {targets.state === "ready" && list.length === 0 ? null : (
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
              <textarea
                aria-label={m.collab_forward_note_label()}
                className="field-sizing-content block max-h-40 min-h-10 w-full resize-none rounded-md bg-primary px-lg py-md text-sm text-primary shadow-xs ring-1 ring-primary outline-none ring-inset focus:ring-2 focus:ring-border-brand disabled:cursor-not-allowed disabled:bg-disabled disabled:opacity-60"
                disabled={sending}
                maxLength={FORWARD_NOTE_MAX_CHARS}
                onChange={(event) => setNote(event.target.value)}
                placeholder={m.collab_forward_note_placeholder()}
                value={note}
              />
            </>
          )}
        </div>
      </ScrollArea>
    </Dialog>
  );
}

const targetKey = (target: CollaborationForwardTarget) =>
  `${target.groupId}/${target.taskId}`;
