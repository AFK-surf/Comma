/**
 * The structure of a card's plain-text excerpt (an email's preview, a source's
 * quote): what a flat run of lines already says by its shape, read into
 * blocks so the card can show it with weight, colour and space instead of as
 * one wall of text. Markdown results keep their own renderer
 * (HomeReviewMarkdown); this reads only text that is not Markdown.
 */
export type HomeProseBlock =
  /** A short first line the rest follows, such as an email's subject. */
  | { kind: "heading"; text: string }
  /** Consecutive short `Key: value` lines, such as `Case Number: 10482`. */
  | { kind: "meta"; rows: readonly { key: string; value: string }[] }
  /** A paragraph, with its lead-in label when it opens with one (`Action needed:`). */
  | { kind: "paragraph"; label?: string | undefined; text: string }
  | { kind: "list"; ordered: boolean; items: readonly string[] }
  | { kind: "divider" };

export type HomeProse = {
  blocks: readonly HomeProseBlock[];
  /** What follows a divider: a signature, a disclaimer, a footer. */
  footnote: readonly HomeProseBlock[];
};

const DIVIDER = /^\s*([-*_—])(?:\s*\1){2,}\s*$/;
const BULLET = /^\s*[-*•·]\s+(.+)$/;
const NUMBERED = /^\s*\d{1,2}[.)、]\s+(.+)$/;
/** A label: a few words (or a few CJK characters) before a colon. */
const LABELLED = /^([\p{L}\p{N}][\p{L}\p{N} '&/().#-]{0,30}?)\s*[:：]\s*(.+)$/u;
/** Reply and forward prefixes are part of a subject, not a label. */
const NOT_A_LABEL = /^(?:re|fw|fwd|aw|sv|回复|转发|答复)$/i;
const SENTENCE_END = /[.!?。！？…)\]）」』"'”’]$/;
/** A meta value is a short fact, not a sentence. */
const META_VALUE_MAX = 48;
const HEADING_MAX = 140;

function labelOf(line: string): { key: string; value: string } | undefined {
  const match = LABELLED.exec(line);
  if (!match) return undefined;
  const key = match[1]!.trim();
  const value = match[2]!.trim();
  // A URL's scheme or a clock time is no label.
  if (value.startsWith("//") || /^\d+$/.test(key)) return undefined;
  if (NOT_A_LABEL.test(key)) return undefined;
  // Latin labels are a few words; CJK ones a few characters.
  if (key.split(/\s+/).length > 4) return undefined;
  return { key, value };
}

function isMetaValue(value: string): boolean {
  return (
    value.length <= META_VALUE_MAX &&
    value.split(/\s+/).length <= 8 &&
    !/[,;!?，。；！？]|\.(?:\s|$)/.test(value)
  );
}

const WRAPPED_LATIN = 50;
const WRAPPED_CJK = 25;

function isWrapped(previous: string, next: string): boolean {
  if (SENTENCE_END.test(previous)) return false;
  if (/[\p{Script=Han}]$/u.test(previous) && /^[\p{Script=Han}]/u.test(next))
    return previous.length >= WRAPPED_CJK;
  return previous.length >= WRAPPED_LATIN && /^[a-z(]/.test(next);
}

function readBlocks(lines: readonly string[]): HomeProseBlock[] {
  const blocks: HomeProseBlock[] = [];
  let paragraph: { label?: string; lines: string[] } | undefined;
  let list: { ordered: boolean; items: string[] } | undefined;
  let meta: { key: string; value: string }[] | undefined;

  const close = () => {
    if (paragraph) {
      blocks.push({
        kind: "paragraph",
        ...(paragraph.label ? { label: paragraph.label } : {}),
        text: paragraph.lines.join("\n"),
      });
    }
    if (list) blocks.push({ kind: "list", ordered: list.ordered, items: list.items });
    if (meta) blocks.push({ kind: "meta", rows: meta });
    paragraph = undefined;
    list = undefined;
    meta = undefined;
  };

  for (const line of lines) {
    if (!line) {
      close();
      continue;
    }
    // A footer's own dividers stay rules too.
    if (DIVIDER.test(line)) {
      close();
      blocks.push({ kind: "divider" });
      continue;
    }
    const bullet = BULLET.exec(line);
    const numbered = bullet ? undefined : NUMBERED.exec(line);
    if (bullet || numbered) {
      const ordered = Boolean(numbered);
      if (!list || list.ordered !== ordered) {
        close();
        list = { ordered, items: [] };
      }
      list.items.push((bullet ?? numbered)![1]!.trim());
      continue;
    }
    const labelled = labelOf(line);
    if (labelled && isMetaValue(labelled.value)) {
      if (!meta) {
        close();
        meta = [];
      }
      meta.push(labelled);
      continue;
    }
    if (labelled) {
      close();
      paragraph = { label: labelled.key, lines: [labelled.value] };
      continue;
    }
    // A long line stopped mid-sentence was wrapped: the next line goes on
    // with it. Anything else starts a paragraph of its own.
    if (paragraph && isWrapped(paragraph.lines.at(-1) ?? "", line)) {
      paragraph.lines.push(line);
      continue;
    }
    close();
    paragraph = { lines: [line] };
  }
  close();
  return blocks;
}

/** Joins a wrapped paragraph's lines back into one run of words. */
function unwrap(block: HomeProseBlock): HomeProseBlock {
  if (block.kind !== "paragraph") return block;
  const text = block.text.split("\n").reduce((joined, line) =>
    // CJK text runs on without a space.
    /[\p{Script=Han}]$/u.test(joined) && /^[\p{Script=Han}]/u.test(line)
      ? joined + line
      : `${joined} ${line}`
  );
  return { ...block, text };
}

/**
 * Reads a plain-text excerpt into blocks. A text of one plain paragraph comes
 * back as that paragraph, so a short excerpt renders as it did.
 */
export function readHomeProse(raw: string): HomeProse {
  const lines = raw
    .replace(/\r\n?/g, "\n")
    .split("\n")
    .map((line) => line.trim());
  const divider = lines.findIndex((line) => DIVIDER.test(line));
  const body = divider === -1 ? lines : lines.slice(0, divider);
  const tail = divider === -1 ? [] : lines.slice(divider + 1);

  const blocks = readBlocks(body).map(unwrap);
  // A short first line the rest follows is the text's subject.
  const first = blocks[0];
  if (
    first?.kind === "paragraph" &&
    !first.label &&
    blocks.length > 1 &&
    first.text.length <= HEADING_MAX &&
    !/[.!?。！？:：]$/.test(first.text) &&
    !first.text.includes("\n")
  ) {
    blocks[0] = { kind: "heading", text: first.text };
  }

  const footnote = readBlocks(tail).map(unwrap);
  // A footer cut off mid-sentence by the excerpt's limit says so.
  const last = footnote.at(-1);
  if (last?.kind === "paragraph" && !SENTENCE_END.test(last.text)) {
    footnote[footnote.length - 1] = { ...last, text: `${last.text}…` };
  }
  return { blocks, footnote };
}

/**
 * Whether the text is one line of thought, a paragraph or a lone `Key: value`
 * (`GLASS-412: …`), that reads best as it was written.
 */
export function isPlainProse(prose: HomeProse): boolean {
  const [only, ...rest] = prose.blocks;
  return (
    prose.footnote.length === 0 &&
    rest.length === 0 &&
    (only === undefined ||
      only.kind === "paragraph" ||
      (only.kind === "meta" && only.rows.length === 1))
  );
}
