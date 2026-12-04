import { z } from "zod";

const credits = z.number().int();
const optionalText = z.string().nullable();
const optionalCredits = credits.nullable();

export const autoTopupSchema = z.object({
  enabled: z.boolean(),
  threshold_credits: optionalCredits,
  amount_credits: optionalCredits,
  monthly_cap_credits: optionalCredits,
  paused_reason: optionalText,
  paused_at: optionalText,
});

const autoTopupJobSchema = z.object({
  id: z.string(),
  amount_credits: credits,
  amount_cents: z.number().int(),
  currency: z.string(),
  status: z.string(),
  failure_code: optionalText,
  triggered_balance_credits: optionalCredits,
  inserted_at: z.string(),
  updated_at: z.string(),
});

export const billingOverviewSchema = z.object({
  remaining_credits: credits,
  expiring_credits: credits,
  prepaid_credits: credits,
  payment_method: z.object({
    has_payment_method: z.boolean(),
    brand: optionalText,
    last4: optionalText,
  }),
  auto_topup: autoTopupSchema,
  recent_auto_topups: z.array(autoTopupJobSchema),
});

/** Saved settings, and the top-up the save started at once (below the threshold). */
export const autoTopupSaveSchema = autoTopupSchema.extend({
  triggered_topup: autoTopupJobSchema.nullable().optional(),
});

export const billingChatChannels = ["slack", "feishu", "lark"] as const;
export const billingChannels = ["email", ...billingChatChannels] as const;
export type BillingChatChannel = (typeof billingChatChannels)[number];

export const billingAlertTargetsSchema = z.object({
  extra_emails: z.array(z.string()).optional(),
  slack_channel_id: z.string().optional(),
  slack_project_id: z.string().optional(),
  slack_connect_id: z.string().optional(),
  feishu_chat_id: z.string().optional(),
  feishu_project_id: z.string().optional(),
  feishu_connect_id: z.string().optional(),
  lark_chat_id: z.string().optional(),
  lark_project_id: z.string().optional(),
  lark_connect_id: z.string().optional(),
});

export const billingControlsSchema = z.object({
  daily_spend_cap_credits: optionalCredits,
  monthly_spend_cap_credits: optionalCredits,
  daily_used_credits: credits,
  monthly_used_credits: credits,
  alert_thresholds_pct: z.array(z.number().int()),
  alert_channels: z.object({
    email: z.boolean().default(false),
    slack: z.boolean().default(false),
    feishu: z.boolean().default(false),
    lark: z.boolean().default(false),
  }),
  alert_targets: billingAlertTargetsSchema,
  recent_alerts: z.array(
    z.object({
      id: z.string(),
      alert_kind: z.string(),
      period_key: optionalText,
      threshold_pct: z.number().int().nullable(),
      channel: z.string(),
      status: z.string(),
      error: optionalText,
      inserted_at: z.string(),
    })
  ),
});

const sourceSchema = z.enum(["all", "team_workspace", "swarm"]);
const auditFiltersSchema = z.object({
  from: z.string(),
  to: z.string(),
  source: sourceSchema,
  member_user_id: optionalText,
  project_id: optionalText,
  provider: optionalText.optional(),
  model: optionalText.optional(),
  resource_kind: optionalText.optional(),
});

const member = {
  member_user_id: optionalText,
  member_name: optionalText,
  member_email: optionalText,
};
const swarm = { project_id: optionalText, swarm_name: optionalText };
const model = { provider: optionalText, model: optionalText };
const count = {
  calculated_credits: credits,
  charged_credits: credits,
  grace_credits: credits,
  usd_amount: optionalText,
};
const totals = { ...count, row_count: z.number().int() };

export const billingAuditSchema = z.object({
  items: z.array(
    z.object({
      ...member,
      ...swarm,
      ...model,
      ...count,
      id: z.string(),
      inserted_at: z.string(),
      source: z.string(),
      source_key: z.string(),
      resource_kind: z.string(),
      credits_per_usd: optionalCredits,
      status: z.string(),
    })
  ),
  next_cursor: optionalText,
  has_more: z.boolean(),
  summary: z.object({
    total: z.object(totals),
    by_member: z.array(z.object({ ...member, ...totals })),
    by_swarm: z.array(z.object({ ...swarm, ...totals })),
    by_model: z.array(z.object({ ...model, ...totals })),
    has_more: z.object({
      by_member: z.boolean(),
      by_swarm: z.boolean(),
      by_model: z.boolean(),
    }),
  }),
  filters: auditFiltersSchema.extend({ limit: z.number().int() }),
  /** What window the server read: the org's current billing period when no range was asked for. */
  period_kind: z
    .enum(["billing_period", "rolling_30d", "custom"])
    .optional()
    .catch(undefined),
  period_start: optionalText.optional(),
  period_end: optionalText.optional(),
});

export type BillingOverview = z.infer<typeof billingOverviewSchema>;
export type BillingAutoTopup = z.infer<typeof autoTopupSchema>;
export type BillingAutoTopupSaved = z.infer<typeof autoTopupSaveSchema>;
export type BillingAutoTopupUpdate = Omit<
  BillingAutoTopup,
  "paused_reason" | "paused_at"
>;
export type BillingControls = z.infer<typeof billingControlsSchema>;
export type BillingAlertTargets = BillingControls["alert_targets"];
export type BillingControlsUpdate = Partial<{
  daily_spend_cap_credits: number | null;
  monthly_spend_cap_credits: number | null;
  alert_thresholds_pct: number[];
  alert_channels: Partial<BillingControls["alert_channels"]>;
  alert_targets: { [K in keyof BillingAlertTargets]?: BillingAlertTargets[K] | null };
}>;
export type BillingAudit = z.infer<typeof billingAuditSchema>;
export type BillingAuditFilters = Partial<z.infer<typeof auditFiltersSchema>>;
export type BillingAuditQuery = BillingAuditFilters & {
  cursor?: string;
  limit?: number;
};
