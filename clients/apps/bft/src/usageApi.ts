import { z } from "zod";

const count = z.number().int().nonnegative();

/** What a set of model calls used. `input` includes the cached tokens. */
const sum = z.object({
  /** Dollars at list prices of the calls that have one. */
  cost: z.number().nonnegative(),
  calls: count,
  /** Calls of a model with no list price: not in `cost`. */
  unpriced_calls: count,
  input: count,
  output: count,
  cache_read: count,
  cache_write: count,
});

export const usageDimensions = [
  "models",
  "conversations",
  "swarms",
  "members",
  "accounts",
] as const;
export type UsageDimension = (typeof usageDimensions)[number];

/** One entry of a breakdown. A null `name` is usage nothing names. */
const entry = sum.extend({
  key: z.string(),
  name: z.string().nullable(),
  detail: z.string().nullable().catch(null),
  href: z.string().nullable().catch(null),
});

const breakdown = z.object({
  by: z.enum(usageDimensions),
  items: z.array(entry),
  /** The usage of the entries after the listed ones. */
  rest: sum.nullable(),
  /** The first instant this dimension was recorded, when usage before it is unnamed. */
  since: z.string().nullable(),
  /** The entries the days are split by, then `null` for everything else. */
  series: z.array(z.string().nullable()),
  /** Each day's cost by `series`, in the order of `daily`. */
  daily: z.array(z.array(z.number().nonnegative())),
});

export const usageSchema = z.object({
  project: z.object({ id: z.string(), name: z.string() }).nullable(),
  days: z.union([z.literal(7), z.literal(30)]),
  /** The one day everything but the chart is of. */
  day: z.string().nullable(),
  /** The one entry everything is of. */
  only: z
    .object({
      by: z.enum(usageDimensions),
      key: z.string(),
      name: z.string().nullable(),
    })
    .nullable(),
  total: sum,
  /** The days before as many; null when they are not all recorded or one day is picked. */
  previous: sum.nullable(),
  daily: z.array(sum.extend({ day: z.string() })),
  breakdowns: z.array(breakdown),
  /** Tokens of each day with any in the last year, the oldest first. */
  year: z.object({
    from: z.string(),
    to: z.string(),
    days: z.array(z.object({ day: z.string(), tokens: count })),
  }),
  refreshed_at: z.string().nullable(),
});

export type Usage = z.infer<typeof usageSchema>;
export type UsageSum = z.infer<typeof sum>;
export type UsageBreakdown = Usage["breakdowns"][number];
export type UsageEntry = UsageBreakdown["items"][number];

export interface UsageQuery {
  days: 7 | 30;
  day: string | null;
  only: { by: UsageDimension; key: string } | null;
}

/** The query string of a usage read; days are the viewer's own. */
export function usageSearch({ days, day, only }: UsageQuery, offsetMinutes: number) {
  const params = new URLSearchParams({
    days: String(days),
    utc_offset: String(offsetMinutes),
  });
  if (day) params.set("day", day);
  if (only) {
    params.set("only", only.by);
    params.set("key", only.key);
  }
  return params.toString();
}
