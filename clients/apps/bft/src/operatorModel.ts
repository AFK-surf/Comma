/*
 * AI colleagues ("Operators"): the server shapes, and the hire form's rules
 * that do not depend on rendering (template defaults, probation choices,
 * the request body).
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

export const defaultProbationDays = 7;
export const maxProbationDays = 90;
/** The quick choices; any other whole number of days up to 90 is typed. */
export const probationPresets = [3, 7, 14, 0] as const;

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
  /** Colleagues who left that the caller may hand over to a new hire. */
  handover_sources: z.array(z.object({ id: z.string(), name: z.string() })).catch([]),
  defaults: z.object({
    probation_days: z.number().int(),
    timezone: z.string(),
    work_beat_cron: z.string(),
  }),
});

export type HireOptions = z.infer<typeof hireOptionsSchema>;

export const hireReplySchema = z.object({
  project: z.object({ id: z.string(), name: z.string() }),
  href: z.string(),
});

const scheduleKinds = ["beat", "digest", "probation", "day1", "day1_report"] as const;
export type OperatorScheduleKind = (typeof scheduleKinds)[number];

const docSchema = z
  .object({
    status: z.enum(["ready", "pending", "unavailable"]).catch("unavailable"),
    content: z.string().optional(),
    truncated: z.boolean().optional(),
  })
  .catch({ status: "unavailable" });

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
    probation_days: z.number().int(),
    probation_ends_at: z.string().nullable(),
    probation_days_left: z.number().int().nullable(),
    /** Day 1 started: the probation counts from it, until then it is provisional. */
    day1_started: z.boolean().catch(true),
    // A state this client does not know reads as unknown, never as active.
    status: z.enum(["probation", "active", "paused", "unknown"]).catch("unknown"),
  }),
  lead: personSchema.nullable(),
  /** Missing from a server that predates mentors: then nothing is shown. */
  mentor: mentorSchema.optional().catch(undefined),
  router_agent_id: z.string().nullable(),
  plan: z.object({
    status: z.enum(["ready", "pending", "unavailable"]).catch("unavailable"),
    content: z.string().optional(),
    truncated: z.boolean().optional(),
  }),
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
      skills: z
        .object({
          status: z.enum(["ok", "unavailable"]).catch("unavailable"),
          items: z.array(
            z.object({
              skill_id: z.string(),
              name: z.string(),
              description: z.string().catch(""),
            })
          ),
        })
        .optional(),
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
    /** With a Slack chat: whether the organization is on Slack group triage; null unread. */
    slack_group_triage: z.boolean().nullable().catch(null),
  }),
  plugins: z.object({
    status: z.enum(["ok", "unavailable"]).catch("unavailable"),
    enabled: z.array(z.object({ plugin_id: z.string(), name: z.string().nullable() })),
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
export const operatorReplySchema = z.object({ operator: operatorSchema });
export const pauseReplySchema = z.object({ paused: z.boolean() });

/** What a Swarm admin may change after the hire. */
export type OperatorChange =
  | { charter: string }
  | { probation_days: number }
  | { graduate: true }
  /** A member of the organization, or null for no colleague mentor. */
  | { mentor_user_id: string | null }
  | {
      role_template: OperatorTemplate;
      charter: string;
      probation_days: number;
      lead_user_id?: string;
    };

export interface HireForm {
  template: OperatorTemplate;
  name: string;
  charter: string;
  leadUserId: string;
  /** The optional colleague mentor; null for none. */
  mentorUserId: string | null;
  probationDays: number;
  pluginIds: string[];
  departmentId: string | null;
  timezone: string;
  /** The work beat: weekday mornings at this hour, in `timezone`. */
  beatHour: number;
  /** A colleague who left, whose handover the new one takes over. */
  handoverFrom: string | null;
}

const t = () => messages.operators;

/**
 * A template's default charter: its responsibilities and red lines, then how
 * it works and speaks. The persona's name is shown in the form only: in the
 * charter it could lead the colleague to make up a past for itself.
 */
export function templateCharter(template: OperatorTemplate): string {
  const defaults = t().templates[template];
  const style = `${t().styleTitle}\n${defaults.style}`;
  return defaults.charter ? `${defaults.charter}\n\n${style}` : style;
}

/** The form after picking a template: its default name and charter. */
export function applyTemplate(form: HireForm, template: OperatorTemplate): HireForm {
  return {
    ...form,
    template,
    name: t().templates[template].name,
    charter: templateCharter(template),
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
      probationDays: defaultProbationDays,
      pluginIds: [],
      departmentId: null,
      timezone,
      beatHour: 9,
      handoverFrom: null,
    },
    template
  );
}

export function browserTimezone(): string {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
  } catch {
    return "UTC";
  }
}

/** A typed probation length, or null when it is not a whole number in range. */
export function parseProbationDays(text: string): number | null {
  if (!/^\d{1,2}$/.test(text.trim())) return null;
  const days = Number(text.trim());
  return days <= maxProbationDays ? days : null;
}

export type HireFormError = "name" | "charter" | "lead" | "probation";

/** The first field the server would refuse, so the form says it before sending. */
export function hireFormError(form: HireForm): HireFormError | null {
  if (!form.name.trim()) return "name";
  if (!form.charter.trim()) return "charter";
  if (!form.leadUserId) return "lead";
  // A typed length that `parseProbationDays` refused is kept as -1.
  if (form.probationDays < 0) return "probation";
  return null;
}

export function hireRequest(form: HireForm) {
  return {
    name: form.name.trim(),
    role_template: form.template,
    charter: form.charter.trim(),
    lead_user_id: form.leadUserId,
    ...(form.mentorUserId ? { mentor_user_id: form.mentorUserId } : {}),
    probation_days: form.probationDays,
    plugin_ids: form.pluginIds,
    timezone: form.timezone,
    work_beat_cron: `0 ${form.beatHour} * * 1-5`,
    ...(form.departmentId ? { department_id: form.departmentId } : {}),
    ...(form.handoverFrom ? { handover_from_project_id: form.handoverFrom } : {}),
  };
}

/** How the badge names the Operator's state. */
export function statusLabel(
  operator: OperatorBadgeData["operator"],
  hasLeft = false
): string {
  const labels = t().status;
  if (hasLeft) return labels.left;
  if (operator.status === "paused") return labels.paused;
  if (operator.status === "active") return labels.active;
  if (operator.status === "unknown") return labels.unknown;
  if (!operator.day1_started) return labels.probationFromDay1(operator.probation_days);
  const left = operator.probation_days_left ?? 0;
  return left > 0 ? labels.probation(left) : labels.probationDue;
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
