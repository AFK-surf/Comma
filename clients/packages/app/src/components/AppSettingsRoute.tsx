import { getWorkspaceCapabilities } from "@comma/core/contract";
import { useBrowserSettingsCategory } from "./chat/useBrowserSettingsCategory";
import { useAirDropNameSetting } from "./useAirDropNameSetting";
import { useSkydiveAuth } from "./useSkydiveAuth";
import { useProactiveSetting } from "./recommendations/useProactiveSetting";
import { useProactivityNativeSettings } from "./proactivity/useProactivityNativeSettings";
import { useProactivitySettingsCategory } from "./proactivity/useProactivitySettingsCategory";
import {
  isSingleGrant,
  useSystemPermissions,
  type ComputerUseGrantId,
  type PermissionStatus,
  type SingleGrantId,
  type SystemPermissionId,
  type SystemPermissionRow,
} from "./permissions/systemPermissions";
import { useWeChatIntegration } from "./useWeChatIntegration";
import { useModelsCategory } from "./models/useModelsCategory";
import { useArchivedTasksCategory } from "./tasks/useArchivedTasksCategory";
import { useSharedTasksCategory } from "./tasks/useSharedTasksCategory";
import { useTaskRequestsCategory } from "./tasks/useTaskRequestsCategory";
import { useMiniAppsSettingsCategory } from "./apps/useMiniAppsSettingsCategory";
import { useDeviceSettingsCategory } from "./devices/useDeviceSettingsCategory";
import { useTaskLabelsCategory } from "./tasks/useTaskLabelsCategory";
import { useCondensedWorkspaceCategory } from "./condensed-workspace/useCondensedWorkspaceCategory";
import { useRouterApiKeysCategory } from "./inbound-api/useRouterApiKeysCategory";
import { useVoiceSettingsCategory } from "./voice/useVoiceSettingsCategory";
import { usePersonalMeetingSettings } from "./meetings/usePersonalMeetingSettings";
import { useMeetingRecordingRecovery } from "./meetings/useMeetingRecordingRecovery";
import { openTaskTarget } from "./tasks/openTaskTarget";
import { NewStationTaskDialog } from "./tasks/station/NewStationTaskDialog";

