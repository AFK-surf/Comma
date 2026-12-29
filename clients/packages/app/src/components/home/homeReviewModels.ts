import type {
  RecommendationAction,
  RecommendationBrief,
  RecommendationBriefOption,
  RecommendationDocumentPart,
  RecommendationGeneratedCard,
  RecommendationOrigin,
  RecommendationQuoteLine,
  RecommendationSource,
} from "@comma/recommendation-contract";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";

export type HomeReviewItemKind = "task" | "routine";

export type HomeReviewFieldDiff = {
  field: string;
  from: string;
  to: string;
};

export type HomeReviewAutomationSpec = {
  name: string;
  prompt: string;
  schedule: string;
  scope?: string | undefined;
};

export type HomeReviewDraftReply = {
  body: string;
  cc?: string | undefined;
  channelLabel?: string | undefined;
  contextExcerpt?: string | undefined;
  contextSender?: string | undefined;
  originalLabel?: string | undefined;
  originalUrl?: string | undefined;
  recipient?: string | undefined;
  senderName?: string | undefined;
  subject?: string | undefined;
};

export type HomeReviewDiffPayload = {
  commentDraft?: string | undefined;
  fields: readonly HomeReviewFieldDiff[];
  referenceLabel?: string | undefined;
  referenceUrl?: string | undefined;
};

export type HomeReviewBody =
  | { kind: "draft_reply"; draft: HomeReviewDraftReply }
  | { kind: "field_diff"; diff: HomeReviewDiffPayload }
  | { kind: "automation_proposal"; spec: HomeReviewAutomationSpec }
  | {
      kind: "task_action";
      summary?: string | undefined;
      quote?: readonly RecommendationQuoteLine[] | undefined;
      contextMessages?:
        | readonly { author: string; text: string; time?: string | undefined }[]
        | undefined;
    };

export type HomeReviewPrimaryAction =
  | {
      kind: "send_reply";
      label: string;
      promptPrefix?: string | undefined;
    }
  | {
      kind: "apply_changes";
      label: string;
      promptPrefix?: string | undefined;
    }
  | {
      kind: "create_automation";
      label: string;
    }
  | {
      kind: "approve_task";
      label: string;
    }
  | {
      kind: "start_task";
      label: string;
      prompt: string;
    }
  | {
      kind: "open_url";
      label: string;
      href: string;
      sourceId?: string | undefined;
    };

export interface HomeReviewItem {
  /** Stable key used for scroll-sync, snooze persistence, and completion state. */
  id: string;
  kind: HomeReviewItemKind;
  /** Snooze persistence key (scoped with `kind`). */
  snoozeKey: string;
  title: string;
  /** Causal explanation ("为什么给你看") shown under or beside the header. */
  reason?: string | undefined;
  /**
   * When the item last changed, shown in its header: its Task's `updatedAt`.
   * A Routine row carries no time of its own.
   */
  at?: number | undefined;
  source?: RecommendationSource | undefined;
  sourceLabel: string;
  sourceUrl?: string | undefined;
  sourceId?: string | undefined;
  /** Server-collected source coordinates (channel, author, subject, relationship, timestamp). */
  origin?: RecommendationOrigin | undefined;
  /** Second-stage decision brief (understanding, server-verified deliveryMode, 1–3 options). */
  brief?: RecommendationBrief | undefined;
  /** Linked task when `kind === "task"` or a routine referencing an open Task. */
  task?: TaskViewModel | undefined;
  /** Original recommendation action when `kind === "routine"`. */
  recommendationAction?: RecommendationAction | undefined;
  /** True when the item can be permanently dismissed via recommendations.dismiss. */
  dismissSource?: { sourceId: string; sourceUrl: string } | undefined;
  body: HomeReviewBody;
  primaryAction: HomeReviewPrimaryAction;
  /** Text staged into Router chat if the user clicks "Discuss". */
  discussPrompt: string;
}

export interface HomeReviewBuildCopy {
  applyChanges: string;
  approveTask: string;
  createAutomation: string;
  openLink: string;
  postReply: string;
  sendReply: string;
  startTask: string;
  taskNeedsReviewReason: string;
  taskSourceLabel: string;
}

