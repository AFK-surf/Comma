import { mkdirSync } from "node:fs";
import { resolve } from "node:path";
import { expect, test, type Page } from "@playwright/test";
import { injectCsrfToken, ok, routeApi, type RecordedRequest } from "./support";

const captureDir = process.env.TEAM_ONBOARDING_SHOT_DIR
  ? resolve(process.env.TEAM_ONBOARDING_SHOT_DIR)
  : null;

function onboardingPayload(overrides: Record<string, unknown> = {}) {
  return {
    org: { slug: "northstar", name: "Northstar", role: "owner" },
    project: { id: "prj_1", name: "Northstar", slug: "northstar" },
    can_create_project: true,
    billing: {
      ready: true,
      status: "known",
      entitlement_mode: "credits",
      can_manage: true,
      current_credits: 5000,
      daily_spend_cap_credits: null,
      controls_status: "known",
    },
    slack: {
      status: "not_connected",
      connected: false,
      installed: false,
      connect_id: null,
      workspace_name: null,
      install_url: null,
      manifest_create_url: "https://api.slack.com/apps?new_app=1&manifest_json=%7B%7D",
      missing_scopes: [],
      scope_status: "unknown",
    },
    milestones: {
      org_and_billing_ready: {
        ready: true,
        status: "known",
        org_status: "active",
        entitlement_mode: "credits",
        current_credits: 5000,
      },
      default_swarm_ready: {
        ready: true,
        status: "known",
        project_id: "prj_1",
        salix_group_id: "grp_1",
        router_ready: true,
        remote_ready: true,
      },
      slack_app_configured: {
        ready: false,
        status: "not_connected",
        connect_id: null,
        app_id: null,
      },
      slack_oauth_installed: {
        ready: false,
        status: "not_connected",
        workspace_name: null,
        missing_scopes: [],
        scope_status: "unknown",
      },
      bot_joined_channel: {
        ready: false,
        status: "known",
        channel_count: 0,
      },
      tool_or_monoid_connected: {
        ready: false,
        status: "known",
        optional: true,
        oauth_connected: false,
        composio_connected: false,
        monoid_connected: false,
        monoid_bound: false,
      },
      first_activity_seen: {
        ready: false,
        status: "known",
        slack_activity_seen: false,
        observed_slack_conversations: 0,
        count_is_lower_bound: false,
      },
    },
    blocked_stage: "slack_app_configured",
    waiting_on: "customer",
    next_action: "Create and connect a Slack app",
    ...overrides,
  };
}

const okBotChecks = (joined = 0) => ({
  recorded: true,
  warning: null,
  checks: {
    ran_at: "2026-12-29T10:00:00Z",
    gates: [
      {
        gate_id: "credentials",
        label: "Slack app credentials & OAuth install",
        status: "ok",
        reason_class: "configured",
        next_action: null,
        required: true,
        evidence: {},
      },
      {
        gate_id: "token_live",
        label: "Bot token live",
        status: "ok",
        reason_class: "token_valid",
        next_action: null,
        required: true,
        evidence: {},
      },
      {
        gate_id: "scopes",
        label: "Required Slack bot scopes granted",
        status: "ok",
        reason_class: "scopes_complete",
        next_action: null,
        required: true,
        evidence: { missing_scopes: [] },
      },
      {
        gate_id: "channels_joined",
        label: "Bot joined at least one channel",
        status: joined > 0 ? "ok" : "needs_manual",
        reason_class: joined > 0 ? "channels_joined" : "no_channels_joined",
        next_action: null,
        required: true,
        evidence: { channels_joined: joined, truncated: false },
      },
    ],
  },
});

const publicChannels = {
  connect_id: "con_slack_1",
  truncated: false,
  channels: [
    {
      id: "C01GEN",
      name: "general",
      is_member: false,
      num_members: 48,
      is_ext_shared: false,
    },
    {
      id: "C02ENG",
      name: "eng",
      is_member: false,
      num_members: 23,
      is_ext_shared: false,
    },
    {
      id: "C03ALERTS",
      name: "checkout-alerts",
      is_member: false,
      num_members: 14,
      is_ext_shared: false,
    },
    {
      id: "C04EXT",
      name: "ext-harbor",
      is_member: false,
      num_members: 11,
      is_ext_shared: true,
    },
  ],
};

