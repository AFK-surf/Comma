import { useMemo, useRef, useState, type ReactNode } from "react";
import { useInteractOutside } from "react-aria";
import {
  Button as AriaButton,
  Dialog as AriaDialog,
  Collection,
  DialogTrigger,
  Header,
  ListLayout,
  MenuSection,
  Virtualizer,
  type Selection,
} from "react-aria-components";
import { formatNumber as formatLocalizedNumber, type CommaLocale } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { motionDuration, spacing, typeScale } from "../../tokens";
import {
  BarsThreeIcon,
  ChevronRightSmallIcon,
  ClaudeAiIcon,
  Filter2Icon,
  LayoutColumnIcon,
  ListBulletsIcon,
  OpenAiIcon,
  PanelLeftIcon,
  SettingsSliderHorizontalIcon,
  SquareCursorIcon,
} from "../icons";
import { InputField } from "../input";
import { ScrollArea } from "../scroll-area";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  SubmenuTrigger,
} from "../menu";
import { menuFilterFieldClasses, menuSurfaceClasses } from "../menu/styles";
import { cx } from "../utils";
import type { TaskView } from "../task-board";
import {
  TASK_STATUS_COLUMNS,
  taskNeutralIcon,
  taskStatusLabel,
  type TaskStatusBucket,
  type TaskWorker,
} from "./TaskSummaryCard";

export type TaskStatusCounts = Record<TaskStatusBucket, number>;
export type TaskWorkerCounts = Record<TaskWorker, number>;

export interface TaskFilterOption {
  count: number;
  icon?: ReactNode;
  id: string;
  label: string;
  /** Hover text that says more than the label, for example a zone's full name. */
  title?: string | undefined;
  /**
   * The heading of the group the option sits under, such as the people who sent requests. Consecutive options with
   * one heading form a group; an option without one sits ungrouped.
   */
  group?: string | undefined;
}

/** Consecutive options under one heading, in their order. */
function groupFilterOptions(
  options: readonly TaskFilterOption[]
): { id: string; label: string | undefined; options: TaskFilterOption[] }[] {
  const groups: {
    id: string;
    label: string | undefined;
    options: TaskFilterOption[];
  }[] = [];
  for (const option of options) {
    const last = groups.at(-1);
    if (last && last.label === option.group) last.options.push(option);
    else
      groups.push({
        id: `group-${groups.length}`,
        label: option.group,
        options: [option],
      });
  }
  return groups;
}

interface TaskFilterSectionBase {
  icon: ReactNode;
  id: string;
  label: string;
  onChange: (selected: ReadonlySet<string>) => void;
  options: readonly TaskFilterOption[];
  selected: ReadonlySet<string>;
}

/**
 * A caller-defined filter dimension (labels, platforms, Loop types, trigger
 * rules) rendered as one more submenu of the Tasks filter. Selection and the
 * resulting narrowing stay with the caller; the menu only edits the selected
 * set.
 *
 * A section is multi-select by default, like Status and Worker. A
 * single-select section always has one option selected, so it must state
 * `narrowed`, for example false while its "All tasks" option is selected.
 */
export type TaskFilterSection =
  | (TaskFilterSectionBase & {
      /**
       * Whether the section narrows the list right now. Defaults to "not every
       * option is selected"; a caller whose narrowing came from outside the menu
       * (a deep link to the one platform present) states it explicitly.
       */
      narrowed?: boolean | undefined;
      selectionMode?: "multiple" | undefined;
    })
  | (TaskFilterSectionBase & {
      /** Whether the selected option narrows the list right now. */
      narrowed: boolean;
      selectionMode: "single";
    });

/**
 * Filter dimensions that belong together, such as Dates: the Tasks filter
 * shows them as one submenu, and each section opens one level further.
 */
export interface TaskFilterSectionGroup {
  icon: ReactNode;
  id: string;
  label: string;
  sections: readonly TaskFilterSection[];
}

export function isTaskFilterSectionNarrowed(
  section: TaskFilterSection | TaskFilterSectionGroup
): boolean {
  if ("sections" in section) return section.sections.some(isTaskFilterSectionNarrowed);
  return (
    section.narrowed ??
    (section.options.length > 0 && section.selected.size < section.options.length)
  );
}