function textFromParts(parts: readonly RecommendationDocumentPart[]): string {
  return parts
    .map((part) => {
      if (part.kind === "markdown") return part.text;
      if (part.kind === "inline-link") return part.link.objective ?? part.link.label;
      return part.task.label;
    })
    .join("")
    .replace(/\s+/g, " ")
    .trim();
}

/**
 * Text a Task's conversation carries between its agents, never a result: a
 * Router's hand-off to its Worker (`@worker …`), the platform's report of a
 * child Task (`The child Task you created (…, conversation_id …)`). Their
 * senders already mark them (a Router, the system); the words catch one that
 * comes without its mark.
 */
const AGENT_PROTOCOL_TEXT = /^(?:@worker\b|The child Task you created \()/i;

export function isAgentProtocolText(text: string): boolean {
  return AGENT_PROTOCOL_TEXT.test(text.trim());
}

function quoteToPlainText(
  lines: readonly RecommendationQuoteLine[] | undefined
): string {
  if (!lines || lines.length === 0) return "";
  return lines
    .map((line) => line.runs.map((run) => run.text).join(""))
    .join("\n")
    .trim();
}

function normalizeComparable(text: string): string {
  return text.replace(/\s+/g, " ").trim().toLowerCase();
}

/**
 * Strips raw mailto / inline angle-bracketed URLs, standalone raw http(s) URLs,
 * and duplicate leading title lines from email/recommendation snippets so cards
 * show clean human-readable context.
 */
export function cleanRecommendationText(raw: string, duplicateTitle?: string): string {
  if (!raw) return "";
  let cleaned = raw
    // Strip <mailto:...> and <https://...> and <domain.tld/...> angle-bracket tails
    .replace(/<mailto:[^>]+>/gi, "")
    .replace(/<https?:\/\/[^>]+>/gi, "")
    .replace(/<[a-z0-9.-]+\.[a-z]{2,}(?:\/[^>\s]*)?>/gi, "")
    // Strip truncated trailing angle-bracket URL fragments like `<...` or `• 销售条款<...`
    .replace(/[•·|]?\s*[^\s<]*<(?:\.{3}|…)?\s*$/g, "")
    .replace(/<[^>]*$/g, "")
    // Collapse repeated bracketed logo tokens like `[Apple] [Apple]`
    .replace(/(?:\[[^\]]{1,24}\]\s*){2,}/g, " ");

  const lines = cleaned
    .split("\n")
    .map((line) => line.replace(/[ \t]{2,}/g, " ").trim())
    .filter((line) => {
      if (!line) return true;
      // Drop lines that are only a raw http(s) URL
      if (/^https?:\/\/\S+$/i.test(line)) return false;
      return true;
    });

  // Drop a leading line that repeats the card title verbatim
  const normalizedTitle = duplicateTitle ? normalizeComparable(duplicateTitle) : "";
  while (
    lines.length > 0 &&
    (!lines[0] || normalizeComparable(lines[0]) === normalizedTitle)
  ) {
    lines.shift();
  }

  cleaned = lines
    .join("\n")
    .replace(/\n{3,}/g, "\n\n")
    .replace(/\(\s+/g, "(")
    .replace(/\s+\)/g, ")")
    .trim();

  if (normalizedTitle && normalizeComparable(cleaned) === normalizedTitle) {
    return "";
  }
  return cleaned;
}

/**
 * Heuristic to distinguish a genuine drafted reply from a raw agent task prompt
 * (which typically just repeats the card title plus an external source URL).
 */
export function isDraftedReplyPrompt(prompt: string, title: string): boolean {
  const stripped = cleanRecommendationText(prompt, title);
  if (stripped.length < 24) return false;
  // Explicit greeting / sign-off / multi-paragraph reply structure
  const hasReplyStructure =
    /\n/.test(stripped) ||
    /^(hi|hello|hey|dear|thanks|thank you|你好|您好|感谢|收到|好的|目前进展|关于)/i.test(
      stripped
    );
  const looksLikeTaskInstruction =
    /^(核查|检查|查看|确认|跟进|处理|排查|审阅|整理|汇总|review|check|inspect|verify|investigate|follow up|look into|audit)\b/i.test(
      stripped
    );
  if (looksLikeTaskInstruction && !hasReplyStructure) return false;
  return hasReplyStructure;
}