function trackConsoleErrors(page: Page) {
  const errors: string[] = [];
  page.on("console", (msg) => {
    if (msg.type() === "error") errors.push(msg.text());
  });
  page.on("pageerror", (err) => errors.push(err.message));
  return errors;
}

async function injectLocale(page: Page, locale: "en" | "zh_Hans") {
  await page.route("**/*", async (route) => {
    if (route.request().resourceType() !== "document") return route.fallback();
    const response = await route.fetch();
    const meta = `<meta name="bft-locale" content="${locale}" />`;
    await route.fulfill({
      response,
      body: (await response.text()).replace("</head>", `${meta}</head>`),
    });
  });
}

async function assertNoHorizontalOverflow(page: Page) {
  const overflows = await page.evaluate(() => {
    const vw = window.innerWidth;
    const issues: string[] = [];
    if (document.documentElement.scrollWidth > vw + 1) {
      issues.push(`html:${document.documentElement.scrollWidth}>${vw}`);
    }
    const root = document.querySelector(".to-root");
    if (root && root.scrollWidth > root.clientWidth + 1) {
      issues.push(`to-root:${root.scrollWidth}>${root.clientWidth}`);
    }
    for (const el of document.querySelectorAll(".to-app, .to-panel, .to-ch, .to-fin")) {
      const rect = el.getBoundingClientRect();
      if (rect.width > 0 && rect.right > vw + 1) {
        issues.push(`${el.className}:${Math.round(rect.right)}>${vw}`);
      }
    }
    return issues;
  });
  expect(overflows).toEqual([]);
}

async function maybeShot(page: Page, filename: string) {
  if (!captureDir) return;
  await page.evaluate(() => {
    for (const animation of document.getAnimations()) {
      animation.finish();
    }
  });
  mkdirSync(captureDir, { recursive: true });
  await page.screenshot({ path: resolve(captureDir, filename), fullPage: false });
}