export interface TaskWorkspaceToolbarActionsProps {
  filterSections?: readonly (TaskFilterSection | TaskFilterSectionGroup)[] | undefined;
  onPrepareView?: ((view: TaskView) => void) | undefined;
  onSelectedStatusesChange: (statuses: ReadonlySet<TaskStatusBucket>) => void;
  onSelectedWorkersChange: (workers: ReadonlySet<TaskWorker>) => void;
  onViewChange: (view: TaskView) => void;
  selectedStatuses: ReadonlySet<TaskStatusBucket>;
  selectedWorkers: ReadonlySet<TaskWorker>;
  statusCounts: TaskStatusCounts;
  view: TaskView;
  workerFilterOptions: readonly TaskWorker[];
  workerCounts: TaskWorkerCounts;
}

/**
 * The Tasks toolbar's round icon button. Exported so other product headers
 * (the Inbox rail) render the same control rather than a look-alike.
 */
export const taskToolbarIconButtonClassName =
  "relative inline-flex size-6 shrink-0 scale-100 items-center justify-center rounded-full border border-primary bg-fg-button text-markdown-icon-primary shadow-xs outline-none after:absolute after:left-1/2 after:top-1/2 after:size-10 after:-translate-x-1/2 after:-translate-y-1/2 transition-[scale,background-color,color] duration-[var(--motion-duration-feedback-out)] ease-[var(--motion-easing-smooth-out)] hover:bg-fg-button hover:text-markdown-icon-primary active:scale-[var(--motion-scale-tactile-pressed)] active:duration-[var(--motion-duration-feedback-in)] data-[pressed]:scale-[var(--motion-scale-tactile-pressed)] data-[pressed]:duration-[var(--motion-duration-feedback-in)] focus-visible:shadow-focus-gray-shadow-xs motion-reduce:transition-none motion-reduce:active:scale-100 motion-reduce:data-[pressed]:scale-100 [&_svg]:size-3";

function useDismissableNonModalPopover(
  isOpen: boolean,
  onOpenChange: (isOpen: boolean) => void
) {
  const popoverRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);

  // React Aria intentionally does not dismiss a root non-modal popover on an
  // outside interaction. Keep the surface non-modal so resize handles remain
  // interactive, and restore dismissal with its overlay interaction primitive.
  useInteractOutside({
    isDisabled: !isOpen,
    onInteractOutside: (event) => {
      const target = event.target as Node | null;
      const popoverGroup = popoverRef.current?.parentElement;

      if (
        !target ||
        triggerRef.current?.contains(target) ||
        popoverGroup?.contains(target)
      ) {
        return;
      }

      onOpenChange(false);
    },
    ref: popoverRef,
  });

  return { popoverRef, triggerRef };
}

export function TaskWorkspaceToolbarActions({
  filterSections = [],
  onPrepareView,
  onSelectedStatusesChange,
  onSelectedWorkersChange,
  onViewChange,
  selectedStatuses,
  selectedWorkers,
  statusCounts,
  view,
  workerFilterOptions,
  workerCounts,
}: TaskWorkspaceToolbarActionsProps) {
  return (
    <div
      className="flex min-w-0 items-center gap-md"
      data-slot="task-workspace-toolbar-actions"
    >
      <TaskStatusFilter
        counts={statusCounts}
        filterSections={filterSections}
        onChange={onSelectedStatusesChange}
        onWorkersChange={onSelectedWorkersChange}
        selectedStatuses={selectedStatuses}
        selectedWorkers={selectedWorkers}
        workerFilterOptions={workerFilterOptions}
        workerCounts={workerCounts}
      />
      <TaskViewPicker
        onChange={onViewChange}
        onPrepareView={onPrepareView}
        view={view}
      />
    </div>
  );
}

