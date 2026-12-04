import { z } from "zod";
import recommendationTemplateCatalogJson from "../catalog/recommendation-template-catalog.v1.json" with { type: "json" };

export const recommendationProtocolVersion = 1 as const;
export const recommendationTemplateCatalogVersion = 1 as const;

export const recommendationLimits = {
  cards: 6,
  itemsPerCard: 7,
  payloadBytes: 64 * 1024,
  sources: 12,
  summaryCharacters: 1_200,
  summaryTitleCharacters: 48,
  summaryParts: 24,
  totalItems: 18,
} as const;

export const recommendationSourceKindSchema = z.enum([
  "native_mcp_oauth",
  "managed_oauth",
  "composio",
  "im_connect",
]);

export const recommendationSourceSchema = z.object({
  appId: z.string().min(1).max(128),
  appName: z.string().min(1).max(80),
  connectionId: z.string().min(1).max(256),
  enabled: z.boolean(),
  iconUrl: z.url().optional(),
  kind: recommendationSourceKindSchema,
  label: z.string().min(1).max(120),
  // The latest read failed for a reason only the member can fix by
  // reconnecting the source, such as a missing scope or a revoked grant.
  needsReconnect: z.boolean().optional(),
});

export const recommendationScheduleSchema = z.object({
  enabled: z.boolean(),
  hour: z.number().int().min(0).max(23),
  minute: z.number().int().min(0).max(59),
  timezone: z.string().min(1).max(64),
});

export const recommendationSettingsSchema = z.object({
  relevanceMode: z.enum(["generic", "member"]).optional(),
  autoEnableNewSources: z.boolean(),
  schedule: recommendationScheduleSchema,
  sourcesCheckedAt: z.iso.datetime().nullable(),
  sourceRevision: z.number().int().nonnegative(),
  sources: z.array(recommendationSourceSchema).max(recommendationLimits.sources),
});

// One run of a quote line: words, a Slack mention or channel, or a link. A
// run has an href only where it may open: an http(s) URL without credentials,
// or a Slack ID in the link's own Slack workspace. A link whose label is a
// shortened URL keeps the full address as its title.
export const recommendationQuoteRunSchema = z
  .object({
    href: z.url().optional(),
    kind: z.enum(["text", "mention", "channel", "link"]),
    text: z.string().max(601),
    title: z.string().optional(),
  })
  .strict();

export const recommendationQuoteLineSchema = z
  .object({
    listItem: z.literal(true).optional(),
    runs: z.array(recommendationQuoteRunSchema).max(601),
  })
  .strict();

export const recommendationOriginSchema = z.object({
  author: z.string().min(1).max(80).optional(),
  authorAvatarRef: z.string().min(1).max(1024).optional(),
  channel: z.string().min(1).max(80).optional(),
  occurredAt: z.number().int().nonnegative().optional(),
  relationship: z.string().min(1).max(64).optional(),
  subject: z.string().min(1).max(120).optional(),
});

export type RecommendationOrigin = z.infer<typeof recommendationOriginSchema>;

export const recommendationBriefDeliveryModeSchema = z.enum([
  "send",
  "send_as_bot",
  "draft",
  "prepare",
]);

export const recommendationBriefOptionSchema = z.object({
  draft: z.string().min(1).max(1_200).optional(),
  effect: z.enum(["reply", "task"]),
  label: z.string().min(1).max(60),
});

export const recommendationBriefSchema = z.object({
  deliveryMode: recommendationBriefDeliveryModeSchema,
  options: z.array(recommendationBriefOptionSchema).min(1).max(3),
  understanding: z.string().min(1).max(360),
});

export type RecommendationBriefDeliveryMode = z.infer<
  typeof recommendationBriefDeliveryModeSchema
>;
export type RecommendationBriefOption = z.infer<typeof recommendationBriefOptionSchema>;
export type RecommendationBrief = z.infer<typeof recommendationBriefSchema>;