test("S1a bot naming (desktop light & mobile 390x844 dark), S1b one-time code (desktop light), and S2b manual 4-field expansion", async ({
  browser,
}) => {
  const context = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    deviceScaleFactor: 2,
  });
  const page = await context.newPage();
  const errors = trackConsoleErrors(page);

  await injectLocale(page, "zh_Hans");
  await injectCsrfToken(page);
  await routeApi(page, (req: RecordedRequest) => {
    if (req.method === "GET" && req.path === "/orgs/northstar/onboarding/team") {
      return ok(onboardingPayload());
    }
    if (
      req.method === "GET" &&
      req.path.startsWith("/orgs/northstar/projects/prj_1/connections/slack/manifest")
    ) {
      return ok({
        manifest: {
          json: "{}",
          create_url:
            "https://api.slack.com/apps?new_app=1&manifest_json=%7B%22name%22%3A%22Northstar%22%7D",
          redirect_url: null,
          events_url: null,
          interactions_url: null,
        },
      });
    }
    return undefined;
  });

  // 1. Desktop light S1a: Name your Slack bot (default "Comma", @comma preview, single CTA)
  await page.goto("/onboarding/team?org=northstar&theme=light");
  await expect(
    page.getByRole("heading", { name: "给你的 Slack 助手起个名字" })
  ).toBeVisible();
  await expect(page.locator('input[name="bot_name"]')).toHaveValue("Comma");
  await expect(page.getByText("@comma", { exact: true })).toBeVisible();
  await expect(page.locator('input[name="config_token"]')).toHaveCount(0);
  await expect(page.locator('input[name="client_secret"]')).toHaveCount(0);
  await assertNoHorizontalOverflow(page);
  await maybeShot(page, "fable-s1a-desktop-light-1440x900@2x.png");

  // 2. Rename to Northstar -> S1b: one-time code (desktop light)
  await page.locator('input[name="bot_name"]').fill("Northstar");
  await expect(page.getByText("@northstar", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "继续" }).click();
  await expect(
    page.getByRole("heading", { name: "让 Slack 创建“Northstar”" })
  ).toBeVisible();
  await expect(page.getByRole("button", { name: "改名" })).toBeVisible();
  await expect(page.getByRole("link", { name: "去 Slack 生成授权码" })).toBeVisible();
  await expect(page.locator('input[name="config_token"]')).toHaveAttribute(
    "type",
    "password"
  );
  await expect(page.getByText("贴上就自动创建。码只用这一次，不保存。")).toBeVisible();
  await assertNoHorizontalOverflow(page);
  await maybeShot(page, "fable-s1b-desktop-light-1440x900@2x.png");

  // S2a -> S2b manual 4-field check
  await page
    .getByRole("button", { name: "公司不允许粘贴？改用手动填 4 个密钥" })
    .click();
  await expect(page.getByRole("heading", { name: "在 Slack 里建应用" })).toBeVisible();
  await page.getByRole("button", { name: "已经建好了，直接填密钥" }).click();
  await expect(page.getByText("应用已建好")).toBeVisible();
  await expect(page.locator('input[name="client_secret"]')).toHaveAttribute(
    "type",
    "password"
  );
  await expect(page.locator('input[name="signing_secret"]')).toHaveAttribute(
    "type",
    "password"
  );
  await assertNoHorizontalOverflow(page);

  expect(errors).toEqual([]);
  await context.close();

  // 3. Mobile 390x844 dark @3x S1a bot naming landing
  const mobileS1Ctx = await browser.newContext({
    viewport: { width: 390, height: 844 },
    deviceScaleFactor: 3,
    isMobile: true,
    hasTouch: true,
  });
  const mobileS1Page = await mobileS1Ctx.newPage();
  const mobileS1Errors = trackConsoleErrors(mobileS1Page);
  await injectLocale(mobileS1Page, "zh_Hans");
  await injectCsrfToken(mobileS1Page);
  await routeApi(mobileS1Page, (req: RecordedRequest) => {
    if (req.method === "GET" && req.path === "/orgs/northstar/onboarding/team") {
      return ok(onboardingPayload());
    }
    return undefined;
  });

  await mobileS1Page.goto("/onboarding/team?org=northstar&theme=dark");
  await expect(
    mobileS1Page.getByRole("heading", { name: "给你的 Slack 助手起个名字" })
  ).toBeVisible();
  await expect(mobileS1Page.locator('input[name="bot_name"]')).toHaveValue("Comma");
  await expect(mobileS1Page.getByText("@comma", { exact: true })).toBeVisible();
  await assertNoHorizontalOverflow(mobileS1Page);
  await maybeShot(mobileS1Page, "fable-s1a-mobile-dark-390x844@3x.png");

  await mobileS1Page.locator('input[name="bot_name"]').fill("Northstar");
  await mobileS1Page.getByRole("button", { name: "继续" }).click();
  await expect(
    mobileS1Page.getByRole("heading", { name: "让 Slack 创建“Northstar”" })
  ).toBeVisible();
  await expect(
    mobileS1Page.getByRole("link", { name: "去 Slack 生成授权码" })
  ).toBeVisible();
  await assertNoHorizontalOverflow(mobileS1Page);
  await maybeShot(mobileS1Page, "fable-s1b-mobile-dark-390x844@3x.png");
  expect(mobileS1Errors).toEqual([]);
  await mobileS1Ctx.close();
});