function TaskViewPicker({
  onChange,
  onPrepareView,
  view,
}: {
  onChange: (view: TaskView) => void;
  onPrepareView?: ((view: TaskView) => void) | undefined;
  view: TaskView;
}) {
  const messages = useCommaMessages();
  const nextView = view === "board" ? "list" : "board";
  const [isOpen, setIsOpen] = useState(false);
  const { popoverRef, triggerRef } = useDismissableNonModalPopover(isOpen, setIsOpen);
  const prepareFeed = () => {
    if (view !== "feed") onPrepareView?.("feed");
  };
  const handleOpenChange = (open: boolean) => {
    if (open && !isOpen) prepareFeed();
    setIsOpen(open);
  };

  return (
    <DialogTrigger isOpen={isOpen} onOpenChange={handleOpenChange}>
      <AriaButton
        ref={triggerRef}
        aria-label={
          nextView === "list" ? messages.tasks_list_view() : messages.tasks_board_view()
        }
        className={taskToolbarIconButtonClassName}
        data-current-view={view}
        data-slot="task-view-action"
        data-view-target={nextView}
      >
        <SettingsSliderHorizontalIcon />
      </AriaButton>
      <MenuPopover
        ref={popoverRef}
        isNonModal
        offset={spacing.xs}
        placement="bottom end"
      >
        <AriaDialog
          aria-label={messages.tasks_view()}
          className="w-72 rounded-xl bg-popup-secondary p-sm shadow-xs ring-1 ring-primary ring-inset outline-none"
          data-slot="task-view-panel"
        >
          <Menu
            aria-label={messages.tasks_view()}
            className="grid grid-cols-4 gap-sm"
            disallowEmptySelection
            onAction={(key) => {
              if (
                key === "board" ||
                key === "list" ||
                key === "feed" ||
                key === "inbox"
              ) {
                onChange(key);
                setIsOpen(false);
              }
            }}
            selectedKeys={[view]}
            selectionMode="single"
            variant="embedded"
          >
            <MenuItem
              contentClassName="[&_[data-slot=menu-item-icon]]:text-markdown-icon-primary"
              gutter="none"
              icon={<PanelLeftIcon />}
              id="inbox"
              layout="tile"
            >
              {messages.tasks_inbox()}
            </MenuItem>
            <MenuItem
              contentClassName="[&_[data-slot=menu-item-icon]]:text-markdown-image-icon-primary"
              gutter="none"
              icon={<LayoutColumnIcon />}
              id="board"
              layout="tile"
            >
              {messages.tasks_board()}
            </MenuItem>
            <MenuItem
              contentClassName="[&_[data-slot=menu-item-icon]]:text-markdown-icon-primary"
              gutter="none"
              icon={<BarsThreeIcon />}
              id="list"
              layout="tile"
            >
              {messages.tasks_list()}
            </MenuItem>
            <MenuItem
              contentClassName="[&_[data-slot=menu-item-icon]]:text-markdown-icon-primary"
              gutter="none"
              icon={<ListBulletsIcon />}
              id="feed"
              layout="tile"
              onFocus={prepareFeed}
              onHoverStart={prepareFeed}
            >
              {messages.tasks_feed()}
            </MenuItem>
          </Menu>
        </AriaDialog>
      </MenuPopover>
    </DialogTrigger>
  );
}

