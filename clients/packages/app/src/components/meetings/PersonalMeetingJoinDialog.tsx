import { useState } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import { CircleInfoIcon } from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { GoogleMeetAppTileLogo } from "@comma/ui/components/provider-brand-logos";
import { toast } from "@comma/ui/components/toast";
import { useMeetingRecorder } from "../useMeetingRecorder";
import { normalizeGoogleMeetInput, usePersonalMeetings } from "./usePersonalMeetings";

export interface PersonalMeetingJoinDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onOpenTask?: (target: {
    workspaceId: string;
    groupId: string;
    conversationId: string;
  }) => void;
}

function errorCode(error: unknown): string | undefined {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" ? code : undefined;
}

export function PersonalMeetingJoinDialog({
  open,
  onOpenChange,
  onOpenTask,
}: PersonalMeetingJoinDialogProps) {
  const m = useCommaMessages();
  const { workspaceId, groupId, settings, join } = usePersonalMeetings({
    enabled: open,
  });
  const { state: recorderState } = useMeetingRecorder();
  const [urlInput, setUrlInput] = useState("");
  const [titleInput, setTitleInput] = useState("");
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();

  if (!open) return null;

  const normalizedUrl = normalizeGoogleMeetInput(urlInput);
  const effectiveBotName = settings?.effectiveBotName ?? "Comma";
  const localRecordingActive =
    recorderState.phase === "recording" || recorderState.phase === "paused";

  const close = () => {
    if (pending) return;
    setUrlInput("");
    setTitleInput("");
    setError(undefined);
    onOpenChange(false);
  };

  const handleJoin = async () => {
    if (!normalizedUrl || pending) return;
    setPending(true);
    setError(undefined);
    try {
      const joined = await join({
        meetUrl: normalizedUrl,
        ...(titleInput.trim() ? { title: titleInput.trim() } : {}),
      });
      const shownBotName = joined.botName ?? effectiveBotName;
      toast.success(m.personal_meeting_bot_joined_toast({ botName: shownBotName }), {
        id: `personal-meeting-joined-${joined.meetingId}`,
        ...(joined.conversationId && workspaceId && groupId && onOpenTask
          ? {
              action: {
                label: m.personal_meeting_bot_view_task(),
                onClick: () =>
                  onOpenTask({
                    workspaceId,
                    groupId,
                    conversationId: joined.conversationId!,
                  }),
              },
            }
          : {}),
      });
      setUrlInput("");
      setTitleInput("");
      onOpenChange(false);
    } catch (failure) {
      const code = errorCode(failure);
      const status = (failure as { status?: unknown } | null)?.status;
      if (code === "personal_meeting_concurrency_limit" || status === 429) {
        setError(m.personal_meeting_bot_join_limit());
      } else if (code === "personal_meeting_bot_disabled") {
        setError(m.personal_meeting_bot_join_disabled());
      } else if (code === "invalid_meet_url") {
        setError(m.personal_meeting_bot_join_invalid_url());
      } else if (
        code === "meeting_runtime_not_configured" ||
        code === "personal_meeting_settings_unavailable" ||
        (typeof status === "number" && status >= 500)
      ) {
        setError(m.personal_meeting_bot_join_unavailable());
      } else if (code === "network" || code === "timeout") {
        setError(m.personal_meeting_bot_join_network());
      } else {
        setError(m.personal_meeting_bot_join_failed());
      }
    } finally {
      setPending(false);
    }
  };

  return (
    <Dialog
      isDismissable={!pending}
      isOpen={open}
      onOpenChange={(nextOpen) => {
        if (!nextOpen) close();
      }}
      title={m.personal_meeting_bot_join_title()}
      description={m.personal_meeting_bot_join_description({
        botName: effectiveBotName,
      })}
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          disabled: pending,
          onPress: close,
        },
        {
          label: m.personal_meeting_bot_join_action(),
          hierarchy: "primary",
          disabled: !normalizedUrl || pending,
          onPress: () => void handleJoin(),
        },
      ]}
    >
      <div className="flex w-full flex-col gap-lg">
        <InputField
          name="meetUrl"
          type="url"
          className="w-full"
          wrapperClassName="w-full"
          label={m.personal_meeting_bot_url_label()}
          leadingIcon={<GoogleMeetAppTileLogo className="size-4" />}
          placeholder={m.personal_meeting_bot_url_placeholder()}
          value={urlInput}
          disabled={pending}
          onChange={(event) => {
            setUrlInput(event.target.value);
            if (error) setError(undefined);
          }}
          {...(error
            ? { errorMessage: error }
            : urlInput.trim() && !normalizedUrl
              ? { hint: m.personal_meeting_bot_url_invalid() }
              : {})}
        />
        <InputField
          name="meetingTitle"
          type="text"
          className="w-full"
          wrapperClassName="w-full"
          label={m.personal_meeting_bot_meeting_title_label()}
          placeholder={m.personal_meeting_bot_meeting_title_placeholder()}
          maxLength={120}
          value={titleInput}
          disabled={pending}
          onChange={(event) => setTitleInput(event.target.value)}
        />
        {localRecordingActive && (
          <output
            data-testid="personal-meeting-double-record-warning"
            className="flex items-start gap-sm rounded-lg bg-tertiary px-md py-sm text-sm text-secondary"
          >
            <CircleInfoIcon
              aria-hidden
              className="my-xxs size-4 shrink-0 text-fg-warning-secondary"
            />
            <span className="min-w-0 text-pretty">
              {m.personal_meeting_bot_double_record_warning()}
            </span>
          </output>
        )}
      </div>
    </Dialog>
  );
}