test("S4 channel picker (desktop light & mobile 390x844 dark) and S5 done stage (mobile 390x844 dark)", async ({
  browser,
}) => {
  const connected = onboardingPayload({
    slack: {
      status: "installed",
      connected: true,
      installed: true,
      connect_id: "con_slack_1",
      workspace_name: "Northstar",
      install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
      manifest_create_url: null,
      missing_scopes: [],
      scope_status: "known",
    },
    milestones: {
      ...onboardingPayload().milestones,
      slack_app_configured: {
        ready: true,
        status: "installed",
        connect_id: "con_slack_1",
        app_id: "A08K2M4QX7T",
      },
    },
  });

  const joinBodies: Array<{ channel_ids: string[]; enable_triage: boolean }> = [];
  const reportBodies: Array<{ connect_id: string; channel_ids: string[] }> = [];
  let completeWizardCalls = 0;
  let joinedCount = 0;

  const handleApi = (req: RecordedRequest) => {
    if (req.method === "GET" && req.path === "/orgs/northstar/onboarding/team") {
      return ok(connected);
    }
    if (
      req.method === "POST" &&
      req.path ===
        "/orgs/northstar/projects/prj_1/connections/slack/con_slack_1/bot-checks"
    ) {
      return ok(okBotChecks(joinedCount));
    }
    if (
      req.method === "GET" &&
      req.path ===
        "/orgs/northstar/projects/prj_1/connections/slack/con_slack_1/public-channels"
    ) {
      return ok(publicChannels);
    }
    if (
      req.method === "POST" &&
      req.path ===
        "/orgs/northstar/projects/prj_1/connections/slack/con_slack_1/join-channels"
    ) {
      const body = req.body as { channel_ids: string[]; enable_triage: boolean };
      joinBodies.push(body);
      joinedCount += body.channel_ids.length;
      return ok({
        connect_id: "con_slack_1",
        triage_enabled: body.enable_triage,
        results: body.channel_ids.map((id) => ({
          channel_id: id,
          ok: true,
          name: id === "C02ENG" ? "eng" : "ext-harbor",
          is_ext_shared: id === "C04EXT",
          triage_enabled: id === "C02ENG" ? body.enable_triage : false,
          triage_skipped_reason:
            body.enable_triage && id === "C04EXT" ? "external_shared_channel" : null,
          error: null,
        })),
      });
    }
    if (
      req.method === "POST" &&
      req.path === "/orgs/northstar/projects/prj_1/slack-onboarding-report"
    ) {
      reportBodies.push(req.body as { connect_id: string; channel_ids: string[] });
      return ok({ triggered: true });
    }
    if (
      req.method === "GET" &&
      req.path === "/orgs/northstar/projects/prj_1/stillfail"
    ) {
      return ok({
        project: { id: "prj_1", name: "Northstar", role: "admin" },
        days: 30,
        stations: [],
        tasks: [],
        usage: [],
        takeover: null,
      });
    }
    if (req.method === "POST" && req.path === "/onboarding/complete") {
      completeWizardCalls += 1;
      return ok({ redirect: "/orgs/northstar", notice: null });
    }
    return undefined;
  };

  // 3. Desktop light S4 channel picker (no right sidebar, status button, trailing trigger & lock)
  const desktopCtx = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    deviceScaleFactor: 2,
  });
  const desktopPage = await desktopCtx.newPage();
  const desktopErrors = trackConsoleErrors(desktopPage);
  await injectLocale(desktopPage, "zh_Hans");
  await injectCsrfToken(desktopPage);
  await routeApi(desktopPage, handleApi);

  await desktopPage.goto("/onboarding/team?org=northstar&theme=light");
  await expect(
    desktopPage.getByRole("heading", { name: "先选一两个频道" })
  ).toBeVisible();
  await expect(desktopPage.getByRole("button", { name: "Slack 已连通" })).toBeVisible();
  await desktopPage.getByRole("checkbox", { name: "#eng" }).click();
  await desktopPage.getByRole("checkbox", { name: "#ext-harbor" }).click();
  await expect(
    desktopPage.getByRole("button", { name: "#eng 里怎么帮忙" })
  ).toContainText("主动帮忙");
  await assertNoHorizontalOverflow(desktopPage);
  await maybeShot(desktopPage, "zanwei-team-onboarding-s4-light-1440x900@2x.png");

  const desktopComplete = desktopPage.waitForResponse(
    (res) =>
      res.request().method() === "POST" &&
      res.url().includes("/dashboard/api/v1/onboarding/complete")
  );
  await desktopPage.getByRole("button", { name: "加入所选频道（2）" }).click();
  await expect(
    desktopPage.getByRole("heading", { name: "已进 2 个频道" })
  ).toBeVisible();
  await desktopComplete;
  await expect(desktopPage.getByText("eng")).toBeVisible();
  await expect(desktopPage.getByText("ext-harbor")).toBeVisible();
  await expect(desktopPage.getByRole("link", { name: "打开 Slack" })).toHaveAttribute(
    "href",
    "https://slack.com/app_redirect?app=A08K2M4QX7T"
  );
  await expect(
    desktopPage.getByRole("link", { name: "团队在用 Monoid？随时可以连上" })
  ).toHaveAttribute("href", "/orgs/northstar/projects/prj_1/stillfail");
  await expect(desktopPage.getByRole("link", { name: "连接 GitHub" })).toBeVisible();
  expect(completeWizardCalls).toBe(1);
  expect(joinBodies).toEqual([
    { channel_ids: ["C02ENG"], enable_triage: true },
    { channel_ids: ["C04EXT"], enable_triage: false },
  ]);
  expect(reportBodies).toEqual([
    { connect_id: "con_slack_1", channel_ids: ["C02ENG", "C04EXT"] },
  ]);
  expect(desktopErrors).toEqual([]);
  await desktopCtx.close();

  // 4 & 5. Mobile 390x844 dark @3x S4 channel picker + S5 done stage
  joinBodies.length = 0;
  reportBodies.length = 0;
  completeWizardCalls = 0;
  joinedCount = 0;
  const mobileCtx = await browser.newContext({
    viewport: { width: 390, height: 844 },
    deviceScaleFactor: 3,
    isMobile: true,
    hasTouch: true,
  });
  const mobilePage = await mobileCtx.newPage();
  const mobileErrors = trackConsoleErrors(mobilePage);
  await injectLocale(mobilePage, "zh_Hans");
  await injectCsrfToken(mobilePage);
  await routeApi(mobilePage, handleApi);

  await mobilePage.goto("/onboarding/team?org=northstar&theme=dark");
  await expect(
    mobilePage.getByRole("heading", { name: "先选一两个频道" })
  ).toBeVisible();
  await expect(mobilePage.getByRole("button", { name: "Slack 已连通" })).toBeVisible();
  // Tap directly on the center of the decorative "+" icon to verify pointer-events pass through to .to-hit
  const engRow = mobilePage.locator(".to-ch", { hasText: "eng" }).first();
  const engPlusBox = await engRow.locator(".to-add").boundingBox();
  expect(engPlusBox).not.toBeNull();
  await mobilePage.mouse.click(
    engPlusBox!.x + engPlusBox!.width / 2,
    engPlusBox!.y + engPlusBox!.height / 2
  );
  await expect(mobilePage.getByRole("checkbox", { name: "#eng" })).toBeChecked();
  await mobilePage.getByRole("checkbox", { name: "#ext-harbor" }).click();

  // Verify 390x844 mobile mode menu is NOT occluded by sticky footer: switch #eng to "仅 @ 时回复", then back to proactive
  await mobilePage.getByRole("button", { name: "#eng 里怎么帮忙" }).click();
  await mobilePage.getByRole("menuitemradio", { name: /仅 @ 时回复/ }).click();
  await expect(
    mobilePage.getByRole("button", { name: "#eng 里怎么帮忙" })
  ).toContainText("仅 @");
  await mobilePage.getByRole("button", { name: "#eng 里怎么帮忙" }).click();
  await mobilePage.getByRole("menuitemradio", { name: /主动帮忙看群/ }).click();
  await expect(
    mobilePage.getByRole("button", { name: "#eng 里怎么帮忙" })
  ).toContainText("主动帮忙");

  await mobilePage.evaluate(() => {
    document.querySelector(".to-root")?.scrollTo(0, 0);
  });
  await assertNoHorizontalOverflow(mobilePage);
  await maybeShot(mobilePage, "zanwei-team-onboarding-s4-dark-390x844@3x.png");

  // Join -> S5 done stage on mobile 390x844 dark
  const mobileComplete = mobilePage.waitForResponse(
    (res) =>
      res.request().method() === "POST" &&
      res.url().includes("/dashboard/api/v1/onboarding/complete")
  );
  await mobilePage.getByRole("button", { name: "加入所选频道（2）" }).click();
  await expect(
    mobilePage.getByRole("heading", { name: "已进 2 个频道" })
  ).toBeVisible();
  await mobileComplete;
  await expect(mobilePage.getByText("eng")).toBeVisible();
  await expect(mobilePage.getByText("ext-harbor")).toBeVisible();
  await expect(mobilePage.getByRole("link", { name: "打开 Slack" })).toHaveAttribute(
    "href",
    "https://slack.com/app_redirect?app=A08K2M4QX7T"
  );
  await expect(
    mobilePage.getByRole("link", { name: "团队在用 Monoid？随时可以连上" })
  ).toBeVisible();
  await expect(mobilePage.getByRole("link", { name: "连接 GitHub" })).toBeVisible();
  expect(completeWizardCalls).toBe(1);
  await assertNoHorizontalOverflow(mobilePage);
  await maybeShot(mobilePage, "zanwei-team-onboarding-s5-dark-390x844@3x.png");

  expect(joinBodies).toEqual([
    { channel_ids: ["C02ENG"], enable_triage: true },
    { channel_ids: ["C04EXT"], enable_triage: false },
  ]);
  expect(reportBodies).toEqual([
    { connect_id: "con_slack_1", channel_ids: ["C02ENG", "C04EXT"] },
  ]);
  expect(mobileErrors).toEqual([]);
  await mobileCtx.close();
});

