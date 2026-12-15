/*
 * AI colleagues ("Operators"): the server shapes, and the hire form's rules
 * that do not depend on rendering (template defaults, the request body).
 */
import { z } from "zod";
import { messages } from "./messages";

export const operatorTemplates = [
  "customer_support",
  "engineering_oncall",
  "compute_ops",
  "data_ops",
  "custom",
] as const;

export type OperatorTemplate = (typeof operatorTemplates)[number];

/** The four ready-made roles; `custom` is a pasted job description. */
export const presetTemplates = operatorTemplates.filter(
  (template) => template !== "custom"
);

export const hireOptionsSchema = z.object({
  can_create: z.boolean(),
  can_assign_department: z.boolean(),
  members: z.array(
    z.object({ id: z.string(), name: z.string().nullable(), email: z.string() })
  ),
  /** False when the organization has more members than the list holds. */
  members_complete: z.boolean().catch(true),
  departments: z.array(z.object({ id: z.string(), name: z.string() })),
  plugins: z.array(
    z.object({
      plugin_id: z.string(),
      name: z.string().nullable().catch(null),
      description: z.string().nullable().catch(null),
    })
  ),
  plugins_status: z.enum(["ok", "unavailable"]).catch("unavailable"),
  /**
   * By role template: the plugins of `plugins` where that role's real data
   * lives, in the order to offer them. Missing from an older server: none.
   */
  recommended_plugins: z.record(z.string(), z.array(z.string())).catch({}),
  /** Colleagues who left that the caller may hand over to a new hire. */
  handover_sources: z.array(z.object({ id: z.string(), name: z.string() })).catch([]),
  defaults: z.object({
    timezone: z.string(),
    work_beat_cron: z.string(),
  }),
});

export type HireOptions = z.infer<typeof hireOptionsSchema>;

export const hireReplySchema = z.object({
  project: z.object({ id: z.string(), name: z.string() }),
  href: z.string(),
});

const scheduleKinds = ["beat", "digest", "day1", "day1_report"] as const;
export type OperatorScheduleKind = (typeof scheduleKinds)[number];

/**
 * One of its documents. `revision` names the version a correction is made
 * from (null: the document does not exist yet); missing where it cannot be
 * corrected (a colleague who left, an older server).
 */
const docSchema = z
  .object({
    status: z.enum(["ready", "pending", "unavailable"]).catch("unavailable"),
    content: z.string().optional(),
    truncated: z.boolean().optional(),
    revision: z.string().nullable().optional().catch(undefined),
  })
  .catch({ status: "unavailable" });

const skillsBlockSchema = z.object({
  status: z.enum(["ok", "unavailable"]).catch("unavailable"),
  /** How many there are; `items` lists the newest 50. */
  total: z.number().int().optional().catch(undefined),
  items: z.array(
    z.object({
      skill_id: z.string(),
      name: z.string(),
      description: z.string().catch(""),
    })
  ),
});

const personSchema = z.object({
  id: z.string(),
  name: z.string().nullable(),
  email: z.string(),
});

/**
 * Who teaches the colleague: a colleague mentor (no say over its work, no
 * approvals) and the Swarm's Monoid workspace, which it can ask about code.
 * `none`: no workspace is connected, the usual case; `unavailable`: it could
 * not be read now, which never means `none`.
 */
const mentorSchema = z.object({
  person: personSchema.nullable().catch(null),
  workspace: z
    .object({
      status: z.enum(["ready", "offline", "none", "unavailable"]).catch("unavailable"),
      name: z.string().nullable().catch(null),
      station_name: z.string().nullable().catch(null),
    })
    .catch({ status: "unavailable", name: null, station_name: null }),
});

export type OperatorMentor = z.infer<typeof mentorSchema>;

