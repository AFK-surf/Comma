import { useCallback, useState } from "react";
import { useCall } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import { Button } from "@comma/ui/components/Button";
import {
  FolderIcon,
  MicrophoneIcon,
  MoreHorizontalIcon,
} from "@comma/ui/components/icons";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { toast } from "@comma/ui/components/toast";
import { useRouter } from "@tanstack/react-router";
import { openTaskTarget } from "../tasks/openTaskTarget";
import { useActiveWorkspace } from "../activeWorkspace";
import { useMeetingRecorder } from "../useMeetingRecorder";
import {
  isLocalOnlyRecording,
  useRecordingFileActions,
} from "../useRecordingFileActions";

/**
 * Settings › Meeting › Local recordings & recovery section on desktop.
 * Gives users a permanent handle to open the local recordings folder (repairing
 * any crash-interrupted WAV headers) and retry or clear pending/failed uploads
 * even after a toast has been dismissed.
 */
export function useMeetingRecordingRecovery({
  enabled,
}: {
  enabled: boolean;
}): SettingsPanelSection | null {
  const m = useCommaMessages();
  const call = useCall();
  const router = useRouter({ warn: false });
  const { state } = useMeetingRecorder();
  const activeWorkspaceInfo = useActiveWorkspace();
  const activeWorkspace = activeWorkspaceInfo?.lost
    ? null
    : (activeWorkspaceInfo?.workspace ?? null);
  const activeUsable = activeWorkspace !== null && activeWorkspace.status === undefined;
  const { reveal } = useRecordingFileActions();
  const [openingFolder, setOpeningFolder] = useState(false);
  const [retrying, setRetrying] = useState(false);

  const handleOpenFolder = useCallback(async () => {
    if (openingFolder) return;
    setOpeningFolder(true);
    try {
      const result = await getNativeBridge().audioCapture.openRecordingsFolder();
      if (!result.opened) {
        toast.error(m.settings_meeting_recovery_folder_failed(), {
          id: "meeting-recovery-open-folder",
        });
      } else if (result.repairedCount > 0) {
        toast.success(
          m.settings_meeting_recovery_repaired_toast({
            count: String(result.repairedCount),
          }),
          { id: "meeting-recovery-repaired" }
        );
      }
    } catch {
      toast.error(m.settings_meeting_recovery_folder_failed(), {
        id: "meeting-recovery-open-folder",
      });
    } finally {
      setOpeningFolder(false);
    }
  }, [m, openingFolder]);

  const handleRetry = useCallback(
    async (occurrenceId: string, rebindToActive = false) => {
      if (retrying) return;
      setRetrying(true);
      try {
        await call("meetingRecorder.retryTaskSync", {
          occurrenceId,
          ...(rebindToActive ? { rebindToActive: true } : {}),
        });
      } catch {
        toast.error(m.recording_summary_failed(), { id: "meeting-recovery-retry" });
      } finally {
        setRetrying(false);
      }
    },
    [call, m, retrying]
  );

  if (!enabled) return null;

  const items: SettingsPanelItem[] = [
    {
      id: "meeting.recovery.folder",
      title: m.settings_meeting_recovery_folder_title(),
      description: m.settings_meeting_recovery_folder_description(),
      control: {
        type: "custom",
        content: (
          <Button
            size="medium"
            hierarchy="secondary-gray"
            iconLeading={<FolderIcon />}
            isDisabled={openingFolder}
            isPending={openingFolder}
            onPress={() => void handleOpenFolder()}
          >
            {m.settings_meeting_recovery_open_folder()}
          </Button>
        ),
      },
    },
  ];

  for (const pending of state.pendingSyncs ?? []) {
    const localOnly = isLocalOnlyRecording(pending.recording);
    const statusLabel =
      pending.status === "uploading" && pending.uploadProgress
        ? m.settings_meeting_recovery_status_uploading({
            done: String(pending.uploadProgress.uploadedParts),
            total: String(pending.uploadProgress.totalParts),
          })
        : pending.archive === "missing"
          ? m.settings_meeting_recovery_status_archive_missing()
          : pending.archive === "pending"
            ? m.settings_meeting_recovery_status_archive_pending()
            : pending.archive === "error"
              ? m.settings_meeting_recovery_status_archive_error()
              : pending.status === "error"
                ? m.settings_meeting_recovery_status_error()
                : m.settings_meeting_recovery_status_pending();
    const statusColor =
      pending.status === "uploading"
        ? ("blue" as const)
        : pending.archive === "missing" || pending.archive === "pending"
          ? ("warning" as const)
          : pending.status === "error"
            ? ("error" as const)
            : ("warning" as const);

    const workspaceLabel =
      pending.workspaceKind === "standard"
        ? m.workspace_personal_label()
        : pending.workspaceName;
    const isWorkspaceMismatch = Boolean(
      activeUsable &&
      !pending.archive &&
      pending.workspaceId &&
      pending.workspaceId !== activeWorkspace.id
    );
    const description = workspaceLabel
      ? `${workspaceLabel} · ${pending.recording.file.name}`
      : pending.recording.file.name;

    items.push({
      id: `meeting.recovery.pending.${pending.occurrenceId}`,
      icon: <MicrophoneIcon className="size-4 text-secondary" />,
      title: pending.title,
      description,
      ...(pending.error ? { errorMessage: pending.error } : {}),
      status: {
        label: statusLabel,
        color: statusColor,
        loading: pending.status === "uploading",
      },
      control: {
        type: "menu",
        label: m.settings_meeting_cloud_bot_actions(),
        icon: <MoreHorizontalIcon className="size-4" />,
        disabled: retrying,
        items: [
          ...(pending.task && router
            ? [
                {
                  id: "view-task",
                  label: m.recording_check_summary(),
                  onPress: () =>
                    void router.navigate(
                      openTaskTarget({
                        conversationId: pending.task!.taskId,
                        groupId: pending.task!.groupId,
                        workspaceId: pending.task!.workspaceId,
                      })
                    ),
                },
              ]
            : []),
          ...(isWorkspaceMismatch
            ? [
                {
                  id: "send-to-current-workspace",
                  label: m.settings_meeting_recovery_send_to_current(),
                  onPress: () => void handleRetry(pending.occurrenceId, true),
                },
              ]
            : []),
          {
            id: "retry",
            label: m.common_retry(),
            onPress: () => void handleRetry(pending.occurrenceId, false),
          },
          {
            id: localOnly ? "open-folder" : "show-in-drive",
            label: localOnly
              ? m.settings_meeting_recovery_open_folder()
              : m.ui_meeting_recorder_show_in_drive(),
            onPress: () =>
              void (localOnly ? handleOpenFolder() : reveal(pending.recording)),
          },
          {
            id: "discard",
            label: m.settings_meeting_recovery_dismiss(),
            tone: "destructive" as const,
            onPress: () => {
              void call("meetingRecorder.discardPendingSync", {
                occurrenceId: pending.occurrenceId,
              }).catch(() => undefined);
            },
          },
        ],
      },
    });
  }

  return {
    id: "meeting.recovery",
    title: m.settings_meeting_recovery_section(),
    items,
  };
}