// The settings' editor of `/new-task`'s choices is never closed by itself.
const closeNothing = () => {};
import { useRouter } from "@tanstack/react-router";
import { useSignalIntegration } from "./signal/useSignalIntegration";
import { useIMessageIntegration } from "./imessage/useIMessageIntegration";
import { useLineIntegration } from "./line/useLineIntegration";
import { useTailscaleCategory } from "./tailscale/useTailscaleCategory";
import { useLinearIntegration } from "./linear/useLinearIntegration";
import { supportedLocales, type CommaLocale } from "@comma/i18n";
import {
  commaDefaultHomeViewSchema,
  defaultCommaClientSettings,
  getNativeBridge,
  notchSideWidthRange,
  quickChatShortcutText,
  resolveQuickChatShortcut,
  type CommaClientSettings,
  type GlobalShortcut,
  type ProactivityState,
  type QuickChatShortcut,
} from "@comma/native-bridge";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { getActiveCommaConfig } from "@comma/config";
import { useCall, useTopic, useWarmTopic } from "@comma/core-client";
import { useCommaI18n, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { ChevronRightSmallIcon, VolumeFullIcon } from "@comma/ui/components/icons";
import {
  createSettingsRegistry,
  NotchWidthSetting,
  SettingsDialog,
  type SettingsCategoryDefinition,
  type SettingsCategoryGroupDefinition,
} from "@comma/ui/components/settings";
import { Dialog } from "@comma/ui/components/dialog";
import { fontFamily as fontFamilyTokens } from "@comma/ui/tokens";
import { TelegramProviderLogo } from "@comma/ui/components/provider-brand-logos";
import { toast } from "@comma/ui/components/toast";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  type AppKeybinding,
  detectAppKeybindingPlatform,
} from "@comma/ui/components/settings-shortcut";
import { type DropdownItem } from "@comma/ui/components/dropdown";
import {
  type SettingsControl,
  type SettingsPanelItem,
  type SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import {
  type CommaRecommendationEnvelope,
  type CommaRecommendationSettingsPatch,
} from "@comma/core/api-schemas";
import { ThemePicker } from "./commaCustomThemeStudio";
import { WindowTransparencySetting } from "./WindowTransparencySetting";
import {
  commaFontFamilyStack,
  useCommaAppearance,
  type CommaFontSizePreference,
} from "./commaAppearance";
import { useLocalFontFamilies } from "./localFontFamilies";
import { useCommaAppPreferences } from "./commaAppPreferences";
import { useLocationSharing } from "./location/locationSharing";
import {
  isReplyStyle,
  useRouterReplyStyle,
} from "./router-identity/useRouterReplyStyle";
import { RouterInstructionsDialog } from "./router-identity/RouterInstructionsDialog";
import { useRouterInstructions } from "./router-identity/useRouterInstructions";
import {
  useCommaClientSettings,
  useCommaClientSettingsPending,
} from "./commaClientSettings";
import {
  playNotificationSound,
  playRequestSound,
} from "./notifications/notificationSound";
import { captureCommaChannelsOpened } from "../analytics/client";
import { ShellIconButtonControl } from "./ShellIconButton";
import { useCommaAuth } from "./auth-context";
import { useAppShortcutCopy } from "./shortcuts/appShortcutCopy";
import { UserAvatar } from "./UserAvatar";
import { LinkProviderIcon } from "./links/linkPreviewCards";
import { useProfileAvatarUrl } from "./useProfileAvatarUrl";
import { AccountDeletionDialog } from "./AccountDeletionDialog";
import { EmailChangeDialog } from "./EmailChangeDialog";
import { AvatarCropDialog } from "./profile/AvatarCropDialog";
import { avatarTypes, isAcceptedAvatarFile } from "./profile/avatarImage";
import { useOptionalCommandPalette } from "./search/CommandPaletteContext";
import { useCommaSettingsOverlay } from "./settingsOverlay";
import {
  SettingsPageTrailProvider,
  useSettingsCategoryTrail,
} from "./settingsPageTrail";
import { useOnboardingReplaySection } from "./onboarding/useOnboardingReplaySection";
import { useAboutSettingsCategory } from "./useAboutSettingsCategory";
import { needsDesktopApp, requestDesktopApp } from "./DesktopAppPrompt";
import {
  appShortcutDefinitions,
  type AppShortcutId,
} from "./shortcuts/appShortcutRegistry";
import { useCommaAppShortcuts } from "./shortcuts/commaAppShortcuts";
import {
  appBindingConflictsWithGlobalShortcut,
  findAppShortcutConflictForGlobalShortcut,
  sameGlobalShortcut,
} from "./shortcuts/globalShortcutConflict";
import {
  useActiveWorkspace,
  useActiveWorkspaceId,
  usePeopleEnabled,
  useWorkspacePreference,
  useWorkspaces,
} from "./activeWorkspace";
import { useUsageBillingCategory } from "./billing/useUsageBillingCategory";
import { useRouterThreadsEnabled } from "./router-threads/routerThreadHost";
import {
  isTeamSettingsCategory,
  unavailableWorkspaceSetting,
  useTeamWorkspaceSettingsGroup,
} from "./team-settings/useTeamWorkspaceSettings";
import {
  openNativePlatformExternalUrl,
  openNativePlatformExternalUrlFromUserAction,
} from "../nativePlatformActions";

const fontSizePreferences = ["smaller", "small", "default", "large", "larger"] as const;
// Font menu keys. The prefix keeps a family named "default" apart from Comma's own.
const defaultFontFamilyKey = "default";
const fontFamilyKeyPrefix = "family:";
// Initial source discovery is one provider listing with an 8-second transport
// budget; wait it out here instead of reporting a load failure early.

function deviceTimeZone() {
  return Intl.DateTimeFormat().resolvedOptions().timeZone;
}

function formatDeliveryTime(hour: number, minute: number) {
  return `${hour.toString().padStart(2, "0")}:${minute.toString().padStart(2, "0")}`;
}

function isLocale(value: string): value is CommaLocale {
  return supportedLocales.some((locale) => locale === value);
}

function isFontSizePreference(value: string): value is CommaFontSizePreference {
  return fontSizePreferences.some((preference) => preference === value);
}

// A guest Session keeps only device-local preferences and its account row.
const guestSettingsCategoryIds = new Set([
  "general",
  "privacy",
  "profile",
  "appearance",
  "notifications",
  "keyboard-shortcuts",
  "about",
]);
const guestHiddenSettingsSectionIds = new Set([
  "profile.danger",
  "general.tone",
  "general.system-prompt",
  "general.airdrop",
  "general.new-task",
  // A guest Session has no onboarding to replay.
  "general.onboarding",
]);
const guestHiddenShortcutIds = new Set<AppShortcutId>([
  "go-inbox",
  "go-drive",
  "go-tasks",
  "go-plugins",
  "new-task",
  "toggle-right-sidebar",
  "toggle-comma-chat",
]);

function guestSettingsGroups(
  groups: readonly SettingsCategoryGroupDefinition[],
  accountItems: SettingsPanelItem[]
): SettingsCategoryGroupDefinition[] {
  return groups.flatMap((group) => {
    const categories = group.categories
      .filter((category) => guestSettingsCategoryIds.has(category.id))
      .map((category): SettingsCategoryDefinition => {
        // General's overlay renames this device for AirDrop from the account.
        const { overlay: _overlay, ...withoutOverlay } = category;
        return {
          ...(category.id === "general" ? withoutOverlay : category),
          sections: category.sections
            .filter((section) => !guestHiddenSettingsSectionIds.has(section.id))
            .map((section) =>
              section.id === "profile.account"
                ? { ...section, items: accountItems }
                : section
            ),
        };
      });
    return categories.length > 0 ? [{ ...group, categories }] : [];
  });
}

// Read from the hash rather than the router: this route also renders in unit
// tests, which have no RouterProvider above it.
function readLinkedSettingsParam(
  name: "category" | "profile" | "invite" | "link"
): string | undefined {
  if (typeof window === "undefined") return undefined;
  const hash = window.location.hash;
  const queryStart = hash.indexOf("?");
  if (queryStart < 0) return undefined;
  const value = new URLSearchParams(hash.slice(queryStart + 1)).get(name);
  return value ? value : undefined;
}

function useLinkedSettingsParam(
  name: "category" | "profile" | "invite" | "link"
): string | undefined {
  const [value, setValue] = useState(() => readLinkedSettingsParam(name));
  useEffect(() => {
    if (typeof window === "undefined") return undefined;
    const sync = () => setValue(readLinkedSettingsParam(name));
    sync();
    window.addEventListener("hashchange", sync);
    window.addEventListener("popstate", sync);
    return () => {
      window.removeEventListener("hashchange", sync);
      window.removeEventListener("popstate", sync);
    };
  }, [name]);
  return value;
}

type AppSettingsRouteProps = {
  additionalSystemCategories?: readonly SettingsCategoryDefinition[];
};

// Back and forward step through the categories and second-level pages this
// Settings has shown (settingsPageTrail.tsx). The trail sits above the page,
// whose category hooks own the second-level pages.
export function AppSettingsRoute(props: AppSettingsRouteProps) {
  const linkedCategoryId = useLinkedSettingsParam("category");
  const { category: requestedCategoryId } = useCommaSettingsOverlay();
  return (
    <SettingsPageTrailProvider
      initialCategory={linkedCategoryId ?? requestedCategoryId ?? "general"}
    >
      <AppSettingsPage {...props} />
    </SettingsPageTrailProvider>
  );
}

function AppSettingsPage({ additionalSystemCategories = [] }: AppSettingsRouteProps) {
  // `/#/settings?category=<id>` opens Settings on that category (the Routines
  // menu links straight to Routines). Local state still owns the
  // selection afterwards, so clicking another category does not fight the URL.
  const linkedCategoryId = useLinkedSettingsParam("category");
  // The modal raised on a category (`openSettings(category)`: the account
  // menu's team Members) opens there the same way, without leaving the route.
  const { category: requestedCategoryId, closeSettings } = useCommaSettingsOverlay();
  const openedCategoryId = linkedCategoryId ?? requestedCategoryId;
  // `&profile=<id>` with the models category opens that Profile, as a funding
  // stop's fix does for the key that ran out.
  const linkedProfileId = useLinkedSettingsParam("profile");
  const [selectedCategoryId, setActiveCategoryId, replaceCategory] =
    useSettingsCategoryTrail(openedCategoryId ?? "general");
  useEffect(() => {
    if (openedCategoryId) setActiveCategoryId(openedCategoryId);
  }, [openedCategoryId, setActiveCategoryId]);
  const m = useCommaMessages();
  const clientSettings = useCommaClientSettings();
  const activeWorkspace = useActiveWorkspace();
  const workspacesList = useWorkspaces();
  const isTeamWorkspace = activeWorkspace?.workspace?.kind === "team";
  const workspaceGrants = getWorkspaceCapabilities(activeWorkspace?.workspace ?? {});
  const personalChannels = workspaceGrants.has("personalChannels");
  const personalRecommendations = workspaceGrants.has("personalRecommendations");
  const hasMultipleWorkspaces =
    isTeamWorkspace ||
    (workspacesList?.status === "ready" && workspacesList.workspaces.length >= 2);
  const workspaceScopeName = isTeamWorkspace
    ? activeWorkspace?.workspace?.orgName ||
      activeWorkspace?.workspace?.name ||
      m.workspace_team_badge()
    : m.workspace_personal_label();
  // A Team Workspace is the member's own copy in the organization (its own Group and Router): what it scopes reaches
  // no colleague, so the note says so rather than naming the organization alone.
  const withWorkspaceScopeNote = (base: string) =>
    !hasMultipleWorkspaces
      ? base
      : `${base} ${
          isTeamWorkspace
            ? m.settings_workspace_scope_note_team({ name: workspaceScopeName })
            : m.settings_workspace_scope_note({ name: workspaceScopeName })
        }`;
  const effectivePeopleEnabled = usePeopleEnabled();
  const clientSettingsPending = useCommaClientSettingsPending();
  // Keyed by every view, so a new rail page cannot ship without its option.
  const defaultHomeViewLabels: Record<CommaClientSettings["defaultHomeView"], string> =
    {
      home: m.settings_default_home_view_home(),
      inbox: m.nav_inbox(),
      people: m.nav_people(),
      tasks: m.nav_tasks(),
      drive: m.nav_drive(),
      apps: m.nav_apps(),
      plugins: m.nav_plugins(),
    };
  const onboardingReplay = useOnboardingReplaySection();
  const aboutCategory = useAboutSettingsCategory();
  const auth = useCommaAuth();
  const guest = auth.isGuest === true;
  const routerThreadsEnabled = useRouterThreadsEnabled();
  // Every category reader below keys off this id, so a guest never loads the
  // account-wide categories it cannot open.
  // A Team Workspace has none of the personal-billing, personal-model, voice, or public-share pages: a link to one
  // lands on its place in the Team group. Outside a Team Workspace, the Team group's pages fall back to General.
  const unavailableSetting = unavailableWorkspaceSetting(
    selectedCategoryId,
    workspaceGrants
  );
  const proactivityOffered = workspacesList?.proactivityEnabled === true;
  const activeCategoryId =
    (guest && !guestSettingsCategoryIds.has(selectedCategoryId)) ||
    (selectedCategoryId === "proactivity" && !proactivityOffered)
      ? "general"
      : (unavailableSetting ??
        (!workspaceGrants.has("orgSettings") &&
        isTeamSettingsCategory(selectedCategoryId)
          ? "general"
          : selectedCategoryId === "compute-node"
            ? "devices"
            : selectedCategoryId));
  // Compute Node's old link shows Devices, whose pages the trail keys by Devices.
  useEffect(() => {
    if (selectedCategoryId === "compute-node") replaceCategory("devices");
  }, [replaceCategory, selectedCategoryId]);
  const teamSettingsGroup = useTeamWorkspaceSettingsGroup({
    activeCategoryId,
    openCategory: setActiveCategoryId,
  });
  const [guestDiscardOpen, setGuestDiscardOpen] = useState(false);
  const [guestSignUpPending, setGuestSignUpPending] = useState(false);
  const beginGuestSignUp = () => {
    if (!auth.beginGuestSignUp || guestSignUpPending) return;
    setGuestSignUpPending(true);
    void auth
      .beginGuestSignUp()
      .catch((error: unknown) => {
        toast.error(error instanceof Error ? error.message : String(error));
      })
      .finally(() => setGuestSignUpPending(false));
  };
  // The palette opened over Settings renders inside the modal, so its focus
  // scope nests in the modal's rather than contending with it.
  const commandPalette = useOptionalCommandPalette();
  const claimPaletteHost = commandPalette?.claimPaletteHost;
  useEffect(() => claimPaletteHost?.(), [claimPaletteHost]);
  const browserCategory = useBrowserSettingsCategory();
  const models = useModelsCategory(activeCategoryId === "models");
  const openLinkedProfile = useRef(models.openProfile);
  openLinkedProfile.current = models.openProfile;
  useEffect(() => {
    if (linkedCategoryId === "models" && linkedProfileId) {
      openLinkedProfile.current(linkedProfileId);
    }
  }, [linkedCategoryId, linkedProfileId]);
  const archivedTasksCategory = useArchivedTasksCategory(
    activeCategoryId === "archived-tasks"
  );
  const sharedTasksCategory = useSharedTasksCategory(
    activeCategoryId === "shared-tasks" && workspaceGrants.has("publicShares")
  );
  // `&invite=<token>` with the task-requests category: an invite link someone gave the person.
  const linkedInvite = useLinkedSettingsParam("invite");
  // `&link=<token>`: a chat account link a Router posted the person.
  const linkedAccount = useLinkedSettingsParam("link");
  const taskRequestsCategory = useTaskRequestsCategory(
    activeCategoryId === "task-requests",
    linkedInvite,
    linkedAccount
  );
  const miniAppsCategory = useMiniAppsSettingsCategory(activeCategoryId === "apps");
  const taskLabelsCategory = useTaskLabelsCategory(activeCategoryId === "labels");
  const replyStyle = useRouterReplyStyle(activeCategoryId === "general" && !guest);
  const instructions = useRouterInstructions(activeCategoryId === "general" && !guest);
  const [instructionsOpen, setInstructionsOpen] = useState(false);
  const condensedWorkspaceCategory = useCondensedWorkspaceCategory(
    activeCategoryId === "condensed-workspace"
  );
  const routerApiKeysCategory = useRouterApiKeysCategory(
    activeCategoryId === "inbound-api"
  );
  const voiceCategory = useVoiceSettingsCategory(activeCategoryId === "voice");
  const router = useRouter({ warn: false });
  const meetingRecoverySection = useMeetingRecordingRecovery({
    enabled: activeCategoryId === "meeting" && !needsDesktopApp(),
  });
  const personalMeetingSettings = usePersonalMeetingSettings({
    enabled: activeCategoryId === "meeting" && !guest,
    ...(router
      ? {
          onOpenTask: (target) => {
            closeSettings();
            void router.navigate(openTaskTarget(target));
          },
        }
      : {}),
  });
  const usageBillingCategory = useUsageBillingCategory(
    activeCategoryId === "usage-billing"
  );
  const proactive = useProactiveSetting(
    activeCategoryId === "recommendations" && personalRecommendations
  );
  const locationSharing = useLocationSharing(activeCategoryId === "privacy" && !guest);
  // The account's profile as the core keeps it, read while Profile shows.
  const { value: profileShown } = useTopic(
    activeCategoryId === "profile" && !guest ? { topic: "profile" } : null
  );
  const profile = profileShown?.profile ?? undefined;
  const [name, setName] = useState(auth.userDisplayName ?? "");
  const [nameDialogOpen, setNameDialogOpen] = useState(false);
  const [deleteAccountOpen, setDeleteAccountOpen] = useState(false);
  const [changeEmailOpen, setChangeEmailOpen] = useState(false);
  const [keepAwakeApprovalDialogOpen, setKeepAwakeApprovalDialogOpen] = useState(false);
  const profileLoading =
    activeCategoryId === "profile" &&
    !guest &&
    profileShown?.status !== "ready" &&
    profileShown?.status !== "error";
  const [avatarError, setAvatarError] = useState<string>();
  const [avatarCropFile, setAvatarCropFile] = useState<File>();
  const [nameError, setNameError] = useState<string>();
  // The core reads the briefing's settings while Routines shows; the first read waits out source discovery.
  const recommendationPreference = useWorkspacePreference();
  const recommendationLocale = useCommaI18n().locale;
  const { value: recommendationShown } = useTopic(
    activeCategoryId === "recommendations" &&
      personalRecommendations &&
      recommendationPreference !== undefined
      ? {
          topic: "recommendations",
          workspace: recommendationPreference,
          timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
          locale: recommendationLocale,
        }
      : null
  );
  const recommendationWorkspaceId = recommendationShown?.workspace ?? undefined;
  const recommendations: CommaRecommendationEnvelope | undefined =
    recommendationShown?.envelope && !recommendationShown.discovering
      ? recommendationShown.envelope
      : undefined;
  const [recommendationsSaving, setRecommendationsSaving] = useState(false);
  const recommendationsPending =
    recommendationsSaving ||
    (activeCategoryId === "recommendations" &&
      !recommendations &&
      recommendationShown?.failure !== "unavailable");
  const recommendationsError = recommendationShown?.failure === "unavailable";
  const [recommendationsSaveError, setRecommendationsSaveError] = useState(false);
  // Telegram, and the account's one workspace that WeChat and Signal show too: the core reads them while Channels shows.
  // A team workspace has no personal IM channels (the server refuses them there): only Linear, bound to that workspace.
  const call = useCall();
  const channelsShown = activeCategoryId === "channels";
  const personalChannelsEnabled = channelsShown && personalChannels;
  const activeWorkspaceId = useActiveWorkspaceId();
  const { value: telegram } = useTopic(
    personalChannelsEnabled ? { topic: "telegram" } : null
  );
  const enteredChannels = useRef(false);
  useEffect(() => {
    if (activeCategoryId !== "channels") {
      enteredChannels.current = false;
      return;
    }
    if (!enteredChannels.current) {
      enteredChannels.current = true;
      captureCommaChannelsOpened();
    }
    if (personalChannels) void call("telegram.refresh", {}).catch(() => undefined);
  }, [activeCategoryId, call, personalChannels]);
  const telegramWorkspaceId = telegram?.workspace ?? undefined;
  const telegramIntegration = telegram?.state ?? undefined;
  const telegramAttempt = telegram?.attempt ?? undefined;
  const telegramPending = telegram?.busy ?? false;
  const wechatItem = useWeChatIntegration(telegramWorkspaceId, personalChannelsEnabled);
  const signalChannel = useSignalIntegration(
    telegramWorkspaceId,
    personalChannelsEnabled
  );
  // Linear is the workspace's: the active one, Team or Personal.
  const linearChannel = useLinearIntegration(
    activeWorkspaceId ?? telegramWorkspaceId,
    channelsShown
  );
  // Shown only where the server has Photon iMessage set up.
  const imessageItem = useIMessageIntegration(
    telegramWorkspaceId,
    personalChannelsEnabled
  );
  // Shown only where the server has Comma's LINE account set up.
  const lineItem = useLineIntegration(telegramWorkspaceId, personalChannelsEnabled);
  const tailscaleCategory = useTailscaleCategory(activeCategoryId === "tailscale");
  const channelsOverlay = !personalChannels ? (
    (linearChannel.overlay ?? null)
  ) : signalChannel.overlay || linearChannel.overlay ? (
    <>
      {signalChannel.overlay}
      {linearChannel.overlay}
    </>
  ) : null;
  const [telegramReconnectOpen, setTelegramReconnectOpen] = useState(false);
  // What failed in this window rather than in the core: a blocked login window, a bot link that would not open.
  const [telegramFailedHere, setTelegramFailedHere] = useState(false);
  const telegramError = (telegram?.error ?? false) || telegramFailedHere;
  // The login window this window opened: a login whose window was closed is cancelled.
  const telegramLoginWindow = useRef<Window | undefined>(undefined);
  const fileInput = useRef<HTMLInputElement>(null);
  const avatarRevision = profile
    ? (profile.avatar_id ?? undefined)
    : auth.avatarRevision;
  const avatarUrl = useProfileAvatarUrl(avatarRevision);
  const { locale, setLocalePreference } = useCommaI18n();
  const {
    fontFamily,
    fontSize,
    pointerCursors,
    reducedMotion,
    setFontFamily,
    setFontSize,
    setPointerCursors,
    setReducedMotion,
    setWindowTranslucency,
    windowTranslucency,
  } = useCommaAppearance();
  const localFonts = useLocalFontFamilies(activeCategoryId === "appearance");
  const fontFamilyItems = useMemo((): DropdownItem[] => {
    const families = localFonts.families ?? [];
    // The saved family stays listed while the list loads or after its removal.
    const listed =
      fontFamily === null || families.includes(fontFamily)
        ? families
        : [fontFamily, ...families];
    return [
      {
        id: defaultFontFamilyKey,
        label: m.settings_default(),
        fontFamily: fontFamilyTokens.sans,
      },
      ...listed.map((family) => ({
        id: `${fontFamilyKeyPrefix}${family}`,
        label: family,
        fontFamily: commaFontFamilyStack(family),
      })),
    ];
  }, [fontFamily, localFonts.families, m]);
  const {
    bindings: appShortcutBindings,
    conflictFor,
    defaultBindings: defaultAppShortcutBindings,
    isDefault: appShortcutsAreDefault,
    resetAll: resetAppShortcuts,
    setBinding: setAppShortcutBinding,
  } = useCommaAppShortcuts();
  const [shortcutConflicts, setShortcutConflicts] = useState<
    Partial<Record<AppShortcutId, true>>
  >({});
  const electronRuntime = getNativeBridge().platform === "electron";
  // Only a main window Main drew over a system material (macOS, Windows 11)
  // has a translucent ground to turn off or tune (window-options.ts).
  const windowMaterial = getNativeBridge().windowMaterial !== undefined;
  // Quick Chat starts with a double tap of ⌘ on macOS and of Ctrl on Windows,
  // unless the person chose another modifier or a global shortcut.
  const quickChatOnWindows = detectAppKeybindingPlatform() === "windows";
  const proactivitySupported = electronRuntime && !quickChatOnWindows;
  const quickControlEngine = clientSettings.settings.quickControlComputerEngine;
  const skydiveAuth = useSkydiveAuth({ enabled: quickControlEngine === "skydive" });
  // Settings › Debug › Quick Control Computer: the switch, what drives it, and Skydive's own ChatGPT sign-in and Dry
  // Run. Comma Live Control runs on macOS alone; on Windows Skydive is the one engine there is.
  function quickControlShortcutItem(id: string, title: string): SettingsPanelItem {
    const state = globalShortcutState.quickControlComputerShortcut;
    const save = (binding: GlobalShortcut | null) =>
      saveGlobalShortcut(
        "quickControlComputerShortcut",
        binding,
        clientSettings.settings.openCommaShortcut
      );
    return {
      id,
      title,
      description: m.settings_open_comma_description(),
      control: {
        type: "shortcut",
        value: clientSettings.settings.quickControlComputerShortcut,
        recordingLabel: m.settings_press_shortcut(),
        disabled: Boolean(state?.pending),
        onClear: () => save(null),
        onChange: save,
        ...(state?.error ||
        appPreferences?.quickControlComputerShortcutStatus === "unavailable"
          ? {
              errorMessage:
                state?.error === "conflict"
                  ? m.settings_shortcut_conflict()
                  : m.settings_open_comma_shortcut_registration_failed(),
            }
          : {}),
      },
    };
  }
  function quickControlComputerItems(): SettingsPanelItem[] {
    const items: SettingsPanelItem[] = [
      {
        id: "debug.quick-control-computer.enabled",
        title: m.settings_debug_quick_control_computer(),
        description: m.settings_debug_quick_control_computer_description(),
        control: {
          type: "toggle",
          checked: clientSettings.settings.quickControlComputerEnabled,
          disabled: clientSettingsPending,
          onChange: (event) =>
            void clientSettings.update({
              quickControlComputerEnabled: event.target.checked,
            }),
        },
      },
      quickControlShortcutItem(
        "debug.quick-control-computer.shortcut",
        m.settings_debug_quick_control_computer_shortcut()
      ),
      {
        id: "debug.quick-control-computer.engine",
        title: m.settings_debug_quick_control_computer_engine(),
        description:
          quickChatOnWindows && quickControlEngine !== "skydive"
            ? m.settings_debug_quick_control_computer_engine_macos_only()
            : m.settings_debug_quick_control_computer_engine_description(),
        control: {
          type: "dropdown",
          value: quickControlEngine,
          placeholder: m.settings_debug_quick_control_computer_engine(),
          disabled: clientSettingsPending,
          items: [
            {
              id: "live_control",
              label: m.settings_debug_quick_control_computer_engine_live_control(),
              ...(quickChatOnWindows ? { disabled: true } : {}),
            },
            {
              id: "skydive",
              label: m.settings_debug_quick_control_computer_engine_skydive(),
            },
          ],
          onChange: (id) => {
            if (id === "live_control" || id === "skydive")
              void clientSettings.update({ quickControlComputerEngine: id });
          },
        },
      },
    ];
    if (quickControlEngine !== "skydive") return items;
    items.push(
      skydiveAccountItem(),
      {
        id: "debug.quick-control-computer.reasoning",
        title: m.skydive_reasoning(),
        control: {
          type: "dropdown",
          value: clientSettings.settings.quickControlComputerReasoning,
          placeholder: m.skydive_reasoning(),
          disabled: clientSettingsPending,
          items: [
            { id: "low", label: m.skydive_low() },
            { id: "medium", label: m.skydive_medium() },
            { id: "high", label: m.skydive_high() },
          ],
          onChange: (id) => {
            if (id === "low" || id === "medium" || id === "high")
              void clientSettings.update({ quickControlComputerReasoning: id });
          },
        },
      },
      {
        id: "debug.quick-control-computer.dry-run",
        title: m.settings_debug_skydive_dry_run(),
        description: m.settings_debug_skydive_dry_run_description(),
        control: {
          type: "toggle",
          checked: clientSettings.settings.quickControlComputerDryRun,
          disabled: clientSettingsPending,
          onChange: (event) =>
            void clientSettings.update({
              quickControlComputerDryRun: event.target.checked,
            }),
        },
      }
    );
    return items;
  }
  // As Model & API's ChatGPT sign-in: connect (or bring a Codex auth.json), wait for the browser, or disconnect.
  function skydiveAccountItem(): SettingsPanelItem {
    const base = {
      id: "debug.quick-control-computer.chatgpt",
      title: m.settings_debug_skydive_account(),
    };
    const state = skydiveAuth.state;
    const busy = skydiveAuth.pending;
    if (!state) return { ...base, descriptionLoading: true };
    switch (state.status) {
      case "unavailable":
        return { ...base, description: m.settings_debug_skydive_account_unavailable() };
      case "pending":
        return {
          ...base,
          description: m.settings_debug_skydive_account_pending(),
          status: {
            label: m.settings_debug_skydive_status_waiting(),
            color: "gray",
            loading: true,
          },
          control: {
            type: "button",
            label: m.settings_debug_skydive_cancel(),
            disabled: busy,
            onPress: () => void skydiveAuth.cancelLogin(),
          },
        };
      case "signed_in":
        return {
          ...base,
          description: state.email
            ? m.settings_debug_skydive_account_signed_in({ email: state.email })
            : m.settings_debug_skydive_account_signed_in_unnamed(),
          status: {
            label: m.settings_debug_skydive_status_connected(),
            color: "success",
          },
          control: {
            type: "button",
            label: m.settings_debug_skydive_disconnect(),
            tone: "danger",
            disabled: busy,
            onPress: () => void skydiveAuth.logout(),
          },
        };
      default: {
        const failed = state.status === "error";
        return {
          ...base,
          description: m.settings_debug_skydive_account_signed_out(),
          ...(failed
            ? {
                errorMessage: m.settings_debug_skydive_account_error({
                  error: state.error ?? m.settings_debug_skydive_status_failed(),
                }),
              }
            : {}),
          status: failed
            ? { label: m.settings_debug_skydive_status_failed(), color: "warning" }
            : { label: m.settings_debug_skydive_status_off(), color: "gray" },
          ...(busy
            ? {}
            : {
                action: {
                  label: m.settings_debug_skydive_import(),
                  onPress: () => void skydiveAuth.importAuthFile(),
                },
              }),
          control: {
            type: "button",
            label: m.settings_debug_skydive_connect(),
            disabled: busy,
            onPress: () => void skydiveAuth.login(),
          },
        };
      }
    }
  }
  const [savingFlags, setSavingFlags] = useState({
    proactivity: false,
  });
  function desktopFlagSection(
    id: keyof typeof savingFlags,
    title: string,
    label: string,
    description: string
  ): SettingsPanelSection {
    return {
      id: `debug.${id}`,
      title,
      items: [
        {
          id: `debug.${id}.enabled`,
          title: label,
          description,
          control: {
            type: "toggle",
            checked: proactivityOffered,
            disabled: savingFlags[id] || workspacesList?.status !== "ready",
            onChange: (event) => {
              const next = event.target.checked;
              setSavingFlags((current) => ({ ...current, [id]: true }));
              void call("workspace.updateDesktopFlags", {
                proactivity_enabled: next,
              })
                .catch(() => toast.error(m.settings_label_changes_failed()))
                .finally(() =>
                  setSavingFlags((current) => ({ ...current, [id]: false }))
                );
            },
          },
        },
      ],
    };
  }
  const [proactivityRuntime, setProactivityRuntime] = useState<
    ProactivityState | undefined
  >();
  const [proactivitySaveFailed, setProactivitySaveFailed] = useState(false);
  useEffect(() => {
    if (
      !proactivityOffered ||
      !proactivitySupported ||
      activeCategoryId !== "proactivity"
    )
      return;
    let active = true;
    // Only the subscription: it hands over the current state, and a newer one wins over the
    // answer to an older read, which a read of its own here could land after and undo.
    const unsubscribe = getNativeBridge().proactivity.state.subscribe((snapshot) => {
      if (active) setProactivityRuntime(snapshot);
    });
    return () => {
      active = false;
      unsubscribe();
    };
  }, [activeCategoryId, proactivityOffered, proactivitySupported]);
  // Coding tools on this Mac, the remembered tool and folder, and drafts still in memory: Main's, read while
  // Proactive suggestions or Devices is open, and only while the server's flag offers Proactivity.
  const nativeProactivity = useProactivityNativeSettings({
    enabled:
      proactivityOffered &&
      proactivitySupported &&
      (activeCategoryId === "proactivity" || activeCategoryId === "devices"),
    workspaceId: activeWorkspaceId,
  });
  const devicesCategory = useDeviceSettingsCategory(activeCategoryId === "devices", {
    proactivitySupported: proactivityOffered && proactivitySupported,
    ...(nativeProactivity.localCli ? { localCli: nativeProactivity.localCli } : {}),
  });
  const proactivityCategory = useProactivitySettingsCategory({
    value: clientSettings.settings.proactivity,
    runtime: proactivityRuntime,
    supported: proactivitySupported,
    pending: clientSettingsPending,
    ...(nativeProactivity.localCli ? { localCli: nativeProactivity.localCli } : {}),
    ...(nativeProactivity.readyDrafts
      ? { readyDrafts: nativeProactivity.readyDrafts }
      : {}),
    ...(nativeProactivity.onOpenDraft
      ? { onOpenDraft: nativeProactivity.onOpenDraft }
      : {}),
    onOpenDevices: () => setActiveCategoryId("devices"),
    ...(proactivitySaveFailed ? { failure: "save" as const } : {}),
    onChange: async (next) => {
      setProactivitySaveFailed(false);
      try {
        await clientSettings.update({ proactivity: next }, { throwOnError: true });
      } catch {
        setProactivitySaveFailed(true);
      }
    },
    ...(proactivitySupported
      ? {
          onPickDocFolder: () =>
            getNativeBridge().proactivity.pickAuthorizedDocFolder({}),
          onPickApp: () => getNativeBridge().proactivity.pickExcludedApp({}),
          onSetPaused: (paused) =>
            getNativeBridge()
              .proactivity.setPaused({ paused })
              .then(() => undefined),
          onRequestAccessibility: () => {
            void getNativeBridge().proactivity.openAccessibilityPermission({});
          },
          onPreviewOnDesktop: (
            variant,
            anchorRect?: { x: number; y: number; width: number; height: number }
          ) => {
            void getNativeBridge().proactivity.previewFileCard({
              variant,
              allowAutoPaste: true,
              ...(anchorRect ? { anchorRect } : {}),
            });
          },
        }
      : {}),
  });
  const quickChatPlatform = quickChatOnWindows ? "windows" : "macos";
  const quickChatShortcut = resolveQuickChatShortcut(
    clientSettings.settings.quickChatShortcut,
    quickChatPlatform
  );
  const quickChatChord = "tap" in quickChatShortcut ? null : quickChatShortcut;
  const quickChatTrigger =
    "tap" in quickChatShortcut
      ? m.quick_chat_trigger_double_tap({
          key: quickChatShortcutText(quickChatShortcut, quickChatPlatform),
        })
      : m.quick_chat_trigger_press({
          shortcut: quickChatShortcutText(quickChatShortcut, quickChatPlatform),
        });
  const [globalShortcutState, setGlobalShortcutState] = useState<{
    openCommaShortcut?: { error?: "conflict" | "registration"; pending?: boolean };
    quickControlComputerShortcut?: {
      error?: "conflict" | "registration";
      pending?: boolean;
    };
    pointToAskShortcut?: { error?: "conflict" | "registration"; pending?: boolean };
  }>({});
  const pointToAskShortcutVisible = proactivitySupported;
  const activePointToAskShortcut = pointToAskShortcutVisible
    ? clientSettings.settings.pointToAskShortcut
    : null;
  const quickControlShortcutVisible =
    electronRuntime && clientSettings.settings.quickControlComputerEnabled;
  const activeQuickControlShortcut = quickControlShortcutVisible
    ? clientSettings.settings.quickControlComputerShortcut
    : null;
  const saveGlobalShortcut = async (
    field: "openCommaShortcut" | "pointToAskShortcut" | "quickControlComputerShortcut",
    shortcut: GlobalShortcut | null,
    otherGlobal: GlobalShortcut | null
  ) => {
    if (
      findAppShortcutConflictForGlobalShortcut(appShortcutBindings, shortcut) ||
      sameGlobalShortcut(shortcut, quickChatChord) ||
      (field !== "quickControlComputerShortcut" &&
        sameGlobalShortcut(shortcut, activeQuickControlShortcut)) ||
      (field === "quickControlComputerShortcut" &&
        sameGlobalShortcut(shortcut, activePointToAskShortcut)) ||
      sameGlobalShortcut(shortcut, otherGlobal)
    ) {
      setGlobalShortcutState((s) => ({ ...s, [field]: { error: "conflict" } }));
      return;
    }
    setGlobalShortcutState((s) => ({ ...s, [field]: { pending: true } }));
    try {
      await clientSettings.update({ [field]: shortcut }, { throwOnError: true });
      setGlobalShortcutState((s) => ({ ...s, [field]: {} }));
    } catch {
      setGlobalShortcutState((s) => ({ ...s, [field]: { error: "registration" } }));
    }
  };
  const openCommaShortcutError = globalShortcutState.openCommaShortcut?.error;
  const openCommaShortcutPending = Boolean(
    globalShortcutState.openCommaShortcut?.pending
  );
  const pointToAskShortcutError = globalShortcutState.pointToAskShortcut?.error;
  const pointToAskShortcutPending = Boolean(
    globalShortcutState.pointToAskShortcut?.pending
  );
  const setOpenCommaShortcut = (shortcut: GlobalShortcut | null) =>
    saveGlobalShortcut("openCommaShortcut", shortcut, activePointToAskShortcut);
  const setPointToAskShortcut = (shortcut: GlobalShortcut | null) =>
    saveGlobalShortcut(
      "pointToAskShortcut",
      shortcut,
      clientSettings.settings.openCommaShortcut
    );
  const [quickChatShortcutError, setQuickChatShortcutError] = useState<
    "conflict" | "registration"
  >();
  const [quickChatShortcutPending, setQuickChatShortcutPending] = useState(false);
  // The platform's own double tap is stored as null, so it follows the platform.
  const setQuickChatShortcut = async (shortcut: QuickChatShortcut) => {
    const chord = "tap" in shortcut ? null : shortcut;
    if (
      findAppShortcutConflictForGlobalShortcut(appShortcutBindings, chord) ||
      sameGlobalShortcut(chord, clientSettings.settings.openCommaShortcut) ||
      sameGlobalShortcut(chord, activeQuickControlShortcut) ||
      sameGlobalShortcut(chord, activePointToAskShortcut)
    ) {
      setQuickChatShortcutError("conflict");
      return;
    }
    const platformDefault = resolveQuickChatShortcut(null, quickChatPlatform);
    setQuickChatShortcutPending(true);
    setQuickChatShortcutError(undefined);
    try {
      await clientSettings.update(
        {
          quickChatShortcut:
            "tap" in shortcut &&
            "tap" in platformDefault &&
            shortcut.tap === platformDefault.tap
              ? null
              : shortcut,
        },
        { throwOnError: true }
      );
    } catch {
      setQuickChatShortcutError("registration");
    } finally {
      setQuickChatShortcutPending(false);
    }
  };
  const systemPermissions = useSystemPermissions(activeCategoryId === "permissions");
  // A grant whose flow did not open says so on its row until the next press.
  const [grantFailedId, setGrantFailedId] = useState<SystemPermissionId>();
  const grantPermission = (id: SystemPermissionId) => {
    setGrantFailedId(undefined);
    void systemPermissions.grant(id).then((opened) => {
      if (!opened) setGrantFailedId(id);
    });
  };
  const grantFailed = (id: SystemPermissionId) =>
    grantFailedId === id ? { errorMessage: m.settings_permission_open_failed() } : {};
  // In a browser, the desktop app's controls stay live and offer the Mac app.
  const desktopOnly = needsDesktopApp();

  const settingsShortcutDefinitions = appShortcutDefinitions.filter(
    (definition) => !(guest && guestHiddenShortcutIds.has(definition.id))
  );
  const generalShortcutCopy = useAppShortcutCopy();
  // `pending` covers a native write in flight from *any* Main window, which is
  // how concurrent preference updates are serialised — so it has to gate these
  // toggles. It used to flash them at 50% opacity on every click; that is fixed
  // in the toggle's own disabled styling, which now dims on a delay.
  const {
    availability: appPreferencesAvailability,
    pending: appPreferencesPending,
    preferences: appPreferences,
    showInSystemTray,
    update: updateAppPreferences,
    openLoginItemsSettings,
    openNotificationSettings,
    relaunch,
  } = useCommaAppPreferences({ showsLaunchAtLogin: true });
  // The mesh setting is read when the app starts: a choice other than the one running waits for a restart.
  const computerMeshRestartRequired =
    !!appPreferences &&
    clientSettings.settings.computerMesh !==
      (appPreferences.computerMeshAtLaunch ?? defaultCommaClientSettings.computerMesh);
  const airDropName = useAirDropNameSetting({
    pending: appPreferencesPending,
    preferences: appPreferences,
    update: updateAppPreferences,
  });
  // A released width shows at once and stays until Main answers; a refused
  // write then glides back to the width Main kept.
  const [notchSideWidthDraft, setNotchSideWidthDraft] = useState<number>();
  const notchSideWidth =
    notchSideWidthDraft ??
    appPreferences?.notchSideWidth ??
    notchSideWidthRange.default;
  // Shows the width once where the Notch really sits, with the preview's title.
  const previewNotchSideWidth = (width: number) => {
    void getNativeBridge()
      .notch.preview({ sideWidth: width, title: m.settings_notch_preview_task() })
      .catch(() => undefined);
  };
  const commitNotchSideWidth = (width: number) => {
    setNotchSideWidthDraft(width);
    void updateAppPreferences({ notchSideWidth: width }).finally(() => {
      setNotchSideWidthDraft((draft) => (draft === width ? undefined : draft));
    });
  };

  // The name field starts from the account's name once it is read.
  const profileName = profile?.name;
  useEffect(() => {
    if (profileName !== undefined) setName(profileName ?? "");
  }, [profileName]);
  const profileLoadFailed =
    activeCategoryId === "profile" && profileShown?.status === "error";
  const avatarMessage =
    avatarError ?? (profileLoadFailed ? m.settings_profile_load_failed() : undefined);
  const nameMessage =
    nameError ?? (profileLoadFailed ? m.settings_profile_load_failed() : undefined);

  useEffect(() => {
    if (activeCategoryId !== "channels") setTelegramReconnectOpen(false);
    setTelegramFailedHere(false);
  }, [activeCategoryId]);

  // Each time the core has read the login, see whether its window was closed.
  const telegramChecks = telegram?.checks ?? 0;
  useEffect(() => {
    if (!telegramAttempt || !telegramLoginWindow.current?.closed) return;
    telegramLoginWindow.current = undefined;
    void call("telegram.cancel", { closed: true }).catch(() => undefined);
  }, [call, telegramAttempt, telegramChecks]);

  const connectTelegram = async () => {
    if (!telegramWorkspaceId || telegramPending) return;
    setTelegramFailedHere(false);
    try {
      const popup = await openNativePlatformExternalUrlFromUserAction(async () => {
        const attempt = await call("telegram.connect", {
          environment: getActiveCommaConfig().channel,
        });
        return attempt.authorizationUrl;
      });
      telegramLoginWindow.current = popup ?? undefined;
    } catch {
      // A blocked window never reached the core: say so here. A refused start the core says itself.
      setTelegramFailedHere(true);
    }
  };

  const cancelTelegramConnect = () => {
    telegramLoginWindow.current = undefined;
    void call("telegram.cancel", {}).catch(() => undefined);
  };

  const disconnectTelegram = () => {
    if (!telegramWorkspaceId || telegramPending) return;
    void call("telegram.disconnect", {}).catch(() => undefined);
  };

  // A card that works needs no subtitle; one shows only to report trouble or progress.
  function telegramConnectionDescription(): string | undefined {
    if (telegramError) return m.settings_telegram_action_failed();
    if (!telegramIntegration && !telegramAttempt) return m.settings_telegram_loading();
    if (telegramPending || telegramAttempt) return m.settings_telegram_connecting();

    const link = telegramIntegration?.link;
    if (link && telegramIntegration?.connection_active === false)
      return m.settings_telegram_repair_required();

    return telegramIntegration?.configured
      ? undefined
      : m.settings_telegram_unavailable();
  }
  const telegramDescription = telegramConnectionDescription();

  const recommendationDeliveryTime = recommendations
    ? formatDeliveryTime(
        recommendations.settings.schedule.hour,
        recommendations.settings.schedule.minute
      )
    : "08:00";
  const recommendationDeliveryTimeItems = useMemo(() => {
    const hours = Array.from({ length: 24 }, (_, hour) => formatDeliveryTime(hour, 0));
    // A saved time off the hour stays selectable and visible.
    const items = hours.includes(recommendationDeliveryTime)
      ? hours
      : [...hours, recommendationDeliveryTime].toSorted();
    return items.map((time) => ({ id: time, label: time }));
  }, [recommendationDeliveryTime]);

  // Each control writes only what it changed: a source toggle names that one
  // connection, and schedule or auto-enable changes name no source at all, so
  // a Settings tab opened before discovery ran cannot re-apply stale flags.
  const saveRecommendationSettings = async (
    patch: CommaRecommendationSettingsPatch
  ) => {
    if (!recommendationWorkspaceId || recommendationsPending) return;
    setRecommendationsSaving(true);
    setRecommendationsSaveError(false);
    try {
      await call("recommendations.updateSettings", {
        workspace: recommendationWorkspaceId,
        patch,
      });
    } catch {
      // The controls keep reading the last envelope, which the refused write
      // did not change; the schedule row says the save failed.
      setRecommendationsSaveError(true);
    } finally {
      setRecommendationsSaving(false);
    }
  };

  // Describe source content without promising mode-specific collection filters.
  // Unknown apps show no subtitle.
  const recommendationSourceDescriptions: Record<string, () => string> = {
    github: m.settings_recommendations_source_github,
    gmail: m.settings_recommendations_source_gmail,
    googlecalendar: m.settings_recommendations_source_googlecalendar,
    googledrive: m.settings_recommendations_source_googledrive,
    linear: m.settings_recommendations_source_linear,
    notion: m.settings_recommendations_source_notion,
    slack: m.settings_recommendations_source_slack,
  };
  const recommendationSourceDescription = (appId: string) => {
    const describe = recommendationSourceDescriptions[appId];
    return describe ? { description: describe() } : {};
  };

  // The schedule runs in the timezone of the device the member sets it on.
  const recommendationSchedulePatch = (
    settings: CommaRecommendationEnvelope["settings"],
    schedule: Partial<CommaRecommendationEnvelope["settings"]["schedule"]>
  ): CommaRecommendationSettingsPatch => ({
    autoEnableNewSources: settings.autoEnableNewSources,
    schedule: { ...settings.schedule, ...schedule, timezone: deviceTimeZone() },
  });

  // The core shows a new or removed avatar at once and puts the saved one back
  // when the server refuses the change; this only says it failed.
  const runAvatarOperation = async (operation: () => Promise<unknown>) => {
    setAvatarError(undefined);
    try {
      await operation();
    } catch {
      setAvatarError(m.settings_profile_save_failed());
    }
  };

  const chooseAvatar = (file?: File) => {
    if (!file) return;
    if (!isAcceptedAvatarFile(file)) {
      setAvatarError(m.settings_profile_avatar_help());
      return;
    }
    setAvatarError(undefined);
    setAvatarCropFile(file);
  };

  const uploadAvatar = async (file: File) => {
    const bytes = new Uint8Array(await file.arrayBuffer());
    setAvatarCropFile(undefined);
    await runAvatarOperation(() =>
      call("profile.uploadAvatar", { bytes, type: file.type, name: file.name })
    );
  };

  // The language belongs to the account, so every device and server-written
  // text follow it. This device switches once the account has it.
  const saveLocale = async (next: CommaLocale) => {
    if (next === locale) return;
    try {
      await call("profile.update", { locale: next });
      setLocalePreference(next);
    } catch {
      toast.error(m.settings_profile_save_failed());
    }
  };

  const saveName = async () => {
    const nextName = name.trim();
    if (!nextName || nextName.length > 64) return;

    // The core shows the new name at once and the saved one again if the server
    // refuses it; the dialog is done once it is asked for.
    setNameDialogOpen(false);
    try {
      await call("profile.update", { name: nextName });
    } catch {
      toast.error(m.settings_profile_save_failed());
    }
  };

  const normalizedName = name.trim();
  const nameInvalid = normalizedName.length > 64;
  const nameUnchanged = normalizedName === (profile?.name ?? "").trim();
  const currentName =
    profile?.name?.trim() || auth.userDisplayName?.trim() || auth.userEmail;

  function telegramConnectionControl(): SettingsControl {
    if (telegramAttempt) {
      return {
        type: "button",
        label: m.settings_telegram_cancel_connect(),
        onPress: () => void cancelTelegramConnect(),
      };
    }
    if (telegramIntegration?.link) {
      return {
        type: "menu",
        label: m.settings_telegram_manage(),
        disabled: telegramPending,
        items: [
          {
            id: "reconnect",
            label: m.settings_telegram_reconnect(),
            onPress: () => setTelegramReconnectOpen(true),
          },
          {
            id: "disconnect",
            label: m.settings_telegram_disconnect(),
            tone: "destructive",
            onPress: () => void disconnectTelegram(),
          },
        ],
      };
    }
    return {
      type: "button",
      label: m.settings_telegram_connect(),
      disabled:
        telegramPending || !telegramWorkspaceId || !telegramIntegration?.configured,
      onPress: () => void connectTelegram(),
    };
  }

  function telegramConnectionDetails(): NonNullable<SettingsPanelItem["integration"]> {
    const link = telegramIntegration?.link;
    let status: NonNullable<SettingsPanelItem["integration"]>["status"] = {
      label: m.settings_telegram_disconnected(),
      color: "gray",
    };
    if (telegramError) {
      status = { label: m.settings_telegram_needs_attention(), color: "warning" };
    } else if (!telegramIntegration && !telegramAttempt) {
      status = { label: m.settings_telegram_loading(), color: "gray", loading: true };
    } else if (telegramAttempt || telegramPending) {
      status = { label: m.settings_telegram_pending(), color: "blue" };
    } else if (link && telegramIntegration?.connection_active === false) {
      status = { label: m.settings_telegram_needs_attention(), color: "warning" };
    } else if (link) {
      status = { label: m.settings_telegram_connected(), color: "success" };
    }
    const botUsername = telegramIntegration?.bot_username;
    const canOpenBot = botUsername && /^[a-zA-Z0-9_]{5,32}$/.test(botUsername);
    let account: string = m.settings_telegram_disconnected();
    if (link) account = link.telegram_user_id;
    if (link?.telegram_username) account = `@${link.telegram_username}`;
    return {
      status,
      details: [
        {
          label: m.settings_telegram_account(),
          value: account,
        },
        {
          label: m.settings_telegram_bot(),
          value: botUsername ? `@${botUsername}` : "—",
          actionLabel: m.settings_telegram_open(),
          ...(canOpenBot
            ? {
                onPress: () => {
                  void openNativePlatformExternalUrl(
                    `https://t.me/${botUsername}`
                  ).catch(() => setTelegramFailedHere(true));
                },
              }
            : {}),
        },
      ],
      note: link
        ? m.settings_telegram_private_chat_note()
        : m.settings_telegram_setup_note(),
    };
  }

  const openNameDialog = () => {
    setName(profile?.name ?? auth.userDisplayName ?? "");
    setNameError(undefined);
    setNameDialogOpen(true);
  };

  const closeNameDialog = () => {
    setName(profile?.name ?? auth.userDisplayName ?? "");
    setNameError(undefined);
    setNameDialogOpen(false);
  };
  // The OS decides whether Comma may notify at all; this switch only decides
  // whether Comma does. When the OS says no, the row offers the same System
  // Settings button as Settings › Permissions instead of the switch, and the
  // stored choice is kept for when the OS allows it again. An OS that has not
  // asked the user yet (`undetermined`) reads like an available one: its
  // prompt comes with the first banner. So does one Main could not ask
  // (`unknown`): Electron decides when the banner is posted.
  const systemNotificationsStatus =
    appPreferences?.systemNotificationsStatus ?? "available";
  const systemNotificationsBlocked =
    systemNotificationsStatus === "denied" ||
    systemNotificationsStatus === "unsupported";
  const systemNotificationsOn =
    (appPreferences?.systemNotifications ?? false) && !systemNotificationsBlocked;
  // A refusal shows no text of its own: the row's button already says what
  // is left to do.
  const systemNotificationsDescription =
    systemNotificationsStatus === "unsupported"
      ? m.settings_system_notifications_unsupported_description()
      : m.settings_system_notifications_description();
  const systemNotificationsDenied =
    !desktopOnly && systemNotificationsStatus === "denied";
  const systemLocationDenied =
    !desktopOnly && appPreferences?.systemLocationStatus === "denied";
  const systemNotificationsGranting = systemPermissions.pendingId === "notifications";
  const handleSystemNotificationsChange = (event: { target: { checked: boolean } }) => {
    void updateAppPreferences({
      systemNotifications: event.target.checked,
    });
  };
  // The one grant flow Settings › Permissions also runs. Turning Comma's own
  // switch on with it keeps the choice for when macOS allows it.
  const grantSystemNotifications = () => {
    if (!(appPreferences?.systemNotifications ?? false)) {
      void updateAppPreferences({ systemNotifications: true });
    }
    if (systemPermissions.available) {
      grantPermission("notifications");
    } else {
      void openNotificationSettings();
    }
  };
  // macOS runs the sleep guard only after the user allows it once in Login
  // Items. Until then the choice waits: the switch reads off, turning it on
  // explains where to allow Comma, and Main's readback when a window regains
  // focus turns it on. Cancelling withdraws the choice, so a later approval
  // does not keep the Mac awake without the user asking again.
  const keepAwakeStatus = appPreferences?.keepAwakeWhenLidClosedStatus;
  const keepAwakeChosen = appPreferences?.keepAwakeWhenLidClosed ?? false;
  const keepAwakeWaiting =
    keepAwakeStatus === "not-registered" || keepAwakeStatus === "requires-approval";
  const keepAwakeOn =
    keepAwakeChosen &&
    (keepAwakeStatus === undefined || keepAwakeStatus === "available");
  const keepAwakeDescription =
    appPreferencesAvailability.keepAwakeWhenLidClosed &&
    keepAwakeStatus === "unavailable"
      ? m.settings_keep_awake_lid_closed_unavailable_description()
      : keepAwakeChosen && keepAwakeWaiting
        ? m.settings_keep_awake_lid_closed_requires_approval_description()
        : m.settings_keep_awake_lid_closed_description();
  const handleKeepAwakeChange = async (event: { target: { checked: boolean } }) => {
    if (!event.target.checked) {
      setKeepAwakeApprovalDialogOpen(false);
      void updateAppPreferences({ keepAwakeWhenLidClosed: false });
      return;
    }
    const acknowledged = await updateAppPreferences({ keepAwakeWhenLidClosed: true });
    if (
      acknowledged?.keepAwakeWhenLidClosed &&
      acknowledged.keepAwakeWhenLidClosedStatus === "requires-approval"
    ) {
      setKeepAwakeApprovalDialogOpen(true);
    }
  };
  const cancelKeepAwakeApproval = () => {
    setKeepAwakeApprovalDialogOpen(false);
    void updateAppPreferences({ keepAwakeWhenLidClosed: false });
  };
  const permissionCopy: Record<
    SingleGrantId,
    { title: string; description: string; keywords: readonly string[] }
  > = {
    notifications: {
      title: m.settings_permission_notifications(),
      description: m.settings_permission_notifications_description(),
      keywords: ["notification", "通知"],
    },
    location: {
      title: m.settings_permission_location(),
      description: m.settings_permission_location_description(),
      keywords: ["location", "位置", "定位"],
    },
    microphone: {
      title: m.settings_permission_microphone(),
      description: m.settings_permission_microphone_description(),
      keywords: ["microphone", "mic", "麦克风"],
    },
  };
  // Only a granted row has a badge: any other row's button already says
  // what is left to do.
  const grantedStatus = {
    status: { label: m.settings_permission_granted(), color: "success" as const },
  };
  const permissionRow = (row: SystemPermissionRow<SingleGrantId>) => {
    const copy = permissionCopy[row.id];
    const pending = systemPermissions.pendingId === row.id;
    const granted = row.status === "granted";
    const unreadable = !desktopOnly && row.unreadable === true;
    return {
      id: `permissions.${row.id}`,
      ...grantFailed(row.id),
      title: copy.title,
      // Like the Computer Use row: an unreadable grant says where to look.
      description: unreadable ? m.settings_permission_unreadable() : copy.description,
      keywords: copy.keywords,
      // Granted needs nothing; an unreadable grant has nothing to press.
      ...(unreadable
        ? {}
        : !desktopOnly && granted
          ? grantedStatus
          : {
              control: {
                type: "button" as const,
                label: pending
                  ? m.settings_permission_waiting()
                  : row.settingsOnly
                    ? m.settings_permission_open_settings()
                    : m.settings_permission_allow(),
                disabled: !desktopOnly && (pending || row.status === "checking"),
                onPress: desktopOnly
                  ? () => requestDesktopApp("permissions")
                  : () => grantPermission(row.id),
              },
            }),
    };
  };
  // Accessibility and Screen Recording belong to the Comma Computer Use
  // helper, not to Comma, and one helper window grants both, so they are one
  // row, granted once both are.
  const computerUseRow = () => {
    const status = (id: ComputerUseGrantId) =>
      systemPermissions.rows.find((row) => row.id === id)?.status ?? "checking";
    const accessibility = status("accessibility");
    const screenRecording = status("screenRecording");
    const combined: PermissionStatus =
      accessibility === "checking" || screenRecording === "checking"
        ? "checking"
        : accessibility === "granted" && screenRecording === "granted"
          ? "granted"
          : "notGranted";
    const unreadable = systemPermissions.unreadable;
    const pending =
      systemPermissions.pendingId === "accessibility" ||
      systemPermissions.pendingId === "screenRecording";
    return {
      id: "permissions.computerUse",
      ...grantFailed("accessibility"),
      title: m.settings_permission_computer_use(),
      description: unreadable
        ? m.settings_permission_computer_use_unreadable()
        : m.settings_permission_computer_use_description(),
      keywords: [
        "computer use",
        "accessibility",
        "screen recording",
        "电脑操作",
        "辅助功能",
        "屏幕录制",
      ],
      // An unreadable grant has no answer to show, only where to go.
      ...(!desktopOnly && unreadable
        ? {}
        : !desktopOnly && combined === "granted"
          ? grantedStatus
          : {
              control: {
                type: "button" as const,
                label: pending
                  ? m.settings_permission_waiting()
                  : m.settings_permission_allow(),
                disabled: !desktopOnly && (pending || combined === "checking"),
                onPress: desktopOnly
                  ? () => requestDesktopApp("permissions")
                  : () => grantPermission("accessibility"),
              },
            }),
    };
  };
  // Every macOS permission Comma asks for, on one page: what it is for, what
  // macOS says now, and the one action that can change it — macOS's own prompt
  // while it has not asked, System Settings once it has refused. Main re-reads
  // them all when the window regains focus, so a grant made in System Settings
  // shows on return. In a browser the rows offer the Mac app instead.
  const permissionsCategory: SettingsCategoryDefinition = {
    id: "permissions",
    icon: "permissions",
    label: m.settings_permissions(),
    keywords: ["permission", "privacy", "macOS", "权限", "隐私"],
    sections: [
      {
        id: "permissions.system",
        // The page title is the heading; the card stands alone under it.
        title: "",
        items: [
          ...systemPermissions.rows
            .filter((row): row is SystemPermissionRow<SingleGrantId> =>
              isSingleGrant(row.id)
            )
            .map(permissionRow),
          computerUseRow(),
        ],
      },
    ],
  };
  // Agents learn this tree from the comma-settings product skill
  // (resources/salix-system-files/skills/comma-settings): keep it in step
  // when a category or setting is added, moved or removed.
  const baseRegistry = createSettingsRegistry({
    groups: [
      {
        id: "preferences",
        label: m.settings_group_preferences(),
        categories: [
          {
            id: "general",
            icon: "general",
            label: m.settings_general(),
            overlay: airDropName.overlay,
            sections: [
              {
                id: "general.tone",
                title: m.settings_tone(),
                items: [
                  {
                    id: "replies.style",
                    title: m.settings_reply_style(),
                    description: replyStyle.error
                      ? m.settings_reply_style_failed()
                      : withWorkspaceScopeNote(m.settings_reply_style_description()),
                    keywords: [
                      "tone",
                      "style",
                      "chat",
                      "standard",
                      "语气",
                      "风格",
                      "聊天感",
                      "标准",
                    ],
                    control: {
                      type: "dropdown",
                      ariaLabel: m.settings_reply_style(),
                      // Empty until the Router is read.
                      value: replyStyle.value ?? "",
                      disabled: replyStyle.disabled,
                      placeholder: m.settings_reply_style_chat(),
                      items: [
                        { id: "chat", label: m.settings_reply_style_chat() },
                        { id: "default", label: m.settings_reply_style_standard() },
                      ],
                      onChange: (value) => {
                        if (isReplyStyle(value)) replyStyle.set(value);
                      },
                    },
                  },
                ],
              },
              {
                id: "general.system-prompt",
                title: m.settings_system_prompt(),
                items: [
                  {
                    id: "router.instructions",
                    title: m.settings_system_prompt_custom(),
                    description:
                      instructions.failure === "load"
                        ? m.settings_system_prompt_load_failed()
                        : withWorkspaceScopeNote(
                            instructions.content
                              ? m.settings_system_prompt_set()
                              : m.settings_system_prompt_description()
                          ),
                    keywords: [
                      "system prompt",
                      "instructions",
                      "custom",
                      "系统提示词",
                      "指令",
                      "自定义",
                    ],
                    control: {
                      type: "button",
                      label: m.settings_system_prompt_edit(),
                      // Only the owner's Router instructions can be read.
                      disabled: instructions.content === undefined || instructions.busy,
                      onPress: () => setInstructionsOpen(true),
                    },
                  },
                ],
              },
              {
                id: "general.application",
                title: m.settings_general(),
                items: [
                  {
                    id: "app.default-home-view",
                    title: m.settings_default_home_view(),
                    description: m.settings_default_home_view_description(),
                    control: {
                      type: "dropdown",
                      value:
                        !effectivePeopleEnabled &&
                        clientSettings.settings.defaultHomeView === "people"
                          ? "home"
                          : clientSettings.settings.defaultHomeView,
                      placeholder: m.settings_default_home_view(),
                      disabled: clientSettingsPending,
                      items: commaDefaultHomeViewSchema.options
                        .filter((id) => effectivePeopleEnabled || id !== "people")
                        .map((id) => ({
                          id,
                          label: defaultHomeViewLabels[id],
                        })),
                      onChange: (value) => {
                        const parsed = commaDefaultHomeViewSchema.safeParse(value);
                        if (parsed.success)
                          void clientSettings.update({ defaultHomeView: parsed.data });
                      },
                    },
                  },
                  // Only where the Router chat has threads (a Debug setting).
                  ...(routerThreadsEnabled
                    ? [
                        {
                          id: "app.thread-replies-in-chat",
                          title: m.settings_show_thread_replies(),
                          description: m.settings_show_thread_replies_description(),
                          keywords: [
                            "thread",
                            "replies",
                            "router",
                            "chat",
                            "话题",
                            "回复",
                            "主聊天",
                          ],
                          control: {
                            type: "toggle" as const,
                            checked: clientSettings.settings.showThreadRepliesInMain,
                            disabled: clientSettingsPending,
                            onChange: (event: { target: { checked: boolean } }) => {
                              void clientSettings.update({
                                showThreadRepliesInMain: event.target.checked,
                              });
                            },
                          },
                        },
                      ]
                    : []),
                  {
                    id: "app.language",
                    title: m.settings_language(),
                    description: m.settings_language_description(),
                    keywords: ["locale", "语言"],
                    control: {
                      type: "dropdown",
                      value: locale,
                      placeholder: m.settings_language_select(),
                      items: [
                        { id: "en", label: m.settings_language_english() },
                        {
                          id: "zh-CN",
                          label: m.settings_language_simplified_chinese(),
                        },
                      ],
                      onChange: (value) => {
                        if (isLocale(value)) void saveLocale(value);
                      },
                    },
                  },
                  {
                    id: "app.launch-at-login",
                    title: m.settings_launch_at_login(),
                    description:
                      appPreferences?.launchAtLoginStatus === "requires-approval"
                        ? m.settings_launch_at_login_requires_approval_description()
                        : m.settings_launch_at_login_description(),
                    keywords: ["startup", "boot", "开机"],
                    control: {
                      type: "toggle",
                      checked: appPreferences?.launchAtLogin ?? false,
                      disabled:
                        !desktopOnly &&
                        (!appPreferencesAvailability.launchAtLogin ||
                          !appPreferences ||
                          appPreferences.launchAtLoginStatus === "requires-approval" ||
                          appPreferencesPending),
                      onChange: (event) => {
                        if (desktopOnly) return requestDesktopApp("launch-at-login");
                        void updateAppPreferences({
                          launchAtLogin: event.target.checked,
                        });
                      },
                    },
                  },
                  {
                    id: "app.menu-bar",
                    title: showInSystemTray
                      ? m.settings_show_in_system_tray()
                      : m.settings_show_in_menu_bar(),
                    description: showInSystemTray
                      ? m.settings_show_in_system_tray_description()
                      : m.settings_show_in_menu_bar_description(),
                    control: {
                      type: "toggle",
                      checked: appPreferences?.showInMenuBar ?? false,
                      disabled:
                        !desktopOnly &&
                        (!appPreferencesAvailability.showInMenuBar ||
                          !appPreferences ||
                          appPreferencesPending),
                      onChange: (event) => {
                        if (desktopOnly) return requestDesktopApp("menu-bar");
                        void updateAppPreferences({
                          showInMenuBar: event.target.checked,
                        });
                      },
                    },
                  },
                  // The Dock is macOS's: a desktop app elsewhere (Windows) has
                  // none to show the row for; the web shows it to offer the app.
                  ...(desktopOnly || appPreferencesAvailability.showInDock
                    ? [
                        {
                          id: "app.dock",
                          title: m.settings_show_in_dock(),
                          description: m.settings_show_in_dock_description(),
                          control: {
                            type: "toggle" as const,
                            checked: appPreferences?.showInDock ?? false,
                            disabled:
                              !desktopOnly &&
                              (!appPreferences || appPreferencesPending),
                            onChange: (event: { target: { checked: boolean } }) => {
                              if (desktopOnly) return requestDesktopApp("dock");
                              void updateAppPreferences({
                                showInDock: event.target.checked,
                              });
                            },
                          },
                        },
                      ]
                    : []),
                  // Where this machine can run Quick Chat (macOS 26, Windows): off,
                  // its helper stops and takes neither the key nor the microphone.
                  ...(appPreferences?.quickChatSupported
                    ? [
                        {
                          id: "app.quick-chat",
                          title: m.settings_quick_chat(),
                          description: quickChatOnWindows
                            ? m.settings_quick_chat_enabled_description_windows({
                                trigger: quickChatTrigger,
                              })
                            : m.settings_quick_chat_enabled_description({
                                trigger: quickChatTrigger,
                              }),
                          keywords: ["quick chat", "voice", "dictation", "语音"],
                          control: {
                            type: "toggle" as const,
                            checked: appPreferences.quickChatEnabled,
                            disabled: appPreferencesPending,
                            onChange: (event: { target: { checked: boolean } }) => {
                              void updateAppPreferences({
                                quickChatEnabled: event.target.checked,
                              });
                            },
                          },
                        },
                      ]
                    : []),
                  // Keeping a closed lid awake is the macOS app's (its sleep
                  // guard); a desktop app elsewhere has no such row.
                  ...(desktopOnly || appPreferencesAvailability.keepAwakeWhenLidClosed
                    ? [
                        {
                          id: "app.keep-awake-lid-closed",
                          title: m.settings_keep_awake_lid_closed(),
                          description: keepAwakeDescription,
                          keywords: ["sleep", "caffeinate", "休眠", "合盖"],
                          control: {
                            type: "toggle" as const,
                            checked: keepAwakeApprovalDialogOpen || keepAwakeOn,
                            disabled:
                              !desktopOnly &&
                              (!appPreferences ||
                                keepAwakeStatus === "unavailable" ||
                                appPreferencesPending),
                            onChange: (event: { target: { checked: boolean } }) => {
                              if (desktopOnly) return requestDesktopApp("keep-awake");
                              void handleKeepAwakeChange(event);
                            },
                          },
                        },
                      ]
                    : []),
                ],
              },
              {
                id: "general.new-task",
                title: m.settings_new_task_title(),
                items: [
                  {
                    id: "new-task.remember",
                    title: m.settings_new_task_remember(),
                    description: m.settings_new_task_remember_description(),
                    keywords: [
                      "/new-task",
                      "new task",
                      "remember",
                      "记住选择",
                      "新建任务",
                    ],
                    control: {
                      type: "toggle",
                      checked: clientSettings.settings.slashNewTaskRemember,
                      disabled: clientSettingsPending,
                      onChange: (event) =>
                        void clientSettings.update({
                          slashNewTaskRemember: event.target.checked,
                        }),
                    },
                    // What `/new-task` then makes, chosen as on its card: in this workspace, on this device.
                    content:
                      clientSettings.settings.slashNewTaskRemember &&
                      activeWorkspaceId ? (
                        <NewStationTaskDialog
                          choiceEditor
                          onClose={closeNothing}
                          workspace={activeWorkspaceId}
                        />
                      ) : null,
                  },
                ],
              },
              // AirDrop reception exists only in the macOS desktop app.
              ...(appPreferencesAvailability.showInAirDrop
                ? [
                    {
                      id: "general.airdrop",
                      title: m.settings_airdrop(),
                      items: [
                        {
                          id: "app.airdrop",
                          title: m.settings_show_in_airdrop(),
                          description: m.settings_show_in_airdrop_description(),
                          keywords: ["airdrop", "隔空投送"],
                          control: {
                            type: "toggle" as const,
                            checked: appPreferences?.showInAirDrop ?? false,
                            disabled: !appPreferences || appPreferencesPending,
                            onChange: (event: { target: { checked: boolean } }) => {
                              void updateAppPreferences({
                                showInAirDrop: event.target.checked,
                              });
                            },
                          },
                        },
                        // Named only while nearby devices can see Comma.
                        ...(appPreferences?.showInAirDrop ? [airDropName.item] : []),
                      ],
                    },
                  ]
                : []),
              // The Notch exists only in the macOS desktop app.
              ...(appPreferencesAvailability.showInNotch
                ? [
                    {
                      id: "general.notch",
                      title: m.settings_notch(),
                      items: [
                        {
                          id: "app.notch",
                          title: m.settings_show_in_notch(),
                          description: m.settings_show_in_notch_description(),
                          keywords: ["notch", "dynamic island", "刘海", "灵动岛"],
                          control: {
                            type: "toggle" as const,
                            checked: appPreferences?.showInNotch ?? false,
                            disabled: !appPreferences || appPreferencesPending,
                            onChange: (event: { target: { checked: boolean } }) => {
                              void updateAppPreferences({
                                showInNotch: event.target.checked,
                              });
                            },
                          },
                          // No slot until the saved choice is known, so a Notch
                          // that is already on shows its preview without
                          // unfolding every time Settings opens.
                          content:
                            !appPreferences ? undefined : appPreferences.showInNotch ? (
                              <NotchWidthSetting
                                defaultValue={notchSideWidthRange.default}
                                labels={{
                                  preview: m.settings_notch_preview_on_notch(),
                                  reset: m.settings_notch_width_reset(),
                                  sampleTitle: m.settings_notch_preview_task(),
                                  valueText: (points) =>
                                    m.settings_notch_width_value({ points }),
                                  width: m.settings_notch_width(),
                                }}
                                max={notchSideWidthRange.max}
                                min={notchSideWidthRange.min}
                                onPreview={previewNotchSideWidth}
                                onValueCommit={commitNotchSideWidth}
                                value={notchSideWidth}
                              />
                            ) : null,
                        },
                      ],
                    },
                  ]
                : []),
              onboardingReplay,
            ],
          },
          {
            id: "privacy",
            icon: "privacy",
            label: m.settings_privacy(),
            keywords: [
              "privacy",
              "location",
              "analytics",
              "telemetry",
              "隐私",
              "位置",
              "统计",
            ],
            sections: [
              // What this device sends about the person: its location with
              // messages (the macOS grant behind it is listed with the others
              // under System › Permissions), and its product analytics and
              // error reports, for guests too.
              {
                id: "privacy.device",
                // The page title is the heading; the card stands alone under it.
                title: "",
                items: [
                  ...(locationSharing.available && !guest
                    ? [
                        {
                          id: "location.share",
                          ...grantFailed("location"),
                          title: m.settings_share_location(),
                          // macOS refusing Comma reads like the Notifications
                          // switch: the Permissions page's button, no text of
                          // its own. A browser's refusal still says why.
                          description:
                            locationSharing.denied && !systemLocationDenied
                              ? m.settings_share_location_denied()
                              : withWorkspaceScopeNote(
                                  m.settings_share_location_description()
                                ),
                          keywords: ["location", "nearby", "位置", "定位", "附近"],
                          control: systemLocationDenied
                            ? {
                                type: "button" as const,
                                label:
                                  systemPermissions.pendingId === "location"
                                    ? m.settings_permission_waiting()
                                    : m.settings_permission_open_settings(),
                                disabled: systemPermissions.pendingId === "location",
                                onPress: () => {
                                  // Kept on for when macOS allows it; nothing
                                  // is sent until then.
                                  if (locationSharing.enabled !== true)
                                    void locationSharing.keepOn();
                                  grantPermission("location");
                                },
                              }
                            : {
                                type: "toggle" as const,
                                checked: locationSharing.enabled === true,
                                disabled:
                                  locationSharing.enabled === undefined ||
                                  locationSharing.pending,
                                onChange: (event: { target: { checked: boolean } }) =>
                                  void locationSharing.set(event.target.checked),
                              },
                        },
                      ]
                    : []),
                  {
                    id: "usage-analytics",
                    title: m.settings_usage_analytics(),
                    description: m.settings_usage_analytics_description(),
                    keywords: [
                      "analytics",
                      "telemetry",
                      "error reports",
                      "privacy",
                      "统计",
                      "遥测",
                      "错误报告",
                      "隐私",
                    ],
                    control: {
                      type: "toggle" as const,
                      checked: clientSettings.settings.usageAnalyticsEnabled,
                      disabled: clientSettingsPending,
                      onChange: (event: { target: { checked: boolean } }) => {
                        void clientSettings.update({
                          usageAnalyticsEnabled: event.target.checked,
                        });
                      },
                    },
                  },
                ],
              },
            ],
          },
          {
            id: "profile",
            icon: "profile",
            label: m.settings_profile(),
            sections: [
              {
                id: "profile.account",
                title: `${m.settings_account()} · ${profile?.email ?? auth.userEmail}`,
                items: [
                  {
                    id: "account.avatar",
                    title: m.settings_profile_avatar(),
                    description: m.settings_profile_avatar_help(),
                    ...(avatarMessage ? { errorMessage: avatarMessage } : {}),
                    control: {
                      type: "custom",
                      content: (
                        <div className="flex items-center">
                          <div className="flex items-center">
                            <Button
                              aria-label={m.settings_profile_choose_avatar()}
                              {...(avatarMessage
                                ? {
                                    "aria-describedby": "settings-error-account.avatar",
                                  }
                                : {})}
                              className="size-10 rounded-full p-0 [&>span]:p-0"
                              disabled={profileLoading}
                              hierarchy="link-gray"
                              onPress={() => fileInput.current?.click()}
                              size="normal"
                            >
                              <UserAvatar
                                {...(avatarUrl ? { avatarUrl } : {})}
                                displayName={name || auth.userDisplayName}
                                email={profile?.email ?? auth.userEmail}
                                size="md"
                              />
                            </Button>
                            <input
                              ref={fileInput}
                              accept={avatarTypes.join(",")}
                              aria-label={m.settings_profile_choose_avatar()}
                              className="hidden"
                              onChange={(event) => {
                                chooseAvatar(event.target.files?.[0]);
                                event.target.value = "";
                              }}
                              type="file"
                            />
                          </div>
                        </div>
                      ),
                    },
                  },
                  {
                    id: "account.name",
                    title: m.settings_profile_name(),
                    description: m.settings_profile_name_description(),
                    control: {
                      type: "custom",
                      content: (
                        <Button
                          aria-label={`${m.settings_profile_edit_name()}: ${currentName}`}
                          className="max-w-72 gap-xs text-quaternary"
                          hierarchy="link-gray"
                          iconTrailing={
                            <ChevronRightSmallIcon className="size-4 shrink-0" />
                          }
                          onPress={openNameDialog}
                          size="medium"
                        >
                          <span className="max-w-64 truncate">{currentName}</span>
                        </Button>
                      ),
                    },
                  },
                  {
                    id: "account.email",
                    title: m.settings_email(),
                    description: m.settings_email_description({
                      email: profile?.email ?? auth.userEmail,
                    }),
                    control: {
                      type: "custom",
                      content: (
                        <Button
                          hierarchy="secondary-gray"
                          onPress={() => setChangeEmailOpen(true)}
                          size="medium"
                        >
                          {m.settings_change_email()}
                        </Button>
                      ),
                    },
                  },
                  {
                    id: "account.sign-out",
                    title: m.nav_sign_out(),
                    description: m.settings_sign_out_description(),
                    control: {
                      type: "custom",
                      content: (
                        <Button
                          hierarchy="secondary-gray"
                          onPress={() => auth.signOut()}
                          size="medium"
                        >
                          {m.nav_sign_out()}
                        </Button>
                      ),
                    },
                  },
                ],
              },
              // The other accounts signed in on this device (Electron): switch to one, sign it out, or add one.
              ...(auth.otherAccounts
                ? [
                    {
                      id: "profile.other-accounts",
                      title: m.settings_other_accounts(),
                      items: [
                        ...(auth.otherAccounts?.list ?? []).map((account) => ({
                          id: `account.other.${account.userId}`,
                          title: account.email,
                          description: m.settings_other_account_description(),
                          control: {
                            type: "custom" as const,
                            content: (
                              <div className="flex items-center gap-xs">
                                <Button
                                  hierarchy="secondary-gray"
                                  onPress={() =>
                                    void auth.otherAccounts
                                      ?.switchTo(account.userId)
                                      .catch(() =>
                                        toast.error(m.settings_switch_account_failed())
                                      )
                                  }
                                  size="medium"
                                >
                                  {m.settings_switch_account()}
                                </Button>
                                <Button
                                  hierarchy="link-gray"
                                  onPress={() =>
                                    void auth.otherAccounts
                                      ?.signOut(account.userId)
                                      .catch(() =>
                                        toast.error(
                                          m.settings_sign_out_account_failed()
                                        )
                                      )
                                  }
                                  size="medium"
                                >
                                  {m.nav_sign_out()}
                                </Button>
                              </div>
                            ),
                          },
                        })),
                        {
                          id: "account.add",
                          title: m.settings_add_account(),
                          description: m.settings_add_account_description(),
                          control: {
                            type: "custom" as const,
                            content: (
                              <Button
                                hierarchy="secondary-gray"
                                onPress={() =>
                                  void auth.otherAccounts
                                    ?.add()
                                    .catch(() =>
                                      toast.error(m.settings_add_account_failed())
                                    )
                                }
                                size="medium"
                              >
                                {m.settings_add_account()}
                              </Button>
                            ),
                          },
                        },
                      ],
                    },
                  ]
                : []),
              // Kept apart, last: what cannot be undone.
              {
                id: "profile.danger",
                title: m.settings_danger_zone(),
                items: [
                  {
                    id: "account.delete",
                    title: m.settings_delete_account(),
                    description: m.settings_delete_account_description(),
                    control: {
                      type: "custom",
                      content: (
                        <Button
                          hierarchy="destructive"
                          onPress={() => setDeleteAccountOpen(true)}
                          size="medium"
                        >
                          {m.settings_delete_account()}
                        </Button>
                      ),
                    },
                  },
                ],
              },
            ],
          },
          {
            id: "appearance",
            icon: "appearance",
            label: m.settings_appearance(),
            sections: [
              {
                id: "appearance.interface",
                title: m.settings_appearance(),
                items: [
                  {
                    id: "appearance.theme",
                    title: m.settings_theme(),
                    description: m.settings_theme_description(),
                    control: {
                      type: "custom",
                      content: <ThemePicker />,
                    },
                  },
                  ...(localFonts.supported
                    ? [
                        {
                          id: "appearance.font-family",
                          title: m.settings_font_family(),
                          description: m.settings_font_family_description(),
                          keywords: ["font", "typeface", "字体"],
                          control: {
                            type: "dropdown" as const,
                            width: "fixed" as const,
                            virtualized: true,
                            loading: localFonts.loading,
                            value:
                              fontFamily === null
                                ? defaultFontFamilyKey
                                : `${fontFamilyKeyPrefix}${fontFamily}`,
                            placeholder: m.settings_font_family_select(),
                            items: fontFamilyItems,
                            onOpenChange: (isOpen: boolean) => {
                              if (isOpen && !localFonts.families) localFonts.load();
                            },
                            onChange: (value: string) => {
                              setFontFamily(
                                value.startsWith(fontFamilyKeyPrefix)
                                  ? value.slice(fontFamilyKeyPrefix.length)
                                  : null
                              );
                            },
                          },
                        },
                      ]
                    : []),
                  {
                    id: "appearance.font-size",
                    title: m.settings_font_size(),
                    description: m.settings_font_size_description(),
                    control: {
                      type: "dropdown",
                      value: fontSize,
                      placeholder: m.settings_font_size_select(),
                      items: [
                        {
                          id: "smaller",
                          label: m.settings_font_size_smaller(),
                        },
                        {
                          id: "small",
                          label: m.settings_font_size_small(),
                        },
                        { id: "default", label: m.settings_default() },
                        {
                          id: "large",
                          label: m.settings_font_size_large(),
                        },
                        {
                          id: "larger",
                          label: m.settings_font_size_larger(),
                        },
                      ],
                      onChange: (value) => {
                        if (isFontSizePreference(value)) setFontSize(value);
                      },
                    },
                  },
                  ...(windowMaterial
                    ? [
                        {
                          id: "appearance.window-translucency",
                          title: m.settings_window_translucency(),
                          description: m.settings_window_translucency_description(),
                          keywords: [
                            "transparency",
                            "translucent",
                            "blur",
                            "vibrancy",
                            "透明",
                            "毛玻璃",
                          ],
                          control: {
                            type: "toggle" as const,
                            checked: windowTranslucency,
                            onChange: (event: { target: { checked: boolean } }) => {
                              setWindowTranslucency(event.target.checked);
                            },
                          },
                          content: windowTranslucency ? (
                            <WindowTransparencySetting />
                          ) : null,
                        },
                      ]
                    : []),
                  {
                    id: "appearance.pointer-cursors",
                    title: m.settings_pointer_cursors(),
                    description: m.settings_pointer_cursors_description(),
                    control: {
                      type: "toggle",
                      checked: pointerCursors,
                      onChange: (event) => {
                        setPointerCursors(event.target.checked);
                      },
                    },
                  },
                  {
                    id: "appearance.reduce-motion",
                    title: m.settings_reduce_motion(),
                    description: m.settings_reduce_motion_description(),
                    keywords: ["animation", "motion", "accessibility", "动画"],
                    control: {
                      type: "toggle",
                      checked: reducedMotion,
                      onChange: (event) => {
                        setReducedMotion(event.target.checked);
                      },
                    },
                  },
                ],
              },
            ],
          },
          {
            id: "notifications",
            icon: "notifications",
            label: m.settings_notifications(),
            keywords: ["notification", "通知"],
            sections: [
              {
                id: "notifications.delivery",
                // The page title is the heading; the card stands alone under it.
                title: "",
                items: [
                  {
                    id: "notifications.system",
                    ...grantFailed("notifications"),
                    title: m.settings_system_notifications(),
                    description: systemNotificationsDescription,
                    keywords: ["notification", "system", "banner", "通知", "系统"],
                    control: systemNotificationsDenied
                      ? {
                          type: "button" as const,
                          label: systemNotificationsGranting
                            ? m.settings_permission_waiting()
                            : m.settings_permission_open_settings(),
                          disabled: systemNotificationsGranting,
                          onPress: grantSystemNotifications,
                        }
                      : {
                          type: "toggle",
                          checked: systemNotificationsOn,
                          disabled:
                            !desktopOnly &&
                            (!appPreferencesAvailability.notifications ||
                              !appPreferences ||
                              systemNotificationsStatus === "unsupported" ||
                              appPreferencesPending),
                          onChange: desktopOnly
                            ? () => requestDesktopApp("notifications")
                            : handleSystemNotificationsChange,
                        },
                  },
                  {
                    id: "notifications.router-messages",
                    title: m.settings_router_notifications(),
                    description: m.settings_router_notifications_description(),
                    keywords: ["notification", "router", "message", "通知", "消息"],
                    control: {
                      type: "toggle",
                      checked: appPreferences?.notifyRouterMessages ?? false,
                      disabled:
                        !appPreferencesAvailability.notifications ||
                        !appPreferences ||
                        !systemNotificationsOn ||
                        appPreferencesPending,
                      onChange: (event) => {
                        void updateAppPreferences({
                          notifyRouterMessages: event.target.checked,
                        });
                      },
                    },
                  },
                  {
                    id: "notifications.sound",
                    title: m.settings_notification_sound(),
                    description: m.settings_notification_sound_description(),
                    keywords: ["notification", "sound", "通知", "铃声"],
                    // Auditioning stays available while the toggle is off, so
                    // the sound can be heard before deciding to turn it on.
                    controlLeading: (
                      <Tooltip
                        content={m.settings_notification_sound_preview()}
                        placement="bottom"
                      >
                        <ShellIconButtonControl
                          aria-label={m.settings_notification_sound_preview()}
                          className="size-6 p-xxs"
                          icon={<VolumeFullIcon className="size-4" />}
                          onPress={playNotificationSound}
                        />
                      </Tooltip>
                    ),
                    control: {
                      type: "toggle",
                      checked: appPreferences?.notificationSound ?? false,
                      disabled:
                        !appPreferencesAvailability.notifications ||
                        !appPreferences ||
                        !systemNotificationsOn ||
                        !appPreferences.notifyRouterMessages ||
                        appPreferencesPending,
                      onChange: (event) => {
                        void updateAppPreferences({
                          notificationSound: event.target.checked,
                        });
                      },
                    },
                  },
                  {
                    id: "notifications.request-sound",
                    title: m.settings_request_sound(),
                    description: m.settings_request_sound_description(),
                    keywords: [
                      "notification",
                      "sound",
                      "request",
                      "通知",
                      "铃声",
                      "请求",
                    ],
                    // The request's toast plays it in the window, so it does
                    // not wait on system notifications.
                    controlLeading: (
                      <Tooltip
                        content={m.settings_notification_sound_preview()}
                        placement="bottom"
                      >
                        <ShellIconButtonControl
                          aria-label={m.settings_request_sound_preview()}
                          className="size-6 p-xxs"
                          icon={<VolumeFullIcon className="size-4" />}
                          onPress={playRequestSound}
                        />
                      </Tooltip>
                    ),
                    control: {
                      type: "toggle",
                      checked: clientSettings.settings.requestSound,
                      disabled: clientSettingsPending,
                      onChange: (event) => {
                        void clientSettings.update({
                          requestSound: event.target.checked,
                        });
                      },
                    },
                  },
                ],
              },
            ],
          },
          {
            id: "keyboard-shortcuts",
            icon: "keyboard-shortcuts",
            label: m.settings_keyboard_shortcuts(),
            titleAction: (
              <Button
                className="h-auto px-lg py-xs"
                disabled={appShortcutsAreDefault}
                hierarchy="secondary-gray"
                onPress={() => {
                  const openCommaConflict = electronRuntime
                    ? (findAppShortcutConflictForGlobalShortcut(
                        defaultAppShortcutBindings,
                        clientSettings.settings.openCommaShortcut
                      ) ??
                      findAppShortcutConflictForGlobalShortcut(
                        defaultAppShortcutBindings,
                        activePointToAskShortcut
                      ) ??
                      findAppShortcutConflictForGlobalShortcut(
                        defaultAppShortcutBindings,
                        activeQuickControlShortcut
                      ))
                    : undefined;
                  if (openCommaConflict) {
                    setShortcutConflicts({ [openCommaConflict]: true });
                    return;
                  }
                  setShortcutConflicts({});
                  resetAppShortcuts();
                }}
                size="medium"
              >
                {m.settings_reset_shortcuts()}
              </Button>
            ),
            sections: [
              {
                id: "keyboard.general",
                title: m.settings_general_shortcuts(),
                items: settingsShortcutDefinitions.map((definition) => {
                  const copy = generalShortcutCopy[definition.id];
                  return {
                    id: definition.settingsItemId,
                    title: copy.title,
                    description: copy.description,
                    keywords: ["hotkey", "shortcut", "快捷键", copy.title],
                    control: {
                      type: "keybinding" as const,
                      value: appShortcutBindings[definition.id],
                      recordingLabel: m.settings_press_shortcut(),
                      onClear: () => {
                        setShortcutConflicts({});
                        setAppShortcutBinding(definition.id, null);
                      },
                      ...(shortcutConflicts[definition.id]
                        ? {
                            errorMessage: m.settings_shortcut_conflict(),
                          }
                        : {}),
                      onChange: (binding: AppKeybinding) => {
                        const conflictsWithOpenComma =
                          electronRuntime &&
                          (appBindingConflictsWithGlobalShortcut(
                            binding,
                            clientSettings.settings.openCommaShortcut
                          ) ||
                            appBindingConflictsWithGlobalShortcut(
                              binding,
                              quickChatChord
                            ) ||
                            appBindingConflictsWithGlobalShortcut(
                              binding,
                              activePointToAskShortcut
                            ) ||
                            appBindingConflictsWithGlobalShortcut(
                              binding,
                              activeQuickControlShortcut
                            ));
                        if (
                          conflictFor(definition.id, binding) ||
                          conflictsWithOpenComma
                        ) {
                          setShortcutConflicts({ [definition.id]: true });
                          return;
                        }
                        setShortcutConflicts({});
                        setAppShortcutBinding(definition.id, binding);
                      },
                    },
                  };
                }),
              },
              {
                id: "keyboard.commands",
                title: m.settings_commands(),
                items: [
                  {
                    id: "keyboard.open-comma",
                    title: m.settings_open_comma(),
                    description: m.settings_open_comma_description(),
                    keywords: ["hotkey", "shortcut", "快捷键"],
                    ...(electronRuntime
                      ? {
                          control: {
                            type: "shortcut" as const,
                            value: clientSettings.settings.openCommaShortcut,
                            disabled: openCommaShortcutPending,
                            recordingLabel: m.settings_press_shortcut(),
                            onClear: () => setOpenCommaShortcut(null),
                            onChange: setOpenCommaShortcut,
                            ...(openCommaShortcutError ||
                            appPreferences?.openCommaShortcutStatus === "unavailable"
                              ? {
                                  errorMessage:
                                    openCommaShortcutError === "conflict"
                                      ? m.settings_shortcut_conflict()
                                      : m.settings_open_comma_shortcut_registration_failed(),
                                }
                              : {}),
                          },
                        }
                      : {}),
                  },
                  ...(pointToAskShortcutVisible
                    ? [
                        {
                          id: "keyboard.point-to-ask",
                          title: m.settings_debug_point_to_ask_title(),
                          description: m.settings_open_comma_description(),
                          keywords: ["hotkey", "shortcut", "点选", "快捷键"],
                          control: {
                            type: "shortcut" as const,
                            value: clientSettings.settings.pointToAskShortcut,
                            disabled: pointToAskShortcutPending,
                            recordingLabel: m.settings_press_shortcut(),
                            onClear: () => setPointToAskShortcut(null),
                            onChange: setPointToAskShortcut,
                            ...(pointToAskShortcutError ||
                            appPreferences?.pointToAskShortcutStatus === "unavailable"
                              ? {
                                  errorMessage:
                                    pointToAskShortcutError === "conflict"
                                      ? m.settings_shortcut_conflict()
                                      : m.settings_open_comma_shortcut_registration_failed(),
                                }
                              : {}),
                          },
                        },
                      ]
                    : []),
                  // Where Quick Chat is on: a double tap of a modifier (⌘ on macOS,
                  // Ctrl on Windows, by default) or a global shortcut. The App
                  // settings turn it off.
                  ...(appPreferences?.quickChatSupported &&
                  appPreferences.quickChatEnabled
                    ? [
                        {
                          id: "keyboard.quick-chat",
                          title: m.settings_quick_chat(),
                          description: m.settings_quick_chat_description({
                            trigger: quickChatTrigger,
                          }),
                          keywords: [
                            "voice",
                            "dictation",
                            "hotkey",
                            "shortcut",
                            "语音",
                            "快捷键",
                          ],
                          control: {
                            type: "shortcut" as const,
                            value: quickChatShortcut,
                            disabled: quickChatShortcutPending,
                            recordingLabel: m.settings_press_shortcut(),
                            modifierTaps: quickChatOnWindows
                              ? (["control", "alt", "shift"] as const)
                              : (["meta", "alt", "control", "shift"] as const),
                            onModifierTap: setQuickChatShortcut,
                            onChange: setQuickChatShortcut,
                            ...(clientSettings.settings.quickChatShortcut !== null
                              ? {
                                  onClear: () =>
                                    setQuickChatShortcut(
                                      resolveQuickChatShortcut(null, quickChatPlatform)
                                    ),
                                }
                              : {}),
                            ...(quickChatShortcutError ||
                            appPreferences.quickChatShortcutStatus === "unavailable"
                              ? {
                                  errorMessage:
                                    quickChatShortcutError === "conflict"
                                      ? m.settings_shortcut_conflict()
                                      : m.settings_open_comma_shortcut_registration_failed(),
                                }
                              : {}),
                          },
                        },
                      ]
                    : []),
                  ...(quickControlShortcutVisible
                    ? [
                        quickControlShortcutItem(
                          "keyboard.quick-control-computer",
                          m.settings_debug_quick_control_computer_title()
                        ),
                      ]
                    : []),
                ],
              },
            ],
          },
          usageBillingCategory,
        ],
      },
      {
        id: "work",
        label: m.settings_group_work(),
        categories: [
          {
            id: "meeting",
            icon: "meeting",
            label: m.settings_meeting(),
            sections: [
              {
                id: "meeting.recording",
                title: m.settings_meeting(),
                items: [
                  {
                    id: "meeting.start",
                    title: m.settings_meeting_start(),
                    description: m.settings_meeting_start_description(),
                    control: {
                      type: "dropdown",
                      value: clientSettings.settings.meetingStartRecording,
                      placeholder: m.settings_meeting_start(),
                      disabled: clientSettingsPending,
                      items: [
                        { id: "reminder", label: m.settings_meeting_reminder() },
                        { id: "auto", label: m.settings_meeting_auto() },
                      ],
                      onChange: (value) => {
                        if (desktopOnly) return requestDesktopApp("meeting");
                        void clientSettings.update({
                          meetingStartRecording: value === "auto" ? "auto" : "reminder",
                        });
                      },
                    },
                  },
                  // The recorder's notch is the macOS app's; Windows' has none to hide.
                  ...(desktopOnly || appPreferencesAvailability.showInNotch
                    ? [
                        {
                          id: "meeting.hide",
                          title: m.settings_meeting_hide(),
                          description: m.settings_meeting_hide_description(),
                          control: {
                            type: "toggle" as const,
                            checked: clientSettings.settings.meetingHideRecorder,
                            disabled: clientSettingsPending,
                            onChange: (event: { target: { checked: boolean } }) => {
                              if (desktopOnly) return requestDesktopApp("meeting");
                              void clientSettings.update({
                                meetingHideRecorder: event.target.checked,
                              });
                            },
                          },
                        },
                      ]
                    : []),
                  {
                    id: "meeting.summary",
                    title: m.settings_meeting_summary(),
                    description: m.settings_meeting_summary_description(),
                    control: {
                      type: "toggle",
                      checked: clientSettings.settings.meetingSmartSummary,
                      disabled: clientSettingsPending,
                      onChange: (event) => {
                        if (desktopOnly) return requestDesktopApp("meeting");
                        void clientSettings.update({
                          meetingSmartSummary: event.target.checked,
                        });
                      },
                    },
                  },
                ],
              },
              ...(meetingRecoverySection ? [meetingRecoverySection] : []),
              ...(personalMeetingSettings ? [personalMeetingSettings.section] : []),
            ],
            ...(personalMeetingSettings
              ? { overlay: personalMeetingSettings.overlay }
              : {}),
          },
          {
            id: "recommendations",
            icon: "recommendations",
            label: m.settings_recommendations(),
            sections: [
              {
                id: "recommendations.personal",
                title: m.settings_routine_personalization(),
                items: [
                  {
                    id: "recommendations.personal.mode",
                    title: m.settings_routine_member_mode(),
                    description: m.settings_routine_member_mode_help(),
                    control: {
                      type: "toggle",
                      checked: recommendations?.settings.relevanceMode === "member",
                      disabled: recommendationsPending || !recommendations,
                      onChange: (event) => {
                        if (!recommendations) return;
                        void saveRecommendationSettings({
                          autoEnableNewSources:
                            recommendations.settings.autoEnableNewSources,
                          schedule: recommendations.settings.schedule,
                          relevanceMode: event.target.checked ? "member" : "generic",
                        });
                      },
                    },
                  },
                  // Proactive messages judge the member's own items, so they
                  // need "Only matters involving me". Only the workspace owner has them.
                  ...(!personalRecommendations ||
                  proactive.setting.kind === "owner-only"
                    ? []
                    : [
                        {
                          id: "recommendations.personal.proactive",
                          title: m.settings_routine_proactive(),
                          description:
                            proactive.failure === "load"
                              ? m.settings_routine_proactive_load_failed()
                              : proactive.failure === "save"
                                ? m.settings_routine_proactive_save_failed()
                                : recommendations &&
                                    recommendations.settings.relevanceMode !== "member"
                                  ? m.settings_routine_proactive_needs_member()
                                  : m.settings_routine_proactive_help(),
                          control: {
                            type: "toggle" as const,
                            checked:
                              proactive.setting.kind === "ready" &&
                              proactive.setting.enabled,
                            disabled:
                              proactive.pending ||
                              proactive.setting.kind !== "ready" ||
                              recommendations?.settings.relevanceMode !== "member",
                            onChange: (event: { target: { checked: boolean } }) =>
                              void proactive.toggle(event.target.checked),
                          },
                        },
                      ]),
                ],
              },
              {
                id: "recommendations.schedule",
                title: m.settings_recommendations_schedule(),
                items: [
                  {
                    id: "recommendations.schedule.enabled",
                    title: m.settings_recommendations_schedule(),
                    description: recommendationsSaveError
                      ? m.settings_recommendations_save_failed()
                      : m.settings_recommendations_schedule_description(),
                    control: {
                      type: "toggle",
                      checked: recommendations?.settings.schedule.enabled ?? true,
                      disabled: recommendationsPending || !recommendations,
                      onChange: (event) => {
                        if (!recommendations) return;
                        void saveRecommendationSettings(
                          recommendationSchedulePatch(recommendations.settings, {
                            enabled: event.target.checked,
                          })
                        );
                      },
                    },
                  },
                  {
                    id: "recommendations.schedule.time",
                    title: m.settings_recommendations_time(),
                    description: recommendations
                      ? `${m.settings_recommendations_time_description()} ${recommendations.settings.schedule.timezone}`
                      : m.settings_recommendations_time_description(),
                    control: {
                      type: "dropdown",
                      value: recommendationDeliveryTime,
                      disabled: recommendationsPending || !recommendations,
                      // The list never empties: an empty collection would show
                      // the placeholder in place of the saved time while a
                      // save or load is in flight.
                      items: recommendationDeliveryTimeItems,
                      onChange: (value) => {
                        if (!recommendations) return;
                        const [hour = "8", minute = "0"] = value.split(":");
                        void saveRecommendationSettings(
                          recommendationSchedulePatch(recommendations.settings, {
                            hour: Number(hour),
                            minute: Number(minute),
                          })
                        );
                      },
                    },
                  },
                ],
              },
              {
                id: "recommendations.sources",
                title: m.settings_recommendations_sources(),
                items: [
                  {
                    id: "recommendations.sources.accounts",
                    title: m.settings_routine_manage_accounts(),
                    description: m.settings_routine_manage_accounts_description(),
                    control: {
                      type: "button",
                      label: m.plugins_manage(),
                      onPress: () => {
                        closeSettings();
                        window.location.hash = "/plugins";
                      },
                    },
                  },
                  {
                    id: "recommendations.sources.auto",
                    title: m.settings_recommendations_auto_sources(),
                    description: m.settings_recommendations_auto_sources_description(),
                    control: {
                      type: "toggle",
                      checked: recommendations?.settings.autoEnableNewSources ?? true,
                      disabled: recommendationsPending || !recommendations,
                      onChange: (event) => {
                        if (!recommendations) return;
                        void saveRecommendationSettings({
                          autoEnableNewSources: event.target.checked,
                          schedule: recommendations.settings.schedule,
                        });
                      },
                    },
                  },
                  ...(recommendations?.settings.sources.length
                    ? recommendations.settings.sources.map((source) => ({
                        id: `recommendations.source.${source.connectionId}`,
                        title: source.appName,
                        ...recommendationSourceDescription(source.appId),
                        icon: <LinkProviderIcon source={source} />,
                        control: {
                          type: "toggle" as const,
                          checked: source.enabled,
                          disabled: recommendationsPending,
                          onChange: (event: { target: { checked: boolean } }) => {
                            void saveRecommendationSettings({
                              autoEnableNewSources:
                                recommendations.settings.autoEnableNewSources,
                              schedule: recommendations.settings.schedule,
                              sources: [
                                {
                                  connectionId: source.connectionId,
                                  enabled: event.target.checked,
                                },
                              ],
                            });
                          },
                        },
                      }))
                    : [
                        {
                          id: "recommendations.sources.empty",
                          title: recommendationsError
                            ? m.settings_recommendations_load_failed()
                            : recommendations &&
                                !recommendations.settings.sourcesCheckedAt
                              ? m.settings_recommendations_discovering_sources()
                              : m.settings_recommendations_no_sources(),
                          control: {
                            type: "button" as const,
                            disabled: true,
                            label: "—",
                          },
                        },
                      ]),
                ],
              },
            ],
          },
          ...(proactivityOffered ? [proactivityCategory] : []),
          {
            id: "channels",
            icon: "channels" as const,
            label: m.settings_channels(),
            keywords: !personalChannels
              ? ["linear", "消息"]
              : [
                  "telegram",
                  "tg",
                  "wechat",
                  "微信",
                  "ClawBot",
                  "signal",
                  "imessage",
                  "line",
                  "linear",
                  "消息",
                ],
            ...(channelsOverlay ? { overlay: channelsOverlay } : {}),
            sections: [
              // A team workspace keeps Linear alone: personal IM stays in Personal.
              ...(!personalChannels
                ? []
                : ([
                    {
                      id: "telegram.account",
                      title: "",
                      items: [
                        {
                          id: "telegram.connection",
                          title: m.settings_telegram(),
                          keywords: [
                            m.settings_telegram_connect(),
                            m.settings_telegram_reconnect(),
                            m.settings_telegram_disconnect(),
                            m.settings_telegram_cancel_connect(),
                          ],
                          icon: <TelegramProviderLogo />,
                          integration: telegramConnectionDetails(),
                          ...(telegramDescription
                            ? { description: telegramDescription }
                            : {}),
                          descriptionLoading:
                            !telegramError &&
                            ((!telegramIntegration && !telegramAttempt) ||
                              telegramPending ||
                              Boolean(telegramAttempt)),
                          control: telegramConnectionControl(),
                        },
                      ],
                    },
                    { id: "wechat.account", title: "", items: [wechatItem] },
                    { id: "signal.account", title: "", items: [signalChannel.item] },
                    ...(imessageItem
                      ? [{ id: "imessage.account", title: "", items: [imessageItem] }]
                      : []),
                    ...(lineItem
                      ? [{ id: "line.account", title: "", items: [lineItem] }]
                      : []),
                  ] satisfies SettingsCategoryDefinition["sections"])),
              { id: "linear.account", title: "", items: [linearChannel.item] },
            ],
          } satisfies SettingsCategoryDefinition,
          browserCategory,
          taskLabelsCategory,
          ...(clientSettings.settings.condensedWorkspaceSettingsVisible
            ? [condensedWorkspaceCategory]
            : []),
          models.category,
        ],
      },
      {
        id: "system",
        label: m.settings_group_system(),
        categories: [
          voiceCategory,
          // These permissions are the macOS app's: a desktop app elsewhere
          // (Windows) has nothing to grant; the web offers the Mac app.
          ...(desktopOnly || systemPermissions.available ? [permissionsCategory] : []),
          ...additionalSystemCategories.filter((category) => category.id !== "debug"),
          ...(aboutCategory ? [aboutCategory] : []),
        ],
      },
      {
        id: "archive",
        label: m.settings_archived(),
        categories: [archivedTasksCategory],
      },
      {
        id: "shared",
        label: m.settings_shared(),
        categories: [sharedTasksCategory, taskRequestsCategory, miniAppsCategory],
      },
      {
        id: "advanced",
        label: m.settings_group_advanced(),
        categories: [
          routerApiKeysCategory,
          devicesCategory,
          tailscaleCategory,
          {
            id: "debug",
            icon: "debug",
            label: m.settings_debug(),
            sections: [
              {
                id: "debug.session-history",
                title: m.session_history_title(),
                items: [
                  {
                    id: "debug.session-history.enabled",
                    title: m.settings_debug_session_history(),
                    description: m.settings_debug_session_history_description(),
                    control: {
                      type: "toggle",
                      checked: clientSettings.settings.sessionHistoryEnabled,
                      disabled: clientSettingsPending,
                      onChange: (event) =>
                        void clientSettings.update({
                          sessionHistoryEnabled: event.target.checked,
                        }),
                    },
                  },
                ],
              },
              {
                id: "debug.computer-use-screen",
                title: m.settings_debug_computer_use_screen_title(),
                items: [
                  {
                    id: "debug.computer-use-screen.enabled",
                    title: m.settings_debug_computer_use_screen(),
                    description: m.settings_debug_computer_use_screen_description(),
                    control: {
                      type: "toggle",
                      checked: clientSettings.settings.computerUseScreenEnabled,
                      disabled: clientSettingsPending,
                      onChange: (event) =>
                        void clientSettings.update({
                          computerUseScreenEnabled: event.target.checked,
                        }),
                    },
                  },
                ],
              },
              {
                id: "debug.condensed-workspace",
                title: m.settings_condensed_workspace(),
                items: [
                  {
                    id: "debug.condensed-workspace.visible",
                    title: m.settings_debug_condensed_workspace(),
                    description: m.settings_debug_condensed_workspace_description(),
                    control: {
                      type: "toggle",
                      checked:
                        clientSettings.settings.condensedWorkspaceSettingsVisible,
                      disabled: clientSettingsPending,
                      onChange: (event) =>
                        void clientSettings.update({
                          condensedWorkspaceSettingsVisible: event.target.checked,
                        }),
                    },
                  },
                ],
              },
              {
                id: "debug.router-threads",
                title: m.settings_debug_router_threads_title(),
                items: [
                  {
                    id: "debug.router-threads.enabled",
                    title: m.settings_debug_router_threads(),
                    description: m.settings_debug_router_threads_description(),
                    control: {
                      type: "toggle",
                      checked: clientSettings.settings.routerThreadsEnabled,
                      disabled: clientSettingsPending,
                      onChange: (event) =>
                        void clientSettings.update({
                          routerThreadsEnabled: event.target.checked,
                        }),
                    },
                  },
                ],
              },
              {
                id: "debug.people",
                title: m.settings_debug_people_title(),
                items: [
                  {
                    id: "debug.people.enabled",
                    title: m.settings_debug_people(),
                    description: m.settings_debug_people_description(),
                    control: {
                      type: "toggle",
                      checked: clientSettings.settings.peopleEnabled,
                      disabled: clientSettingsPending,
                      onChange: (event) =>
                        void clientSettings.update({
                          peopleEnabled: event.target.checked,
                        }),
                    },
                  },
                ],
              },
              // Quick Control Computer runs beside Quick Chat's helper, on macOS and Windows.
              ...(appPreferences?.quickChatSupported
                ? [
                    {
                      id: "debug.quick-control-computer",
                      title: m.settings_debug_quick_control_computer_title(),
                      items: quickControlComputerItems(),
                    },
                  ]
                : []),
              ...(auth.authenticated && !guest
                ? [
                    desktopFlagSection(
                      "proactivity",
                      m.settings_debug_proactivity_title(),
                      m.settings_debug_proactivity(),
                      m.settings_debug_proactivity_description()
                    ),
                  ]
                : []),
              // The desktop app carries the station and the addon this reads.
              ...(electronRuntime
                ? [
                    {
                      id: "debug.computer-mesh",
                      title: m.settings_debug_computer_mesh_title(),
                      items: [
                        {
                          id: "debug.computer-mesh.mode",
                          title: m.settings_debug_computer_mesh(),
                          description: m.settings_debug_computer_mesh_description(),
                          ...(computerMeshRestartRequired
                            ? {
                                description:
                                  m.settings_debug_computer_mesh_description_restart(),
                                action: {
                                  label: m.settings_debug_computer_mesh_restart(),
                                  onPress: () => void relaunch(),
                                },
                              }
                            : {}),
                          control: {
                            type: "dropdown" as const,
                            value: clientSettings.settings.computerMesh,
                            placeholder: m.settings_debug_computer_mesh(),
                            disabled: clientSettingsPending,
                            items: [
                              {
                                id: "off",
                                label: m.settings_debug_computer_mesh_off(),
                              },
                              { id: "on", label: m.settings_debug_computer_mesh_on() },
                              {
                                id: "salix",
                                label: m.settings_debug_computer_mesh_salix(),
                              },
                            ],
                            onChange: (value: string) => {
                              if (
                                value === "off" ||
                                value === "on" ||
                                value === "salix"
                              )
                                void clientSettings.update({ computerMesh: value });
                            },
                          },
                        },
                      ],
                    },
                  ]
                : []),
              ...additionalSystemCategories
                .filter((category) => category.id === "debug")
                .flatMap((category) => category.sections),
            ],
          },
        ],
      },
    ],
  });
  const visibleBaseGroups = baseRegistry.groups
    .map((group) => ({
      ...group,
      categories: group.categories.filter(
        (category) =>
          unavailableWorkspaceSetting(category.id, workspaceGrants) === undefined
      ),
    }))
    .filter((group) => group.categories.length > 0);
  const workspaceScopedCategoryIds = new Set([
    "usage-billing",
    "models",
    "channels",
    "recommendations",
    "proactivity",
    "meeting",
    "browser",
    "labels",
    "condensed-workspace",
    "voice",
    "archived-tasks",
    "shared-tasks",
    "task-requests",
    "apps",
    "inbound-api",
    "devices",
    "tailscale",
  ]);
  const accountRegistry = isTeamWorkspace
    ? (() => {
        const all = visibleBaseGroups.flatMap((group) => group.categories);
        return createSettingsRegistry({
          groups: [
            {
              // Keep the base group ids so sidebar items like General and Channels do not
              // unmount mid-click when the workspace topic resolves after Settings opens.
              id: "preferences",
              label: m.settings_group_account_general(),
              categories: all.filter(
                (category) => !workspaceScopedCategoryIds.has(category.id)
              ),
            },
            // The member's own account comes first; the organization's pages follow it.
            ...(teamSettingsGroup ? [teamSettingsGroup] : []),
            {
              id: "work",
              label: m.settings_group_your_workspace(),
              categories: all.filter((category) =>
                workspaceScopedCategoryIds.has(category.id)
              ),
            },
          ],
        });
      })()
    : baseRegistry;
  // A guest account has no profile to edit: it can sign up or be discarded.
  const guestAccountItems: SettingsPanelItem[] = [
    {
      id: "account.guest-sign-up",
      title: m.guest_banner_sign_up(),
      description: m.settings_guest_sign_up_description(),
      control: {
        type: "custom",
        content: (
          <Button
            disabled={!auth.beginGuestSignUp}
            hierarchy="primary"
            isPending={guestSignUpPending}
            onPress={beginGuestSignUp}
            size="medium"
          >
            {m.guest_banner_sign_up()}
          </Button>
        ),
      },
    },
    {
      id: "account.guest-discard",
      title: m.settings_guest_discard(),
      description: m.settings_guest_discard_description(),
      control: {
        type: "custom",
        content: (
          <Button
            hierarchy="secondary-gray"
            onPress={() => setGuestDiscardOpen(true)}
            size="medium"
          >
            {m.settings_guest_discard()}
          </Button>
        ),
      },
    },
  ];
  const registry = guest
    ? createSettingsRegistry({
        groups: guestSettingsGroups(accountRegistry.groups, guestAccountItems),
      })
    : accountRegistry;

  const warmTopic = useWarmTopic();
  const prepareSettingsCategory = useCallback(
    (categoryId: string) => {
      if (categoryId === activeCategoryId) return;
      if (guest && !guestSettingsCategoryIds.has(categoryId)) return;
      if (unavailableWorkspaceSetting(categoryId, workspaceGrants) !== undefined)
        return;
      switch (categoryId) {
        case "profile":
          if (!guest) warmTopic({ topic: "profile" });
          return;
        case "usage-billing":
          if (recommendationPreference !== undefined) {
            warmTopic({ topic: "billing", prefer: recommendationPreference });
          }
          return;
        case "models":
          if (recommendationPreference !== undefined) {
            warmTopic({ topic: "models", prefer: recommendationPreference });
          }
          return;
        case "channels":
          if (personalChannels) warmTopic({ topic: "telegram" });
          return;
        case "recommendations":
          if (personalRecommendations && recommendationPreference !== undefined) {
            warmTopic({
              topic: "recommendations",
              workspace: recommendationPreference,
              timezone: deviceTimeZone(),
              locale: recommendationLocale,
            });
          }
          return;
        case "archived-tasks":
          if (activeWorkspaceId) {
            warmTopic({ topic: "archivedTasks", workspace: activeWorkspaceId });
          }
          return;
        case "shared-tasks":
          if (activeWorkspaceId && workspaceGrants.has("publicShares")) {
            warmTopic({ topic: "taskShares", workspace: activeWorkspaceId });
          }
          return;
        case "task-requests":
          if (recommendationPreference !== undefined) {
            warmTopic({ topic: "taskRequests", prefer: recommendationPreference });
          }
          return;
        case "apps":
          if (activeWorkspaceId) {
            warmTopic({ topic: "miniApps", workspace: activeWorkspaceId });
          }
          return;
        case "condensed-workspace":
          if (recommendationPreference !== undefined) {
            warmTopic({
              topic: "condensedWorkspace",
              prefer: recommendationPreference,
            });
          }
          return;
        case "inbound-api":
          if (recommendationPreference !== undefined) {
            warmTopic({ topic: "routerKeys", prefer: recommendationPreference });
          }
          return;
        case "voice":
          if (recommendationPreference !== undefined) {
            warmTopic({ topic: "voice", prefer: recommendationPreference });
          }
          return;
        case "tailscale":
          if (recommendationPreference !== undefined) {
            warmTopic({ topic: "tailnet", prefer: recommendationPreference });
          }
          return;
        case "privacy":
          if (!guest) warmTopic({ topic: "locationSharing" });
          return;
        default:
          if (isTeamSettingsCategory(categoryId) && activeWorkspaceId) {
            warmTopic({ topic: "teamAdmin", workspace: activeWorkspaceId });
          }
          return;
      }
    },
    [
      activeCategoryId,
      activeWorkspaceId,
      guest,
      personalChannels,
      personalRecommendations,
      recommendationLocale,
      recommendationPreference,
      warmTopic,
      workspaceGrants,
    ]
  );

  return (
    <>
      <SettingsDialog
        activeCategoryId={activeCategoryId}
        ariaLabel={m.settings_sections()}
        closeLabel={m.settings_close()}
        contentAriaLabel={m.shell_settings_content()}
        emptySearchDescription={m.settings_search_empty_description()}
        emptySearchTitle={m.settings_search_empty()}
        onActiveCategoryChange={setActiveCategoryId}
        onCategoryPrepare={prepareSettingsCategory}
        onClose={closeSettings}
        registry={registry}
        searchAriaLabel={m.settings_search()}
        searchPlaceholder={m.settings_search_placeholder()}
      >
        {commandPalette?.paletteElement}
      </SettingsDialog>
      {activeCategoryId === "proactivity" ? nativeProactivity.choiceDialog : null}
      {telegramReconnectOpen && activeCategoryId === "channels" ? (
        <Dialog
          isOpen
          isDismissable
          onOpenChange={setTelegramReconnectOpen}
          title={m.settings_telegram_replace_title()}
          description={m.settings_telegram_replace_description()}
          actions={[
            {
              label: m.settings_profile_cancel(),
              hierarchy: "secondary-gray",
              onPress: () => setTelegramReconnectOpen(false),
            },
            {
              label: m.settings_telegram_reconnect(),
              hierarchy: "primary",
              disabled: telegramPending || !telegramWorkspaceId,
              onPress: () => {
                setTelegramReconnectOpen(false);
                void connectTelegram();
              },
            },
          ]}
        />
      ) : null}
      {guestDiscardOpen && guest ? (
        <Dialog
          isOpen
          isDismissable
          onOpenChange={setGuestDiscardOpen}
          title={m.settings_guest_discard_confirm_title()}
          description={m.settings_guest_discard_confirm_description()}
          actions={[
            {
              label: m.settings_profile_cancel(),
              hierarchy: "secondary-gray",
              onPress: () => setGuestDiscardOpen(false),
            },
            {
              label: m.settings_guest_discard(),
              hierarchy: "destructive",
              onPress: () => {
                setGuestDiscardOpen(false);
                auth.signOut();
              },
            },
          ]}
        />
      ) : null}
      {keepAwakeApprovalDialogOpen ? (
        <Dialog
          isOpen
          isDismissable
          onOpenChange={(open) => {
            if (!open) cancelKeepAwakeApproval();
          }}
          title={m.settings_keep_awake_lid_closed_approval_title()}
          description={m.settings_keep_awake_lid_closed_approval_description()}
          actions={[
            {
              label: m.settings_profile_cancel(),
              hierarchy: "secondary-gray",
              onPress: cancelKeepAwakeApproval,
            },
            {
              label: m.settings_keep_awake_lid_closed_open_login_items(),
              hierarchy: "primary",
              onPress: () => {
                setKeepAwakeApprovalDialogOpen(false);
                void openLoginItemsSettings();
              },
            },
          ]}
        />
      ) : null}
      {changeEmailOpen && !guest ? (
        <EmailChangeDialog
          email={profile?.email ?? auth.userEmail}
          onClose={() => setChangeEmailOpen(false)}
        />
      ) : null}
      {deleteAccountOpen && !guest ? (
        <AccountDeletionDialog
          email={profile?.email ?? auth.userEmail}
          onClose={() => setDeleteAccountOpen(false)}
        />
      ) : null}
      {avatarCropFile ? (
        <AvatarCropDialog
          file={avatarCropFile}
          onCancel={() => setAvatarCropFile(undefined)}
          onConfirm={uploadAvatar}
        />
      ) : null}
      {instructionsOpen ? (
        <RouterInstructionsDialog
          instructions={instructions}
          onClose={() => setInstructionsOpen(false)}
        />
      ) : null}
      {nameDialogOpen ? (
        <Dialog
          actions={[
            {
              label: m.settings_profile_cancel(),
              hierarchy: "secondary-gray",
              onPress: closeNameDialog,
            },
            {
              label: m.settings_profile_save(),
              hierarchy: "primary",
              disabled: !normalizedName || nameInvalid || nameUnchanged,
              onPress: () => void saveName(),
            },
          ]}
          description={m.settings_profile_name_description()}
          input={{
            "aria-label": m.settings_profile_name(),
            autoFocus: true,
            ...(nameMessage
              ? { errorMessage: nameMessage }
              : nameInvalid
                ? { errorMessage: m.settings_profile_name_too_long() }
                : {}),
            maxLength: 65,
            onChange: (event) => {
              setName(event.target.value);
              setNameError(undefined);
            },
            value: name,
          }}
          isDismissable
          isOpen
          onOpenChange={(open) => {
            if (!open) closeNameDialog();
          }}
          title={m.settings_profile_name()}
          variant="input"
        />
      ) : null}
    </>
  );
}
