import type {
  BillingAudit,
  BillingAutoTopupUpdate,
  BillingControls,
  BillingControlsUpdate,
  BillingOverview,
} from "./billingApi";

const postedAt = (hoursAgo: number) =>
  new Date(new Date().getTime() - hoursAgo * 3_600_000).toISOString();

export const billingDemoPeople = [
  { id: "12d38d65-4371-4af3-9d53-c53890e63801", name: "Lin", email: "lin@example.com" },
  {
    id: "12d38d65-4371-4af3-9d53-c53890e63802",
    name: "Alex",
    email: "alex@example.com",
  },
];
export const billingDemoSwarms = [
  { id: "12d38d65-4371-4af3-9d53-c53890e63811", name: "Support Desk" },
  { id: "12d38d65-4371-4af3-9d53-c53890e63812", name: "Engineering" },
];

/**
 * `?billing-state=no-card` previews an organization with an empty pool and no
 * saved card; `?billing-state=low-balance` one with a card and an empty pool.
 */
function demoState() {
  return typeof window === "undefined"
    ? null
    : new URLSearchParams(window.location.search).get("billing-state");
}

export function billingDemoOverview(): BillingOverview {
  const overview = demoOverview();
  const state = demoState();
  if (state !== "no-card" && state !== "low-balance") return overview;
  return {
    ...overview,
    remaining_credits: 0,
    expiring_credits: 0,
    prepaid_credits: 0,
    payment_method:
      state === "no-card"
        ? { has_payment_method: false, brand: null, last4: null }
        : overview.payment_method,
    auto_topup: { ...overview.auto_topup, paused_reason: null, paused_at: null },
    recent_auto_topups: [],
  };
}

function demoOverview(): BillingOverview {
  return {
    remaining_credits: 642_500_000,
    expiring_credits: 142_500_000,
    prepaid_credits: 500_000_000,
    payment_method: { has_payment_method: true, brand: "visa", last4: "4242" },
    auto_topup: {
      enabled: false,
      threshold_credits: 50_000_000,
      amount_credits: 100_000_000,
      monthly_cap_credits: 500_000_000,
      paused_reason: "card_declined",
      paused_at: postedAt(2),
    },
    recent_auto_topups: [
      {
        id: "topup_failed",
        inserted_at: postedAt(2),
        updated_at: postedAt(2),
        amount_credits: 100_000_000,
        amount_cents: 10_000,
        currency: "usd",
        status: "failed",
        failure_code: "card_declined",
        triggered_balance_credits: 45_000_000,
      },
      {
        id: "topup_paid",
        inserted_at: postedAt(86),
        updated_at: postedAt(86),
        amount_credits: 100_000_000,
        amount_cents: 10_000,
        currency: "usd",
        status: "succeeded",
        failure_code: null,
        triggered_balance_credits: 38_000_000,
      },
    ],
  };
}

export function billingDemoControls(): BillingControls {
  const [swarm] = billingDemoSwarms;
  return {
    daily_spend_cap_credits: 150_000_000,
    monthly_spend_cap_credits: 2_000_000_000,
    daily_used_credits: 72_800_000,
    monthly_used_credits: 910_200_000,
    alert_thresholds_pct: [50, 80, 100],
    alert_channels: { email: true, slack: true, feishu: false, lark: false },
    alert_targets: {
      extra_emails: ["billing@example.com"],
      slack_project_id: swarm!.id,
      slack_connect_id: "billing_slack",
      slack_channel_id: "C000BILLING",
    },
    recent_alerts: [
      {
        id: "alert_2",
        alert_kind: "auto_topup_failed",
        period_key: postedAt(2).slice(0, 10),
        threshold_pct: 0,
        channel: "email",
        status: "sent",
        error: null,
        inserted_at: postedAt(2),
      },
      {
        id: "alert_1",
        alert_kind: "daily_threshold",
        period_key: postedAt(25).slice(0, 10),
        threshold_pct: 80,
        channel: "slack",
        status: "sent",
        error: null,
        inserted_at: postedAt(25),
      },
    ],
  };
}

