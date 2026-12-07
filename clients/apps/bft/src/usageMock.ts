import type { Usage, UsageDimension, UsageSum } from "./usageApi";

/*
 * Dev-only usage of the mock backend: calls made up from a fixed seed, added
 * up as the server does, so picking a day or one entry changes every figure.
 */

interface Call extends UsageSum {
  day: string;
  models: string;
  conversations: string;
  swarms: string;
  members: string;
  accounts: string;
}

const models = [
  { key: "claude-opus-5-5", name: "Claude Opus 5.5", input: 5, output: 25, weight: 5 },
  { key: "gpt-6.2", name: "GPT-6.2", input: 2.5, output: 15, weight: 3 },
  { key: "claude-haiku-5-5", name: "Claude Haiku 5.5", input: 1, output: 5, weight: 3 },
  { key: "gemini-4-flash", name: "Gemini 4 Flash", input: 0.3, output: 2.5, weight: 2 },
];
const conversations = [
  "Refund above the $500 limit",
  "Weekly churn report",
  "App crashes on login (macOS 26), cannot reproduce on a clean install",
  "Pricing question from Initech",
  "Checkout latency regression",
  "Invoice address change for ACME GmbH",
  "Draft the Q4 onboarding guide",
];
const members = ["Li Wei", "Sam Rivera", "Noor Haddad", ""];
const accounts = ["Claude Team", "OpenAI key", ""];
const dayMs = 86_400_000;

function random(seed: number) {
  let state = seed;
  return () => {
    state = (state * 1_664_525 + 1_013_904_223) % 4_294_967_296;
    return state / 4_294_967_296;
  };
}

const zero = (): UsageSum => ({
  cost: 0,
  calls: 0,
  unpriced_calls: 0,
  input: 0,
  output: 0,
  cache_read: 0,
  cache_write: 0,
});

function add(rows: readonly UsageSum[]): UsageSum {
  const total = zero();
  for (const row of rows)
    for (const key of Object.keys(total) as (keyof UsageSum)[]) total[key] += row[key];
  return total;
}

export function mockUsage(
  slug: string,
  swarms: readonly { id: string; name: string }[],
  swarm: { id: string; name: string } | null,
  params: URLSearchParams
): Usage {
  const offset = Number(params.get("utc_offset") ?? 0) * 60_000;
  const today = Math.floor((Date.now() + offset) / dayMs);
  const dayOf = (ago: number) =>
    new Date((today - ago) * dayMs).toISOString().slice(0, 10);
  const next = random(slug.length * 97 + 11);
  const pick = <T>(items: readonly T[]) =>
    items[Math.floor(next() ** 1.6 * items.length)] as T;
  const calls: Call[] = [];
  for (let ago = 239; ago >= 0; ago--) {
    const weekend = [0, 6].includes(new Date((today - ago) * dayMs).getUTCDay());
    const rows = Math.round((weekend ? 5 : 22) * (1.3 - ago / 260) * (0.6 + next()));
    for (let index = 0; index < rows; index++) {
      const model = pick(models.flatMap((m) => Array<typeof m>(m.weight).fill(m)));
      const n = 4 + Math.floor(next() * 30);
      const input = Math.round(n * (18_000 + next() * 42_000));
      const output = Math.round(n * (300 + next() * 900));
      const cached = Math.round(input * (0.72 + next() * 0.2));
      const conversation = Math.floor(next() ** 1.6 * conversations.length);
      calls.push({
        day: dayOf(ago),
        models: model.key,
        conversations: `cnv_${conversation + 1}`,
        swarms: swarms[conversation % Math.min(swarms.length, 4)]?.id ?? "",
        members: ago > 20 ? "" : pick(members),
        accounts: ago > 20 ? "" : pick(accounts),
        calls: n,
        unpriced_calls: 0,
        input,
        output,
        cache_read: cached,
        cache_write: 0,
        cost:
          ((input - cached) * model.input +
            cached * model.input * 0.1 +
            output * model.output) /
          1_000_000,
      });
    }
  }

  const nameOf = (by: UsageDimension, key: string) => {
    if (key === "") return null;
    if (by === "models") return models.find((model) => model.key === key)?.name ?? key;
    if (by === "swarms") return swarms.find(({ id }) => id === key)?.name ?? null;
    if (by === "conversations") return conversations[Number(key.slice(4)) - 1] ?? null;
    return key;
  };
  const days = params.get("days") === "7" ? 7 : 30;
  const day = params.get("day");
  const only = params.get("only") as UsageDimension | null;
  const key = params.get("key") ?? "";
  const scoped = calls.filter(
    (call) => (!swarm || call.swarms === swarm.id) && (!only || call[only] === key)
  );
  const listed = Array.from({ length: days }, (_, index) => dayOf(days - 1 - index));
  const inPeriod = scoped.filter((call) => listed.includes(call.day));
  const shown = day ? inPeriod.filter((call) => call.day === day) : inPeriod;
  const dimensions: UsageDimension[] = [
    "models",
    "conversations",
    ...(swarm ? [] : (["swarms"] as const)),
    "members",
    "accounts",
  ];
  const perDay = new Map<string, number>();
  for (const call of scoped)
    perDay.set(call.day, (perDay.get(call.day) ?? 0) + call.input + call.output);

  return {
    project: swarm,
    days,
    day,
    only: only ? { by: only, key, name: nameOf(only, key) } : null,
    total: add(shown),
    previous: day
      ? null
      : add(
          scoped.filter(
            (call) => call.day < dayOf(days - 1) && call.day >= dayOf(2 * days - 1)
          )
        ),
    daily: listed.map((one) => ({
      day: one,
      ...add(inPeriod.filter((call) => call.day === one)),
    })),
    breakdowns: dimensions.map((by) => {
      const groups = Map.groupBy(shown, (call) => call[by]);
      const items = [...groups]
        .map(([id, rows]) => ({
          key: id,
          name: nameOf(by, id),
          detail:
            by === "conversations" && !swarm
              ? nameOf("swarms", rows[0]?.swarms ?? "")
              : null,
          href:
            by === "conversations"
              ? `/orgs/${slug}/projects/${rows[0]?.swarms}/tasks/${id}`
              : null,
          ...add(rows),
        }))
        .toSorted(
          (a, b) => Number(a.key === "") - Number(b.key === "") || b.cost - a.cost
        );
      const top = items.slice(0, items.length > 5 ? 4 : 5).map((item) => item.key);
      const series = items.length > top.length ? [...top, null] : top;
      return {
        by,
        items,
        rest: null,
        since:
          (by === "members" || by === "accounts") && days === 30 ? dayOf(20) : null,
        series,
        daily: listed.map((one) =>
          series.map(
            (id) =>
              add(
                inPeriod.filter(
                  (call) =>
                    call.day === one &&
                    (id === null ? !top.includes(call[by]) : call[by] === id)
                )
              ).cost
          )
        ),
      };
    }),
    year: {
      from: dayOf(364),
      to: dayOf(0),
      days: [...perDay].map(([one, tokens]) => ({ day: one, tokens })),
    },
    refreshed_at: new Date(Date.now() - 3 * 60_000).toISOString(),
  };
}
