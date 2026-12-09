import { useCallback, useMemo } from "react";
import {
  getWorkspaceCapabilities,
  type PersonalMeetingAutojoinMode,
  type PersonalMeetingItem,
  type PersonalMeetingSettings,
} from "@comma/core/contract";
import { useCall, useTopic } from "@comma/core-client";
import {
  useActiveWorkspace,
  usePersonalMeetingBotEnabled,
  useWorkspacePreference,
} from "../activeWorkspace";

const ACTIVE_STATUSES = new Set(["joining", "waiting_room", "in_meeting", "leaving"]);
const EMPTY_MEETINGS: PersonalMeetingItem[] = [];
const MEET_CODE_PATTERN = /^[a-z]{3}-[a-z]{4}-[a-z]{3}$/i;
const MEET_URL_PATTERN =
  /^(?:https?:\/\/)?meet\.google\.com\/([a-z]{3}-[a-z]{4}-[a-z]{3})(?:[/?#].*)?$/i;

/** Accepts a Google Meet URL or bare `abc-defg-hij` code and returns a canonical Meet URL. */
export function normalizeGoogleMeetInput(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (MEET_CODE_PATTERN.test(trimmed)) {
    return `https://meet.google.com/${trimmed.toLowerCase()}`;
  }
  const urlMatch = MEET_URL_PATTERN.exec(trimmed);
  if (urlMatch?.[1]) {
    return `https://meet.google.com/${urlMatch[1].toLowerCase()}`;
  }
  return null;
}

export function isPersonalMeetingActive(item: PersonalMeetingItem): boolean {
  return ACTIVE_STATUSES.has(item.status);
}

export function usePersonalMeetings({ enabled = true }: { enabled?: boolean } = {}) {
  const call = useCall();
  const flagEnabled = usePersonalMeetingBotEnabled();
  const activeWorkspace = useActiveWorkspace();
  const prefer = useWorkspacePreference();
  const workspace = activeWorkspace?.workspace;
  const capabilityAllowed =
    enabled &&
    flagEnabled &&
    Boolean(workspace) &&
    getWorkspaceCapabilities(workspace).has("personalMeetingBot");

  const { value, loading } = useTopic(
    capabilityAllowed && prefer !== undefined
      ? { topic: "personalMeetings", prefer }
      : null
  );

  const supported = capabilityAllowed && (value ? value.supported : true);
  const groupId = value?.groupId ?? workspace?.groupId ?? null;
  const workspaceId = value?.workspace ?? workspace?.id ?? null;
  const settings: PersonalMeetingSettings | null = value?.settings ?? null;
  const meetings: PersonalMeetingItem[] = value?.meetings ?? EMPTY_MEETINGS;

  const activeMeeting = useMemo(
    () => meetings.find((item) => isPersonalMeetingActive(item)) ?? null,
    [meetings]
  );
  const failedMeeting: PersonalMeetingItem | null = activeMeeting
    ? null
    : (value?.failedMeeting ?? null);

  const join = useCallback(
    async (input: {
      meetUrl: string;
      title?: string;
      botName?: string;
      language?: string;
      retainAudio?: boolean;
    }) => {
      if (!groupId) throw new Error("Workspace group is not ready.");
      return call("personalMeetings.join", {
        groupId,
        meetUrl: input.meetUrl,
        ...(input.title ? { title: input.title } : {}),
        ...(input.botName ? { botName: input.botName } : {}),
        ...(input.language ? { language: input.language } : {}),
        ...(input.retainAudio !== undefined ? { retainAudio: input.retainAudio } : {}),
      });
    },
    [call, groupId]
  );

  const leave = useCallback(
    async (meetingId: string) => {
      if (!groupId) throw new Error("Workspace group is not ready.");
      return call("personalMeetings.leave", { groupId, meetingId });
    },
    [call, groupId]
  );

  const updateSettings = useCallback(
    async (patch: {
      enabled?: boolean;
      botName?: string | null;
      captionLanguage?: string;
      calendarAutojoinMode?: PersonalMeetingAutojoinMode;
      preferLocalWhenDesktopActive?: boolean;
      retainAudio?: boolean;
      revision?: number;
    }) => {
      if (!groupId) throw new Error("Workspace group is not ready.");
      return call("personalMeetings.updateSettings", { groupId, ...patch });
    },
    [call, groupId]
  );

  const dismissFailed = useCallback(
    (meetingId: string) =>
      call("personalMeetings.dismissFailed", { meetingId }).then(
        () => undefined,
        () => undefined
      ),
    [call]
  );

  const refresh = useCallback(
    () =>
      call("personalMeetings.refresh", prefer ? { prefer } : {}).then(
        () => undefined,
        () => undefined
      ),
    [call, prefer]
  );

  return {
    supported,
    workspaceId,
    groupId,
    settings,
    meetings,
    activeMeeting,
    failedMeeting,
    loading: capabilityAllowed && (loading || !value),
    settingsError: value?.settingsError ?? false,
    meetingsError: value?.meetingsError ?? false,
    join,
    leave,
    dismissFailed,
    updateSettings,
    refresh,
  };
}