function TaskStatusFilter({
  counts,
  filterSections,
  onChange,
  onWorkersChange,
  selectedStatuses,
  selectedWorkers,
  workerFilterOptions,
  workerCounts,
}: {
  counts: TaskStatusCounts;
  filterSections: readonly (TaskFilterSection | TaskFilterSectionGroup)[];
  onChange: (statuses: ReadonlySet<TaskStatusBucket>) => void;
  onWorkersChange: (workers: ReadonlySet<TaskWorker>) => void;
  selectedStatuses: ReadonlySet<TaskStatusBucket>;
  selectedWorkers: ReadonlySet<TaskWorker>;
  workerFilterOptions: readonly TaskWorker[];
  workerCounts: TaskWorkerCounts;
}) {
  const messages = useCommaMessages();
  const isFiltered =
    selectedStatuses.size < TASK_STATUS_COLUMNS.length ||
    (workerFilterOptions.length > 0 &&
      selectedWorkers.size < workerFilterOptions.length) ||
    filterSections.some(isTaskFilterSectionNarrowed);
  const [isOpen, setIsOpen] = useState(false);
  const { popoverRef, triggerRef } = useDismissableNonModalPopover(isOpen, setIsOpen);

  return (
    <MenuTrigger isOpen={isOpen} onOpenChange={setIsOpen}>
      <AriaButton
        ref={triggerRef}
        aria-label={messages.tasks_filter_by_status()}
        className={cx(
          taskToolbarIconButtonClassName,
          isFiltered && "bg-tertiary text-fg-brand-primary"
        )}
        data-filtered={isFiltered ? "true" : "false"}
        data-slot="task-status-filter-trigger"
      >
        <Filter2Icon />
        {isFiltered ? (
          // A brand dot on the button's top-right edge, cut out from the
          // toolbar surface, so an active filter reads at a glance.
          <span
            aria-hidden
            className="absolute top-0 right-0 size-sm rounded-full bg-fg-brand-primary ring-2 ring-[var(--color-bg-primary)]"
            data-slot="task-status-filter-badge"
          />
        ) : null}
      </AriaButton>
      <MenuPopover
        closeSubmenusOnPointerLeave
        ref={popoverRef}
        isNonModal
        offset={spacing.xs}
        placement="bottom end"
      >
        <Menu aria-label={messages.tasks_filter()} className={filterMenuClassName}>
          <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
            <MenuItem
              activeClassName="bg-secondary-hover text-sidebar-text-highlight"
              appearance="sidebar"
              contentClassName="h-8"
              gutter="none"
              icon={taskNeutralIcon()}
              id="status"
              shortcut={<ChevronRightSmallIcon className="size-4" />}
            >
              {messages.tasks_filter_status()}
            </MenuItem>
            <MenuPopover isNonModal offset={0} placement="left top">
              <TaskStatusFilterPanel
                counts={counts}
                onChange={onChange}
                selectedStatuses={selectedStatuses}
              />
            </MenuPopover>
          </SubmenuTrigger>
          {workerFilterOptions.length > 0 ? (
            <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
              <MenuItem
                activeClassName="bg-secondary-hover text-sidebar-text-highlight"
                appearance="sidebar"
                contentClassName="h-8"
                gutter="none"
                icon={<SquareCursorIcon />}
                id="worker"
                shortcut={<ChevronRightSmallIcon className="size-4" />}
              >
                {messages.tasks_filter_worker()}
              </MenuItem>
              <MenuPopover isNonModal offset={0} placement="left top">
                <WorkerFilterPanel
                  availableWorkers={workerFilterOptions}
                  counts={workerCounts}
                  onChange={onWorkersChange}
                  selectedWorkers={selectedWorkers}
                />
              </MenuPopover>
            </SubmenuTrigger>
          ) : null}
          {filterSections.map((section) =>
            "sections" in section ? (
              <SubmenuTrigger delay={motionDuration.submenuOpenDelay} key={section.id}>
                {filterSubmenuItem(section)}
                <MenuPopover isNonModal offset={0} placement="left top">
                  <Menu aria-label={section.label} className={filterMenuClassName}>
                    {section.sections.map(sectionSubmenu)}
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
            ) : (
              sectionSubmenu(section)
            )
          )}
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

const filterMenuClassName =
  "w-[var(--task-workspace-filter-menu-width)] bg-popup-secondary px-sm py-sm shadow-2xl";

/** A row of the Tasks filter that opens a submenu. */
function filterSubmenuItem(section: TaskFilterSection | TaskFilterSectionGroup) {
  return (
    <MenuItem
      activeClassName="bg-secondary-hover text-sidebar-text-highlight"
      appearance="sidebar"
      contentClassName="h-8"
      gutter="none"
      icon={section.icon}
      id={section.id}
      shortcut={<ChevronRightSmallIcon className="size-4" />}
    >
      {section.label}
    </MenuItem>
  );
}

function sectionSubmenu(section: TaskFilterSection) {
  return (
    <SubmenuTrigger delay={motionDuration.submenuOpenDelay} key={section.id}>
      {filterSubmenuItem(section)}
      <MenuPopover isNonModal offset={0} placement="left top">
        <TaskSectionFilterPanel panelClassName="w-64" section={section} />
      </MenuPopover>
    </SubmenuTrigger>
  );
}

/**
 * The searchable, multi-select status list behind the Tasks filter. Exported so
 * the Inbox rail's filter shows the same panel instead of its own list.
 */
export function TaskStatusFilterPanel({
  counts,
  onChange,
  panelClassName,
  renderCount,
  selectedStatuses,
}: {
  counts: TaskStatusCounts;
  onChange: (statuses: ReadonlySet<TaskStatusBucket>) => void;
  /** Overrides the panel width when `renderCount` yields longer labels. */
  panelClassName?: string | undefined;
  /** The count beside each status; defaults to the Tasks "{n} tasks" copy. */
  renderCount?: ((count: number) => ReactNode) | undefined;
  selectedStatuses: ReadonlySet<TaskStatusBucket>;
}) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const [query, setQuery] = useState("");
  const normalizedQuery = query.trim().toLocaleLowerCase(locale);
  const visibleStatuses = useMemo(
    () =>
      TASK_STATUS_COLUMNS.filter((column) =>
        taskStatusLabel(column.bucket, locale)
          .toLocaleLowerCase(locale)
          .includes(normalizedQuery)
      ),
    [locale, normalizedQuery]
  );

  return (
    <FilterOptionsPanel
      className={panelClassName}
      empty={visibleStatuses.length === 0}
      label={messages.tasks_filter_status()}
      onQueryChange={setQuery}
      query={query}
    >
      <Menu
        aria-label={messages.tasks_filter_status()}
        className="flex min-w-0 flex-col gap-xxs px-sm py-sm"
        onSelectionChange={(keys) =>
          onChange(
            keys === "all"
              ? new Set(TASK_STATUS_COLUMNS.map((column) => column.bucket))
              : new Set(Array.from(keys, (key) => String(key) as TaskStatusBucket))
          )
        }
        selectedKeys={selectedStatuses}
        selectionMode="multiple"
        shouldCloseOnSelect={false}
        variant="embedded"
      >
        {visibleStatuses.map((column) => {
          const label = taskStatusLabel(column.bucket, locale);
          return (
            <MenuItem
              activeClassName="bg-secondary-hover"
              contentClassName="h-8"
              gutter="none"
              icon={column.icon}
              id={column.bucket}
              key={column.bucket}
              selectionIndicator="checkbox"
              shortcut={
                renderCount ? (
                  renderCount(counts[column.bucket])
                ) : (
                  <TaskCount count={counts[column.bucket]} locale={locale} />
                )
              }
              textValue={label}
            >
              <span className="text-primary">{label}</span>
            </MenuItem>
          );
        })}
      </Menu>
    </FilterOptionsPanel>
  );
}

function WorkerFilterPanel({
  availableWorkers,
  counts,
  onChange,
  selectedWorkers,
}: {
  availableWorkers: readonly TaskWorker[];
  counts: TaskWorkerCounts;
  onChange: (workers: ReadonlySet<TaskWorker>) => void;
  selectedWorkers: ReadonlySet<TaskWorker>;
}) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const [query, setQuery] = useState("");
  const normalizedQuery = query.trim().toLocaleLowerCase(locale);
  const workerOptions = [
    {
      icon: <OpenAiIcon />,
      id: "codex" as const,
      label: messages.tasks_filter_worker_codex(),
    },
    {
      icon: <ClaudeAiIcon />,
      id: "claude" as const,
      label: messages.tasks_filter_worker_claude(),
    },
  ];
  const visibleWorkers = workerOptions.filter(
    ({ id, label }) =>
      availableWorkers.includes(id) &&
      label.toLocaleLowerCase(locale).includes(normalizedQuery)
  );

  return (
    <FilterOptionsPanel
      empty={visibleWorkers.length === 0}
      label={messages.tasks_filter_worker()}
      onQueryChange={setQuery}
      query={query}
    >
      <Menu
        aria-label={messages.tasks_filter_worker()}
        className="flex min-w-0 flex-col gap-xxs px-sm py-sm"
        onSelectionChange={(keys) =>
          onChange(
            keys === "all"
              ? new Set(availableWorkers)
              : new Set(Array.from(keys, (key) => String(key) as TaskWorker))
          )
        }
        selectedKeys={selectedWorkers}
        selectionMode="multiple"
        shouldCloseOnSelect={false}
        variant="embedded"
      >
        {visibleWorkers.map((worker) => (
          <MenuItem
            activeClassName="bg-secondary-hover"
            contentClassName="h-8"
            gutter="none"
            id={worker.id}
            icon={worker.icon}
            key={worker.id}
            selectionIndicator="checkbox"
            shortcut={<TaskCount count={counts[worker.id]} locale={locale} />}
            textValue={worker.label}
          >
            <span className="text-primary">{worker.label}</span>
          </MenuItem>
        ))}
      </Menu>
    </FilterOptionsPanel>
  );
}

