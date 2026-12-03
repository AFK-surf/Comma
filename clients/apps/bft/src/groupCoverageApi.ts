import { z } from "zod";

const count = z.number().int().nonnegative();
const range = z.object({ min: count, max: count });
const boundary = z.enum(["internal", "external", "unknown"]);
const stats = z.object({
  exact_total: count.nullable(),
  actual_total_upper_bound: count.nullable(),
  observed_range: range,
  buckets: z.object({ internal: count, external: count, unknown_observed: range }),
});

export const coverageProviders = [
  "slack",
  "feishu",
  "lark",
  "qq",
  "telegram",
  "wecom",
  "signal",
] as const;

export const coverageSummarySchema = stats.extend({
  per_provider: z.array(
    stats.extend({
      provider: z.string(),
      dedupe_scope: z.string().nullable(),
      completeness: z.string().nullable(),
    })
  ),
  freshness: z.object({
    as_of: z.string(),
    last_complete_at: z.string().nullable(),
    incomplete_connects: count,
    stale_connects: count,
    observed_only_connects: count,
  }),
  scope: z.enum(["org", "accessible_swarms"]),
});

const project = z.object({ id: z.string(), name: z.string() });

export const coverageChatsSchema = z.object({
  items: z.array(
    z.object({
      provider: z.string(),
      boundary,
      name: z.string().nullable(),
      overlap_count: count,
      projects: z.array(project),
    })
  ),
  projects: z.array(project),
  next_cursor: z.string().nullable(),
  previous_cursor: z.string().nullable(),
  summary: coverageSummarySchema,
});

const connection = z.object({
  provider: z.string(),
  count,
  state: z.enum(["synced", "pending", "stale", "failed", "observed_only"]),
});

export const connectionCoverageSchema = z.record(z.string(), connection);
export const coverageRefreshSchema = z.object({
  queued: count,
  failed: count,
  retry_after_seconds: count,
});

export type CoverageSummary = z.infer<typeof coverageSummarySchema>;
export type CoverageChats = z.infer<typeof coverageChatsSchema>;
export type CoverageConnection = z.infer<typeof connection>;
export type CoverageRefresh = z.infer<typeof coverageRefreshSchema>;
export type CoverageQuery = Record<
  "project" | "provider" | "boundary" | "cursor",
  string | null
>;
