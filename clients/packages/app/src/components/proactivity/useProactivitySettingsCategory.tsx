import { formatDate, formatList, formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS } from "@comma/native-bridge";
import { Dialog } from "@comma/ui/components/dialog";
import { HelpCircleIcon } from "@comma/ui/components/icons";
import {
  LocalCliRuntimeIcon,
  localCliRuntimeName,
  shortFolder,
} from "@comma/ui/components/proactivity";
import {
  ProactiveFileCardPreview,
  type ProactiveFileCardPreviewAnchor,
  type ProactiveFileCardPreviewKind,
  type SettingsCategoryDefinition,
} from "@comma/ui/components/settings";
import {
  SettingsAddButton,
  type SettingsPanelItem,
  type SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { useCallback, useInsertionEffect, useRef, useState } from "react";
import {
  mutedAppsByReturn,
  verifiedPasteApps,
  withDocFolder,
  withExcludedApp,
  withExcludedWindow,
  withoutExcludedApp,
  withoutExcludedWindow,
  withSensor,
} from "./proactivitySettingsModel";
import {
  type LocalCliSettings,
  type ProactivityRuntimeSnapshot,
  type ProactivitySettingsValue,
  type ReadyDraft,
} from "./proactivitySettingsTypes";

export interface ProactivitySettingsCategoryParams {
  /** The saved choices; undefined while they load, and every control waits. */
  value: ProactivitySettingsValue | undefined;
  /** What the sensor reports; undefined on the web and before its first report. */
  runtime: ProactivityRuntimeSnapshot | undefined;
  /** This is Comma for Mac, where the sensor runs. Elsewhere the page only explains. */
  supported: boolean;
  /** A save is in flight: the controls wait for it. */
  pending?: boolean;
  /** Loading or saving failed: the first row says so. */
  failure?: "load" | "save";
  /** Saves a change. It always gets the whole next value. */
  onChange: (next: ProactivitySettingsValue) => void | Promise<void>;
  /** Names of the apps this Mac knows, by bundle id, for the excluded apps. */
  appNames?: Readonly<Record<string, string>>;
  onPickDocFolder?: () => Promise<{ path: string } | null>;
  /** Opens the macOS app picker: the chosen app, or null when cancelled. Without it there is no Add app. */
  onPickApp?: () => Promise<{ bundleId: string; appName: string } | null>;
  /** Ends an app's mute now. Without it, a muted app waits out its mute. */
  onUnmuteApp?: (bundleId: string) => void | Promise<void>;
  /** Asks macOS for Accessibility, as Comma Computer Use does. */
  onRequestAccessibility?: () => void;
  onOpenFilesSettings?: () => void;
  /**
   * Shows the sample suggestion once on the desktop, over the preview's own
   * message box (`anchor`, in screen points). Without it the preview has no such button.
   */
  onPreviewOnDesktop?: (
    kind: ProactiveFileCardPreviewKind,
    anchor?: ProactiveFileCardPreviewAnchor
  ) => void;
  /** Pauses or resumes suggestions without changing any setting. Without it there is no Pause. */
  onSetPaused?: (paused: boolean) => void | Promise<void>;
  /**
   * Coding tools on this Mac: off until turned on, each only offered in the confirmation
   * before a Task runs here. Without it (the web, or before Main reports them) the
   * section explains and its switches wait.
   */
  localCli?: LocalCliSettings;
  /**
   * Drafts made in the background and still in memory (`proactivity.listDrafts`): the way
   * back to one whose row left. None: the section takes no room.
   */
  readyDrafts?: readonly ReadyDraft[];
  /** Opens a ready draft's preview. */
  onOpenDraft?: (draftId: string) => void;
  /** Opens Settings → Devices so the person can turn coding tools on or off for this Mac. */
  onOpenDevices?: () => void;
}

/** The latest of a value, for a callback that runs after the render that made it. */
function useLatest<T>(value: T) {
  const latest = useRef(value);
  useInsertionEffect(() => {
    latest.current = value;
  });
  return latest;
}

/** Each entry once, in order: a stored duplicate would repeat a row's id. */
const unique = <T,>(entries: readonly T[], key: (entry: T) => string) => {
  const seen = new Set<string>();
  return entries.filter((entry) => {
    const id = key(entry);
    if (seen.has(id)) return false;
    seen.add(id);
    return true;
  });
};

/**
 * Settings › Proactive suggestions: the desktop suggestion that offers a file
 * beside the message box being typed in, a pause, what it may read and send,
 * and the apps and windows it leaves alone.
 */
export function useProactivitySettingsCategory(
  params: ProactivitySettingsCategoryParams
): SettingsCategoryDefinition {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const latest = useLatest(params);
  const [picking, setPicking] = useState(false);
  // An app picked here shows its name before Main's names include it.
  const [pickedNames, setPickedNames] = useState<Readonly<Record<string, string>>>({});
  // The Add window dialog's text while the dialog is open.
  const [windowDraft, setWindowDraft] = useState<string>();
  // A pause or resume on its way to Main.
  const [pausing, setPausing] = useState(false);

  const { value, runtime, supported, pending = false, failure, appNames = {} } = params;
  const locked = value === undefined || pending || !supported;
  const sensorOn = value?.sensorEnabled === true;

  // A change starts from the value as it is when the change is made, so an
  // answer from the app picker does not undo a save made while it was open.
  const change = useCallback(
    (next: (current: ProactivitySettingsValue) => ProactivitySettingsValue) => {
      const current = latest.current.value;
      if (!current) return;
      const updated = next(current);
      if (updated !== current) void latest.current.onChange(updated);
    },
    [latest]
  );

  const addApp = useCallback(() => {
    const pick = latest.current.onPickApp;
    if (!pick) return;
    setPicking(true);
    void pick()
      .then((app) => {
        if (!app) return;
        setPickedNames((names) => ({ ...names, [app.bundleId]: app.appName }));
        change((current) => withExcludedApp(current, app.bundleId));
      })
      // A picker that fails leaves the list as it was, as a cancelled one does.
      .catch(() => undefined)
      .finally(() => setPicking(false));
  }, [change, latest]);

  const openWindowDialog = useCallback(() => setWindowDraft(""), []);
  const closeWindowDialog = () => setWindowDraft(undefined);
  const addWindow = () => {
    if (!windowDraft?.trim()) return;
    change((current) => withExcludedWindow(current, windowDraft));
    setWindowDraft(undefined);
  };

  const tryOnDesktop = useCallback(
    (kind: ProactiveFileCardPreviewKind, anchor?: ProactiveFileCardPreviewAnchor) =>
      latest.current.onPreviewOnDesktop?.(kind, anchor),
    [latest]
  );

  const setPaused = useCallback(
    (paused: boolean) => {
      const set = latest.current.onSetPaused;
      if (!set) return;
      setPausing(true);
      void Promise.resolve()
        .then(() => set(paused))
        // A pause that fails leaves things as they were; the row shows what Main reports.
        .catch(() => undefined)
        .finally(() => setPausing(false));
    },
    [latest]
  );

  const statusOf = (
    status: ProactivityRuntimeSnapshot["sensorStatus"]
  ): SettingsPanelItem["status"] => {
    switch (status) {
      case "starting":
        return {
          label: m.settings_proactivity_status_starting(),
          color: "gray",
          loading: true,
        };
      case "permission_required":
        return {
          label: m.settings_proactivity_status_needs_accessibility(),
          color: "warning",
        };
      case "paused_screen_share":
        return { label: m.settings_proactivity_status_paused(), color: "gray" };
      case "error":
        return { label: m.settings_proactivity_status_failed(), color: "error" };
      case "off":
      case "running":
        return undefined;
    }
  };
  const paused = runtime?.pausedByUser === true;
  // Only a state the reader should notice gets a badge: the switch already says on or off.
  const sensorStatus =
    sensorOn && runtime
      ? paused
        ? {
            label: m.settings_proactivity_status_paused_by_you(),
            color: "gray" as const,
          }
        : statusOf(runtime.sensorStatus)
      : undefined;

  const figure = (count: number) => formatNumber(count, locale);
  const pasteApps = verifiedPasteApps(runtime);

  const filesSection: SettingsPanelSection = {
    id: "proactivity.files",
    title: m.settings_proactivity_files(),
    // Under the card: today's share of the daily suggestions.
    ...(supported && runtime
      ? {
          description: m.settings_proactivity_today({
            limit: figure(runtime.todayStats.dailyShowLimit),
            shown: figure(runtime.todayStats.shownCount),
          }),
        }
      : {}),
    items: [
      {
        id: "proactivity.files.sensor",
        title: m.settings_proactivity_sensor(),
        description:
          failure === "load"
            ? m.settings_proactivity_load_failed()
            : failure === "save"
              ? m.settings_proactivity_save_failed()
              : supported
                ? m.settings_proactivity_sensor_description()
                : m.settings_proactivity_sensor_unsupported(),
        ...(sensorStatus ? { status: sensorStatus } : {}),
        control: {
          type: "toggle",
          checked: sensorOn,
          disabled: locked,
          onChange: (event) =>
            change((current) => withSensor(current, event.target.checked)),
        },
        content: (
          <ProactiveFileCardPreview
            inactive={!sensorOn}
            labels={{
              kind: m.settings_proactivity_preview_kind(),
              file: m.settings_proactivity_preview_file(),
              image: m.settings_proactivity_preview_image(),
              attach: m.settings_proactivity_preview_attach(),
              tryOnDesktop: m.settings_proactivity_preview_try(),
              fileName: m.settings_proactivity_preview_file_name(),
              fileReason: m.settings_proactivity_preview_file_reason(),
              imageName: m.settings_proactivity_preview_image_name(),
              imageReason: m.settings_proactivity_preview_image_reason(),
              fileAsk: m.settings_proactivity_preview_file_ask(),
              imageAsk: m.settings_proactivity_preview_image_ask(),
              reply: m.settings_proactivity_preview_reply(),
              followUp: m.settings_proactivity_preview_follow_up(),
              fileDraft: m.settings_proactivity_preview_file_draft(),
              imageDraft: m.settings_proactivity_preview_image_draft(),
            }}
            {...(params.onPreviewOnDesktop ? { onTryOnDesktop: tryOnDesktop } : {})}
          />
        ),
      },
      // One press stops every suggestion, and the next brings them back,
      // with every setting as it was. Only while suggestions are on.
      ...(sensorOn && supported && params.onSetPaused
        ? [
            {
              id: "proactivity.files.pause",
              title: paused
                ? m.settings_proactivity_paused()
                : m.settings_proactivity_pause(),
              description: paused
                ? m.settings_proactivity_paused_description()
                : m.settings_proactivity_pause_description(),
              control: {
                type: "button",
                label: paused
                  ? m.settings_proactivity_resume()
                  : m.settings_proactivity_pause_button(),
                disabled: locked || pausing || !runtime,
                onPress: () => setPaused(!paused),
              },
            } satisfies SettingsPanelItem,
          ]
        : []),
      {
        id: "proactivity.files.local",
        title: m.settings_proactivity_local(),
        description: m.settings_proactivity_local_description(),
        control: {
          type: "toggle",
          checked: value?.fileLocalMatchEnabled ?? false,
          disabled: locked || !sensorOn,
          onChange: (event) =>
            change((current) => ({
              ...current,
              fileLocalMatchEnabled: event.target.checked,
            })),
        },
      },
      {
        id: "proactivity.files.cloud",
        title: m.settings_proactivity_cloud(),
        description: m.settings_proactivity_cloud_description(),
        control: {
          type: "toggle",
          checked: value?.fileCloudRankEnabled ?? false,
          disabled: locked || !sensorOn,
          onChange: (event) =>
            change((current) => ({
              ...current,
              fileCloudRankEnabled: event.target.checked,
            })),
        },
      },
      {
        id: "proactivity.files.attach",
        title: m.settings_proactivity_attach(),
        description: pasteApps.length
          ? m.settings_proactivity_attach_apps({
              apps: formatList(pasteApps, locale, { type: "conjunction" }),
            })
          : m.settings_proactivity_attach_none(),
      },
      {
        id: "proactivity.files.screen-sharing",
        title: m.settings_proactivity_screen_sharing(),
        description: m.settings_proactivity_screen_sharing_description(),
      },
    ],
  };

  // As on Settings › Permissions, a granted row shows a badge and a missing
  // grant shows the button that asks for it; only without that button does
  // the row say the grant is missing.
  const accessibility: Partial<SettingsPanelItem> = !runtime
    ? {}
    : runtime.accessibilityGranted
      ? { status: { label: m.settings_permission_granted(), color: "success" } }
      : params.onRequestAccessibility
        ? {
            control: {
              type: "button",
              label: m.settings_proactivity_allow(),
              disabled: locked,
              onPress: () => latest.current.onRequestAccessibility?.(),
            },
          }
        : { status: { label: m.settings_proactivity_not_allowed(), color: "warning" } };

  const permissionsSection: SettingsPanelSection = {
    id: "proactivity.permissions",
    title: m.settings_proactivity_permissions(),
    items: [
      {
        id: "proactivity.permissions.accessibility",
        title: m.settings_proactivity_accessibility(),
        description: m.settings_proactivity_accessibility_description(),
        ...accessibility,
      },
      {
        id: "proactivity.permissions.files",
        title: m.settings_proactivity_files_folders(),
        description: m.settings_proactivity_files_folders_description(),
        ...(params.onOpenFilesSettings && {
          control: {
            type: "button" as const,
            label: m.settings_permission_open_settings(),
            onPress: () => latest.current.onOpenFilesSettings?.(),
          },
        }),
      },
      {
        id: "proactivity.permissions.recent-files",
        title: m.settings_proactivity_recent_files(),
        description: m.settings_proactivity_recent_files_description(),
        status: { label: m.settings_proactivity_not_needed(), color: "gray" },
      },
      {
        id: "proactivity.permissions.screen",
        title: m.settings_proactivity_screen(),
        description: m.settings_proactivity_screen_description(),
        status: { label: m.settings_proactivity_not_needed(), color: "gray" },
      },
    ],
  };

  const removable = (
    id: string,
    title: string,
    remove: (current: ProactivitySettingsValue) => ProactivitySettingsValue
  ): SettingsPanelItem => ({
    id,
    title,
    density: "compact",
    control: {
      type: "button",
      tone: "quiet",
      label: m.settings_proactivity_remove(),
      ariaLabel: m.settings_proactivity_remove_named({ name: title }),
      disabled: locked,
      onPress: () => change(remove),
    },
  });

  const folders = unique(value?.authorizedDocRoots ?? [], (path) => path);
  const docFolders: SettingsPanelSection = {
    id: "proactivity.doc-folders",
    title: m.settings_proactivity_doc_folders(),
    description: m.settings_proactivity_doc_folders_description(),
    titleAction: (
      <SettingsAddButton
        disabled={
          locked ||
          picking ||
          !params.onPickDocFolder ||
          folders.length >= PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS
        }
        label={m.settings_proactivity_add_doc_folder()}
        onPress={() => {
          setPicking(true);
          void latest.current
            .onPickDocFolder?.()
            .then((folder) => {
              if (folder && latest.current.supported && !latest.current.pending)
                change((current) => withDocFolder(current, folder.path));
            })
            .catch(() => undefined)
            .finally(() => setPicking(false));
        }}
      />
    ),
    items: folders.length
      ? folders.map((folder, index) =>
          removable(
            `proactivity.doc-folders.${index}`,
            shortFolder(folder),
            (current) => ({
              ...current,
              authorizedDocRoots: current.authorizedDocRoots.filter(
                (root) => root !== folder
              ),
            })
          )
        )
      : [
          {
            id: "proactivity.doc-folders.none",
            density: "compact",
            title: m.settings_proactivity_doc_folders_none(),
          },
        ],
  };

  const excludedApps = unique(value?.blockedAppBundleIds ?? [], (id) => id);
  const appsSection: SettingsPanelSection = {
    id: "proactivity.excluded-apps",
    title: m.settings_proactivity_excluded_apps(),
    description: m.settings_proactivity_excluded_apps_always(),
    ...(params.onPickApp
      ? {
          titleAction: (
            <SettingsAddButton
              disabled={locked || picking}
              label={m.settings_proactivity_add_app()}
              onPress={addApp}
            />
          ),
        }
      : {}),
    items: excludedApps.length
      ? excludedApps.map((bundleId) =>
          removable(
            `proactivity.excluded-apps.${bundleId}`,
            appNames[bundleId] ?? pickedNames[bundleId] ?? bundleId,
            (current) => withoutExcludedApp(current, bundleId)
          )
        )
      : [
          {
            id: "proactivity.excluded-apps.none",
            density: "compact",
            title: m.settings_proactivity_excluded_apps_none(),
          },
        ],
  };

  const excludedWindows = unique(
    value?.blockedWindowPatterns ?? [],
    (pattern) => pattern
  );
  const windowsSection: SettingsPanelSection = {
    id: "proactivity.excluded-windows",
    title: m.settings_proactivity_excluded_windows(),
    description: m.settings_proactivity_excluded_windows_always(),
    titleAction: (
      <SettingsAddButton
        disabled={locked}
        label={m.settings_proactivity_add_window()}
        onPress={openWindowDialog}
      />
    ),
    items: excludedWindows.length
      ? excludedWindows.map((pattern) =>
          removable(`proactivity.excluded-windows.${pattern}`, pattern, (current) =>
            withoutExcludedWindow(current, pattern)
          )
        )
      : [
          {
            id: "proactivity.excluded-windows.none",
            density: "compact",
            title: m.settings_proactivity_excluded_windows_none(),
          },
        ],
  };

  const muted = unique(mutedAppsByReturn(runtime), (app) => app.bundleId);
  const mutedSection: SettingsPanelSection = {
    id: "proactivity.muted-apps",
    title: m.settings_proactivity_muted_apps(),
    description: m.settings_proactivity_muted_apps_rule(),
    items: muted.length
      ? muted.map(
          (app): SettingsPanelItem => ({
            id: `proactivity.muted-apps.${app.bundleId}`,
            title: app.appName,
            description: m.settings_proactivity_muted_until({
              date: formatDate(app.mutedUntilMs, locale, {
                month: "short",
                day: "numeric",
              }),
            }),
            density: "compact",
            ...(params.onUnmuteApp
              ? {
                  control: {
                    type: "button",
                    tone: "quiet",
                    label: m.settings_proactivity_unmute(),
                    ariaLabel: m.settings_proactivity_unmute_named({
                      name: app.appName,
                    }),
                    disabled: locked,
                    onPress: () => void latest.current.onUnmuteApp?.(app.bundleId),
                  },
                }
              : {}),
          })
        )
      : [
          {
            id: "proactivity.muted-apps.none",
            density: "compact",
            title: m.settings_proactivity_muted_apps_none(),
          },
        ],
  };

  // Default tool and working folder for Tasks run on this Mac. Individual tool switches
  // live under Settings → Devices → This Mac (`DeviceLocalCliSection`).
  const localCli = params.localCli;
  const offered = Array.from(
    new Set(
      (localCli?.preferences ?? [])
        .filter((preference) => preference.enabled && preference.available !== false)
        .map((preference) => preference.runtime)
    )
  );
  const choice = localCli?.choice;
  const choiceLoaded = choice !== undefined;
  const current =
    choice && offered.includes(choice.runtime) ? choice.runtime : undefined;
  const ASK_NEXT_RUN = "__ask_next_run__";
  const dropdownItems = choiceLoaded
    ? [
        ...offered.map((tool) => ({
          id: tool,
          label: localCliRuntimeName(tool),
          leading: <LocalCliRuntimeIcon runtime={tool} />,
        })),
        {
          id: ASK_NEXT_RUN,
          label: m.settings_proactivity_local_cli_default_ask(),
          leading: <HelpCircleIcon className="size-4 shrink-0 text-tertiary" />,
          ...(offered.length > 0 ? { separatorBefore: true } : {}),
        },
      ]
    : [];
  const selectedTool = !choiceLoaded ? "" : (current ?? "");
  const dropdownDisabled = !choiceLoaded;
  const dropdownPlaceholder = !choiceLoaded
    ? localCli?.failure === "load"
      ? m.settings_proactivity_local_cli_default_unavailable()
      : m.common_loading()
    : m.settings_proactivity_local_cli_default_ask();
  const choiceDescription = !choiceLoaded
    ? localCli?.failure === "load"
      ? m.settings_proactivity_local_cli_load_failed()
      : m.common_loading()
    : current
      ? undefined
      : choice
        ? m.settings_proactivity_local_cli_default_off({
            runtime: localCliRuntimeName(choice.runtime),
          })
        : m.settings_proactivity_local_cli_choice_none();
  const choiceItems: SettingsPanelItem[] =
    supported && localCli
      ? [
          {
            id: "proactivity.local-cli.choice",
            title: m.settings_proactivity_local_cli_default(),
            ...(choiceDescription ? { description: choiceDescription } : {}),
            ...(localCli.forgetFailed
              ? { errorMessage: m.settings_proactivity_local_cli_save_failed() }
              : {}),
            control: {
              type: "dropdown",
              ariaLabel: m.settings_proactivity_local_cli_default(),
              items: dropdownItems,
              value: selectedTool,
              placeholder: dropdownPlaceholder,
              disabled: dropdownDisabled,
              onChange: (id) => {
                if (id === ASK_NEXT_RUN) {
                  localCli.onClearChoice?.();
                } else if (id !== current) {
                  localCli.onChooseTool?.(id);
                }
              },
            },
          } satisfies SettingsPanelItem,
          ...(current && choice
            ? [
                {
                  id: "proactivity.local-cli.folder",
                  title: m.settings_proactivity_local_cli_folder(),
                  description: shortFolder(choice.targetDir),
                  ...(localCli.onChangeChoice
                    ? {
                        control: {
                          type: "button",
                          tone: "quiet",
                          label: m.settings_proactivity_local_cli_choice_change(),
                          ariaLabel: m.settings_proactivity_local_cli_folder_change(),
                          onPress: localCli.onChangeChoice,
                        },
                      }
                    : {}),
                } satisfies SettingsPanelItem,
              ]
            : []),
          {
            id: "proactivity.local-cli.manage",
            title: m.settings_proactivity_local_cli_manage_title(),
            description: m.settings_proactivity_local_cli_manage_description(),
            ...(params.onOpenDevices
              ? {
                  control: {
                    type: "button",
                    tone: "quiet",
                    label: m.settings_proactivity_local_cli_manage_action(),
                    onPress: params.onOpenDevices,
                  },
                }
              : {}),
          } satisfies SettingsPanelItem,
        ]
      : [];

  const localCliSection: SettingsPanelSection[] =
    choiceItems.length > 0
      ? [
          {
            id: "proactivity.local-cli",
            title: m.settings_proactivity_local_cli(),
            items: choiceItems,
          },
        ]
      : [];

  // Drafts still in memory whose rows may have left: each opens again from here. Only
  // while there are some.
  const readyDrafts = params.readyDrafts ?? [];
  const draftsSection: SettingsPanelSection[] =
    readyDrafts.length > 0 && params.onOpenDraft
      ? [
          {
            id: "proactivity.ready-drafts",
            title: m.settings_proactivity_ready_drafts(),
            description: m.settings_proactivity_ready_drafts_description(),
            items: readyDrafts.map(
              (draft): SettingsPanelItem => ({
                id: `proactivity.ready-drafts.${draft.draftId}`,
                title: draft.title,
                description: m.settings_proactivity_ready_draft_expires({
                  time: formatDate(draft.expiresAtMs, locale, {
                    hour: "numeric",
                    minute: "2-digit",
                  }),
                }),
                control: {
                  type: "button",
                  tone: "quiet",
                  label: m.settings_proactivity_ready_draft_open(),
                  ariaLabel: `${m.settings_proactivity_ready_draft_open()} ${draft.title}`,
                  onPress: () => params.onOpenDraft?.(draft.draftId),
                },
              })
            ),
          },
        ]
      : [];

  const overlay =
    windowDraft === undefined ? undefined : (
      <Dialog
        actions={[
          {
            label: m.settings_profile_cancel(),
            hierarchy: "secondary-gray",
            onPress: closeWindowDialog,
          },
          {
            label: m.settings_proactivity_window_add(),
            hierarchy: "primary",
            disabled: locked || !windowDraft.trim(),
            onPress: addWindow,
          },
        ]}
        input={{
          autoFocus: true,
          label: m.settings_proactivity_window_field(),
          onChange: (event) => setWindowDraft(event.target.value),
          placeholder: m.settings_proactivity_window_placeholder(),
          value: windowDraft,
        }}
        isDismissable
        isOpen
        onOpenChange={(open) => {
          if (!open) closeWindowDialog();
        }}
        title={m.settings_proactivity_window_title()}
        variant="input"
      />
    );

  return {
    id: "proactivity",
    icon: "proactivity",
    label: m.settings_proactivity(),
    description: m.settings_proactivity_description(),
    keywords: [
      "proactive",
      "suggestion",
      "file",
      "attach",
      "drag",
      "screenshot",
      "download",
      "privacy",
      "pause",
      "主动",
      "建议",
      "文件",
      "附件",
      "截图",
      "隐私",
      "暂停",
      "claude",
      "codex",
      "cursor",
      "deepseek",
      "antigravity",
      "agy",
      "cli",
      "本机",
      "编码工具",
    ],
    // Every row here says what Comma reads, keeps or sends: its description shows whole, however
    // long it is in a language or at a width.
    sections: [
      ...draftsSection,
      filesSection,
      ...localCliSection,
      permissionsSection,
      ...(supported ? [docFolders] : []),
      appsSection,
      windowsSection,
      mutedSection,
    ].map((section) => ({
      ...section,
      items: section.items.map((item) => ({ ...item, wholeDescription: true })),
    })),
    ...(overlay ? { overlay } : {}),
  };
}