const overviewByOrg = new Map<string, BillingOverview>();
const controlsByOrg = new Map<string, BillingControls>();
const mockJson = (data: unknown, status = 200) => Response.json(data, { status });
const ok = (data: unknown) => mockJson({ ok: true, data });

export function billingMockReply(
  org: string,
  endpoint: string,
  method: string,
  params: URLSearchParams,
  body: unknown
) {
  const overview = overviewByOrg.get(org) ?? billingDemoOverview();
  const controls = controlsByOrg.get(org) ?? billingDemoControls();

  if (endpoint === "/overview" && method === "GET") return ok(overview);
  if (endpoint === "/controls" && method === "GET") return mockJson(controls);
  if (endpoint === "/controls" && method === "PATCH") {
    const update = body as BillingControlsUpdate;
    const { alert_channels, alert_targets, ...fields } = update;
    const updated: BillingControls = {
      ...controls,
      ...fields,
      alert_channels: { ...controls.alert_channels, ...alert_channels },
      alert_targets: Object.fromEntries(
        Object.entries({ ...controls.alert_targets, ...alert_targets }).filter(
          ([, value]) => value !== null
        )
      ),
    };
    controlsByOrg.set(org, updated);
    return mockJson(updated);
  }
  if (endpoint === "/auto-topup" && method === "PATCH") {
    const update = body as BillingAutoTopupUpdate;
    if (update.enabled && !overview.payment_method.has_payment_method)
      return mockJson(
        {
          ok: false,
          error: {
            code: "payment_method_required",
            message: "Check the billing settings and try again.",
          },
        },
        422
      );
    overview.auto_topup = {
      ...overview.auto_topup,
      ...update,
      ...(update.enabled ? { paused_reason: null, paused_at: null } : {}),
    };
    // Like the server: saving enabled settings below the threshold charges at once.
    const { amount_credits: amount, threshold_credits: threshold } =
      overview.auto_topup;
    const charge =
      update.enabled && amount !== null && threshold !== null
        ? overview.remaining_credits < threshold
        : false;
    const triggered = charge
      ? {
          id: `topup_${overview.recent_auto_topups.length + 1}`,
          inserted_at: postedAt(0),
          updated_at: postedAt(0),
          amount_credits: amount!,
          amount_cents: amount! / 10_000,
          currency: "usd",
          status: "succeeded",
          failure_code: null,
          triggered_balance_credits: overview.remaining_credits,
        }
      : null;
    if (triggered) {
      overview.remaining_credits += triggered.amount_credits;
      overview.prepaid_credits += triggered.amount_credits;
      overview.recent_auto_topups = [triggered, ...overview.recent_auto_topups];
    }
    overviewByOrg.set(org, overview);
    return ok({ ...overview.auto_topup, triggered_topup: triggered });
  }
  if (endpoint === "/topup-checkout" && method === "POST") {
    return ok({
      id: "checkout_demo",
      url: `/orgs/${encodeURIComponent(org)}/settings/billing?topup=success`,
    });
  }
  if (endpoint === "/setup-checkout" && method === "POST") {
    return ok({
      id: "setup_demo",
      url: `/orgs/${encodeURIComponent(org)}/settings/billing?card=success`,
    });
  }
  if (endpoint === "/usage-audit" && method === "GET")
    return mockJson(billingDemoAudit(params));
  if (endpoint === "/usage-audit/export" && method === "GET") {
    const items = demoAuditRows(params);
    const csv = params.get("format") !== "json";
    const columns = Object.keys(items[0] ?? {});
    const contents = csv
      ? [
          columns.join(","),
          ...items.map((item) =>
            Object.values(item)
              .map((value) => JSON.stringify(value ?? ""))
              .join(",")
          ),
        ].join("\r\n")
      : JSON.stringify(items);
    return new Response(contents, {
      headers: {
        "Content-Type": csv ? "text/csv" : "application/json",
        "Content-Disposition": `attachment; filename="billing-usage.${csv ? "csv" : "json"}"`,
      },
    });
  }
  return mockJson({ error: "not_found" }, 404);
}