// Variable rows keep long rules readable; only visible rows mount in large
// menus. The gap matches the Menu's own `gap-xxs`, which virtual rows ignore.
const filterLayoutOptions = {
  estimatedRowHeight: typeScale.textSm.lineHeight + spacing.sm * 2,
  gap: spacing.xxs,
};

/** A searchable dimension. Callers choose single or multiple selection. */
export function TaskSectionFilterPanel({
  panelClassName,
  renderCount,
  section,
}: {
  panelClassName?: string | undefined;
  renderCount?: ((count: number) => ReactNode) | undefined;
  section: TaskFilterSection;
}) {
  const locale = useCommaLocale();
  const [query, setQuery] = useState("");
  const normalizedQuery = query.trim().toLocaleLowerCase(locale);
  const visibleOptions = section.options.filter((option) =>
    option.label.toLocaleLowerCase(locale).includes(normalizedQuery)
  );

  const single = section.selectionMode === "single";
  const renderOption = (option: TaskFilterOption) => (
    <MenuItem
      activeClassName="bg-secondary-hover"
      contentClassName={single ? "min-h-8" : "h-8"}
      gutter="none"
      id={option.id}
      {...(option.icon ? { icon: option.icon } : {})}
      selectionIndicator={single ? "check" : "checkbox"}
      shortcut={
        renderCount ? (
          renderCount(option.count)
        ) : single ? (
          formatLocalizedNumber(option.count, locale)
        ) : (
          <TaskCount count={option.count} locale={locale} />
        )
      }
      textValue={option.label}
    >
      {/* A rule shows in full and wraps. */}
      <span
        className={cx("text-primary", single && "whitespace-normal break-words")}
        title={single ? option.title : undefined}
      >
        {option.label}
      </span>
    </MenuItem>
  );
  const grouped = visibleOptions.some((option) => option.group !== undefined);
  const menuProps = {
    "aria-label": section.label,
    className: "flex min-w-0 flex-col gap-xxs",
    onSelectionChange: (keys: Selection) =>
      section.onChange(
        keys === "all"
          ? new Set(section.options.map((option) => option.id))
          : new Set(Array.from(keys, String))
      ),
    selectedKeys: section.selected,
    selectionMode: section.selectionMode ?? "multiple",
    disallowEmptySelection: single,
    shouldCloseOnSelect: false,
    variant: "embedded",
  } as const;
  const menu = grouped ? (
    <Menu {...menuProps} items={groupFilterOptions(visibleOptions)}>
      {(group) => (
        <MenuSection className="flex flex-col gap-xxs" id={group.id}>
          {/* Options under no heading after a group, such as "Not from a request", stand apart by a line. */}
          {group.label !== undefined ? (
            <Header className="px-sm pb-xs pt-sm text-xs font-medium text-quaternary">
              {group.label}
            </Header>
          ) : group.id === "group-0" ? null : (
            <MenuSeparator />
          )}
          <Collection items={group.options}>{renderOption}</Collection>
        </MenuSection>
      )}
    </Menu>
  ) : (
    <Menu {...menuProps} items={visibleOptions}>
      {renderOption}
    </Menu>
  );
  return (
    <FilterOptionsPanel
      className={panelClassName}
      empty={visibleOptions.length === 0}
      label={section.label}
      onQueryChange={setQuery}
      query={query}
    >
      {/* The Menu keeps keyboard focus, so the viewport is not a tab stop. */}
      <ScrollArea
        className="max-h-64"
        viewportClassName="max-h-64"
        viewportProps={{ tabIndex: -1 }}
        contentClassName="px-sm py-sm"
      >
        {section.options.length > 50 ? (
          <Virtualizer layout={ListLayout} layoutOptions={filterLayoutOptions}>
            {menu}
          </Virtualizer>
        ) : (
          menu
        )}
      </ScrollArea>
    </FilterOptionsPanel>
  );
}