function resolveSource(
  sources: readonly RecommendationSource[],
  sourceId: string | undefined
): RecommendationSource | undefined {
  if (!sourceId) return undefined;
  return sources.find(
    (source) => source.connectionId === sourceId || source.appId === sourceId
  );
}

function resolveExactConnectionId(
  sources: readonly RecommendationSource[],
  candidateId: string | undefined
): string | undefined {
  if (!candidateId) return undefined;
  return sources.find((source) => source.connectionId === candidateId)?.connectionId;
}

function isMailApp(appId: string | undefined): boolean {
  const normalized = appId?.toLowerCase() ?? "";
  return (
    normalized.includes("mail") || normalized === "gmail" || normalized === "outlook"
  );
}

function isChatApp(appId: string | undefined): boolean {
  const normalized = appId?.toLowerCase() ?? "";
  return (
    normalized.includes("slack") ||
    normalized.includes("feishu") ||
    normalized.includes("lark") ||
    normalized.includes("telegram") ||
    normalized.includes("wechat") ||
    normalized.includes("imessage")
  );
}

/**
 * The label the server gives every prompt row that has no verb of its own
 * (`recommendation_draft.ex`, `prompt_label/1`). It names no action, so the
 * card's own verb stands in for it.
 */
const GENERIC_PROMPT_LABELS = new Set(["use prompt", "填入输入框"]);

export function pickActionLabel(
  rawLabel: string | undefined,
  title: string,
  fallback: string
): string {
  const trimmed = rawLabel?.trim() ?? "";
  if (!trimmed) return fallback;
  if (GENERIC_PROMPT_LABELS.has(trimmed.toLowerCase())) return fallback;
  if (normalizeComparable(trimmed) === normalizeComparable(title)) return fallback;
  if (trimmed.length > 20) return fallback;
  return trimmed;
}

/**
 * Strips a redundant leading `author:` or `author：` prefix from a verbatim
 * excerpt when the card's origin header already attributes that author.
 */
export function stripDuplicateAuthorPrefix(
  text: string,
  author: string | undefined
): string {
  if (!text || !author) return text;
  const trimmedAuthor = author.trim();
  if (!trimmedAuthor) return text;
  const escaped = trimmedAuthor.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const stripped = text.replace(new RegExp(`^${escaped}\\s*[:：]\\s*`, "i"), "");
  return stripped.trimStart();
}

export type OriginRelationshipTone =
  | "alert"
  | "awaiting"
  | "dm"
  | "invite"
  | "mention"
  | "muted"
  | "review";

/** Maps a server-collected origin relationship slug to its semantic badge tone. */
export function originRelationshipTone(
  relationship: string | undefined
): OriginRelationshipTone {
  switch (relationship) {
    case "mentioned_you":
      return "mention";
    case "direct_message_to_you":
      return "dm";
    case "awaiting_your_reply":
    case "replied_in_your_thread":
      return "awaiting";
    case "review_requested":
    case "assigned_to_you":
    case "assigned_or_mentioned_you":
      return "review";
    case "authored_by_you_check_failed":
      return "alert";
    case "invited_you":
      return "invite";
    default:
      return "muted";
  }
}

export interface ReviewOriginRelationLabels {
  assigned: string;
  awaitingReply: string;
  checkFailed: string;
  dm: string;
  invited: string;
  junk: string;
  mentioned: string;
  reviewRequested: string;
  threadReply: string;
}

