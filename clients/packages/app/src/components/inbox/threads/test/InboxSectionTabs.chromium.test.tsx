import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { Filter2Icon, InboxMarkUnreadIcon } from "@comma/ui/components/icons";
import { cleanup, render, screen } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { commaInboxConversationRailWidth } from "../../../shellGeometry";
import { shellLayout } from "@comma/ui/tokens";
import { HomeSpacesScope } from "../../../homeSpacesFlag";
import { SpaceChrome } from "../../../shell/SpaceChrome";
import { InboxSectionTabs } from "../InboxSectionTabs";

/** Where the bar stands in each shell, at its narrowest: the Inbox's own rail, the page's sidebar on the chrome. */
const shells = [
  {
    button: "comma-inbox-icon-button",
    gutter: 16,
    homeSpaces: false,
    Rail: "aside" as const,
    width: commaInboxConversationRailWidth,
  },
  {
    button: "comma-chrome-icon-button",
    gutter: 0,
    homeSpaces: true,
    Rail: SpaceChrome,
    width:
      shellLayout.sidebarMinWidth -
      shellLayout.sidebarInsetStart -
      shellLayout.sidebarInsetEnd,
  },
];

afterEach(cleanup);

describe.each(shells)(
  "Inbox section bar, Home Spaces $homeSpaces",
  ({ button, gutter, homeSpaces, Rail, width }) => {
    it("holds All, Tasks, Threads and both controls on one row at the rail's narrowest", () => {
      render(
        <CommaI18nProvider>
          <HomeSpacesScope enabled={homeSpaces}>
            <Rail style={{ width }}>
              <InboxSectionTabs
                onSectionChange={() => undefined}
                section="tasks"
                unread={{ tasks: true, threads: true }}
              >
                <button aria-label="Unread only" className={button} type="button">
                  <InboxMarkUnreadIcon />
                </button>
                <button aria-label="Filters" className={button} type="button">
                  <Filter2Icon />
                </button>
              </InboxSectionTabs>
            </Rail>
          </HomeSpacesScope>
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
      // The last control ends inside the rail's gutter.
      const end = items[items.length - 1]!.getBoundingClientRect().right;
      expect(end).toBeLessThanOrEqual(bar.getBoundingClientRect().right - gutter + 0.5);
    });
  }
);
