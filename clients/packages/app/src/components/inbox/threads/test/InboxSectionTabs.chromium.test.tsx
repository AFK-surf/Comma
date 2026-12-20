import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { Filter2Icon, InboxMarkUnreadIcon } from "@comma/ui/components/icons";
import { cleanup, render, screen } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { commaInboxConversationRailWidth } from "../../../shellGeometry";
import { InboxSectionTabs } from "../InboxSectionTabs";

afterEach(cleanup);

describe("Inbox section bar", () => {
  it("holds All, Tasks, Threads and both controls on one row at the rail's narrowest", () => {
    render(
      <CommaI18nProvider>
        <aside style={{ width: commaInboxConversationRailWidth }}>
          <InboxSectionTabs
            onSectionChange={() => undefined}
            section="tasks"
            unread={{ tasks: true, threads: true }}
          >
            <button
              aria-label="Unread only"
              className="comma-inbox-icon-button"
              type="button"
            >
              <InboxMarkUnreadIcon />
            </button>
            <button
              aria-label="Filters"
              className="comma-inbox-icon-button"
              type="button"
            >
              <Filter2Icon />
            </button>
          </InboxSectionTabs>
        </aside>
      </CommaI18nProvider>
    );
    const bar = screen.getByTestId("inbox-section-bar");
    expect(bar.scrollWidth).toBeLessThanOrEqual(bar.clientWidth);
    const items = [
      ...screen.getAllByRole("tab"),
      screen.getByRole("button", { name: "Unread only" }),
      screen.getByRole("button", { name: "Filters" }),
    ];
    const middles = items.map((item) => {
      const box = item.getBoundingClientRect();
      return Math.round(box.top + box.height / 2);
    });
    expect(new Set(middles).size).toBe(1);
    for (const tab of screen.getAllByRole("tab"))
      expect(tab.scrollWidth).toBeLessThanOrEqual(tab.clientWidth);
    // The last control ends inside the rail's 16px gutter.
    const end = items[items.length - 1]!.getBoundingClientRect().right;
    expect(end).toBeLessThanOrEqual(bar.getBoundingClientRect().right - 16 + 0.5);
  });
});