/** Maps verified collector relationship keys to concise, high-signal labels. */
export function formatOriginRelationship(
  relationship: string | undefined,
  labels: ReviewOriginRelationLabels
): string | undefined {
  switch (relationship) {
    case "mentioned_you":
      return labels.mentioned;
    case "direct_message_to_you":
      return labels.dm;
    case "replied_in_your_thread":
      return labels.threadReply;
    case "awaiting_your_reply":
      return labels.awaitingReply;
    case "assigned_to_you":
      return labels.assigned;
    case "review_requested_from_you":
      return labels.reviewRequested;
    case "failed_in_your_repo":
      return labels.checkFailed;
    case "invited_you":
      return labels.invited;
    case "in_your_junk_folder":
      return labels.junk;
    default:
      return undefined;
  }
}

function formatOriginWhere(item: HomeReviewItem): string {
  const parts: string[] = [];
  if (item.sourceLabel) parts.push(item.sourceLabel);
  if (item.origin?.channel) parts.push(item.origin.channel);
  return parts.join(" ");
}

function appendSourceUrlOnce(text: string, url: string | undefined): string {
  if (!url) return text;
  if (text.includes(url)) return text;
  return `${text}\n\n${url}`;
}

export interface HomeReviewBriefLabelCopy {
  askComma: string;
  prepareReply: string;
  replyAsBot: string;
  replyAsBotChannel: (channel: string) => string;
  replyInChannel: (channel: string) => string;
  saveDraft: string;
  saveSourceDraft: (source: string) => string;
  sendReply: string;
}

/**
 * Resolves the honest primary button label from the server-verified
 * `deliveryMode` and the chosen option's `effect` (`reply` vs `task`).
 */
export function resolveBriefPrimaryLabel(
  brief: RecommendationBrief,
  origin: RecommendationOrigin | undefined,
  sourceLabel: string,
  option: RecommendationBriefOption,
  copy: HomeReviewBriefLabelCopy
): string {
  if (option.effect === "task") {
    return copy.askComma;
  }
  const channel = origin?.channel?.trim();
  const shortSource = sourceLabel.replace(/^Microsoft\s+(?=\S)/, "").trim();
  switch (brief.deliveryMode) {
    case "send_as_bot":
      return channel ? copy.replyAsBotChannel(channel) : copy.replyAsBot;
    case "send":
      return channel ? copy.replyInChannel(channel) : copy.sendReply;
    case "draft":
      return shortSource ? copy.saveSourceDraft(shortSource) : copy.saveDraft;
    case "prepare":
    default:
      return copy.prepareReply;
  }
}

/**
 * Composes the exact, transparent user message sent into Router Chat when a
 * Home decision card's primary action executes. Always carries a concrete verb
 * phrase, verified source coordinate, intact source URL, and any edited text
 * so Router never receives a linkless or ambiguous fragment.
 */