export const operatorSchema = z.object({
  operator: z.object({
    role_template: z.enum(operatorTemplates).catch("custom"),
    charter: z.string(),
    /** Day 1 started: it has a chat app and works from then on. */
    day1_started: z.boolean().catch(true),
    // A state this client does not know reads as unknown, never as active.
    status: z.enum(["active", "paused", "unknown"]).catch("unknown"),
  }),
  lead: personSchema.nullable(),
  /** Missing from a server that predates mentors: then nothing is shown. */
  mentor: mentorSchema.optional().catch(undefined),
  router_agent_id: z.string().nullable(),
  /** `pending`: not written yet; its starting text may come with it. */
  plan: docSchema,
  /** The newest weekly reports, from the start of the Router's `/REPORTS.md`. */
  report: z
    .object({
      status: z.enum(["ready", "pending", "unavailable"]).catch("unavailable"),
      content: z.string().optional(),
      truncated: z.boolean().optional(),
    })
    .catch({ status: "unavailable" }),
  /** Only for a colleague who left: what it learned, for a successor. */
  handover: z
    .object({
      /** `forbidden`: only an owner or the Swarm's admin reads what it learned. */
      status: z.enum(["ok", "forbidden"]).catch("forbidden"),
      memory: docSchema.optional(),
      people: docSchema.optional(),
      skills: skillsBlockSchema.optional(),
    })
    .optional()
    .catch(undefined),
  /**
   * What a colleague at work learned: the same block as `handover`, for an
   * owner or the Swarm's admin. Missing from an older server: not shown.
   */
  brain: z
    .object({
      status: z.enum(["ok", "forbidden"]).catch("forbidden"),
      memory: docSchema.optional(),
      people: docSchema.optional(),
      skills: skillsBlockSchema.optional(),
    })
    .optional()
    .catch(undefined),
  // The Swarm's chat connects (not its OAuth tool accounts). Unavailable:
  // they could not be read now, which never means "no chats".
  channels: z.object({
    status: z.enum(["ok", "unavailable"]).catch("unavailable"),
    chat_providers: z.array(z.string()).catch([]),
    day1_ready: z.boolean().catch(false),
    day1_started: z.boolean().catch(false),
    missing_group_messages: z.boolean().catch(false),
  }),
  /**
   * The group chats group triage watches for it: a chat listens while both its
   * app's triage and the chat itself are on. `chats` names at most 20,
   * listening ones first; the counts cover all of them. Unavailable (or
   * missing, from an older server): it could not be read now, never "none".
   */
  listening: z
    .object({
      status: z.enum(["ok", "unavailable"]).catch("unavailable"),
      chats: z
        .array(
          z.object({
            provider: z.string(),
            name: z.string().nullable().catch(null),
            listening: z.boolean().catch(false),
          })
        )
        .catch([]),
      listening_count: z.number().int().catch(0),
      total: z.number().int().catch(0),
    })
    .catch({ status: "unavailable", chats: [], listening_count: 0, total: 0 }),
  plugins: z.object({
    status: z.enum(["ok", "unavailable"]).catch("unavailable"),
    enabled: z.array(z.object({ plugin_id: z.string(), name: z.string().nullable() })),
    /** Where its role's real data lives, and whether each is on. */
    recommended: z
      .array(
        z.object({
          plugin_id: z.string(),
          name: z.string().nullable().catch(null),
          description: z.string().nullable().catch(null),
          enabled: z.boolean().catch(false),
          /**
           * Whether it gives its data now: `needs_setup` is enabled with an
           * account still to connect; `external` is kept by Composio. Missing
           * from an older server, which says only `enabled`.
           */
          state: z
            .enum(["connected", "needs_setup", "external", "off"])
            .optional()
            .catch(undefined),
        })
      )
      .catch([]),
  }),
  schedules: z.object({
    status: z.enum(["ok", "unavailable"]).catch("unavailable"),
    items: z.array(
      z.object({
        kind: z.enum(scheduleKinds),
        id: z.string(),
        paused: z.boolean(),
        cron: z.string().nullable().optional(),
        timezone: z.string().nullable().optional(),
        run_at: z.number().nullable().optional(),
        next_fire_at: z.number().nullable().optional(),
        last_run: z.number().nullable().optional(),
      })
    ),
  }),
});

export type OperatorBadgeData = z.infer<typeof operatorSchema>;
export type OperatorDoc = z.infer<typeof docSchema>;
export type OperatorSkills = z.infer<typeof skillsBlockSchema>;
/** The documents a Swarm admin corrects from the badge. */
export type OperatorDocName = "plan" | "memory" | "people";
export const operatorDocReplySchema = z.object({ doc: docSchema });
export const operatorReplySchema = z.object({ operator: operatorSchema });
export const pauseReplySchema = z.object({ paused: z.boolean() });

/** What a Swarm admin may change after the hire. */
export type OperatorChange =
  | { charter: string }
  /** A member of the organization, or null for no colleague mentor. */
  | { mentor_user_id: string | null }
  | {
      role_template: OperatorTemplate;
      charter: string;
      lead_user_id?: string;
    };

export interface HireForm {
  template: OperatorTemplate;
  name: string;
  charter: string;
  leadUserId: string;
  /** The optional colleague mentor; null for none. */
  mentorUserId: string | null;
  pluginIds: string[];
  departmentId: string | null;
  timezone: string;
  /** The work beat: weekday mornings at this hour, in `timezone`. */
  beatHour: number;
  /** A colleague who left, whose handover the new one takes over. */
  handoverFrom: string | null;
  /** Name and charter still come from an agent's `#hire=` draft. */
  drafted: boolean;
}

