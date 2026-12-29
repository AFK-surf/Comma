import { CommaI18nProvider } from "@comma/i18n/react";
import { fireEvent, render, screen } from "@comma/test-utils/render";
import { uiClock } from "@comma/ui/clock";
import { describe, expect, it, vi } from "vitest";
import type { HomeDailyMeetingReminder } from "../HomeDeskReminders";
import {
  CALENDAR_FLIP_LOGOS,
  MeetingDay,
  MeetingsConnectCardFace,
  NextMeeting,
} from "../HomeMeetingsFace";

const minute = 60_000;
const room = "https://meet.google.com/abc-defg-hij";

/** It goes on now, and came from one of the reader's two calendars. */
const now = uiClock.now();
const review: HomeDailyMeetingReminder = {
  id: "review",
  title: "Release Review",
  href: "https://calendar.google.com/event?eid=review",
  sourceId: "conn-work",
  sortMinutes: 0,
  occurrence: {
    id: "review",
    occurrenceKey: "review",
    title: "Release Review",
    startAt: new Date(now - 5 * minute).toISOString(),
    endAt: new Date(now + 25 * minute).toISOString(),
    attendeeCount: 2,
    meetingUrl: room,
    meetingPlatform: "google_meet",
    meetCode: "abc-defg-hij",
    htmlLink: null,
    sourceToolkit: "googlecalendar",
    organizerSelf: false,
    botEligible: false,
  },
};

describe.each([
  ["Regular", NextMeeting],
  ["Large", MeetingDay],
])("the meeting ahead on a %s card", (_, Face) => {
  const show = () => {
    const actions = { onLinkContextMenu: vi.fn(), onOpenUrl: vi.fn() };
    render(
      <CommaI18nProvider locale="en">
        <Face actions={actions} meetings={[review]} />
      </CommaI18nProvider>
    );
    return actions;
  };

  it("has its link's menu under a right click", () => {
    const { onLinkContextMenu } = show();
    fireEvent.contextMenu(screen.getByTestId("fp-daily-meeting-next"));
    expect(onLinkContextMenu).toHaveBeenCalledWith(expect.anything(), review.href, {
      sourceId: "conn-work",
    });
  });

  it("joins with the account its calendar is of", () => {
    const { onOpenUrl } = show();
    fireEvent.click(screen.getByTestId("fp-daily-meeting-join"));
    expect(onOpenUrl).toHaveBeenCalledWith(room, { sourceId: "conn-work" });
  });
});

describe("unconnected Meetings card face", () => {
  it.each(["regular", "large"] as const)(
    "renders all 6 flipping calendar/meeting logos, Connect CTA, and zero nested buttons in %s size",
    (size) => {
      const onClick = vi.fn();
      const { container } = render(
        <CommaI18nProvider locale="en">
          <button
            aria-label="Connect calendar for meetings"
            onClick={onClick}
            type="button"
          >
            <MeetingsConnectCardFace size={size} />
          </button>
        </CommaI18nProvider>
      );

      expect(container.querySelectorAll("button")).toHaveLength(1);
      expect(screen.getByText("Connect calendar for meetings")).toBeTruthy();
      expect(screen.getByText("Connect")).toBeTruthy();
      expect(container.querySelectorAll("[data-flip-logo]").length).toBe(
        CALENDAR_FLIP_LOGOS.length
      );
      if (size === "large") {
        expect(screen.getByText("Meetings")).toBeTruthy();
      }
      fireEvent.click(screen.getByText("Connect"));
      expect(onClick).toHaveBeenCalledTimes(1);
    }
  );
});
