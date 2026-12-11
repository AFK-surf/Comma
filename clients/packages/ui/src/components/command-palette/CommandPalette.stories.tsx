import type { Meta, StoryObj } from "@storybook/react-vite";
import { useEffect, useMemo, useRef, useState } from "react";
import { fn } from "storybook/test";
import { uiClock, type CancelUiTimer } from "../../clock";
import { spacing } from "../../tokens";
import {
  ChatPanelMessageItem,
  CircleCheckIcon,
  CommandPalette,
  CommandPaletteHighlight,
  CommandPaletteKeycaps,
  HomeIcon,
  InboxIcon,
  MarkdownStream,
  PanelLeftIcon,
  ScrollArea,
  SettingsIcon,
  type CommandPaletteGroup,
  type CommandPaletteItem,
} from "../index";

type StoryArgs = {
  onSelect: (item: CommandPaletteItem) => void;
};

const taskTitles = [
  "Analyze this Excel file",
  "Review the launch readiness checklist",
  "Summarize customer research notes",
  "Prepare the workspace migration",
  "Polish command palette interactions",
  "Audit task loading behavior",
  "Write the release announcement",
  "Resolve settings navigation feedback",
  "Compare the quarterly forecasts",
  "Triage the product inbox",
  "Document the keyboard shortcuts",
] as const;

const taskGroups: readonly CommandPaletteGroup[] = [
  {
    id: "tasks",
    heading: "Tasks",
    items: taskTitles.map((title, index) => ({
      value: `task-${index + 1}`,
      title,
      icon: <CircleCheckIcon className="text-fg-success-primary" />,
      meta: index < 4 ? "Aug 30" : "Aug 29",
    })),
  },
];

const searchGroups: readonly CommandPaletteGroup[] = [
  {
    id: "task-results",
    heading: "Tasks",
    items: [
      {
        value: "task-search-1",
        title: (
          <>
            Analyze this <CommandPaletteHighlight>Excel</CommandPaletteHighlight> file
          </>
        ),
        icon: <CircleCheckIcon className="text-fg-success-primary" />,
        meta: "Aug 30",
      },
      {
        value: "task-search-2",
        title: "Compare quarterly forecasts",
        subtitle: (
          <>
            Review the source <CommandPaletteHighlight>Excel</CommandPaletteHighlight>
            workbook before sharing the summary.
          </>
        ),
        icon: <CircleCheckIcon className="text-fg-success-primary" />,
        meta: "Aug 28",
      },
    ],
  },
];

const actionGroups: readonly CommandPaletteGroup[] = [
  ...taskGroups.map((group) => ({ ...group, items: group.items.slice(0, 3) })),
  {
    id: "actions",
    heading: "Actions",
    items: [
      {
        value: "action-home",
        title: "Go to Comma assistant",
        icon: <HomeIcon />,
        meta: <CommandPaletteKeycaps keys={["G", "C"]} />,
      },
      {
        value: "action-inbox",
        title: "Go to Inbox",
        icon: <InboxIcon />,
        meta: <CommandPaletteKeycaps keys={["G", "I"]} />,
      },
      {
        value: "action-settings",
        title: "Go to Settings",
        icon: <SettingsIcon />,
        meta: <CommandPaletteKeycaps keys={["⌘", ","]} />,
      },
      {
        value: "action-left-sidebar",
        title: "Toggle left sidebar",
        icon: <PanelLeftIcon />,
        meta: <CommandPaletteKeycaps keys={["⌘", "B"]} />,
      },
    ],
  },
];

const previewSummary = [
  "## Forecast summary",
  "",
  "Revenue is **8.4% ahead of plan**, but renewal timing creates a concentration risk near the end of the quarter.",
  "",
  "| Signal | Finding |",
  "| --- | --- |",
  "| Enterprise pipeline | Healthy coverage at `3.2x` target |",
  "| Renewals | 41% close in the final two weeks |",
  "| EMEA | Conversion is 6 points below the other regions |",
  "",
  "### Recommended next steps",
  "",
  "1. Assign an owner to each renewal above **$100k**.",
  "2. Review EMEA opportunities twice a week.",
  "3. Track timing risk separately from total pipeline value.",
  "",
  "> The biggest risk is timing, not demand. The current pipeline can still support the plan if the largest renewals stay on schedule.",
].join("\n");

