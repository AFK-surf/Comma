import { useCallback, useState, type ReactNode } from "react";
import type { PersonalMeetingAutojoinMode } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { ChevronRightSmallIcon, MoreHorizontalIcon } from "@comma/ui/components/icons";
import { GoogleMeetAppTileLogo } from "@comma/ui/components/provider-brand-logos";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { toast } from "@comma/ui/components/toast";
import { PersonalMeetingJoinDialog } from "./PersonalMeetingJoinDialog";
import { usePersonalMeetings } from "./usePersonalMeetings";

const CAPTION_LANGUAGE_OPTIONS = [
  { id: "auto", label: null },
  { id: "cmn-Hans-CN", label: "简体中文" },
  { id: "en-US", label: "English" },
  { id: "ja-JP", label: "日本語" },
  { id: "ko-KR", label: "한국어" },
  { id: "es-ES", label: "Español" },
  { id: "fr-FR", label: "Français" },
  { id: "de-DE", label: "Deutsch" },
] as const;

function statusBadge(
  status: string,
  m: ReturnType<typeof useCommaMessages>
): { label: string; color: "success" | "warning" | "blue" | "gray" } {
  switch (status) {
    case "waiting_room":
      return {
        label: m.personal_meeting_bot_status_waiting_room(),
        color: "warning",
      };
    case "in_meeting":
      return {
        label: m.personal_meeting_bot_status_in_meeting(),
        color: "success",
      };
    case "leaving":
      return {
        label: m.personal_meeting_bot_status_leaving(),
        color: "gray",
      };
    default:
      return {
        label: m.personal_meeting_bot_status_joining(),
        color: "blue",
      };
  }
}

/**
 * Settings › Meeting › Cloud meeting bot section for personal (`standard`) workspaces.
 * Returns `null` on team and guest workspaces so no unsupported controls or requests appear.
 */
