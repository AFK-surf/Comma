import { useCommaMessages } from "@comma/i18n/react";
import { Button, CloseButton } from "../Button";
import { meetingWaveformLevel } from "./waveformLevel";
import {
  ExclamationTriangleIcon,
  FolderIcon,
  PauseIcon,
  PlayIcon,
  ReloadIcon,
  StopIcon,
} from "../icons";
import { CommaMark } from "../login/BrandMarks";
import { AiInputVoiceWaveform } from "../ai-input/voice/AiInputVoiceWaveform";

export interface MeetingRecordingBlockProps {
  paused: boolean;
  level: number;
  phase?: "recording" | "paused" | "saving" | "error";
  permission?: "unknown" | "granted" | "suspected_denied";
  microphone?: "off" | "on" | "unavailable";
  issue?: string;
  syncError?: boolean;
  uploadProgress?: {
    uploadedParts: number;
    totalParts: number;
  };
  onPause(): void;
  onResume(): void;
  onStop(): void;
  onOpenPermissionSettings?: () => void;
  onOpenRecordingsFolder?: () => void;
  onRetry?: () => void;
  onRebindRetry?: () => void;
  rebindRetryLabel?: string;
  onDismiss?: () => void;
}

/** Figma 1457:17693, Frame 1686557479. One shared capture, no local recorder. */
export function MeetingRecordingBlock({
  paused,
  level,
  phase,
  permission,
  microphone,
  issue,
  syncError = false,
  uploadProgress,
  onPause,
  onResume,
  onStop,
  onOpenPermissionSettings,
  onOpenRecordingsFolder,
  onRetry,
  onRebindRetry,
  rebindRetryLabel,
  onDismiss,
}: MeetingRecordingBlockProps) {
  const m = useCommaMessages();
  const resolvedPhase = phase ?? (paused ? "paused" : "recording");

  if (resolvedPhase === "saving") {
    const percent =
      uploadProgress && uploadProgress.totalParts > 0
        ? Math.min(
            100,
            Math.round((uploadProgress.uploadedParts / uploadProgress.totalParts) * 100)
          )
        : undefined;
    const statusText = uploadProgress
      ? m.ui_meeting_recorder_block_uploading({
          done: String(uploadProgress.uploadedParts),
          total: String(uploadProgress.totalParts),
        })
      : m.ui_meeting_recorder_block_saving();
    return (
      <div
        className="comma-recording-block"
        data-slot="meeting-recording-block"
        data-phase="saving"
      >
        <div className="flex items-center gap-md" data-recorder-drag-handle>
          <CommaMark
            className="size-4 shrink-0 text-primary"
            viewBox="3.75 4.44 40.56 40.56"
          />
          <span className="min-w-0 flex-1 truncate text-mini comma-shiny-text">
            {statusText}
          </span>
        </div>
        <div
          className="h-1.5 w-full overflow-hidden rounded-full bg-quaternary"
          data-slot="meeting-recording-progress"
        >
          <div
            className="h-full rounded-full bg-brand-solid transition-[width] duration-200"
            style={{ width: `${percent ?? 30}%` }}
          />
        </div>
      </div>
    );
  }

  if (resolvedPhase === "error") {
    const title = syncError
      ? m.ui_meeting_recorder_block_sync_error()
      : m.ui_meeting_recorder_block_error();
    const hasTwo = Boolean(onRetry && onOpenRecordingsFolder);
    return (
      <div
        className="comma-recording-block"
        data-slot="meeting-recording-block"
        data-phase="error"
      >
        <div className="flex items-center gap-md" data-recorder-drag-handle>
          <span className="inline-flex size-4 shrink-0 items-center justify-center">
            <ExclamationTriangleIcon className="size-4 text-error-primary" />
          </span>
          <span className="min-w-0 flex-1 truncate text-mini font-medium text-error-primary">
            {title}
          </span>
          {onDismiss && (
            <CloseButton
              aria-label={m.ui_meeting_recorder_block_dismiss()}
              onPress={onDismiss}
              size="md"
            />
          )}
        </div>
        {issue && (
          <p
            className="line-clamp-2 text-xs leading-snug text-secondary"
            data-slot="meeting-recording-error"
            role="alert"
          >
            {issue}
          </p>
        )}
        {(onRetry || onOpenRecordingsFolder || onRebindRetry) && (
          <div className="flex flex-col gap-xs">
            {(onRetry || onOpenRecordingsFolder) && (
              <div className={hasTwo ? "grid grid-cols-2 gap-sm" : "flex"}>
                {onOpenRecordingsFolder && (
                  <Button
                    size="small"
                    hierarchy="secondary-gray"
                    className="h-7 min-w-0 flex-1 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                    iconLeading={<FolderIcon />}
                    onPress={onOpenRecordingsFolder}
                  >
                    {m.ui_meeting_recorder_block_open_folder()}
                  </Button>
                )}
                {onRetry && (
                  <Button
                    size="small"
                    hierarchy="primary"
                    className="h-7 min-w-0 flex-1 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                    iconLeading={<ReloadIcon />}
                    onPress={onRetry}
                  >
                    {m.common_retry()}
                  </Button>
                )}
              </div>
            )}
            {onRebindRetry && (
              <Button
                size="small"
                hierarchy="secondary-gray"
                className="h-7 w-full min-w-0 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                iconLeading={<ReloadIcon />}
                onPress={onRebindRetry}
              >
                {rebindRetryLabel ?? m.ui_meeting_recorder_block_retry_in_workspace()}
              </Button>
            )}
          </div>
        )}
      </div>
    );
  }

  const permissionWarn = permission === "suspected_denied";
  const captureWarn =
    !permissionWarn && (microphone === "unavailable" || Boolean(issue));

  return (
    <div
      className="comma-recording-block"
      data-slot="meeting-recording-block"
      data-paused={paused || undefined}
    >
      <div className="flex items-center gap-md" data-recorder-drag-handle>
        <CommaMark className="size-4 text-primary" viewBox="3.75 4.44 40.56 40.56" />
        <span
          className={paused ? "text-mini text-disabled" : "text-mini comma-shiny-text"}
        >
          {paused
            ? m.ui_meeting_recorder_paused()
            : m.ui_meeting_recorder_block_recording()}
        </span>
      </div>
      <div className="flex h-6 w-full" aria-hidden={paused || undefined}>
        <AiInputVoiceWaveform
          label={m.ui_meeting_recorder_block_recording()}
          level={paused ? 0 : meetingWaveformLevel(level)}
        />
      </div>
      {permissionWarn ? (
        <div
          className="flex items-center gap-xs text-xs text-fg-warning-secondary"
          data-slot="meeting-recording-warning"
        >
          <ExclamationTriangleIcon className="size-3.5 shrink-0" />
          <span className="min-w-0 flex-1 leading-snug">
            {m.ui_meeting_recorder_block_no_audio()}
          </span>
          {onOpenPermissionSettings && (
            <Button
              size="small"
              hierarchy="link-color"
              className="shrink-0 text-xs"
              onPress={onOpenPermissionSettings}
            >
              {m.ui_meeting_recorder_block_open_settings()}
            </Button>
          )}
        </div>
      ) : captureWarn ? (
        <div
          className="flex items-start gap-xs text-xs text-fg-warning-secondary"
          data-slot="meeting-recording-warning"
        >
          <ExclamationTriangleIcon className="mt-xxs size-3.5 shrink-0" />
          <span className="line-clamp-2 min-w-0 flex-1 leading-snug">
            {issue || m.ui_meeting_recorder_block_mic_unavailable()}
          </span>
        </div>
      ) : null}
      <div className="grid grid-cols-[minmax(0,1fr)_minmax(0,1.4fr)] gap-xs">
        <Button
          size="small"
          hierarchy="secondary-gray"
          className="h-[26px] min-w-0 px-xs"
          iconLeading={paused ? <PlayIcon /> : <PauseIcon />}
          onPress={paused ? onResume : onPause}
        >
          {paused
            ? m.ui_meeting_recorder_block_resume()
            : m.ui_meeting_recorder_block_pause()}
        </Button>
        <Button
          size="small"
          hierarchy="destructive"
          className="h-[26px] min-w-0 px-xs"
          iconLeading={<StopIcon />}
          onPress={onStop}
        >
          {m.ui_meeting_recorder_block_stop()}
        </Button>
      </div>
    </div>
  );
}
