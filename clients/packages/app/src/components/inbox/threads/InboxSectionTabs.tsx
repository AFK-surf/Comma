import { useCommaMessages } from "@comma/i18n/react";
import type { ReactNode } from "react";
import type { InboxSection } from "./inboxSection";

/**
 * The Inbox's second header row: All, Tasks and Threads as pills on the left, the list's quick controls on the right.
 * A pill not chosen carries a dot while its list holds something unread that the chosen one does not show; All shows
 * everything, so beside it none does.
 */
export function InboxSectionTabs({
  children,
  section,
  onSectionChange,
  unread,
}: {
  /** The list's controls at the row's end. */
  children?: ReactNode;
  section: InboxSection;
  onSectionChange: (section: InboxSection) => void;
  unread: { tasks: boolean; threads: boolean };
}) {
  const messages = useCommaMessages();
  const tabs: { id: InboxSection; label: string; dot: boolean }[] = [
    { dot: false, id: "all", label: messages.inbox_tab_all() },
    {
      dot: section === "threads" && unread.tasks,
      id: "tasks",
      label: messages.inbox_tab_tasks(),
    },
    {
      dot: section === "tasks" && unread.threads,
      id: "threads",
      label: messages.inbox_tab_threads(),
    },
  ];
  return (
    <div className="comma-inbox-section-bar" data-testid="inbox-section-bar">
      <div
        aria-label={messages.inbox_tabs()}
        className="comma-inbox-section-tabs"
        data-testid="inbox-section-tabs"
        role="tablist"
      >
        {tabs.map((tab) => {
          const selected = tab.id === section;
          return (
            <button
              aria-selected={selected}
              className="comma-inbox-section-tab"
              data-selected={selected ? "true" : undefined}
              data-testid={`inbox-tab-${tab.id}`}
              key={tab.id}
              onClick={() => onSectionChange(tab.id)}
              role="tab"
              type="button"
            >
              <span>{tab.label}</span>
              {tab.dot ? (
                <>
                  <span
                    aria-hidden
                    className="comma-inbox-section-tab-dot"
                    data-testid={`inbox-tab-${tab.id}-unread`}
                  />
                  <span className="app-sr-only">{messages.router_thread_unread()}</span>
                </>
              ) : null}
            </button>
          );
        })}
      </div>
      {children ? <div className="comma-inbox-section-controls">{children}</div> : null}
    </div>
  );
}
