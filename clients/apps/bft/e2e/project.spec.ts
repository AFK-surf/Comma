import { expect, test } from "@playwright/test";
import { context, ok, stubApi } from "./support";

const minutesAgo = (minutes: number) =>
  new Date(Date.now() - minutes * 60_000).toISOString();

const projectOverview = {
  project: {
    id: "p-1",
    name: "Support Desk",
    slug: "support",
    status: "active",
    created_at: minutesAgo(60 * 24 * 3),
    created_by: "Li Wei",
    role: "admin",
  },
  usage: {
    conversation_count: 100,
    token_total: 6_200_000,
    refreshed_at: minutesAgo(5),
    status: "ready",
  },
  recent_conversations: [
    {
      id: "c-1",
      title: "Refund above the $500 limit",
      status: "active",
      updated_at: minutesAgo(3),
      href: "/orgs/acme/projects/p-1/tasks/c-1",
    },
    {
      id: "c-2",
      title: null,
      status: null,
      updated_at: null,
      href: "/orgs/acme/projects/p-1/tasks/c-2",
    },
  ],
  connected_providers: ["slack", "github"],
  agents: {
    status: "ok",
    items: [
      {
        id: "a-1",
        name: "Front desk",
        role: "router",
        lifecycle: "provisioning",
      },
    ],
    truncated: false,
  },
};

const routes = {
  "/orgs/acme/context": ok(context),
  "/orgs/acme/projects/p-1/overview": ok(projectOverview),
  "/orgs/acme/projects/p-1/websites": ok({
    status: "ok",
    total: 7,
    items: Array.from({ length: 7 }, (_, index) => ({
      name: `site-${index + 1}`,
      url: `https://site-${index + 1}.sites.test`,
      agent_name: "Docs writer",
      agent_href: "/orgs/acme/projects/p-1/agents/a-3",
    })),
  }),
};

test("an Agent Swarm overview shows agents, recent conversations and links", async ({
  page,
}) => {
  await stubApi(page, routes);

  await page.goto("/orgs/acme/projects/p-1");

  const main = page.getByRole("main");
  await expect(
    main.getByRole("heading", { level: 1, name: "Support Desk" })
  ).toBeVisible();
  await expect(main.getByRole("link", { name: "Agent Swarms" })).toHaveAttribute(
    "href",
    "/orgs/acme/projects"
  );
  await expect(main.getByText("Created 3 days ago by Li Wei")).toBeVisible();
  await expect(main.getByRole("link", { name: "Settings" })).toHaveAttribute(
    "href",
    "/orgs/acme/projects/p-1/settings"
  );
  await expect(main.getByRole("link", { name: "Manage agents" })).toHaveAttribute(
    "href",
    "/orgs/acme/projects/p-1/agents"
  );

  // Metrics: the conversation count is labeled as a recent window.
  await expect(
    main.getByRole("heading", { name: "Recent conversations" }).first()
  ).toBeVisible();

  await expect(main.getByRole("link", { name: "Front desk" })).toHaveAttribute(
    "href",
    "/orgs/acme/projects/p-1/agents/a-1"
  );
  const router = main.getByRole("row", { name: /Front desk/ });
  await expect(router.getByText("Router", { exact: true })).toBeVisible();
  await expect(router.getByText("Setting up")).toBeVisible();
  await expect(
    main.getByRole("link", { name: "Refund above the $500 limit" })
  ).toHaveAttribute("href", "/orgs/acme/projects/p-1/tasks/c-1");
  await expect(main.getByRole("link", { name: "Untitled" })).toHaveAttribute(
    "href",
    "/orgs/acme/projects/p-1/tasks/c-2"
  );
  await expect(main.getByText("GitHub", { exact: true })).toBeVisible();

  // The Websites panel (the retired Websites page) lists the first five sites.
  const websites = main.getByRole("region", { name: "Websites" });
  await expect(websites.getByRole("link", { name: "site-1" })).toHaveAttribute(
    "href",
    "https://site-1.sites.test"
  );
  await expect(websites.getByRole("link", { name: "site-6" })).toHaveCount(0);
  await expect(websites.getByText("2 more not shown")).toBeVisible();
  await expect(
    websites.getByRole("link", { name: "Published by Docs writer" }).first()
  ).toHaveAttribute("href", "/orgs/acme/projects/p-1/agents/a-3");
});

