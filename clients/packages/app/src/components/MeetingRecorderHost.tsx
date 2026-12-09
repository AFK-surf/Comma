import { useApplicationMenu } from "./application-menu/useApplicationMenu";
import { useCommaMessages } from "@comma/i18n/react";
import { useCall } from "@comma/core-client";
import { getNativeBridge } from "@comma/native-bridge";
import {
  DraggableRecorder,
  MeetingRecordingBlock,
} from "@comma/ui/components/meeting-recorder";
import { toast } from "@comma/ui/components/toast";
import { useRouter } from "@tanstack/react-router";
import { useCallback, useEffect, useRef, useState } from "react";
import { PersonalMeetingBotBar } from "./meetings/PersonalMeetingBotBar";
import {
  isPersonalMeetingActive,
  usePersonalMeetings,
} from "./meetings/usePersonalMeetings";
import {
  findDueUpcomingMeetingForBot,
  isLocalRecordingCoveredByReminder,
  useUpcomingMeetings,
} from "./meetings/useUpcomingMeetings";
import { openTaskTarget } from "./tasks/openTaskTarget";
import { useActiveWorkspace } from "./activeWorkspace";
import { useMeetingRecorder } from "./useMeetingRecorder";
import { useRecordingFileActions } from "./useRecordingFileActions";

/**
 * Client projection: bottom-left local recording/upload recovery block and
 * personal cloud meeting bot bar; completion receipts use the regular Toaster.
 */