export const recommendationInlineLinkSchema = z
  .object({
    brief: recommendationBriefSchema.optional(),
    href: z.url(),
    origin: recommendationOriginSchema.optional(),
    previewText: z.string().max(601).optional(),
    // Expanded prompts carry the objective and the intact source URL. The
    // bounded excerpt stays in previewText.
    taskPrompt: z.string().max(recommendationLimits.payloadBytes).optional(),
    // Expanded prompts also carry the objective alone, which leads a member
    // task's Routine card.
    objective: z.string().min(1).max(100).optional(),
    // previewText as read for display (recommendationSourceQuote). It is
    // derived on every read, so a decoded link reads back as it is.
    quote: z.array(recommendationQuoteLineSchema).max(601).optional(),
    label: z.string().min(1).max(120),
    sourceId: z.string().min(1).max(128).optional(),
  })
  .strict()
  .transform(
    ({
      quote: _quote,
      ...link
    }): typeof link & { quote?: RecommendationQuoteLine[] } =>
      link.previewText
        ? { ...link, quote: recommendationSourceQuote(link.previewText, link.href) }
        : link
  );

export type RecommendationQuoteRun = z.infer<typeof recommendationQuoteRunSchema>;
export type RecommendationQuoteLine = z.infer<typeof recommendationQuoteLineSchema>;

// The server renders every product's quote in one markup
// (CommaWeb.RecommendationSourceQuote): one line per source line, "• " before
// a list item, <https://…|label> links, Slack <@U…|name> and <#C…|name>
// mentions, and &lt; &gt; &amp; for literal characters. Only these tokens and
// bare http(s) URLs are read; everything else stays text. Every client shows
// these lines as they are, so the markup is read here once.
export function recommendationSourceQuote(
  text: string,
  sourceHref: string
): RecommendationQuoteLine[] {
  return text
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line !== "")
    .map((line) =>
      line.startsWith("• ")
        ? { listItem: true as const, runs: quoteRuns(line.slice(2), sourceHref) }
        : { runs: quoteRuns(line, sourceHref) }
    );
}

// Mail text as the reader shows it: the quote lines of each paragraph. Outlook
// writes an HTML mail as text with each link as its words then <address>, and
// each image as [its alt text or address]. Plain mail has bare and <bracketed>
// addresses. An image alone on its line is left out. A link's words are a
// guess (mailLabelStart).
export function mailTextQuote(
  text: string,
  sourceHref: string
): RecommendationQuoteLine[][] {
  const paragraphs: RecommendationQuoteLine[][] = [];
  let lines: string[] = [];
  const endParagraph = () => {
    const quote = recommendationSourceQuote(lines.join("\n"), sourceHref);
    if (quote.length > 0) paragraphs.push(quote);
    lines = [];
  };
  // A body cut to its length can end inside an address.
  for (const raw of text.replace(/<(?:https?|mailto):[^<>\s]*$/i, "").split(/\r?\n/)) {
    if (raw.trim() === "") endParagraph();
    else {
      const line = mailLine(raw);
      if (line) lines.push(line);
    }
  }
  endParagraph();
  return paragraphs;
}

