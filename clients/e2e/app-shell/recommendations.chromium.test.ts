import {
  oldMockEnvelope,
  settings,
  source,
} from "./fixtures/web-app/routes/recommendations-data";
import { expect, test } from "./support/page";
import { stepUntil, testClock } from "./support/virtual-time";
import { useWebApp } from "./support/web-app";

// A Routine briefing and the Routines settings, on the web app as one world
// (./support/web-app): the app, its client core's worker and the chat stub
// move on the test's time. The recommendations API is the stub's
// (./fixtures/web-app/routes/recommendations.ts): each test picks what it
// answers before its page opens.

// The briefing heading is a time-of-day greeting, so specs that only need it as
// a stable anchor must not pin one time of day. `briefing-heading.spec.ts` pins
// the wording against a fixed clock.
const greetingHeading = /^Good (morning|afternoon|evening), /;

// A Gmail Routine card whose one row is a sentence around a link chip.
const launchApprovalCard = {
  fallbackText: "Gmail flagged Launch approval.",
  id: "gmail",
  items: [
    {
      action: {
        label: "Review the launch approval",
        prompt: "Review the launch approval",
        requiresConfirmation: false,
        type: "open_task_form",
      },
      id: "launch-approval",
      parts: [
        { kind: "markdown", text: "Gmail flagged " },
        {
          kind: "inline-link",
          link: {
            href: "https://mail.google.com/mail/#all/198f2ab4c7d3e011",
            label: "Launch approval",
            sourceId: "local-gmail",
          },
        },
      ],
    },
  ],
  sourceIds: ["local-gmail"],
  template: "text-list@1",
  title: "Gmail",
};

const reminderUrl = "https://mail.google.com/mail/u/0/#inbox/launch-approval";
const reminderTranscript = [
  {
    actor_type: "agent",
    kind: "message",
    message_id: "reminder-earlier",
    created_at: 1_720_000_001,
    // Reminders stored before this contract keep a source block. Their text
    // stays readable as an ordinary message.
    content: [
      {
        type: "text" as const,
        text: "Reminder scheduled: Check the rollout checklist",
      },
      { type: "mail_reference" as const, source_key: "earlier-reminder" },
    ],
  },
  {
    actor_type: "agent",
    kind: "message",
    message_id: "reminder-current",
    created_at: 1_720_000_002,
    content: [
      {
        type: "text" as const,
        text: `Dana asked you to confirm the launch approval today so the Thursday announcement can go out. Want me to draft the reply?\n\n[Launch approval needed today](${reminderUrl})`,
      },
    ],
  },
];

const app = useWebApp(
  (title) =>
    title === "a proactive reminder reads as a Comma chat message with its source link"
      ? { workspaceTranscript: reminderTranscript }
      : {},
  // The tests wait in the page for frames and animations to finish.
  { routes: "recommendations", evaluationsStep: true }
);

type RecommendationCalls = {
  refreshes: number;
  reads: number;
  readFailures: number;
  queries: string[];
  proactiveWrites: { path: string; body: unknown }[];
  proactiveReads: string[];
};
/** What the app asked the stub's recommendations API so far. */
const calls = () =>
  app.stub().call("recommendationCalls") as Promise<RecommendationCalls>;

/**
 * Moves page time a frame at a time until `check` passes on what `read` gives
 * (as Playwright's `expect.poll` waits), then checks it once more so a
 * failure reports the value.
 */
async function eventually<T>(
  read: () => T | Promise<T>,
  check: (value: T) => void,
  frames?: number
) {
  await stepUntil(
    async () => {
      try {
        check(await read());
        return true;
      } catch {
        return false;
      }
    },
    frames === undefined ? {} : { frames }
  );
  check(await read());
}

test("a rejected real refresh replaces stale mock recommendations with canonical empty state", async ({
  page,
}) => {
  await app.stub().call("setRecommendations", { name: "rejected-refresh" });

  await page.setViewportSize({ width: 1440, height: 900 });
  await app.open(page);

  await expect(page.getByRole("heading", { name: greetingHeading })).toBeVisible();
  await page.getByTestId("fp-greeting-subtitle").click();
  // One card shows at a time; the counter names the deck's size.
  const counter = page.getByTestId("fp-deck-counter");
  const cards = page.getByTestId("fp-card-feed");
  await expect(counter).toHaveText("1 / 6");

  const refreshControl = page.getByTestId("fp-refresh-briefing");
  await expect(refreshControl).toBeVisible();
  await expect(refreshControl).toBeEnabled();
  await refreshControl.click();

  await expect(page.getByText("Connect apps to get your daily briefing")).toBeVisible();
  await expect(cards).toHaveCount(0);
  await expect(refreshControl).toBeDisabled();
});

