import {
  coreErrorMessage,
  refusalMessage,
  requestFailure,
  type RequestFailure,
} from "@comma/core/request-failure";
import {
  STATION_RUNTIME_NAMES,
  STATION_RUNTIME_VENDORS,
  stationRunEfforts,
} from "@comma/core/chat";
import type {
  CloudTaskModel,
  CodingRepo,
  PluginStation,
  SandboxTaskRun,
  StationProfile,
  TaskRequestRun,
  TaskRequestTarget,
  TaskModelSelection,
} from "@comma/core/contract";
import { CODING_START_TEXT_MAX, SANDBOX_TASK_RUNTIMES } from "@comma/core/contract";
import { composeMessageWithAttachments } from "@comma/core/chat";
import { type FileSource, useCall, useTopic } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  Dialog,
  DialogPanel,
  DialogShortcutIcon,
  dialogComposerCard,
  dialogComposerShell,
} from "@comma/ui/components/dialog";
import { Button, CloseButton } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import type { DropdownItem } from "@comma/ui/components/dropdown";
import {
  BranchIcon,
  CheckIcon,
  ChevronDownSmallIcon,
  ChevronRightSmallIcon,
  ExclamationTriangleIcon,
  CloudIcon,
  CodeIcon,
  LoadingCircleIcon,
  MacbookIcon,
  BubblesIcon,
  ListChecksIcon,
  MoreHorizontalIcon,
  PaperclipIcon,
  PlusIcon,
  NoteTextIcon,
} from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuTrigger,
  SubmenuTrigger,
  menuSectionHeaderClasses,
  menuSelectionRowHeight,
} from "@comma/ui/components/menu";
import { motionDuration, spacing } from "@comma/ui/tokens";
import { ModelVendorIcon } from "@comma/ui/components/model-icons/ModelVendorIcon";
import { StillfailProviderLogo } from "@comma/ui/components/provider-brand-logos";
import { toast } from "@comma/ui/components/toast";
import { Tooltip, TooltipBubble } from "@comma/ui/components/tooltip";
import { cx, isImeKeyEvent } from "@comma/ui/components/utils";
import { useRouter } from "@tanstack/react-router";
import {
  useCallback,
  useEffect,
  useEffectEvent,
  useId,
  useMemo,
  useRef,
  useState,
  type Key,
  type KeyboardEvent as ReactKeyboardEvent,
  type ReactNode,
} from "react";
import {
  Button as AriaButton,
  DialogTrigger,
  Header,
  ListLayout,
  MenuSection,
  Popover,
  Tooltip as AriaTooltip,
  TooltipTriggerStateContext,
  Virtualizer,
} from "react-aria-components";
import type { AiInputAttachment } from "@comma/ui/components/ai-input";
import { AiInputAttachmentRow } from "@comma/ui/components/ai-input/attachments/AiInputAttachmentRow";
import { AiInputImagePreview } from "@comma/ui/components/ai-input/attachments/AiInputImagePreview";
import { AiInputVideoPreview } from "@comma/ui/components/ai-input/attachments/AiInputVideoPreview";
import { useAttachmentPreview } from "@comma/ui/components/ai-input/attachments/useAttachmentPreview";
import { AiInputDropOverlay } from "@comma/ui/components/ai-input/files/AiInputDropOverlay";
import { useFileDrop } from "@comma/ui/components/ai-input/files/useFileDrop";
import { useFilePaste } from "@comma/ui/components/ai-input/files/useFilePaste";
import { taskToolbarIconButtonClassName } from "@comma/ui/components/task-workspace";
import { nativePlatformClipboard } from "../../../nativePlatformActions";
import {
  attachmentMeta,
  useFileIntake,
  useUploadFailureToast,
} from "../../chat/composer/fileIntake";
import { openTaskTarget } from "../openTaskTarget";
import {
  readNewTaskChoice,
  updateNewTaskChoice,
  useNewTaskChoice,
  type NewTaskChoice,
} from "./newTaskChoice";
import { CodingRepoPicker, codingRepoKey as repoKey } from "./CodingRepoPicker";
import { useTaskAttachments } from "./useTaskAttachments";
import { RequestPersonAvatar } from "../RequestPersonAvatar";
import { useAvatarUrl } from "../../useProfileAvatarUrl";
import { useWorkspaceCapabilityInScope, usePeopleEnabled } from "../../activeWorkspace";
import { startFailure } from "../../people/startFailure";
import { useCommaSettingsOverlay } from "../../settingsOverlay";
import { useOptionalCommaClientSettingsOwner } from "../../commaClientSettings";
import { useCommaConnectorState } from "../../useCommaConnectorScope";
import { AgentCard, AgentCardFoot } from "../../chat/agent-card/AgentCard";
import { deviceShortId } from "../../devices/deviceShortId";
import { AddComputerDialog } from "../../devices/AddComputerDialog";
import { SelectField, SelectFieldTrigger } from "./SelectField";
import { swarmRequestFailure } from "./swarmRequestFailure";
import {
  taskCreateBillingFailure,
  taskRequestAcceptBillingFailure,
} from "../../billing/billingError";

/** A Task request the window shows as a card: its id, a title for the card, who sent it, and the words it opens with. */
export interface TaskRequestCard {
  id: string;
  title: string;
  /** The sender, shown above the words: their avatar and name. */
  sender?: ReactNode;
  content: string;
}

/** Inline Agent request card mode: renders inside `AgentCard` in a chat thread and reports the created target back. */
export interface AgentTaskCreateCardOptions {
  titleId: string;
  /** The Agent request the card answers: with its choices remembered, the card makes the Task for it once. */
  requestId: string;
  onCancel: () => void;
  cancelling?: boolean | undefined;
  cancelError?: string | undefined;
  onCompleted: (result: {
    kind: "task" | "request" | "together";
    conversationId?: string | undefined;
    groupId?: string | undefined;
    requestId?: string | undefined;
    targetLabel?: string | undefined;
    modelLabel?: string | undefined;
  }) => Promise<void>;
}

/**
 * The `/new-task` requests whose remembered choices this app has already made a Task for: each is made once, whatever
 * renders its card again (StrictMode, a remount). One entry per such request in this run of the app.
 */
const autoCreatedRequests = new Set<string>();

/** A choice of what to run: a profile of the machine's station, and one of its models (null: the profile's own). */
type Run = { profile: StationProfile; model: string | null };

/** Comma's cloud, among the machines: Salix runs the Task, as the Router's Tasks run. */
const SALIX = "salix";
/** Menu row prefix for a connected computer without a ready Station: opens Devices settings to install/update it. */
const INSTALL_STATION_PREFIX = "install-station:";
/** Menu row for adding a new computer/device directly from the New Task composer. */
/** A Team Workspace's cloud Task on a connected computer that has no station: its Connector device id follows. */
const WORK_DEVICE_PREFIX = "work-device:";
/** Menu row under Your devices that opens Add device over the window: an action, never a place chosen or kept. */
const ADD_COMPUTER = "add-computer";

/**
 * A cloud sandbox of the Task's own, among the machines: a coding session, with a GitHub repository checked out
 * (`coding.start`). It runs Codex or Claude Code on one of the workspace's subscriptions, which it is lent alone: the
 * runtime's own default model, or one the catalog says that subscription serves.
 */
export const SANDBOX = "sandbox";
/** A choice remembered from when the picker offered a plain sandbox: it comes back as Comma's cloud. */
const RETIRED_PLAIN_SANDBOX = "plain_sandbox";
const defaultSandboxRuns: SandboxTaskRun[] = SANDBOX_TASK_RUNTIMES.map((runtime) => ({
  runtime,
}));
/** A cloud model's key in the model menu: Comma's built-in one, or a catalog model by its id. */
const BUILTIN_MODEL_KEY = "builtin";
/** Encodes an optional reasoning effort onto a model menu item's key (`<base>\n<effort>`). */
const EFFORT_ID_SEPARATOR = "\n";
const withEffortId = (baseId: string, effort?: string) =>
  effort ? `${baseId}${EFFORT_ID_SEPARATOR}${effort}` : baseId;
function splitEffortId(id: string): { baseId: string; effort: string | undefined } {
  const at = id.lastIndexOf(EFFORT_ID_SEPARATOR);
  if (at < 0) return { baseId: id, effort: undefined };
  return {
    baseId: id.slice(0, at),
    effort: id.slice(at + 1) || undefined,
  };
}
const cloudModelKey = (model: { id: string | null }) =>
  model.id === null ? BUILTIN_MODEL_KEY : `model:${model.id}`;
/** Whether `model` is the workspace's own choice for cloud Tasks (not merely the first in the list). */
const isCloudWorkspaceDefault = (
  model: CloudTaskModel,
  selection: TaskModelSelection | undefined
) =>
  selection?.kind === "builtin"
    ? model.id === null
    : selection?.kind === "catalog" && model.id === selection.model;
const sandboxRunKey = (run: SandboxTaskRun) =>
  `${run.runtime}\t${run.accountId ?? ""}\t${run.model ?? ""}`;

/** Whose models each runtime runs, for their mark. */
const VENDORS: Record<string, string> = STATION_RUNTIME_VENDORS;

/** Prefix for a Monoid (`stillfail`) workspace in the machine picker, distinct from Comma station ids. */
const STILLFAIL_PREFIX = "stillfail:";
/** A station of a Monoid workspace follows its workspace's key after a tab: `stillfail:<device>\t<station>`. */
const STILLFAIL_STATION_SEPARATOR = "\t";
const stillfailMachineKey = (deviceId: string, stationId?: string) =>
  stationId
    ? `${STILLFAIL_PREFIX}${deviceId}${STILLFAIL_STATION_SEPARATOR}${stationId}`
    : `${STILLFAIL_PREFIX}${deviceId}`;
/** The Monoid workspace (its device) and the station a machine key names; undefined for any other machine. */
function stillfailMachineOf(
  key: string | undefined
): { deviceId: string; stationId: string | undefined } | undefined {
  if (!key?.startsWith(STILLFAIL_PREFIX)) return undefined;
  const rest = key.slice(STILLFAIL_PREFIX.length);
  const at = rest.indexOf(STILLFAIL_STATION_SEPARATOR);
  return at < 0
    ? { deviceId: rest, stationId: undefined }
    : { deviceId: rest.slice(0, at), stationId: rest.slice(at + 1) || undefined };
}
type StillfailStationChoice = { id: string; name: string };
/**
 * The stations of a Monoid workspace a Task can be sent to, the one Comma reaches it through first: only for a
 * workspace online with more than one station. Null where it is chosen as a whole (one station, none said, or not
 * reached now).
 */
function stillfailStationChoices(
  station: PluginStation
): readonly StillfailStationChoice[] | null {
  const all = station.stations;
  if (!station.connected || !station.connectedAt || !all || all.length < 2) return null;
  const home = all.find((s) => s.name === station.station);
  return home ? [home, ...all.filter((s) => s !== home)] : all;
}
const STILLFAIL_DEFAULT_MODEL = "workspace_default";
type StillfailRun = { provider: string | null; model: string | null };
const stillfailRunKey = (run: StillfailRun) =>
  run.provider === null
    ? STILLFAIL_DEFAULT_MODEL
    : `${run.provider}\t${run.model ?? ""}`;

/**
 * What a Monoid workspace can run a Task with: each runtime and model its station reports, the first chosen. Only a
 * station that reports none offers Monoid's own default, which leaves the choice to the workspace.
 */
function stillfailRunsOf(station: PluginStation | undefined): StillfailRun[] {
  const runs: StillfailRun[] = [];
  for (const [provider, models] of Object.entries(station?.taskModels ?? {})) {
    if (models.length === 0) {
      runs.push({ provider, model: null });
    } else {
      for (const model of models) runs.push({ provider, model });
    }
  }
  return runs.length > 0 ? runs : [{ provider: null, model: null }];
}

const STILLFAIL_RUNTIME_LABELS: Record<string, string> = STATION_RUNTIME_NAMES;

function stillfailRuntimeLabel(
  provider: string,
  messages: ReturnType<typeof useCommaMessages>
): string {
  if (provider === "codex") return messages.coding_runtime_codex();
  if (provider === "claude") return messages.coding_runtime_claude();
  return STILLFAIL_RUNTIME_LABELS[provider] ?? provider;
}

const STILLFAIL_MODEL_BRANDS: ReadonlyArray<{
  match: RegExp;
  label: string;
  vendor: string;
}> = [
  {
    match: /^(?:anthropic\/)?claude(?:$|[-._0-9])/i,
    label: "Claude",
    vendor: "anthropic",
  },
  {
    match: /^(?:google\/)?(?:gemini|gemma)(?:$|[-._0-9])/i,
    label: "Gemini",
    vendor: "google",
  },
  {
    match: /^(?:openai\/)?(?:gpt|o[134](?:$|[-._])|codex|chatgpt)/i,
    label: "OpenAI",
    vendor: "openai",
  },
  {
    match: /^(?:deepseek\/)?deepseek(?:$|[-._0-9])/i,
    label: "DeepSeek",
    vendor: "deepseek",
  },
  { match: /^(?:x-?ai\/)?grok(?:$|[-._0-9])/i, label: "Grok", vendor: "xai" },
  { match: /^(?:qwen\/)?qwen(?:$|[-._0-9])/i, label: "Qwen", vendor: "qwen" },
  {
    match: /^(?:moonshot(?:ai)?\/)?(?:kimi|moonshot)(?:$|[-._0-9])/i,
    label: "Kimi",
    vendor: "kimi",
  },
  { match: /^(?:(?:z-?ai|zhipu)\/)?glm(?:$|[-._0-9])/i, label: "GLM", vendor: "glm" },
  {
    match: /^(?:minimax\/)?minimax(?:$|[-._0-9])/i,
    label: "MiniMax",
    vendor: "minimax",
  },
  {
    match:
      /^(?:mistralai\/)?(?:mistral|mixtral|codestral|devstral|pixtral)(?:$|[-._0-9])/i,
    label: "Mistral",
    vendor: "mistral",
  },
  {
    match: /^(?:meta(?:-llama)?\/)?llama(?:$|[-._0-9])/i,
    label: "Llama",
    vendor: "meta",
  },
];

function stillfailModelBrand(
  model: string,
  provider: string
): { label: string | null; vendor: string } {
  for (const brand of STILLFAIL_MODEL_BRANDS) {
    if (brand.match.test(model)) {
      return { label: brand.label, vendor: brand.vendor };
    }
  }
  return { label: null, vendor: VENDORS[provider] ?? provider };
}

/**
 * Organizes a Monoid workspace's reported runtime models into a compact two-level
 * menu: `Workspace default` at the top, each runtime under a `Runtime` section
 * (flat leaf when the runtime has no explicit model list, submenu otherwise), and
 * brand sections inside any runtime submenu that spans multiple model brands.
 */
function buildStillfailModelItems(
  station: PluginStation | undefined,
  modelNames: ReadonlyMap<string, string>,
  messages: ReturnType<typeof useCommaMessages>
): PropertyChipItem[] {
  // Only a station that reports no model leaves the choice to the workspace (`stillfailRunsOf`).
  if (stillfailRunsOf(station)[0]?.provider === null)
    return [
      {
        id: STILLFAIL_DEFAULT_MODEL,
        label: messages.station_task_monoid_default_model(),
        leading: <StillfailProviderLogo className="size-4" />,
      },
    ];
  const items: PropertyChipItem[] = [];

  const runtimeGroup = messages.session_timeline_runtime();
  const otherGroup = messages.settings_providers_group_other();

  for (const [provider, models] of Object.entries(station?.taskModels ?? {})) {
    const runtimeLabel = stillfailRuntimeLabel(provider, messages);
    const runtimeIcon = <ModelVendorIcon vendor={VENDORS[provider] ?? provider} />;
    if (models.length === 0) {
      items.push({
        id: stillfailRunKey({ provider, model: null }),
        label: runtimeLabel,
        leading: runtimeIcon,
        subtitle: messages.station_task_default_model(),
        group: runtimeGroup,
      });
      continue;
    }

    const classified = models.map((model) => ({
      model,
      brand: stillfailModelBrand(model, provider),
    }));
    const distinctGroups = new Set(
      classified.map((entry) => entry.brand.label ?? otherGroup)
    );
    const showBrandGroups = distinctGroups.size > 1;
    const brandOrder: string[] = [];
    if (showBrandGroups) {
      for (const entry of classified) {
        const g = entry.brand.label;
        if (g !== null && !brandOrder.includes(g)) brandOrder.push(g);
      }
      if (classified.some((entry) => entry.brand.label === null)) {
        brandOrder.push(otherGroup);
      }
    }

    const ordered = showBrandGroups
      ? brandOrder.flatMap((groupLabel) =>
          classified.filter((entry) => (entry.brand.label ?? otherGroup) === groupLabel)
        )
      : classified;

    items.push({
      id: `stillfail-runtime:${provider}`,
      label: runtimeLabel,
      leading: runtimeIcon,
      group: runtimeGroup,
      keepSelectedLabel: true,
      children: ordered.map(({ model, brand }) => ({
        id: stillfailRunKey({ provider, model }),
        // A model the catalog knows goes by its name there.
        label: modelNames.get(model) ?? model,
        leading: <ModelVendorIcon vendor={brand.vendor} />,
        ...(showBrandGroups ? { group: brand.label ?? otherGroup } : {}),
      })),
    });
  }

  return items;
}