const mailImage = /\[(?:cid:|https?:\/\/)[^\]\s]*\]/gi;
const mailImageAlt = /^\[([^[\]]+)\]$/;
const mailLink = /<((?:https?|mailto):[^<>\s]+)>/gi;
const mailClauseBreak = /[,.;:!?](?=\s)|[，。；：！？|·•]/gu;
const mailLabelOpen = /^[\s({"'“‘（「『【]*/u;
const mailLastWord = /[^\s({"'“‘（「『【]+$/u;
const mailLabelWords = 5;
const mailLabelChars = 48;

const encodeQuote = (text: string) =>
  text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

function mailLine(raw: string): string {
  const text = raw.replace(mailImage, "");
  if (mailImageAlt.test(text.trim())) return "";
  let line = "";
  let cursor = 0;
  for (const match of text.matchAll(mailLink)) {
    const before = text.slice(cursor, match.index);
    const url = match[1]!;
    cursor = match.index + match[0].length;
    if (/^mailto:/i.test(url)) {
      const address = url.slice("mailto:".length).split("?")[0]!;
      line += encodeQuote(
        !address || before.endsWith(address) ? before : `${before} (${address})`
      );
      continue;
    }
    // A link written as its own address is already a bare URL.
    if (before.replace(/\/$/, "").endsWith(url.replace(/\/$/, ""))) {
      line += encodeQuote(before);
      continue;
    }
    const start = mailLabelStart(before);
    const words = before.slice(start);
    const label = words.match(mailImageAlt)?.[1] ?? words;
    line += `${encodeQuote(before.slice(0, start))}<${encodeQuote(url).replace(/\|/g, "%7C")}${
      label ? `|${encodeQuote(label)}` : ""
    }>`;
  }
  return (line + encodeQuote(text.slice(cursor))).trim();
}

// Outlook text marks only where a link's words end, not where they start. A
// link takes the words after the line start, the link before it or the last
// clause break when they are at most 5, else only its last word. So a label
// can be a word too long or too short: GitHub's "…, or unsubscribe<…>" links
// "or unsubscribe", not "unsubscribe". Exact labels need the HTML body, which
// the server does not send to the mail reader yet.
function mailLabelStart(before: string): number {
  if (before === "" || /\s$/u.test(before)) return before.length;
  let start = 0;
  for (const clause of before.matchAll(mailClauseBreak))
    start = clause.index + clause[0].length;
  start += before.slice(start).match(mailLabelOpen)![0].length;
  const words = before.slice(start);
  if (words.split(/\s+/u).length <= mailLabelWords && words.length <= mailLabelChars)
    return start;
  return before.length - (before.match(mailLastWord)?.[0].length ?? 0);
}

const quoteTokens =
  /<[@#][A-Z0-9]+(?:\|[^<>]+)?>|<https?:\/\/[^<>]+>|https?:\/\/(?:(?!&[lg]t;)[^\s<>"'])+/g;

// Tokens are read before entities are decoded, so escaped text stays text.
const decodeQuote = (text: string) =>
  text.replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");

function quoteRuns(text: string, sourceHref: string): RecommendationQuoteRun[] {
  const runs: RecommendationQuoteRun[] = [];
  const words = (value: string) => {
    if (value) runs.push({ kind: "text", text: decodeQuote(value) });
  };
  let cursor = 0;
  for (const match of text.matchAll(quoteTokens)) {
    words(text.slice(cursor, match.index));
    const raw = match[0];
    let trailing = "";
    if (/^<[@#]/.test(raw)) {
      const [id, name] = raw.slice(2, -1).split("|");
      const source = safeHttpUrl(sourceHref);
      const mention = raw[1] === "@";
      runs.push({
        kind: mention ? "mention" : "channel",
        text: raw[1] + decodeQuote(name || id!),
        // A Slack user/channel ID is meaningful only in its source workspace.
        ...(source && source.hostname.endsWith(".slack.com") && id
          ? {
              href: new URL(mention ? `/team/${id}` : `/archives/${id}`, source.origin)
                .href,
            }
          : {}),
      });
    } else if (raw.startsWith("<")) {
      const [url, ...name] = raw.slice(1, -1).split("|");
      const target = safeHttpUrl(decodeQuote(url!));
      runs.push({
        kind: "link",
        ...(name.length
          ? { text: decodeQuote(name.join("|")) }
          : target
            ? { text: quoteUrlLabel(target), title: target.href }
            : { text: decodeQuote(url!) }),
        ...(target ? { href: target.href } : {}),
      });
    } else {
      // A bare URL leaves its closing punctuation, and a bracket it did not
      // open, to the words after it.
      let url = raw.replace(/[.,;!?。，；！？]+$/, "");
      for (const [open, close] of [
        ["(", ")"],
        ["[", "]"],
        ["{", "}"],
      ] as const) {
        while (
          url.endsWith(close) &&
          url.split(close).length > url.split(open).length
        ) {
          url = url.slice(0, -1);
        }
      }
      trailing = raw.slice(url.length);
      const target = safeHttpUrl(decodeQuote(url));
      runs.push(
        target
          ? {
              kind: "link",
              text: quoteUrlLabel(target),
              title: target.href,
              href: target.href,
            }
          : { kind: "link", text: decodeQuote(url) }
      );
    }
    words(trailing);
    cursor = match.index + raw.length;
  }
  words(text.slice(cursor));
  return runs;
}

// A link without a label names its host and path. A long path keeps only its
// last segment, so an image or tracking URL does not fill the preview.
function quoteUrlLabel(url: URL) {
  const path = url.pathname.replace(/\/$/, "");
  const segments = path.split("/").filter(Boolean);
  return `${url.host}${path}`.length > 40 && segments.length > 1
    ? `${url.host}/…/${segments.at(-1)}`
    : `${url.host}${path}`;
}

function safeHttpUrl(value: string): URL | undefined {
  try {
    const url = new URL(value);
    if (["https:", "http:"].includes(url.protocol) && !url.username && !url.password)
      return url;
  } catch {
    // Invalid URLs remain inert source text.
  }
  return undefined;
}

export const recommendationInlineTaskSchema = z
  .object({
    conversationId: z.string().min(1),
    label: z.string().min(1).max(120),
    sourceId: z.string().min(1).max(128).optional(),
    status: z.string().max(64).optional(),
  })
  .strict();

export const recommendationDocumentPartSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("markdown"), text: z.string().max(1_200) }).strict(),
  z
    .object({ kind: z.literal("inline-link"), link: recommendationInlineLinkSchema })
    .strict(),
  z
    .object({ kind: z.literal("inline-task"), task: recommendationInlineTaskSchema })
    .strict(),
]);

export const recommendationDocumentSchema = z
  .array(recommendationDocumentPartSchema)
  .min(1)
  .max(recommendationLimits.summaryParts);

export const recommendationActionSchema = z.discriminatedUnion("type", [
  z
    .object({
      href: z.url(),
      label: z.string().min(1).max(80),
      requiresConfirmation: z.literal(false),
      type: z.literal("open_url"),
    })
    .strict(),
  z
    .object({
      label: z.string().min(1).max(80),
      prompt: z.string().min(1).max(1_200),
      requiresConfirmation: z.boolean(),
      type: z.literal("open_task_form"),
    })
    .strict(),
  z
    .object({
      label: z.string().min(1).max(80),
      // Set when the prompt is decoded from a Snapshot prompt: it is the
      // member's own task title, then its source URL. The composer asks Comma for
      // help with that task instead of handing the task to Comma.
      memberTask: z.literal(true).optional(),
      prompt: z.string().min(1).max(recommendationLimits.payloadBytes),
      requiresConfirmation: z.literal(true),
      // Decoded with memberTask: the source of the member's task, such as a
      // Linear issue or a Gmail message. The prompt names the URL as text;
      // these fields let the client show the source's mark and open the item.
      sourceId: z.string().min(1).max(128).optional(),
      sourceUrl: z.url().optional(),
      type: z.literal("send_to_comma"),
    })
    .strict(),
]);

const cardBaseSchema = z.object({
  fallbackText: z.string().min(1).max(1_200),
  id: z.string().min(1).max(128),
  sourceIds: z
    .array(z.string().min(1).max(256))
    .min(1)
    .max(recommendationLimits.sources),
  title: z.string().min(1).max(80),
});

const textListItemSchema = z
  .object({
    action: recommendationActionSchema,
    id: z.string().min(1).max(128),
    parts: recommendationDocumentSchema,
  })
  .strict();

const mediaListItemSchema = z
  .object({
    action: recommendationActionSchema,
    description: z.string().max(240).optional(),
    id: z.string().min(1).max(128),
    imageUrl: z.url().refine((value) => {
      if (!/^https:\/\//i.test(value)) return false;
      const authority = value.slice("https://".length).split(/[/?#]/, 1)[0] ?? "";
      return authority.length > 0 && !authority.includes("@");
    }, "Media images must use credential-free HTTPS."),
    title: z.string().min(1).max(160),
  })
  .strict();

export const textListCardSchema = cardBaseSchema
  .extend({
    footerAction: recommendationActionSchema.optional(),
    items: z.array(textListItemSchema).min(1).max(recommendationLimits.itemsPerCard),
    template: z.literal("text-list@1"),
  })
  .strict();

export const mediaListCardSchema = cardBaseSchema
  .extend({
    items: z.array(mediaListItemSchema).min(1).max(recommendationLimits.itemsPerCard),
    template: z.literal("media-list@1"),
  })
  .strict();

export const recommendationGeneratedCardSchema = z.discriminatedUnion("template", [
  textListCardSchema,
  mediaListCardSchema,
]);

const legacyTextListCardSchema = cardBaseSchema
  .extend({
    footerAction: recommendationActionSchema.optional(),
    items: z
      .array(
        z
          .object({
            id: z.string().min(1).max(128),
            parts: recommendationDocumentSchema,
          })
          .strict()
      )
      .min(1)
      .max(recommendationLimits.itemsPerCard),
    template: z.literal("text-list@1"),
  })
  .strict();

const recommendationFallbackCardSchema = cardBaseSchema.extend({
  items: z.array(z.unknown()).max(recommendationLimits.itemsPerCard).optional(),
  template: z
    .string()
    .min(1)
    .refine(
      (template) => !["text-list@1", "media-list@1"].includes(template),
      "Known templates must use their strict schema"
    ),
});

export const recommendationCardSchema = z.union([
  recommendationGeneratedCardSchema,
  legacyTextListCardSchema,
  recommendationFallbackCardSchema,
]);

export const recommendationWarningSchema = z.object({
  code: z.enum(["partial_sources", "stale", "source_changed", "generation_failed"]),
  message: z.string().min(1).max(240),
  sourceIds: z
    .array(z.string().min(1).max(256))
    .max(recommendationLimits.sources)
    .optional(),
});

// This is the read-side compatibility schema: root and warning objects stay
// tolerant so newer server metadata can be stripped by older clients. The
// server publication validator remains recursively closed, and executable
// generated cards/parts/actions above are strict before rendering.
const recommendationPromptSchema = z
  .object({
    sourceId: z.string().min(1).max(128),
    sourceUrl: z.url().optional(),
    objective: z.string().min(1).max(100),
    context: z.string().max(601),
    contextLabel: z.string().min(1).max(80),
  })
  .strict();

const recommendationPromptsSchema = z
  .record(z.string().min(1).max(128), recommendationPromptSchema)
  .refine((prompts) => Object.keys(prompts).length <= recommendationLimits.totalItems);

// Storage and transport keep each task's content once. Decode it at the API
// boundary into the existing view shape, so hover and composer actions read
// the same server-owned content without another request or render effect.
// The composer gets the objective and source URL. The quoted context is only
// hover content: it is evidence for the member, not text they send.
function expandRecommendationPrompts(
  input: unknown,
  context: z.RefinementCtx
): unknown {
  if (!input || typeof input !== "object" || !("prompts" in input)) return input;
  const parsed = recommendationPromptsSchema.safeParse(input.prompts);
  if (!parsed.success) {
    context.addIssue({ code: "custom", message: "Invalid recommendation prompts" });
    return z.NEVER;
  }
  const prompts = parsed.data;
  const rawRecord = input as Record<string, unknown>;
  const origins: Record<string, RecommendationOrigin> = {};
  if (
    "origins" in rawRecord &&
    rawRecord.origins &&
    typeof rawRecord.origins === "object" &&
    !Array.isArray(rawRecord.origins)
  ) {
    for (const [id, rawOrigin] of Object.entries(
      rawRecord.origins as Record<string, unknown>
    )) {
      const parsedOrigin = recommendationOriginSchema.safeParse(rawOrigin);
      if (parsedOrigin.success) {
        origins[id] = parsedOrigin.data;
      }
    }
  }
  const briefs: Record<string, RecommendationBrief> = {};
  if (
    "briefs" in rawRecord &&
    rawRecord.briefs &&
    typeof rawRecord.briefs === "object" &&
    !Array.isArray(rawRecord.briefs)
  ) {
    for (const [id, rawBrief] of Object.entries(
      rawRecord.briefs as Record<string, unknown>
    )) {
      const parsedBrief = recommendationBriefSchema.safeParse(rawBrief);
      if (parsedBrief.success) {
        briefs[id] = parsedBrief.data;
      }
    }
  }
  const used = new Set<string>();
  const expanded = new Map(
    Object.entries(prompts).map(([id, prompt]) => [
      id,
      {
        ...prompt,
        brief: briefs[id],
        origin: origins[id],
        text: `${prompt.objective}${prompt.sourceUrl ? `\n\n${prompt.sourceUrl}` : ""}`,
      },
    ])
  );
  const expand = (value: unknown): unknown => {
    if (Array.isArray(value)) return value.map(expand);
    if (!value || typeof value !== "object") return value;
    const object = value as Record<string, unknown>;
    if ("promptId" in object) {
      const { promptId, ...rest } = object;
      const prompt = typeof promptId === "string" ? expanded.get(promptId) : undefined;
      if (!prompt) {
        context.addIssue({ code: "custom", message: "Unknown recommendation prompt" });
        return z.NEVER;
      }
      used.add(promptId as string);
      if (object.type === "send_to_comma")
        return {
          ...rest,
          prompt: prompt.text,
          memberTask: true,
          sourceId: prompt.sourceId,
          ...(prompt.sourceUrl ? { sourceUrl: prompt.sourceUrl } : {}),
        };
      if (
        object.sourceId !== prompt.sourceId ||
        (prompt.sourceUrl !== undefined && object.href !== prompt.sourceUrl)
      ) {
        context.addIssue({
          code: "custom",
          message: "Recommendation prompt source mismatch",
        });
        return z.NEVER;
      }
      return {
        ...rest,
        ...(prompt.brief ? { brief: prompt.brief } : {}),
        objective: prompt.objective,
        ...(prompt.origin ? { origin: prompt.origin } : {}),
        previewText: prompt.context,
        taskPrompt: prompt.text,
      };
    }
    return Object.fromEntries(
      Object.entries(object).map(([key, child]) => [key, expand(child)])
    );
  };
  const {
    briefs: _briefs,
    origins: _origins,
    prompts: _prompts,
    ...snapshot
  } = rawRecord;
  const result = expand(snapshot);
  if (used.size !== Object.keys(prompts).length) {
    context.addIssue({ code: "custom", message: "Unreferenced recommendation prompt" });
  }
  return result;
}

const recommendationSnapshotViewSchema = z
  .object({
    cards: z.array(recommendationCardSchema).max(recommendationLimits.cards),
    generatedAt: z.number().int().nonnegative(),
    generation: z.number().int().positive(),
    protocolVersion: z.literal(recommendationProtocolVersion),
    sourceRevision: z.number().int().nonnegative(),
    summary: recommendationDocumentSchema,
    templateCatalogVersion: z.number().int().positive(),
    warnings: z.array(recommendationWarningSchema).max(recommendationLimits.sources),
  })
  .superRefine((snapshot, context) => {
    const seenCardIds = new Set<string>();
    snapshot.cards.forEach((card, index) => {
      if (seenCardIds.has(card.id)) {
        context.addIssue({
          code: "custom",
          message: "Recommendation card IDs must be unique",
          path: ["cards", index, "id"],
        });
      }
      seenCardIds.add(card.id);
    });

    const itemCount = snapshot.cards.reduce(
      (sum, card) => sum + (card.items?.length ?? 0),
      0
    );
    if (itemCount > recommendationLimits.totalItems) {
      context.addIssue({
        code: "custom",
        message: `Snapshot exceeds ${recommendationLimits.totalItems} total items`,
        path: ["cards"],
      });
    }
    const summaryCharacters = snapshot.summary.reduce(
      (sum, part) =>
        sum +
        (part.kind === "markdown"
          ? part.text.length
          : part.kind === "inline-link"
            ? part.link.label.length
            : part.task.label.length),
      0
    );
    if (summaryCharacters > recommendationLimits.summaryCharacters) {
      context.addIssue({
        code: "custom",
        message: `Summary exceeds ${recommendationLimits.summaryCharacters} characters`,
        path: ["summary"],
      });
    }
  });

export const recommendationSnapshotSchema = z.preprocess(
  expandRecommendationPrompts,
  recommendationSnapshotViewSchema
);

// Why the last generation failed, as a bounded class. Present with the
// `error` and `stale` states; the stored failure text never crosses the API.
export const recommendationLastErrorSchema = z.enum([
  "insufficient_credits",
  "invalid_projection",
  "renderer_declined",
  "source_collection_failed",
  "member_identity_required",
  "member_source_configuration_required",
  "delivery_failed",
  "timed_out",
  "failed",
]);

export const recommendationEnvelopeSchema = z.object({
  lastError: recommendationLastErrorSchema.nullable().optional(),
  settings: recommendationSettingsSchema,
  snapshot: recommendationSnapshotSchema.nullable(),
  state: z.enum(["empty", "fresh", "refreshing", "stale", "error"]),
});

export const recommendationTemplateCatalog = recommendationTemplateCatalogJson;

export type RecommendationAction = z.infer<typeof recommendationActionSchema>;
export type RecommendationCard = z.infer<typeof recommendationCardSchema>;
export type RecommendationDocumentPart = z.infer<
  typeof recommendationDocumentPartSchema
>;
export type RecommendationEnvelope = z.infer<typeof recommendationEnvelopeSchema>;
export type RecommendationGeneratedCard = z.infer<
  typeof recommendationGeneratedCardSchema
>;
export type RecommendationLastError = z.infer<typeof recommendationLastErrorSchema>;
export type RecommendationSettings = z.infer<typeof recommendationSettingsSchema>;
export type RecommendationSnapshot = z.infer<typeof recommendationSnapshotSchema>;
export type RecommendationSource = z.infer<typeof recommendationSourceSchema>;