export function usePersonalMeetingSettings({
  enabled,
  onOpenTask,
}: {
  enabled: boolean;
  onOpenTask?: (target: {
    workspaceId: string;
    groupId: string;
    conversationId: string;
  }) => void;
}): { section: SettingsPanelSection; overlay: ReactNode } | null {
  const m = useCommaMessages();
  const {
    supported,
    workspaceId,
    groupId,
    settings,
    activeMeeting,
    loading,
    settingsError,
    leave,
    updateSettings,
  } = usePersonalMeetings({ enabled });

  const [busy, setBusy] = useState(false);
  const [joinOpen, setJoinOpen] = useState(false);
  const [nameDialogOpen, setNameDialogOpen] = useState(false);
  const [nameDraft, setNameDraft] = useState("");
  const [nameError, setNameError] = useState<string>();

  const savePatch = useCallback(
    async (patch: Parameters<typeof updateSettings>[0]) => {
      setBusy(true);
      try {
        await updateSettings({
          ...patch,
          ...(settings ? { revision: settings.revision } : {}),
        });
      } catch {
        toast.error(m.settings_meeting_cloud_bot_save_failed(), {
          id: "personal-meeting-settings-save",
        });
      } finally {
        setBusy(false);
      }
    },
    [m, settings, updateSettings]
  );

  if (!supported) return null;

  const controlsDisabled = busy || loading || !settings;

  const items: SettingsPanelItem[] = [];

  if (activeMeeting) {
    const badge = statusBadge(activeMeeting.status, m);
    const conversationId = activeMeeting.conversationId;
    // The meeting is the row; its state is the trailing dot, and its actions
    // wait in a menu, as a connected service's do.
    items.push({
      id: "meeting.cloud-bot.active",
      icon: <GoogleMeetAppTileLogo />,
      title:
        activeMeeting.title ||
        activeMeeting.meetCode ||
        activeMeeting.meetUrl ||
        m.settings_meeting_cloud_bot_active(),
      status: {
        label: badge.label,
        color: badge.color,
        loading:
          activeMeeting.status === "joining" || activeMeeting.status === "leaving",
      },
      control: {
        type: "menu",
        label: m.settings_meeting_cloud_bot_actions(),
        icon: <MoreHorizontalIcon className="size-4" />,
        disabled: busy || activeMeeting.status === "leaving",
        items: [
          ...(conversationId && workspaceId && groupId && onOpenTask
            ? [
                {
                  id: "view-task",
                  label: m.personal_meeting_bot_view_task(),
                  onPress: () => onOpenTask({ workspaceId, groupId, conversationId }),
                },
              ]
            : []),
          {
            id: "leave",
            label: m.personal_meeting_bot_leave_action(),
            tone: "destructive" as const,
            onPress: () => {
              setBusy(true);
              void leave(activeMeeting.meetingId)
                .catch(() =>
                  toast.error(m.personal_meeting_bot_leave_failed(), {
                    id: `personal-meeting-leave-${activeMeeting.meetingId}`,
                  })
                )
                .finally(() => setBusy(false));
            },
          },
        ],
      },
    });
  }

  const openNameDialog = () => {
    setNameDraft(settings?.botName ?? "");
    setNameError(undefined);
    setNameDialogOpen(true);
  };

  items.push(
    {
      id: "meeting.cloud-bot.name",
      title: m.settings_meeting_cloud_bot_name(),
      description: m.settings_meeting_cloud_bot_name_description(),
      ...(settingsError
        ? { errorMessage: m.settings_meeting_cloud_bot_load_failed() }
        : {}),
      // The current name is the control, as Settings shows a profile's name.
      ...(settings
        ? {
            control: {
              type: "custom" as const,
              content: (
                <Button
                  aria-label={`${m.settings_meeting_cloud_bot_name_edit()}: ${settings.effectiveBotName}`}
                  className="max-w-72 gap-xs text-quaternary"
                  hierarchy="link-gray"
                  iconTrailing={<ChevronRightSmallIcon className="size-4 shrink-0" />}
                  isDisabled={controlsDisabled}
                  onPress={openNameDialog}
                  size="medium"
                >
                  <span className="max-w-64 truncate">{settings.effectiveBotName}</span>
                </Button>
              ),
            },
          }
        : {}),
    },
    {
      id: "meeting.cloud-bot.language",
      title: m.settings_meeting_cloud_bot_language(),
      description: m.settings_meeting_cloud_bot_language_description(),
      control: {
        type: "dropdown",
        value: settings?.captionLanguage ?? "auto",
        placeholder: m.settings_meeting_cloud_bot_language_auto(),
        disabled: controlsDisabled,
        items: CAPTION_LANGUAGE_OPTIONS.map((option) => ({
          id: option.id,
          label: option.label ?? m.settings_meeting_cloud_bot_language_auto(),
        })),
        onChange: (value) => void savePatch({ captionLanguage: value }),
      },
    },
    {
      id: "meeting.cloud-bot.retain-audio",
      title: m.settings_meeting_cloud_bot_retain_audio(),
      description: m.settings_meeting_cloud_bot_retain_audio_description(),
      control: {
        type: "toggle",
        checked: settings?.retainAudio ?? true,
        disabled: controlsDisabled,
        onChange: (event) => void savePatch({ retainAudio: event.target.checked }),
      },
    },
    {
      id: "meeting.cloud-bot.prefer-local",
      title: m.settings_meeting_cloud_bot_prefer_local(),
      description: m.settings_meeting_cloud_bot_prefer_local_description(),
      control: {
        type: "toggle",
        checked: settings?.preferLocalWhenDesktopActive ?? true,
        disabled: controlsDisabled,
        onChange: (event) =>
          void savePatch({
            preferLocalWhenDesktopActive: event.target.checked,
          }),
      },
    },
    {
      id: "meeting.cloud-bot.autojoin",
      title: m.settings_meeting_cloud_bot_autojoin(),
      description: m.settings_meeting_cloud_bot_autojoin_description(),
      control: {
        type: "dropdown",
        value: settings?.calendarAutojoinMode ?? "off",
        placeholder: m.settings_meeting_cloud_bot_autojoin_off(),
        disabled: controlsDisabled,
        items: [
          { id: "off", label: m.settings_meeting_cloud_bot_autojoin_off() },
          { id: "all_non_solo", label: m.settings_meeting_cloud_bot_autojoin_all() },
          {
            id: "external_only",
            label: m.settings_meeting_cloud_bot_autojoin_external(),
          },
          {
            id: "organized_by_me",
            label: m.settings_meeting_cloud_bot_autojoin_host(),
          },
        ],
        onChange: (value) =>
          void savePatch({
            calendarAutojoinMode: value as PersonalMeetingAutojoinMode,
          }),
      },
    }
  );

  const section: SettingsPanelSection = {
    id: "meeting.cloud-bot",
    title: m.settings_meeting_cloud_bot_section(),
    description: m.settings_meeting_cloud_bot_description(),
    titleAction: (
      <Button
        size="small"
        hierarchy="secondary-gray"
        disabled={controlsDisabled}
        onPress={() => setJoinOpen(true)}
      >
        {m.settings_meeting_cloud_bot_invite()}
      </Button>
    ),
    items,
  };

  const handleSaveName = async () => {
    setBusy(true);
    setNameError(undefined);
    try {
      const trimmed = nameDraft.trim();
      await updateSettings({
        botName: trimmed === "" ? null : trimmed,
        ...(settings ? { revision: settings.revision } : {}),
      });
      setNameDialogOpen(false);
    } catch {
      setNameError(m.settings_meeting_cloud_bot_save_failed());
    } finally {
      setBusy(false);
    }
  };

  const overlay = (
    <>
      <PersonalMeetingJoinDialog
        open={joinOpen}
        onOpenChange={setJoinOpen}
        {...(onOpenTask ? { onOpenTask } : {})}
      />
      {nameDialogOpen && (
        <Dialog
          isDismissable={!busy}
          isOpen={nameDialogOpen}
          onOpenChange={(open) => {
            if (!open && !busy) setNameDialogOpen(false);
          }}
          title={m.settings_meeting_cloud_bot_name_dialog_title()}
          description={m.settings_meeting_cloud_bot_name_dialog_description()}
          variant="input"
          input={{
            autoFocus: true,
            name: "botName",
            label: m.settings_meeting_cloud_bot_name(),
            // Only an unnamed bot's current name is the default the field falls back to.
            ...(settings?.botName === null
              ? { placeholder: settings.effectiveBotName }
              : {}),
            maxLength: 60,
            value: nameDraft,
            disabled: busy,
            onChange: (event) => {
              setNameDraft(event.target.value);
              if (nameError) setNameError(undefined);
            },
            ...(nameError ? { errorMessage: nameError } : {}),
          }}
          actions={[
            {
              label: m.settings_profile_cancel(),
              hierarchy: "secondary-gray",
              disabled: busy,
              onPress: () => setNameDialogOpen(false),
            },
            {
              label: m.settings_profile_save(),
              hierarchy: "primary",
              disabled: busy,
              onPress: () => void handleSaveName(),
            },
          ]}
        />
      )}
    </>
  );

  return { section, overlay };
}
