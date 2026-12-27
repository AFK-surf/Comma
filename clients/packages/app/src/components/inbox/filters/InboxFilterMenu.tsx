import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  InfinityIcon,
  ChevronRightSmallIcon,
  Filter2Icon,
  NoteTextIcon,
  SquareGridCircleIcon,
  StatusWaitingIcon,
} from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuTrigger,
  SubmenuTrigger,
} from "@comma/ui/components/menu";
import {
  TaskSectionFilterPanel,
  TaskStatusFilterPanel,
  taskToolbarIconButtonClassName,
  type TaskStatusCounts,
  type TaskFilterSection,
  type TaskFilterOption,
} from "@comma/ui/components/task-workspace";
import { cx } from "@comma/ui/components/utils";
import { motionDuration, spacing } from "@comma/ui/tokens";
import { Button as AriaButton } from "react-aria-components";
import {
  TASK_ORIGIN_KEYS,
  TaskOriginIcon,
  taskOriginLabel,
} from "../../tasks/taskOrigin";
import { requestPersonOptions } from "../../tasks/requestPeople";
import { taskLoopFilterOptions } from "../../tasks/taskChips";
import {
  INBOX_NO_PLATFORM,
  INBOX_NOT_REQUEST,
  isInboxFiltered,
  type InboxFilters,
  type InboxPlatformCounts,
  type InboxRequestCounts,
  type InboxScheduleCounts,
} from "./inboxFilters";

export interface InboxFilterMenuProps {
  filters: InboxFilters;
  onFiltersChange: (filters: InboxFilters) => void;
  statusCounts: TaskStatusCounts;
  platformCounts: InboxPlatformCounts;
  requestCounts: InboxRequestCounts;
  scheduleCounts: InboxScheduleCounts;
  ruleSection?: TaskFilterSection | undefined;
  /** The trigger's look where the rail draws its own (the Inbox's quiet icon button). */
  triggerClassName?: string | undefined;
}

// Every first-level row opens its options panel to the right; the rows share
// one look, mirroring the Tasks filter.
const submenuRowProps = {
  activeClassName: "bg-secondary-hover text-sidebar-text-highlight",
  appearance: "sidebar",
  contentClassName: "h-8",
  gutter: "none",
  shortcut: <ChevronRightSmallIcon className="size-4" />,
} as const;

