import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const { request } = vi.hoisted(() => ({ request: vi.fn() }));

vi.mock("google-auth-library", () => ({
  GoogleAuth: class {
    async getClient() {
      return { request };
    }
  },
}));

const query = "comma-staging-comma-product/429/B";
const relayOutcomeQuery =
  /^sum by \(variant, platform, outcome\) \(increase\(comma_product_client_relay_sessions_total\{[^}]+\}\[24h\]\)\) > 0$/;
const relayOutcomes = "comma-staging-comma-product/428/24h-outcome";

const samples = [
  {
    metric: {
      variant: "pion",
      platform: "macos",
      app_version: "1.2.3",
      user_email: "lin@example.com",
    },
    value: [1, "42"],
  },
  {
    metric: { outcome: "ok" },
    values: [[1, "2"], [2, "3"]],
  },
  { metric: { status: "lin@example.com" } },
  { value: [1, "NaN"] },
  ...Array.from({ length: 16 }, () => ({ value: [1, "1"] })),
  { value: [1, "99"] },
];

function response(result: readonly unknown[]) {
  return { data: { status: "success", data: { result } } };
}

async function smokeOutput(
  args: string[],
  result: readonly unknown[] = samples,
  selectSeries = (expression: string) =>
    expression.startsWith("sum by (workload, variant, platform) (increase(comma_product_station_mesh_requests_total")
      ? result
      : [{ value: [1, "1"] }],
) {
  vi.stubGlobal("process", { ...process, argv: [...process.argv.slice(0, 2), ...args] });
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  request.mockImplementation(({ params }: { params: { query: string } }) =>
    response(selectSeries(params.query)),
  );
  await import("../src/smoke.js");
  return log.mock.calls.map(([line]) => String(line));
}

async function meshOutput(args: string[], result?: readonly unknown[]) {
  return (await smokeOutput(args, result)).filter((line) => line.startsWith(query));
}

describe("Grafana smoke stdout", () => {
  beforeEach(() => {
    vi.resetModules();
    request.mockReset();
    vi.stubEnv("GCP_PROJECT_ID_STAGING", "fixture-project");
    vi.stubEnv("SMOKE_PRINT_VALUES", undefined);
  });

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.unstubAllEnvs();
    vi.restoreAllMocks();
  });

  it("prints only the existing summary by default", async () => {
    expect(await meshOutput([])).toEqual([
      `${query}\tstatus=success\tcount=21\trequired=false`,
    ]);
  });

  it("prints safe labels and recent values up to the limit", async () => {
    const lines = await meshOutput(["--print-values"]);
    expect(lines.slice(0, 5)).toEqual([
      `${query}\tstatus=success\tcount=21\trequired=false`,
      `${query}\tvariant="pion"\tplatform="macos"\tapp_version="1.2.3"\tvalue=42`,
      `${query}\toutcome="ok"\tvalue=3`,
      `${query}\tvalue=unavailable`,
      `${query}\tvalue=unavailable`,
    ]);
    expect(lines).toHaveLength(22);
    expect(lines.at(-1)).toBe(`${query}\tomitted=1`);
    expect(lines).not.toContain(`${query}\tvalue=99`);
  });

  it("handles empty results when enabled through the workflow environment", async () => {
    vi.stubEnv("SMOKE_PRINT_VALUES", "1");
    expect(await meshOutput([], [])).toEqual([
      `${query}\tstatus=success\tcount=0\trequired=false`,
    ]);
  });

  it("prints 24h outcomes and drops when short-window series omit silent closes", async () => {
    const fixture = (expression: string) => {
      if (relayOutcomeQuery.test(expression)) {
        return [
          { metric: { variant: "pion", platform: "macos", outcome: "registered" }, value: [1, "13"] },
          { metric: { variant: "electron", platform: "macos", outcome: "registered" }, value: [1, "11"] },
          { metric: { variant: "pion", platform: "macos", outcome: "closed_silent" }, value: [1, "7"] },
        ];
      }
      if (expression.startsWith("sum by (reason) (increase(comma_product_client_relay_drops_total") &&
          expression.endsWith("[24h]))")) {
        return [
          { metric: { reason: "rate_limit" }, value: [1, "18"] },
          { metric: { reason: "mailbox_full" }, value: [1, "2"] },
        ];
      }
      if (expression.includes("rate(comma_product_client_relay_sessions_total")) {
        return [
          ...Array.from({ length: 71 }, () => ({ value: [1, "0"] })),
          { metric: { outcome: "closed_silent" }, value: [1, "0"] },
        ];
      }
      return [{ metric: { workload: "comma" }, value: [1, "0"] }];
    };
    const prefix = "comma-staging-comma-product/";
    const lines = await smokeOutput(["--print-values"], undefined, fixture);
    expect(lines.filter((line) => line.startsWith(`${prefix}428/24h-`) ||
      line.startsWith(`${prefix}429/24h-`) || line === `${prefix}428/A\tomitted=52`,
    )).toEqual([
      `${prefix}428/A\tomitted=52`,
      `${relayOutcomes}\tstatus=success\tcount=3\trequired=false`,
      `${relayOutcomes}\tvariant="pion"\tplatform="macos"\toutcome="registered"\tvalue=13`,
      `${relayOutcomes}\tvariant="electron"\tplatform="macos"\toutcome="registered"\tvalue=11`,
      `${relayOutcomes}\tvariant="pion"\tplatform="macos"\toutcome="closed_silent"\tvalue=7`,
      `${prefix}429/24h-drops\tstatus=success\tcount=2\trequired=false`,
      `${prefix}429/24h-drops\treason="rate_limit"\tvalue=18`,
      `${prefix}429/24h-drops\treason="mailbox_full"\tvalue=2`,
    ]);
    for (const ref of ["427/B", "429/A", "429/B", "429/C"]) {
      expect(lines.filter((line) => line.startsWith(`${prefix}${ref}\t`))).toEqual([
        `${prefix}${ref}\tstatus=success\tcount=1\trequired=false`,
        `${prefix}${ref}\tworkload="comma"\tvalue=0`,
      ]);
    }
  });

  it("passes when the 24h relay outcome filter leaves no series", async () => {
    const lines = await smokeOutput(["--print-values"], undefined, (expression) =>
      relayOutcomeQuery.test(expression) ? [] : [{ value: [1, "0"] }],
    );

    expect(lines.filter((line) => line.startsWith(`${relayOutcomes}\t`))).toEqual([
      `${relayOutcomes}\tstatus=success\tcount=0\trequired=false`,
    ]);
    expect(process.exitCode).toBeUndefined();
  });
});