test("exhausted Routine credits show one actionable toast and a new refusal shows it again", async ({
  page,
}) => {
  await app.stub().call("setRecommendations", { name: "no-credits" });
  await page.setViewportSize({ width: 1440, height: 900 });
  await app.open(page);
  const notice = page.getByTestId("out-of-credits");
  await expect(notice).toHaveCount(1);
  await expect(notice).toContainText("Out of Comma credits");
  await notice.getByRole("button", { name: "Dismiss notification" }).click();
  await expect(notice).toHaveCount(0);

  const previousReads = (await calls()).reads;
  // A minute later, on the world's time: the page and its core both.
  await testClock().advance(61_000);
  await page.evaluate(() => window.dispatchEvent(new Event("focus")));
  await eventually(
    async () => (await calls()).reads,
    (value) => expect(value).toBeGreaterThan(previousReads)
  );
  await expect(notice).toHaveCount(0);

  await page.getByTestId("fp-greeting-subtitle").click();
  await page.getByTestId("fp-refresh-briefing").click();
  await eventually(
    async () => (await calls()).refreshes,
    (value) => expect(value).toBeGreaterThan(0)
  );
  await testClock().advance(2_100);
  await expect(notice).toHaveCount(1);
  await notice.getByRole("button", { name: "Add credits" }).click();
  await expect(page).toHaveURL(/#\/settings\?category=usage-billing$/);
  await testClock().advance(500);
  await expect(notice).toHaveCount(0);
});

test("failed generation and unreadable refresh retain the briefing until an authoritative read revokes it", async ({
  page,
}) => {
  await app.stub().call("setRecommendations", { name: "fallback" });
  await page.setViewportSize({ width: 1440, height: 900 });
  await app.open(page);
  await page.getByTestId("fp-greeting-subtitle").click();
  // One card shows at a time; the counter names the deck's size.
  const counter = page.getByTestId("fp-deck-counter");
  const cards = page.getByTestId("fp-card-feed");
  await expect(counter).toHaveText("1 / 6");

  const refresh = page.getByTestId("fp-refresh-briefing");
  await refresh.click();
  // The failed refresh keeps the previous briefing without a notice.
  await expect(page.getByTestId("routine-problem-toast")).toHaveCount(0);
  await expect(counter).toHaveText("1 / 6");

  await refresh.click();
  await eventually(
    async () => (await calls()).readFailures,
    (value) => expect(value).toBeGreaterThan(0)
  );
  await expect(counter).toHaveText("1 / 6");
  await expect(page.getByText("Routines are unavailable")).toHaveCount(0);

  await refresh.click();
  await expect(cards).toHaveCount(0);
});

test("the app language is an account setting that every device follows", async ({
  page,
}) => {
  await app.stub().call("setRecommendations", { name: "empty" });
  const profileWrites = () => app.stub().call("profileWrites") as Promise<unknown[]>;

  // An account without a language takes this device's language once.
  await app.open(page, "/#/settings?category=general");
  await eventually(profileWrites, (value) => expect(value).toEqual([{ locale: "en" }]));

  const languageControl = page.locator(
    '[data-setting-id="app.language"] [data-slot="settings-control"] button'
  );
  await languageControl.click();
  await expect(page.getByRole("option", { name: "Auto detect" })).toHaveCount(0);
  await page.getByRole("option", { name: "Simplified Chinese" }).click();
  await eventually(profileWrites, (value) =>
    expect(value).toEqual([{ locale: "en" }, { locale: "zh-CN" }])
  );
  await expect(page.locator("html")).toHaveAttribute("lang", "zh-CN");

  // Another device with a stale local choice follows the account.
  await page.evaluate(() => {
    localStorage.setItem(
      "comma.client-settings",
      JSON.stringify({
        ...JSON.parse(localStorage.getItem("comma.client-settings") ?? "{}"),
        localePreference: "en",
      })
    );
  });
  await page.reload();
  await expect(page.locator("html")).toHaveAttribute("lang", "zh-CN");
  expect(await profileWrites()).toHaveLength(2);
  // Routine reads never carry the language; the server reads the account.
  expect((await calls()).queries.every((query) => !query.includes("locale"))).toBe(
    true
  );
});

test("Routines settings turn the owner's proactive messages off for the active workspace", async ({
  page,
}) => {
  await app.stub().call("setRecommendations", { name: "proactive" });
  await page.addInitScript(() => {
    localStorage.setItem("comma.activeWorkspaceId", "ws-active");
  });

  await app.open(page, "/#/settings?category=recommendations");
  // The window hands its stored selection to the core, which then reads that workspace's setting.
  await eventually(
    async () => (await calls()).proactiveReads,
    (value) => expect(value).toContain("/v1/comma/groups/grp-active/proactive")
  );
  const proactiveSwitch = page.getByRole("switch", { name: "Proactive messages" });
  await expect(proactiveSwitch).toBeChecked();
  await expect(proactiveSwitch).toBeEnabled();

  await proactiveSwitch
    .locator("xpath=ancestor::label")
    .locator(".comma-toggle")
    .click();
  await expect(proactiveSwitch).not.toBeChecked();
  await eventually(
    async () => (await calls()).proactiveWrites,
    (value) =>
      expect(value).toEqual([
        {
          path: "/v1/comma/groups/grp-active/proactive",
          body: { enabled: false, request_id: expect.any(String) },
        },
      ])
  );

  // Proactive messages judge the member's own items.
  const memberSwitch = page.getByRole("switch", { name: "Only matters involving me" });
  await memberSwitch.locator("xpath=ancestor::label").locator(".comma-toggle").click();
  await expect(proactiveSwitch).toBeDisabled();
  await expect(
    page.getByText("Turn on Only matters involving me to use proactive messages.")
  ).toBeVisible();
});

test("opening the Chat Sidebar from a Home card source link keeps the content frame anchored", async ({
  page,
}) => {
  const linkEnvelope = {
    settings: {
      ...settings,
      sources: [
        {
          ...source,
          appId: "gmail",
          appName: "Gmail",
          connectionId: "local-gmail",
          label: "Gmail",
        },
      ],
    },
    snapshot: {
      cards: [launchApprovalCard],
      generatedAt: 1,
      generation: 1,
      protocolVersion: 1,
      sourceRevision: 1,
      summary: [{ kind: "markdown", text: "Good morning.\n\nGmail flagged a mail." }],
      templateCatalogVersion: 1,
      warnings: [],
    },
    state: "fresh",
  };
  // Samples the content frame for ~400ms and reports any horizontal drift.
  const watchContentFrame = () =>
    page.evaluate(() => {
      const content = document.querySelector<HTMLElement>(".comma-content")!;
      const outlet = document.querySelector<HTMLElement>(".comma-route-outlet")!;
      const startLeft = Math.round(outlet.getBoundingClientRect().left);
      const maxScrollLeft = { value: 0 };
      const outletLefts = new Set<number>([startLeft]);
      const start = performance.now();
      (window as unknown as { commaFrameWatch?: Promise<unknown> }).commaFrameWatch =
        new Promise<{ maxScrollLeft: number; outletLefts: number[] }>((resolve) => {
          const tick = () => {
            maxScrollLeft.value = Math.max(maxScrollLeft.value, content.scrollLeft);
            outletLefts.add(Math.round(outlet.getBoundingClientRect().left));
            if (performance.now() - start < 400) {
              requestAnimationFrame(tick);
              return;
            }
            resolve({
              maxScrollLeft: maxScrollLeft.value,
              outletLefts: [...outletLefts],
            });
          };
          requestAnimationFrame(tick);
        });
    });
  const readContentFrame = () =>
    page.evaluate(
      () => (window as unknown as { commaFrameWatch: Promise<unknown> }).commaFrameWatch
    );

  await page.setViewportSize({ width: 1600, height: 900 });
  await app
    .stub()
    .call("setRecommendations", { name: "fixed", envelope: linkEnvelope });

  await app.open(page);
  await expect(page.getByRole("heading", { name: greetingHeading })).toBeVisible();
  const chatSidebar = page.locator(".comma-content > .comma-chat-sidebar");
  await expect(chatSidebar).toHaveAttribute("data-open", "false");
  const outletLeft = await page
    .locator(".comma-route-outlet")
    .evaluate((element) => Math.round(element.getBoundingClientRect().left));

  // Opening from the card source link must not scroll the clipped content frame
  // while the sidebar width is still animating.
  await page.getByTestId("fp-greeting-subtitle").click();
  await watchContentFrame();
  await page.locator('[data-testid^="fp-source-"]').first().click();
  await expect(chatSidebar).toHaveAttribute("data-open", "true");
  await expect(page.getByRole("tab", { name: /Gmail/ })).toBeVisible();
  expect(await readContentFrame()).toEqual({
    maxScrollLeft: 0,
    outletLefts: [outletLeft],
  });

  // The close affordance stays inside its tab even though the shell lifts
  // header controls with an unlayered `position: relative` rule.
  const browserTabItem = page.locator(
    '.comma-right-sidebar-tab-item[data-closable="true"]'
  );
  await browserTabItem.hover();
  const closeGeometry = await browserTabItem.evaluate((item) => {
    const tab = item.querySelector(".comma-right-sidebar-tab")!.getBoundingClientRect();
    const close = item
      .querySelector(".comma-right-sidebar-tab-close")!
      .getBoundingClientRect();
    return {
      inside:
        close.top >= tab.top - 0.5 &&
        close.bottom <= tab.bottom + 0.5 &&
        close.right <= tab.right + 0.5,
      position: getComputedStyle(item.querySelector(".comma-right-sidebar-tab-close")!)
        .position,
    };
  });
  expect(closeGeometry).toEqual({ inside: true, position: "absolute" });

  // Reopening with the keyboard shortcut must stay anchored as well.
  await page.keyboard.press("ControlOrMeta+Alt+KeyB");
  await expect(chatSidebar).toHaveAttribute("data-open", "false");
  await eventually(
    () =>
      page
        .locator(".comma-route-outlet")
        .evaluate((element) => Math.round(element.getBoundingClientRect().width)),
    (value) => expect(value).toBeGreaterThan(1200)
  );
  await watchContentFrame();
  await page.keyboard.press("ControlOrMeta+Alt+KeyB");
  await expect(chatSidebar).toHaveAttribute("data-open", "true");
  expect(await readContentFrame()).toEqual({
    maxScrollLeft: 0,
    outletLefts: [outletLeft],
  });
});

test("a Routine prompt shown in the text field continues the focused draft", async ({
  page,
}) => {
  const envelope = structuredClone(oldMockEnvelope);
  const sourcePrompt =
    "Help me review COMMA-143\n\nhttps://linear.app/comma/issue/COMMA-143";
  envelope.snapshot.cards[0]!.items[0]!.action.prompt = sourcePrompt;
  await app.stub().call("setRecommendations", { name: "fixed", envelope });
  await page.setViewportSize({ width: 1440, height: 900 });
  await app.open(page);

  const routerColumn = page.getByTestId("fp-router-hemisphere");
  const composer = routerColumn.getByRole("textbox", { name: "AI prompt" });
  const showInTextField = () =>
    routerColumn
      .locator('[data-slot="snippet-attachment"]')
      .getByRole("button", { name: /^Show .* in text field$/ })
      .click();

  // The deck window shows one card at a time: open it and turn to a card
  // that can be staged, other than the one staged before. Staging closes it.
  const stageCard = async (other?: string | null) => {
    await page.getByTestId("fp-greeting-subtitle").click();
    const discuss = page.locator(
      '[data-testid="fp-card-feed"] [data-testid^="fp-discuss-"]'
    );
    for (let turn = 0; turn < 12; turn++) {
      if ((await discuss.count()) > 0) {
        const id = await discuss.getAttribute("data-testid");
        if (id !== other) {
          await discuss.click();
          return id;
        }
      }
      await page.getByTestId("fp-deck-next").click();
    }
    throw new Error("No card in the deck can be staged");
  };

  const staged = await stageCard();
  await showInTextField();
  const firstDraft = (await composer.textContent()) ?? "";
  expect(firstDraft.length).toBeGreaterThan(0);
  await expect(composer).toBeFocused();

  // Staging a second card's prompt after an earlier draft starts its own paragraph,
  // and typing continues after it.
  await stageCard(staged);
  await showInTextField();
  await expect(composer).toBeFocused();
  await page.keyboard.type(" ok");
  const combined = (await composer.textContent()) ?? "";
  expect(combined.startsWith(`${firstDraft}\n\n`)).toBe(true);
  expect(combined.endsWith(" ok")).toBe(true);
});

test("a proactive reminder reads as a Comma chat message with its source link", async ({
  page,
}) => {
  const url = reminderUrl;
  await app
    .stub()
    .call("setRecommendations", { name: "fixed", envelope: oldMockEnvelope });
  await app.open(page);
  const routerColumn = page.getByTestId("fp-router-hemisphere");
  await expect(
    routerColumn.getByText("Want me to draft the reply?", { exact: false })
  ).toBeVisible();
  await expect(
    routerColumn.getByRole("link", {
      name: "Launch approval needed today",
      exact: true,
    })
  ).toHaveAttribute("href", url);
  await expect(
    routerColumn.getByText("Reminder scheduled: Check the rollout checklist", {
      exact: true,
    })
  ).toBeVisible();
});