const runKey = (run: Run) => `${run.profile.id}\t${run.model ?? ""}`;

function runsOf(profiles: readonly StationProfile[]): Run[] {
  return profiles.flatMap((profile) =>
    profile.runtimes.length === 0 ||
    (profile.id.startsWith("local-model-") &&
      profile.models.length === 0 &&
      !profile.model)
      ? []
      : profile.models.length > 0
        ? profile.models.map((model) => ({ profile, model }))
        : [{ profile, model: profile.model }]
  );
}

/**
 * The height of the window's chips and its attach button: the Tasks toolbar's New task button's (3xl and xs).
 * Button's xs is 4xl, so max-h holds a chip to it whatever its stroke (0.5px flat, 1px raised as the Inbox toolbar's
 * buttons) draws as.
 */
const chipHeight = "h-6 max-h-6";

const propertyMenuMaxWidthClass =
  "w-max min-w-44 max-w-[min(var(--container-xs),calc(100vw-(var(--spacing-lg)*2)))]";
const virtualizedPropertyMenuWidthWithNotesClass =
  "w-[min(var(--container-xs),calc(100vw-(var(--spacing-lg)*2)))]";
const virtualizedPropertyMenuWidthClass =
  "w-[min(var(--container-xxs),calc(100vw-(var(--spacing-lg)*2)))]";
const virtualizedPropertyMenuLayoutOptions = {
  estimatedHeadingHeight: 28,
  loaderHeight: menuSelectionRowHeight,
  rowHeight: menuSelectionRowHeight,
};
const VIRTUALIZE_PROPERTY_MENU_THRESHOLD = 30;

function propertyChipClass(tone: "pill" | "ghost" | "raised") {
  // Its menu opens under it: the chip shows it holds the open menu.
  if (tone === "raised")
    return `${chipHeight} shrink-0 gap-xs rounded-full border-primary bg-fg-button py-0 text-xs shadow-none aria-expanded:bg-tertiary aria-expanded:text-primary`;
  if (tone === "pill")
    return `${chipHeight} shrink-0 gap-xs rounded-full border-[0.5px] border-primary bg-fg-button px-sm py-0 text-xs font-medium text-primary shadow-xs transition-colors hover:bg-secondary-hover aria-expanded:bg-tertiary aria-expanded:text-primary [[data-segmented-ready=true]_&]:border-transparent [[data-segmented-ready=true]_&]:bg-transparent [[data-segmented-ready=true]_&]:shadow-none [[data-segmented-ready=true]_&]:hover:bg-transparent`;
  return `${chipHeight} shrink-0 gap-xs rounded-full border-[0.5px] border-transparent bg-transparent px-sm py-0 text-xs font-medium text-secondary shadow-none transition-colors hover:bg-secondary-hover hover:text-primary aria-expanded:bg-tertiary aria-expanded:text-primary`;
}

type PropertyChipItem = DropdownItem & {
  /** Submenu choices for a collapsed model family, a runtime or a Monoid workspace's stations; single choices stay flat. */
  children?: PropertyChipItem[];
  /** What the chip shows once this choice is made, in place of its row's label and mark. */
  chipLabel?: string;
  chipLeading?: ReactNode;
  /** Grey words after the chip's label, such as the station of a Monoid workspace. */
  chipNote?: string;
  /** One sentence on what the choice is for, shown beside its row while the pointer is over it. */
  description?: string;
  /** Show the chosen child's full label in the parent row instead of stripping shared words. */
  keepSelectedLabel?: boolean;
};

/**
 * A model's name without its family's words, for the family's row: "5.5" of Opus 5.5 in Opus, "6.1" of GPT-6.1 Sol in
 * GPT Sol. The whole name where nothing else is left of it.
 */
function shortSubmenuChoiceLabel(family: string, label: string): string {
  const familyWords = new Set(family.toLowerCase().split(/[\s-]+/));
  const rest = label
    .split(/[\s-]+/)
    .filter((word) => !familyWords.has(word.toLowerCase()))
    .join(" ");
  return rest || label;
}

/** Wraps a model row in a reasoning-effort submenu when the model offers choices beyond its default. */
function wrapWithEffortSubmenu(
  item: PropertyChipItem,
  efforts: readonly string[],
  defaultLabel: string
): PropertyChipItem {
  if (efforts.length === 0) return item;
  return {
    id: `effort-parent:${item.id}`,
    label: item.label,
    leading: item.leading,
    ...(item.subtitle ? { subtitle: item.subtitle } : {}),
    ...(item.group ? { group: item.group } : {}),
    keepSelectedLabel: true,
    children: [
      {
        id: withEffortId(item.id),
        label: defaultLabel,
        chipLabel: item.chipLabel ?? item.label,
        chipLeading: item.chipLeading ?? item.leading,
      },
      ...efforts.map((level) => ({
        id: withEffortId(item.id, level),
        label: level,
        chipLabel: item.chipLabel ?? item.label,
        chipLeading: item.chipLeading ?? item.leading,
        chipNote: level,
      })),
    ],
  };
}

/** Finds the selected leaf item at any nesting depth in a `PropertyChip` menu tree. */
function findLeafItem(
  items: readonly PropertyChipItem[],
  value: string | undefined
): PropertyChipItem | undefined {
  if (value === undefined) return undefined;
  for (const item of items) {
    if (item.children && item.children.length > 0) {
      const found = findLeafItem(item.children, value);
      if (found) return found;
    } else if (item.id === value) {
      return item;
    }
  }
  return undefined;
}

/**
 * Groups multi-version model families into submenu items while keeping single-version models and ungrouped items flat.
 * Within a collapsed family, any pinned item (such as the workspace default) stays first and the rest appear newest-first
 * (reverse catalog order).
 */
function groupModelFamilyItems(
  entries: ReadonlyArray<{
    item: PropertyChipItem;
    family?: string | undefined;
    groupKey?: string | undefined;
    groupSubtitle?: string | undefined;
    pinned?: boolean | undefined;
  }>
): PropertyChipItem[] {
  const groups = new Map<
    string,
    {
      id: string;
      label: string;
      leading: ReactNode;
      subtitle?: string | undefined;
      pinned: PropertyChipItem[];
      rest: PropertyChipItem[];
    }
  >();
  const slots: Array<
    { kind: "item"; item: PropertyChipItem } | { kind: "group"; key: string }
  > = [];

  for (const entry of entries) {
    if (!entry.family || !entry.groupKey) {
      slots.push({ kind: "item", item: entry.item });
      continue;
    }
    let group = groups.get(entry.groupKey);
    if (!group) {
      group = {
        id: `family:${entry.groupKey}`,
        label: entry.family,
        leading: entry.item.leading,
        ...(entry.groupSubtitle ? { subtitle: entry.groupSubtitle } : {}),
        pinned: [],
        rest: [],
      };
      groups.set(entry.groupKey, group);
      slots.push({ kind: "group", key: entry.groupKey });
    }
    if (entry.pinned) group.pinned.push(entry.item);
    else group.rest.push(entry.item);
  }

  return slots.map((slot): PropertyChipItem => {
    if (slot.kind === "item") return slot.item;
    const group = groups.get(slot.key)!;
    const children = [...group.pinned, ...group.rest.toReversed()];
    if (children.length === 1) return children[0]!;
    return {
      id: group.id,
      label: group.label,
      leading: group.leading,
      ...(group.subtitle ? { subtitle: group.subtitle } : {}),
      children,
    };
  });
}

/**
 * One property of the new Task as a chip, as Linear's New issue sets its own: the chip shows the choice, marks itself
 * while its menu is open, and opens that single-selection menu under it, so the menu never covers the window's title
 * or the message. While the choices load, the chip spins in place of its mark. Choices with a `group` are listed under
 * its heading, in the column of the rows.
 */
function PropertyChip({
  chevron = false,
  disabled = false,
  field = false,
  hint,
  items,
  label,
  loading = false,
  onChange,
  onKeyDown,
  tone = "ghost",
  truncate = false,
  value,
}: {
  /** Show a quiet trailing chevron on borderless header target triggers. */
  chevron?: boolean;
  disabled?: boolean;
  /** A form field instead of a chip: the label over a select trigger as wide as its form, as on the chat's card. */
  field?: boolean;
  /** What the field's choice means, under it. */
  hint?: ReactNode;
  items: PropertyChipItem[];
  label: string;
  loading?: boolean;
  onChange: (id: string) => void;
  onKeyDown?: (event: ReactKeyboardEvent<HTMLElement>) => void;
  /** Pill surface for the active header mode; ghost for borderless header trigger; raised for footer chips. */
  tone?: "pill" | "ghost" | "raised";
  /** The chip gives way to its row: a long choice is cut short rather than pushing the row wider. */
  truncate?: boolean;
  value: string | undefined;
}) {
  const shown = findLeafItem(items, value);
  const labelId = useId();
  const chipText = (
    <>
      {shown?.chipLabel ?? shown?.label ?? label}
      {shown?.chipNote ? (
        <span className="ms-sm text-quaternary">{shown.chipNote}</span>
      ) : null}
    </>
  );
  const hasSubmenus = items.some((item) => (item.children?.length ?? 0) > 0);
  const leafSelected =
    value !== undefined && items.some((item) => !item.children && item.id === value);
  const groups = items.some((item) => item.group !== undefined)
    ? Array.from(new Set(items.map((item) => item.group)))
    : null;
  // The row the pointer is over, when it explains itself: its tooltip opens beside the menu, outside the row.
  const [hinted, setHinted] = useState<PropertyChipItem | null>(null);
  const hintedRowRef = useRef<Element | null>(null);
  // React Aria's tooltip reads its open state from a trigger's context, even with `isOpen`; the hovered row is that
  // trigger, and the tooltip closes with it (or when the menu scrolls it away).
  const hintState = {
    isOpen: true,
    open: () => {},
    close: () => setHinted(null),
  };
  const hintHandlers = (item: PropertyChipItem) =>
    item.description
      ? {
          onHoverStart: (event: { target: Element }) => {
            hintedRowRef.current = event.target;
            setHinted(item);
          },
          onHoverEnd: () =>
            setHinted((current) => (current?.id === item.id ? null : current)),
        }
      : {};
  const renderItem = (item: PropertyChipItem): ReactNode => {
    if (item.children && item.children.length > 0) {
      const selectedChild = findLeafItem(item.children, value);
      const directLeafSelected =
        value !== undefined &&
        item.children.some((child) => !child.children && child.id === value);
      const submenuHasSubmenus = item.children.some(
        (child) => (child.children?.length ?? 0) > 0
      );
      const submenuGroups = item.children.some((child) => child.group !== undefined)
        ? Array.from(new Set(item.children.map((child) => child.group)))
        : null;
      const handleSubmenuSelection = (keys: "all" | Set<Key>) => {
        if (keys === "all") return;
        const [key] = Array.from(keys);
        if (key === undefined) return;
        const next = String(key);
        if (item.children!.some((child) => !child.children && child.id === next))
          onChange(next);
      };
      const selectedSummary = selectedChild
        ? item.keepSelectedLabel
          ? selectedChild.label
          : (() => {
              const short = shortSubmenuChoiceLabel(
                item.label,
                selectedChild.chipLabel ?? selectedChild.label
              );
              return selectedChild.chipNote
                ? `${short} · ${selectedChild.chipNote}`
                : short;
            })()
        : null;
      return (
        <SubmenuTrigger delay={motionDuration.submenuOpenDelay} key={item.id}>
          <MenuItem
            icon={item.leading}
            id={item.id}
            isDisabled={item.disabled ?? false}
            note={item.subtitle}
            selected={!!selectedChild}
            selectionIndicator="check"
            shortcut={
              <span className="flex items-center gap-xs">
                {selectedSummary ? (
                  <span className="max-w-36 truncate text-xs text-quaternary">
                    {selectedSummary}
                  </span>
                ) : null}
                <ChevronRightSmallIcon className="size-4 shrink-0" />
              </span>
            }
            textValue={item.label}
          >
            <span className="text-primary">{item.label}</span>
          </MenuItem>
          <MenuPopover
            closeSubmenusOnPointerLeave={submenuHasSubmenus}
            crossOffset={-spacing.sm}
            offset={spacing.xs}
            placement="right top"
          >
            {(() => {
              const virtualizeSubmenu =
                !submenuHasSubmenus &&
                item.children.length > VIRTUALIZE_PROPERTY_MENU_THRESHOLD;
              const submenuWidthClass = virtualizeSubmenu
                ? item.children.some((child) => !!child.subtitle)
                  ? virtualizedPropertyMenuWidthWithNotesClass
                  : virtualizedPropertyMenuWidthClass
                : propertyMenuMaxWidthClass;
              const submenu = (
                <Menu
                  aria-label={item.label}
                  className={submenuWidthClass}
                  disallowEmptySelection
                  onSelectionChange={handleSubmenuSelection}
                  selectedKeys={directLeafSelected ? [value] : []}
                  selectionMode="single"
                >
                  {submenuGroups
                    ? submenuGroups.map((group) => {
                        const rows = item
                          .children!.filter((child) => child.group === group)
                          .map(renderItem);
                        return group === undefined ? (
                          rows
                        ) : (
                          <MenuSection id={`group:${group}`} key={group}>
                            <Header className={menuSectionHeaderClasses}>
                              {group}
                            </Header>
                            {rows}
                          </MenuSection>
                        );
                      })
                    : item.children.map(renderItem)}
                </Menu>
              );
              return virtualizeSubmenu ? (
                <Virtualizer
                  layout={ListLayout}
                  layoutOptions={virtualizedPropertyMenuLayoutOptions}
                >
                  {submenu}
                </Virtualizer>
              ) : (
                submenu
              );
            })()}
          </MenuPopover>
        </SubmenuTrigger>
      );
    }
    return (
      <MenuItem
        icon={item.leading}
        id={item.id}
        isDisabled={item.disabled ?? false}
        key={item.id}
        note={item.subtitle}
        {...hintHandlers(item)}
        selectionIndicator="check"
        textValue={item.label}
      >
        <span className="text-primary">{item.label}</span>
      </MenuItem>
    );
  };
  const leading =
    loading && !shown ? (
      <LoadingCircleIcon className="animate-spin" />
    ) : (
      (shown?.chipLeading ?? shown?.leading)
    );
  const menu = (
    <MenuTrigger
      onOpenChange={(open) => {
        if (!open) setHinted(null);
      }}
    >
      {field ? (
        <SelectFieldTrigger
          isDisabled={disabled}
          labelId={labelId}
          leading={leading}
          onKeyDown={onKeyDown}
        >
          {chipText}
        </SelectFieldTrigger>
      ) : (
        <Button
          aria-label={label}
          className={cx(
            propertyChipClass(tone),
            truncate && "max-w-full min-w-0 shrink"
          )}
          hierarchy="secondary-gray"
          iconLeading={leading}
          {...(chevron
            ? {
                iconTrailing: (
                  <ChevronDownSmallIcon className="size-3.5 shrink-0 text-quaternary" />
                ),
              }
            : {})}
          isDisabled={disabled}
          {...(onKeyDown ? { onKeyDown } : {})}
          size="small"
        >
          {truncate ? <span className="block truncate">{chipText}</span> : chipText}
        </Button>
      )}
      <MenuPopover closeSubmenusOnPointerLeave={hasSubmenus} placement="bottom start">
        {!hasSubmenus &&
        !groups &&
        items.length > VIRTUALIZE_PROPERTY_MENU_THRESHOLD ? (
          <Virtualizer
            layout={ListLayout}
            layoutOptions={virtualizedPropertyMenuLayoutOptions}
          >
            <Menu
              aria-label={label}
              className={
                items.some((item) => !!item.subtitle)
                  ? virtualizedPropertyMenuWidthWithNotesClass
                  : virtualizedPropertyMenuWidthClass
              }
              disallowEmptySelection
              items={items}
              onSelectionChange={(keys) => {
                if (keys === "all") return;
                const [key] = Array.from(keys);
                if (key === undefined) return;
                const next = String(key);
                if (items.some((item) => !item.children && item.id === next))
                  onChange(next);
              }}
              selectedKeys={leafSelected ? [value] : []}
              selectionMode="single"
            >
              {renderItem}
            </Menu>
          </Virtualizer>
        ) : (
          <Menu
            aria-label={label}
            className={propertyMenuMaxWidthClass}
            disallowEmptySelection
            onSelectionChange={(keys) => {
              if (keys === "all") return;
              const [key] = Array.from(keys);
              if (key === undefined) return;
              const next = String(key);
              if (items.some((item) => !item.children && item.id === next))
                onChange(next);
            }}
            selectedKeys={leafSelected ? [value] : []}
            selectionMode="single"
          >
            {groups
              ? groups.map((group) => {
                  const rows = items
                    .filter((item) => item.group === group)
                    .map(renderItem);
                  return group === undefined ? (
                    rows
                  ) : (
                    <MenuSection id={`group:${group}`} key={group}>
                      <Header className={menuSectionHeaderClasses}>{group}</Header>
                      {rows}
                    </MenuSection>
                  );
                })
              : items.map(renderItem)}
          </Menu>
        )}
        {hinted?.description ? (
          <TooltipTriggerStateContext.Provider value={hintState}>
            <AriaTooltip
              className="comma-tooltip outline-none"
              data-side="right"
              offset={spacing.lg}
              placement="right"
              triggerRef={hintedRowRef}
            >
              <TooltipBubble
                content={
                  // A sentence, not a label: it wraps within the bubble.
                  <span className="whitespace-normal">{hinted.description}</span>
                }
              />
            </AriaTooltip>
          </TooltipTriggerStateContext.Provider>
        ) : null}
      </MenuPopover>
    </MenuTrigger>
  );
  return field ? (
    <SelectField hint={hint} label={label} labelId={labelId}>
      {menu}
    </SelectField>
  ) : (
    <span className={cx("inline-flex", truncate ? "min-w-0" : "shrink-0")}>{menu}</span>
  );
}