export function buildReviewExecutePrompt(
  item: HomeReviewItem,
  {
    editedText,
    isZh,
    selectedOption,
  }: {
    editedText?: string | undefined;
    isZh: boolean;
    selectedOption?: RecommendationBriefOption | undefined;
  }
): string {
  const trimmedEdit = editedText?.trim();
  const where = formatOriginWhere(item);
  const url =
    item.sourceUrl ??
    (item.body.kind === "draft_reply" ? item.body.draft.originalUrl : undefined) ??
    (item.body.kind === "field_diff" ? item.body.diff.referenceUrl : undefined);

  if (item.brief) {
    const option = selectedOption ?? item.brief.options[0];
    if (option) {
      const draftBody = trimmedEdit || option.draft?.trim() || "";
      const shortSource = item.sourceLabel.replace(/^Microsoft\s+(?=\S)/, "").trim();
      const target = where || item.title;
      const sections: string[] = [];

      if (option.effect === "reply") {
        let header: string;
        switch (item.brief.deliveryMode) {
          case "send_as_bot":
            header = isZh
              ? `请以 Comma 身份回复（${target}）：${item.title}`
              : `Reply as Comma on ${target}: ${item.title}`;
            break;
          case "send":
            header = isZh
              ? `请帮我发送回复（${target}）：${item.title}`
              : `Send reply on ${target}: ${item.title}`;
            break;
          case "draft":
            header = isZh
              ? `请帮我在 ${shortSource || target} 存为草稿：${item.title}`
              : `Save a draft in ${shortSource || target}: ${item.title}`;
            break;
          case "prepare":
          default:
            header = isZh
              ? `请帮我准备回复（${target}）：${item.title}`
              : `Prepare a reply for ${target}: ${item.title}`;
            break;
        }
        sections.push(header);
        if (item.brief.options.length > 1) {
          sections.push(isZh ? `选择：${option.label}` : `Decision: ${option.label}`);
        }
        if (draftBody) {
          sections.push(draftBody);
        }
        return appendSourceUrlOnce(sections.join("\n\n"), url);
      }

      const whereSuffix = where ? (isZh ? `（${where}）` : ` (${where})`) : "";
      sections.push(
        isZh
          ? `请帮我处理${whereSuffix}：${item.title}`
          : `Help me handle${whereSuffix}: ${item.title}`
      );
      if (normalizeComparable(option.label) !== normalizeComparable(item.title)) {
        sections.push(isZh ? `方案：${option.label}` : `Action: ${option.label}`);
      }
      if (draftBody) {
        sections.push(draftBody);
      }
      return appendSourceUrlOnce(sections.join("\n\n"), url);
    }
  }

  if (item.primaryAction.kind === "send_reply") {
    const draftBody =
      trimmedEdit ||
      (item.body.kind === "draft_reply" ? item.body.draft.body.trim() : "");
    const target = where || item.primaryAction.promptPrefix || item.title;
    const header = isZh
      ? `请帮我回复（${target}）：${item.title}`
      : `Reply on ${target}: ${item.title}`;
    const withBody = draftBody ? `${header}\n\n${draftBody}` : header;
    return appendSourceUrlOnce(withBody, url);
  }

  if (item.primaryAction.kind === "apply_changes" && item.body.kind === "field_diff") {
    const changes = item.body.diff.fields
      .map((row) => `- ${row.field}: ${row.from} -> ${row.to}`)
      .join("\n");
    const target = where ? ` (${where})` : "";
    const header = isZh
      ? `请帮我应用以下变更${target}：${item.title}`
      : `Apply these changes${target}: ${item.title}`;
    const sections = [header, changes];
    if (trimmedEdit) {
      sections.push(isZh ? `备注：${trimmedEdit}` : `Comment: ${trimmedEdit}`);
    }
    return appendSourceUrlOnce(sections.join("\n\n"), url);
  }

  if (item.primaryAction.kind === "start_task") {
    const basePrompt = trimmedEdit || item.primaryAction.prompt.trim() || item.title;
    const cleanedBase = cleanRecommendationText(basePrompt) || item.title;
    const target = where ? (isZh ? `（来源：${where}）` : ` (${where})`) : "";
    const hasLeadVerb = isZh
      ? /^(?:请|帮我|麻烦|处理|核查|检查|排查|回复|确认|整理|查看|审阅|跟进)/.test(
          cleanedBase
        )
      : /^(?:please|help me|reply|review|check|verify|investigate|follow up|handle|summarize|update)/i.test(
          cleanedBase
        );
    const lead = hasLeadVerb
      ? `${cleanedBase}${target}`
      : isZh
        ? `帮我处理：${cleanedBase}${target}`
        : `Help me with: ${cleanedBase}${target}`;
    return appendSourceUrlOnce(lead, url);
  }

  return appendSourceUrlOnce(trimmedEdit || item.discussPrompt, url);
}

/**
 * What a card's main button asks of Comma, where that is more than its title or
 * the words it already shows; its address stands in the card's header.
 */
export function reviewPromptBeyondTitle(item: HomeReviewItem): string {
  if (
    item.brief ||
    item.body.kind !== "task_action" ||
    item.primaryAction.kind !== "start_task"
  )
    return "";
  const prompt = cleanRecommendationText(item.primaryAction.prompt, item.title);
  const bare = prompt
    .replace(/^(?:please )?(?:help me (?:with|handle)|请?帮我处理)\s*[:：]?\s*/i, "")
    .replace(/\s*[(（][^()（）]*[)）]$/, "");
  const said = [item.title, item.body.summary ?? ""].map(normalizeComparable);
  return said.includes(normalizeComparable(prompt)) ||
    said.includes(normalizeComparable(bare))
    ? ""
    : prompt;
}