test("Show all lists every website the API returns, with its address", async ({
  page,
}) => {
  await stubApi(page, {
    ...routes,
    "/orgs/acme/projects/p-1/websites": ok({
      status: "ok",
      total: 60,
      items: Array.from({ length: 50 }, (_, index) => ({
        name: `site-${index + 1}`,
        url: index === 49 ? null : `https://site-${index + 1}.sites.test`,
        agent_name: "Docs writer",
        agent_href: "/orgs/acme/projects/p-1/agents/a-3",
      })),
    }),
  });
  await page.goto("/orgs/acme/projects/p-1");

  const websites = page.getByRole("main").getByRole("region", { name: "Websites" });
  await expect(websites.getByText("55 more not shown")).toBeVisible();
  await websites.getByRole("button", { name: "Show all" }).click();

  const dialog = page.getByRole("dialog", { name: "Websites" });
  await expect(
    dialog.getByRole("link", { name: "https://site-49.sites.test" })
  ).toHaveAttribute("href", "https://site-49.sites.test");
  await expect(dialog.getByText("site-50", { exact: true })).toBeAttached();
  await expect(dialog.getByText("No address yet")).toBeAttached();
  await expect(dialog.getByText("Showing the first 50 of 60 websites.")).toBeAttached();

  await dialog.getByRole("button", { name: "Close" }).click();
  await expect(dialog).toHaveCount(0);
  // The Overview itself stays one screen; only the dialog scrolls.
  expect(
    await page.evaluate(
      () =>
        document.documentElement.scrollHeight - document.documentElement.clientHeight
    )
  ).toBeLessThanOrEqual(0);
});

test("the retired Websites page opens the Overview", async ({ page }) => {
  await stubApi(page, routes);
  await page.goto("/orgs/acme/projects/p-1/websites");
  await expect(page).toHaveURL(/\/orgs\/acme\/projects\/p-1$/);
  await expect(
    page.getByRole("main").getByRole("heading", { level: 1, name: "Support Desk" })
  ).toBeVisible();
});

test("a swarm member without the admin role does not see Settings", async ({
  page,
}) => {
  let overviewRequests = 0;
  await stubApi(page, {
    ...routes,
    "/orgs/acme/projects/p-1/overview": ok({
      ...projectOverview,
      project: { ...projectOverview.project, role: "user" },
      connected_providers: [],
      agents: { status: "unavailable", items: [], truncated: false },
    }),
  });
  page.on("request", (request) => {
    if (request.url().endsWith("/projects/p-1/overview")) overviewRequests += 1;
  });

  await page.goto("/orgs/acme/projects/p-1");

  const main = page.getByRole("main");
  await expect(
    main.getByRole("heading", { level: 1, name: "Support Desk" })
  ).toBeVisible();
  await expect(main.getByRole("link", { name: "Settings" })).toHaveCount(0);
  await expect(main.getByRole("link", { name: "Manage agents" })).toBeVisible();
  await expect(main.getByText("Member", { exact: true })).toBeVisible();
  await expect(main.getByRole("link", { name: "Connect an app" })).toHaveAttribute(
    "href",
    "/orgs/acme/projects/p-1/connections"
  );

  await expect(main.getByText("Agent list is temporarily unavailable.")).toBeVisible();
  const before = overviewRequests;
  await main.getByRole("button", { name: "Retry" }).click();
  await expect.poll(() => overviewRequests).toBeGreaterThan(before);
});

test("an Agent Swarm the user cannot open shows not found", async ({ page }) => {
  await stubApi(page, {
    "/orgs/acme/context": ok(context),
    "/orgs/acme/projects/gone/overview": {
      status: 404,
      body: {
        ok: false,
        error: { code: "project_not_found", message: "Agent Swarm not found." },
      },
    },
  });

  await page.goto("/orgs/acme/projects/gone");

  await expect(
    page.getByRole("heading", { name: "Agent Swarm not found" })
  ).toBeVisible();
  await expect(
    page.getByRole("link", { name: "Back to Agent Swarms" })
  ).toHaveAttribute("href", "/orgs/acme/projects");
});