/** What the window makes: a Task here, or a request to a workspace whose invite the person accepted. */
type Kind = "task" | "request" | "together";

/** Who a request goes to: the workspace's owner, by name. */
const targetLabel = (target: TaskRequestTarget) =>
  target.workspace.owner?.name ||
  target.workspace.owner?.email ||
  target.workspace.name ||
  target.workspace.id;

function targetAvatarSource(
  target: TaskRequestTarget | undefined
): FileSource | undefined {
  if (!target) return undefined;
  const owner = target.workspace.owner;
  return owner?.avatar_id
    ? {
        source: "target-avatar",
        grant: target.grant_id,
        revision: owner.avatar_id,
      }
    : undefined;
}

/** The owner's avatar, read through the person's grant; their initials without one. */
function TargetAvatar({ target }: { target: TaskRequestTarget }) {
  const owner = target.workspace.owner;
  return (
    <RequestPersonAvatar
      email={owner?.email}
      name={targetLabel(target)}
      source={targetAvatarSource(target)}
    />
  );
}

/** A target takes no request now: its daily or waiting limit is reached. */
const targetFull = (target: TaskRequestTarget) =>
  target.sent_today >= target.daily_limit || target.pending >= target.pending_limit;

/** A random key for one Task being made: made again with it (a retry), it is the same Task. */
function newKey() {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Length of the Task's first message shown in its created toast. */
const CREATED_TOAST_WORDS = 160;

/** Truncates `text` to `limit` user-perceived characters without splitting surrogate pairs or grapheme clusters. */
function truncatePreview(text: string, limit: number): string {
  if (text.length <= limit) return text;
  if (typeof Intl !== "undefined" && "Segmenter" in Intl) {
    const segments = Array.from(
      new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(text),
      (item) => item.segment
    );
    return segments.length > limit ? `${segments.slice(0, limit).join("")}…` : text;
  }
  const points = Array.from(text);
  return points.length > limit ? `${points.slice(0, limit).join("")}…` : text;
}

/**
 * Makes a Task on one of the workspace's machines (its station hosts it) or in Comma's cloud: the machine, what runs it
 * (a profile and its model, or a model of the workspace's catalog), and the first message. Only machines this device
 * reaches now can be chosen; with none once the machines are known, the cloud is chosen. Making one closes the panel
 * and raises a toast with an action to open it. Where the person may send requests, it can make a request to another
 * person's workspace instead (`requestTo`).
 */
/** The toasts of Tasks being made or failed, which stand for the account that began them. */
const taskToasts = new Set<string>();
/** Takes down every such toast: another account is current, and their Retry and Edit would act as it. */
export function dismissTaskToasts() {
  for (const id of taskToasts) toast.dismiss(id);
  taskToasts.clear();
}

type TaskProblem =
  | { kind: "length" }
  | { kind: "request" | "swarm"; failure: RequestFailure }
  | { kind: "create" | "together"; failure: RequestFailure & { detail: unknown } };
const taskFailure = (failure: unknown) => ({
  ...requestFailure(failure),
  detail: (failure as { detail?: unknown } | null)?.detail,
});

export function NewStationTaskDialog({
  agentCard,
  choiceEditor = false,
  initialText,
  onAccepted,
  onClose,
  onCreated,
  onEditFailed,
  request,
  requestTo,
  workspace,
}: {
  /** Renders as an inline Agent request card inside the chat thread instead of a modal dialog. */
  agentCard?: AgentTaskCreateCardOptions | undefined;
  /**
   * Renders only the `/new-task` card's choices, for Settings › General › /new-task: each change is remembered at once
   * as what `/new-task` makes (`comma.newTaskChoice`), and nothing is made.
   */
  choiceEditor?: boolean;
  /** With a request: where its Task goes once made, instead of opening it among the Tasks. */
  onAccepted?: ((task: { id: string; group_id: string }) => void) | undefined;
  /** The words the window opens with: those of a Task that failed, for the person to change. */
  initialText?: string | undefined;
  onClose: () => void;
  /** Called with the words of a failed Task when the person chooses Edit on its toast: the window opens again with them. */
  onEditFailed?: ((text: string) => void) | undefined;
  /** Called once a Task is made (e.g. to refresh Task Feed). */
  onCreated?: ((task: { conversationId: string; groupId: string }) => void) | undefined;
  /**
   * Someone's Task request to this workspace: the window shows as a card (not a dialog) with the request's words, and
   * making the Task accepts the request (`taskRequests.accept`) with the place and model chosen here, or the request can
   * be declined. Files cannot be added to it.
   */
  request?: TaskRequestCard | undefined;
  /**
   * Opens as a New request to this target (its `grant_id`). Where the person may send requests, the window's title is a
   * menu that switches between a Task and a request: a request goes to the chosen workspace's owner with the words
   * alone (`taskRequests.send`); its owner chooses where it runs and on what when they accept it.
   */
  requestTo?: string | undefined;
  workspace: string;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const router = useRouter({ warn: false });
  // Undefined while the workspace's kind is not known: nothing is chosen until workspace capabilities resolve.
  const { openSettings } = useCommaSettingsOverlay();
  const localComputers = useWorkspaceCapabilityInScope("localComputers", {
    workspaceId: workspace,
  });
  const personalLlmAccounts = useWorkspaceCapabilityInScope("personalLlmAccounts", {
    workspaceId: workspace,
  });
  const localMachines = localComputers === true;
  const localConnector = useCommaConnectorState(localMachines, workspace || undefined);
  const localDeviceId = localConnector.deviceId;
  const legacyCliStationId = localConnector.legacyCliStationId;
  const stationsTopic = useTopic(
    localMachines ? { topic: "stations", workspace } : null
  );
  const devicesTopic = useTopic(
    localMachines ? { topic: "devices", prefer: workspace } : null
  );
  // The Connector device of each station of the person's computers, as its own computers and the devices name it.
  const deviceOfStation = useMemo(() => {
    const devices = new Map<string, string>();
    for (const d of devicesTopic.value?.devices ?? [])
      if (d.station_id && !d.device_id.startsWith("station_"))
        devices.set(d.station_id, d.device_id);
    for (const c of stationsTopic.value?.ownComputers ?? [])
      if (c.deviceId) devices.set(c.id, c.deviceId);
    return devices;
  }, [devicesTopic.value?.devices, stationsTopic.value?.ownComputers]);
  const stations = useMemo(() => {
    const enrolled = stationsTopic.value?.stations ?? [];
    const own = stationsTopic.value?.ownComputers ?? [];
    const merged = [...enrolled];
    if (own.length > 0) {
      const devices = devicesTopic.value?.devices ?? [];
      const devicesById = new Map(devices.map((d) => [d.device_id, d]));
      const devicesByStation = new Map(
        devices.flatMap((d) => (d.station_id ? [[d.station_id, d] as const] : []))
      );
      const indexById = new Map(merged.map((s, idx) => [s.id, idx]));
      for (const c of own) {
        const existingIdx = indexById.get(c.id);
        if (existingIdx !== undefined) {
          const existing = merged[existingIdx]!;
          if (
            (c.connectorAuthRequired && !existing.connectorAuthRequired) ||
            (c.noModels && !existing.noModels)
          ) {
            merged[existingIdx] = {
              ...existing,
              ...(c.connectorAuthRequired ? { connectorAuthRequired: true } : {}),
              ...(c.noModels ? { noModels: true } : {}),
            };
          }
          continue;
        }
        const device =
          (c.deviceId ? devicesById.get(c.deviceId) : undefined) ??
          devicesByStation.get(c.id);
        if (
          device &&
          (device.tasks_readiness === "device_needs_station" ||
            device.tasks_readiness === "station_outdated")
        )
          continue;
        indexById.set(c.id, merged.length);
        merged.push({
          id: c.id,
          name: c.name || device?.name || c.id,
          version: null,
          present: c.link.state === "online",
          enrolledAt: null,
          enrolledBy: null,
          link: c.link,
          ...(c.connectorAuthRequired ? { connectorAuthRequired: true } : {}),
          ...(c.noModels ? { noModels: true } : {}),
        });
      }
    }
    if (localDeviceId) {
      const localIdx = merged.findIndex(
        (s) => deviceOfStation.get(s.id) === localDeviceId
      );
      if (localIdx > 0) {
        const [localStation] = merged.splice(localIdx, 1);
        merged.unshift(localStation!);
      }
    }
    return merged;
  }, [
    deviceOfStation,
    devicesTopic.value?.devices,
    localDeviceId,
    stationsTopic.value?.ownComputers,
    stationsTopic.value?.stations,
  ]);
  const stationIds = useMemo(() => new Set(stations.map((s) => s.id)), [stations]);
  const connectorOnlyDevices = useMemo(
    () =>
      (devicesTopic.value?.devices ?? []).filter(
        (d) =>
          !d.isStillfailStation &&
          d.status === "connected" &&
          (d.tasks_readiness === "device_needs_station" ||
            d.tasks_readiness === "station_outdated") &&
          (!d.station_id || !stationIds.has(d.station_id))
      ),
    [devicesTopic.value?.devices, stationIds]
  );
  const shownModels = useTopic({ topic: "models", prefer: workspace }).value;
  // Opening the window reads the models again, as the Model & API page does: the menu-bar item can hold this topic,
  // which then does not start (and read) as the window opens, and what a sandbox can run follows from the accounts.
  useEffect(() => {
    void call("models.refresh", {}).catch(() => null);
  }, [call]);
  const [chosen, setChosen] = useState<string>();
  const [autoPickedStation, setAutoPickedStation] = useState<string | null>(null);
  const [exhaustedToCloud, setExhaustedToCloud] = useState(false);
  const [profilesStation, setProfilesStation] = useState<string | null>(null);
  const exhaustedAutoStations = useRef(new Set<string>());
  const probedOverviewStations = useRef(new Set<string>());
  const [profiles, setProfiles] = useState<StationProfile[] | null>(null);
  const [profilesFailure, setProfilesFailed] = useState<RequestFailure>();
  const profilesFailed = profilesFailure && coreErrorMessage(profilesFailure);
  const [run, setRun] = useState<string>();
  const [text, setText] = useState(request?.content ?? initialText ?? "");
  // The message is where the person starts (except inline in chat, where stealing composer focus is disruptive).
  const messageRef = useRef<HTMLTextAreaElement>(null);
  useEffect(() => {
    if (!agentCard) messageRef.current?.focus();
  }, [agentCard]);
  const [pending, setPending] = useState(false);
  const [moreOpen, setMoreOpen] = useState(false);
  const [moreHint, setMoreHint] = useState<string | null>(null);
  const moreMenuRef = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!moreHint) return;
    const onMove = (e: Event) => {
      if (
        moreMenuRef.current &&
        !moreMenuRef.current.contains(e.target as Node | null)
      ) {
        setMoreHint(null);
      }
    };
    document.addEventListener("pointerover", onMove, true);
    document.addEventListener("mouseover", onMove, true);
    return () => {
      document.removeEventListener("pointerover", onMove, true);
      document.removeEventListener("mouseover", onMove, true);
    };
  }, [moreHint]);
  const [problem, setError] = useState<TaskProblem>();
  const [key, setKey] = useState(newKey);
  const locale = useCommaLocale();
  // Where the person may send requests: the workspaces whose invite they accepted. A request's own card sends none.
  const targetsTopic = useTopic(
    request ? null : { topic: "taskRequests", prefer: workspace }
  );
  const targets = targetsTopic.value?.targets ?? null;
  const swarms = (targetsTopic.value?.swarmTargets ?? []).flatMap((org) =>
    org.swarms.map((swarm) => ({
      ...swarm,
      org: org.org_id,
      key: `swarm:${org.org_id}:${swarm.swarm_id}`,
      group: messages.cft_swarm_group({ org: org.org_name }),
    }))
  );
  const peopleEnabled = usePeopleEnabled();
  // With `/new-task`'s choices remembered (Settings › General › /new-task), its card starts from them, and so does the
  // settings' editor of them; read once, as the window reads the place and the model.
  const clientSettings = useOptionalCommaClientSettingsOwner();
  const rememberChoices = clientSettings?.settings.slashNewTaskRemember === true;
  const [slashChoice] = useState(() =>
    choiceEditor || (agentCard && rememberChoices)
      ? readNewTaskChoice(workspace)
      : undefined
  );
  const [kind, setKind] = useState<Kind>(
    requestTo ? "request" : (slashChoice?.slashKind ?? "task")
  );
  const asking = kind === "request";
  // A Task together, started here as from People: with one of the person's People, its first message, no files.
  const together = peopleEnabled && kind === "together";
  const people = targetsTopic.value?.people ?? null;
  const [personId, setPerson] = useState<string | undefined>(
    slashChoice?.slashPersonId
  );
  const person = people?.find((p) => p.id === personId) ?? people?.[0];
  const personItems: DropdownItem[] = (people ?? []).map((p) => ({
    id: p.id,
    label: p.name || p.email || messages.task_requests_unknown_person(),
    leading: (
      <RequestPersonAvatar
        email={p.email}
        name={p.name || p.email || messages.task_requests_unknown_person()}
        source={p.avatar ?? undefined}
      />
    ),
  }));
  const startTogether = async () => {
    if (!person || body === "" || pending) return;
    setPending(true);
    setError(undefined);
    try {
      const { task } = await call("collaborations.start", {
        workspace,
        people: [person.id],
        content: body,
        key,
      });
      if (agentCard) {
        await agentCard.onCompleted({
          kind: "together",
          conversationId: task.id,
          groupId: task.group_id,
          targetLabel: person.name || person.email || undefined,
        });
        return;
      }
      created({ conversationId: task.id, groupId: task.group_id });
    } catch (failure) {
      setError({ kind: "together", failure: taskFailure(failure) });
    } finally {
      setPending(false);
    }
  };
  // The recipient the person chose (or the window was opened for) stays chosen, also once it can take no more
  // requests (Send waits until they choose another); without one, the first who can take one is chosen.
  const [chosenId, setTarget] = useState(requestTo);
  // A remembered recipient leads while it can still take a request.
  const rememberedTarget = slashChoice?.slashTargetGrantId;
  const target =
    chosenId ??
    (rememberedTarget &&
    (targets?.some((t) => t.grant_id === rememberedTarget && !targetFull(t)) ||
      swarms.some((swarm) => swarm.key === rememberedTarget))
      ? rememberedTarget
      : targets?.find((t) => !targetFull(t))?.grant_id);
  const chosenTarget = targets?.find((t) => t.grant_id === target);
  const chosenSwarm = swarms.find((swarm) => swarm.key === target);
  // Keep the chosen recipient's and collaborator's avatar URLs warm while the dialog stays open
  // so switching Task <-> Request <-> Group never revokes them or flashes an initials fallback.
  useAvatarUrl(targetAvatarSource(chosenTarget));
  useAvatarUrl(person?.avatar ?? undefined);
  const canSend = !!chosenSwarm || (!!chosenTarget && !targetFull(chosenTarget));
  // The first default holds: a later read of the list does not move the request to someone else.
  useEffect(() => {
    if (chosenId === undefined && target !== undefined) setTarget(target);
  }, [chosenId, target]);
  // Two people of one name are told apart by their workspace.
  const targetItems: DropdownItem[] = (targets ?? []).map((t, _i, all) => {
    const label = targetLabel(t);
    const twin = all.some((o) => o !== t && targetLabel(o) === label);
    return {
      id: t.grant_id,
      label,
      ...(swarms.length ? { group: messages.cft_personal_group() } : {}),
      leading: <TargetAvatar target={t} />,
      subtitle: [
        twin ? t.workspace.name : null,
        messages.task_requests_sent_today({
          count: String(t.sent_today),
          limit: String(t.daily_limit),
        }),
      ]
        .filter(Boolean)
        .join(" · "),
      disabled: targetFull(t),
    };
  });

  targetItems.push(
    ...swarms.map((swarm) => ({
      id: swarm.key,
      label: swarm.name,
      group: swarm.group,
    }))
  );

  const reached = useMemo(
    () => stations.filter((s) => s.link.state === "online"),
    [stations]
  );
  // Once the machines are known, the first one reached is chosen (or the person's remembered choice for this
  // workspace when still available), or the cloud with none; it stays chosen until the person chooses another (none
  // known when they cannot be read). Before then nothing is chosen and nothing goes up.
  const known =
    localConnector.ready &&
    (localComputers === false ||
      (stationsTopic.value !== undefined && !stationsTopic.value.loading) ||
      !!stationsTopic.error);
  // Team Workspaces (no personal LLM CLI accounts) default to the org-managed
  // Cloud computer (`SALIX`) so a fresh task is immediately submittable even
  // when a member's online computer has no local CLI profiles configured.
  const firstReached =
    personalLlmAccounts === false ? SALIX : (reached[0]?.id ?? SALIX);
  // A Team Workspace has no personal CLI accounts: a Task on a member's computer runs in its cloud, on the org's
  // model and credits, and its Worker works on that computer (`chat.startTask` `computer`).
  // A Task request carries no computer when it is accepted, so its window offers none.
  const teamComputers = personalLlmAccounts === false && !request;
  const onComputer =
    teamComputers &&
    chosen !== undefined &&
    chosen !== SALIX &&
    chosen !== SANDBOX &&
    stillfailMachineOf(chosen) === undefined;
  const computerDevice = !onComputer
    ? undefined
    : chosen!.startsWith(WORK_DEVICE_PREFIX)
      ? chosen!.slice(WORK_DEVICE_PREFIX.length)
      : deviceOfStation.get(chosen!);
  const inCloud = chosen === SALIX || onComputer;
  const inSandbox = chosen === SANDBOX;
  const stillfailTopic = useTopic(
    asking || together || request || !localMachines
      ? null
      : { topic: "pluginStations", workspace, plugin: "stillfail" }
  );
  const stillfailStations = useMemo(
    () => stillfailTopic.value?.stations ?? [],
    [stillfailTopic.value?.stations]
  );
  const stillfailKnown =
    localComputers === false ||
    (stillfailTopic.value !== undefined &&
      (stillfailTopic.value.stations !== null ||
        stillfailTopic.value.error !== null)) ||
    !!stillfailTopic.error;
  const chosenStillfailMachine =
    !asking && !together && !request ? stillfailMachineOf(chosen) : undefined;
  const inStillfail = chosenStillfailMachine !== undefined;
  const stillfailDeviceId = chosenStillfailMachine?.deviceId;
  const chosenStillfail = inStillfail
    ? stillfailStations.find((s) => s.id === stillfailDeviceId)
    : undefined;
  // The station of the workspace the Task goes to, where it has several: the one chosen, else the one Comma reaches
  // it through (also once the chosen one is gone).
  const stillfailStationOptions = chosenStillfail
    ? stillfailStationChoices(chosenStillfail)
    : null;
  const chosenStillfailStation = stillfailStationOptions
    ? (stillfailStationOptions.find(
        (s) => s.id === chosenStillfailMachine?.stationId
      ) ?? stillfailStationOptions[0])
    : undefined;
  const stillfailRuns = useMemo(
    () => stillfailRunsOf(chosenStillfail),
    [chosenStillfail]
  );
  const [stillfailRun, setStillfailRun] = useState<string>();
  const chosenStillfailRun =
    stillfailRuns.find((r) => stillfailRunKey(r) === stillfailRun) ?? stillfailRuns[0];
  // A coding session's repository (one page of the account's, recently pushed first), base branch and runtime.
  const [repos, setRepos] = useState<CodingRepo[] | null>(null);
  const [reposFailure, setReposFailure] = useState<RequestFailure>();
  const [reposPage, setReposPage] = useState(1);
  const [moreRepos, setMoreRepos] = useState(false);
  const [loadingMoreRepos, setLoadingMoreRepos] = useState(false);
  const [loadMoreReposFailed, setLoadMoreReposFailed] = useState(false);
  const [repo, setRepo] = useState<string>();
  const [pickedRepo, setPickedRepo] = useState<CodingRepo>();
  const [branches, setBranches] = useState<string[] | null>(null);
  const [base, setBase] = useState<string>();
  const sandboxRuns = shownModels?.sandboxTaskRuns ?? defaultSandboxRuns;
  const [sandboxRun, setSandboxRun] = useState<string>();
  const chosenSandboxRun =
    sandboxRuns.find((r) => sandboxRunKey(r) === sandboxRun) ?? sandboxRuns[0];
  // Nothing the workspace lends a sandbox runs Codex or Claude Code: it can start nothing, and says why.
  const noSandboxRun = inSandbox && !!shownModels?.catalog && sandboxRuns.length === 0;
  const sandboxProfileCount = new Set(
    sandboxRuns.flatMap((r) => (r.accountId ? [r.accountId] : []))
  ).size;
  const chosenRepo =
    (pickedRepo && repoKey(pickedRepo) === repo ? pickedRepo : undefined) ??
    repos?.find((r) => repoKey(r) === repo) ??
    repos?.[0];
  // Where the repositories are not known yet, the remembered one's branches are read at once, beside them.
  const rememberedRepo = repo?.split("/");
  const branchRepo = chosenRepo
    ? { owner: chosenRepo.owner, name: chosenRepo.name }
    : rememberedRepo?.length === 2 && rememberedRepo[0] && rememberedRepo[1]
      ? { owner: rememberedRepo[0], name: rememberedRepo[1] }
      : undefined;
  const branchOwner = branchRepo?.owner;
  const branchName = branchRepo?.name;
  // Opened, the window shows the list the core kept and reads it again behind: a failed read leaves what is shown.
  useEffect(() => {
    if (!inSandbox) return undefined;
    let live = true;
    void call("coding.cachedRepos", { workspaceId: workspace }).then(
      (kept) => live && kept && setRepos((shown) => shown ?? kept),
      () => undefined
    );
    call("coding.repos", { workspaceId: workspace }).then(
      (answer) => {
        if (!live) return;
        const list = Array.isArray(answer) ? answer : null;
        setRepos(list);
        setReposPage(1);
        setMoreRepos(list !== null && list.length === 100);
        setReposFailure(undefined);
      },
      (failure: unknown) => {
        if (!live) return;
        setReposFailure(requestFailure(failure));
      }
    );
    return () => {
      live = false;
    };
  }, [call, inSandbox, workspace]);
  const reposFailed =
    reposFailure && coreErrorMessage(reposFailure, messages.repo_snapshot_repos_failed);
  const loadMoreRepos = useCallback(() => {
    if (!moreRepos || loadingMoreRepos) return;
    const nextPage = reposPage + 1;
    setLoadingMoreRepos(true);
    setLoadMoreReposFailed(false);
    call("coding.repos", { workspaceId: workspace, page: nextPage }).then(
      (answer) => {
        setLoadingMoreRepos(false);
        if (!Array.isArray(answer)) {
          setMoreRepos(false);
          return;
        }
        setRepos((prev) => {
          const baseList = prev ?? [];
          const seen = new Set(baseList.map((r) => repoKey(r).toLowerCase()));
          const merged = [...baseList];
          for (const item of answer) {
            const itemKey = repoKey(item).toLowerCase();
            if (seen.has(itemKey)) continue;
            seen.add(itemKey);
            merged.push(item);
          }
          return merged;
        });
        setReposPage(nextPage);
        setMoreRepos(answer.length === 100);
      },
      () => {
        setLoadingMoreRepos(false);
        setLoadMoreReposFailed(true);
      }
    );
  }, [call, loadingMoreRepos, moreRepos, reposPage, workspace]);
  useEffect(() => {
    if (!inSandbox || !branchOwner || !branchName) {
      setBranches(null);
      setBase(undefined);
      return undefined;
    }
    setBranches(null);
    const saved = request ? undefined : readNewTaskChoice(workspace);
    setBase(saved?.repo === `${branchOwner}/${branchName}` ? saved.base : undefined);
    let live = true;
    const place = { workspaceId: workspace, owner: branchOwner, name: branchName };
    void call("coding.cachedBranches", place).then(
      (kept) => live && kept && setBranches((shown) => shown ?? kept),
      () => undefined
    );
    call("coding.branches", place).then(
      (answer) => live && setBranches(answer),
      () => live && setBranches((shown) => shown ?? [])
    );
    return () => {
      live = false;
    };
  }, [call, branchName, branchOwner, inSandbox, request, workspace]);
  const cloudModels = shownModels?.cloudTaskModels ?? [];
  const cloudSelection = shownModels?.agents?.task_model.selection;
  const [cloudModel, setCloudModel] = useState<string>();
  const [cloudEffort, setCloudEffort] = useState<string>();
  const [sandboxEffort, setSandboxEffort] = useState<string>();
  const [stationEffort, setStationEffort] = useState<string>();
  const chosenCloudModel =
    cloudModels.find((m) => cloudModelKey(m) === cloudModel) ?? cloudModels[0];
  const restoreSelections = useCallback((machine: string, saved: NewTaskChoice) => {
    if (machine === SALIX) {
      setCloudModel(saved.cloudModel);
      setCloudEffort(saved.cloudEffort);
    } else if (machine === SANDBOX) {
      setSandboxRun(saved.sandboxRun);
      setSandboxEffort(saved.sandboxEffort);
      setRepo(saved.repo);
      setBase(saved.repo ? saved.base : undefined);
    } else if (machine.startsWith(STILLFAIL_PREFIX)) {
      // The model is the workspace's choice, whichever of its stations runs the Task.
      const deviceId = stillfailMachineOf(machine)?.deviceId;
      setStillfailRun(deviceId ? saved.stillfailRuns?.[deviceId] : undefined);
    } else {
      setRun(saved.stationRuns?.[machine]);
      setStationEffort(saved.stationEfforts?.[machine]);
    }
  }, []);
  useEffect(() => {
    if (asking || together || chosen !== undefined || !known) return;
    const saved = request ? undefined : readNewTaskChoice(workspace);
    const preferred = saved?.machine;
    let resolved: string;
    let autoPicked = false;
    if (!preferred) {
      resolved = firstReached;
      autoPicked = true;
    } else if (preferred === SALIX || preferred === SANDBOX) {
      resolved = preferred;
    } else if (preferred === RETIRED_PLAIN_SANDBOX) {
      resolved = SALIX;
    } else if (preferred.startsWith(STILLFAIL_PREFIX)) {
      if (!stillfailKnown) return;
      const { deviceId, stationId } = stillfailMachineOf(preferred)!;
      const stillfailStation = stillfailStations.find((s) => s.id === deviceId);
      // A station no longer among the workspace's leaves the workspace chosen, on the station Comma reaches it through.
      if (
        stillfailStation &&
        stillfailStation.connected &&
        stillfailStation.connectedAt
      ) {
        resolved =
          stationId &&
          stillfailStationChoices(stillfailStation)?.some((s) => s.id === stationId)
            ? preferred
            : stillfailMachineKey(deviceId);
      } else {
        resolved = firstReached;
        autoPicked = true;
      }
    } else if (reached.some((s) => s.id === preferred)) {
      resolved = preferred;
      autoPicked = !choiceEditor;
    } else {
      resolved = firstReached;
      autoPicked = true;
    }
    setChosen(resolved);
    setAutoPickedStation(
      autoPicked && personalLlmAccounts !== false && resolved !== SALIX
        ? resolved
        : null
    );
    setExhaustedToCloud(
      autoPicked && !choiceEditor && personalLlmAccounts !== false && resolved === SALIX
    );
    if (
      saved &&
      (resolved === preferred ||
        (resolved.startsWith(STILLFAIL_PREFIX) &&
          stillfailMachineOf(resolved)?.deviceId ===
            stillfailMachineOf(preferred)?.deviceId))
    )
      restoreSelections(resolved, saved);
  }, [
    asking,
    choiceEditor,
    chosen,
    firstReached,
    known,
    personalLlmAccounts,
    reached,
    request,
    restoreSelections,
    stillfailKnown,
    stillfailStations,
    together,
    workspace,
  ]);
  useEffect(() => {
    setProfiles(null);
    setProfilesStation(null);
    setProfilesFailed(undefined);
    if (chosen === undefined || inCloud || inSandbox || inStillfail) return undefined;
    let live = true;
    const requestedStation = chosen;
    if (workspace) {
      probedOverviewStations.current.add(`${workspace}:${requestedStation}`);
    }
    call("stations.profiles", { station: requestedStation, workspace }).then(
      (answer) => {
        if (!live) return;
        setProfiles(answer);
        setProfilesStation(requestedStation);
      },
      (failure: unknown) => live && setProfilesFailed(requestFailure(failure))
    );
    return () => {
      live = false;
    };
  }, [call, chosen, inCloud, inSandbox, inStillfail, workspace]);
  useEffect(() => {
    if (
      !localMachines ||
      personalLlmAccounts === false ||
      !workspace ||
      chosen === undefined ||
      asking ||
      together
    ) {
      return;
    }
    let prefetched = 0;
    for (const s of reached) {
      if (prefetched >= 8) break;
      prefetched += 1;
      if (s.id === chosen || s.noModels !== undefined) continue;
      const probeKey = `${workspace}:${s.id}`;
      if (probedOverviewStations.current.has(probeKey)) continue;
      probedOverviewStations.current.add(probeKey);
      void call("stations.profiles", { station: s.id, workspace }).catch(
        () => undefined
      );
    }
  }, [
    asking,
    call,
    chosen,
    localMachines,
    personalLlmAccounts,
    reached,
    together,
    workspace,
  ]);

  // Add device over the window, opened from the machine menu (it reads the devices again as it closes).
  const [addingComputer, setAddingComputer] = useState(false);
  const closeAddComputer = useCallback(() => setAddingComputer(false), []);
  const selectMachine = useCallback(
    (next: string) => {
      if (next === ADD_COMPUTER) {
        setAddingComputer(true);
        return;
      }
      if (next.startsWith(INSTALL_STATION_PREFIX)) {
        onClose();
        openSettings("devices");
        return;
      }
      setAutoPickedStation(null);
      setExhaustedToCloud(false);
      setChosen(next);
      if (request) {
        setRun(undefined);
        setStillfailRun(undefined);
        setCloudEffort(undefined);
        setSandboxEffort(undefined);
        setStationEffort(undefined);
        return;
      }
      const saved = updateNewTaskChoice(workspace, { machine: next });
      restoreSelections(next, saved);
    },
    [onClose, openSettings, request, restoreSelections, workspace]
  );

  // The settings' editor follows `/new-task`'s choices as a card or another window remembers them; its own picks come
  // back to it unchanged.
  const liveChoice = useNewTaskChoice(choiceEditor ? workspace : "");
  const firstLiveChoice = useRef(liveChoice);
  useEffect(() => {
    if (!choiceEditor || !liveChoice || liveChoice === firstLiveChoice.current) return;
    if (liveChoice.slashKind) setKind(liveChoice.slashKind);
    if (liveChoice.slashTargetGrantId) setTarget(liveChoice.slashTargetGrantId);
    if (liveChoice.slashPersonId) setPerson(liveChoice.slashPersonId);
    if (liveChoice.machine) {
      setAutoPickedStation(null);
      setExhaustedToCloud(false);
      setChosen(liveChoice.machine);
      restoreSelections(liveChoice.machine, liveChoice);
    }
  }, [choiceEditor, liveChoice, restoreSelections]);

  const selectCloudModel = useCallback(
    (next: string) => {
      const { baseId, effort } = splitEffortId(next);
      setExhaustedToCloud(false);
      setCloudModel(baseId);
      setCloudEffort(effort);
      if (!request)
        updateNewTaskChoice(workspace, {
          machine: chosen ?? SALIX,
          cloudModel: baseId,
          cloudEffort: effort ?? null,
        });
    },
    [chosen, request, workspace]
  );

  const selectSandboxRun = useCallback(
    (next: string) => {
      const { baseId, effort } = splitEffortId(next);
      setSandboxRun(baseId);
      setSandboxEffort(effort);
      if (!request)
        updateNewTaskChoice(workspace, {
          ...(chosen ? { machine: chosen } : {}),
          sandboxRun: baseId,
          sandboxEffort: effort ?? null,
        });
    },
    [chosen, request, workspace]
  );

  const selectRepo = useCallback(
    (next: CodingRepo) => {
      const nextKey = repoKey(next);
      setPickedRepo(next);
      setRepo(nextKey);
      setBase(undefined);
      if (!request)
        updateNewTaskChoice(workspace, {
          ...(chosen ? { machine: chosen } : {}),
          repo: nextKey,
          base: null,
        });
    },
    [chosen, request, workspace]
  );

  const selectBase = useCallback(
    (next: string) => {
      setBase(next);
      if (!request)
        updateNewTaskChoice(workspace, {
          ...(chosen ? { machine: chosen } : {}),
          ...(chosenRepo ? { repo: repoKey(chosenRepo) } : {}),
          base: next,
        });
    },
    [chosen, chosenRepo, request, workspace]
  );

  const selectStillfailRun = useCallback(
    (next: string) => {
      setStillfailRun(next);
      if (!request && stillfailDeviceId)
        updateNewTaskChoice(workspace, {
          // The workspace and the station it runs on stay chosen as they are.
          machine: chosen ?? stillfailMachineKey(stillfailDeviceId),
          stillfailRuns: { [stillfailDeviceId]: next },
        });
    },
    [chosen, request, stillfailDeviceId, workspace]
  );

  const selectRun = useCallback(
    (next: string) => {
      const { baseId, effort } = splitEffortId(next);
      setRun(baseId);
      setStationEffort(effort);
      if (!request && chosen)
        updateNewTaskChoice(workspace, {
          machine: chosen,
          stationRuns: { [chosen]: baseId },
          stationEfforts: { [chosen]: effort ?? null },
        });
    },
    [chosen, request, workspace]
  );

  const runs = useMemo(() => runsOf(profiles ?? []), [profiles]);
  useEffect(() => {
    if (
      autoPickedStation === null ||
      chosen !== autoPickedStation ||
      profilesStation !== chosen ||
      profiles === null ||
      profilesFailed !== undefined ||
      runs.length > 0
    ) {
      return;
    }
    exhaustedAutoStations.current.add(chosen);
    const nextStation = reached.find(
      (s) => s.id !== chosen && !exhaustedAutoStations.current.has(s.id)
    );
    const saved = request ? undefined : readNewTaskChoice(workspace);
    if (nextStation) {
      setExhaustedToCloud(false);
      setProfiles(null);
      setProfilesStation(null);
      setAutoPickedStation(nextStation.id);
      setChosen(nextStation.id);
      if (saved) restoreSelections(nextStation.id, saved);
    } else {
      setAutoPickedStation(null);
      setExhaustedToCloud(!choiceEditor);
      setChosen(SALIX);
      if (saved) restoreSelections(SALIX, saved);
    }
  }, [
    autoPickedStation,
    choiceEditor,
    chosen,
    profiles,
    profilesFailed,
    profilesStation,
    reached,
    request,
    restoreSelections,
    runs.length,
    workspace,
  ]);
  useEffect(() => {
    if (
      !exhaustedToCloud ||
      choiceEditor ||
      asking ||
      together ||
      pending ||
      chosen !== SALIX ||
      personalLlmAccounts === false
    ) {
      return;
    }
    const nextStation = reached.find((s) => !exhaustedAutoStations.current.has(s.id));
    if (!nextStation) return;
    const saved = request ? undefined : readNewTaskChoice(workspace);
    setExhaustedToCloud(false);
    setProfiles(null);
    setProfilesStation(null);
    setAutoPickedStation(nextStation.id);
    setChosen(nextStation.id);
    if (saved) restoreSelections(nextStation.id, saved);
  }, [
    asking,
    choiceEditor,
    chosen,
    exhaustedToCloud,
    pending,
    personalLlmAccounts,
    reached,
    request,
    restoreSelections,
    together,
    workspace,
  ]);
  const profileCount = new Set(runs.map((r) => r.profile.id)).size;
  const chosenRun = runs.find((r) => runKey(r) === run) ?? runs[0];
  const availableEfforts: readonly string[] = inSandbox
    ? !chosenSandboxRun
      ? []
      : chosenSandboxRun.model
        ? (chosenSandboxRun.efforts ??
          shownModels?.models.find((m) => m.id === chosenSandboxRun.model)?.efforts ??
          [])
        : stationRunEfforts(chosenSandboxRun.runtime, null)
    : inCloud
      ? !chosenCloudModel || chosenCloudModel.id === null
        ? []
        : (chosenCloudModel.efforts ??
          shownModels?.models.find((m) => m.id === chosenCloudModel.id)?.efforts ??
          [])
      : inStillfail
        ? []
        : !chosenRun
          ? []
          : stationRunEfforts(
              chosenRun.profile.runtimes[0],
              chosenRun.model ?? chosenRun.profile.model,
              chosenRun.profile.modelEfforts
            );
  const rawEffort = inSandbox
    ? sandboxEffort
    : inCloud
      ? cloudEffort
      : inStillfail
        ? undefined
        : stationEffort;
  const chosenEffort =
    rawEffort && availableEfforts.includes(rawEffort) ? rawEffort : undefined;
  // A request's card on a Team Workspace offers no computer, so no Add device either (`machineItems`).
  const canAddComputer =
    localMachines &&
    workspace !== "" &&
    !choiceEditor &&
    !(personalLlmAccounts === false && request);
  const machineItems: PropertyChipItem[] = [
    {
      id: SALIX,
      label: messages.station_task_cloud(),
      description: messages.station_task_cloud_hint(),
      leading: <CloudIcon className="size-4" />,
    },
    {
      id: SANDBOX,
      label: messages.coding_sandbox(),
      description: messages.station_task_code_hint(),
      leading: <CodeIcon className="size-4" />,
    },
    // Only the computers reached now are offered; an offline one is seen in Settings › Devices.
    ...(personalLlmAccounts === false && request ? [] : reached).map((s) => {
      // Two computers of one name: each adds a short form of its id, so the person can tell them apart.
      // The person's own computers stand under one heading, after Comma's own places.
      const twin =
        reached.filter((other) => (other.name || other.id) === (s.name || s.id))
          .length > 1;
      const isLocal =
        Boolean(localDeviceId) && deviceOfStation.get(s.id) === localDeviceId;
      const isLegacyCli =
        !isLocal && Boolean(legacyCliStationId) && s.id === legacyCliStationId;
      const stationNoModels =
        personalLlmAccounts !== false &&
        (Boolean(s.noModels) ||
          (profiles !== null &&
            profilesStation === s.id &&
            profilesFailed === undefined &&
            runs.length === 0));
      const subtitle = [
        isLocal
          ? messages.remote_screen_this_computer()
          : isLegacyCli
            ? messages.station_task_machine_legacy_cli()
            : undefined,
        twin && !isLocal && !isLegacyCli ? deviceShortId(s.id) : undefined,
        stationNoModels
          ? s.connectorAuthRequired
            ? messages.station_task_machine_auth_expired()
            : messages.station_task_machine_no_models()
          : undefined,
      ]
        .filter(Boolean)
        .join(" · ");
      return {
        id: s.id,
        label: s.name || s.id,
        leading: <MacbookIcon className="size-4" />,
        group: messages.devices_section(),
        ...(subtitle ? { subtitle } : {}),
      };
    }),
    ...(personalLlmAccounts === false && request ? [] : connectorOnlyDevices).map(
      (d): PropertyChipItem => {
        const twin =
          connectorOnlyDevices.filter(
            (other) => (other.name || other.device_id) === (d.name || d.device_id)
          ).length > 1 ||
          reached.some((s) => (s.name || s.id) === (d.name || d.device_id));
        const needsAccess =
          !!d.station_id && (d.access === "off" || d.access === "read");
        // A Team Workspace's Task runs in its cloud and only works on the computer, so it needs no station there.
        if (teamComputers && !needsAccess)
          return {
            id: `${WORK_DEVICE_PREFIX}${d.device_id}`,
            label: d.name || d.device_id,
            leading: <MacbookIcon className="size-4" />,
            group: messages.devices_section(),
            ...(twin ? { subtitle: deviceShortId(d.device_id) } : {}),
          };
        const subtitle = [
          twin ? deviceShortId(d.device_id) : undefined,
          // A station below Full access reports no Tasks capability, so its user raises Access. Only a station
          // says its access: an old connector (no station_id) gets "read" from allows_operations, yet needs a station.
          needsAccess
            ? messages.station_task_device_needs_access()
            : d.tasks_readiness === "station_outdated"
              ? messages.station_task_device_outdated()
              : messages.station_task_device_needs_station(),
        ]
          .filter(Boolean)
          .join(" · ");
        return {
          id: `${INSTALL_STATION_PREFIX}${d.device_id}`,
          label: d.name || d.device_id,
          leading: <MacbookIcon className="size-4" />,
          group: messages.devices_section(),
          subtitle,
        };
      }
    ),
    ...(!asking && !together && !request
      ? stillfailStations.map((s): PropertyChipItem => {
          const waiting = !s.connectedAt;
          const offline = !waiting && !s.connected;
          const label = s.workspace || s.name || "Monoid";
          const choices = stillfailStationChoices(s);
          if (choices) {
            const chosenHere = chosenStillfailMachine?.deviceId === s.id;
            return {
              id: stillfailMachineKey(s.id),
              label,
              leading: <StillfailProviderLogo className="size-4" />,
              group: messages.devices_section(),
              // Chosen, the row names its station beside it; otherwise how many it has.
              ...(chosenHere
                ? {}
                : {
                    subtitle: messages.plugins_station_count({
                      count: String(choices.length),
                    }),
                  }),
              keepSelectedLabel: true,
              children: choices.map((station) => ({
                id: stillfailMachineKey(s.id, station.id),
                label: station.name,
                chipLabel: label,
                chipNote: station.name,
                chipLeading: <StillfailProviderLogo className="size-4" />,
                ...(station.name === s.station
                  ? { subtitle: messages.station_task_monoid_default_station() }
                  : {}),
              })),
            };
          }
          return {
            id: stillfailMachineKey(s.id),
            label: s.workspace || s.name || "Monoid",
            leading: <StillfailProviderLogo className="size-4" />,
            disabled: waiting || offline,
            group: messages.devices_section(),
            subtitle: waiting
              ? messages.station_task_waiting()
              : offline
                ? messages.station_task_offline()
                : s.station
                  ? messages.plugins_station_via({ station: s.station })
                  : "Monoid",
          };
        })
      : []),
    // Last under Your devices, also with no computer listed: Add device, where the workspace takes a person's computers.
    ...(canAddComputer
      ? [
          {
            id: ADD_COMPUTER,
            label: messages.settings_devices_add(),
            leading: <PlusIcon className="size-4" />,
            group: messages.devices_section(),
          },
        ]
      : []),
  ];
  const branchNames = [
    ...new Set(
      [chosenRepo?.defaultBranch, ...(branches ?? [])].filter((b): b is string => !!b)
    ),
  ];
  const validBase =
    base && (branches === null || branchNames.includes(base)) ? base : undefined;
  const chosenBase = validBase ?? chosenRepo?.defaultBranch ?? branches?.[0];
  const branchItems: DropdownItem[] = branchNames.map((b) => ({
    id: b,
    label: messages.coding_from_branch({ branch: b }),
    leading: <BranchIcon className="size-4" />,
  }));
  const modelNames = new Map<string, string>([
    ...cloudModels.flatMap((m) => (m.id !== null ? [[m.id, m.name] as const] : [])),
    ...(shownModels?.models ?? []).map((m) => [m.id, m.name] as const),
  ]);
  const defaultEffortLabel = messages.settings_providers_picker_default_effort();
  const runItems: PropertyChipItem[] = inSandbox
    ? groupModelFamilyItems(
        sandboxRuns.map((r) => {
          const accountSubtitle =
            sandboxProfileCount > 1 && r.accountId ? r.accountName : undefined;
          const runEfforts = r.model
            ? (r.efforts ??
              shownModels?.models.find((m) => m.id === r.model)?.efforts ??
              [])
            : stationRunEfforts(r.runtime, null);
          return {
            item: wrapWithEffortSubmenu(
              {
                id: sandboxRunKey(r),
                // Its default model goes by the runtime's name.
                label:
                  r.modelName ??
                  r.model ??
                  (r.runtime === "codex"
                    ? messages.coding_runtime_codex()
                    : messages.coding_runtime_claude()),
                leading: <ModelVendorIcon vendor={VENDORS[r.runtime]!} />,
                // The subscription it runs on, where the workspace has more than one.
                ...(accountSubtitle ? { subtitle: accountSubtitle } : {}),
              },
              runEfforts,
              defaultEffortLabel
            ),
            ...(r.model && r.modelFamily
              ? {
                  family: r.modelFamily,
                  groupKey: `${r.runtime} ${r.accountId ?? ""} ${r.modelFamily}`,
                  groupSubtitle: accountSubtitle,
                }
              : {}),
          };
        })
      )
    : inCloud
      ? groupModelFamilyItems(
          cloudModels.map((m) => {
            const isDefault = isCloudWorkspaceDefault(m, cloudSelection);
            const modelEfforts =
              m.id === null
                ? []
                : (m.efforts ??
                  shownModels?.models.find((model) => model.id === m.id)?.efforts ??
                  []);
            return {
              item: wrapWithEffortSubmenu(
                {
                  id: cloudModelKey(m),
                  label: m.id === null ? messages.station_task_builtin_model() : m.name,
                  leading: (
                    <ModelVendorIcon vendor={m.id === null ? "comma" : m.vendor} />
                  ),
                  // The workspace's own choice is marked, as the station and sandbox lists mark theirs.
                  ...(isDefault
                    ? { subtitle: messages.station_task_workspace_default() }
                    : {}),
                },
                modelEfforts,
                defaultEffortLabel
              ),
              ...(m.id !== null && m.family
                ? {
                    family: m.family,
                    groupKey: `${m.vendor} ${m.family}`,
                    pinned: isDefault,
                  }
                : {}),
            };
          })
        )
      : inStillfail
        ? buildStillfailModelItems(chosenStillfail, modelNames, messages)
        : runs.map((r) =>
            wrapWithEffortSubmenu(
              {
                id: runKey(r),
                label: r.model ?? messages.station_task_default_model(),
                leading: (
                  <ModelVendorIcon
                    vendor={VENDORS[r.profile.runtimes[0] ?? ""] ?? "openai"}
                  />
                ),
                // The profile names whose account runs it, where the machine has more than one.
                ...(profileCount > 1 ? { subtitle: r.profile.name } : {}),
              },
              stationRunEfforts(
                r.profile.runtimes[0],
                r.model ?? r.profile.model,
                r.profile.modelEfforts
              ),
              defaultEffortLabel
            )
          );
  // The files go where the Task runs, each as it is added, as the composer's go up. A sandbox Task's (a coding
  // session's or a plain one's) or a Monoid workspace Task's go up as the cloud's do, to the Router chat: its
  // station fetches those its first message names.
  // Hold attachment uploads while an auto-picked local computer is still being probed for runnable profiles
  // so files are never uploaded to a candidate station that gets skipped or falls back to Cloud computer.
  const probingAutoStation =
    autoPickedStation !== null &&
    chosen === autoPickedStation &&
    (profilesStation !== chosen ||
      profiles === null ||
      (profilesFailed === undefined && runs.length === 0));
  const noComputerModels =
    chosen !== undefined &&
    !inCloud &&
    !inSandbox &&
    !inStillfail &&
    !probingAutoStation &&
    profiles !== null &&
    profilesStation === chosen &&
    profilesFailed === undefined &&
    runs.length === 0;
  const chosenStation =
    chosen !== undefined ? stations.find((s) => s.id === chosen) : undefined;
  const computerProblem =
    profilesFailed ??
    (noComputerModels
      ? legacyCliStationId && chosen === legacyCliStationId
        ? messages.station_task_legacy_cli_station_problem()
        : chosenStation?.connectorAuthRequired
          ? messages.station_task_connector_auth_required()
          : messages.station_task_no_models()
      : undefined);
  const files = useTaskAttachments({
    cloud: SALIX,
    place: inSandbox || inStillfail ? SALIX : probingAutoStation ? undefined : chosen,
    workspace,
  });
  // While the Task is being made, its files are those it goes with: none is added or taken away.
  const { attach, remove, retry } = files;
  // A request or Together task goes with its words alone: it takes no files.
  const acceptsFiles = !request && !asking && !together;
  const attachFiles = useCallback(
    (added: Parameters<typeof attach>[0]) => {
      if (!pending && acceptsFiles) attach(added);
    },
    [acceptsFiles, attach, pending]
  );
  const removeFile = useCallback(
    (id: string) => {
      if (!pending) remove(id);
    },
    [pending, remove]
  );
  const retryFile = useCallback(
    (id: string) => {
      if (!pending) retry(id);
    },
    [pending, retry]
  );
  const intake = useFileIntake({ onAttachFiles: attachFiles });
  const { handlePaste } = useFilePaste({
    clipboard: nativePlatformClipboard,
    onPasteFiles: intake.transferFiles,
  });
  const { dropActive, shellDropProps } = useFileDrop(
    acceptsFiles ? intake.transferFiles : undefined
  );
  useUploadFailureToast(
    files.attachments,
    `new-task-upload-error-${useId()}`,
    retryFile,
    removeFile
  );
  const fileTiles = useMemo<AiInputAttachment[]>(
    () =>
      files.attachments.map((attachment) => {
        const meta = attachmentMeta(
          attachment,
          locale,
          messages.chat_uploading(),
          messages.chat_upload_failed()
        );
        return {
          id: attachment.id,
          name: attachment.name,
          onRemove: () => removeFile(attachment.id),
          onRetry: () => retryFile(attachment.id),
          state:
            attachment.status === "failed"
              ? "error"
              : attachment.status === "uploading"
                ? "loading"
                : "ready",
          type: attachment.kind,
          ...(meta ? { meta } : {}),
          ...(attachment.localUrl
            ? attachment.kind === "video"
              ? { mediaSrc: attachment.localUrl }
              : { thumbnailSrc: attachment.localUrl }
            : {}),
        };
      }),
    [files.attachments, locale, messages, removeFile, retryFile]
  );
  const preview = useAttachmentPreview(fileTiles);
  const fileRowRef = useRef<HTMLDivElement>(null);

  const body = text.trim();
  // An edit, or another person, answers what went wrong: it goes.
  useEffect(() => setError(undefined), [text, personId]);
  // A computer chosen takes the Task only while the menu still offers it: one gone offline holds Create back until it
  // is reached again, and stays chosen.
  const chosenOffered = findLeafItem(machineItems, chosen) !== undefined;
  const ready =
    chosen !== undefined &&
    (inSandbox
      ? !!chosenRepo && !!chosenSandboxRun
      : inCloud
        ? !!chosenCloudModel &&
          (!onComputer || (computerDevice !== undefined && chosenOffered))
        : inStillfail
          ? !!chosenStillfail && chosenStillfail.connected
          : !!chosenRun && chosenOffered);
  // A file still uploading goes with the Task, which waits for it; a failed one holds it back.
  const hasContent = body !== "" || (acceptsFiles && files.attachments.length > 0);
  const created = (
    task: { conversationId: string; groupId: string },
    closed = false
  ) => {
    if (!closed) onClose();
    onCreated?.(task);
    const toastId = `station-task-created:${task.conversationId}`;
    const previewText = truncatePreview(body, CREATED_TOAST_WORDS);
    toast.success(() => messages.station_task_created(), {
      id: toastId,
      ...(previewText ? { description: previewText } : {}),
      testId: "new-task-created-toast",
      actions: [
        {
          label: () => messages.chat_task_open(),
          onPress: () => {
            toast.dismiss(toastId);
            void router?.navigate(
              openTaskTarget({
                conversationId: task.conversationId,
                groupId: task.groupId,
                workspaceId: workspace,
              })
            );
          },
        },
      ],
    });
  };
  const send = async () => {
    if ((!chosenTarget && !chosenSwarm) || !canSend || body === "" || pending) return;
    setPending(true);
    setError(undefined);
    try {
      if (chosenSwarm) {
        await call("taskRequests.sendSwarm", {
          org: chosenSwarm.org,
          swarm: chosenSwarm.swarm_id,
          title: Array.from(body.split("\n", 1)[0] ?? body)
            .slice(0, 200)
            .join(""),
          content: body,
          key,
          workspace,
        });
      } else if (chosenTarget) {
        await call("taskRequests.send", {
          grant: chosenTarget.grant_id,
          content: body,
          key,
          workspace,
        });
      }
      if (agentCard) {
        await agentCard.onCompleted({
          kind: "request",
          targetLabel:
            chosenSwarm?.name ?? (chosenTarget ? targetLabel(chosenTarget) : undefined),
        });
        return;
      }
      onClose();
      toast.success(
        messages.task_requests_sent_to({
          name: chosenSwarm?.name ?? (chosenTarget ? targetLabel(chosenTarget) : ""),
        })
      );
    } catch (failure) {
      setError({
        kind: chosenSwarm ? "swarm" : "request",
        failure: requestFailure(failure),
      });
    } finally {
      setPending(false);
    }
  };
  /** What a failed Task says, and whether another try is another Task. */
  const createFailure = (failure: unknown) => {
    const code = (failure as { code?: string }).code;
    const detailReason =
      typeof (failure as { detail?: { reason?: unknown } }).detail?.reason === "string"
        ? (failure as { detail?: { reason?: string } }).detail?.reason
        : undefined;
    const billingError = request
      ? taskRequestAcceptBillingFailure(failure, messages)
      : taskCreateBillingFailure(failure, messages, inSandbox ? "sandbox" : "task");
    const runRefusedMessage = (reason: string | undefined) => {
      switch (reason) {
        case "device_offline":
          return messages.task_run_refused_offline();
        case "device_not_found":
          return messages.station_task_create_station_not_found();
        case "station_outdated":
          return messages.station_task_create_station_outdated();
        case "device_needs_access":
        case "device_needs_station":
          return messages.station_task_create_station_access();
        case "cloud_vm_not_running":
          return messages.task_run_refused_cloud_vm();
        case "cloud_vm_disabled":
        case "cloud_vm_retired":
          return messages.station_task_create_cloud_vm_unavailable();
        case "sandbox_not_running":
          return messages.task_run_refused_sandbox();
        case "unsupported_model":
        case "model_not_offered":
        case "runtime_not_offered":
        case "no_account":
        case "provider_not_connected":
          return messages.station_task_create_model_unavailable();
        default:
          return messages.station_task_create_failed();
      }
    };
    const stationRejected =
      code === "refused" ||
      code === "forbidden" ||
      code === "task_run_refused" ||
      code === "task_request_edit_not_allowed" ||
      (code !== undefined && /^http_4\d\d$/.test(code));
    return {
      // A Task refused is not made: another try is another Task. Any other failure may have made it, so another try
      // keeps the key and gets that Task.
      freshKey:
        !!billingError ||
        stationRejected ||
        code === "machine_offline" ||
        code === "conflict",
      message:
        billingError ??
        (code === "task_run_refused"
          ? runRefusedMessage(detailReason)
          : code === "task_request_edit_not_allowed"
            ? messages.task_requests_edit_not_allowed()
            : code === "machine_offline"
              ? messages.station_task_machine_offline()
              : code === "github_not_connected"
                ? messages.coding_github_not_connected()
                : code === "rate_limited" || code === "http_429"
                  ? messages.station_task_create_rate_limited()
                  : stationRejected
                    ? (refusalMessage(failure) ??
                      coreErrorMessage(failure, messages.station_task_create_failed))
                    : ["timeout", "network", "bad_response"].includes(
                          requestFailure(failure).code ?? ""
                        )
                      ? coreErrorMessage(failure, messages.station_task_create_failed)
                      : messages.station_task_create_failed()),
    };
  };
  const problemMessage = (issue: TaskProblem) => {
    switch (issue.kind) {
      case "length":
        return messages.station_task_too_long();
      case "request":
        return coreErrorMessage(issue.failure, messages.task_requests_failed);
      case "swarm":
        return swarmRequestFailure(issue.failure, messages);
      case "together":
        return startFailure(issue.failure, messages);
      case "create":
        return createFailure(issue.failure).message;
    }
  };
  const error = problem && problemMessage(problem);
  const create = async () => {
    if (asking) return send();
    if (together) return startTogether();
    if (!ready || !hasContent || (acceptsFiles && files.anyFailed) || pending) return;
    setPending(true);
    setError(undefined);
    try {
      if (request) {
        const requestRun: TaskRequestRun | undefined = inSandbox
          ? chosenRepo &&
            chosenSandboxRun && {
              kind: "sandbox",
              repo: {
                owner: chosenRepo.owner,
                name: chosenRepo.name,
                ...(chosenBase ? { baseRef: chosenBase } : {}),
              },
              provider: chosenSandboxRun.runtime,
              ...(chosenSandboxRun.model ? { model: chosenSandboxRun.model } : {}),
              ...(chosenEffort ? { effort: chosenEffort } : {}),
              ...(chosenSandboxRun.accountId
                ? { accountId: chosenSandboxRun.accountId }
                : {}),
            }
          : inCloud
            ? chosenCloudModel
              ? {
                  kind: "cloud",
                  ...(chosenCloudModel.id !== null || chosenCloudModel.explicit
                    ? { model: chosenCloudModel.id }
                    : {}),
                  ...(chosenCloudModel.id !== null && chosenEffort
                    ? { effort: chosenEffort }
                    : {}),
                }
              : undefined
            : chosenRun && chosen !== undefined
              ? {
                  kind: "station",
                  station: deviceOfStation.get(chosen) ?? chosen,
                  provider: chosenRun.profile.runtimes[0]!,
                  ...(chosenRun.model ? { model: chosenRun.model } : {}),
                  ...(chosenEffort ? { effort: chosenEffort } : {}),
                }
              : undefined;
        if (!requestRun) return;
        const accepted = await call("taskRequests.accept", {
          workspace,
          request: request.id,
          run: requestRun,
        });
        if (onAccepted && accepted.task?.group_id) {
          onAccepted({ id: accepted.task.id, group_id: accepted.task.group_id });
          return;
        }
        onClose();
        if (accepted.task?.group_id)
          await router?.navigate(
            openTaskTarget({
              conversationId: accepted.task.id,
              groupId: accepted.task.group_id,
              workspaceId: workspace,
            })
          );
        return;
      }
      const uploads = await files.uploads();
      if (inSandbox) {
        if (!chosenSandboxRun || !chosenRepo) return;
        const start = {
          workspaceId: workspace,
          key,
          text: body,
          ...(uploads.length > 0
            ? { uploads: uploads.map(({ name, path }) => ({ name, path })) }
            : {}),
          repo: {
            owner: chosenRepo.owner,
            name: chosenRepo.name,
            ...(chosenBase ? { baseRef: chosenBase } : {}),
          },
          model: {
            provider: chosenSandboxRun.runtime,
            ...(chosenSandboxRun.model ? { model: chosenSandboxRun.model } : {}),
            ...(chosenEffort ? { effort: chosenEffort } : {}),
          },
          ...(chosenSandboxRun.accountId
            ? { accountId: chosenSandboxRun.accountId }
            : {}),
        };
        // A sandbox takes the longest to start: the window closes now and a toast stands for the Task. A failure's
        // retry makes the same Task again from what it was made from, the files it names included, with its key (so
        // another try is the same Task) unless the Task was refused.
        if (
          composeMessageWithAttachments(body, uploads).length > CODING_START_TEXT_MAX
        ) {
          setError({ kind: "length" });
          return;
        }
        // Edit keeps what it was made from: the words, and the place and model as the window remembers them.
        const edit = () => {
          updateNewTaskChoice(workspace, {
            machine: SANDBOX,
            ...(sandboxRun ? { sandboxRun } : {}),
            ...(chosenEffort ? { sandboxEffort: chosenEffort } : {}),
            repo: repoKey(chosenRepo),
            base: chosenBase ?? null,
          });
          onEditFailed?.(body);
        };
        const previewText = truncatePreview(body, CREATED_TOAST_WORDS);
        const attempt = async (attemptKey: string): Promise<void> => {
          const creatingId = `station-task-creating:${attemptKey}`;
          taskToasts.add(creatingId);
          toast.info(() => messages.station_task_creating(), {
            id: creatingId,
            duration: Number.POSITIVE_INFINITY,
            ...(previewText ? { description: previewText } : {}),
          });
          try {
            const made = await call("coding.start", { ...start, key: attemptKey });
            toast.dismiss(creatingId);
            taskToasts.delete(creatingId);
            created({ conversationId: made.taskId, groupId: made.groupId }, true);
          } catch (failure) {
            toast.dismiss(creatingId);
            taskToasts.delete(creatingId);
            // The account ended or changed under the request: there is no one to tell, and nothing to retry as.
            if ((failure as { code?: string }).code === "signed_out") return;
            const { freshKey } = createFailure(failure);
            const failedId = `station-task-failed:${attemptKey}`;
            taskToasts.add(failedId);
            let retried = false;
            toast.error(() => createFailure(failure).message, {
              id: failedId,
              ...(previewText ? { description: previewText } : {}),
              actions: [
                {
                  label: () => messages.common_retry(),
                  onPress: () => {
                    // A second press while the toast leaves would make a second Task.
                    if (retried) return;
                    retried = true;
                    toast.dismiss(failedId);
                    taskToasts.delete(failedId);
                    void attempt(freshKey ? newKey() : attemptKey);
                  },
                },
                ...(onEditFailed
                  ? [
                      {
                        label: () => messages.station_task_edit(),
                        onPress: () => {
                          if (retried) return;
                          retried = true;
                          toast.dismiss(failedId);
                          taskToasts.delete(failedId);
                          edit();
                        },
                      },
                    ]
                  : []),
              ],
            });
          }
        };
        if (agentCard) {
          const made = await call("coding.start", { ...start, key });
          await agentCard.onCompleted({
            kind: "task",
            conversationId: made.taskId,
            groupId: made.groupId,
            targetLabel: selectedMachineLabel,
            modelLabel: selectedRunLabel,
          });
          return;
        }
        onClose();
        void attempt(key);
        return;
      }
      if (inCloud) {
        const model = chosenCloudModel!;
        const made = await call("chat.startTask", {
          workspaceId: workspace,
          key,
          ...(model.id === null
            ? model.explicit
              ? { model: null }
              : {}
            : {
                model: {
                  id: model.id,
                  name: model.name,
                  ...(chosenEffort ? { effort: chosenEffort } : {}),
                },
              }),
          ...(computerDevice ? { computer: { deviceId: computerDevice } } : {}),
          text: body,
          ...(uploads.length > 0
            ? { uploads: uploads.map(({ name, path }) => ({ name, path })) }
            : {}),
        });
        if (agentCard) {
          await agentCard.onCompleted({
            kind: "task",
            conversationId: made.conversationId,
            groupId: made.groupId,
            targetLabel: selectedMachineLabel,
            modelLabel: selectedRunLabel,
          });
          return;
        }
        created({ conversationId: made.conversationId, groupId: made.groupId });
        return;
      }
      if (inStillfail) {
        if (!chosenStillfail) return;
        const made = await call("chat.startTask", {
          workspaceId: workspace,
          key,
          stillfail: {
            deviceId: chosenStillfail.id,
            ...(chosenStillfailStation ? { station: chosenStillfailStation.id } : {}),
            ...(chosenStillfailRun?.provider
              ? {
                  provider: chosenStillfailRun.provider,
                  ...(chosenStillfailRun.model
                    ? { model: chosenStillfailRun.model }
                    : {}),
                }
              : {}),
          },
          text: body,
          ...(uploads.length > 0
            ? { uploads: uploads.map(({ name, path }) => ({ name, path })) }
            : {}),
        });
        if (agentCard) {
          await agentCard.onCompleted({
            kind: "task",
            conversationId: made.conversationId,
            groupId: made.groupId,
            targetLabel: selectedMachineLabel,
            modelLabel: selectedRunLabel,
          });
          return;
        }
        created({ conversationId: made.conversationId, groupId: made.groupId });
        return;
      }
      if (!chosenRun || chosen === undefined) return;
      const made = await call("stations.newTask", {
        key,
        profile: chosenRun.profile.id,
        runtime: chosenRun.profile.runtimes[0]!,
        station: chosen,
        text: body,
        workspace,
        ...(chosenRun.model ? { model: chosenRun.model } : {}),
        ...(chosenEffort ? { effort: chosenEffort } : {}),
        ...(uploads.length > 0 ? { attachments: uploads } : {}),
      });
      if (agentCard) {
        await agentCard.onCompleted({
          kind: "task",
          conversationId: made.conversationId,
          groupId: made.groupId,
          targetLabel: selectedMachineLabel,
          modelLabel: selectedRunLabel,
        });
        return;
      }
      created({ conversationId: made.conversationId, groupId: made.groupId });
    } catch (failure) {
      const { freshKey } = createFailure(failure);
      if (freshKey) setKey(newKey());
      setError({ kind: "create", failure: taskFailure(failure) });
    } finally {
      setPending(false);
    }
  };

  // ⌘↵ (Ctrl+↵ outside macOS) submits from the message or any focused control inside the window; ↵ alone is a new line.
  const submitOnModEnter = (event: ReactKeyboardEvent<HTMLElement>) => {
    if (event.key !== "Enter" || !(event.metaKey || event.ctrlKey)) return;
    if (event.altKey || event.shiftKey || event.defaultPrevented) return;
    if (isImeKeyEvent(event.nativeEvent)) return;
    if (event.target instanceof Node && !event.currentTarget.contains(event.target))
      return;
    event.preventDefault();
    submit();
  };

  const selectedMachineValue =
    chosenStillfail && chosenStillfailStation
      ? stillfailMachineKey(chosenStillfail.id, chosenStillfailStation.id)
      : chosen;
  const selectedMachineItem = findLeafItem(machineItems, selectedMachineValue);
  const selectedMachineLabel =
    selectedMachineItem?.chipLabel ?? selectedMachineItem?.label;
  const selectedRunValue = inSandbox
    ? chosenSandboxRun
      ? withEffortId(sandboxRunKey(chosenSandboxRun), chosenEffort)
      : undefined
    : inCloud
      ? chosenCloudModel
        ? withEffortId(cloudModelKey(chosenCloudModel), chosenEffort)
        : undefined
      : inStillfail
        ? chosenStillfailRun
          ? stillfailRunKey(chosenStillfailRun)
          : undefined
        : chosenRun
          ? withEffortId(runKey(chosenRun), chosenEffort)
          : undefined;
  const selectedRunItem = findLeafItem(runItems, selectedRunValue);
  const selectedRunLabel = selectedRunItem?.chipLabel ?? selectedRunItem?.label;

  // `/new-task` remembers what its card makes and where and on what it runs, as the window remembers a place and a model
  // once they are picked: the card when the person keeps its box ticked, the settings' editor at each pick (its place
  // and model as the window's are; what it makes and whom it goes to below).
  const [remember, setRemember] = useState(rememberChoices);
  const onMachine = !asking && !together;
  const rememberCurrentChoice = () => {
    updateNewTaskChoice(workspace, {
      slashKind: together ? "together" : asking ? "request" : "task",
      ...(asking && target ? { slashTargetGrantId: target } : {}),
      ...(together && person ? { slashPersonId: person.id } : {}),
      ...(onMachine && selectedMachineValue ? { machine: selectedMachineValue } : {}),
      ...(onMachine && inSandbox && chosenSandboxRun
        ? {
            sandboxRun: sandboxRunKey(chosenSandboxRun),
            sandboxEffort: chosenEffort ?? null,
            ...(chosenRepo ? { repo: repoKey(chosenRepo) } : {}),
            base: chosenBase ?? null,
          }
        : {}),
      ...(onMachine && !inSandbox && inCloud && chosenCloudModel
        ? {
            cloudModel: cloudModelKey(chosenCloudModel),
            cloudEffort: chosenEffort ?? null,
          }
        : {}),
      ...(onMachine && inStillfail && stillfailDeviceId && chosenStillfailRun
        ? {
            stillfailRuns: { [stillfailDeviceId]: stillfailRunKey(chosenStillfailRun) },
          }
        : {}),
      ...(onMachine && !inSandbox && !inCloud && !inStillfail && chosen && chosenRun
        ? {
            stationRuns: { [chosen]: runKey(chosenRun) },
            stationEfforts: { [chosen]: chosenEffort ?? null },
          }
        : {}),
    });
  };
  // Making it from the card: a ticked box remembers these choices, and turns remembering on; an unticked one turns it off.
  const submit = () => {
    // The settings' editor makes nothing.
    if (choiceEditor) return;
    if (agentCard && !submitDisabled) {
      if (remember !== rememberChoices)
        void clientSettings?.update({ slashNewTaskRemember: remember });
      if (remember) rememberCurrentChoice();
    }
    void create();
  };

  // The settings' editor of `/new-task`'s choices remembers whom it goes to as it is picked.
  const pickTarget = (next: string) => {
    setTarget(next);
    if (choiceEditor) updateNewTaskChoice(workspace, { slashTargetGrantId: next });
  };
  const pickPerson = (next: string) => {
    setPerson(next);
    if (choiceEditor) updateNewTaskChoice(workspace, { slashPersonId: next });
  };
  // Where it runs leads the title, as the team leads Linear's New issue; a request's, whom it goes to.
  // The place leads as a chip as the title does, and a long name is cut short rather than widening the window.
  // On the chat's New task card each choice is a form field instead: its label over a select trigger.
  const placeChip = (field: boolean) =>
    together ? (
      <PropertyChip
        chevron={!field}
        disabled={pending || personItems.length === 0}
        items={personItems}
        label={
          field
            ? messages.agent_request_task_create_with()
            : messages.people_add_people()
        }
        loading={people === null}
        onChange={pickPerson}
        onKeyDown={submitOnModEnter}
        field={field}
        tone="raised"
        truncate
        value={person?.id}
      />
    ) : asking ? (
      // With company Swarms, the person's own recipients and each organization's Swarms are listed under their names.
      <PropertyChip
        chevron={!field}
        disabled={pending || targetItems.length === 0}
        items={targetItems}
        label={messages.task_requests_recipient()}
        loading={targets === null}
        onChange={pickTarget}
        onKeyDown={submitOnModEnter}
        field={field}
        hint={field ? chosenSwarm?.group : undefined}
        tone="raised"
        truncate
        value={target}
      />
    ) : (
      <PropertyChip
        chevron={!field}
        disabled={pending}
        items={machineItems}
        label={messages.station_task_machine()}
        loading={!known || chosen === undefined}
        onChange={selectMachine}
        onKeyDown={submitOnModEnter}
        field={field}
        truncate
        value={selectedMachineValue}
      />
    );
  const hasAnyLocalDevice =
    stations.length > 0 ||
    connectorOnlyDevices.length > 0 ||
    stillfailStations.length > 0;
  // Where the person may send requests, the top bar offers Request / Together alongside pinned Cloud targets.
  const canSwitchKind =
    !request &&
    (asking ||
      together ||
      (targets?.length ?? 0) > 0 ||
      swarms.length > 0 ||
      (peopleEnabled && (people?.length ?? 0) > 0));
  const kindItems: { id: Kind; label: string }[] = [
    { id: "task", label: messages.station_task_new() },
    { id: "request", label: messages.station_task_new_request() },
    ...(peopleEnabled
      ? [{ id: "together" as const, label: messages.people_task_together() }]
      : []),
  ];
  const selectKind = (next: string) => {
    if (next !== "task" && next !== "request" && next !== "together") return;
    // From a request to its person: the Task together is with them.
    if (next === "together" && kind === "request" && chosenTarget?.workspace.owner)
      setPerson(chosenTarget.workspace.owner.id);
    setKind(next);
    setError(undefined);
    if (choiceEditor)
      updateNewTaskChoice(workspace, {
        slashKind: next,
        ...(next === "request" && target ? { slashTargetGrantId: target } : {}),
        ...(next === "together"
          ? {
              slashPersonId:
                (kind === "request" && chosenTarget?.workspace.owner?.id) ||
                person?.id ||
                undefined,
            }
          : {}),
      });
  };
  const cloudMachineItems = machineItems.filter(
    (item) => item.id === SALIX || item.id === SANDBOX
  );
  const localMachineItems = machineItems.filter(
    (item) => item.id !== SALIX && item.id !== SANDBOX && item.id !== ADD_COMPUTER
  );
  const activeLocalItem = localMachineItems.find(
    (item) =>
      !asking &&
      !together &&
      (selectedMachineValue === item.id ||
        (item.children?.some((c) => c.id === selectedMachineValue) ?? false))
  );
  const localTabItem =
    activeLocalItem ?? localMachineItems.find((item) => !item.disabled) ?? undefined;
  const pickMachineTab = (id: string) => {
    if (pending) return;
    if (asking || together) selectKind("task");
    selectMachine(id);
  };
  const taskCloudActive = !asking && !together && selectedMachineValue === SALIX;
  const codeActive = !asking && !together && selectedMachineValue === SANDBOX;
  const title = (
    <div className="flex shrink-0 items-center gap-xs">
      <Button
        aria-pressed={taskCloudActive}
        className={propertyChipClass(taskCloudActive ? "pill" : "ghost")}
        hierarchy="secondary-gray"
        iconLeading={<ListChecksIcon className="size-3.5" />}
        isDisabled={pending}
        onKeyDown={submitOnModEnter}
        onPress={() => pickMachineTab(SALIX)}
        size="small"
      >
        Task
      </Button>
      {canSwitchKind ? (
        <>
          <Tooltip content={messages.station_task_request_tooltip()} placement="top">
            <Button
              aria-pressed={asking}
              className={propertyChipClass(asking ? "pill" : "ghost")}
              hierarchy="secondary-gray"
              iconLeading={<NoteTextIcon className="size-3.5" />}
              isDisabled={pending}
              onKeyDown={submitOnModEnter}
              onPress={() => selectKind("request")}
              size="small"
            >
              Request
            </Button>
          </Tooltip>
          {peopleEnabled ? (
            <Tooltip content={messages.station_task_group_tooltip()} placement="top">
              <Button
                aria-pressed={together}
                className={propertyChipClass(together ? "pill" : "ghost")}
                hierarchy="secondary-gray"
                iconLeading={<BubblesIcon className="size-3.5" />}
                isDisabled={pending}
                onKeyDown={submitOnModEnter}
                onPress={() => selectKind("together")}
                size="small"
              >
                Group
              </Button>
            </Tooltip>
          ) : null}
        </>
      ) : null}
      {codeActive ? (
        <Button
          aria-pressed
          className={propertyChipClass("pill")}
          hierarchy="secondary-gray"
          iconLeading={<CodeIcon className="size-3.5" />}
          isDisabled={pending}
          onKeyDown={submitOnModEnter}
          onPress={() => pickMachineTab(SANDBOX)}
          size="small"
        >
          {messages.coding_sandbox()}
        </Button>
      ) : null}
    </div>
  );
  const titleLeading = request ? (
    placeChip(false)
  ) : (
    <>
      {localTabItem ? (
        (() => {
          const active =
            !asking &&
            !together &&
            (selectedMachineValue === localTabItem.id ||
              (localTabItem.children?.some((c) => c.id === selectedMachineValue) ??
                false));
          return (
            <Button
              aria-pressed={active}
              className={cx(
                propertyChipClass(active ? "pill" : "ghost"),
                "max-w-36 truncate"
              )}
              hierarchy="secondary-gray"
              iconLeading={localTabItem.leading}
              isDisabled={pending || Boolean(localTabItem.disabled)}
              onKeyDown={submitOnModEnter}
              onPress={() => pickMachineTab(localTabItem.id)}
              size="small"
            >
              {localTabItem.label}
            </Button>
          );
        })()
      ) : !hasAnyLocalDevice ? (
        <Button
          className={propertyChipClass("ghost")}
          hierarchy="secondary-gray"
          iconLeading={<MacbookIcon className="size-3.5" />}
          isDisabled={pending}
          onKeyDown={submitOnModEnter}
          onPress={() => setAddingComputer(true)}
          size="small"
        >
          {messages.settings_devices_add()}
        </Button>
      ) : null}
      <DialogTrigger isOpen={moreOpen} onOpenChange={setMoreOpen}>
        <Button
          aria-label={messages.station_task_machine()}
          className={propertyChipClass("ghost")}
          hierarchy="secondary-gray"
          iconLeading={<MoreHorizontalIcon className="size-3.5" />}
          isDisabled={pending}
          onKeyDown={submitOnModEnter}
          size="small"
        />
        <Popover
          className="z-50 w-80 rounded-2xl border-[0.5px] border-primary bg-popup-primary p-sm shadow-lg outline-none"
          offset={6}
          placement="bottom start"
        >
          <div
            aria-label={messages.station_task_machine()}
            className="flex flex-col gap-xxs"
            onBlur={(e) => {
              if (!e.currentTarget.contains(e.relatedTarget as Node | null))
                setMoreHint(null);
            }}
            onMouseLeave={() => setMoreHint(null)}
            onMouseOut={(e) => {
              if (!e.currentTarget.contains(e.relatedTarget as Node | null))
                setMoreHint(null);
            }}
            onPointerLeave={() => setMoreHint(null)}
            ref={moreMenuRef}
            role="menu"
            tabIndex={-1}
          >
            <div className="px-sm py-xs text-xs font-medium text-tertiary">
              {messages.compute_location_cloud()}
            </div>
            {cloudMachineItems.map((item) => {
              const checked = !asking && !together && selectedMachineValue === item.id;
              return (
                <button
                  aria-checked={checked}
                  aria-label={item.label}
                  className="flex h-8 w-full min-w-0 cursor-pointer items-center gap-md rounded-lg px-sm text-left text-sm font-medium text-primary hover:bg-secondary-hover"
                  key={item.id}
                  onClick={() => {
                    setMoreOpen(false);
                    setMoreHint(null);
                    pickMachineTab(item.id);
                  }}
                  onMouseEnter={() => setMoreHint(item.description ?? null)}
                  onMouseLeave={() => setMoreHint(null)}
                  onPointerEnter={() => setMoreHint(item.description ?? null)}
                  onPointerLeave={() => setMoreHint(null)}
                  role="menuitemradio"
                  type="button"
                >
                  <span
                    className={cx(
                      "shrink-0",
                      checked ? "text-primary" : "text-secondary"
                    )}
                  >
                    {item.leading}
                  </span>
                  <span className="min-w-0 flex-1 truncate">{item.label}</span>
                  {checked ? (
                    <CheckIcon className="size-4 shrink-0 text-primary" />
                  ) : null}
                </button>
              );
            })}
            <div className="my-xs h-px bg-border-secondary" />
            <fieldset
              aria-label={messages.devices_section()}
              className="m-0 flex flex-col gap-xxs border-0 p-0"
            >
              <div className="px-sm py-xs text-xs font-medium text-tertiary">
                {messages.compute_location_local()}
              </div>
              {localMachineItems.map((item) => {
                const checked =
                  !asking &&
                  !together &&
                  (selectedMachineValue === item.id ||
                    (item.children?.some((c) => c.id === selectedMachineValue) ??
                      false));
                return (
                  <div className="flex flex-col" key={item.id}>
                    <button
                      aria-checked={checked}
                      aria-disabled={item.disabled ? "true" : undefined}
                      aria-label={item.label}
                      className={cx(
                        "flex h-8 w-full min-w-0 items-center gap-md rounded-lg px-sm text-left text-sm font-medium",
                        item.disabled
                          ? "cursor-default text-quaternary"
                          : "cursor-pointer text-primary hover:bg-secondary-hover"
                      )}
                      disabled={Boolean(item.disabled)}
                      onClick={() => {
                        if (item.disabled) return;
                        setMoreOpen(false);
                        pickMachineTab(item.id);
                      }}
                      role="menuitemradio"
                      type="button"
                    >
                      <span
                        className={cx(
                          "shrink-0",
                          item.disabled
                            ? "text-quaternary"
                            : checked
                              ? "text-primary"
                              : "text-secondary"
                        )}
                      >
                        {item.leading}
                      </span>
                      <span className="min-w-0 flex-1 truncate">{item.label}</span>
                      {item.subtitle ? (
                        <span
                          className="max-w-[60%] shrink-0 truncate text-xs font-normal text-quaternary"
                          title={item.subtitle}
                        >
                          {item.subtitle}
                        </span>
                      ) : null}
                      {checked ? (
                        <CheckIcon className="size-4 shrink-0 text-primary" />
                      ) : null}
                    </button>
                    {item.children?.length ? (
                      <div className="flex flex-col ps-2xl">
                        {item.children.map((child) => {
                          const childChecked =
                            !asking && !together && selectedMachineValue === child.id;
                          return (
                            <button
                              aria-checked={childChecked}
                              aria-disabled={child.disabled ? "true" : undefined}
                              aria-label={child.label}
                              className={cx(
                                "flex h-7 min-w-0 items-center gap-sm rounded-lg px-sm text-left text-xs font-medium",
                                child.disabled
                                  ? "cursor-default text-quaternary"
                                  : "cursor-pointer text-secondary hover:bg-secondary-hover hover:text-primary"
                              )}
                              disabled={Boolean(child.disabled)}
                              key={child.id}
                              onClick={() => {
                                if (child.disabled) return;
                                setMoreOpen(false);
                                pickMachineTab(child.id);
                              }}
                              role="menuitemradio"
                              type="button"
                            >
                              <span className="min-w-0 flex-1 truncate">
                                {child.label}
                              </span>
                              {childChecked ? (
                                <CheckIcon className="size-3.5 shrink-0 text-primary" />
                              ) : null}
                            </button>
                          );
                        })}
                      </div>
                    ) : null}
                  </div>
                );
              })}
              <button
                className="flex h-8 w-full cursor-pointer items-center gap-md rounded-lg px-sm text-left text-sm font-medium text-primary hover:bg-secondary-hover"
                onClick={() => {
                  setMoreOpen(false);
                  setAddingComputer(true);
                }}
                role="menuitem"
                type="button"
              >
                <MacbookIcon className="size-4 shrink-0 text-secondary" />
                <span>{messages.settings_devices_add()}...</span>
              </button>
            </fieldset>
          </div>
          {moreHint ? (
            <div
              className="pointer-events-none absolute top-0 left-full ms-sm w-56"
              role="tooltip"
            >
              <TooltipBubble
                content={<span className="whitespace-normal">{moreHint}</span>}
              />
            </div>
          ) : null}
        </Popover>
      </DialogTrigger>
    </>
  );
  // What runs it: a coding session's repository and base branch, and the model. Raised in the window's footer.
  const repoChips = (field: boolean) => (
    <>
      <CodingRepoPicker
        disabled={pending}
        hasMoreRepos={moreRepos}
        loadMoreReposFailed={loadMoreReposFailed}
        loading={repos === null && !reposFailed}
        loadingMoreRepos={loadingMoreRepos}
        onChange={selectRepo}
        onLoadMoreRepos={loadMoreRepos}
        field={field}
        repos={repos}
        triggerClassName={propertyChipClass("raised")}
        value={chosenRepo}
        workspace={workspace}
      />
      <PropertyChip
        disabled={pending || branchItems.length === 0}
        items={branchItems}
        label={messages.coding_base_branch()}
        loading={!!branchRepo && branches === null}
        field={field}
        onChange={selectBase}
        tone="raised"
        value={chosenBase}
      />
    </>
  );
  const runChip = (field: boolean) => (
    <PropertyChip
      disabled={pending || runItems.length === 0}
      field={field}
      items={runItems}
      label={messages.station_task_model()}
      loading={
        chosen === undefined || inStillfail
          ? false
          : inSandbox || inCloud
            ? !shownModels?.catalog && !shownModels?.error
            : profiles === null && !profilesFailed
      }
      onChange={
        inSandbox
          ? selectSandboxRun
          : inCloud
            ? selectCloudModel
            : inStillfail
              ? selectStillfailRun
              : selectRun
      }
      tone="raised"
      value={selectedRunValue}
    />
  );
  const decline = () => {
    if (!request || pending) return;
    setPending(true);
    setError(undefined);
    void call("taskRequests.decline", { workspace, request: request.id }).then(
      () => {
        setPending(false);
        onClose();
      },
      (failure: unknown) => {
        setPending(false);
        setError({ kind: "request", failure: requestFailure(failure) });
      }
    );
  };
  const togetherDisabled = pending || !person || body === "";
  const sendDisabled = pending || !canSend || body === "";
  const createDisabled =
    pending || !ready || !hasContent || (acceptsFiles && files.anyFailed);
  const submitDisabled = together
    ? togetherDisabled
    : asking
      ? sendDisabled
      : createDisabled;

  // With `/new-task`'s choices remembered, its card makes the Task by itself once they all hold here: the kind, whom it
  // goes to, the machine (online, or the cloud or a sandbox) and its model. Until then, or when one is gone (an offline
  // machine, a person no longer listed), it is the card to answer, as is one the person has touched; a failure shows
  // on it. Each request is made at most once (`autoCreatedRequests`).
  const autoStopped = useRef(false);
  const autoRequest =
    agentCard && rememberChoices && slashChoice ? agentCard.requestId : undefined;
  const rememberedRunHolds = inSandbox
    ? !sandboxRun ||
      (!!chosenSandboxRun && sandboxRunKey(chosenSandboxRun) === sandboxRun)
    : inCloud
      ? !cloudModel ||
        (!!chosenCloudModel && cloudModelKey(chosenCloudModel) === cloudModel)
      : inStillfail
        ? !stillfailRun ||
          (!!chosenStillfailRun && stillfailRunKey(chosenStillfailRun) === stillfailRun)
        : !run || (!!chosenRun && runKey(chosenRun) === run);
  const rememberedHolds =
    !!slashChoice &&
    !submitDisabled &&
    (slashChoice.slashKind ?? "task") ===
      (together ? "together" : asking ? "request" : "task") &&
    (together
      ? person?.id === slashChoice.slashPersonId
      : asking
        ? target === slashChoice.slashTargetGrantId
        : (!slashChoice.machine || selectedMachineValue === slashChoice.machine) &&
          rememberedRunHolds);
  const autoCreate = useEffectEvent(() => void create());
  useEffect(() => {
    if (!autoRequest || !rememberedHolds || autoStopped.current) return;
    if (autoCreatedRequests.has(autoRequest)) return;
    autoCreatedRequests.add(autoRequest);
    autoCreate();
  }, [autoRequest, rememberedHolds]);
  const form = (
    <>
      {/* Nested composer card inside the outer chrome; the drop overlay covers the whole card. */}
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- ⌘↵ / Ctrl+↵ submits the window from any control inside it */}
      <div
        className={cx(dialogComposerCard, "relative")}
        data-drop-active={dropActive ? "true" : undefined}
        data-testid="new-station-task"
        onKeyDown={submitOnModEnter}
        {...shellDropProps}
      >
        {intake.fileInput}
        <textarea
          aria-label={messages.station_task_first_message()}
          aria-readonly={request ? true : undefined}
          ref={messageRef}
          className={cx(
            "min-h-[calc(var(--text-sm--line-height)*4)] w-full resize-none border-0 bg-transparent p-0 text-sm outline-none placeholder:text-placeholder",
            request ? "cursor-default text-disabled" : "text-primary"
          )}
          onChange={(event) => {
            if (!request) setText(event.target.value);
          }}
          readOnly={Boolean(request) || pending}
          onPaste={acceptsFiles ? handlePaste : undefined}
          placeholder={messages.station_task_first_message()}
          value={text}
        />
        {request || asking || together ? null : (
          <AiInputAttachmentRow
            attachments={fileTiles}
            onRemove={(attachment) => removeFile(attachment.id)}
            preview={preview}
            rowRef={fileRowRef}
          />
        )}
        {error ? (
          // What went wrong, in words, until the person closes it or edits (as People says it). The icon and the
          // close button sit on the first line when the words wrap: each starts in a box as tall as the button.
          <div
            className="flex w-full items-start gap-xs rounded-lg bg-utility-error-50 py-xs ps-md pe-xs text-left text-xs text-error-primary"
            role="alert"
          >
            <span aria-hidden className="flex h-3xl shrink-0 items-center">
              <ExclamationTriangleIcon className="size-3.5" />
            </span>
            <span className="min-w-0 flex-1 py-[calc((var(--spacing-3xl)-1lh)/2)]">
              {error}
            </span>
            <CloseButton
              aria-label={messages.people_close()}
              className="text-error-primary"
              onPress={() => setError(undefined)}
              size="md"
            />
          </div>
        ) : !asking &&
          !together &&
          (noSandboxRun || computerProblem || (inSandbox && reposFailed)) ? (
          <p className="m-0 text-sm text-error-primary" role="alert">
            {noSandboxRun
              ? messages.coding_no_sandbox_runtime()
              : inSandbox
                ? reposFailed
                : computerProblem}
          </p>
        ) : null}
        {asking && chosenSwarm ? (
          <p
            className="m-0 min-w-0 break-words text-xs text-secondary"
            data-testid="swarm-request-destination"
          >
            <span className="font-medium">{chosenSwarm.name}</span>
            <br />
            {chosenSwarm.group}
          </p>
        ) : null}
        {/* Its files/model (New task) or recipient/collaborator with avatar (Request / Together) on the left; circular send button on the right. */}
        <div className="flex min-h-8 items-center gap-md">
          {together || asking ? (
            placeChip(false)
          ) : (
            <>
              {request ? null : (
                <AriaButton
                  aria-label={messages.chat_add_attachment()}
                  // The Inbox toolbar's button, as tall as the chips beside it.
                  className={cx(
                    taskToolbarIconButtonClassName,
                    "size-[calc(var(--spacing-3xl)+var(--spacing-xs))] shadow-none [&_svg]:size-4"
                  )}
                  data-testid="new-station-task-attach"
                  isDisabled={pending}
                  onPress={() => void intake.attachPress?.()}
                >
                  <PaperclipIcon />
                </AriaButton>
              )}
              {/* A coding session picks its repository. */}
              {inSandbox ? repoChips(false) : null}
              {runChip(false)}
            </>
          )}
          <div className="ml-auto flex items-center gap-md">
            {request ? (
              <>
                {/* Declining is the quiet choice: no stroke or shadow, its hover only. */}
                <Button
                  hierarchy="tertiary-gray"
                  isDisabled={pending}
                  onPress={decline}
                  size="small"
                >
                  {messages.task_requests_decline()}
                </Button>
                <Button
                  adornmentTrailing={
                    <DialogShortcutIcon
                      shortcut="mod+enter"
                      tone={createDisabled ? "disabled" : "onPrimary"}
                    />
                  }
                  hierarchy="primary"
                  {...(pending
                    ? { iconLeading: <LoadingCircleIcon className="animate-spin" /> }
                    : {})}
                  isDisabled={createDisabled}
                  onPress={() => void create()}
                  size="small"
                >
                  {messages.task_requests_accept()}
                </Button>
              </>
            ) : (
              <Button
                adornmentTrailing={
                  <DialogShortcutIcon
                    shortcut="mod+enter"
                    tone={submitDisabled ? "disabled" : "onPrimary"}
                  />
                }
                className="ml-auto shrink-0 disabled:border-transparent disabled:bg-ai-input-panel-bg-disabled"
                hierarchy="primary"
                {...(pending
                  ? { iconLeading: <LoadingCircleIcon className="animate-spin" /> }
                  : {})}
                isDisabled={submitDisabled}
                onPress={() =>
                  void (together ? startTogether() : asking ? send() : create())
                }
                size="small"
              >
                {together || asking
                  ? messages.common_send()
                  : selectedMachineValue != null &&
                      selectedMachineValue !== SALIX &&
                      selectedMachineValue !== SANDBOX
                    ? messages.common_create()
                    : messages.station_task_create()}
              </Button>
            )}
          </div>
        </div>
        <AiInputDropOverlay
          active={dropActive}
          subtitle={messages.ui_ai_drop_types_hint()}
          title={messages.ui_ai_drop_anything_here()}
        />
        <AiInputImagePreview {...preview.dialogProps} />
        <AiInputVideoPreview {...preview.videoDialogProps} />
      </div>
    </>
  );

  // What `/new-task` makes and where and on what it runs, as its card and the settings' editor of its choices list them:
  // the kind as their title, then a quiet label and a menu for each choice.
  const slashChoices = (
    <>
      <div className="comma-agent-card-task-head">
        {canSwitchKind ? (
          <MenuTrigger>
            <SelectFieldTrigger
              aria-label={messages.station_task_kind()}
              isDisabled={pending}
              onKeyDown={submitOnModEnter}
              title
            >
              {kindItems.find((item) => item.id === kind)?.label}
            </SelectFieldTrigger>
            <MenuPopover placement="bottom start">
              <Menu
                aria-label={messages.station_task_kind()}
                className={propertyMenuMaxWidthClass}
                disallowEmptySelection
                onSelectionChange={(keys) => {
                  if (keys === "all") return;
                  const [chosenKind] = Array.from(keys);
                  if (chosenKind !== undefined) selectKind(String(chosenKind));
                }}
                selectedKeys={[kind]}
                selectionMode="single"
              >
                {kindItems.map((item) => (
                  <MenuItem
                    id={item.id}
                    key={item.id}
                    selectionIndicator="check"
                    textValue={item.label}
                  >
                    <span className="text-primary">{item.label}</span>
                  </MenuItem>
                ))}
              </Menu>
            </MenuPopover>
          </MenuTrigger>
        ) : (
          <span className="comma-agent-card-title">{messages.station_task_new()}</span>
        )}
      </div>
      <div className="comma-agent-card-task-form">
        {placeChip(true)}
        {!asking && !together && inSandbox ? repoChips(true) : null}
        {!asking && !together ? runChip(true) : null}
      </div>
    </>
  );

  const addComputer = addingComputer ? (
    <AddComputerDialog workspace={workspace} onClose={closeAddComputer} />
  ) : null;

  if (choiceEditor)
    return (
      <div className="comma-new-task-choices" data-testid="new-task-choices">
        {slashChoices}
      </div>
    );

  if (agentCard) {
    // In the conversation the card is a small property list under its title, narrower than a question's card: its few
    // short values need no more. Its title is what it makes, a choice as the New task window's title is; under it,
    // where it goes (or to whom) and what runs it, each a quiet label and its value's menu. The person's message right
    // above holds the words, so they name the card without being shown twice. Nothing counts down: the person asked.
    const inlineError =
      error ??
      agentCard.cancelError ??
      (!asking && !together
        ? noSandboxRun
          ? messages.coding_no_sandbox_runtime()
          : inSandbox
            ? reposFailed
            : computerProblem
        : undefined);
    const inlineDisabled = together
      ? togetherDisabled
      : asking
        ? sendDisabled
        : createDisabled;
    return (
      <AgentCard
        compact
        state="pending"
        testId="agent-request-card"
        titleId={agentCard.titleId}
      >
        {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- ⌘↵ / Ctrl+↵ submits the card from any control inside it */}
        <div
          className="comma-agent-card-task"
          data-testid="new-station-task"
          onKeyDown={submitOnModEnter}
          // The person's own touch makes the card theirs: remembered choices no longer make the Task by themselves.
          onKeyDownCapture={() => {
            autoStopped.current = true;
          }}
          onPointerDownCapture={() => {
            autoStopped.current = true;
          }}
        >
          <p className="sr-only" id={agentCard.titleId}>
            {body || messages.agent_request_task_create_title()}
          </p>
          {slashChoices}
          {inlineError ? (
            <p className="comma-agent-card-note text-error-primary" role="alert">
              {inlineError}
            </p>
          ) : null}
          <AgentCardFoot
            lead={
              <Checkbox
                checked={remember}
                disabled={pending}
                label={
                  <span className="text-xs font-normal">
                    {messages.agent_request_task_create_remember()}
                  </span>
                }
                onChange={(event) => setRemember(event.target.checked)}
                size="sm"
              />
            }
            actions={
              <>
                <Button
                  hierarchy="tertiary-gray"
                  isDisabled={pending || agentCard.cancelling === true}
                  onPress={agentCard.onCancel}
                  size="small"
                >
                  {messages.agent_request_task_create_cancel()}
                </Button>
                <Button
                  hierarchy="primary"
                  {...(pending
                    ? { iconLeading: <LoadingCircleIcon className="animate-spin" /> }
                    : {})}
                  isDisabled={inlineDisabled}
                  onPress={submit}
                  size="small"
                >
                  {together
                    ? messages.station_task_together_start()
                    : asking
                      ? messages.task_requests_send()
                      : messages.station_task_create()}
                </Button>
              </>
            }
          />
        </div>
        {addComputer}
      </AgentCard>
    );
  }

  if (request)
    return (
      <section
        aria-label={request.title}
        // Where the Task's message box would be: as wide as it.
        className={cx(dialogComposerShell, "w-full")}
        data-testid="task-request-card"
      >
        <DialogPanel
          title={undefined}
          titleLeading={titleLeading}
          titleTrailing={request.sender}
          variant="composer"
          activeTabKey={undefined}
        >
          {form}
        </DialogPanel>
        {addComputer}
      </section>
    );

  return (
    <Dialog
      aria-label={messages.station_task_new()}
      activeTabKey={
        together ? "together" : asking ? "request" : (selectedMachineValue ?? SALIX)
      }
      isOpen
      showCloseButton
      title={title}
      titleLeading={titleLeading}
      variant="composer"
      onOpenChange={(open) => {
        if (!open && !pending) onClose();
      }}
    >
      {form}
      {addComputer}
    </Dialog>
  );
}