function demoAuditRows(params: URLSearchParams): BillingAudit["items"] {
  const rows = Array.from({ length: 12 }, (_, index) => {
    const person = billingDemoPeople[index % billingDemoPeople.length]!;
    const swarm =
      index % 3 === 0 ? null : billingDemoSwarms[index % billingDemoSwarms.length]!;
    const charged = (12 - index) * 750_000;
    // A Swarm Task names no member: it is the org's own.
    const member = swarm && index % 4 === 1 ? null : person;
    return {
      id: `usage_${index}`,
      inserted_at: postedAt(index + 1),
      source: swarm ? "swarm" : "team_workspace",
      source_key: `charge_${index}`,
      member_user_id: member?.id ?? null,
      member_name: member?.name ?? null,
      member_email: member?.email ?? null,
      project_id: swarm?.id ?? null,
      swarm_name: swarm?.name ?? null,
      resource_kind: "llm",
      provider: index % 2 ? "anthropic" : "openai",
      model: index % 2 ? "claude-sonnet" : "gpt-5",
      calculated_credits: charged,
      charged_credits: charged,
      grace_credits: 0,
      credits_per_usd: 1_000_000,
      usd_amount: String(charged / 1_000_000),
      status: "charged",
    };
  });
  const from = params.get("from");
  const to = params.get("to");
  return rows.filter((row) => {
    const match = [
      "source",
      "member_user_id",
      "project_id",
      "provider",
      "model",
      "resource_kind",
    ] as const;
    return (
      (!from || row.inserted_at >= from) &&
      (!to || row.inserted_at < to) &&
      match.every(
        (key) =>
          !params.get(key) || params.get(key) === "all" || params.get(key) === row[key]
      )
    );
  });
}

const totals = (selected: BillingAudit["items"]) => {
  const credits = selected.reduce((sum, row) => sum + row.charged_credits, 0);
  return {
    row_count: selected.length,
    calculated_credits: credits,
    charged_credits: credits,
    grace_credits: 0,
    usd_amount: String(credits / 1_000_000),
  };
};

function billingDemoAudit(params: URLSearchParams): BillingAudit {
  const rows = demoAuditRows(params);
  const limit = Number(params.get("limit") ?? 6);
  const cursor = Number(params.get("cursor") ?? 0);
  const end = cursor + limit;
  const breakdown = <T extends keyof (typeof rows)[number]>(key: T) =>
    Array.from(new Set(rows.map((row) => row[key]))).flatMap((value) => {
      const group = rows.filter((row) => row[key] === value);
      const [first] = group;
      return first ? [{ ...first, ...totals(group) }] : [];
    });
  const source = params.get("source");
  // No range asked for: the org's current billing period, started 16 days ago.
  const asked = params.has("from") || params.has("to");
  const from = params.get("from") ?? (asked ? postedAt(30 * 24) : postedAt(16 * 24));
  const to = params.get("to") ?? (asked ? postedAt(0) : postedAt(-14 * 24));
  return {
    items: rows.slice(cursor, end),
    next_cursor: end < rows.length ? String(end) : null,
    has_more: end < rows.length,
    summary: {
      total: totals(rows),
      by_member: breakdown("member_user_id"),
      by_swarm: breakdown("project_id").filter((row) => row.project_id !== null),
      by_model: breakdown("model"),
      has_more: { by_member: false, by_swarm: false, by_model: false },
    },
    filters: {
      from,
      to,
      source: source === "team_workspace" || source === "swarm" ? source : "all",
      member_user_id: params.get("member_user_id"),
      project_id: params.get("project_id"),
      provider: params.get("provider"),
      model: params.get("model"),
      resource_kind: params.get("resource_kind"),
      limit,
    },
    period_kind: asked ? "custom" : "billing_period",
    period_start: from,
    period_end: to,
  };
}