test("missing scope diagnosis shows exact missing scope name on 390x844 mobile", async ({
  browser,
}) => {
  const missingScopePayload = onboardingPayload({
    slack: {
      status: "pending_install",
      connected: false,
      installed: false,
      connect_id: "con_slack_1",
      workspace_name: "Northstar",
      install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
      manifest_create_url: null,
      missing_scopes: ["reactions:write"],
      scope_status: "known",
    },
  });

  const ctx = await browser.newContext({
    viewport: { width: 390, height: 844 },
    deviceScaleFactor: 3,
    isMobile: true,
    hasTouch: true,
  });
  const page = await ctx.newPage();
  const errors = trackConsoleErrors(page);
  await injectLocale(page, "zh_Hans");
  await injectCsrfToken(page);
  await routeApi(page, (req: RecordedRequest) => {
    if (req.method === "GET" && req.path === "/orgs/northstar/onboarding/team") {
      return ok(missingScopePayload);
    }
    if (
      req.method === "POST" &&
      req.path ===
        "/orgs/northstar/projects/prj_1/connections/slack/con_slack_1/bot-checks"
    ) {
      return ok(okBotChecks(0));
    }
    return undefined;
  });

  await page.goto("/onboarding/team?org=northstar&theme=light");
  await expect(page.getByRole("heading", { name: "还差 1 项权限" })).toBeVisible();
  await expect(page.locator("main").getByText("reactions:write")).toBeVisible();
  await assertNoHorizontalOverflow(page);
  expect(errors).toEqual([]);
  await ctx.close();
});