test("the sidebar expands the active Agent Swarm's pages and moves in place", async ({
  page,
}) => {
  await stubApi(page, {
    ...routes,
    "/orgs/acme/overview": ok({
      project_count: 1,
      used_project_count: 1,
      conversation_count: 1,
      token_totals: { input: 0, output: 0, cache_read: 0, cache_write: 0, total: 0 },
      member_count: 1,
      runners: { total: 0, online: 0 },
      projects: [
        {
          id: "p-1",
          name: "Support Desk",
          conversation_count: 1,
          token_total: 0,
          status: "ready",
          refreshed_at: null,
        },
      ],
      attention: [],
    }),
  });

  await page.goto("/orgs/acme");
  const nav = page.getByRole("navigation", { name: "Organization navigation" });
  await expect(nav.getByRole("link", { name: "Tasks" })).toHaveCount(0);

  await page.goto("/orgs/acme/projects/p-1");
  // SPA-owned destinations below must navigate without a page load.
  await page.evaluate(() => {
    (window as unknown as { bftMarker: boolean }).bftMarker = true;
  });

  await expect(nav.getByRole("link", { name: "Overview" }).nth(1)).toHaveAttribute(
    "aria-current",
    "page"
  );
  for (const [label, path] of [
    ["Tasks", "/tasks"],
    ["Devices", "/devices"],
    ["Skills", "/skills"],
    ["Connections", "/connections"],
  ] as const) {
    await expect(nav.getByRole("link", { name: label, exact: true })).toHaveAttribute(
      "href",
      `/orgs/acme/projects/p-1${path}`
    );
  }

  await nav.getByRole("link", { name: "Overview" }).first().click();
  await expect(page).toHaveURL(/\/orgs\/acme$/);
  await expect(page.getByRole("heading", { level: 1, name: "Overview" })).toBeVisible();
  await expect(nav.getByRole("link", { name: "Tasks" })).toHaveCount(0);

  await page.getByRole("main").getByRole("link", { name: "Support Desk" }).click();
  await expect(page).toHaveURL(/\/orgs\/acme\/projects\/p-1$/);
  await expect(
    page.getByRole("main").getByRole("heading", { level: 1, name: "Support Desk" })
  ).toBeVisible();
  expect(
    await page.evaluate(() => (window as unknown as { bftMarker?: boolean }).bftMarker)
  ).toBe(true);

  // The command palette lists the active swarm's pages.
  await page.keyboard.press("ControlOrMeta+k");
  await page.keyboard.type("skills");
  await expect(page.getByRole("option", { name: /Skills/ })).toBeVisible();
});

const operatorOverview = {
  ...projectOverview,
  project: {
    ...projectOverview.project,
    kind: "operator",
    operator_role_template: "customer_support",
  },
};

const longText = (lines: string[]) => lines.join("\n");

