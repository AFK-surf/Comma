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
  const { state } = useMeetingRecorder();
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

  const handleRetryAll = useCallback(async () => {
    if (retrying) return;
    setRetrying(true);
    try {
      await call("meetingRecorder.retryTaskSync", {});
    } catch {
      toast.error(m.recording_summary_failed(), { id: "meeting-recovery-retry" });
    } finally {
      setRetrying(false);
    }
  }, [call, m, retrying]);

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
            size="sm"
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
        : pending.status === "error"
          ? m.settings_meeting_recovery_status_error()
          : m.settings_meeting_recovery_status_pending();

    items.push({
      id: `meeting.recovery.pending.${pending.occurrenceId}`,
      icon: <MicrophoneIcon className="size-4 text-secondary" />,
      title: pending.title,
      description: pending.recording.file.name,
      ...(pending.error ? { errorMessage: pending.error } : {}),
      status: {
        label: statusLabel,
        color:
          pending.status === "error"
            ? "error"
            : pending.status === "uploading"
              ? "blue"
              : "warning",
        loading: pending.status === "uploading",
      },
      control: {
        type: "menu",
        label: m.settings_meeting_cloud_bot_actions(),
        icon: <MoreHorizontalIcon className="size-4" />,
        disabled: retrying,
        items: [
          {
            id: "retry",
            label: m.common_retry(),
            onPress: () => void handleRetryAll(),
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