/**
 * Extracts structured diff rows when a Worker message contains lines like
 * `Field: Old -> New` or `Field: Old → New`.
 */
export function parseFieldDiffLines(text: string): HomeReviewFieldDiff[] {
  const diffs: HomeReviewFieldDiff[] = [];
  for (const rawLine of text.split("\n")) {
    const line = rawLine.replace(/^[-•*]\s*/, "").trim();
    const match = /^([^:：]{1,28})[:：]\s*(.+?)\s*(?:->|→)\s*(.+)$/.exec(line);
    if (!match) continue;
    const field = match[1]?.trim();
    const from = match[2]?.trim();
    const to = match[3]?.trim();
    if (field && from && to) {
      diffs.push({ field, from, to });
    }
  }
  return diffs;
}

/**
 * Projects live `needs_review` Tasks and Routine recommendation cards into
 * unified actionable review items for HomeReviewQueue & HomeFirstPrinciples.
 */
export function buildHomeReviewItems({
  cards,
  copy,
  sources,
  tasks,
}: {
  cards: readonly RecommendationGeneratedCard[];
  copy: HomeReviewBuildCopy;
  sources: readonly RecommendationSource[];
  tasks: readonly TaskViewModel[];
}): HomeReviewItem[] {
  const items: HomeReviewItem[] = [];

  // 1. Needs-review Tasks come first: Workers have finished work and wait on the user.
  for (const task of tasks) {
    if (task.statusBucket !== "needs_review") continue;
    // Only a reply the person can decide on; never their own words or the
    // agents' hand-offs (HomeTaskReviewPreview reads the Worker's reply).
    const lastWords =
      task.lastMessage && task.lastMessage.role !== "user"
        ? task.lastMessage.content.trim()
        : "";
    const summaryText = cleanRecommendationText(
      isAgentProtocolText(lastWords) ? "" : lastWords,
      task.title
    );
    const parsedDiffs = summaryText ? parseFieldDiffLines(summaryText) : [];
    const body: HomeReviewBody =
      parsedDiffs.length >= 2
        ? {
            kind: "field_diff",
            diff: {
              fields: parsedDiffs.slice(0, 5),
              referenceLabel: task.title,
            },
          }
        : {
            kind: "task_action",
            summary: summaryText || undefined,
          };

    items.push({
      id: `task:${task.id}`,
      kind: "task",
      snoozeKey: task.id,
      title: task.title,
      reason: copy.taskNeedsReviewReason,
      at: task.updatedAt || undefined,
      sourceLabel: copy.taskSourceLabel,
      task,
      body,
      primaryAction: {
        kind: "approve_task",
        label: copy.approveTask,
      },
      discussPrompt: task.title,
    });
  }

  // 2. Routine recommendation items (text-list@1).
  for (const card of cards) {
    if (card.template !== "text-list@1") continue;
    const cardSource =
      card.sourceIds.length === 1
        ? resolveSource(sources, card.sourceIds[0])
        : undefined;
    const cardConnectionId =
      card.sourceIds.length === 1
        ? resolveExactConnectionId(sources, card.sourceIds[0])
        : undefined;

    for (const row of card.items) {
      const firstLink = row.parts.find(
        (part): part is Extract<RecommendationDocumentPart, { kind: "inline-link" }> =>
          part.kind === "inline-link"
      )?.link;
      const origin = firstLink?.origin;
      const brief = firstLink?.brief;
      const source = resolveSource(sources, firstLink?.sourceId) ?? cardSource;
      const linkConnectionId =
        resolveExactConnectionId(sources, firstLink?.sourceId) ?? cardConnectionId;
      const sourceLabel = source?.appName ?? card.title;
      const title =
        row.parts.length === 1 && firstLink?.objective
          ? firstLink.objective
          : textFromParts(row.parts) || row.action.label;
      const rawQuoteText = quoteToPlainText(firstLink?.quote);
      const cleanedQuoteText = cleanRecommendationText(rawQuoteText, title);
      const actionPrompt = row.action.type === "open_url" ? title : row.action.prompt;
      const cleanedPromptText = cleanRecommendationText(actionPrompt, title);
      const distinctLinkLabel =
        firstLink?.label &&
        normalizeComparable(firstLink.label) !== normalizeComparable(title)
          ? firstLink.label
          : undefined;
      const dismissSource = firstLink?.sourceId
        ? { sourceId: firstLink.sourceId, sourceUrl: firstLink.href }
        : undefined;

      let body: HomeReviewBody;
      let primaryAction: HomeReviewPrimaryAction;

      if (brief) {
        body = {
          kind: "task_action",
          summary: cleanedQuoteText || undefined,
        };
        primaryAction = {
          kind: "start_task",
          label: copy.startTask,
          prompt: actionPrompt,
        };
      } else if (
        isMailApp(source?.appId) &&
        row.action.type !== "open_url" &&
        isDraftedReplyPrompt(actionPrompt, title)
      ) {
        body = {
          kind: "draft_reply",
          draft: {
            body: cleanedPromptText,
            contextExcerpt: cleanedQuoteText || undefined,
            contextSender: origin?.author,
            originalLabel: distinctLinkLabel ?? sourceLabel,
            originalUrl: firstLink?.href,
            subject: origin?.subject ?? distinctLinkLabel,
          },
        };
        primaryAction = {
          kind: "send_reply",
          label: copy.sendReply,
          promptPrefix: title,
        };
      } else if (
        isChatApp(source?.appId) &&
        row.action.type !== "open_url" &&
        isDraftedReplyPrompt(actionPrompt, title)
      ) {
        body = {
          kind: "draft_reply",
          draft: {
            body: cleanedPromptText,
            channelLabel: origin?.channel ?? distinctLinkLabel,
            contextExcerpt: cleanedQuoteText || undefined,
            contextSender: origin?.author,
            originalUrl: firstLink?.href,
          },
        };
        primaryAction = {
          kind: "send_reply",
          label: copy.postReply,
          promptPrefix: title,
        };
      } else if (row.action.type === "open_url") {
        const actionHref = row.action.href;
        const actionLinkIds = new Set(
          row.parts.flatMap((part) => {
            if (part.kind !== "inline-link" || part.link.href !== actionHref) {
              return [];
            }
            const id = resolveExactConnectionId(sources, part.link.sourceId);
            return id ? [id] : [];
          })
        );
        const hasMatchingActionLink = row.parts.some(
          (part) => part.kind === "inline-link" && part.link.href === actionHref
        );
        const actionSourceId =
          actionLinkIds.size === 1
            ? [...actionLinkIds][0]
            : actionLinkIds.size === 0 && (hasMatchingActionLink || !firstLink)
              ? cardConnectionId
              : undefined;
        body = {
          kind: "task_action",
          summary: cleanedQuoteText || undefined,
        };
        primaryAction = {
          kind: "open_url",
          label: pickActionLabel(row.action.label, title, copy.openLink),
          href: actionHref,
          ...(actionSourceId ? { sourceId: actionSourceId } : {}),
        };
      } else {
        body = {
          kind: "task_action",
          summary: cleanedQuoteText || cleanedPromptText || undefined,
        };
        primaryAction = {
          kind: "start_task",
          label: pickActionLabel(row.action.label, title, copy.startTask),
          prompt: actionPrompt,
        };
      }

      items.push({
        id: `routine:${card.id}:${row.id}`,
        kind: "routine",
        snoozeKey: firstLink?.href ?? `${card.id}:${row.id}`,
        title,
        reason: sourceLabel,
        source,
        sourceId: linkConnectionId,
        sourceLabel,
        sourceUrl: firstLink?.href,
        ...(origin ? { origin } : {}),
        ...(brief ? { brief } : {}),
        recommendationAction: row.action,
        dismissSource,
        body,
        primaryAction,
        discussPrompt: actionPrompt,
      });
    }
  }

  return items;
}