export function InboxFilterMenu({
  filters,
  onFiltersChange,
  platformCounts,
  requestCounts,
  scheduleCounts,
  ruleSection,
  statusCounts,
  triggerClassName,
}: InboxFilterMenuProps) {
  const messages = useCommaMessages();
  // Unread only has its own toggle beside this menu: the menu marks what it holds.
  const isFiltered = isInboxFiltered({ ...filters, unreadOnly: undefined });
  // Requests have a filter of their own, not a platform.
  const platformOptions: TaskFilterOption[] = TASK_ORIGIN_KEYS.filter(
    (key) =>
      key !== "task_request" && (platformCounts.has(key) || filters.platforms?.has(key))
  ).map((key) => ({
    count: platformCounts.get(key) ?? 0,
    icon: <TaskOriginIcon className="size-4" origin={key} />,
    id: key,
    label: taskOriginLabel(messages, key),
  }));
  if (
    platformCounts.has(INBOX_NO_PLATFORM) ||
    filters.platforms?.has(INBOX_NO_PLATFORM)
  ) {
    platformOptions.push({
      count: platformCounts.get(INBOX_NO_PLATFORM) ?? 0,
      id: INBOX_NO_PLATFORM,
      label: messages.inbox_filter_platform_unspecified(),
    });
  }
  const platformSection: TaskFilterSection = {
    icon: <SquareGridCircleIcon />,
    id: "platform",
    label: messages.tasks_filter_platform(),
    onChange: (selected) =>
      onFiltersChange({
        ...filters,
        platforms: platformOptions.every((option) => selected.has(option.id))
          ? undefined
          : selected,
      }),
    options: platformOptions,
    selected: filters.platforms ?? new Set(platformOptions.map((option) => option.id)),
  };
  // Shown once a request came or went: each person who sent one, each person one went to, and everything else.
  const requestOptions: TaskFilterOption[] = [
    ...requestPersonOptions(requestCounts.from, messages.tasks_filter_from_request()),
    ...requestPersonOptions(requestCounts.to, messages.task_panel_to()),
    {
      count: requestCounts.none,
      id: INBOX_NOT_REQUEST,
      label: messages.inbox_filter_not_request(),
    },
  ];
  const requestSection: TaskFilterSection | undefined =
    requestOptions.length > 1
      ? {
          icon: <NoteTextIcon />,
          id: "request",
          label: messages.tasks_filter_request(),
          onChange: (selected) =>
            onFiltersChange({
              ...filters,
              requests: requestOptions.every((option) => selected.has(option.id))
                ? undefined
                : selected,
            }),
          options: requestOptions,
          selected:
            filters.requests ?? new Set(requestOptions.map((option) => option.id)),
        }
      : undefined;
  const scheduleOptions = taskLoopFilterOptions(
    scheduleCounts,
    messages,
    filters.schedules
  );
  // Shown, as on the Tasks page, once any Task is a Loop or the filter narrows.
  const scheduleSection: TaskFilterSection | undefined =
    scheduleCounts.scheduled + scheduleCounts.event_triggered + scheduleCounts.unknown >
      0 || filters.schedules !== undefined
      ? {
          icon: <InfinityIcon />,
          id: "schedule",
          label: messages.tasks_loops(),
          onChange: (selected) =>
            onFiltersChange({
              ...filters,
              schedules: scheduleOptions.every((option) => selected.has(option.id))
                ? undefined
                : selected,
            }),
          options: scheduleOptions,
          selected:
            filters.schedules ?? new Set(scheduleOptions.map((option) => option.id)),
        }
      : undefined;

  return (
    <MenuTrigger>
      <AriaButton
        aria-label={messages.inbox_filters_actions()}
        className={
          triggerClassName ??
          cx(taskToolbarIconButtonClassName, isFiltered && "bg-tertiary text-primary")
        }
        data-filtered={isFiltered ? "true" : "false"}
        data-testid="inbox-filter-trigger"
      >
        <Filter2Icon />
      </AriaButton>
      {/* Modal (React Aria's default): an outside press dismisses the menu.
          The Tasks filter keeps its surface non-modal so the sidebar resize
          handles stay live under it, and pays for that with a hand-rolled
          outside-dismiss hook; the rail's filter has no such requirement. */}
      <MenuPopover
        closeSubmenusOnPointerLeave
        offset={spacing.xs}
        placement="bottom start"
      >
        <Menu
          aria-label={messages.inbox_filters_actions()}
          className="w-44 bg-popup-secondary px-sm py-sm shadow-2xl"
        >
          <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
            <MenuItem {...submenuRowProps} icon={<StatusWaitingIcon />} id="status">
              {messages.inbox_filter_task_status()}
            </MenuItem>
            <MenuPopover offset={0} placement="right top">
              <div data-testid="inbox-status-filter">
                <TaskStatusFilterPanel
                  counts={statusCounts}
                  onChange={(statuses) => onFiltersChange({ ...filters, statuses })}
                  // "12 notifications" beside "Needs Review" outgrows the
                  // Tasks panel's width.
                  panelClassName="w-72"
                  renderCount={(count) => <InboxNotificationCount count={count} />}
                  selectedStatuses={filters.statuses}
                />
              </div>
            </MenuPopover>
          </SubmenuTrigger>
          {requestSection ? (
            <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
              <MenuItem {...submenuRowProps} icon={requestSection.icon} id="request">
                {requestSection.label}
              </MenuItem>
              <MenuPopover offset={0} placement="right top">
                <div data-testid="inbox-request-filter">
                  <TaskSectionFilterPanel
                    panelClassName="w-72"
                    renderCount={(count) => <InboxNotificationCount count={count} />}
                    section={requestSection}
                  />
                </div>
              </MenuPopover>
            </SubmenuTrigger>
          ) : null}
          <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
            <MenuItem {...submenuRowProps} icon={platformSection.icon} id="platform">
              {platformSection.label}
            </MenuItem>
            <MenuPopover offset={0} placement="right top">
              <div data-testid="inbox-platform-filter">
                <TaskSectionFilterPanel
                  panelClassName="w-72"
                  renderCount={(count) => <InboxNotificationCount count={count} />}
                  section={platformSection}
                />
              </div>
            </MenuPopover>
          </SubmenuTrigger>
          {scheduleSection ? (
            <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
              <MenuItem {...submenuRowProps} icon={scheduleSection.icon} id="schedule">
                {scheduleSection.label}
              </MenuItem>
              <MenuPopover offset={0} placement="right top">
                <div data-testid="inbox-schedule-filter">
                  <TaskSectionFilterPanel
                    panelClassName="w-72"
                    renderCount={(count) => <InboxNotificationCount count={count} />}
                    section={scheduleSection}
                  />
                </div>
              </MenuPopover>
            </SubmenuTrigger>
          ) : null}
          {/* As on the Tasks page, the trigger rule follows the Loop type. */}
          {ruleSection ? (
            <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
              <MenuItem {...submenuRowProps} icon={ruleSection.icon} id="loopRule">
                {ruleSection.label}
              </MenuItem>
              <MenuPopover offset={0} placement="right top">
                <div data-testid="inbox-loop-rule-filter">
                  <TaskSectionFilterPanel
                    panelClassName="w-72"
                    renderCount={(count) => <InboxNotificationCount count={count} />}
                    section={ruleSection}
                  />
                </div>
              </MenuPopover>
            </SubmenuTrigger>
          ) : null}
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

/** The "{n} notifications" count beside every Inbox filter option. */
function InboxNotificationCount({ count }: { count: number }) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  return (
    <span className="tabular-nums">
      {messages.inbox_filter_notification_count({
        count,
        formattedCount: formatNumber(count, locale),
      })}
    </span>
  );
}