export function MeetingRecorderHost({
  containment,
}: { containment?: HTMLElement | null | undefined } = {}) {
  const { state, action, startManual, error } = useMeetingRecorder();
  const activeWorkspaceInfo = useActiveWorkspace();
  const activeWorkspace = activeWorkspaceInfo?.lost
    ? null
    : (activeWorkspaceInfo?.workspace ?? null);
  const activeUsable = activeWorkspace !== null && activeWorkspace.status === undefined;
  const personalMeetings = usePersonalMeetings();
  const { showSaved } = useRecordingFileActions();
  const messages = useCommaMessages();
  const call = useCall();
  const router = useRouter({ warn: false });
  const visible = state.clientVisible;
  const shownReceipt = useRef<string | undefined>(undefined);
  useEffect(() => {
    const receipt = state.saved;
    if (!visible || !receipt) return;
    const key = `${receipt.receiptId}:${receipt.summary ?? "saved"}:${receipt.summaryError ?? ""}:${receipt.archive ?? ""}`;
    if (key === shownReceipt.current) return;
    shownReceipt.current = key;
    showSaved(
      receipt.recording,
      `meeting-recording-${receipt.receiptId}`,
      "meeting-recording-saved",
      {
        summary: receipt.summary,
        summaryError: receipt.summaryError,
        task: receipt.task,
        smartSummary: receipt.smartSummary,
        archive: receipt.archive,
      }
    );
    if (
      receipt.summary === "pending" ||
      receipt.summary === "error" ||
      receipt.archive === "error" ||
      receipt.archive === "missing" ||
      receipt.archive === "pending"
    )
      return;
    void call("meetingRecorder.acknowledgeSaved", {
      receiptId: receipt.receiptId,
    }).catch(() => undefined);
  }, [call, showSaved, state.saved, visible]);
  const issue = error ?? state.error ?? state.taskSync?.error;
  useEffect(() => {
    if (visible && issue) toast.error(issue, { id: "meeting-recorder-action" });
  }, [issue, visible]);
  const active = state.phase === "recording" || state.phase === "paused";
  const canStart =
    state.capture.available &&
    (state.phase === "idle" || state.phase === "detected" || state.phase === "error") &&
    state.capture.status !== "recording" &&
    state.capture.status !== "paused" &&
    state.capture.status !== "finalizing";
  useApplicationMenu(
    active
      ? [
          {
            id: "record-pause",
            enabled: state.phase === "recording",
            run: () => action("pause"),
          },
          {
            id: "record-resume",
            enabled: state.phase === "paused",
            run: () => action("resume"),
          },
          { id: "record-stop", enabled: true, run: () => action("stop") },
        ]
      : [
          {
            id: "record-start",
            enabled: canStart,
            run: startManual,
          },
        ]
  );
  const [dismissedSyncKey, setDismissedSyncKey] = useState<string>();
  const openRecordingsFolder = useCallback(() => {
    void getNativeBridge()
      .audioCapture.openRecordingsFolder()
      .then((result) => {
        if (!result.opened) {
          toast.error(messages.settings_meeting_recovery_folder_failed(), {
            id: "meeting-recovery-open-folder",
          });
        } else if (result.repairedCount > 0) {
          toast.success(
            messages.settings_meeting_recovery_repaired_toast({
              count: String(result.repairedCount),
            }),
            { id: "meeting-recovery-repaired" }
          );
        }
      })
      .catch(() =>
        toast.error(messages.settings_meeting_recovery_folder_failed(), {
          id: "meeting-recovery-open-folder",
        })
      );
  }, [messages]);
  const localActive = state.phase === "recording" || state.phase === "paused";
  const uploadingSync = state.pendingSyncs?.find((item) => item.status === "uploading");
  const failedSync = state.pendingSyncs?.find(
    (item) => item.status === "error" && item.archive === undefined
  );
  const failedWorkspaceMismatch = Boolean(
    failedSync &&
    activeUsable &&
    failedSync.workspaceId &&
    failedSync.workspaceId !== activeWorkspace.id
  );
  const retrySync = useCallback(() => {
    void call(
      "meetingRecorder.retryTaskSync",
      failedSync ? { occurrenceId: failedSync.occurrenceId } : {}
    ).catch(() =>
      toast.error(messages.recording_summary_failed(), {
        id: "meeting-recorder-retry-sync",
      })
    );
  }, [call, failedSync, messages]);
  const rebindRetrySync = useCallback(() => {
    if (!failedSync) return;
    void call("meetingRecorder.retryTaskSync", {
      occurrenceId: failedSync.occurrenceId,
      rebindToActive: true,
    }).catch(() =>
      toast.error(messages.recording_summary_failed(), {
        id: "meeting-recorder-retry-sync",
      })
    );
  }, [call, failedSync, messages]);
  const failedSyncKey = failedSync
    ? `${failedSync.occurrenceId}:${failedSync.error ?? ""}`
    : undefined;
  const showFailedSync =
    Boolean(failedSync) && failedSyncKey !== dismissedSyncKey && !localActive;
  const localSaving =
    !localActive && (state.phase === "saving" || Boolean(uploadingSync));
  const localError =
    !localActive && !localSaving && (state.phase === "error" || showFailedSync);
  const cloudMeeting = personalMeetings.supported
    ? (personalMeetings.activeMeeting ?? personalMeetings.failedMeeting)
    : null;
  const activeCloudBot =
    cloudMeeting && isPersonalMeetingActive(cloudMeeting) ? cloudMeeting : null;
  const localIssueForCheck = localActive
    ? (state.capture.reason ?? state.error)
    : undefined;
  const localHasWarning =
    localActive &&
    (state.capture.permission === "suspected_denied" ||
      state.capture.microphone === "unavailable" ||
      Boolean(localIssueForCheck));
  const upcomingMeetings = useUpcomingMeetings({
    enabled: localActive || Boolean(activeCloudBot),
  });
  const localCoveredByReminder = isLocalRecordingCoveredByReminder(
    upcomingMeetings.dueMeetings,
    localActive,
    localHasWarning,
    state
  );
  const showLocalBlock =
    (localActive && !localCoveredByReminder) || localSaving || localError;
  const cloudCoveredByReminder = Boolean(
    activeCloudBot &&
    findDueUpcomingMeetingForBot(
      upcomingMeetings.dueMeetings,
      activeCloudBot,
      upcomingMeetings.nowMs,
      localActive && localHasWarning
    )
  );
  const showCloudMeeting = Boolean(cloudMeeting && !cloudCoveredByReminder);
  if (!showLocalBlock && !showCloudMeeting) return null;
  const localBlockPhase: "recording" | "paused" | "saving" | "error" = localActive
    ? state.phase === "paused"
      ? "paused"
      : "recording"
    : localSaving
      ? "saving"
      : "error";
  const failedSyncWorkspaceLabel =
    failedSync && failedWorkspaceMismatch
      ? failedSync.workspaceKind === "standard"
        ? messages.workspace_personal_label()
        : failedSync.workspaceName
      : undefined;
  const failedSyncIssue =
    failedSync?.error && failedSyncWorkspaceLabel
      ? `[${failedSyncWorkspaceLabel}] ${failedSync.error}`
      : failedSync?.error;
  const localIssue = localActive
    ? (state.capture.reason ?? state.error)
    : state.phase === "error"
      ? (state.error ?? state.capture.reason)
      : failedSyncIssue;
  return (
    <DraggableRecorder
      label={messages.ui_meeting_recorder_label()}
      containment={containment}
    >
      <div className="flex flex-col gap-sm">
        {showLocalBlock && (
          <MeetingRecordingBlock
            paused={state.phase === "paused"}
            phase={localBlockPhase}
            level={state.capture.level}
            permission={state.capture.permission}
            microphone={state.capture.microphone}
            {...(localIssue ? { issue: localIssue } : {})}
            syncError={state.phase !== "error" && showFailedSync}
            {...(uploadingSync?.uploadProgress
              ? { uploadProgress: uploadingSync.uploadProgress }
              : {})}
            onPause={() => action("pause")}
            onResume={() => action("resume")}
            onStop={() => action("stop")}
            onOpenPermissionSettings={() =>
              void getNativeBridge().audioCapture.openPermissionSettings()
            }
            onOpenRecordingsFolder={openRecordingsFolder}
            {...(showFailedSync
              ? {
                  onRetry: retrySync,
                  ...(failedWorkspaceMismatch
                    ? {
                        onRebindRetry: rebindRetrySync,
                        rebindRetryLabel:
                          messages.ui_meeting_recorder_block_retry_in_workspace(),
                      }
                    : {}),
                }
              : {})}
            onDismiss={() => {
              if (state.phase === "error") action("dismiss");
              else if (failedSyncKey) setDismissedSyncKey(failedSyncKey);
            }}
          />
        )}
        {showCloudMeeting && cloudMeeting && (
          <PersonalMeetingBotBar
            meeting={cloudMeeting}
            connectionStale={personalMeetings.meetingsError}
            {...(cloudMeeting.conversationId &&
            personalMeetings.workspaceId &&
            personalMeetings.groupId &&
            router
              ? {
                  onViewTask: () =>
                    void router.navigate(
                      openTaskTarget({
                        workspaceId: personalMeetings.workspaceId!,
                        groupId: personalMeetings.groupId!,
                        conversationId: cloudMeeting.conversationId!,
                      })
                    ),
                }
              : {})}
            onLeave={() => personalMeetings.leave(cloudMeeting.meetingId)}
            {...(cloudMeeting.status === "failed"
              ? {
                  onDismiss: () => {
                    void personalMeetings.dismissFailed(cloudMeeting.meetingId);
                  },
                  ...(cloudMeeting.meetUrl
                    ? {
                        onRetry: async () => {
                          await personalMeetings.join({
                            meetUrl: cloudMeeting.meetUrl!,
                            ...(cloudMeeting.title
                              ? { title: cloudMeeting.title }
                              : {}),
                          });
                        },
                      }
                    : {}),
                  ...(canStart
                    ? {
                        onRecordLocally: () => {
                          void personalMeetings.dismissFailed(cloudMeeting.meetingId);
                          startManual();
                        },
                      }
                    : {}),
                }
              : {})}
          />
        )}
      </div>
    </DraggableRecorder>
  );
}