test("Track 7: S4 -> /stillfail?from=onboarding -> enable Router -> return to S4 -> join with keepalive, non-admin hiding, and custom bot name reload", async ({
  browser,
}) => {
  let takeoverEnabled = false;
  let joinedCount = 0;
  let reportCount = 0;
  let completeWizardCalls = 0;
  let stillfailRole: "admin" | "member" = "admin";
  let stations = [
    {
      id: "dev_1",
      name: "Monoid Tokyo",
      workspace_id: "ws_1",
      connected: true,
      connected_at: Date.UTC(2026, 11, 20, 6, 0),
    },
  ];

  const handleApi = (req: RecordedRequest) => {
    if (req.method === "GET" && req.path === "/session") {
      return ok({
        user: { id: "u_1", name: "Lin", email: "lin@example.com" },
        orgs: [{ id: "org_1", slug: "northstar", name: "Northstar", role: "owner" }],
      });
    }
    if (req.method === "GET" && req.path === "/orgs/northstar/context") {
      return ok({
        user: { id: "u_1", name: "Lin", email: "lin@example.com" },
        orgs: [{ slug: "northstar", name: "Northstar" }],
        org: { slug: "northstar", name: "Northstar", role: "owner" },
        capabilities: {
          operations: true,
          triage: true,
          data_policy: true,
          meetings: true,
          daily_brief: true,
          settings: true,
        },
        projects: [{ id: "prj_1", name: "Northstar" }],
      });
    }
    if (req.method === "GET" && req.path === "/orgs/northstar/overview") {
      return ok({
        project_count: 1,
        used_project_count: 1,
        conversation_count: 0,
        token_totals: { input: 0, output: 0, cache_read: 0, cache_write: 0, total: 0 },
        member_count: 1,
        runners: { total: 0, online: 0 },
        projects: [
          {
            id: "prj_1",
            name: "Northstar",
            conversation_count: 0,
            token_total: 0,
            status: "ready",
            refreshed_at: null,
          },
        ],
        attention: [],
      });
    }
    if (req.method === "GET" && req.path === "/orgs/northstar/onboarding/team") {
      return ok(
        onboardingPayload({
          slack: {
            status: "installed",
            connected: true,
            installed: true,
            connect_id: "con_slack_1",
            workspace_name: "Northstar",
            bot_name: "Northstar AI",
            install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
            manifest_create_url: null,
            missing_scopes: [],
            scope_status: "known",
          },
          milestones: {
            ...onboardingPayload().milestones,
            slack_app_configured: {
              ready: true,
              status: "installed",
              connect_id: "con_slack_1",
              app_id: "A08K2M4QX7T",
            },
            slack_oauth_installed: {
              ready: true,
              status: "known",
              workspace_name: "Northstar",
              missing_scopes: [],
              scope_status: "known",
            },
          },
        })
      );
    }
    if (
      req.method === "POST" &&
      req.path ===
        "/orgs/northstar/projects/prj_1/connections/slack/con_slack_1/bot-checks"
    ) {
      return ok(okBotChecks(joinedCount));
    }
    if (
      req.method === "GET" &&
      req.path ===
        "/orgs/northstar/projects/prj_1/connections/slack/con_slack_1/public-channels"
    ) {
      return ok(publicChannels);
    }
    if (
      req.method === "GET" &&
      req.path === "/orgs/northstar/projects/prj_1/stillfail"
    ) {
      return ok({
        project: { id: "prj_1", name: "Northstar", role: stillfailRole },
        days: 30,
        stations,
        tasks: [
          {
            id: "st_1:t1",
            station_id: "st_1",
            device_id: "dev_1",
            title: "Hidden during onboarding",
            url: "https://still.fail/c/t1",
            status: "running",
            attention: null,
            note: null,
            card_kind: null,
            waits_for: [],
            created_by: "lin@example.com",
            last_activity_at: Date.UTC(2026, 11, 25, 2, 0),
          },
        ],
        usage: [
          {
            key: "lin@example.com",
            calls: 10,
            input: 1000,
            cache_read: 0,
            cache_write: 0,
            output: 200,
            cost: 12.34,
          },
        ],
        takeover: {
          enabled: takeoverEnabled,
          device_id: takeoverEnabled ? "dev_1" : null,
          ready: takeoverEnabled,
          station_ready: true,
        },
      });
    }
    if (
      req.method === "PUT" &&
      req.path === "/orgs/northstar/projects/prj_1/stillfail/takeover"
    ) {
      takeoverEnabled = true;
      return ok({
        notice: "Monoid now runs this Agent Swarm as its Router.",
        takeover: {
          enabled: true,
          device_id: "dev_1",
          ready: true,
          station_ready: true,
        },
      });
    }
    if (
      req.method === "POST" &&
      req.path ===
        "/orgs/northstar/projects/prj_1/connections/slack/con_slack_1/join-channels"
    ) {
      joinedCount = 1;
      return ok({
        connect_id: "con_slack_1",
        triage_enabled: true,
        results: [
          {
            channel_id: "C02ENG",
            ok: true,
            name: "eng",
            is_ext_shared: false,
            triage_enabled: true,
            triage_skipped_reason: null,
            error: null,
          },
        ],
      });
    }
    if (
      req.method === "POST" &&
      req.path === "/orgs/northstar/projects/prj_1/slack-onboarding-report"
    ) {
      reportCount += 1;
      return ok({ triggered: true });
    }
    if (req.method === "POST" && req.path === "/onboarding/complete") {
      completeWizardCalls += 1;
      return ok({ redirect: "/orgs/northstar", notice: null });
    }
    return undefined;
  };

  const ctx = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    deviceScaleFactor: 2,
  });
  const page = await ctx.newPage();
  const errors = trackConsoleErrors(page);
  await injectLocale(page, "zh_Hans");
  await injectCsrfToken(page);
  // Spy on fetch keepalive for /onboarding/complete
  await page.addInitScript(() => {
    const origFetch = window.fetch.bind(window);
    (window as unknown as { completeKeepalives: boolean[] }).completeKeepalives = [];
    window.fetch = (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input.toString();
      if (url.includes("/onboarding/complete")) {
        (
          window as unknown as { completeKeepalives: boolean[] }
        ).completeKeepalives.push(Boolean(init?.keepalive));
      }
      return origFetch(input, init);
    };
  });
  await routeApi(page, handleApi);

  // 1. S4 shows custom bot name + Monoid online state
  await page.goto("/onboarding/team?org=northstar&theme=light");
  await expect(page.getByRole("heading", { name: "先选一两个频道" })).toBeVisible();
  await expect(
    page.getByText("选好后 Northstar AI 立刻进群，后面都在 Slack 里继续。")
  ).toBeVisible();
  await expect(page.getByText("Monoid 已连上，还差一步")).toBeVisible();

  // Reload preserves custom bot name
  await page.reload();
  await expect(
    page.getByText("选好后 Northstar AI 立刻进群，后面都在 Slack 里继续。")
  ).toBeVisible();

  // 2. Click "去开启" -> /stillfail?from=onboarding (no completeWizard call)
  await page.getByRole("link", { name: "去开启" }).click();
  await expect(page).toHaveURL(
    /\/orgs\/northstar\/projects\/prj_1\/stillfail\?from=onboarding$/
  );
  expect(completeWizardCalls).toBe(0);

  // Tasks & Usage are hidden; back button is visible
  await expect(page.getByText("Hidden during onboarding")).toHaveCount(0);
  await expect(page.getByText("估算金额")).toHaveCount(0);
  const backBtn = page.getByRole("button", { name: "回到 Slack 开通" });
  await expect(backBtn).toBeVisible();
  const bgBeforeRouter = await backBtn.evaluate(
    (el) => window.getComputedStyle(el).backgroundColor
  );

  // 3. Turn on Router takeover -> back button elevates to solid primary background
  await page
    .locator("label")
    .filter({ has: page.getByRole("switch", { name: "用 Monoid 作为 Router" }) })
    .click();
  await page.getByRole("dialog").getByRole("button", { name: "设为 Router" }).click();
  await expect(page.getByText("已接管 Router")).toBeVisible();
  await expect(backBtn).not.toHaveCSS("background-color", bgBeforeRouter);
  await expect(backBtn).not.toHaveCSS("background-color", "rgba(0, 0, 0, 0)");

  // 4. Click back -> returns to /onboarding/team?org=northstar with "已由 Monoid 接管"
  await backBtn.click();
  await expect(page).toHaveURL(/\/onboarding\/team\?org=northstar$/);
  await expect(page.getByText("已由 Monoid 接管")).toBeVisible();
  await expect(
    page.getByText("选好后 Northstar AI 立刻进群，后面都在 Slack 里继续。")
  ).toBeVisible();

  // 5. Select channel & join -> 1 onboarding report + completeWizard with keepalive: true
  await page.getByRole("checkbox", { name: "#eng" }).click();
  const completeResp = page.waitForResponse(
    (res) =>
      res.request().method() === "POST" &&
      res.url().includes("/dashboard/api/v1/onboarding/complete")
  );
  await page.getByRole("button", { name: "加入所选频道（1）" }).click();
  await expect(page.getByRole("heading", { name: "已进 1 个频道" })).toBeVisible();
  await completeResp;
  expect(reportCount).toBe(1);
  expect(completeWizardCalls).toBe(1);
  const keepalives = await page.evaluate(
    () => (window as unknown as { completeKeepalives: boolean[] }).completeKeepalives
  );
  expect(keepalives).toEqual([true]);

  // 6. Non-admin S4 hides action link
  joinedCount = 0;
  takeoverEnabled = false;
  stillfailRole = "member";
  stations = [
    {
      id: "dev_1",
      name: "Monoid Tokyo",
      workspace_id: "ws_1",
      connected: true,
      connected_at: Date.UTC(2026, 11, 20, 6, 0),
    },
  ];
  await page.goto("/onboarding/team?org=northstar&theme=light");
  await expect(page.getByText("Monoid 已连上，还差一步")).toBeVisible();
  await expect(page.getByRole("link", { name: "去开启" })).toHaveCount(0);

  expect(errors).toEqual([]);
  await ctx.close();
});
