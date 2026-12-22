// The verification codes an Agent's messages carry (a text block's `verification_code`): each is a part of its own in
// the message's sentence, so a client can draw it as one word that copies.
import type {
  ChatMessage,
  ChatMessagePart,
  ChatVerificationCodePart,
} from "@comma/chat-contract";

// The places the server never reads a code from (`SalixIM.ConversationMessage`): a Markdown link's target and a bare
// URL.
const LINKS =
  /\]\([^\s)]+(?:\([^\s)]*\)[^\s)]*)*\)|https?:\/\/[^\s<>()]+(?:\([^\s<>()]*\)[^\s<>()]*)*/giu;
const HAN = /\p{Script=Han}/u;

let separate = true;

/**
 * Leaves every code in its message's text. For a host whose client draws a message's parts itself and has no drawing
 * for a code yet (the phone apps): the sentence would lose it.
 */
export function keepVerificationCodesInText(): void {
  separate = false;
}

/** The code's places in a text: its characters with at most one space or hyphen between two, on ASCII word bounds. */
function codePattern(code: string): RegExp | undefined {
  const characters = [...code.replace(/[ -]+/g, "")];
  if (characters.length === 0 || characters.length > 64) return undefined;
  const written = characters
    .map((character) => character.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
    .join("[ -]?");
  return new RegExp(`(?<![A-Za-z0-9])${written}(?![A-Za-z0-9])`, "gu");
}

/** `pattern`'s matches in `text` outside links, in order. */
function matchesOutsideLinks(text: string, pattern: RegExp) {
  const found: { index: number; text: string }[] = [];
  const within = (from: number, to: number) => {
    for (const match of text.slice(from, to).matchAll(pattern))
      found.push({ index: from + match.index, text: match[0] });
  };
  let from = 0;
  for (const link of text.matchAll(LINKS)) {
    within(from, link.index);
    from = link.index + link[0].length;
  }
  within(from, text.length);
  return found;
}

/**
 * An Agent's text block with a `verification_code`, as its Markdown and the code in each of its places. Undefined when
 * the block has no code (an earlier server took it out) or its text does not show it: the text stands whole.
 */
export function verificationCodeParts(
  text: string,
  value: unknown,
  messageId: string
): ChatMessagePart[] | undefined {
  if (!separate || !value || typeof value !== "object") return undefined;
  const block = value as Record<string, unknown>;
  const code = typeof block.code === "string" ? block.code.trim() : "";
  const pattern = codePattern(code);
  const matches = pattern ? matchesOutsideLinks(text, pattern) : [];
  if (matches.length === 0) return undefined;

  const service =
    typeof block.service === "string" ? block.service.trim().slice(0, 100) : "";
  const parts: ChatMessagePart[] = [];
  let from = 0;
  for (const match of matches) {
    if (match.index > from)
      parts.push({ kind: "markdown", text: text.slice(from, match.index) });
    parts.push({
      kind: "verification-code",
      code: code.replace(/[ -]+/g, ""),
      matchedText: match.text,
      messageId,
      ...(service ? { service } : {}),
    });
    from = match.index + match.text.length;
  }
  if (from < text.length) parts.push({ kind: "markdown", text: text.slice(from) });
  return parts;
}

/** The code parts of a message, in order. */
export function verificationCodesOf(
  message: Pick<ChatMessage, "parts">
): ChatVerificationCodePart[] {
  return (message.parts ?? []).filter(
    (part): part is ChatVerificationCodePart => part.kind === "verification-code"
  );
}

/**
 * What a notification says of a message with a code, never the code itself: the server's words
 * (`SalixIM.ConversationMessage.verification_code_safe_preview`).
 */
function codePreview(text: string, service: string | undefined): string {
  if (HAN.test(text)) return service ? `${service} 验证码` : "收到一条验证码";
  return service ? `${service} verification code` : "Verification code received";
}

const serviceKey = (service: string | undefined) =>
  service?.normalize("NFKC").trim().replace(/\s+/g, " ").toLowerCase() || undefined;

/**
 * Marks each code that a later message's code of the same service replaced (`superseded`). `messages` are in order. A
 * message whose codes did not change keeps its identity, and so does the list when nothing in it is marked.
 */
export function createSupersededCodes() {
  const marked = new WeakMap<ChatMessage, { which: string; message: ChatMessage }>();
  let lastInput: ChatMessage[] | undefined;
  let lastOutput: ChatMessage[] = [];
  return (messages: ChatMessage[]): ChatMessage[] => {
    if (messages === lastInput) return lastOutput;
    lastInput = messages;
    let output: ChatMessage[] | undefined;
    const later = new Set<string>();
    for (let index = messages.length - 1; index >= 0; index -= 1) {
      const message = messages[index]!;
      if (!message.parts?.some((part) => part.kind === "verification-code")) continue;
      const services = new Set(
        verificationCodesOf(message).flatMap((part) => serviceKey(part.service) ?? [])
      );
      const parts = message.parts.map((part) =>
        part.kind === "verification-code" && later.has(serviceKey(part.service) ?? "")
          ? { ...part, superseded: true as const }
          : part
      );
      const which = parts
        .flatMap((part, at) => (part === message.parts![at] ? [] : [at]))
        .join();
      if (which) {
        let known = marked.get(message);
        if (known?.which !== which) {
          known = { which, message: { ...message, parts } };
          marked.set(message, known);
        }
        output ??= messages.slice();
        output[index] = known.message;
      }
      for (const service of services) later.add(service);
    }
    lastOutput = output ?? messages;
    return lastOutput;
  };
}

type ServerMessage = {
  actor_type: string;
  content: readonly unknown[];
  metadata?: Record<string, unknown> | null | undefined;
};

/** The first block of `content` with a code. */
const codeBlockOf = (content: readonly unknown[]) =>
  content.find(
    (block): block is { verification_code: Record<string, unknown> } =>
      typeof block === "object" &&
      block !== null &&
      "verification_code" in block &&
      typeof block.verification_code === "object" &&
      block.verification_code !== null
  );

/** What a notification says of an Agent's message with a code, in the place of its text; undefined for any other. */
export function codeNoticeOf(message: ServerMessage, text: string): string | undefined {
  if (message.actor_type !== "agent") return undefined;
  const block = codeBlockOf(message.content);
  if (!block && message.metadata?.proactive_pool !== "code") return undefined;
  const service = block?.verification_code.service;
  return codePreview(
    text,
    typeof service === "string" ? service.trim().slice(0, 100) : undefined
  );
}

const named = (value: unknown) => typeof value === "string" && value.trim() !== "";

/**
 * Which receipts the server takes for a proactive message of an Agent in Home (`POST …/interactions`): `code` for one
 * with a verification code (copied, or its link opened), `link` for any other (its link opened). Undefined for every
 * other message.
 */
export function proactiveReceiptOf(
  message: ServerMessage
): ChatMessage["proactiveReceiptEligible"] {
  const metadata = message.metadata;
  if (
    message.actor_type !== "agent" ||
    !named(metadata?.proactive_owner) ||
    !(named(metadata?.mail_source) || metadata?.proactive_morning_brief === true)
  )
    return undefined;
  return metadata?.proactive_pool === "code" ||
    message.content.some(
      (block) =>
        typeof block === "object" && block !== null && "verification_code" in block
    )
    ? "code"
    : "link";
}