const t = () => messages.operators;

/**
 * A template's default charter: its responsibilities and red lines only. How
 * the colleague speaks is not preset per role: it works that out from its
 * role and its team.
 */
export function templateCharter(template: OperatorTemplate): string {
  return t().templates[template].charter;
}

/** The form after picking a template: its default name and charter. */
export function applyTemplate(form: HireForm, template: OperatorTemplate): HireForm {
  return {
    ...form,
    template,
    name: t().templates[template].name,
    charter: templateCharter(template),
    drafted: false,
  };
}

export function initialHireForm(
  leadUserId: string,
  template: OperatorTemplate = "customer_support",
  timezone = browserTimezone()
): HireForm {
  return applyTemplate(
    {
      template,
      name: "",
      charter: "",
      leadUserId,
      mentorUserId: null,
      pluginIds: [],
      departmentId: null,
      timezone,
      beatHour: 9,
      handoverFrom: null,
      drafted: false,
    },
    template
  );
}

/**
 * A role an agent drafted for a person to check and hire: the only fields a
 * `#hire=` link may set. The lead, mentor and tools stay the person's choice.
 */
export interface HireDraft {
  template: OperatorTemplate;
  name: string;
  charter: string;
}

/** The hire form filled from a draft, with the signed-in member as lead. */
export function draftedHireForm(
  leadUserId: string,
  draft: HireDraft,
  timezone = browserTimezone()
): HireForm {
  return {
    ...initialHireForm(leadUserId, draft.template, timezone),
    name: draft.name,
    charter: draft.charter,
    drafted: true,
  };
}

const draftKeys = new Set(["v", "role_template", "name", "charter"]);
const draftNameLimit = 80;
const draftCharterBytes = 2048;
const draftLinkLimit = 16_384;
// Characters a person cannot see in the form: C0 and C1 controls, the
// bidirectional controls, zero-width and other invisible format characters
// (ZWJ U+200D included, so no joined emoji), and Unicode tags. A charter keeps
// tab, line feed and carriage return. The server refuses the same in a name or
// charter.
const hiddenInvisible =
  "\\u007F-\\u009F\\u061C\\u200B-\\u200F\\u202A-\\u202E\\u2060\\u2066-\\u2069\\uFEFF\\u{E0000}-\\u{E007F}";
const hiddenInName = new RegExp(`[\\u0000-\\u001F${hiddenInvisible}]`, "u");
const hiddenInCharter = new RegExp(
  `[\\u0000-\\u0008\\u000B\\u000C\\u000E-\\u001F${hiddenInvisible}]`,
  "u"
);

/** User-perceived characters, as the server counts a name (`String.length/1`). */
const graphemes = (text: string) =>
  [...new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(text)].length;

/**
 * The draft of a `#hire=` link: base64url (padding optional) of the UTF-8 JSON
 * `{v?: 1, role_template, name, charter}`. The link comes from outside the
 * dashboard, so anything else in it (another key, an unknown role, a name over
 * 80 characters, a charter over 2,048 bytes, a hidden character, text that is
 * not base64url JSON) drops the whole draft: null.
 */
export function parseHireDraft(encoded: string): HireDraft | null {
  if (encoded.length > draftLinkLimit || !/^[A-Za-z0-9_-]+={0,2}$/.test(encoded))
    return null;
  let value: unknown;
  try {
    const binary = atob(encoded.replace(/-/g, "+").replace(/_/g, "/"));
    const bytes = Uint8Array.from(binary, (char) => char.charCodeAt(0));
    value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  } catch {
    return null;
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  const draft = value as Record<string, unknown>;
  if (Object.keys(draft).some((key) => !draftKeys.has(key))) return null;
  if ("v" in draft && draft.v !== 1) return null;
  const template = operatorTemplates.find((known) => known === draft.role_template);
  if (!template || typeof draft.name !== "string" || typeof draft.charter !== "string")
    return null;
  const name = draft.name.trim();
  const charter = draft.charter.trim();
  if (!name || graphemes(name) > draftNameLimit || hiddenInName.test(name)) return null;
  if (
    !charter ||
    new TextEncoder().encode(charter).length > draftCharterBytes ||
    hiddenInCharter.test(charter)
  )
    return null;
  return { template, name, charter };
}

/**
 * Takes a `#hire=` draft off the address: the fragment is removed at once,
 * whether the draft is usable or not, so a reload or the history never opens
 * it again. Undefined when the address holds no `#hire=`.
 */
export function takeHireDraft(): HireDraft | null | undefined {
  const { hash, pathname, search } = window.location;
  if (!hash.startsWith("#hire=")) return undefined;
  window.history.replaceState(window.history.state, "", `${pathname}${search}`);
  return parseHireDraft(hash.slice("#hire=".length));
}

export function browserTimezone(): string {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
  } catch {
    return "UTC";
  }
}

