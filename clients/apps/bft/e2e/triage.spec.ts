import { expect, test, type Page } from "@playwright/test";
import {
  context,
  injectCsrfToken,
  ok,
  routeApi,
  type RecordedRequest,
} from "./support";

const fixedMs = 1_797_200_000_000;

const overview = (enabled = true) => ({
  agents: [
    {
      id: "agt-1",
      name: "Support Desk",
      project_name: "Support Desk",
      state: "ready",
      sources: [
        {
          connect_id: "c-slack-1",
          provider: "slack",
          app_name: "Support Bot",
          enabled,
          reads_all_messages: null,
          chats: [
            { id: "C1", name: "#support", enabled: true },
            { id: "C2", name: "#incidents", enabled: false },
          ],
        },
        {
          connect_id: "c-feishu-1",
          provider: "feishu",
          app_name: "Support Feishu",
          enabled: false,
          reads_all_messages: null,
          chats: [{ id: "oc_1", name: "Support Group", enabled: true }],
        },
      ],
    },
    {
      id: "agt-2",
      name: "Sales Assistant",
      project_name: "Sales Assistant",
      state: "empty",
      sources: [],
    },
  ],
});

async function openTriage(
  page: Page,
  url: string,
  extra?: (request: RecordedRequest) => ReturnType<typeof ok> | undefined
) {
  await injectCsrfToken(page);
  const requests = await routeApi(page, (request) => {
    if (request.path === "/orgs/acme/context") return ok(context);
    return extra?.(request);
  });
  await page.goto(url);
  return requests;
}

test("unified Triage overview shows Slack and Feishu sources and redirects legacy /lark-triage links", async ({
  page,
}) => {
  await openTriage(page, "/orgs/acme/lark-triage?agent=agt-1", (request) => {
    if (request.path === "/orgs/acme/lark-triage") return ok(overview(true));
    return undefined;
  });

  await expect(page).toHaveURL(/\/orgs\/acme\/triage\?agent=agt-1$/);
  await expect(page.getByText("Support Bot")).toBeVisible();
  await expect(page.getByText("#support")).toBeVisible();
  await expect(page.getByText("#incidents")).toBeVisible();
});

test("legacy /lark-triage/timeline redirects to /triage/timeline preserving query", async ({
  page,
}) => {
  await openTriage(page, "/orgs/acme/lark-triage/timeline?agent=agt-1", (request) => {
    if (request.path === "/orgs/acme/lark-triage") return ok(overview(true));
    if (request.path === "/orgs/acme/lark-triage/activity")
      return ok({ items: [], next_cursor: null });
    return undefined;
  });

  await expect(page).toHaveURL(/\/orgs\/acme\/triage\/timeline\?agent=agt-1$/);
});

test("Knowledge counts, filters and shows a sourced assertion's reference", async ({
  page,
}) => {
  await openTriage(page, "/orgs/acme/triage/knowledge?agent=agt-1", (request) => {
    if (request.path === "/orgs/acme/lark-triage") return ok(overview(true));
    if (request.path === "/orgs/acme/triage/knowledge")
      return ok({
        status: "ok",
        assertions: [
          {
            id: "a-1",
            kind: "fact",
            content: "Maya owns the weekend rota.",
            observed_at: new Date(fixedMs).toISOString(),
            source: { type: "slack_receipt", ref: "s3://r-1" },
            subjects: [{ kind: "person", id: "u-1", name: "Maya Chen" }],
            uses: [],
          },
          {
            id: "a-2",
            kind: "decision",
            content: "Refunds above $500 need a second approver.",
            observed_at: new Date(fixedMs).toISOString(),
            source: { type: "slack_receipt", ref: "s3://r-2" },
            subjects: [{ kind: "project", id: "p-1", name: "Support Desk" }],
            uses: [
              {
                id: "u",
                session_id: "ses-9",
                used_at: fixedMs / 1000,
                excerpt: "Asked for a second approver.",
              },
            ],
          },
        ],
        members: [{ id: "u-1", name: "Maya Chen", role: "admin", source_ref: null }],
        retained: [],
        usage: "available",
        usage_complete: true,
        retained_status: "available",
        incomplete: false,
        imported: { status: "off", grounding: false, items: [] },
      });
    return undefined;
  });

  const people = page.locator(".bft-metric").filter({ hasText: "People" });
  await expect(people).toContainText("1");
  await expect(
    page.locator(".bft-metric").filter({ hasText: "Decisions" })
  ).toContainText("1");
  await page
    .getByRole("searchbox", { name: "Search project knowledge" })
    .fill("refund");
  await expect(
    page.getByRole("button", { name: /Maya owns the weekend rota/ })
  ).toHaveCount(0);
  await page.getByRole("button", { name: /Refunds above \$500/ }).click();

  const dialog = page.getByRole("dialog", {
    name: "Refunds above $500 need a second approver.",
  });
  await expect(dialog).toContainText("Used in session ses-9");
  await expect(dialog).toContainText("s3://r-2");
});

test("members see the admins-only state", async ({ page }) => {
  await injectCsrfToken(page);
  await routeApi(page, (request) =>
    request.path === "/orgs/acme/context"
      ? ok({ ...context, capabilities: { ...context.capabilities, triage: false } })
      : undefined
  );
  await page.goto("/orgs/acme/triage");
  await expect(page.getByRole("heading", { name: "Admins only" })).toBeVisible();
});
