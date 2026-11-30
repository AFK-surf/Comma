import { expect, test, type Page } from "@playwright/test";
import {
  context,
  csrf,
  injectCsrfToken,
  ok,
  routeApi,
  type RecordedRequest,
} from "./support";

test.use({ deviceScaleFactor: 2 });

const policy = (overrides: Record<string, unknown> = {}) => ({
  memory_writers: { restricted: false, writers: [] },
  connects: [
    { connect_id: "cnx1", provider: "slack", name: "Acme" },
    { connect_id: "cnx2", provider: "feishu", name: "Acme China" },
  ],
  ...overrides,
});

async function openPolicy(
  page: Page,
  write: (request: RecordedRequest) => { status: number; body: unknown } = () =>
    ok(policy())
) {
  await injectCsrfToken(page);
  const requests = await routeApi(page, (request) => {
    if (request.path === "/orgs/acme/context") return ok(context);
    if (request.path === "/orgs/acme/data-policy/p-1" && request.method === "GET")
      return ok(policy());
    return write(request);
  });
  await page.goto("/orgs/acme/data-policy");
  await expect(
    page.getByRole("heading", { level: 1, name: "Data policy" })
  ).toBeVisible();
  return requests;
}

const writes = (requests: RecordedRequest[]) =>
  requests.filter((request) => request.method !== "GET");

test("memory changes can be limited to named people", async ({ page }) => {
  const requests = await openPolicy(page, (request) =>
    request.method === "PATCH"
      ? ok(
          policy({
            memory_writers: (request.body as { memory_writers: unknown })
              .memory_writers,
          })
        )
      : ok({ people: {} })
  );
  const section = page.getByRole("region", { name: "Who may change memory" });

  // The switch input is visually hidden inside its label; click the label like a user.
  await section
    .locator("label")
    .filter({
      has: page.getByRole("switch", { name: "Only these people may change memory" }),
    })
    .click();
  await expect(
    section.getByRole("switch", { name: "Only these people may change memory" })
  ).toBeChecked();
  await expect(
    section.getByText("Nobody is on the list, so nobody can change memory.")
  ).toBeVisible();

  expect(writes(requests)).toMatchObject([
    {
      method: "PATCH",
      path: "/orgs/acme/data-policy/p-1",
      csrf,
      body: { memory_writers: { restricted: true, writers: [] } },
    },
  ]);
});

test("a writer shows by name and the encoded key stays out of sight", async ({
  page,
}) => {
  await injectCsrfToken(page);
  await routeApi(page, (request) => {
    if (request.path === "/orgs/acme/context") return ok(context);
    if (request.path === "/orgs/acme/data-policy/p-1")
      return ok(
        policy({
          memory_writers: {
            restricted: true,
            writers: [{ connect_id: "cnx1", id: "U01ABC" }],
          },
        })
      );
    if (request.path === "/orgs/acme/data-policy/p-1/connects/cnx1/people")
      return ok({
        people: {
          U01ABC: { id: "U01ABC", name: "Maya Chen", email: "maya@example.com" },
        },
      });
    return ok({ people: {} });
  });
  await page.goto("/orgs/acme/data-policy");

  await expect(page.getByText("Maya Chen", { exact: true })).toBeVisible();
  await expect(page.getByText("provider_user|cnx1|U01ABC")).toHaveCount(0);
});

test("members see the admins-only state and nothing is requested", async ({ page }) => {
  const requests = await routeApi(page, (request) =>
    request.path === "/orgs/acme/context"
      ? ok({
          ...context,
          org: { ...context.org, role: "member" },
          capabilities: { ...context.capabilities, data_policy: false },
        })
      : undefined
  );
  await page.goto("/orgs/acme/data-policy");
  await expect(page.getByRole("heading", { name: "Admins only" })).toBeVisible();
  expect(
    requests.filter((request) => request.path.includes("data-policy"))
  ).toHaveLength(0);
});

test("fits a 900px window without sideways scrolling", async ({ page }) => {
  await page.setViewportSize({ width: 900, height: 700 });
  await openPolicy(page);
  await expect(
    page.getByRole("region", { name: "Who may change memory" })
  ).toBeVisible();
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth
  );
  expect(overflow).toBeLessThanOrEqual(0);
});