export type HireFormError = "name" | "charter" | "lead";

/** The first field the server would refuse, so the form says it before sending. */
export function hireFormError(form: HireForm): HireFormError | null {
  if (!form.name.trim()) return "name";
  if (!form.charter.trim()) return "charter";
  if (!form.leadUserId) return "lead";
  return null;
}

export function hireRequest(form: HireForm) {
  return {
    name: form.name.trim(),
    role_template: form.template,
    charter: form.charter.trim(),
    lead_user_id: form.leadUserId,
    ...(form.mentorUserId ? { mentor_user_id: form.mentorUserId } : {}),
    plugin_ids: form.pluginIds,
    timezone: form.timezone,
    work_beat_cron: `0 ${form.beatHour} * * 1-5`,
    ...(form.departmentId ? { department_id: form.departmentId } : {}),
    ...(form.handoverFrom ? { handover_from_project_id: form.handoverFrom } : {}),
  };
}

export type OperatorState = "left" | "paused" | "unknown" | "waiting" | "working";

/**
 * Whether it can work now: it left, its lead paused it, it waits for Day 1
 * (no chat app yet), or it works. The same rules apply on every working day.
 */
export function operatorState(
  operator: OperatorBadgeData["operator"],
  hasLeft = false
): OperatorState {
  if (hasLeft) return "left";
  if (operator.status === "paused") return "paused";
  if (operator.status === "unknown") return "unknown";
  return operator.day1_started ? "working" : "waiting";
}

/** A person as the dashboard shows people: name and email. */
export function personLabel(person: { name: string | null; email: string }): string {
  return person.name ? `${person.name} · ${person.email}` : person.email;
}

export function personMatches(
  person: { name: string | null; email: string },
  query: string
): boolean {
  const needle = query.trim().toLowerCase();
  if (!needle) return true;
  return (
    person.email.toLowerCase().includes(needle) ||
    (person.name ?? "").toLowerCase().includes(needle)
  );
}

/**
 * The newest report of `/REPORTS.md` (newest first): its text up to the
 * second heading; `whole` is false when an older report followed.
 */
export function latestReport(content: string): { text: string; whole: boolean } {
  const lines = content.split("\n");
  const headings = lines.flatMap((line, index) =>
    /^#{1,6}\s/.test(line) ? [index] : []
  );
  const end = headings[1];
  if (end === undefined) return { text: content.trim(), whole: true };
  return { text: lines.slice(0, end).join("\n").trim(), whole: false };
}

/**
 * A memory document in one line: how many entries it holds (its list items,
 * or else its lines of text) and the newest, the last one written.
 */
export function docSummary(content: string | undefined): {
  count: number;
  latest: string | null;
} {
  const lines = (content ?? "")
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line !== "" && !line.startsWith("#"));
  const items = lines.filter((line) => /^([-*+]|\d+[.)])\s+/.test(line));
  const entries = (items.length > 0 ? items : lines).map((line) =>
    line.replace(/^([-*+]|\d+[.)])\s+/, "")
  );
  return { count: entries.length, latest: entries.at(-1) ?? null };
}

/** A playbook's steps: its `SKILL.md` without the frontmatter. */
export function skillBody(content: string): string {
  const text = content.replace(/\r\n/g, "\n");
  const match = /^---\n[\s\S]*?\n---\n?/.exec(text);
  return (match ? text.slice(match[0].length) : text).trim();
}

/**
 * The hire form's tools: the role's recommended ones first, in their order,
 * then every other one the organization offers.
 */
export function pluginGroups<T extends { plugin_id: string }>(
  plugins: T[],
  recommended: string[]
): { recommended: T[]; others: T[] } {
  const byId = new Map(plugins.map((plugin) => [plugin.plugin_id, plugin]));
  const picked = recommended.flatMap((id) => {
    const plugin = byId.get(id);
    return plugin ? [plugin] : [];
  });
  const ids = new Set(picked.map((plugin) => plugin.plugin_id));
  return { recommended: picked, others: plugins.filter((p) => !ids.has(p.plugin_id)) };
}