/** An AI colleague at work, with every block of its badge filled. */
const operatorBadge = {
  operator: {
    role_template: "customer_support",
    charter: longText([
      "Answer customer tickets in the support channels.",
      "Never promise a refund above the $500 limit.",
      "Hand billing disputes to finance.",
    ]),
    day1_started: true,
    status: "active",
  },
  lead: { id: "usr_lin", name: "Lin Wu", email: "lin@example.com" },
  mentor: {
    person: { id: "usr_zhou", name: "Zhou Yu", email: "zhou@example.com" },
    workspace: { status: "none", name: null, station_name: null, connected: false },
  },
  router_agent_id: "a-1",
  plan: {
    status: "ready",
    content: longText(
      Array.from(
        { length: 16 },
        (_, index) => `${index + 1}. First-month win ${index + 1}`
      )
    ),
    revision: "rev-plan",
  },
  report: {
    status: "ready",
    content:
      "## 2026-12-11\n1) Answered 12 tickets\n\n## 2026-12-04\n1) Answered 9 tickets",
  },
  brain: {
    status: "ok",
    memory: { status: "ready", content: "- Refunds go to finance.", revision: "rev-m" },
    people: { status: "ready", content: "- Lin Wu: billing", revision: "rev-p" },
    skills: {
      status: "ok",
      items: [{ skill_id: "refunds", name: "Refunds", description: "When asked" }],
    },
  },
  channels: {
    status: "ok",
    chat_providers: ["slack"],
    day1_ready: true,
    day1_started: true,
  },
  listening: {
    status: "ok",
    chats: [{ provider: "slack", name: "support", listening: true }],
    listening_count: 1,
    total: 1,
  },
  plugins: {
    status: "ok",
    enabled: [{ plugin_id: "plg-linear", name: "Linear" }],
    recommended: [
      { plugin_id: "plg-zendesk", name: "Zendesk", enabled: true, state: "connected" },
      { plugin_id: "plg-stripe", name: "Stripe", enabled: true, state: "needs_setup" },
    ],
  },
  schedules: {
    status: "ok",
    items: [
      {
        kind: "beat",
        id: "sch-1",
        paused: false,
        cron: "0 9 * * 1-5",
        next_fire_at: null,
      },
      {
        kind: "digest",
        id: "sch-2",
        paused: false,
        cron: "0 20 * * 1-5",
        next_fire_at: null,
      },
    ],
  },
};

const operatorRoutes = {
  ...routes,
  "/orgs/acme/projects/p-1/overview": ok(operatorOverview),
  "/orgs/acme/projects/p-1/operator": ok({ operator: operatorBadge }),
  "/orgs/acme/projects/p-1/tasks": ok({
    project: { id: "p-1", name: "Support Desk", role: "admin" },
    status: "ok",
    tasks: [
      {
        id: "c-1",
        title: "Refund above the $500 limit",
        status: "active",
        kind: null,
        scheduled: false,
        updated_at: null,
        href: "/orgs/acme/projects/p-1/tasks/c-1",
      },
    ],
    next_cursor: null,
  }),
};

test("an AI colleague's overview scrolls to its last section on a laptop screen", async ({
  page,
}) => {
  await page.setViewportSize({ width: 1280, height: 800 });
  await stubApi(page, operatorRoutes);

  await page.goto("/orgs/acme/projects/p-1");

  const main = page.getByRole("main");
  const memory = main.getByRole("region", { name: "What it remembers" });
  const conversations = main.getByRole("region", { name: "Recent conversations" });
  await expect(memory).toBeVisible();
  await expect(conversations).toBeAttached();

  // The wheel over the badge scrolls the page down to the Swarm's lists.
  await page.mouse.move(640, 500);
  await page.mouse.wheel(0, 4000);
  await expect(conversations).toBeInViewport({ ratio: 1 });
  await expect(
    main.getByRole("heading", { level: 1, name: "Support Desk" })
  ).toBeInViewport();
});

test("the overview keeps its websites list when it turns out to be an AI colleague's", async ({
  page,
}) => {
  await stubApi(page, operatorRoutes);
  let websiteReads = 0;
  page.on("request", (request) => {
    if (new URL(request.url()).pathname.endsWith("/projects/p-1/websites")) {
      websiteReads += 1;
    }
  });
  // The overview answers only after the websites list is open.
  const { promise: overviewHeld, resolve: answerOverview } =
    Promise.withResolvers<void>();
  await page.route(
    "**/dashboard/api/v1/orgs/acme/projects/p-1/overview",
    async (route) => {
      await overviewHeld;
      await route.fulfill({ status: 200, json: ok(operatorOverview).body });
    }
  );

  await page.goto("/orgs/acme/projects/p-1");
  await page.getByRole("button", { name: "Show all" }).click();
  const dialog = page.getByRole("dialog", { name: "Websites" });
  await expect(dialog).toBeVisible();

  answerOverview();
  await expect(page.getByRole("region", { name: "AI colleague" })).toBeVisible();
  await expect(dialog).toBeVisible();
  expect(websiteReads).toBe(1);
});
