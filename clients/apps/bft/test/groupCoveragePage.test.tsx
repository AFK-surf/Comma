import { cleanup, render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, expect, it, vi } from "vitest";
import { createBftApi } from "../src/api";
import { coverageMetric } from "../src/GroupCoverageMetric";
import { GroupCoveragePage } from "../src/GroupCoveragePage";
import type { CoverageSummary } from "../src/groupCoverageApi";
import { MetricCards } from "../src/MetricCards";
import { buildOrgNav, flattenNav } from "../src/navSpec";
import { ApiContext } from "../src/resource";

const path = "/orgs/acme/group-coverage";
const summary: CoverageSummary = {
  exact_total: null,
  actual_total_upper_bound: null,
  observed_range: { min: 2, max: 3 },
  buckets: { internal: 1, external: 0, unknown_observed: { min: 1, max: 2 } },
  per_provider: [],
  freshness: {
    as_of: "2026-12-02T14:00:00Z",
    last_complete_at: null,
    incomplete_connects: 0,
    stale_connects: 0,
    observed_only_connects: 2,
  },
  scope: "accessible_swarms",
};

afterEach(() => {
  cleanup();
  window.history.replaceState(null, "", "/");
});

it("labels an observed range and shows a details link only when authorized", () => {
  const { rerender } = render(<MetricCards cards={[coverageMetric(summary)]} />);
  expect(screen.getByText("Observed 2–3")).toBeTruthy();
  expect(screen.getByText("Internal 1 · External 0 · Unknown 1–2")).toBeTruthy();
  expect(screen.queryByRole("link")).toBeNull();

  rerender(
    <MetricCards
      cards={[coverageMetric({ ...summary, exact_total: 0 }, `${path}?project=eng`)]}
    />
  );
  expect(screen.getByText("0")).toBeTruthy();
  expect(
    screen.getByRole("link", { name: "Covered groups" }).getAttribute("href")
  ).toBe(`${path}?project=eng`);
});

it("shares the details permission between navigation and the command palette", () => {
  const capabilities = {
    operations: false,
    triage: false,
    meetings: false,
    daily_brief: false,
    data_policy: false,
    settings: false,
  };
  const input = { org: "acme", projects: [], capabilities };
  expect(flattenNav(buildOrgNav(input)).some((item) => item.link.href === path)).toBe(
    false
  );
  expect(
    flattenNav(
      buildOrgNav({ ...input, capabilities: { ...capabilities, group_coverage: true } })
    ).some((item) => item.link.href === path)
  ).toBe(true);
});

it("keeps the Swarm deep link when moving between result pages", async () => {
  const projects = [{ id: "eng", name: "Engineering" }];
  const fetch = vi.fn(async (url: RequestInfo | URL) => {
    const query = new URL(String(url), "http://example.test").searchParams;
    const second = query.get("cursor") === "50";
    expect(query.get("project")).toBe("eng");
    return Response.json({
      ok: true,
      data: {
        items: [
          {
            name: second ? null : "#engineering",
            provider: "slack",
            boundary: "internal",
            overlap_count: 1,
            projects,
          },
        ],
        projects,
        summary,
        next_cursor: second ? null : "50",
        previous_cursor: second ? "0" : null,
      },
    });
  });

  window.history.replaceState(null, "", `${path}?project=eng`);
  render(
    <ApiContext.Provider value={createBftApi({ fetch })}>
      <GroupCoveragePage canRefresh={false} org="acme" />
    </ApiContext.Provider>
  );
  expect(await screen.findByText("#engineering")).toBeTruthy();
  expect(screen.queryByRole("button", { name: "Refresh coverage" })).toBeNull();
  await userEvent.click(screen.getByRole("button", { name: "Next" }));
  expect(await screen.findByText("Name unavailable")).toBeTruthy();
  expect(window.location.search).toBe("?project=eng&cursor=50");
});

it("uses the server cooldown for an organization's refresh", async () => {
  const fetch = vi.fn(async (_url: RequestInfo | URL, init?: RequestInit) =>
    init?.method === "POST"
      ? Response.json(
          {
            ok: false,
            error: {
              code: "refresh_cooldown",
              message: "Wait",
              details: { retry_after_seconds: 32 },
            },
          },
          { status: 429 }
        )
      : Response.json({
          ok: true,
          data: {
            items: [],
            projects: [],
            summary,
            next_cursor: null,
            previous_cursor: null,
          },
        })
  );
  render(
    <ApiContext.Provider value={createBftApi({ fetch })}>
      <GroupCoveragePage canRefresh org="acme" />
    </ApiContext.Provider>
  );
  await userEvent.click(screen.getByRole("button", { name: "Refresh coverage" }));
  expect(
    await screen.findByText(
      "Someone recently requested a refresh for this organization."
    )
  ).toBeTruthy();
  expect(
    (screen.getByRole("button", { name: /Refresh in \d+s/ }) as HTMLButtonElement)
      .disabled
  ).toBe(true);
});

it("can reload the filtered results without requesting another refresh", async () => {
  let reads = 0;
  let refreshes = 0;
  const projects = [{ id: "eng", name: "Engineering" }];
  const fetch = vi.fn(async (url: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "POST") {
      refreshes += 1;
      return Response.json({
        ok: true,
        data: { queued: 1, failed: 0, retry_after_seconds: 60 },
      });
    }

    expect(
      new URL(String(url), "http://example.test").searchParams.get("project")
    ).toBe("eng");
    reads += 1;
    return Response.json({
      ok: true,
      data: {
        items: [
          {
            name: reads === 1 ? "#engineering" : "#engineering-news",
            provider: "slack",
            boundary: "internal",
            overlap_count: 1,
            projects,
          },
        ],
        projects,
        summary,
        next_cursor: null,
        previous_cursor: null,
      },
    });
  });

  window.history.replaceState(null, "", `${path}?project=eng`);
  render(
    <ApiContext.Provider value={createBftApi({ fetch })}>
      <GroupCoveragePage canRefresh org="acme" />
    </ApiContext.Provider>
  );
  expect(await screen.findByText("#engineering")).toBeTruthy();
  await userEvent.click(screen.getByRole("button", { name: "Refresh coverage" }));
  await userEvent.click(await screen.findByRole("button", { name: "Reload results" }));
  expect(await screen.findByText("#engineering-news")).toBeTruthy();
  expect(reads).toBe(2);
  expect(refreshes).toBe(1);
});