const previewFollowUp = [
  "I also compared the regional tabs. The next review should focus on:",
  "",
  "- accounts without a confirmed decision date",
  "- renewals with no executive sponsor",
  "- EMEA deals that moved more than once",
  "",
  "The source remains `FY26-forecast.xlsx`, so the summary can be refreshed without changing the workflow.",
].join("\n");

const TaskPreviewSurface = ({ title }: { title: string }) => (
  <section className="flex h-full min-h-0 flex-col overflow-hidden rounded-2xl border-[length:var(--border-width-0-5)] border-primary bg-popup-secondary shadow-lg">
    <div className="flex h-10 shrink-0 items-center border-b-[length:var(--border-width-0-5)] border-primary px-lg">
      <h2 className="m-0 truncate text-xs font-medium text-secondary">{title}</h2>
    </div>
    <ScrollArea
      className="min-h-0 flex-1"
      contentClassName="flex min-h-full flex-col gap-xl px-lg py-xl"
      edgeEffect="mask"
      edgeMask={{ size: spacing["4xl"] }}
      orientation="vertical"
      scrollbarRevealSource="interaction"
      viewportClassName="h-full"
      viewportProps={{ tabIndex: -1 }}
    >
      <ChatPanelMessageItem
        message={{
          content:
            "Analyze the workbook, summarize the trend, and call out the biggest risk before the forecast review.",
          id: "preview-user-request",
          kind: "user",
        }}
        variant="conversation"
      />
      <ChatPanelMessageItem
        className="break-words"
        message={{
          content: (
            <MarkdownStream
              animation="none"
              className="break-words"
              content={previewSummary}
              final
              showCodeBlockCopy={false}
              showCodeBlockHeader={false}
              streamId="command-palette-preview-summary"
            />
          ),
          id: "preview-assistant-summary",
          kind: "assistant",
        }}
        variant="conversation"
      />
      <ChatPanelMessageItem
        message={{
          content: "Which accounts should the team review first?",
          id: "preview-user-follow-up",
          kind: "user",
        }}
        variant="conversation"
      />
      <ChatPanelMessageItem
        className="break-words"
        message={{
          content: (
            <MarkdownStream
              animation="none"
              className="break-words"
              content={previewFollowUp}
              final
              showCodeBlockCopy={false}
              showCodeBlockHeader={false}
              streamId="command-palette-preview-follow-up"
            />
          ),
          id: "preview-assistant-follow-up",
          kind: "assistant",
        }}
        variant="conversation"
      />
    </ScrollArea>
  </section>
);

const PreviewSkeleton = () => (
  <section
    aria-label="Loading task preview"
    className="flex h-full flex-col gap-xl rounded-2xl border-[length:var(--border-width-0-5)] border-primary bg-popup-secondary p-xl shadow-lg"
  >
    <span className="h-xl w-3/5 animate-pulse rounded-md bg-secondary motion-reduce:animate-none" />
    <span className="mt-xl h-7xl w-4/5 self-end animate-pulse rounded-xl bg-secondary motion-reduce:animate-none" />
    <span className="h-3xl w-full animate-pulse rounded-md bg-secondary motion-reduce:animate-none" />
    <span className="h-3xl w-4/5 animate-pulse rounded-md bg-secondary motion-reduce:animate-none" />
  </section>
);