/**
 * The search-plus-options surface every filter submenu renders (Tasks status /
 * worker, Inbox status / platform / workspace). Exported so those panels stay one design.
 */
export function FilterOptionsPanel({
  children,
  className = "w-56",
  empty,
  label,
  onQueryChange,
  query,
}: {
  children: ReactNode;
  /** The panel's width; widen it when an option's count label runs long. */
  className?: string | undefined;
  empty: boolean;
  label: string;
  onQueryChange: (query: string) => void;
  query: string;
}) {
  const messages = useCommaMessages();
  return (
    <AriaDialog
      aria-label={label}
      className={cx(
        menuSurfaceClasses,
        "flex min-w-0 flex-col overflow-hidden bg-popup-secondary p-0 shadow-2xl",
        className
      )}
    >
      <InputField
        aria-label={messages.tasks_filter_search_placeholder()}
        className="w-full"
        fieldSize="sm"
        onChange={(event) => onQueryChange(event.target.value)}
        placeholder={messages.tasks_filter_search_placeholder()}
        suppressFocusRing
        value={query}
        wrapperClassName={menuFilterFieldClasses}
      />
      {empty ? (
        <p className="m-0 px-lg py-md text-center text-sm text-disabled">
          {messages.tasks_filter_no_options()}
        </p>
      ) : (
        children
      )}
    </AriaDialog>
  );
}

function TaskCount({ count, locale }: { count: number; locale: CommaLocale }) {
  const messages = useCommaMessages();
  return (
    <span className="tabular-nums">
      {messages.tasks_filter_task_count({
        count,
        formattedCount: formatLocalizedNumber(count, locale),
      })}
    </span>
  );
}