const CommandPaletteStory = ({
  emptyTitle,
  groups,
  initialQuery = "",
  loading = false,
  onSelect,
  preview = true,
}: {
  emptyTitle?: string;
  groups: readonly CommandPaletteGroup[];
  initialQuery?: string;
  loading?: boolean;
  onSelect: StoryArgs["onSelect"];
  preview?: boolean | "loading";
}) => {
  const [open, setOpen] = useState(true);
  const [query, setQuery] = useState(initialQuery);
  const firstValue = groups[0]?.items[0]?.value;
  const [activeValue, setActiveValue] = useState(firstValue);
  const [previewValue, setPreviewValue] = useState(firstValue);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const focusTimerRef = useRef<CancelUiTimer | null>(null);
  useEffect(() => () => focusTimerRef.current?.(), []);
  const previewItem = useMemo(
    () =>
      groups
        .flatMap((group) => group.items)
        .find((item) => item.value === previewValue),
    [groups, previewValue]
  );

  const handleOpenChange = (nextOpen: boolean) => {
    setOpen(nextOpen);
    focusTimerRef.current?.();
    focusTimerRef.current = nextOpen
      ? null
      : uiClock.after(0, () => {
          focusTimerRef.current = null;
          triggerRef.current?.focus({ preventScroll: true });
        });
  };

  const previewContent =
    preview === "loading" ? (
      <PreviewSkeleton />
    ) : preview ? (
      <TaskPreviewSurface
        title={
          typeof previewItem?.title === "string" ? previewItem.title : "Task preview"
        }
      />
    ) : undefined;

  return (
    <div className="min-h-screen bg-window p-4xl">
      <button
        className="h-5xl rounded-lg bg-main-panel-item-bg px-xl text-sm text-primary shadow-sm"
        onClick={() => setOpen(true)}
        ref={triggerRef}
        type="button"
      >
        Open search
      </button>
      <CommandPalette
        {...(activeValue ? { activeValue } : {})}
        {...(emptyTitle ? { emptyTitle } : {})}
        groups={groups}
        label="Search Comma"
        loading={loading}
        onActiveValueChange={(nextValue, source) => {
          setActiveValue(nextValue);
          if (source !== "pointer") setPreviewValue(nextValue);
        }}
        onOpenChange={handleOpenChange}
        onPointerIntent={setPreviewValue}
        onPointerIntentCancel={(cancelledValue) => {
          setActiveValue((currentValue) =>
            currentValue === cancelledValue ? previewValue : currentValue
          );
        }}
        onQueryChange={setQuery}
        onSelect={onSelect}
        open={open}
        placeholder="Search task"
        {...(previewContent ? { preview: previewContent } : {})}
        previewLabel="Task preview"
        query={query}
      />
    </div>
  );
};

const meta = {
  // Asserts scroll geometry, the computed backdrop and media queries.
  tags: ["browser"],
  title: "App components/Search/Command Palette",
  parameters: {
    layout: "fullscreen",
  },
  args: {
    onSelect: fn(),
  },
} satisfies Meta<StoryArgs>;

export default meta;
type Story = StoryObj<StoryArgs>;

export const TaskHistory: Story = {
  globals: { motionPreference: "full" },
  render: ({ onSelect }) => (
    <CommandPaletteStory groups={taskGroups} onSelect={onSelect} />
  ),
};

export const SearchActive: Story = {
  render: ({ onSelect }) => (
    <CommandPaletteStory
      groups={searchGroups}
      initialQuery="Excel"
      onSelect={onSelect}
    />
  ),
};

export const ActionsAfterTasks: Story = {
  render: ({ onSelect }) => (
    <CommandPaletteStory groups={actionGroups} onSelect={onSelect} />
  ),
};

export const DarkTaskHistory: Story = {
  globals: {
    theme: "dark",
  },
  render: ({ onSelect }) => (
    <CommandPaletteStory groups={taskGroups} onSelect={onSelect} />
  ),
};

export const ReducedMotionTaskHistory: Story = {
  globals: {
    motionPreference: "reduced",
  },
  render: ({ onSelect }) => (
    <CommandPaletteStory groups={taskGroups} onSelect={onSelect} />
  ),
};

export const NoResults: Story = {
  render: ({ onSelect }) => (
    <CommandPaletteStory
      groups={[]}
      initialQuery="missing"
      onSelect={onSelect}
      preview={false}
    />
  ),
};

export const SearchUnavailable: Story = {
  render: ({ onSelect }) => (
    <CommandPaletteStory
      emptyTitle="Unable to search tasks. Try again in a moment."
      groups={[]}
      initialQuery="forecast"
      onSelect={onSelect}
      preview={false}
    />
  ),
};

export const PreviewLoading: Story = {
  render: ({ onSelect }) => (
    <CommandPaletteStory groups={taskGroups} onSelect={onSelect} preview="loading" />
  ),
};

export const LoadingResults: Story = {
  globals: { motionPreference: "full" },
  render: ({ onSelect }) => (
    <CommandPaletteStory groups={[]} loading onSelect={onSelect} preview={false} />
  ),
};

export const LoadingResultsReducedMotion: Story = {
  ...LoadingResults,
  globals: { motionPreference: "reduced" },
};

export const LongTaskHistory: Story = {
  render: ({ onSelect }) => (
    <CommandPaletteStory
      groups={[
        {
          id: "long-task-list",
          heading: "Tasks",
          items: Array.from({ length: 48 }, (_, index) => ({
            value: `long-task-${index + 1}`,
            title: `Task result ${index + 1}`,
            icon: <CircleCheckIcon className="text-fg-success-primary" />,
            meta: index % 2 === 0 ? "Aug 30" : "Aug 29",
          })),
        },
      ]}
      onSelect={onSelect}
    />
  ),
};
